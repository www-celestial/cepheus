(* SPARQL's RDF terms and the values of their literals (RDF 1.1 Concepts, section 3; SPARQL 1.1 Query, section 17;
   XPath and XQuery Functions and Operators 3.1 for the operators on values).

   - [Thing t]: an IRI or a blank node of the view, a Cepheus thing. [Iri s]: an IRI no thing of the view has.
     [Bnode l]: a blank node the query made (BNODE(), a CONSTRUCT template's). [Lit]: a literal, its lexical form,
     datatype and language tag (the datatype rdf:langString exactly when the tag is not empty).
   - An IRI that the view has a thing for is always [Thing] (the query's constants are looked up once, IRI() looks
     its result up): RDF term equality is then OCaml's structural equality, and a term is its own key in a table.
   - The values: integers (63 bits; past them an error, said), decimals (a 63-bit mantissa and its scale), floats and
     doubles, booleans, strings, dates and times with their zones. An operation on values that has no answer (a type
     error, an unbound variable, a division by zero) is [Error] in expressions: a FILTER drops the row, a BIND leaves
     the variable unbound (section 17.3). *)

module R = Cepheus_rdf_base
module T = R.Rdf_term
module M = R.Rdf_kinds

type lit = { lex : string; dt : string; lang : string }
type t = Thing of int | Iri of string | Bnode of string | Lit of lit

exception Error of string

let error fmt = Printf.ksprintf (fun s -> raise (Error s)) fmt

let xsd = T.xsd
let xsd_string = xsd ^ "string"
let xsd_integer = xsd ^ "integer"
let xsd_decimal = xsd ^ "decimal"
let xsd_double = xsd ^ "double"
let xsd_float = xsd ^ "float"
let xsd_boolean = xsd ^ "boolean"
let xsd_date_time = xsd ^ "dateTime"
let xsd_date = xsd ^ "date"
let xsd_time = xsd ^ "time"
let xsd_duration = xsd ^ "duration"
let xsd_day_time_duration = xsd ^ "dayTimeDuration"
let xsd_year_month_duration = xsd ^ "yearMonthDuration"
let rdf_lang_string = T.lang_string

let lit ?(lang = "") ?(dt = xsd_string) lex = Lit { lex; dt = (if lang <> "" then rdf_lang_string else dt); lang }
let str s = Lit { lex = s; dt = xsd_string; lang = "" }
let int n = Lit { lex = string_of_int n; dt = xsd_integer; lang = "" }
let bool b = Lit { lex = (if b then "true" else "false"); dt = xsd_boolean; lang = "" }
let true_ = bool true
let false_ = bool false

(* ---- the integer types (XSD 1.1, 3.4.13 to 3.4.25): their ranges ---- *)

let integer_types =
  [ "integer"; "int"; "long"; "short"; "byte"; "nonNegativeInteger"; "positiveInteger"; "negativeInteger"; "nonPositiveInteger";
    "unsignedLong"; "unsignedInt"; "unsignedShort"; "unsignedByte" ]

let integer_dts = List.map (fun n -> xsd ^ n) integer_types
let is_integer_dt dt = String.length dt > String.length xsd && List.mem dt integer_dts
let is_numeric_dt dt = is_integer_dt dt || dt = xsd_decimal || dt = xsd_double || dt = xsd_float

(* ---- decimals: m x 10^-s, s >= 0, no trailing zero of m when s > 0 ---- *)

type dec = { m : int; s : int }

let pow10 = Array.init 19 (fun i -> let r = ref 1 in for _ = 1 to i do r := !r * 10 done; !r)

let rec dnorm d = if d.s > 0 && d.m mod 10 = 0 then dnorm { m = d.m / 10; s = d.s - 1 } else d

(* a * b, or Error past 63 bits *)
let mul_exact a b =
  if a = 0 || b = 0 then 0
  else
    let r = a * b in
    if r / b <> a || (a = -1 && b = min_int) || (b = -1 && a = min_int) then error "an integer past 63 bits" else r

let add_exact a b =
  let r = a + b in
  if (a >= 0) = (b >= 0) && (r >= 0) <> (a >= 0) then error "an integer past 63 bits" else r

let sub_exact a b = if b = min_int then error "an integer past 63 bits" else add_exact a (-b)

(* d at scale s (s >= d.s) *)
let rescale d s = if s = d.s then d.m else mul_exact d.m (if s - d.s <= 18 then pow10.(s - d.s) else error "a decimal past 63 bits")

let dadd a b = let s = max a.s b.s in dnorm { m = add_exact (rescale a s) (rescale b s); s }
let dsub a b = let s = max a.s b.s in dnorm { m = sub_exact (rescale a s) (rescale b s); s }

let dmul a b =
  (* reduce the scale first when the product would pass 18 digits *)
  let r = { m = mul_exact a.m b.m; s = a.s + b.s } in
  if r.s > 18 then (let k = r.s - 18 in dnorm { m = r.m / pow10.(k); s = 18 }) else dnorm r

(* a / b to 18 digits after the point at most, by long division (exact when it ends sooner) *)
let ddiv a b =
  if b.m = 0 then error "a division by zero";
  let neg = (a.m < 0) <> (b.m < 0) in
  let x = abs a.m and y = abs b.m in
  if x < 0 || y < 0 then error "a decimal past 63 bits";
  (* (x / 10^as) / (y / 10^bs) = (x / y) * 10^(bs - as) *)
  let q = ref (x / y) and r = ref (x mod y) and digits = ref 0 in
  let room () = !q <= (max_int / 10) - 9 in
  while !r <> 0 && !digits < 18 + max 0 (a.s - b.s) && room () do
    if !r > max_int / 10 then begin
      (* the remainder's next digit by floats: y is past 4.6 x 10^17 *)
      let d = int_of_float (Float.of_int !r *. 10. /. Float.of_int y) in
      q := (!q * 10) + d; r := 0; incr digits
    end
    else begin
      let r10 = !r * 10 in
      q := (!q * 10) + (r10 / y);
      r := r10 mod y;
      incr digits
    end
  done;
  let s = !digits + a.s - b.s in
  let m, s = if s < 0 then mul_exact !q pow10.(min 18 (-s)), 0 else !q, s in
  let m, s = if s > 18 then m / pow10.(s - 18), 18 else m, s in
  dnorm { m = (if neg then -m else m); s }

let dcompare a b =
  let s = max a.s b.s in
  match rescale a s, rescale b s with
  | x, y -> compare x y
  | exception Error _ -> compare (Float.of_int a.m /. Float.of_int pow10.(min 18 a.s)) (Float.of_int b.m /. Float.of_int pow10.(min 18 b.s))

let dfloat d = Float.of_int d.m /. (10. ** Float.of_int d.s)
let dof_int n = { m = n; s = 0 }

(* XSD's decimal lexical form [+-]? (d+ (. d* )? | . d+) *)
let dparse lex =
  let n = String.length lex in
  if n = 0 then None
  else
    let i0 = if lex.[0] = '+' || lex.[0] = '-' then 1 else 0 in
    let neg = lex.[0] = '-' in
    let ip = Buffer.create 20 and fp = Buffer.create 20 and dot = ref false and ok = ref (i0 < n) in
    for i = i0 to n - 1 do
      match lex.[i] with
      | '0' .. '9' as c -> Buffer.add_char (if !dot then fp else ip) c
      | '.' when not !dot -> dot := true
      | _ -> ok := false
    done;
    if (not !ok) || (Buffer.length ip = 0 && Buffer.length fp = 0) then None
    else begin
      (* drop leading zeros of the integer part and trailing zeros of the fraction *)
      let i = Buffer.contents ip and f = Buffer.contents fp in
      let k = ref (String.length f) in
      while !k > 0 && f.[!k - 1] = '0' do decr k done;
      let f = String.sub f 0 !k in
      let j = ref 0 in
      while !j < String.length i && i.[!j] = '0' do incr j done;
      let i = String.sub i !j (String.length i - !j) in
      if String.length i + String.length f > 18 then None
      else
        let m = if i ^ f = "" then 0 else int_of_string (i ^ f) in
        Some (dnorm { m = (if neg then -m else m); s = String.length f })
    end

(* XSD 1.0's canonical decimal: a digit each side of the point *)
let dtext d =
  let a = abs d.m in
  if d.s = 0 then Printf.sprintf "%s%d.0" (if d.m < 0 then "-" else "") a
  else Printf.sprintf "%s%d.%0*d" (if d.m < 0 then "-" else "") (a / pow10.(d.s)) d.s (a mod pow10.(d.s))

(* ---- numbers ---- *)

type num = I of int | D of dec | F of float | Db of float

let rank = function I _ -> 0 | D _ -> 1 | F _ -> 2 | Db _ -> 3

let to_float = function I n -> Float.of_int n | D d -> dfloat d | F f | Db f -> f
let to_dec = function I n -> dof_int n | D d -> d | _ -> error "not a decimal"

(* XSD's double lexical form (OCaml's float_of_string reads more: hexadecimal, '_', "inf") *)
let parse_double lex = M.parse_float lex

let num_of_lit l =
  if is_integer_dt l.dt then
    match M.parse_int (String.trim l.lex) with
    | Some n ->
      let lo, hi = M.int_range l.dt in
      if (match lo with Some x -> n < x | None -> false) || match hi with Some x -> n > x | None -> false then None else Some (I n)
    | None -> None
  else if l.dt = xsd_decimal then Option.map (fun d -> D d) (dparse (String.trim l.lex))
  else if l.dt = xsd_double then Option.map (fun f -> Db f) (parse_double (String.trim l.lex))
  else if l.dt = xsd_float then Option.map (fun f -> F (M.round32 f)) (parse_double (String.trim l.lex))
  else None

let num = function Lit l -> num_of_lit l | _ -> None

let double_text f = M.float_text f
let float_text f = M.float_text ~single:true f

let of_num = function
  | I n -> int n
  | D d -> Lit { lex = dtext d; dt = xsd_decimal; lang = "" }
  | F f -> Lit { lex = float_text f; dt = xsd_float; lang = "" }
  | Db f -> Lit { lex = double_text f; dt = xsd_double; lang = "" }

(* both at the higher of their types (XPath's numeric type promotion) *)
let promote a b =
  match a, b with
  | I _, I _ | D _, D _ | F _, F _ | Db _, Db _ -> a, b
  | _ ->
    let r = max (rank a) (rank b) in
    let up x = match r, x with 1, I n -> D (dof_int n) | 2, x -> F (M.round32 (to_float x)) | 3, x -> Db (to_float x) | _, x -> x in
    up a, up b

let arith op a b =
  match promote a b with
  | I x, I y -> (
    match op with
    | `Add -> I (add_exact x y)
    | `Sub -> I (sub_exact x y)
    | `Mul -> I (mul_exact x y)
    | `Div -> D (ddiv (dof_int x) (dof_int y)))
  | D x, D y -> D (match op with `Add -> dadd x y | `Sub -> dsub x y | `Mul -> dmul x y | `Div -> ddiv x y)
  | F x, F y -> F (M.round32 (match op with `Add -> x +. y | `Sub -> x -. y | `Mul -> x *. y | `Div -> x /. y))
  | Db x, Db y -> Db (match op with `Add -> x +. y | `Sub -> x -. y | `Mul -> x *. y | `Div -> x /. y)
  | _ -> assert false

(* the comparison of two numbers: None when one is NaN *)
let num_compare a b =
  match promote a b with
  | I x, I y -> Some (compare x y)
  | D x, D y -> Some (dcompare x y)
  | (F x, F y) | (Db x, Db y) -> if Float.is_nan x || Float.is_nan y then None else Some (compare x y)
  | _ -> None

(* ---- dates and times (XSD 1.1, 3.3.7 to 3.3.9): their seven properties ---- *)

type dt = {
  year : int;
  month : int;
  day : int;
  hour : int;
  minute : int;
  second : dec;  (* seconds and their fraction *)
  tz : int option;  (* minutes east of UTC *)
}

let dt_of_lit l =
  let s = String.trim l.lex in
  let n = String.length s in
  let pos = ref 0 in
  let ( let* ) = Option.bind in
  let digits k = if !pos + k > n then None else let t = String.sub s !pos k in if String.for_all (fun c -> c >= '0' && c <= '9') t then (pos := !pos + k; Some (int_of_string t)) else None in
  let ch c = if !pos < n && s.[!pos] = c then (incr pos; true) else false in
  let date () =
    let neg = ch '-' in
    let y0 = !pos in
    while !pos < n && s.[!pos] >= '0' && s.[!pos] <= '9' do incr pos done;
    let ylen = !pos - y0 in
    let* y = if ylen < 4 || (ylen > 4 && s.[y0] = '0') || ylen > 9 then None else Some (int_of_string (String.sub s y0 ylen)) in
    let* () = if ch '-' then Some () else None in
    let* mo = digits 2 in
    let* () = if ch '-' then Some () else None in
    let* d = digits 2 in
    let y = if neg then -y else y in
    if mo < 1 || mo > 12 || d < 1 || d > M.month_days y mo then None else Some (y, mo, d)
  in
  let time () =
    let* h = digits 2 in
    let* () = if ch ':' then Some () else None in
    let* mi = digits 2 in
    let* () = if ch ':' then Some () else None in
    let s0 = !pos in
    let* _ = digits 2 in
    if ch '.' then (let f0 = !pos in while !pos < n && s.[!pos] >= '0' && s.[!pos] <= '9' do incr pos done; if !pos = f0 then pos := -1);
    if !pos < 0 then None
    else
      let* sec = dparse (String.sub s s0 (!pos - s0)) in
      if h > 24 || mi > 59 || dcompare sec (dof_int 60) >= 0 || (h = 24 && (mi <> 0 || sec.m <> 0)) then None else Some (h, mi, sec)
  in
  let zone () =
    if !pos = n then Some None
    else if ch 'Z' then Some (Some 0)
    else
      let sign = if ch '+' then 1 else if ch '-' then -1 else 0 in
      let* () = if sign = 0 then None else Some () in
      let* zh = digits 2 in
      let* () = if ch ':' then Some () else None in
      let* zm = digits 2 in
      if zh > 14 || zm > 59 || (zh = 14 && zm > 0) then None else Some (Some (sign * ((zh * 60) + zm)))
  in
  let r =
    if l.dt = xsd_date_time then
      let* y, mo, d = date () in
      let* () = if ch 'T' then Some () else None in
      let* h, mi, sec = time () in
      let* tz = zone () in
      Some { year = y; month = mo; day = d; hour = h; minute = mi; second = sec; tz }
    else if l.dt = xsd_date then
      let* y, mo, d = date () in
      let* tz = zone () in
      Some { year = y; month = mo; day = d; hour = 0; minute = 0; second = dof_int 0; tz }
    else if l.dt = xsd_time then
      let* h, mi, sec = time () in
      let* tz = zone () in
      Some { year = 1972; month = 12; day = 31; hour = h; minute = mi; second = sec; tz }
    else None
  in
  match r with Some _ when !pos = n -> r | _ -> None

(* an instant in seconds (a decimal) of a date time, with its zone applied (none: as if UTC) *)
let dt_seconds d =
  let days = M.days_from_civil d.year d.month d.day in
  let secs = (((days * 24) + d.hour) * 60 + d.minute - Option.value d.tz ~default:0) * 60 in
  dadd (dof_int secs) d.second

(* XSD's order of date times (3.2.7.4): with and without a zone, compared as if the zone-less one were at +14:00 and
   at -14:00; None when the two give different answers (indeterminate) *)
let dt_compare a b =
  match a.tz, b.tz with
  | Some _, Some _ | None, None -> Some (dcompare (dt_seconds a) (dt_seconds b))
  | _ ->
    let at z d = if d.tz = None then { d with tz = Some z } else d in
    let c1 = dcompare (dt_seconds (at 840 a)) (dt_seconds (at 840 b)) and c2 = dcompare (dt_seconds (at (-840) a)) (dt_seconds (at (-840) b)) in
    if c1 = c2 then Some c1 else None

let tz_text = function
  | None -> ""
  | Some 0 -> "Z"
  | Some m -> Printf.sprintf "%c%02d:%02d" (if m < 0 then '-' else '+') (abs m / 60) (abs m mod 60)

(* ---- the kind of a literal, for the operators ---- *)

type value =
  | Vnum of num
  | Vstr of string  (* xsd:string, a simple literal *)
  | Vlang of string * string  (* text, tag *)
  | Vbool of bool
  | Vdt of dt * string  (* a date, a dateTime or a time; its datatype *)
  | Vother of lit  (* another datatype, or an ill-typed literal of a known one *)

let value_of_lit l =
  if l.lang <> "" then Vlang (l.lex, l.lang)
  else if l.dt = xsd_string then Vstr l.lex
  else if is_numeric_dt l.dt then match num_of_lit l with Some n -> Vnum n | None -> Vother l
  else if l.dt = xsd_boolean then match l.lex with "true" | "1" -> Vbool true | "false" | "0" -> Vbool false | _ -> Vother l
  else if l.dt = xsd_date_time || l.dt = xsd_date || l.dt = xsd_time then match dt_of_lit l with Some d -> Vdt (d, l.dt) | None -> Vother l
  else Vother l

(* the datatypes whose values the operators know (an ill-typed literal of one is a known value of none) *)
let known_dt dt =
  dt = xsd_string || dt = rdf_lang_string || is_numeric_dt dt || dt = xsd_boolean || dt = xsd_date_time || dt = xsd_date || dt = xsd_time

(* the effective boolean value (17.2.2) *)
let ebv = function
  | Lit l -> (
    match value_of_lit l with
    | Vbool b -> b
    | Vstr s -> s <> ""
    | Vnum (I n) -> n <> 0
    | Vnum (D d) -> d.m <> 0
    | Vnum (F f | Db f) -> not (f = 0. || Float.is_nan f)
    | Vother l when l.dt = xsd_boolean || is_numeric_dt l.dt -> false
    | _ -> error "no effective boolean value")
  | _ -> error "no effective boolean value"

let is_literal = function Lit _ -> true | _ -> false

(* RDFterm-equal and the '=' operator (17.4.1.7, the operator table of 17.3): Some answer, or an error *)
let equal a b =
  match a, b with
  | Lit x, Lit y -> (
    match value_of_lit x, value_of_lit y with
    | Vnum p, Vnum q -> (match num_compare p q with Some c -> c = 0 | None -> false)
    | Vstr p, Vstr q -> p = q
    | Vlang (p, l), Vlang (q, l') -> p = q && String.lowercase_ascii l = String.lowercase_ascii l'
    | Vbool p, Vbool q -> p = q
    | Vdt (p, d1), Vdt (q, d2) when d1 = d2 -> (match dt_compare p q with Some c -> c = 0 | None -> error "indeterminate")
    | Vlang _, _ | _, Vlang _ -> false  (* a text in a language is no value of any datatype *)
    | Vother _, _ | _, Vother _ -> if x = y then true else error "a literal of a datatype not known, or ill-typed: no operator compares it"
    | _ -> false  (* well-typed literals of known datatypes, of different kinds: different values *))
  | Lit _, _ | _, Lit _ -> false
  | _ -> a = b

(* the order of '<' and its kin: Some c, or an error *)
let compare_values a b =
  match a, b with
  | Lit x, Lit y -> (
    match value_of_lit x, value_of_lit y with
    | Vnum p, Vnum q -> (match num_compare p q with Some c -> c | None -> error "NaN")
    | Vstr p, Vstr q -> compare p q
    | Vbool p, Vbool q -> compare p q
    | Vdt (p, d1), Vdt (q, d2) when d1 = d2 -> (match dt_compare p q with Some c -> c | None -> error "indeterminate")
    | _ -> error "two literals that '<' does not compare")
  | _ -> error "'<' compares literals"

(* ORDER BY's order (15.1): unbound, blank nodes, IRIs, literals; literals by value where '<' orders them, else by
   kind and text *)
let iri_of_thing : (int -> t) ref = ref (fun _ -> Iri "")

let order_class = function None -> 0 | Some (Bnode _) -> 1 | Some (Iri _) -> 2 | Some (Lit _) -> 3 | Some (Thing _) -> -1

(* texts with and without a language order together, by their text, then their tag *)
let lit_class v = match v with Vnum _ -> 0 | Vbool _ -> 1 | Vdt _ -> 2 | Vstr _ | Vlang _ -> 3 | Vother _ -> 5

let order (resolve : t -> t) a b =
  let a = Option.map resolve a and b = Option.map resolve b in
  match a, b with
  | Some (Lit x), Some (Lit y) -> (
    let vx = value_of_lit x and vy = value_of_lit y in
    match (try Some (compare_values (Lit x) (Lit y)) with Error _ -> None) with
    | Some c when c <> 0 -> c
    | Some _ -> compare (x.lex, x.dt, x.lang) (y.lex, y.dt, y.lang)
    | None ->
      let c = compare (lit_class vx) (lit_class vy) in
      if c <> 0 then c else if lit_class vx = 3 then compare (x.lex, x.lang) (y.lex, y.lang) else compare (x.dt, x.lex, x.lang) (y.dt, y.lex, y.lang))
  | Some (Bnode x), Some (Bnode y) | Some (Iri x), Some (Iri y) -> compare x y
  | _ -> compare (order_class a) (order_class b)

(* ---- terms as text ---- *)

let lit_term l = T.Literal { lex = l.lex; dt = l.dt; lang = l.lang }
