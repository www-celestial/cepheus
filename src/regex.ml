(* XPath's regular expressions (XQuery and XPath Functions and Operators 3.1, section 5.6; XML Schema 1.1 part 2,
   appendix G) for SPARQL's REGEX and REPLACE, matched by a Pike VM (Pike 1987; Cox, "Regular Expression Matching: the
   Virtual Machine Approach", 2009): every thread advances together over the subject's code points, so a match takes
   at most (length of the subject) x (length of the program) steps whatever the pattern: no pattern makes it
   backtrack without end (a query is text from anyone). What a VM cannot do is refused with a message: back-references
   (\1). Flags: s (. matches a line break), m (^ and $ at each line), i (case folded), x (whitespace of the pattern
   dropped, but in [ ]), q (the pattern is a string). Unicode's categories (\p{L} ...) and case: exact for ASCII,
   Latin-1, Latin Extended-A, Greek and Cyrillic; past them a letter is any code point that is not a known space,
   digit or punctuation (said in the docs). *)

exception Bad of string

let bad fmt = Printf.ksprintf (fun s -> raise (Bad s)) fmt

let max_program = 20_000

(* ---- code points ---- *)

let decode s =
  let n = String.length s in
  let out = ref [] and offs = ref [] and i = ref 0 in
  while !i < n do
    let c, k = Utf8.at s !i in
    out := (if c < 0 then Char.code s.[!i] else c) :: !out;
    offs := !i :: !offs;
    i := !i + k
  done;
  Array.of_list (List.rev !out), Array.of_list (List.rev (n :: !offs))

(* simple case mappings: ASCII, Latin-1, Latin Extended-A, Greek, Cyrillic *)
let lower c =
  if c >= 0x41 && c <= 0x5A then c + 32
  else if c < 0xC0 then c
  else if (c >= 0xC0 && c <= 0xDE && c <> 0xD7) then c + 32
  else if c >= 0x100 && c <= 0x17F && c <> 0x130 && c <> 0x131 && c <> 0x138 && c <> 0x149 && c <> 0x17F then
    (if (c >= 0x139 && c <= 0x148) || (c >= 0x179 && c <= 0x17E) then (if c land 1 = 1 then c + 1 else c) else if c land 1 = 0 then c + 1 else c)
  else if c >= 0x391 && c <= 0x3AB && c <> 0x3A2 then c + 32
  else if c >= 0x410 && c <= 0x42F then c + 32
  else if c >= 0x400 && c <= 0x40F then c + 80
  else c

let upper c =
  if c >= 0x61 && c <= 0x7A then c - 32
  else if c < 0xE0 then c
  else if c >= 0xE0 && c <= 0xFE && c <> 0xF7 then c - 32
  else if c = 0xFF then 0x178
  else if c >= 0x100 && c <= 0x17F && c <> 0x130 && c <> 0x131 && c <> 0x138 && c <> 0x149 && c <> 0x17F then
    (if (c >= 0x139 && c <= 0x148) || (c >= 0x179 && c <= 0x17E) then (if c land 1 = 0 then c - 1 else c) else if c land 1 = 1 then c - 1 else c)
  else if c >= 0x3B1 && c <= 0x3CB && c <> 0x3C2 then c - 32
  else if c >= 0x430 && c <= 0x44F then c - 32
  else if c >= 0x450 && c <= 0x45F then c - 80
  else c

(* ---- Unicode's general categories, as far as said above ---- *)

let is_space c = c = 0x20 || c = 0xA0 || c = 0x1680 || (c >= 0x2000 && c <= 0x200A) || c = 0x2028 || c = 0x2029 || c = 0x202F || c = 0x205F || c = 0x3000
let is_control c = c < 0x20 || (c >= 0x7F && c < 0xA0)

let is_digit c =
  (c >= 0x30 && c <= 0x39) || (c >= 0x660 && c <= 0x669) || (c >= 0x6F0 && c <= 0x6F9) || (c >= 0x966 && c <= 0x96F) || (c >= 0xFF10 && c <= 0xFF19)

let is_punct c =
  (c < 0x80 && String.contains "!\"#%&'()*,-./:;?@[\\]_{}" (Char.chr c))
  || List.mem c [ 0xA1; 0xA7; 0xAB; 0xB6; 0xB7; 0xBB; 0xBF ]
  || (c >= 0x2010 && c <= 0x2027) || (c >= 0x2030 && c <= 0x205E) || (c >= 0x3001 && c <= 0x3003) || (c >= 0x3008 && c <= 0x3011)

let is_symbol c =
  (c < 0x80 && String.contains "$+<=>^`|~" (Char.chr c))
  || List.mem c [ 0xA2; 0xA3; 0xA4; 0xA5; 0xA6; 0xA8; 0xA9; 0xAC; 0xAE; 0xAF; 0xB0; 0xB1; 0xB4; 0xB8; 0xD7; 0xF7 ]
  || (c >= 0x2100 && c <= 0x2BFF)

let is_upper c = lower c <> c || (c >= 0x400 && c <= 0x42F)
let is_lower c = upper c <> c || c = 0xDF

let is_letter c =
  (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c = 0xAA || c = 0xB5 || c = 0xBA
  || (c >= 0xC0 && c <> 0xD7 && c <> 0xF7 && c >= 0xC0 && not (is_space c || is_digit c || is_punct c || is_symbol c || is_control c)
      && not (c >= 0x300 && c <= 0x36F) && not (c >= 0xFE00 && c <= 0xFE0F) && c <> 0xFEFF)

let is_mark c = (c >= 0x300 && c <= 0x36F) || (c >= 0x20D0 && c <= 0x20FF) || (c >= 0xFE20 && c <= 0xFE2F)

let category name : int -> bool =
  match name with
  | "L" -> is_letter
  | "Lu" -> fun c -> is_letter c && is_upper c
  | "Ll" -> fun c -> is_letter c && is_lower c
  | "Lt" -> fun _ -> false
  | "Lm" | "Lo" -> fun c -> is_letter c && not (is_upper c || is_lower c)
  | "M" | "Mn" -> is_mark
  | "Mc" | "Me" -> fun _ -> false
  | "N" | "Nd" -> is_digit
  | "Nl" | "No" -> fun c -> c = 0xB2 || c = 0xB3 || c = 0xB9 || (c >= 0xBC && c <= 0xBE)
  | "P" | "Pc" | "Pd" | "Ps" | "Pe" | "Pi" | "Pf" | "Po" -> (
    match name with
    | "P" -> is_punct
    | "Pc" -> fun c -> c = 0x5F || c = 0x203F || c = 0x2040
    | "Pd" -> fun c -> c = 0x2D || (c >= 0x2010 && c <= 0x2015)
    | "Ps" -> fun c -> c = 0x28 || c = 0x5B || c = 0x7B
    | "Pe" -> fun c -> c = 0x29 || c = 0x5D || c = 0x7D
    | "Pi" -> fun c -> c = 0xAB || c = 0x2018 || c = 0x201C
    | "Pf" -> fun c -> c = 0xBB || c = 0x2019 || c = 0x201D
    | _ -> fun c -> is_punct c && not (List.mem c [ 0x5F; 0x2D; 0x28; 0x5B; 0x7B; 0x29; 0x5D; 0x7D; 0xAB; 0xBB ]))
  | "Z" -> fun c -> is_space c
  | "Zs" -> fun c -> is_space c && c <> 0x2028 && c <> 0x2029
  | "Zl" -> fun c -> c = 0x2028
  | "Zp" -> fun c -> c = 0x2029
  | "S" | "Sm" | "Sc" | "Sk" | "So" -> is_symbol
  | "C" | "Cc" -> is_control
  | "Cf" | "Co" | "Cn" | "Cs" -> fun c -> c = 0xAD || c = 0xFEFF
  | _ when String.length name > 2 && String.sub name 0 2 = "Is" -> (
    (* a block *)
    match String.sub name 2 (String.length name - 2) with
    | "BasicLatin" -> fun c -> c < 0x80
    | "Latin-1Supplement" -> fun c -> c >= 0x80 && c < 0x100
    | "LatinExtended-A" -> fun c -> c >= 0x100 && c < 0x180
    | "Greek" | "GreekandCoptic" -> fun c -> c >= 0x370 && c < 0x400
    | "Cyrillic" -> fun c -> c >= 0x400 && c < 0x500
    | "Hebrew" -> fun c -> c >= 0x590 && c < 0x600
    | "Arabic" -> fun c -> c >= 0x600 && c < 0x700
    | "CJKUnifiedIdeographs" -> fun c -> c >= 0x4E00 && c < 0xA000
    | "Hiragana" -> fun c -> c >= 0x3040 && c < 0x30A0
    | "Katakana" -> fun c -> c >= 0x30A0 && c < 0x3100
    | b -> bad "the block %s is not known" b)
  | _ -> bad "the category %s is not known" name

let is_name_start c = is_letter c || c = 0x5F || c = 0x3A
let is_name_char c = is_name_start c || is_digit c || c = 0x2D || c = 0x2E || c = 0xB7 || is_mark c
let is_word c = not (is_punct c || is_space c || is_control c || c = 0x20 || c = 0x9 || c = 0xA || c = 0xD)

(* ---- the pattern ---- *)

type set = int -> bool

type node =
  | Set of set
  | Seq of node list
  | Alt of node list
  | Rep of node * int * int option * bool  (* min, max, greedy *)
  | Cap of int * node
  | Bol
  | Eol

type flags = { dot_all : bool; multi : bool; icase : bool }

let parse ~flags:(fl : flags) (p : int array) =
  let n = Array.length p in
  let i = ref 0 and groups = ref 0 in
  let peek () = if !i < n then p.(!i) else -1 in
  let eat () = let c = p.(!i) in incr i; c in
  let ch c = Char.code c in
  let fold s = if fl.icase then (fun c -> s c || s (lower c) || s (upper c)) else s in
  let single c = if fl.icase then (let l = lower c and u = upper c in fun x -> x = c || x = l || x = u || lower x = l) else fun x -> x = c in
  (* an escape after '\': a set *)
  let escape ~in_class =
    if !i >= n then bad "a pattern that ends in \\";
    let c = eat () in
    let cc = if c < 128 then Char.chr c else '\000' in
    match cc with
    | 'n' -> `One 0x0A
    | 'r' -> `One 0x0D
    | 't' -> `One 0x09
    | '\\' | '|' | '.' | '-' | '^' | '?' | '*' | '+' | '{' | '}' | '(' | ')' | '[' | ']' | '$' -> `One c
    | 's' -> `Set (fun x -> x = 0x20 || x = 0x9 || x = 0xA || x = 0xD)
    | 'S' -> `Set (fun x -> not (x = 0x20 || x = 0x9 || x = 0xA || x = 0xD))
    | 'd' -> `Set is_digit
    | 'D' -> `Set (fun x -> not (is_digit x))
    | 'w' -> `Set is_word
    | 'W' -> `Set (fun x -> not (is_word x))
    | 'i' -> `Set is_name_start
    | 'I' -> `Set (fun x -> not (is_name_start x))
    | 'c' -> `Set is_name_char
    | 'C' -> `Set (fun x -> not (is_name_char x))
    | 'p' | 'P' ->
      if peek () <> ch '{' then bad "\\p needs {";
      incr i;
      let b = Buffer.create 8 in
      while peek () <> ch '}' && peek () >= 0 do Buffer.add_char b (Char.chr (eat () land 0x7F)) done;
      if peek () <> ch '}' then bad "\\p{ not closed";
      incr i;
      let s = category (Buffer.contents b) in
      `Set (if cc = 'p' then s else fun x -> not (s x))
    | '1' .. '9' when not in_class -> bad "back-references (\\%c) are not taken: a match would be no longer linear" cc
    | _ -> bad "the escape \\%s is not XPath's" (if c < 128 then String.make 1 cc else "?")
  in
  let rec class_ () =
    (* after '[' *)
    let neg = peek () = ch '^' && (incr i; true) in
    let items = ref [] in
    let first = ref true in
    let rec loop () =
      let c = peek () in
      if c < 0 then bad "[ not closed"
      else if c = ch ']' && not !first then incr i
      else if c = ch '-' && !i + 1 < n && p.(!i + 1) = ch '[' && not !first then begin
        (* subtraction: [a-z-[aeiou]] *)
        i := !i + 2;
        let sub = class_ () in
        if peek () <> ch ']' then bad "a subtraction must end its class";
        incr i;
        let pos = !items in
        let pos_set x = List.exists (fun f -> f x) pos in
        items := [ (fun x -> pos_set x && not (sub x)) ]
      end
      else begin
        first := false;
        let lo =
          if c = ch '\\' then (incr i; escape ~in_class:true)
          else if c = ch '[' then bad "[ inside a class must be escaped"
          else (incr i; `One c)
        in
        (match lo with
         | `One a when peek () = ch '-' && !i + 1 < n && p.(!i + 1) <> ch ']' && p.(!i + 1) <> ch '[' ->
           incr i;
           let b = if peek () = ch '\\' then (incr i; match escape ~in_class:true with `One b -> b | `Set _ -> bad "a range to a class escape") else eat () in
           if b < a then bad "a range from a higher code point to a lower one";
           items := (fun x -> x >= a && x <= b) :: !items
         | `One a -> items := (fun x -> x = a) :: !items
         | `Set s -> items := s :: !items);
        loop ()
      end
    in
    loop ();
    let l = !items in
    let s x = List.exists (fun f -> f x) l in
    let s = if fl.icase then fold s else s in
    if neg then fun x -> not (s x) else s
  in
  let rec alt () =
    let first = seq () in
    if peek () = ch '|' then begin
      let l = ref [ first ] in
      while peek () = ch '|' do incr i; l := seq () :: !l done;
      Alt (List.rev !l)
    end
    else first
  and seq () =
    let l = ref [] in
    while (let c = peek () in c >= 0 && c <> ch '|' && c <> ch ')') do l := quant () :: !l done;
    Seq (List.rev !l)
  and quant () =
    let a = atom () in
    let rec more a =
      let q =
        match peek () with
        | c when c = ch '*' -> incr i; Some (0, None)
        | c when c = ch '+' -> incr i; Some (1, None)
        | c when c = ch '?' -> incr i; Some (0, Some 1)
        | c when c = ch '{' ->
          incr i;
          let num () =
            let v = ref 0 and d = ref 0 in
            while peek () >= ch '0' && peek () <= ch '9' do v := (!v * 10) + eat () - ch '0'; incr d; if !v > 100_000 then bad "a repetition past 100,000" done;
            if !d = 0 then None else Some !v
          in
          let lo = match num () with Some v -> v | None -> bad "{ without a number" in
          let hi = if peek () = ch ',' then (incr i; num ()) else Some lo in
          if peek () <> ch '}' then bad "{ not closed";
          incr i;
          (match hi with Some h when h < lo -> bad "{%d,%d}" lo h | _ -> ());
          Some (lo, hi)
        | _ -> None
      in
      match q with
      | None -> a
      | Some (lo, hi) ->
        let greedy = not (peek () = ch '?' && (incr i; true)) in
        more (Rep (a, lo, hi, greedy))
    in
    more a
  and atom () =
    let c = eat () in
    if c = ch '(' then begin
      if peek () = ch '?' then begin
        incr i;
        if peek () <> ch ':' then bad "(? other than (?: is not XPath's";
        incr i;
        let r = alt () in
        if peek () <> ch ')' then bad "( not closed";
        incr i;
        r
      end
      else begin
        incr groups;
        let k = !groups in
        let r = alt () in
        if peek () <> ch ')' then bad "( not closed";
        incr i;
        Cap (k, r)
      end
    end
    else if c = ch '[' then Set (class_ ())
    else if c = ch '.' then Set (if fl.dot_all then fun _ -> true else fun x -> x <> 0x0A && x <> 0x0D)
    else if c = ch '^' then Bol
    else if c = ch '$' then Eol
    else if c = ch '\\' then (match escape ~in_class:false with `One x -> Set (single x) | `Set s -> Set (fold s))
    else if c = ch '*' || c = ch '+' || c = ch '?' || c = ch '{' then bad "a quantifier with nothing before it"
    else if c = ch ')' then bad ") not opened"
    else if c = ch ']' || c = ch '}' then Set (single c)
    else Set (single c)
  in
  let r = alt () in
  if !i < n then bad ") not opened";
  r, !groups

(* ---- the program ---- *)

type ins = Char of set | Match | Jmp of int | Split of int * int | Save of int | IBol | IEol

let compile node =
  let code = ref [||] and len = ref 0 in
  let emit x =
    if !len >= Array.length !code then begin
      if !len >= max_program then bad "a pattern of more than %d steps" max_program;
      let c = Array.make (max 16 (2 * !len)) Match in
      Array.blit !code 0 c 0 !len;
      code := c
    end;
    !code.(!len) <- x;
    incr len;
    !len - 1
  in
  let patch k x = !code.(k) <- x in
  let rec gen = function
    | Set s -> ignore (emit (Char s))
    | Seq l -> List.iter gen l
    | Alt l ->
      let rec go = function
        | [] -> ()
        | [ a ] -> gen a
        | a :: rest ->
          let sp = emit (Split (0, 0)) in
          gen a;
          let j = emit (Jmp 0) in
          let b = !len in
          go rest;
          patch sp (Split (sp + 1, b));
          patch j (Jmp !len)
      in
      go l
    | Cap (k, r) -> ignore (emit (Save (2 * k))); gen r; ignore (emit (Save ((2 * k) + 1)))
    | Bol -> ignore (emit IBol)
    | Eol -> ignore (emit IEol)
    | Rep (a, lo, hi, greedy) -> (
      for _ = 1 to lo do gen a done;
      match hi with
      | None ->
        (* L: split body, out; body; jmp L *)
        let l = emit (Split (0, 0)) in
        gen a;
        ignore (emit (Jmp l));
        patch l (if greedy then Split (l + 1, !len) else Split (!len, l + 1))
      | Some h ->
        let outs = ref [] in
        for _ = lo + 1 to h do
          let sp = emit (Split (0, 0)) in
          outs := sp :: !outs;
          gen a
        done;
        List.iter (fun sp -> patch sp (if greedy then Split (sp + 1, !len) else Split (!len, sp + 1))) !outs)
  in
  gen node;
  ignore (emit Match);
  Array.sub !code 0 !len

type t = { prog : ins array; ngroups : int; multi : bool; literal : int array option; icase : bool }

let flags_of s =
  let dot_all = ref false and multi = ref false and icase = ref false and x = ref false and q = ref false in
  String.iter
    (function
      | 's' -> dot_all := true | 'm' -> multi := true | 'i' -> icase := true | 'x' -> x := true | 'q' -> q := true
      | c -> bad "the flag %C is not XPath's" c)
    s;
  { dot_all = !dot_all; multi = !multi; icase = !icase }, !x, !q

(* the compiled patterns, at most 256 and 1,000,000 units (a unit an instruction or a code point of a pattern):
   emptied when either passes *)
let cache : (string * string, t) Hashtbl.t = Hashtbl.create 16
let cache_units = ref 0
let max_cache_units = 1_000_000
let cache_lock = Mutex.create ()

let make ?(flags = "") pattern =
  match Mutex.protect cache_lock (fun () -> Hashtbl.find_opt cache (pattern, flags)) with
  | Some r -> r
  | None ->
    let fl, x, q = flags_of flags in
    if String.length pattern > 65_536 then bad "a pattern of more than 65,536 bytes";
    let cps, _ = decode pattern in
    let r =
      if q then { prog = [||]; ngroups = 0; multi = false; literal = Some cps; icase = fl.icase }
      else begin
        let cps =
          if x then begin
            (* whitespace dropped but in classes *)
            let depth = ref 0 in
            Array.of_list
              (List.filter
                 (fun c -> if c = Char.code '[' then incr depth else if c = Char.code ']' then decr depth; !depth > 0 || not (c = 0x20 || c = 0x9 || c = 0xA || c = 0xD))
                 (Array.to_list cps))
          end
          else cps
        in
        let node, ng = parse ~flags:fl cps in
        { prog = compile node; ngroups = ng; multi = fl.multi; literal = None; icase = fl.icase }
      end
    in
    let units = Array.length r.prog + Array.length cps + (match r.literal with Some l -> Array.length l | None -> 0) in
    Mutex.protect cache_lock (fun () ->
        if Hashtbl.length cache >= 256 || !cache_units + units > max_cache_units then (Hashtbl.reset cache; cache_units := 0);
        if not (Hashtbl.mem cache (pattern, flags)) then (Hashtbl.replace cache (pattern, flags) r; cache_units := !cache_units + units));
    r

exception Budget

(* the work of a search, in units: a thread added or stepped is one, a capture array copied its length, a code point
   compared one. A search given a budget (units left) raises Budget past it. *)

(* the first match at or after [from] in the code points [s]: Some (start, end, captures (2 per group, -1 if none)) *)
let search ?budget (r : t) (s : int array) from =
  let n = Array.length s in
  let left = match budget with Some b -> b | None -> ref max_int in
  let spend k = left := !left - k; if !left < 0 then raise Budget in
  match r.literal with
  | Some lit ->
    let m = Array.length lit in
    let eq a b = if r.icase then lower a = lower b else a = b in
    (* the first mismatch ends a start *)
    let same k = let j = ref 0 in while !j < m && eq s.(k + !j) lit.(!j) do incr j done; spend (!j + 1); !j = m in
    let rec at k = if k + m > n then None else if same k then Some (k, k + m, [||]) else at (k + 1) in
    at from
  | None ->
    let prog = r.prog in
    let np = Array.length prog in
    let nsave = 2 * (r.ngroups + 1) in
    (* threads: pc and captures; a list per step, in priority order *)
    let mark = Array.make np (-1) in
    let clist = ref [] and nlist = ref [] in
    let result = ref None in
    let rec add list step pc caps =
      if mark.(pc) <> step then begin
        mark.(pc) <- step;
        spend 1;
        match prog.(pc) with
        | Jmp t -> add list step t caps
        | Split (a, b) -> add list step a caps; add list step b caps
        | Save k ->
          spend nsave;
          let c = Array.copy caps in
          if k < nsave then c.(k) <- step;
          add list step (pc + 1) c
        | IBol ->
          if step = 0 || (r.multi && (s.(step - 1) = 0x0A)) then add list step (pc + 1) caps
        | IEol ->
          if step = n || (r.multi && s.(step) = 0x0A) then add list step (pc + 1) caps
        | Char _ | Match -> list := (pc, caps) :: !list
      end
    in
    let step_id = ref from in
    let start_caps () = let c = Array.make nsave (-1) in c.(0) <- !step_id; c in
    add clist !step_id 0 (start_caps ());
    clist := List.rev !clist;
    let fin = ref false in
    while not !fin do
      let pos = !step_id in
      nlist := [];
      let cut = ref false in
      (* mark for the next step: positions are distinct per step *)
      List.iter
        (fun (pc, caps) ->
          spend 1;
          if not !cut then
            match prog.(pc) with
            | Match ->
              let c = Array.copy caps in
              c.(1) <- pos;
              result := Some c;
              cut := true
            | Char set -> if pos < n && set s.(pos) then add nlist (pos + 1) (pc + 1) caps
            | _ -> ())
        !clist;
      if pos >= n then fin := true
      else begin
        let next = List.rev !nlist in
        (* a new thread at the next position, lowest priority, while nothing matched *)
        step_id := pos + 1;
        let next =
          if !result = None then begin
            let extra = ref [] in
            add extra (pos + 1) 0 (start_caps ());
            next @ List.rev !extra
          end
          else next
        in
        clist := next;
        (* no thread left: done once a match is found; else the next position seeds one *)
        if next = [] && !result <> None then fin := true
      end
    done;
    Option.map (fun c -> c.(0), c.(1), c) !result

let matches r subject = let s, _ = decode subject in search r s 0 <> None

(* REPLACE: every match replaced, $n its group n, \$ and \\ themselves *)
let replace r subject repl =
  let s, offs = decode subject in
  let n = Array.length s in
  let b = Buffer.create (String.length subject) in
  let sub a z = Buffer.add_string b (String.sub subject offs.(a) (offs.(z) - offs.(a))) in
  let ng = r.ngroups in
  let add_repl caps =
    let m = String.length repl in
    let i = ref 0 in
    while !i < m do
      (match repl.[!i] with
       | '\\' ->
         if !i + 1 < m && (repl.[!i + 1] = '$' || repl.[!i + 1] = '\\') then (Buffer.add_char b repl.[!i + 1]; incr i)
         else bad "a \\ in a replacement that escapes neither $ nor \\"
       | '$' ->
         if !i + 1 >= m || repl.[!i + 1] < '0' || repl.[!i + 1] > '9' then bad "a $ in a replacement without a group's number";
         (* as many digits as name a group *)
         let k = ref (Char.code repl.[!i + 1] - 48) in
         incr i;
         while !i + 1 < m && repl.[!i + 1] >= '0' && repl.[!i + 1] <= '9' && (!k * 10) + Char.code repl.[!i + 1] - 48 <= ng do
           k := (!k * 10) + Char.code repl.[!i + 1] - 48;
           incr i
         done;
         if !k <= ng && Array.length caps > (2 * !k) + 1 && caps.(2 * !k) >= 0 && caps.((2 * !k) + 1) >= 0 then sub caps.(2 * !k) caps.((2 * !k) + 1)
       | c -> Buffer.add_char b c);
      incr i
    done
  in
  let rec go from =
    match search r s from with
    | None -> sub from n
    | Some (a, z, caps) ->
      if a = z then bad "a pattern that matches the empty string (REPLACE refuses it: XPath's FORX0003)";
      sub from a;
      if r.literal <> None then Buffer.add_string b repl else add_repl caps;
      go z
  in
  go 0;
  Buffer.contents b
