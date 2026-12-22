(* The order of texts in formulas: the Unicode Collation Algorithm (UTS #10, https://www.unicode.org/reports/tr10/) on
   the root collation of CLDR (UTS #35, part 5: allkeys_CLDR.txt, UCA 16.0.0, the tables of Fx_collation_data), as
   Cesia's std/unicode does. The text in NFD (each code point's full canonical decomposition, Hangul syllables by the
   algorithm of the Unicode Standard, section 3.12, and the marks after a starter in canonical order); at each place
   the longest sequence of the table (S2.1), extended by the marks after it that nothing blocks when the table has the
   longer sequence (S2.1.1 to S2.1.3); the implicit weights of a code point the table lacks (section 10.1); variable
   elements not ignorable, CLDR's root default; then the levels compared in turn: the primary weights (the letters),
   the secondary ones (the accents), the tertiary ones (case and variants: wide, circled, superscript...). English and
   French follow the root order: CLDR tailors neither (French in Canada alone reads the accents from the end). *)

module D = Fx_collation_data

(* ---- the tables: decoded from base64 at the first comparison, kept ---- *)

type tables = {
  ccc : (int, int) Hashtbl.t;  (* the combining classes that are not 0 *)
  nfd : (int, int array) Hashtbl.t;  (* full canonical decompositions *)
  ideographs : (int * int) array;  (* Unified_Ideograph *)
  siniform : (int * int * int * int) array;  (* first, last, base, origin *)
  singles : (int, int array) Hashtbl.t;  (* a code point's elements, those no run holds *)
  contractions : (int list, int array) Hashtbl.t;  (* sequences of two code points or more *)
  starts : (int list, unit) Hashtbl.t;  (* the sequences that begin a longer one of the table *)
  run_first : int array;
  run_last : int array;
  run_ce : int array;
  run_step : int array;
}

let decode64 (s : string) len =
  let b = Bytes.create len in
  let acc = ref 0 and bits = ref 0 and o = ref 0 in
  String.iter
    (fun c ->
      let x =
        match c with
        | 'A' .. 'Z' -> Char.code c - 65
        | 'a' .. 'z' -> Char.code c - 71
        | '0' .. '9' -> Char.code c + 4
        | '+' -> 62
        | '/' -> 63
        | _ -> -1
      in
      if x >= 0 then begin
        acc := ((!acc lsl 6) lor x) land 0xFFFF;
        bits := !bits + 6;
        if !bits >= 8 then begin
          bits := !bits - 8;
          if !o < len then Bytes.unsafe_set b !o (Char.unsafe_chr ((!acc lsr !bits) land 0xFF));
          incr o
        end
      end)
    s;
  if !o <> len then failwith "Fx_collate: the collation tables are damaged";
  Bytes.unsafe_to_string b

let read () =
  let t = decode64 D.data D.length in
  let o = ref 0 in
  let byte () = let x = Char.code t.[!o] in incr o; x in
  let n2 () = let a = byte () in (a lsl 8) lor byte () in
  let n3 () = let a = byte () in let b = byte () in (a lsl 16) lor (b lsl 8) lor byte () in
  let n4 () = let a = n2 () in (a lsl 16) lor n2 () in
  let count () = n4 () in
  let ccc = Hashtbl.create 1024 in
  for _ = 1 to count () do let c = n3 () in Hashtbl.replace ccc c (byte ()) done;
  let nfd = Hashtbl.create 2048 in
  for _ = 1 to count () do
    let c = n3 () in
    let k = byte () in
    Hashtbl.replace nfd c (Array.init k (fun _ -> n3 ()))
  done;
  let ideographs = Array.init (count ()) (fun _ -> let a = n3 () in a, n3 ()) in
  let siniform = Array.init (count ()) (fun _ -> let a = n3 () in let b = n3 () in let base = n2 () in a, b, base, n3 ()) in
  let singles = Hashtbl.create 8192 and contractions = Hashtbl.create 1024 and starts = Hashtbl.create 1024 in
  for _ = 1 to count () do
    let k = byte () in
    let cps = List.init k (fun _ -> n3 ()) in
    let m = byte () in
    let ces = Array.init m (fun _ -> n4 ()) in
    match cps with
    | [ c ] -> Hashtbl.replace singles c ces
    | _ ->
      Hashtbl.replace contractions cps ces;
      (* each proper prefix begins a longer sequence *)
      let rec prefixes acc = function [] | [ _ ] -> () | x :: r -> let p = acc @ [ x ] in Hashtbl.replace starts p (); prefixes p r in
      prefixes [] cps
  done;
  let n = count () in
  let run_first = Array.make n 0 and run_last = Array.make n 0 and run_ce = Array.make n 0 and run_step = Array.make n 0 in
  for i = 0 to n - 1 do
    run_first.(i) <- n3 ();
    run_last.(i) <- n3 ();
    run_ce.(i) <- n4 ();
    run_step.(i) <- n2 ()
  done;
  if !o <> String.length t then failwith "Fx_collate: the collation tables are damaged";
  { ccc; nfd; ideographs; siniform; singles; contractions; starts; run_first; run_last; run_ce; run_step }

(* Two domains that both find the cell empty both read, and both get equal tables: no lock is needed. *)
let cell : tables option Atomic.t = Atomic.make None

let tables () =
  match Atomic.get cell with
  | Some t -> t
  | None -> let t = read () in Atomic.set cell (Some t); t

(* ---- NFD ---- *)

let combining t c = if c < 0x300 then 0 else match Hashtbl.find_opt t.ccc c with Some k -> k | None -> 0

(* the code points of a UTF-8 text, an invalid byte read as U+FFFD *)
let code_points s =
  let n = String.length s in
  let out = Array.make n 0 and k = ref 0 and i = ref 0 in
  while !i < n do
    let d = String.get_utf_8_uchar s !i in
    out.(!k) <- (if Uchar.utf_decode_is_valid d then Uchar.to_int (Uchar.utf_decode_uchar d) else 0xFFFD);
    incr k;
    i := !i + Uchar.utf_decode_length d
  done;
  Array.sub out 0 !k

let s_base = 0xAC00
let s_count = 11172

(* a text's code points in NFD: decomposed, then each run of marks in the order of their classes (stable) *)
let nfd t (cps : int array) =
  let buf = ref (Array.make (max 8 (Array.length cps * 2)) 0) and n = ref 0 in
  let push c =
    if !n = Array.length !buf then begin
      let b = Array.make (2 * !n) 0 in
      Array.blit !buf 0 b 0 !n;
      buf := b
    end;
    !buf.(!n) <- c;
    incr n
  in
  Array.iter
    (fun c ->
      if c >= s_base && c < s_base + s_count then begin
        let s = c - s_base in
        push (0x1100 + (s / 588));
        push (0x1161 + (s mod 588 / 28));
        if s mod 28 <> 0 then push (0x11A7 + (s mod 28))
      end
      else if c < 0xC0 then push c
      else match Hashtbl.find_opt t.nfd c with Some d -> Array.iter push d | None -> push c)
    cps;
  let a = Array.sub !buf 0 !n in
  (* canonical ordering: each run of marks whose classes go down somewhere, sorted by class (stable, n log n) *)
  let i = ref 0 in
  while !i < !n do
    let first = !i in
    let last = ref 0 and down = ref false in
    while !i < !n && (let k = combining t a.(!i) in if k < !last then down := true; last := k; k <> 0) do incr i done;
    if !down && !i - first > 1 then begin
      let run = Array.init (!i - first) (fun j -> let c = a.(first + j) in combining t c, c) in
      Array.stable_sort (fun (k, _) (l, _) -> Int.compare k l) run;
      Array.iteri (fun j (_, c) -> a.(first + j) <- c) run
    end;
    incr i
  done;
  a

(* ---- collation elements ---- *)

let element p s t = (p lsl 14) lor (s lsl 5) lor t
let[@inline] primary ce = (ce lsr 14) land 0xFFFF
let[@inline] secondary ce = (ce lsr 5) land 0x1FF
let[@inline] tertiary ce = ce land 0x1F

(* the elements of one code point that the table has *)
let single t c =
  match Hashtbl.find_opt t.singles c with
  | Some ces -> Some ces
  | None ->
    let lo = ref 0 and hi = ref (Array.length t.run_first - 1) and r = ref None in
    while !r = None && !lo <= !hi do
      let mid = (!lo + !hi) / 2 in
      if c < t.run_first.(mid) then hi := mid - 1
      else if c > t.run_last.(mid) then lo := mid + 1
      else r := Some [| t.run_ce.(mid) + ((c - t.run_first.(mid)) * t.run_step.(mid) lsl 14) |]
    done;
    !r

(* the implicit weights of a code point the table lacks (UCA, section 10.1): two elements *)
let implicit t c =
  match Array.find_opt (fun (a, b, _, _) -> c >= a && c <= b) t.siniform with
  | Some (_, _, base, origin) -> [| element base 32 2; element ((c - origin) lor 0x8000) 0 0 |]
  | None ->
    let base =
      if Array.exists (fun (a, b) -> c >= a && c <= b) t.ideographs then
        if (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0xF900 && c <= 0xFAFF) then 0xFB40 else 0xFB80
      else 0xFBC0
    in
    [| element (base + (c lsr 15)) 32 2; element ((c land 0x7FFF) lor 0x8000) 0 0 |]

(* the collation elements of code points in NFD (UCA, S2.1 to S2.3), in time linear in them: past a sequence, the
   marks looked at are one a combining class (255 at most, and none once no sequence of the table is longer) and those
   it takes, each taken once *)
let elements t (cps : int array) =
  let n = Array.length cps in
  (* next.(j): j while the code point is there, a later index once a sequence took it (paths shortened when read) *)
  let next = Array.init (n + 1) Fun.id in
  let live j =
    let r = ref j in
    while next.(!r) <> !r do r := next.(!r) done;
    let k = ref j in
    while !k <> !r do let m = next.(!k) in next.(!k) <- !r; k := m done;
    !r
  in
  (* the end of the run of code points of j's class, j a mark's place: read from the right once *)
  let run = Array.make (n + 1) n in
  for j = n - 2 downto 0 do run.(j) <- (if combining t cps.(j) = combining t cps.(j + 1) then run.(j + 1) else j + 1) done;
  let out = ref [] in
  let i = ref (live 0) in
  while !i < n do
    let first = cps.(!i) in
    let best = ref (single t first) and stop = ref !i and seq = ref [ first ] in
    (* the longest sequence at i that the table has *)
    let key = ref [ first ] and j = ref (live (!i + 1)) in
    while !j < n && Hashtbl.mem t.starts !key do
      key := !key @ [ cps.(!j) ];
      (match Hashtbl.find_opt t.contractions !key with Some ces -> best := Some ces; stop := !j; seq := !key | None -> ());
      j := live (!j + 1)
    done;
    let ces =
      match !best with
      | None -> implicit t first
      | Some ces ->
        (* the marks after it that nothing blocks and that make a longer sequence of the table *)
        let ces = ref ces and p = ref (live (!stop + 1)) and skipped = ref 0 in
        (* the classes of a run of marks go up (NFD): once a mark is left out, those of its class are blocked *)
        while !p < n && combining t cps.(!p) <> 0 && Hashtbl.mem t.starts !seq do
          let cc = combining t cps.(!p) in
          if !skipped = cc then p := live run.(!p)
          else begin
            let longer = !seq @ [ cps.(!p) ] in
            (match Hashtbl.find_opt t.contractions longer with
             | None -> skipped := cc
             | Some c -> ces := c; seq := longer; next.(!p) <- !p + 1);
            p := live (!p + 1)
          end
        done;
        !ces
    in
    Array.iter (fun ce -> out := ce :: !out) ces;
    i := live (!stop + 1)
  done;
  Array.of_list (List.rev !out)

(* ---- printable ASCII, without the tables of sequences ---- *)

(* The one element of each printable ASCII character in lower case (U+0020 to U+007E), 0 for any other byte, and for
   a character whose element is not plain (one element, a primary weight no other has, the common secondary and
   tertiary weights): with no sequence of the table that begins with two of them, a text of such characters has their
   elements one by one. *)
let plain_cell : int array option Atomic.t = Atomic.make None

let plain () =
  match Atomic.get plain_cell with
  | Some a -> a
  | None ->
    let t = tables () in
    let lower c = if c >= 0x41 && c <= 0x5A then c + 32 else c in
    let ce c = match single t c with Some [| x |] when primary x <> 0 && secondary x = 32 && tertiary x = 2 -> x land 0x3FFFFFFF | _ -> 0 in
    let a = Array.init 256 (fun c -> if c >= 0x20 && c <= 0x7E then ce (lower c) else 0) in
    let led = Hashtbl.create 8 in
    Hashtbl.iter (fun seq _ -> match seq with x :: y :: _ when x < 0x80 && y < 0x80 -> Hashtbl.replace led x () | _ -> ()) t.contractions;
    let ok c = a.(c) <> 0 && (not (Hashtbl.mem led (lower c))) && not (Array.exists Fun.id (Array.mapi (fun d x -> x <> 0 && primary x = primary a.(c) && lower d <> lower c) a)) in
    let a = Array.mapi (fun c x -> if ok c then x else 0) a in
    Atomic.set plain_cell (Some a);
    a

(** Whether a text is of plain ASCII characters alone: {!quick} then decides, and its elements are read off a table. *)
let is_plain s = let a = plain () in String.for_all (fun c -> Array.unsafe_get a (Char.code c) <> 0) s

(** The order of two texts, each read in lower case, when their plain ASCII beginnings decide it (-1, 0 or 1), else 2:
    at the first character that differs, the primary weights decide if both are plain and the next ones are too (a mark
    after a character may change its weights). It reads no further than that character. *)
let quick x y =
  let a = plain () in
  let nx = String.length x and ny = String.length y in
  let w s n i = if i >= n then -1 else Array.unsafe_get a (Char.code (String.unsafe_get s i)) in
  let rec go i =
    let p = w x nx i and q = w y ny i in
    if p = 0 || q = 0 then 2
    else if p < 0 then (if q < 0 then 0 else -1)
    else if q < 0 then 1
    else if p = q then go (i + 1)
    else if w x nx (i + 1) = 0 || w y ny (i + 1) = 0 then 2
    else Int.compare p q
  in
  go 0

(** The collation elements of a text, each [primary * 2^14 + secondary * 2^5 + tertiary] (and 2^30 for a variable
    one): what {!compare} compares, level by level. *)
let of_text s = let t = tables () in elements t (nfd t (code_points s))

(* the weights of one level, zeros left out, compared in turn *)
let compare_level weight (a : int array) (b : int array) =
  let na = Array.length a and nb = Array.length b in
  let rec go i j =
    let i = let k = ref i in while !k < na && weight a.(!k) = 0 do incr k done; !k in
    let j = let k = ref j in while !k < nb && weight b.(!k) = 0 do incr k done; !k in
    if i >= na then (if j >= nb then 0 else -1)
    else if j >= nb then 1
    else
      let c = Int.compare (weight a.(i)) (weight b.(j)) in
      if c <> 0 then c else go (i + 1) (j + 1)
  in
  go 0 0

(** [compare ~level a b]: the order of two texts by the root collation, up to [level] (1: the letters, 2: and their
    accents, 3: and case and variants), as -1, 0 or 1. *)
let compare ?(level = 3) a b =
  if String.equal a b then 0
  else
    let x = of_text a and y = of_text b in
    let c = compare_level primary x y in
    if c <> 0 || level < 2 then c
    else
      let c = compare_level secondary x y in
      if c <> 0 || level < 3 then c else compare_level tertiary x y

(** A text's sort key to [level]: the weights of each level, two bytes each and zeros left out, the levels apart by
    two zero bytes. Two texts have equal keys when {!compare} finds them equal, and the keys' byte order is theirs. (A
    plain text's is its lower case's: {!is_plain}.) *)
let key ?(level = 3) s =
  let ces = if is_plain s then (let a = plain () in Array.init (String.length s) (fun i -> a.(Char.code s.[i]))) else of_text s in
  let b = Buffer.create (4 * Array.length ces) in
  let put w = if w <> 0 then (Buffer.add_char b (Char.unsafe_chr (w lsr 8)); Buffer.add_char b (Char.unsafe_chr (w land 0xFF))) in
  Array.iter (fun ce -> put (primary ce)) ces;
  if level >= 2 then (Buffer.add_string b "\000\000"; Array.iter (fun ce -> put (secondary ce)) ces);
  if level >= 3 then (Buffer.add_string b "\000\000"; Array.iter (fun ce -> put (tertiary ce)) ces);
  Buffer.contents b
