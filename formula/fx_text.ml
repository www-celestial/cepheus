(* The text functions (OpenFormula, ODF 1.3 Part 4, 6.20) and Excel's CONCAT, TEXTJOIN, TEXTBEFORE, TEXTAFTER and
   TEXTSPLIT (Microsoft's pages, semantics only), category "text".

   Positions and lengths count characters (Unicode code points, UTF-8 in the database), not bytes: LEN("Écran") is 5.
   Excel counts UTF-16 units; the two agree on every character of the Basic Multilingual Plane, and a character past
   it (an emoji) is one here where Excel counts two.

   TEXT, FIXED and DOLLAR read English format codes (0 # ? , . % E+ "literal" \ and the date codes y m d h s AM/PM),
   and print the names and signs of the database's language (Fx_names). *)

open Fx_value

let reg ?volatile name ~min ~max impl = Fx_lib.register ?volatile name ~category:"text" ~min ~max impl
let lifted name ~min ~max f = reg name ~min ~max (Lifted f)

let arg_opt args i = match List.nth_opt args i with Some Blank | None -> None | v -> v
(* an argument as text, to be taken apart into characters: a text function's work is linear in the texts it reads *)
let str c v = let s = to_text c.env.zone v in letters c (String.length s); s

let sub_chars cs i n = String.concat "" (Array.to_list (Array.sub cs i n))

(* ---- numbers as text ---- *)

(* the most decimals FIXED and DOLLAR write, as Excel's (127): more is #VALUE! *)
let max_decimals = 127

(* |n| rounded at [dec] decimals: its integer digits and its [dec] decimal digits (dec >= 0) *)
let digits n dec =
  if dec > max_decimals then raise (E e_value);
  match Fx_math.round_num Fx_math.Half n dec with
  | I i -> string_of_int (abs i), String.make dec '0'
  | M (u, s) ->
    let a = abs u in
    let ip = string_of_int (a / pow10.(s)) and fp = Printf.sprintf "%0*d" s (a mod pow10.(s)) in
    let fp = if s = 0 then "" else fp in
    ip, if String.length fp >= dec then String.sub fp 0 dec else fp ^ String.make (dec - String.length fp) '0'
  | F f -> (
    let s = Printf.sprintf "%.*f" dec (Float.abs f) in
    match String.index_opt s '.' with Some k -> String.sub s 0 k, String.sub s (k + 1) (String.length s - k - 1) | None -> s, "")
  | D _ -> raise (E e_value)

let group sep s =
  let n = String.length s in
  if n <= 3 then s
  else
    let b = Buffer.create (n + (n / 3 * String.length sep)) in
    String.iteri (fun i ch -> if i > 0 && (n - i) mod 3 = 0 then Buffer.add_string b sep; Buffer.add_char b ch) s;
    Buffer.contents b

let is_neg = function I i -> i < 0 | F f -> f < 0. | M (u, _) -> u < 0 | D _ -> false

(* a number rounded at [dec] decimals (left of the point when negative), grouped or not, in a language *)
let fixed names n dec grouped =
  let n = if dec < 0 then Fx_math.round_num Fx_math.Half n dec else n in
  let d = max dec 0 in
  let ip, fp = digits n d in
  let zero = String.for_all (fun c -> c = '0') (ip ^ fp) in
  let ip = if grouped then group names.Fx_names.group ip else ip in
  (if is_neg n && not zero then "-" else ""), ip ^ (if d > 0 then names.decimal ^ fp else "")

(* ---- TEXT's format codes ---- *)

type piece = Lit of string | Code of string

(* the character (its UTF-8 bytes) at byte i of s *)
let char_at s i =
  let k = match Char.code s.[i] with c when c < 0xC0 -> 1 | c when c < 0xE0 -> 2 | c when c < 0xF0 -> 3 | _ -> 4 in
  String.sub s i (min k (String.length s - i))

(* a format's sections (; apart), each its pieces: literals (quoted, escaped, or any other character) and codes *)
let sections fmt =
  let n = String.length fmt in
  let secs = ref [] and cur = ref [] in
  let i = ref 0 in
  let lit s = cur := Lit s :: !cur in
  while !i < n do
    let ch = fmt.[!i] in
    (match ch with
     | ';' -> secs := List.rev !cur :: !secs; cur := []; incr i
     | '"' ->
       let j = (match String.index_from_opt fmt (!i + 1) '"' with Some j -> j | None -> n) in
       lit (String.sub fmt (!i + 1) (max 0 (min j n - !i - 1)));
       i := j + 1
     | '\\' -> if !i + 1 < n then (let c = char_at fmt (!i + 1) in lit c; i := !i + 1 + String.length c) else incr i
     | '_' -> lit " "; i := !i + 2
     | '*' -> i := !i + 2
     | '[' -> (match String.index_from_opt fmt !i ']' with Some j -> i := j + 1 | None -> i := n)
     | '0' | '#' | '?' | ',' | '.' | '%' | '@' -> cur := Code (String.make 1 ch) :: !cur; incr i
     | 'E' | 'e' when !i + 1 < n && (fmt.[!i + 1] = '+' || fmt.[!i + 1] = '-') -> cur := Code (String.sub fmt !i 2) :: !cur; i := !i + 2
     | 'y' | 'Y' | 'm' | 'M' | 'd' | 'D' | 'h' | 'H' | 's' | 'S' ->
       let j = ref !i in
       while !j < n && Char.lowercase_ascii fmt.[!j] = Char.lowercase_ascii ch do incr j done;
       cur := Code (String.lowercase_ascii (String.sub fmt !i (!j - !i))) :: !cur;
       i := !j
     | 'A' | 'a' when !i + 4 < n && String.uppercase_ascii (String.sub fmt !i 5) = "AM/PM" -> cur := Code "AM/PM" :: !cur; i := !i + 5
     | 'A' | 'a' when !i + 2 < n && String.uppercase_ascii (String.sub fmt !i 3) = "A/P" -> cur := Code "A/P" :: !cur; i := !i + 3
     | _ -> let c = char_at fmt !i in lit c; i := !i + String.length c)
  done;
  List.rev (List.rev !cur :: !secs)

let is_date_section sec =
  List.exists (function Code c -> (match c.[0] with 'y' | 'm' | 'd' | 'h' | 's' -> true | _ -> c = "AM/PM" || c = "A/P") | Lit _ -> false) sec

let pad2 n = Printf.sprintf "%02d" n

let format_date names zone v sec =
  let days, ms = day_time zone v in
  let y, mo, d = Zone.civil_from_days days in
  let ampm = List.exists (function Code ("AM/PM" | "A/P") -> true | _ -> false) sec in
  let hour = ms / 3_600_000 and minute = ms / 60_000 mod 60 in
  let second = ms / 1000 mod 60 in
  let h12 = let h = hour mod 12 in if h = 0 then 12 else h in
  let arr = Array.of_list sec in
  let n = Array.length arr in
  (* m is minutes after an hour code or before a second code *)
  let minute_at i =
    let rec back j = j >= 0 && (match arr.(j) with Code c when c.[0] = 'h' -> true | Code _ -> false | Lit _ -> back (j - 1)) in
    let rec fwd j = j < n && (match arr.(j) with Code c when c.[0] = 's' -> true | Code _ -> false | Lit _ -> fwd (j + 1)) in
    back (i - 1) || fwd (i + 1)
  in
  let b = Buffer.create 32 in
  Array.iteri
    (fun i p ->
      match p with
      | Lit s -> Buffer.add_string b s
      | Code c -> (
        let len = String.length c in
        match c.[0] with
        | 'y' -> Buffer.add_string b (if len <= 2 then pad2 (abs y mod 100) else Printf.sprintf "%04d" y)
        | 'm' when len <= 2 && minute_at i -> Buffer.add_string b (if len = 2 then pad2 minute else string_of_int minute)
        | 'm' ->
          Buffer.add_string b
            (match len with
             | 1 -> string_of_int mo
             | 2 -> pad2 mo
             | 3 -> names.Fx_names.months_short.(mo - 1)
             | 4 -> names.months.(mo - 1)
             | _ -> (chars names.months.(mo - 1)).(0))
        | 'd' ->
          let wd = Zone.fmod (days + 4) 7 in
          Buffer.add_string b
            (match len with 1 -> string_of_int d | 2 -> pad2 d | 3 -> names.days_short.(wd) | _ -> names.days.(wd))
        | 'h' -> let h = if ampm then h12 else hour in Buffer.add_string b (if len >= 2 then pad2 h else string_of_int h)
        | 's' -> Buffer.add_string b (if len >= 2 then pad2 second else string_of_int second)
        | _ when c = "AM/PM" -> Buffer.add_string b (if hour < 12 then names.am else names.pm)
        | _ when c = "A/P" -> Buffer.add_string b (if hour < 12 then "A" else "P")
        | '.' -> Buffer.add_string b names.decimal
        | _ -> Buffer.add_string b c))
    arr;
  Buffer.contents b

(* a number by a section of digit codes; [signed]: a minus before a negative (a section of its own drops it) *)
let format_number names n sec ~signed =
  let codes = List.filter_map (function Code c -> Some c | Lit _ -> None) sec in
  let pct = List.length (List.filter (( = ) "%") codes) in
  let n = if pct > 0 then mul n (I (pow10.(min 18 (2 * pct)))) else n in
  (* the digit codes: integer part, decimal part, exponent *)
  let first = ref (-1) and last = ref (-1) in
  List.iteri (fun i p -> match p with Code ("0" | "#" | "?") -> (if !first < 0 then first := i); last := i | _ -> ()) sec;
  let before = List.filteri (fun i _ -> i < !first) sec and after = List.filteri (fun i _ -> !last >= 0 && i > !last) sec in
  let body = List.filteri (fun i _ -> i >= !first && i <= !last) sec in
  let lits l = String.concat "" (List.map (function Lit s -> s | Code "%" -> "%" | Code "," -> "" | Code "." -> names.Fx_names.decimal | Code _ -> "") l) in
  if !first < 0 then (if signed && is_neg n then "-" else "") ^ lits sec
  else
    let rec split_at_dot acc = function
      | Code "." :: rest -> List.rev acc, rest, true
      | p :: rest -> split_at_dot (p :: acc) rest
      | [] -> List.rev acc, [], false
    in
    let ipart, rest, has_dot = split_at_dot [] body in
    let rec split_exp acc = function
      | Code e :: rest when String.length e = 2 && (e.[0] = 'E' || e.[0] = 'e') -> List.rev acc, Some (e.[1] = '+', List.length (List.filter (function Code ("0" | "#" | "?") -> true | _ -> false) rest))
      | p :: rest -> split_exp (p :: acc) rest
      | [] -> List.rev acc, None
    in
    let fpart, exp = split_exp [] rest in
    let ipart, exp = if exp = None && not has_dot then (let i, e = split_exp [] ipart in i, e) else ipart, exp in
    let is_digit = function Code ("0" | "#" | "?") -> true | _ -> false in
    let min_int = List.length (List.filter (( = ) (Code "0")) ipart) in
    let grouped = List.exists (( = ) (Code ",")) ipart && List.length (List.filter is_digit ipart) > 0 in
    (* commas after the last integer digit code scale by a thousand each *)
    let trailing = let rec count = function Code "," :: r -> 1 + count r | _ -> 0 in if exp <> None then 0 else count after in
    let n = if trailing > 0 then (match n with I i -> F (float_of_int i /. (1000. ** float_of_int trailing)) | n -> F (to_float n /. (1000. ** float_of_int trailing))) else n in
    let fdig = List.filter is_digit fpart in
    let fmax = List.length fdig in
    let fmin = let rec go i k = function [] -> k | Code "0" :: r -> go (i + 1) (i + 1) r | _ :: r -> go (i + 1) k r in go 0 0 fdig in
    let neg = is_neg n in
    let mant, exp_text =
      match exp with
      | None -> n, ""
      | Some (plus, ed) ->
        let f = Float.abs (to_float n) in
        let ints = max 1 (List.length (List.filter is_digit ipart)) in
        let m, e =
          if f = 0. then 0., 0
          else
            let e = int_of_float (Float.floor (Float.log10 f)) - (ints - 1) in
            let m = f /. (10. ** float_of_int e) in
            (* the mantissa rounded may carry into one more digit *)
            let r = match Fx_math.round_num Fx_math.Half (F m) fmax with F r -> r | _ -> m in
            if r >= 10. ** float_of_int ints then m /. 10., e + 1 else m, e
        in
        F m, Printf.sprintf "E%s%0*d" (if e < 0 then "-" else if plus then "+" else "") (max 1 ed) (abs e)
    in
    let ip, fp = digits mant fmax in
    let fp =
      let k = ref (String.length fp) in
      while !k > fmin && fp.[!k - 1] = '0' do decr k done;
      String.sub fp 0 !k
    in
    let ip = if ip = "0" && min_int = 0 then "" else ip in
    let ip = if String.length ip < min_int then String.make (min_int - String.length ip) '0' ^ ip else ip in
    let ip = if grouped then group names.group ip else ip in
    let zero = String.for_all (fun c -> c = '0') (ip ^ fp) in
    (if signed && neg && not zero then "-" else "")
    ^ lits before ^ ip
    ^ (if has_dot then names.decimal ^ fp else "")
    ^ exp_text ^ lits after

let neg_abs n = match n with I i -> I (abs i) | F f -> F (Float.abs f) | M (u, s) -> M (abs u, s) | D d -> D d

let text_of names zone v fmt =
  let secs = sections fmt in
  let pick k = List.nth_opt secs k in
  match v with
  | Val (Text s, _) -> (
    let at sec = String.concat "" (List.map (function Lit l -> l | Code "@" -> s | Code c -> c) sec) in
    match pick 3 with
    | Some sec -> at sec
    | None -> (match secs with [ sec ] when List.mem (Code "@") sec -> at sec | _ -> s))
  | Val (Bool b, _) -> if b then "TRUE" else "FALSE"
  | Blank | Val ((Int _ | Float _ | Money _ | Date _), _) ->
    (* a Date given to a number format: its local day and time as a count of days since 1970-01-01 *)
    let n = match v with Blank -> I 0 | Val (Date _, _) -> let d, ms = day_time zone v in F (float_of_int d +. (float_of_int ms /. 86_400_000.)) | v -> to_num v in
    if String.uppercase_ascii (String.trim fmt) = "GENERAL" || fmt = "" then to_text zone v
    else
      let neg = is_neg n and zero = to_float n = 0. in
      let sec, signed, n =
        match secs with
        | [ s ] -> s, true, n
        | [ p; m ] -> if neg then m, false, neg_abs n else p, true, n
        | p :: m :: z :: _ -> if zero then z, true, n else if neg then m, false, neg_abs n else p, true, n
        | [] -> [], true, n
      in
      if is_date_section sec then format_date names zone (match v with Val (Date _, _) -> v | _ -> of_num n) sec
      else format_number names n sec ~signed
  | Err e -> raise (E e)
  | Val (Link _, _) | Arr _ | Fn _ -> raise (E e_value)

(* ---- searching ---- *)

(* every position at or after [from] (0-based) where [pat]'s characters stand in [cs], overlapping ones too, in
   order: Knuth, Morris and Pratt's search, linear in [cs] and [pat] whatever they hold (Knuth, Morris, Pratt, "Fast
   pattern matching in strings", SIAM J. Comput. 6(2), 1977) *)
let find_all pat cs from =
  let n = Array.length cs and m = Array.length pat in
  if m = 0 then List.init (max 0 (n - from + 1)) (fun i -> from + i)
  else begin
    (* fail.(j): the length of the longest proper border of pat.(0..j) *)
    let fail = Array.make m 0 in
    let k = ref 0 in
    for j = 1 to m - 1 do
      while !k > 0 && pat.(j) <> pat.(!k) do k := fail.(!k - 1) done;
      if pat.(j) = pat.(!k) then incr k;
      fail.(j) <- !k
    done;
    let found = ref [] and q = ref 0 in
    for i = max 0 from to n - 1 do
      while !q > 0 && cs.(i) <> pat.(!q) do q := fail.(!q - 1) done;
      if cs.(i) = pat.(!q) then incr q;
      if !q = m then (found := (i - m + 1) :: !found; q := fail.(m - 1))
    done;
    List.rev !found
  end

(* the first position at or after [from] (0-based) where [pat]'s characters stand in [cs], exactly *)
let find_chars c pat cs from =
  let n = Array.length cs and m = Array.length pat in
  steps c (n + m);
  if from > n then None else if m = 0 then Some from else match find_all pat cs from with i :: _ -> Some i | [] -> None

(* the first position where a wildcard pattern (Fx_criteria's tokens) matches a run of the folded text: the pattern
   as an automaton of its tokens, run once over the text from each start at a time (Thompson's construction, as the
   regex engine), each state keeping the leftmost start that reached it; time the text's length times the pattern's,
   charged a position at a time, memory the pattern's *)
let search_chars c toks cs from =
  let n = Array.length cs and m = Array.length toks in
  let none = max_int in
  let cur = ref (Array.make (m + 1) none) and nxt = ref (Array.make (m + 1) none) in
  let best = ref none in
  (* the states reached without reading a character: a star may match nothing *)
  let close a = for j = 0 to m - 1 do if a.(j) < none && toks.(j) = Fx_criteria.Star && a.(j) < a.(j + 1) then a.(j + 1) <- a.(j) done in
  let live a = let r = ref false in for j = 0 to m do if a.(j) < !best then r := true done; !r in
  let i = ref (max 0 from) in
  if from > n then None
  else begin
    let continue = ref true in
    while !continue do
      steps c (m + 1);
      let a = !cur in
      if !i < a.(0) then a.(0) <- !i;
      close a;
      if a.(m) < !best then best := a.(m);
      if !i >= n || (not (live a) && !best < none) then continue := false
      else begin
        let b = !nxt in
        Array.fill b 0 (m + 1) none;
        let ch = cs.(!i) in
        for j = 0 to m - 1 do
          let s = a.(j) in
          if s < none then
            match toks.(j) with
            | Fx_criteria.Star -> if s < b.(j) then b.(j) <- s
            | One -> if s < b.(j + 1) then b.(j + 1) <- s
            | Ch x -> if x = ch && s < b.(j + 1) then b.(j + 1) <- s
        done;
        nxt := a;
        cur := b;
        incr i
      end
    done;
    if !best < none then Some !best else None
  end

(* ---- TEXTBEFORE, TEXTAFTER, TEXTSPLIT ---- *)

(* the delimiters (a text or an array of texts) found in a text: each occurrence's start and end, in characters, the
   first delimiter of the list that stands at a position taken there. Each delimiter's positions found once (linear),
   then one pass: the text's length times the delimiters', charged first. *)
let occurrences c cs delims ~fold_case =
  let cs = if fold_case then Array.map fold cs else cs in
  let ds = List.filter (fun d -> Array.length d > 0) (List.map (fun d -> let d = chars d in if fold_case then Array.map fold d else d) delims) in
  let n = Array.length cs in
  work c (float_of_int (n + 1) *. float_of_int (List.length ds + 1));
  List.iter (fun d -> steps c (Array.length d)) ds;
  let at = Array.of_list (List.map (fun d -> ref (find_all d cs 0), Array.length d) ds) in
  let found = ref [] in
  let i = ref 0 in
  while !i <= n do
    let hit =
      Array.fold_left
        (fun hit (pos, m) ->
          while (match !pos with p :: _ -> p < !i | [] -> false) do pos := List.tl !pos done;
          match hit, !pos with None, p :: _ when p = !i -> Some m | _ -> hit)
        None at
    in
    (match hit with Some m -> found := (!i, !i + m) :: !found; i := !i + m | None -> incr i)
  done;
  List.rev !found

let delimiters c v = match v with Arr a -> Array.to_list (Array.map (str c) a.cells) | v -> [ str c v ]

let before_after ~before c args =
  let t = str c (List.hd args) in
  let delims = delimiters c (List.nth args 1) in
  let inst = match arg_opt args 2 with Some v -> int_of v | None -> 1 in
  let fold_case = match arg_opt args 3 with Some v -> int_of v = 1 | None -> false in
  let match_end = match arg_opt args 4 with Some v -> to_bool v | None -> false in
  let cs = chars t in
  let n = Array.length cs in
  if inst = 0 || abs inst > n + 1 then Err e_value
  else if List.for_all (( = ) "") delims then
    (* an empty delimiter: at the start (or the end when counted from it) *)
    let at = if inst > 0 then 0 else n in
    text (if before then sub_chars cs 0 at else sub_chars cs at (n - at))
  else
    let occ = occurrences c cs delims ~fold_case in
    let occ = if match_end then (if inst > 0 then occ @ [ (n, n) ] else (0, 0) :: occ) else occ in
    let k = List.length occ in
    let pick = if inst > 0 then inst - 1 else k + inst in
    if pick < 0 || pick >= k then (match List.nth_opt args 5 with Some v -> v | None -> Err e_na)
    else
      let s, e = List.nth occ pick in
      text (if before then sub_chars cs 0 s else sub_chars cs e (n - e))

let textsplit c args =
  let t = str c (List.hd args) in
  let cdel = match arg_opt args 1 with Some v -> delimiters c v | None -> [] in
  let rdel = match arg_opt args 2 with Some v -> delimiters c v | None -> [] in
  let ignore_empty = match arg_opt args 3 with Some v -> to_bool v | None -> false in
  let fold_case = match arg_opt args 4 with Some v -> int_of v = 1 | None -> false in
  let pad = match List.nth_opt args 5 with Some v -> v | None -> Err e_na in
  if cdel = [] && rdel = [] then Err e_value
  else
    let split s delims =
      let cs = chars s in
      let occ = occurrences c cs delims ~fold_case in
      let parts, last = List.fold_left (fun (acc, from) (st, en) -> sub_chars cs from (st - from) :: acc, en) ([], 0) occ in
      let parts = List.rev (sub_chars cs last (Array.length cs - last) :: parts) in
      if ignore_empty then List.filter (( <> ) "") parts else parts
    in
    let rows = if rdel = [] then [ t ] else split t rdel in
    let rows = List.map (fun r -> if cdel = [] then [ r ] else split r cdel) rows in
    let rows = if ignore_empty then List.filter (( <> ) []) rows else rows in
    let cols = List.fold_left (fun m r -> max m (List.length r)) 0 rows in
    let nrows = List.length rows in
    if nrows = 0 || cols = 0 then Err e_calc
    else begin
      room c nrows cols;
      let cells = Array.make (nrows * cols) pad in
      List.iteri (fun i r -> List.iteri (fun j s -> cells.((i * cols) + j) <- text s) r) rows;
      Arr { rows = nrows; cols; cells }
    end

(* ---- CHAR and CODE: Windows-1252 for 128 to 159, as Excel on Windows ---- *)

let cp1252 =
  [| 0x20AC; 0x81; 0x201A; 0x0192; 0x201E; 0x2026; 0x2020; 0x2021; 0x02C6; 0x2030; 0x0160; 0x2039; 0x0152; 0x8D; 0x017D; 0x8F;
     0x90; 0x2018; 0x2019; 0x201C; 0x201D; 0x2022; 0x2013; 0x2014; 0x02DC; 0x2122; 0x0161; 0x203A; 0x0153; 0x9D; 0x017E; 0x0178 |]

let () =
  (* full-width forms (U+FF01 to U+FF5E, U+3000) to their ASCII, and back *)
  let width name ~to_half =
    lifted name ~min:1 ~max:1 (fun c -> function
      | [ v ] ->
        text
          (map_codes
             (fun k ->
               if to_half then (if k >= 0xFF01 && k <= 0xFF5E then k - 0xFEE0 else if k = 0x3000 then 0x20 else k)
               else if k >= 0x21 && k <= 0x7E then k + 0xFEE0
               else if k = 0x20 then 0x3000
               else k)
             (str c v))
      | _ -> Err e_value)
  in
  width "ASC" ~to_half:true;
  width "JIS" ~to_half:false;
  lifted "CHAR" ~min:1 ~max:1 (fun _ -> function
    | [ v ] -> let n = int_of v in if n < 1 || n > 255 then Err e_value else text (of_code (if n >= 128 && n < 160 then cp1252.(n - 128) else n))
    | _ -> Err e_value);
  lifted "CODE" ~min:1 ~max:1 (fun c -> function
    | [ v ] -> (
      let s = str c v in
      if s = "" then Err e_value
      else
        let k = code_of (chars s).(0) in
        match Array.find_index (( = ) k) cp1252 with Some i when k >= 0x100 || k = 0x81 -> int (128 + i) | _ -> int k)
    | _ -> Err e_value);
  lifted "CLEAN" ~min:1 ~max:1 (fun c -> function
    | [ v ] -> text (String.concat "" (List.filter (fun ch -> code_of ch >= 32) (Array.to_list (chars (str c v)))))
    | _ -> Err e_value);
  lifted "CONCATENATE" ~min:1 ~max:Fx_lib.many (fun c args -> let parts = List.map (str c) args in text (String.concat "" parts));
  reg "CONCAT" ~min:1 ~max:Fx_lib.many
    (Strict (fun c args ->
         try
           let b = Buffer.create 64 in
           List.iter (fun v -> Array.iter (fun x -> Buffer.add_string b (str c x); if Buffer.length b > max_text then raise (E e_value)) (cells_of v)) args;
           text (Buffer.contents b)
         with E e -> Err e));
  reg "TEXTJOIN" ~min:3 ~max:Fx_lib.many
    (Strict (fun c -> function
       | d :: ign :: rest -> (
         try
           let ds = Array.map (str c) (cells_of d) in
           let ign = to_bool ign in
           let parts = List.concat_map (fun v -> List.map (str c) (Array.to_list (cells_of v))) rest in
           let parts = if ign then List.filter (( <> ) "") parts else parts in
           let b = Buffer.create 64 in
           List.iteri
             (fun i p ->
               if i > 0 && Array.length ds > 0 then Buffer.add_string b ds.((i - 1) mod Array.length ds);
               Buffer.add_string b p;
               if Buffer.length b > max_text then raise (E e_value))
             parts;
           text (Buffer.contents b)
         with E e -> Err e)
       | _ -> Err e_value));
  lifted "DOLLAR" ~min:1 ~max:2 (fun c args ->
      let n = to_num (List.hd args) in
      let dec = match arg_opt args 1 with Some v -> int_of v | None -> 2 in
      let names = Fx_names.of_language c.env.language in
      let sign, body = fixed names n dec true in
      text
        (if c.env.language = "fr" then sign ^ body ^ "\xC2\xA0\xE2\x82\xAC"
         else if sign = "-" then "($" ^ body ^ ")"
         else "$" ^ body));
  lifted "EXACT" ~min:2 ~max:2 (fun c -> function [ a; b ] -> let x = str c a in let y = str c b in bool (x = y) | _ -> Err e_value);
  lifted "FIND" ~min:2 ~max:3 (fun c args ->
      let pat = chars (str c (List.hd args)) and cs = chars (str c (List.nth args 1)) in
      let from = match arg_opt args 2 with Some v -> int_of v | None -> 1 in
      if from < 1 then Err e_value else match find_chars c pat cs (from - 1) with Some i -> int (i + 1) | None -> Err e_value);
  lifted "SEARCH" ~min:2 ~max:3 (fun c args ->
      let toks = Fx_criteria.pattern c (str c (List.hd args)) and s = str c (List.nth args 1) in
      letters c (2 * String.length s);
      let cs = Array.map fold (chars s) in
      let from = match arg_opt args 2 with Some v -> int_of v | None -> 1 in
      if from < 1 then Err e_value else match search_chars c toks cs (from - 1) with Some i -> int (i + 1) | None -> Err e_value);
  lifted "FIXED" ~min:1 ~max:3 (fun c args ->
      let n = to_num (List.hd args) in
      let dec = match arg_opt args 1 with Some v -> int_of v | None -> 2 in
      let no_commas = match arg_opt args 2 with Some v -> to_bool v | None -> false in
      let sign, body = fixed (Fx_names.of_language c.env.language) n dec (not no_commas) in
      text (sign ^ body));
  let side name left =
    lifted name ~min:1 ~max:2 (fun c args ->
        let cs = chars (str c (List.hd args)) in
        let k = match arg_opt args 1 with Some v -> int_of v | None -> 1 in
        if k < 0 then Err e_value
        else
          let k = min k (Array.length cs) in
          text (if left then sub_chars cs 0 k else sub_chars cs (Array.length cs - k) k))
  in
  side "LEFT" true;
  side "RIGHT" false;
  lifted "LEN" ~min:1 ~max:1 (fun c -> function [ v ] -> int (Array.length (chars (str c v))) | _ -> Err e_value);
  lifted "LOWER" ~min:1 ~max:1 (fun c -> function [ v ] -> text (lower (str c v)) | _ -> Err e_value);
  lifted "UPPER" ~min:1 ~max:1 (fun c -> function [ v ] -> text (upper (str c v)) | _ -> Err e_value);
  lifted "MID" ~min:3 ~max:3 (fun c -> function
    | [ v; s; k ] ->
      let cs = chars (str c v) in
      let s = int_of s in
      let k = int_of k in
      if s < 1 || k < 0 then Err e_value
      else
        let n = Array.length cs in
        let st = min (s - 1) n in
        text (sub_chars cs st (min k (n - st)))
    | _ -> Err e_value);
  lifted "PROPER" ~min:1 ~max:1 (fun c -> function
    | [ v ] ->
      let prev_letter = ref false in
      let b = Buffer.create 32 in
      Array.iter
        (fun ch ->
          let k = code_of ch in
          let is_letter = upper_code k <> lower_code k || (k >= 0xDF && k <= 0xFF) in
          let k' = if is_letter then (if !prev_letter then lower_code k else upper_code k) else k in
          Buffer.add_string b (if k' = k then ch else of_code k');
          prev_letter := is_letter)
        (chars (str c v));
      text (Buffer.contents b)
    | _ -> Err e_value);
  lifted "REPLACE" ~min:4 ~max:4 (fun c -> function
    | [ v; s; k; nw ] ->
      let cs = chars (str c v) in
      let s = int_of s in
      let k = int_of k in
      let nw = str c nw in
      if s < 1 || k < 0 then Err e_value
      else
        let n = Array.length cs in
        let st = min (s - 1) n in
        let en = min n (st + k) in
        text (sub_chars cs 0 st ^ nw ^ sub_chars cs en (n - en))
    | _ -> Err e_value);
  lifted "REPT" ~min:2 ~max:2 (fun c -> function
    | [ v; k ] ->
      let s = str c v in
      let k = int_of k in
      if k < 0 || (k > 0 && String.length s > max_text / k) then Err e_value
      else (steps c k; bytes c (String.length s * k); text (String.concat "" (List.init k (fun _ -> s))))
    | _ -> Err e_value);
  lifted "SUBSTITUTE" ~min:3 ~max:4 (fun c args ->
      let t = str c (List.hd args) and old = str c (List.nth args 1) and nw = str c (List.nth args 2) in
      let inst = match arg_opt args 3 with Some v -> let k = int_of v in if k < 1 then raise (E e_value) else Some k | None -> None in
      if old = "" then text t
      else
        let b = Buffer.create (String.length t) in
        let n = String.length t and m = String.length old in
        (* the occurrences of old, found once (linear), each replaced while the result stays a text *)
        let byte s = Array.init (String.length s) (String.get s) in
        let hits = ref (find_all (byte old) (byte t) 0) in
        steps c (n + m);
        let i = ref 0 and seen = ref 0 in
        while !i < n do
          while (match !hits with p :: _ -> p < !i | [] -> false) do hits := List.tl !hits done;
          if (match !hits with p :: _ -> p = !i | [] -> false) then (
            incr seen;
            (match inst with Some k when k <> !seen -> Buffer.add_string b old | _ -> Buffer.add_string b nw);
            if Buffer.length b > max_text then raise (E e_value);
            i := !i + m)
          else (Buffer.add_char b t.[!i]; incr i)
        done;
        text (Buffer.contents b));
  reg "T" ~min:1 ~max:1 (Strict (fun c -> function
    | [ v ] -> lift_any c (function [ (Val (Text _, _) as t) ] -> t | [ Err e ] -> Err e | _ -> text "") [ v ]
    | _ -> Err e_value));
  lifted "TEXT" ~min:2 ~max:2 (fun c -> function
    | [ v; f ] -> let f = str c f in text (text_of (Fx_names.of_language c.env.language) c.env.zone v f)
    | _ -> Err e_value);
  lifted "TRIM" ~min:1 ~max:1 (fun c -> function
    | [ v ] -> text (String.concat " " (List.filter (( <> ) "") (String.split_on_char ' ' (str c v))))
    | _ -> Err e_value);
  lifted "ROT13" ~min:1 ~max:1 (fun c -> function
    | [ v ] ->
      text
        (String.map
           (fun ch ->
             match ch with
             | 'a' .. 'z' -> Char.chr (((Char.code ch - 97 + 13) mod 26) + 97)
             | 'A' .. 'Z' -> Char.chr (((Char.code ch - 65 + 13) mod 26) + 65)
             | ch -> ch)
           (str c v))
    | _ -> Err e_value);
  lifted "UNICHAR" ~min:1 ~max:1 (fun _ -> function
    | [ v ] -> let k = int_of v in if k < 1 || k > 0x10FFFF || (k >= 0xD800 && k <= 0xDFFF) then Err e_value else text (of_code k)
    | _ -> Err e_value);
  lifted "UNICODE" ~min:1 ~max:1 (fun c -> function [ v ] -> let s = str c v in if s = "" then Err e_value else int (code_of (chars s).(0)) | _ -> Err e_value);
  (* the delimiter may be an array of delimiters: no lifting over it *)
  reg "TEXTBEFORE" ~min:2 ~max:6 (Strict (fun c args -> try before_after ~before:true c args with E e -> Err e));
  reg "TEXTAFTER" ~min:2 ~max:6 (Strict (fun c args -> try before_after ~before:false c args with E e -> Err e));
  reg "TEXTSPLIT" ~min:2 ~max:6 (Strict (fun c args -> try textsplit c args with E e -> Err e))
