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
  (* canonical ordering: an insertion sort of each run of marks, by class *)
  for i = 1 to !n - 1 do
    let c = a.(i) in
    let k = combining t c in
    if k <> 0 then begin
      let j = ref i in
      while !j > 0 && (let p = combining t a.(!j - 1) in p > k) do
        a.(!j) <- a.(!j - 1);
        decr j
      done;
      a.(!j) <- c
    end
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

(* the collation elements of code points in NFD (UCA, S2.1 to S2.3) *)
let elements t (cps : int array) =
  let n = Array.length cps in
  let gone = Array.make n false in
  let out = ref [] in
  let rec live j = if j < n && gone.(j) then live (j + 1) else j in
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
        while !p < n && combining t cps.(!p) <> 0 do
          let cc = combining t cps.(!p) in
          let longer = !seq @ [ cps.(!p) ] in
          (match if !skipped = 0 || !skipped < cc then Hashtbl.find_opt t.contractions longer else None with
           | None -> skipped := cc
           | Some c -> ces := c; seq := longer; gone.(!p) <- true);
          p := live (!p + 1)
        done;
        !ces
    in
    Array.iter (fun ce -> out := ce :: !out) ces;
    i := live (!stop + 1)
  done;
  Array.of_list (List.rev !out)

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
    two zero bytes. Two texts have equal keys when {!compare} finds them equal, and the keys' byte order is theirs. *)
let key ?(level = 3) s =
  let ces = of_text s in
  let b = Buffer.create (4 * Array.length ces) in
  let put w = if w <> 0 then (Buffer.add_char b (Char.unsafe_chr (w lsr 8)); Buffer.add_char b (Char.unsafe_chr (w land 0xFF))) in
  Array.iter (fun ce -> put (primary ce)) ces;
  if level >= 2 then (Buffer.add_string b "\000\000"; Array.iter (fun ce -> put (secondary ce)) ces);
  if level >= 3 then (Buffer.add_string b "\000\000"; Array.iter (fun ce -> put (tertiary ce)) ces);
  Buffer.contents b
