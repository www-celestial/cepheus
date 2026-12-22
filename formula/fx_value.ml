(* The values a formula computes with (OASIS OpenFormula, ODF 1.3 Part 4, section 4: Number, Text, Logical, Error,
   and arrays; with Excel's LAMBDA a function is a value too), the evaluator's limits, the implicit conversions
   (section 6.3) and the order of comparisons (section 6.4).

   A number keeps the type it came with: an Int, a Float, a Money (exact minor units at a scale) or a Date (an
   instant). Exact where it can be: Int arithmetic overflows into Float; Money plus Money is exact at the larger
   scale, Money times Int exact, Money times Float rounded half away from zero at the Money's scale (as Excel's ROUND);
   Date plus days a Date, Date minus Date a Float of days. A Float that is not finite is #NUM!. *)

type v =
  | Val of Value.t * Value.typ
  | Blank
  | Err of string
  | Arr of arr
  | Fn of fn

(* an array, row by row; its cells are Val, Blank or Err *)
and arr = { rows : int; cols : int; cells : v array }

and fn =
  | Closure of { params : string list; body : Expr.t; scope : scope }
  | Builtin of string  (* a library function named as a value (an argument of MAP, BYROW...) *)
  | Shared of shared  (* no value of the language: in a closure's scope, what its body computes once (Fx_share) *)

(* the calls of a closure's body that depend on none of its parameters, each filled at its first use; [born]: the
   evaluation's clock when the closure was made *)
and shared = { born : int; kept : once option array }

(* a value, or the error it raised, and the time of the latest volatile function it depends on *)
and once = { result : (v, string) result; at : int }

(* LET's and LAMBDA's names, innermost first, compared without case; [omitted]: a LAMBDA parameter not given; [made]:
   the time of the latest volatile function the value depends on (0: none) *)
and scope = (string * binding) list

and binding = { value : v; omitted : bool; made : int }

(* an evaluation: its environment, its steps and depth so far, and the evaluator (for the functions that evaluate
   their own arguments: IF, LET...) *)
type ctx = {
  env : Formula_hook.env;
  limit : int;  (* the steps it may take *)
  mutable steps : int;
  mutable depth : int;
  mutable clock : int;  (* the volatile functions called so far *)
  mutable latest : int;  (* the latest one that what is being evaluated depends on (the [clock] at its call; 0: none) *)
  eval : ctx -> scope -> Expr.t -> v;
}

(* an evaluation that starts *)
let start ?(limit = Formula_hook.default_steps) env eval = { env; limit; steps = 0; depth = 0; clock = 0; latest = 0; eval }

(* a limit passed: the outcome is #CALC! *)
exception Calc

(* an error value raised inside a computation, the value it becomes *)
exception E of string

let max_cells = 1_000_000
let max_depth = 256
let max_text = 32_767

let e_null = "#NULL!"
let e_div0 = "#DIV/0!"
let e_value = "#VALUE!"
let e_ref = "#REF!"
let e_name = "#NAME?"
let e_num = "#NUM!"
let e_na = "#N/A"
let e_calc = "#CALC!"

(* The one cost model: a step is a call, a cell read or built, an iteration of a function's loop, a comparison of a
   sort, 64 bytes of text read or built, 8 bytes of text taken apart into characters, or a byte of text put in the
   order of the Unicode collation. Every function's work is charged before it is done, so that a formula past the
   budget stops at #CALC! before it costs more: a call's arguments by the evaluator ([scan], [texts]: no function
   charges the reading of its arguments but those registered Fx_lib.Own), what a function does beyond one reading of
   them by itself. test/formula.ml holds every function's time to its steps. *)
let step c = c.steps <- c.steps + 1; if c.steps > c.limit then raise Calc

(* [n] steps, refused when they pass the budget (a negative or huge [n] included: nothing wraps) *)
let steps c n = if n < 0 || n > c.limit - c.steps then (c.steps <- c.limit + 1; raise Calc) else c.steps <- c.steps + n

(* [w] steps given as a float (a count computed from an argument): not finite, negative or past the budget is #CALC! *)
let work c w = if not (w >= 0. && w <= float_of_int (c.limit - c.steps)) then steps c (-1) else steps c (int_of_float (Float.ceil w))

(* [n] bytes of text built: a step every 64 *)
let bytes c n = steps c (n lsr 6)

(* [n] bytes of text taken apart into characters, folded or read as a format: a step every 8 *)
let letters c n = steps c (n lsr 3)

(* a sort of [n] things: n log2 n steps *)
let sorting c n = let rec bits k = if k = 0 then 0 else 1 + bits (k lsr 1) in work c (float_of_int n *. float_of_int (bits n))

(* the texts among a call's scalar arguments: their bytes *)
let texts c args = List.iter (function Val (Text s, _) -> bytes c (String.length s) | _ -> ()) args

(* a call's arguments read once: every array's cells, every text's bytes *)
let scan c args = List.iter (function Arr a -> steps c (Array.length a.cells) | Val (Text s, _) -> bytes c (String.length s) | _ -> ()) args

(* a cell read by a comparison: a step, and a step per 64 bytes of its text *)
let read c v = match v with Val (Text s, _) -> steps c (1 + (String.length s lsr 6)) | _ -> step c

(* [v] charged for its text, the result of a call *)
let charged c v = (match v with Val (Text s, _) -> bytes c (String.length s) | _ -> ()); v

let int i = Val (Int i, Tint)
let float f = if Float.is_finite f then Val (Float (if f = 0. then 0. else f), Tfloat) else Err e_num  (* never -0 *)
let bool b = Val (Bool b, Tbool)
let text s = if String.length s > max_text then Err e_value else Val (Text s, Ttext)
let money u s = Val (Money u, Tmoney s)
let date ms = Val (Date ms, Tdate)

let is_err = function Err _ -> true | _ -> false
let is_arr = function Arr _ -> true | _ -> false

let key n = String.lowercase_ascii n

(* a name's binding, the names before it walked: a step every 16 *)
let lookup c (sc : scope) n =
  bytes c (String.length n);
  let k = key n in
  let rec go i = function
    | [] -> steps c (i lsr 4); None
    | (k', b) :: rest -> if String.equal k k' then (steps c (i lsr 4); Some b) else go (i + 1) rest
  in
  go 0 sc

let bind ?(made = 0) n value (sc : scope) : scope = (key n, { value; omitted = false; made }) :: sc

(* ---- numbers ---- *)

type num = I of int | F of float | M of int * int (* minor units, scale *) | D of int (* ms since 1970 *)

let pow10 = Array.init 19 (fun i -> let r = ref 1 in for _ = 1 to i do r := !r * 10 done; !r)
let day_ms = 86_400_000

let add_ov a b = let s = a + b in if a >= 0 = (b >= 0) && s >= 0 <> (a >= 0) then None else Some s

let mul_ov a b =
  if a = 0 || b = 0 then Some 0
  else if (a = -1 && b = min_int) || (b = -1 && a = min_int) then None
  else let p = a * b in if p / b = a then Some p else None

(* half away from zero, as Excel's ROUND; None past the Int range *)
let round_int x =
  let r = if x >= 0. then Float.floor (x +. 0.5) else -.Float.floor (-.x +. 0.5) in
  if Float.is_finite r && Float.abs r < 4.6e18 then Some (int_of_float r) else None

let to_float = function I i -> float_of_int i | F f -> f | M (u, s) -> float_of_int u /. float_of_int pow10.(s) | D ms -> float_of_int ms /. float_of_int day_ms

(* a text that is a number: an integer, a decimal, an exponent, a percent ("3", " -1.5 ", "1e3", "50%") *)
let num_of_text s =
  let s = String.trim s in
  let pct = String.length s > 1 && s.[String.length s - 1] = '%' in
  let s = if pct then String.sub s 0 (String.length s - 1) else s in
  let ok = s <> "" && String.for_all (fun c -> (c >= '0' && c <= '9') || c = '.' || c = 'e' || c = 'E' || c = '-' || c = '+') s
           && String.exists (fun c -> c >= '0' && c <= '9') s in
  if not ok then None
  else
    match int_of_string_opt s, float_of_string_opt s with
    | Some i, _ when not pct && String.for_all (fun c -> c <> 'e' && c <> 'E' && c <> '.') s -> Some (I i)
    | _, Some f when Float.is_finite f -> Some (F (if pct then f /. 100. else f))
    | _ -> None

let to_num = function
  | Val (Int i, _) -> I i
  | Val (Float f, _) -> F f
  | Val (Money u, Tmoney s) -> M (u, s)
  | Val (Money u, _) -> M (u, 0)
  | Val (Date ms, _) -> D ms
  | Val (Bool b, _) -> I (if b then 1 else 0)
  | Val (Text s, _) -> (match num_of_text s with Some n -> n | None -> raise (E e_value))
  | Val (Link _, _) -> raise (E e_value)
  | Blank -> I 0
  | Err e -> raise (E e)
  | Arr _ | Fn _ -> raise (E e_value)

let of_num = function I i -> int i | F f -> float f | M (u, s) -> money u s | D ms -> date ms

let rescale u s k = mul_ov u pow10.(k - s)

let money_round x s = match round_int x with Some u -> M (u, s) | None -> raise (E e_num)

let neg = function
  | I i -> if i = min_int then F (-.float_of_int i) else I (-i)
  | F f -> F (-.f)
  | M (u, s) -> if u = min_int then F (-.to_float (M (u, s))) else M (-u, s)
  | D _ -> raise (E e_value)

let rec add a b =
  match a, b with
  | I x, I y -> (match add_ov x y with Some z -> I z | None -> F (float_of_int x +. float_of_int y))
  | M (x, s), M (y, t) -> (
    let k = max s t in
    match rescale x s k, rescale y t k with
    | Some x', Some y' -> (match add_ov x' y' with Some z -> M (z, k) | None -> F (to_float a +. to_float b))
    | _ -> F (to_float a +. to_float b))
  | M (x, s), I y | I y, M (x, s) -> add (M (x, s)) (M (y, 0))
  | M (x, s), F f | F f, M (x, s) -> money_round (float_of_int x +. (f *. float_of_int pow10.(s))) s
  | D ms, I n | I n, D ms -> (
    match mul_ov n day_ms with Some d -> (match add_ov ms d with Some z -> D z | None -> raise (E e_num)) | None -> raise (E e_num))
  | D ms, F f | F f, D ms -> (
    match round_int (f *. float_of_int day_ms) with Some d -> (match add_ov ms d with Some z -> D z | None -> raise (E e_num)) | None -> raise (E e_num))
  | D _, (D _ | M _) | M _, D _ -> raise (E e_value)
  | (I _ | F _), (I _ | F _) -> F (to_float a +. to_float b)

let sub a b =
  match a, b with
  | D x, D y -> F (float_of_int (x - y) /. float_of_int day_ms)
  | (I _ | F _ | M _), D _ -> raise (E e_value)
  | _ -> add a (neg b)

let is_zero = function I 0 -> true | F f -> f = 0. | M (0, _) -> true | _ -> false

let mul a b =
  match a, b with
  | D _, _ | _, D _ -> raise (E e_value)
  | I x, I y -> (match mul_ov x y with Some z -> I z | None -> F (float_of_int x *. float_of_int y))
  | M (x, s), I y | I y, M (x, s) -> (match mul_ov x y with Some z -> M (z, s) | None -> F (to_float a *. to_float b))
  | M (x, s), F f | F f, M (x, s) -> money_round (float_of_int x *. f) s
  | _ -> F (to_float a *. to_float b)

let div a b =
  match a, b with
  | D _, _ | _, D _ -> raise (E e_value)
  | _ when is_zero b -> raise (E e_div0)
  | I x, I y -> if x mod y = 0 && not (x = min_int && y = -1) then I (x / y) else F (float_of_int x /. float_of_int y)
  | M (x, s), I y -> if x mod y = 0 && not (x = min_int && y = -1) then M (x / y, s) else money_round (float_of_int x /. float_of_int y) s
  | M (x, s), F f -> money_round (float_of_int x /. f) s
  | _ -> F (to_float a /. to_float b)

let pow a b =
  match a, b with
  | D _, _ | _, D _ -> raise (E e_value)
  | _ when is_zero a && is_zero b -> raise (E e_num)
  | _ when is_zero a && to_float b < 0. -> raise (E e_div0)
  | I x, I y when y >= 0 ->
    (* by squaring, exact until it overflows *)
    let rec go acc base e =
      if e = 0 then Some acc
      else
        let acc = if e land 1 = 1 then mul_ov acc base else Some acc in
        match acc with
        | None -> None
        | Some acc -> if e = 1 then Some acc else (match mul_ov base base with Some b2 -> go acc b2 (e lsr 1) | None -> None)
    in
    (match go 1 x y with Some z -> I z | None -> F (Float.pow (float_of_int x) (float_of_int y)))
  | _ -> F (Float.pow (to_float a) (to_float b))

let percent a = mul a (F 0.01)

(* numbers in order: exact for Ints, Moneys and Dates among themselves, else as floats *)
let compare_num a b =
  match a, b with
  | I x, I y -> compare x y
  | D x, D y -> compare x y
  | M (x, s), M (y, t) -> (
    let k = max s t in
    match rescale x s k, rescale y t k with Some x', Some y' -> compare x' y' | _ -> Float.compare (to_float a) (to_float b))
  | M (x, s), I y -> (match rescale y 0 s with Some y' -> compare x y' | None -> Float.compare (to_float a) (to_float b))
  | I x, M (y, s) -> (match rescale x 0 s with Some x' -> compare x' y | None -> Float.compare (to_float a) (to_float b))
  | _ -> Float.compare (to_float a) (to_float b)

(* ---- characters ---- *)

(* a text's characters (UTF-8 sequences; a stray byte is a character of its own) *)
let chars s =
  let n = String.length s in
  let l = ref [] in
  let i = ref 0 in
  while !i < n do
    let c = Char.code s.[!i] in
    let len = if c < 0x80 then 1 else if c land 0xE0 = 0xC0 then 2 else if c land 0xF0 = 0xE0 then 3 else if c land 0xF8 = 0xF0 then 4 else 1 in
    let len = if !i + len > n then 1 else len in
    l := String.sub s !i len :: !l;
    i := !i + len
  done;
  Array.of_list (List.rev !l)

(* ---- texts ---- *)


(* the code point of a character (a UTF-8 sequence, as [chars] cuts them; a stray byte is its own value) *)
let code_of s =
  let b i = Char.code s.[i] in
  match String.length s with
  | 1 -> b 0
  | 2 -> ((b 0 land 0x1F) lsl 6) lor (b 1 land 0x3F)
  | 3 -> ((b 0 land 0x0F) lsl 12) lor ((b 1 land 0x3F) lsl 6) lor (b 2 land 0x3F)
  | 4 -> ((b 0 land 0x07) lsl 18) lor ((b 1 land 0x3F) lsl 12) lor ((b 2 land 0x3F) lsl 6) lor (b 3 land 0x3F)
  | _ -> 0

let of_code c =
  let b = Buffer.create 4 in
  Buffer.add_utf_8_uchar b (Uchar.of_int c);
  Buffer.contents b

(* upper and lower case: ASCII, Latin-1, Latin Extended-A, Greek and Cyrillic (the letters of European languages) *)
let upper_code c =
  if c >= 0x61 && c <= 0x7A then c - 32
  else if c >= 0xE0 && c <= 0xFE && c <> 0xF7 then c - 32
  else if c = 0xFF then 0x178
  else if (c >= 0x100 && c <= 0x137) || (c >= 0x14A && c <= 0x177) then (if c land 1 = 1 then c - 1 else c)
  else if (c >= 0x139 && c <= 0x148) || (c >= 0x179 && c <= 0x17E) then (if c land 1 = 0 then c - 1 else c)
  else if c >= 0x3B1 && c <= 0x3C9 && c <> 0x3C2 then c - 32
  else if c >= 0x430 && c <= 0x44F then c - 32
  else if c >= 0x450 && c <= 0x45F then c - 80
  else c

let lower_code c =
  if c >= 0x41 && c <= 0x5A then c + 32
  else if c >= 0xC0 && c <= 0xDE && c <> 0xD7 then c + 32
  else if c = 0x178 then 0xFF
  else if (c >= 0x100 && c <= 0x137) || (c >= 0x14A && c <= 0x177) then (if c land 1 = 0 then c + 1 else c)
  else if (c >= 0x139 && c <= 0x148) || (c >= 0x179 && c <= 0x17E) then (if c land 1 = 1 then c + 1 else c)
  else if c >= 0x391 && c <= 0x3A9 && c <> 0x3A2 then c + 32
  else if c >= 0x410 && c <= 0x42F then c + 32
  else if c >= 0x400 && c <= 0x40F then c + 80
  else c

let map_codes f s =
  let b = Buffer.create (String.length s) in
  Array.iter (fun ch -> let c = code_of ch in let c' = f c in if c' = c then Buffer.add_string b ch else Buffer.add_string b (of_code c')) (chars s);
  Buffer.contents b

let upper s = map_codes upper_code s
let lower s = map_codes lower_code s

(* a text without case (its lower case), for comparisons *)
let fold s = lower s

(* a Float as Excel's General format writes it: 15 significant digits at most *)
let general f =
  let f = if f = 0. then 0. else f in  (* -0 writes 0, as Excel's *)
  if Float.is_integer f && Float.abs f < 1e15 then Printf.sprintf "%.0f" f
  else String.map (fun c -> if c = 'e' then 'E' else c) (Printf.sprintf "%.15g" f)

let decimal u s =
  if s = 0 then string_of_int u
  else if u = min_int then general (float_of_int u /. float_of_int pow10.(s))
  else
    let a = abs u in
    Printf.sprintf "%s%d.%0*d" (if u < 0 then "-" else "") (a / pow10.(s)) s (a mod pow10.(s))

(* an instant as ISO 8601 in a zone: the day alone at its midnight *)
let iso zone ms =
  let secs = Zone.fdiv ms 1000 in
  let local = secs + Zone.offset zone secs in
  let days = Zone.fdiv local 86400 and t = Zone.fmod local 86400 in
  let y, m, d = Zone.civil_from_days days in
  if t = 0 && Zone.fmod ms 1000 = 0 then Printf.sprintf "%04d-%02d-%02d" y m d
  else Printf.sprintf "%04d-%02d-%02d %02d:%02d:%02d" y m d (t / 3600) (t / 60 mod 60) (t mod 60)

let to_text zone = function
  | Val (Text s, _) -> s
  | Val (Int i, _) -> string_of_int i
  | Val (Float f, _) -> general f
  | Val (Bool b, _) -> if b then "TRUE" else "FALSE"
  | Val (Money u, Tmoney s) -> decimal u s
  | Val (Money u, _) -> string_of_int u
  | Val (Date ms, _) -> iso zone ms
  | Val (Link _, _) -> raise (E e_value)
  | Blank -> ""
  | Err e -> raise (E e)
  | Arr _ | Fn _ -> raise (E e_value)

let to_bool = function
  | Val (Bool b, _) -> b
  | Val ((Int _ | Float _ | Money _ | Date _), _) as v -> to_float (to_num v) <> 0.
  | Val (Text s, _) -> (match String.uppercase_ascii (String.trim s) with "TRUE" -> true | "FALSE" -> false | _ -> raise (E e_value))
  | Blank -> false
  | Err e -> raise (E e)
  | Val (Link _, _) | Arr _ | Fn _ -> raise (E e_value)

(* ---- comparisons (section 6.4): numbers < texts < logicals; blank as the other side's zero ---- *)

(* two texts in the order of the root collation of CLDR (Fx_collate), without case (each in its lower case): "écran"
   before "zoo", "a" = "A", "é" <> "e". Their plain ASCII beginnings decide most (Fx_collate.quick: their bytes
   charged); else both are collated whole, a step a byte. *)
let compare_text c x y =
  let nx = String.length x and ny = String.length y in
  bytes c (min nx ny);
  if String.equal x y then 0
  else match Fx_collate.quick x y with 2 -> steps c (nx + ny); Fx_collate.compare (fold x) (fold y) | r -> r

(* a text's key: keys are equal when compare_text finds the texts equal, and their order is the texts' *)
let text_key c s =
  let n = String.length s in
  bytes c n;
  if Fx_collate.is_plain s then (letters c n; Fx_collate.key s) else (steps c n; Fx_collate.key (fold s))

let rank = function Val ((Int _ | Float _ | Money _ | Date _), _) -> 0 | Val (Text _, _) -> 1 | Val (Bool _, _) -> 2 | Val (Link _, _) -> 3 | _ -> 4

let compare_v c a b =
  let zero_like = function Val (Text _, _) -> Val (Text "", Ttext) | Val (Bool _, _) -> Val (Bool false, Tbool) | _ -> int 0 in
  let a, b = match a, b with Blank, Blank -> int 0, int 0 | Blank, _ -> zero_like b, b | _, Blank -> a, zero_like a | _ -> a, b in
  match a, b with
  | Err e, _ | _, Err e -> raise (E e)
  | (Arr _ | Fn _), _ | _, (Arr _ | Fn _) -> raise (E e_value)
  | Val (Text x, _), Val (Text y, _) -> compare_text c x y
  | Val (Bool x, _), Val (Bool y, _) -> compare x y
  | Val (Link x, _), Val (Link y, _) -> compare x y
  | _ when rank a <> rank b -> compare (rank a) (rank b)
  | _ -> compare_num (to_num a) (to_num b)

(* a cell compared with many others: its text's key is made once, at the first comparison that needs it *)
type probe = { cell : v; mutable sort_key : string option }

let probe cell = { cell; sort_key = None }

(* compare_v of two probes *)
let compare_probes c p q =
  match p.cell, q.cell with
  | Val (Text x, _), Val (Text y, _) -> (
    bytes c (min (String.length x) (String.length y));
    if String.equal x y then 0
    else
      match Fx_collate.quick x y with
      | 2 ->
        let key p s = match p.sort_key with Some k -> k | None -> let k = text_key c s in p.sort_key <- Some k; k in
        let a = key p x in
        let b = key q y in
        bytes c (min (String.length a) (String.length b));
        compare (String.compare a b) 0
      | r -> r)
  | a, b -> compare_v c a b

(* a value as a truth, a text's bytes charged (for the functions that evaluate their own arguments) *)
let truth c v = texts c [ v ]; to_bool v

(* ---- arrays: Excel's broadcasting ---- *)

(* whether rows x cols cells are within max_cells, without a product that could pass max_int *)
let cells_ok rows cols = rows >= 0 && cols >= 0 && (rows = 0 || cols <= max_cells / rows)

(* the room for an array of rows x cols cells, checked and charged before it is built *)
let room c rows cols = if cells_ok rows cols then steps c (rows * cols) else raise Calc

let make c rows cols cells = room c rows cols; Arr { rows; cols; cells }

(* an array of rows x cols cells, the cell (r, k) [f r k], its room charged first *)
let build c rows cols f = room c rows cols; Arr { rows; cols; cells = Array.init (rows * cols) (fun i -> f (i / cols) (i mod cols)) }
let cell a r k = a.cells.((r * a.cols) + k)

(* argument [v]'s cell (r, k) in a result of a larger shape: a single row or column repeats, a cell past it is #N/A *)
let pick v r k =
  match v with
  | Arr a ->
    let r = if a.rows = 1 then 0 else r and k = if a.cols = 1 then 0 else k in
    if r < a.rows && k < a.cols then cell a r k else Err e_na
  | v -> v

(* [f] on scalar arguments: a function is #VALUE!; the leftmost error is the result. [f] converts its arguments
   left to right, so the first it raises (an error argument, or a text that is no number) is the leftmost; an error
   argument it does not read is the result all the same. *)
let scalar f args =
  if List.exists (function Fn _ -> true | _ -> false) args then Err e_value
  else
    match f args with
    | v -> (match List.find_opt is_err args with Some e -> e | None -> v)
    | exception E e -> Err e

(* [one] lifted over arrays: one result a cell of the broadcast shape *)
let lift_with c one args =
  let one args = texts c args; one args in
  if not (List.exists is_arr args) then one args
  else
    let rows = List.fold_left (fun m v -> match v with Arr a -> max m a.rows | _ -> m) 1 args in
    let cols = List.fold_left (fun m v -> match v with Arr a -> max m a.cols | _ -> m) 1 args in
    let rows = if List.exists (function Arr a -> a.rows = 0 | _ -> false) args then 0 else rows in
    room c rows cols;
    (* many arguments are many cells read for one built: a step every 4 *)
    work c (float_of_int (rows * cols) *. float_of_int (List.length args / 4));
    let cells =
      Array.init (rows * cols) (fun i ->
          match one (List.map (fun a -> pick a (i / cols) (i mod cols)) args) with
          | (Arr _ | Fn _) -> Err e_calc
          | Val (Text s, _) as x -> bytes c (String.length s); x
          | x -> x)
    in
    Arr { rows; cols; cells }

(* [f] lifted over arrays: one result a cell of the broadcast shape, the leftmost error of a cell's arguments its value *)
let lift c f args = lift_with c (scalar f) args

(* [f] lifted over arrays, an error given to it as any value (ISERROR, IFERROR, ERROR.TYPE...) *)
let lift_any c f args = lift_with c (fun a -> try f a with E e -> Err e) args

(* ---- arguments ---- *)

(* a value's cells, row by row: a scalar is one cell *)
let cells_of = function Arr a -> a.cells | v -> [| v |]

let shape = function Arr a -> a.rows, a.cols | _ -> 1, 1

(* the numbers of arguments as SUM reads them (OpenFormula 6.16.61): an array's numbers, its texts, logicals and
   blanks left out; an argument given alone converted (a text that is a number, a logical as 0 or 1), blank left out;
   the first error raised *)
let numbers args =
  let acc = ref [] in
  List.iter
    (function
      | Arr a ->
        Array.iter
          (function Val ((Int _ | Float _ | Money _ | Date _), _) as v -> acc := to_num v :: !acc | Err e -> raise (E e) | _ -> ())
          a.cells
      | Blank -> ()
      | Fn _ -> raise (E e_value)
      | v -> acc := to_num v :: !acc)
    args;
  List.rev !acc

let floats args = List.map to_float (numbers args)

(* a number as a whole number, toward zero (the integer arguments of OpenFormula: "truncated"); past the Int range #NUM! *)
let int_of v =
  match to_num v with
  | I i -> i
  | n ->
    let f = Float.trunc (to_float n) in
    if Float.abs f < 4.6e18 then int_of_float f else raise (E e_num)

(* the same, a text's bytes charged (for the functions that evaluate their own arguments) *)
let whole_of c v = texts c [ v ]; int_of v

let fnum v = to_float (to_num v)


(* ---- calendar days in a zone ---- *)

(* an instant as a local day (days since 1970-01-01) and the milliseconds of that day *)
let local_of_instant zone ms =
  let secs = Zone.fdiv ms 1000 in
  let l = secs + Zone.offset zone secs in
  Zone.fdiv l 86400, (Zone.fmod l 86400 * 1000) + Zone.fmod ms 1000

(* the instant of a local day and milliseconds of that day (a time a change of the clocks skips reads as the offset
   before it) *)
let instant_of_local zone days ms_of_day =
  let l = (days * 86400) + Zone.fdiv ms_of_day 1000 in
  let utc = l - Zone.offset zone (l - Zone.offset zone l) in
  (utc * 1000) + Zone.fmod ms_of_day 1000

(* a local day's midnight, as a Date *)
(* the days a date may be, years 0 to 9999 (Excel's last); past them, #NUM! *)
let min_day = Zone.days_from_civil 0 1 1
let max_day = Zone.days_from_civil 9999 12 31

let local_date zone days = if days < min_day || days > max_day then Err e_num else date (instant_of_local zone days 0)

(* a text as a number, a date or a time (OpenFormula 6.3.7, "Conversion from Text to Number"): a number, a percent, an
   ISO date YYYY-MM-DD (its local midnight in the zone), a date and a time (a space or T between), or a time alone
   HH:MM[:SS] (a fraction of a day) *)
let number_of_text zone s =
  let s = String.trim s in
  match num_of_text s with
  | Some n -> of_num n
  | None -> (
    let time t =
      match List.map int_of_string_opt (String.split_on_char ':' t) with
      | [ Some h; Some m ] when h >= 0 && h < 24 && m >= 0 && m < 60 -> Some ((h * 3600) + (m * 60))
      | [ Some h; Some m; Some sec ] when h >= 0 && h < 24 && m >= 0 && m < 60 && sec >= 0 && sec < 60 -> Some ((h * 3600) + (m * 60) + sec)
      | _ -> None
    in
    let day d =
      match String.split_on_char '-' d with
      | [ y; m; dd ] when String.length y = 4 && String.length m = 2 && String.length dd = 2 -> (
        match int_of_string_opt y, int_of_string_opt m, int_of_string_opt dd with
        | Some y, Some m, Some dd when m >= 1 && m <= 12 && dd >= 1 && dd <= Zone.month_days y m -> Some (Zone.days_from_civil y m dd)
        | _ -> None)
      | _ -> None
    in
    match String.index_opt s ' ', String.index_opt s 'T' with
    | Some i, _ | None, Some i -> (
      match day (String.sub s 0 i), time (String.sub s (i + 1) (String.length s - i - 1)) with
      | Some d, Some t -> date (instant_of_local zone d (t * 1000))
      | _ -> Err e_value)
    | None, None -> (
      match day s, time s with
      | Some d, _ -> local_date zone d
      | None, Some t -> float (float_of_int t /. 86400.)
      | None, None -> Err e_value))

(* a value as a local day and the milliseconds of that day: a Date in the zone; a number as days since 1970-01-01, its
   fraction the time of day, with no zone (a TIME, or a count of days); a text as number_of_text reads it *)
let rec day_time zone v =
  match v with
  | Val (Date ms, _) -> local_of_instant zone ms
  | Val (Text s, _) -> (match number_of_text zone s with Err e -> raise (E e) | v -> day_time zone v)
  | v ->
    let f = fnum v in
    let d = Float.floor f in
    let ms = int_of_float (Float.round ((f -. d) *. 86_400_000.)) in
    if Float.abs d > 1e8 then raise (E e_num)
    else if ms >= 86_400_000 then int_of_float d + 1, 0
    else int_of_float d, ms

