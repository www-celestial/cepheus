(* SPARQL 1.1's built-in functions (section 17.4) and XPath's constructor functions (casts, section 17.5), over terms.
   An argument a function does not take is an error ([S.Error]): its expression has no value. The functional forms
   that do not evaluate all their arguments (BOUND, IF, COALESCE, EXISTS, ||, &&) are the evaluator's. *)

module S = Sparql_term
module T = Cepheus_rdf_base.Rdf_term
module Re = Cepheus.Regex

let err = S.error

(* what a function needs beyond its arguments *)
type ctx = {
  resolve : S.t -> S.t;  (* an IRI made by IRI() to its thing, if the view has one *)
  base : string;
  now : S.t;  (* NOW(): one instant a query *)
  bnodes : (string, S.t) Hashtbl.t;  (* BNODE(str) of the current row *)
  mutable fresh : int;
  is_iri : S.t -> bool;
  is_blank : S.t -> bool;
  iri_text : S.t -> string option;
  rand : Random.State.t;
}

(* ---- strings ---- *)

(* a string literal: simple, xsd:string or with a language tag; (text, its tag) *)
let string_arg = function
  | S.Lit { lex; dt; lang } when lang <> "" || dt = S.xsd_string -> lex, lang
  | _ -> err "not a string"

let simple_arg = function S.Lit { lex; dt; lang = "" } when dt = S.xsd_string -> lex | _ -> err "not a simple string"

(* a string of the same kind (language) as another *)
let like t s = match t with S.Lit { lang; _ } when lang <> "" -> S.lit ~lang s | _ -> S.str s

(* two strings that a function on two strings takes (17.4.3.1.2: argument compatibility) *)
let compatible a b =
  let x, la = string_arg a and y, lb = string_arg b in
  if lb <> "" && String.lowercase_ascii la <> String.lowercase_ascii lb then err "incompatible strings";
  x, y

let cps s = fst (Re.decode s)

let of_cps a =
  let b = Buffer.create (Array.length a) in
  Array.iter (fun c -> T.add_utf8 b c) a;
  Buffer.contents b

let index_of hay needle =
  let n = String.length hay and m = String.length needle in
  let rec go i = if i + m > n then -1 else if String.sub hay i m = needle then i else go (i + 1) in
  if m = 0 then 0 else go 0

let encode_for_uri s =
  let b = Buffer.create (String.length s * 3) in
  String.iter
    (fun c ->
      match c with
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '~' -> Buffer.add_char b c
      | c -> Printf.bprintf b "%%%02X" (Char.code c))
    s;
  Buffer.contents b

(* XPath fn:substring: positions in code points from 1, start and length rounded *)
let substr s start len =
  let a = cps s in
  let n = Array.length a in
  let round x = Float.floor (x +. 0.5) in
  let st = round start in
  let fin = match len with Some l -> st +. round l | None -> infinity in
  if Float.is_nan st || Float.is_nan fin then ""
  else begin
    let b = Buffer.create (String.length s) in
    for i = 0 to n - 1 do
      let p = Float.of_int (i + 1) in
      if p >= st && p < fin then T.add_utf8 b a.(i)
    done;
    Buffer.contents b
  end

let case f s = of_cps (Array.map f (cps s))

(* ---- numbers ---- *)

let num_arg t = match S.num t with Some n -> n | None -> err "not a number"

let num_round f = function
  | S.I n -> S.I (if f = `Abs then abs n else n)
  | S.D d -> (
    match f with
    | `Abs -> S.D { d with m = abs d.m }
    | _ ->
      let p = S.pow10.(d.s) in
      let q = d.m / p and r = d.m mod p in
      let q =
        match f with
        | `Ceil -> if r > 0 then q + 1 else q
        | `Floor -> if r < 0 then q - 1 else q
        | `Round -> if 2 * r >= p then q + 1 else if 2 * r < -p then q - 1 else q
        | `Abs -> q
      in
      S.D { S.m = q; s = 0 })
  | (S.F x | S.Db x) as n ->
    let y = match f with `Abs -> Float.abs x | `Ceil -> Float.ceil x | `Floor -> Float.floor x | `Round -> Float.floor (x +. 0.5) in
    (match n with S.F _ -> S.F y | _ -> S.Db y)

(* ---- dates ---- *)

let dt_arg t =
  match t with
  | S.Lit l -> (match S.dt_of_lit l with Some d -> d, l.dt | None -> err "not a date")
  | _ -> err "not a date"

let duration_of_tz m =
  if m = 0 then "PT0S"
  else
    let a = abs m in
    Printf.sprintf "%sPT%s%s" (if m < 0 then "-" else "") (if a / 60 > 0 then string_of_int (a / 60) ^ "H" else "") (if a mod 60 > 0 then string_of_int (a mod 60) ^ "M" else "")

(* ---- casts (17.5) ---- *)

(* XPath 3.1's cast of a float or double to a string (19.1.2.2): decimal notation from 10^-6 to 10^6, else the
   canonical scientific one; the fewest digits that read back *)
let xpath_float_string ~single f =
  if Float.is_nan f then "NaN"
  else if f = infinity then "INF"
  else if f = neg_infinity then "-INF"
  else if f = 0. then (if 1. /. f < 0. then "-0" else "0")
  else if Float.abs f >= 1e-6 && Float.abs f < 1e6 then begin
    let back s = let g = float_of_string s in if single then Cepheus_rdf_base.Rdf_kinds.round32 g = f else g = f in
    let rec find p = let s = Printf.sprintf "%.*f" p f in if p >= 20 || back s then s else find (p + 1) in
    let s = find 0 in
    if String.contains s '.' then begin
      let k = ref (String.length s) in
      while s.[!k - 1] = '0' do decr k done;
      if s.[!k - 1] = '.' then decr k;
      String.sub s 0 !k
    end
    else s
  end
  else if single then S.float_text f
  else S.double_text f

let ws_trim s = String.trim s

let cast dt (t : S.t) ctx : S.t =
  let lex_of = function
    | S.Lit l -> l
    | (S.Iri _ | S.Thing _) as x -> if dt = S.xsd_string then (match ctx.iri_text x with Some s -> { S.lex = s; dt = S.xsd_string; lang = "" } | None -> err "no cast") else err "an IRI casts only to xsd:string"
    | S.Bnode _ -> err "a blank node casts to nothing"
  in
  let l = lex_of t in
  let v = S.value_of_lit l in
  let from_string () = l.lang = "" && (l.dt = S.xsd_string) in
  let make lex = S.Lit { lex; dt; lang = "" } in
  let checked lex = match S.value_of_lit { lex; dt; lang = "" } with S.Vother _ -> err "%S is not a %s" lex dt | _ -> make lex in
  if dt = S.xsd_string then
    match v with
    | S.Vnum (S.I n) -> make (string_of_int n)
    | S.Vnum (S.D d) ->
      let s = S.dtext d in
      make (if String.length s > 2 && String.sub s (String.length s - 2) 2 = ".0" then String.sub s 0 (String.length s - 2) else s)
    | S.Vnum (S.F f) -> make (xpath_float_string ~single:true f)
    | S.Vnum (S.Db f) -> make (xpath_float_string ~single:false f)
    | _ -> make l.lex
  else if dt = S.xsd_boolean then
    match v with
    | S.Vbool b -> S.bool b
    | S.Vnum n -> S.bool (match n with S.I x -> x <> 0 | S.D d -> d.m <> 0 | S.F f | S.Db f -> not (f = 0. || Float.is_nan f))
    | _ when from_string () -> (match ws_trim l.lex with "true" | "1" -> S.true_ | "false" | "0" -> S.false_ | _ -> err "not a boolean")
    | _ -> err "no cast to xsd:boolean"
  else if S.is_integer_dt dt then
    let n =
      match v with
      | S.Vnum (S.I x) -> x
      | S.Vnum (S.D d) -> d.m / S.pow10.(d.s)
      | S.Vnum (S.F f | S.Db f) -> if Float.is_nan f || Float.abs f >= 4.6e18 then err "no integer" else int_of_float f
      | S.Vbool b -> if b then 1 else 0
      | _ when from_string () -> (match S.num_of_lit { lex = ws_trim l.lex; dt; lang = "" } with Some (S.I x) -> x | _ -> err "not an integer")
      | _ -> err "no cast to an integer"
    in
    checked (string_of_int n)
  else if dt = S.xsd_decimal then
    match v with
    | S.Vnum (S.I x) -> S.of_num (S.D (S.dof_int x))
    | S.Vnum (S.D d) -> S.of_num (S.D d)
    | S.Vnum (S.F f | S.Db f) ->
      if Float.is_nan f || Float.abs f = infinity then err "no decimal"
      else (match S.dparse (Printf.sprintf "%.15g" f) with Some d -> S.of_num (S.D d) | None -> (match S.dparse (Printf.sprintf "%.0f" f) with Some d -> S.of_num (S.D d) | None -> err "no decimal"))
    | S.Vbool b -> S.of_num (S.D (S.dof_int (if b then 1 else 0)))
    | _ when from_string () ->
      let s = ws_trim l.lex in
      if String.contains s 'e' || String.contains s 'E' then err "not a decimal";
      (match S.dparse s with Some d -> S.of_num (S.D d) | None -> err "not a decimal")
    | _ -> err "no cast to xsd:decimal"
  else if dt = S.xsd_double || dt = S.xsd_float then
    let f =
      match v with
      | S.Vnum n -> S.to_float n
      | S.Vbool b -> if b then 1. else 0.
      | _ when from_string () -> (match S.parse_double (ws_trim l.lex) with Some f -> f | None -> err "not a double")
      | _ -> err "no cast to a double"
    in
    S.of_num (if dt = S.xsd_float then S.F (Cepheus_rdf_base.Rdf_kinds.round32 f) else S.Db f)
  else if dt = S.xsd_date_time || dt = S.xsd_date || dt = S.xsd_time then
    match v with
    | S.Vdt (d, odt) when odt = dt -> ignore d; S.Lit { l with lang = "" }
    | S.Vdt (d, odt) when odt = S.xsd_date_time && dt = S.xsd_date ->
      make (Printf.sprintf "%s%04d-%02d-%02d%s" (if d.year < 0 then "-" else "") (abs d.year) d.month d.day (S.tz_text d.tz))
    | S.Vdt (d, odt) when odt = S.xsd_date && dt = S.xsd_date_time ->
      make (Printf.sprintf "%s%04d-%02d-%02dT00:00:00%s" (if d.year < 0 then "-" else "") (abs d.year) d.month d.day (S.tz_text d.tz))
    | _ when from_string () -> checked (ws_trim l.lex)
    | _ -> err "no cast to %s" dt
  else err "no cast to %s" dt

(* ---- the built-ins ---- *)

let uuid ctx =
  let b = Bytes.init 16 (fun _ -> Char.chr (Random.State.int ctx.rand 256)) in
  Bytes.set b 6 (Char.chr ((Char.code (Bytes.get b 6) land 0x0F) lor 0x40));
  Bytes.set b 8 (Char.chr ((Char.code (Bytes.get b 8) land 0x3F) lor 0x80));
  let h = Sparql_hash.hex (Bytes.to_string b) in
  Printf.sprintf "%s-%s-%s-%s-%s" (String.sub h 0 8) (String.sub h 8 4) (String.sub h 12 4) (String.sub h 16 4) (String.sub h 20 12)

let lang_matches tag range =
  let tag = String.lowercase_ascii tag and range = String.lowercase_ascii range in
  if range = "*" then tag <> ""
  else tag = range || (String.length tag > String.length range && String.sub tag 0 (String.length range) = range && tag.[String.length range] = '-')

let regex_of pattern flags = try Re.make ~flags pattern with Re.Bad m -> err "a regular expression: %s" m

let call ctx name (args : S.t list) : S.t =
  match name, args with
  | "STR", [ t ] -> (
    match t with
    | S.Lit l -> S.str l.lex
    | S.Bnode _ -> err "STR of a blank node"
    | x -> (match ctx.iri_text x with Some s -> S.str s | None -> err "STR of a blank node"))
  | "LANG", [ S.Lit l ] -> S.str l.lang
  | "LANGMATCHES", [ a; b ] -> S.bool (lang_matches (simple_arg a) (simple_arg b))
  | "DATATYPE", [ S.Lit l ] -> ctx.resolve (S.Iri l.dt)
  | ("IRI" | "URI"), [ t ] -> (
    match t with
    | S.Lit { lex; dt; lang = "" } when dt = S.xsd_string -> ctx.resolve (S.Iri (T.resolve ~base:ctx.base lex))
    | x when ctx.is_iri x -> x
    | _ -> err "IRI of other than an IRI or a string")
  | "BNODE", [] -> ctx.fresh <- ctx.fresh + 1; S.Bnode ("q" ^ string_of_int ctx.fresh)
  | "BNODE", [ t ] -> (
    let s = simple_arg t in
    match Hashtbl.find_opt ctx.bnodes s with
    | Some b -> b
    | None -> ctx.fresh <- ctx.fresh + 1; let b = S.Bnode ("q" ^ string_of_int ctx.fresh) in Hashtbl.replace ctx.bnodes s b; b)
  | "RAND", [] -> S.of_num (S.Db (Random.State.float ctx.rand 1.))
  | "ABS", [ t ] -> S.of_num (num_round `Abs (num_arg t))
  | "CEIL", [ t ] -> S.of_num (num_round `Ceil (num_arg t))
  | "FLOOR", [ t ] -> S.of_num (num_round `Floor (num_arg t))
  | "ROUND", [ t ] -> S.of_num (num_round `Round (num_arg t))
  | "CONCAT", l ->
    let parts = List.map string_arg l in
    let langs = List.sort_uniq compare (List.map snd parts) in
    let text = String.concat "" (List.map fst parts) in
    (match langs with [ l ] when l <> "" -> S.lit ~lang:l text | _ -> S.str text)
  | "SUBSTR", (t :: start :: len) ->
    let s, _ = string_arg t in
    let f x = S.to_float (num_arg x) in
    like t (substr s (f start) (match len with [ l ] -> Some (f l) | _ -> None))
  | "STRLEN", [ t ] -> let s, _ = string_arg t in S.int (Array.length (cps s))
  | "UCASE", [ t ] -> let s, _ = string_arg t in like t (case Re.upper s)
  | "LCASE", [ t ] -> let s, _ = string_arg t in like t (case Re.lower s)
  | "ENCODE_FOR_URI", [ t ] -> let s, _ = string_arg t in S.str (encode_for_uri s)
  | "CONTAINS", [ a; b ] -> let x, y = compatible a b in S.bool (index_of x y >= 0)
  | "STRSTARTS", [ a; b ] -> let x, y = compatible a b in S.bool (String.length y <= String.length x && String.sub x 0 (String.length y) = y)
  | "STRENDS", [ a; b ] ->
    let x, y = compatible a b in
    S.bool (String.length y <= String.length x && String.sub x (String.length x - String.length y) (String.length y) = y)
  | "STRBEFORE", [ a; b ] ->
    let x, y = compatible a b in
    let k = index_of x y in
    if k < 0 then S.str "" else if y = "" then like a "" else like a (String.sub x 0 k)
  | "STRAFTER", [ a; b ] ->
    let x, y = compatible a b in
    let k = index_of x y in
    if k < 0 then S.str "" else like a (String.sub x (k + String.length y) (String.length x - k - String.length y))
  | "YEAR", [ t ] -> let d, _ = dt_arg t in S.int d.year
  | "MONTH", [ t ] -> let d, _ = dt_arg t in S.int d.month
  | "DAY", [ t ] -> let d, _ = dt_arg t in S.int d.day
  | "HOURS", [ t ] -> let d, _ = dt_arg t in S.int d.hour
  | "MINUTES", [ t ] -> let d, _ = dt_arg t in S.int d.minute
  | "SECONDS", [ t ] -> let d, _ = dt_arg t in S.of_num (S.D d.second)
  | "TIMEZONE", [ t ] -> (
    let d, _ = dt_arg t in
    match d.tz with Some m -> S.Lit { lex = duration_of_tz m; dt = S.xsd_day_time_duration; lang = "" } | None -> err "no time zone")
  | "TZ", [ t ] -> let d, _ = dt_arg t in S.str (S.tz_text d.tz)
  | "NOW", [] -> ctx.now
  | "UUID", [] -> ctx.resolve (S.Iri ("urn:uuid:" ^ uuid ctx))
  | "STRUUID", [] -> S.str (uuid ctx)
  | "MD5", [ t ] -> S.str (Sparql_hash.md5 (simple_arg t))
  | "SHA1", [ t ] -> S.str (Sparql_hash.sha1 (simple_arg t))
  | "SHA256", [ t ] -> S.str (Sparql_hash.sha256 (simple_arg t))
  | "SHA384", [ t ] -> S.str (Sparql_hash.sha384 (simple_arg t))
  | "SHA512", [ t ] -> S.str (Sparql_hash.sha512 (simple_arg t))
  | "STRLANG", [ a; b ] ->
    let s = simple_arg a and l = simple_arg b in
    if not (Cepheus_rdf_base.Rdf_kinds.tag_ok l) then err "not a language tag";
    S.lit ~lang:l s
  | "STRDT", [ a; d ] -> (
    let s = simple_arg a in
    match ctx.iri_text d with Some dt when ctx.is_iri d -> S.Lit { lex = s; dt; lang = "" } | _ -> err "STRDT of no IRI")
  | "SAMETERM", [ a; b ] -> S.bool (a = b)
  | ("ISIRI" | "ISURI"), [ t ] -> S.bool (ctx.is_iri t)
  | "ISBLANK", [ t ] -> S.bool (ctx.is_blank t)
  | "ISLITERAL", [ t ] -> S.bool (S.is_literal t)
  | "ISNUMERIC", [ t ] -> S.bool (match t with S.Lit l -> S.is_numeric_dt l.dt && S.num_of_lit l <> None | _ -> false)
  | "REGEX", (t :: p :: flags) ->
    let s, _ = string_arg t in
    let pat = simple_arg p in
    let fl = match flags with [ f ] -> simple_arg f | _ -> "" in
    S.bool (Re.matches (regex_of pat fl) s)
  | "REPLACE", (t :: p :: r :: flags) -> (
    let s, _ = string_arg t in
    let pat = simple_arg p and repl = simple_arg r in
    let fl = match flags with [ f ] -> simple_arg f | _ -> "" in
    try like t (Re.replace (regex_of pat fl) s repl) with Re.Bad m -> err "REPLACE: %s" m)
  | _ -> err "%s does not take these arguments" name

(* a function by IRI: XPath's casts *)
let call_iri ctx iri args =
  match args with
  | [ t ] when String.length iri > String.length S.xsd && String.sub iri 0 (String.length S.xsd) = S.xsd -> cast iri t ctx
  | _ -> err "the function <%s> is not known" iri
