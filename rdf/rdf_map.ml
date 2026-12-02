(* RDF in Cepheus: what a triple becomes, and back.

   - An IRI, or a blank node a document names, is a thing with the fact [t rdf/iri "IRI"] (unique: the table IRI <->
     thing, kept in the database); a named blank node's text is "_:" ^ scope ^ ":" ^ label, the scope naming the load
     (no IRI starts with "_:", a scheme starting with a letter). An anonymous blank node is a thing with no name.
   - A predicate is one property a kind of object it takes: "rdf/P" for IRIs and blank nodes (a link), "rdf/P @" for
     its texts in a language, every language in one property (the value is the tag in lower case, as RDF 1.1's value
     space holds it, '@', then the text: "en@Hello", so that the texts of one language are one Prefix of it), "rdf/P ^^D" for a literal of datatype D (a decimal of
     at most 6 digits after its point in one property, Money of 6 digits), "rdf/P ^^D SHAPE" when its value needs a
     shape (a date's zone as written, "lex" for a literal Cepheus holds as its text), and " graph G" after any of them
     for a named graph's triples. IRIs hold no space, so a name parses back. The OWL vocabulary's link predicates of
     the default graph are the OWL library's own properties (rdf:type is owl/Type).
   - Each property of the default graph has a member thing m, the OWL library's description of it:
     [m rdf/predicate t_P] [m rdf/kind "<the name's suffix>"] [m owl/Property p]. The rules [rules] give the members
     the axioms written about P, kind by kind.
   - A literal is a value of its datatype exactly (an integer an Int, a decimal Money of 6 digits, a double a Float,
     a date a Date of its zone), else its lexical form as a Text (the shape "lex"): no literal is lost; a lexical form
     that is not canonical comes back canonical ("01" as "1", "12.50" as "12.5"), its value the same. *)

open Cepheus
module T = Rdf_term

(* ---- the vocabulary of the loader ---- *)

type vocab = {
  o : Owl.t;
  iri : int;  (* rdf/iri: a thing's IRI or a named blank node's text *)
  predicate : int;  (* rdf/predicate: a member's predicate (its thing) *)
  kind : int;  (* rdf/kind: a member's suffix *)
  source : int;  (* rdf/source: a load's scope *)
  loaded : int;  (* rdf/loaded: the offsets a load's groups confirmed *)
  disjoint_pair : int;  (* rdf/disjointPair: a pair of AllDisjointClasses (a rule gives owl/DisjointWith) *)
  different_pair : int;  (* rdf/differentPair: a pair of AllDifferent (a rule gives owl/DifferentFrom) *)
  pdw_pair : int;  (* rdf/disjointPropertyPair: a pair of AllDisjointProperties, by the predicates' things *)
}

let rdf_vocabulary =
  [ prop ~many:true "rdf/iri" Ttext; prop "rdf/predicate" Tlink; prop "rdf/kind" Ttext; prop ~unique:true "rdf/source" Ttext;
    prop ~many:true "rdf/loaded" Tint; prop ~many:true "rdf/disjointPair" Tlink; prop ~many:true "rdf/differentPair" Tlink;
    prop ~many:true "rdf/disjointPropertyPair" Tlink ]

(* the OWL predicates whose link objects in the default graph are the library's properties, by their fields *)
let mapped (o : Owl.t) =
  [ T.rdf_type, o.type_; T.owl ^ "sameAs", o.same_as; T.owl ^ "differentFrom", o.different_from;
    T.rdfs ^ "subClassOf", o.sub_class_of; T.owl ^ "equivalentClass", o.equivalent_class; T.owl ^ "disjointWith", o.disjoint_with;
    T.owl ^ "complementOf", o.complement_of; T.owl ^ "someValuesFrom", o.some_values_from; T.owl ^ "allValuesFrom", o.all_values_from;
    T.owl ^ "onClass", o.on_class; T.owl ^ "hasValue", o.has_value; T.owl ^ "sourceIndividual", o.source_individual;
    T.owl ^ "targetIndividual", o.target_individual; T.rdfs ^ "domain", o.domain; T.rdfs ^ "range", o.range ]

(* ---- property names ---- *)

let name_of ~pred ~suffix = "rdf/" ^ pred ^ suffix

(* "rdf/P suffix" -> (P, suffix), for a name of a predicate's property *)
let parse_name n =
  if String.length n > 4 && String.sub n 0 4 = "rdf/" && String.contains n ':' then
    let r = String.sub n 4 (String.length n - 4) in
    match String.index_opt r ' ' with
    | Some k -> Some (String.sub r 0 k, String.sub r k (String.length r - k))
    | None -> Some (r, "")
  else None

(* a suffix's parts: the object kind (Link, Lang: a text in a language, its tag in the value; Typed (dt, shape)) and
   the graph *)
type okind = Link | Lang | Typed of string * string

let split_suffix s =
  let graph, s =
    match Rdf_util.find_sub s " graph " with
    | Some k -> Some (String.sub s (k + 7) (String.length s - k - 7)), String.sub s 0 k
    | None -> None, s
  in
  let kind =
    if s = "" then Link
    else if s = " @" then Lang
    else if String.length s > 3 && String.sub s 0 3 = " ^^" then
      let r = String.sub s 3 (String.length s - 3) in
      match String.index_opt r ' ' with
      | Some k -> Typed (String.sub r 0 k, String.sub r (k + 1) (String.length r - k - 1))
      | None -> Typed (r, "")
    else Typed (s, "?")
  in
  kind, graph

let suffix_of kind graph =
  (match kind with Link -> "" | Lang -> " @" | Typed (d, "") -> " ^^" ^ d | Typed (d, sh) -> " ^^" ^ d ^ " " ^ sh)
  ^ match graph with Some g -> " graph " ^ g | None -> ""

(* ---- literals and values ---- *)

let int_types =
  List.map (fun n -> T.xsd ^ n)
    [ "integer"; "int"; "long"; "short"; "byte"; "nonNegativeInteger"; "positiveInteger"; "negativeInteger"; "nonPositiveInteger";
      "unsignedLong"; "unsignedInt"; "unsignedShort"; "unsignedByte" ]

let xsd_float = T.xsd ^ "float"
let xsd_datetime = T.xsd ^ "dateTime"
let xsd_date = T.xsd ^ "date"

(* the range of an integer type, None for no bound on that side within 63 bits *)
let int_range dt =
  match String.sub dt (String.length T.xsd) (String.length dt - String.length T.xsd) with
  | "int" -> Some (-2147483648), Some 2147483647
  | "short" -> Some (-32768), Some 32767
  | "byte" -> Some (-128), Some 127
  | "nonNegativeInteger" | "unsignedLong" -> Some 0, None
  | "positiveInteger" -> Some 1, None
  | "negativeInteger" -> None, Some (-1)
  | "nonPositiveInteger" -> None, Some 0
  | "unsignedInt" -> Some 0, Some 4294967295
  | "unsignedShort" -> Some 0, Some 65535
  | "unsignedByte" -> Some 0, Some 255
  | _ -> None, None

(* [+-]?digits as a 63-bit int *)
let parse_int s =
  let n = String.length s in
  if n = 0 then None
  else
    let neg = s.[0] = '-' in
    let i0 = if s.[0] = '+' || s.[0] = '-' then 1 else 0 in
    if i0 >= n then None
    else begin
      let ok = ref true and v = ref 0 in
      for i = i0 to n - 1 do
        let c = s.[i] in
        if c < '0' || c > '9' then ok := false
        else begin
          let d = Char.code c - 48 in
          (* accumulate negatively: min_int has no positive twin *)
          if !v < (min_int + d) / 10 then ok := false else v := (!v * 10) - d
        end
      done;
      if not !ok then None else if neg then Some !v else if !v = min_int then None else Some (- !v)
    end

(* xsd:decimal [+-]?(d+(.d* )?|.d+): its value in units of 10^-digits, and digits (at most 18) *)
let parse_decimal s =
  let n = String.length s in
  match String.index_opt s '.' with
  | None -> Option.map (fun v -> v, 0) (parse_int s)
  | Some k ->
    let a = String.sub s 0 k and f = String.sub s (k + 1) (n - k - 1) in
    let digits = String.length f in
    let sign_only = a = "" || a = "+" || a = "-" in
    if digits > 18 || (sign_only && digits = 0) || not (String.for_all (fun c -> c >= '0' && c <= '9') f) then None
    else
      let neg = String.length a > 0 && a.[0] = '-' in
      let mag = (if sign_only then "" else if a.[0] = '+' || a.[0] = '-' then String.sub a 1 (String.length a - 1) else a) ^ f in
      if mag = "" || not (String.for_all (fun c -> c >= '0' && c <= '9') mag) then None
      else Option.map (fun v -> (if neg then -v else v), digits) (parse_int mag)

let pow10 d = let r = ref 1 in for _ = 1 to d do r := !r * 10 done; !r

(* a decimal's canonical form (XSD 1.0, 3.2.3.2): no sign for a positive one, a point with a digit each side, no
   other leading or trailing zero: 12.5, -0.5, 3.0 *)
let decimal_text m d =
  let a = abs m in
  let p = pow10 d in
  let f = if d = 0 then "" else Printf.sprintf "%0*d" d (a mod p) in
  let k = ref (String.length f) in
  while !k > 0 && f.[!k - 1] = '0' do decr k done;
  Printf.sprintf "%s%d.%s" (if m < 0 then "-" else "") (a / p) (if !k = 0 then "0" else String.sub f 0 !k)

(* the digits after the point of every decimal property: one property a predicate holds its decimals of at most 6
   digits after the point and of at most 4.6 x 10^12 (Money of 6 digits); the others are their text (shape "lex") *)
let decimal_digits = 6

(* a decimal at [decimal_digits] digits: (digits of its value, digits it writes after the point) -> its Money *)
let decimal_money (v, d) =
  if d <= decimal_digits then
    let k = pow10 (decimal_digits - d) in
    if abs v <= max_int / k then Some (v * k) else None
  else
    (* more digits than 6: exact only if the extra ones are zeros *)
    let k = pow10 (d - decimal_digits) in
    if v mod k = 0 then Some (v / k) else None

(* xsd:double and xsd:float: the XSD lexical forms only (OCaml's float_of_string takes more: _, hex, "inf") *)
let parse_float s =
  match s with
  | "INF" | "+INF" -> Some infinity
  | "-INF" -> Some neg_infinity
  | "NaN" -> Some nan
  | _ ->
    let n = String.length s in
    let ok = n > 0 && String.for_all (function '0' .. '9' | '+' | '-' | '.' | 'e' | 'E' -> true | _ -> false) s in
    let digit = String.exists (fun c -> c >= '0' && c <= '9') s in
    if ok && digit then float_of_string_opt s else None

let round32 f = Int32.float_of_bits (Int32.bits_of_float f)

(* the canonical form of a double (XSD 1.1: a mantissa d.ddd, an exponent), its digits the fewest that read back *)
let float_text ?(single = false) f =
  if Float.is_nan f then "NaN"
  else if f = infinity then "INF"
  else if f = neg_infinity then "-INF"
  else if f = 0. then (if 1. /. f < 0. then "-0.0E0" else "0.0E0")
  else begin
    let back s = let g = float_of_string s in if single then round32 g = f else g = f in
    let rec find p = let s = Printf.sprintf "%.*e" (p - 1) f in if p >= 17 || back s then s else find (p + 1) in
    let s = find 1 in
    (* "1.5e+03" -> "1.5E3"; "2e-05" -> "2.0E-5" *)
    let k = String.index s 'e' in
    let m = String.sub s 0 k and e = int_of_string (String.sub s (k + 1) (String.length s - k - 1)) in
    let m = if String.contains m '.' then m else m ^ ".0" in
    Printf.sprintf "%sE%d" m e
  end

(* ---- dates: proleptic Gregorian, astronomical years (XSD 1.1) ---- *)

let days_from_civil y m d =
  let y = if m <= 2 then y - 1 else y in
  let era = (if y >= 0 then y else y - 399) / 400 in
  let yoe = y - (era * 400) in
  let doy = (((153 * (m + if m > 2 then -3 else 9)) + 2) / 5) + d - 1 in
  let doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy in
  (era * 146097) + doe - 719468

let civil_from_days z =
  let z = z + 719468 in
  let era = (if z >= 0 then z else z - 146096) / 146097 in
  let doe = z - (era * 146097) in
  let yoe = (doe - (doe / 1460) + (doe / 36524) - (doe / 146096)) / 365 in
  let y = yoe + (era * 400) in
  let doy = doe - ((365 * yoe) + (yoe / 4) - (yoe / 100)) in
  let mp = ((5 * doy) + 2) / 153 in
  let d = doy - (((153 * mp) + 2) / 5) + 1 in
  let m = if mp < 10 then mp + 3 else mp - 9 in
  (if m <= 2 then y + 1 else y), m, d

let leap y = (y mod 4 = 0 && y mod 100 <> 0) || y mod 400 = 0
let month_days y m = match m with 2 -> if leap y then 29 else 28 | 4 | 6 | 9 | 11 -> 30 | _ -> 31

(* a date's or dateTime's text: (ms of its instant in UTC, its zone as written: "Z", "local" or "+hh:mm"), or None
   when it is not one or Cepheus cannot hold it exactly (finer than a millisecond) *)
let parse_date ~time s =
  let n = String.length s in
  let pos = ref 0 in
  let digits k = if !pos + k > n then None else let t = String.sub s !pos k in if String.for_all (fun c -> c >= '0' && c <= '9') t then (pos := !pos + k; Some (int_of_string t)) else None in
  let ch c = if !pos < n && s.[!pos] = c then (incr pos; true) else false in
  let ( let* ) = Option.bind in
  let neg = ch '-' in
  let y0 = !pos in
  while !pos < n && s.[!pos] >= '0' && s.[!pos] <= '9' do incr pos done;
  let ylen = !pos - y0 in
  let* y = if ylen < 4 || ylen > 9 || (ylen > 4 && s.[y0] = '0') then None else Some (int_of_string (String.sub s y0 ylen)) in
  let y = if neg then -y else y in
  let* () = if ch '-' then Some () else None in
  let* mo = digits 2 in
  let* () = if ch '-' then Some () else None in
  let* d = digits 2 in
  let* () = if mo >= 1 && mo <= 12 && d >= 1 && d <= month_days y mo then Some () else None in
  let* ms_of_day =
    if not time then Some 0
    else
      let* () = if ch 'T' then Some () else None in
      let* h = digits 2 in
      let* () = if ch ':' then Some () else None in
      let* mi = digits 2 in
      let* () = if ch ':' then Some () else None in
      let* se = digits 2 in
      let frac = if ch '.' then (let f0 = !pos in while !pos < n && s.[!pos] >= '0' && s.[!pos] <= '9' do incr pos done; Some (String.sub s f0 (!pos - f0))) else None in
      let* ms =
        match frac with
        | None -> Some 0
        | Some "" -> None
        | Some f ->
          let sig_ = String.length f > 3 && String.exists (fun c -> c <> '0') (String.sub f 3 (String.length f - 3)) in
          if sig_ then None else Some (int_of_string (String.sub (f ^ "000") 0 3))
      in
      if h = 24 && (mi <> 0 || se <> 0 || ms <> 0) then None
      else if h > 24 || mi > 59 || se > 59 then None
      else Some ((((h * 60) + mi) * 60 + se) * 1000 + ms)
  in
  let* zone, off =
    if !pos = n then Some ("local", 0)
    else if ch 'Z' then Some ("Z", 0)
    else
      let sign = if ch '+' then 1 else if ch '-' then -1 else 0 in
      let* () = if sign = 0 then None else Some () in
      let* zh = digits 2 in
      let* () = if ch ':' then Some () else None in
      let* zm = digits 2 in
      if zh > 14 || zm > 59 || (zh = 14 && zm > 0) then None
      else
        let o = sign * ((zh * 60) + zm) in
        Some ((if o = 0 then "Z" else Printf.sprintf "%c%02d:%02d" (if sign > 0 then '+' else '-') zh zm), o)
  in
  if !pos <> n then None
  else
    let day = days_from_civil y mo d in
    (* a dateTime with a zone is its instant; a date keeps its day (its zone said by the shape) *)
    let ms = (day * 86_400_000) + ms_of_day - (if time then off * 60_000 else 0) in
    Some (ms, zone)

let zone_offset zone = if zone = "Z" || zone = "local" then 0 else (let sign = if zone.[0] = '-' then -1 else 1 in sign * ((int_of_string (String.sub zone 1 2) * 60) + int_of_string (String.sub zone 4 2)))

let date_text ~time ms zone =
  let local = if time then ms + (zone_offset zone * 60_000) else ms in
  let day = if local >= 0 then local / 86_400_000 else -(((-local) + 86_399_999) / 86_400_000) in
  let r = local - (day * 86_400_000) in
  let y, m, d = civil_from_days day in
  let ys = if y < 0 then Printf.sprintf "-%04d" (-y) else Printf.sprintf "%04d" y in
  let z = if zone = "local" then "" else zone in
  if not time then Printf.sprintf "%s-%02d-%02d%s" ys m d z
  else
    let ms = r mod 1000 and s = r / 1000 in
    let frac = if ms = 0 then "" else (let f = Printf.sprintf ".%03d" ms in let k = ref (String.length f) in while f.[!k - 1] = '0' do decr k done; String.sub f 0 !k) in
    Printf.sprintf "%s-%02d-%02dT%02d:%02d:%02d%s%s" ys m d (s / 3600) (s / 60 mod 60) (s mod 60) frac z

(* a language tag as a value's start can hold it: BCP 47's characters (letters, digits, '-'), never '@' *)
let tag_ok l = l <> "" && String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' -> true | _ -> false) l

exception Bad_tag of string

(* a literal: its object kind and value, and the type of its property. Raises [Bad_tag] for a language tag that is
   not of BCP 47's characters (RDF 1.1 asks a well-formed one; RDF/XML's xml:lang and JSON-LD's @language can write
   any text) *)
let of_literal ~lex ~dt ~lang : okind * Value.typ * Value.t =
  if lang <> "" then if tag_ok lang then Lang, Ttext, Text (String.lowercase_ascii lang ^ "@" ^ lex) else raise (Bad_tag lang)
  else
    let lexical () = Typed (dt, "lex"), Value.Ttext, Value.Text lex in
    if dt = T.xsd_string then Typed (dt, ""), Ttext, Text lex
    else if List.mem dt int_types then
      match parse_int lex with
      | Some v ->
        let lo, hi = int_range dt in
        if (match lo with Some l -> v < l | None -> false) || (match hi with Some h -> v > h | None -> false) then lexical ()
        else Typed (dt, ""), Tint, Int v
      | None -> lexical ()
    else if dt = T.xsd_decimal then
      match Option.bind (parse_decimal lex) decimal_money with Some m -> Typed (dt, ""), Tmoney decimal_digits, Money m | None -> lexical ()
    else if dt = T.xsd_double || dt = xsd_float then
      match parse_float lex with
      | Some f -> Typed (dt, ""), Tfloat, Float (if dt = xsd_float then round32 f else f)
      | None -> lexical ()
    else if dt = T.xsd_boolean then
      match lex with
      | "true" | "1" -> Typed (dt, ""), Tbool, Bool true
      | "false" | "0" -> Typed (dt, ""), Tbool, Bool false
      | _ -> lexical ()
    else if dt = xsd_datetime || dt = xsd_date then
      match parse_date ~time:(dt = xsd_datetime) lex with Some (ms, zone) -> Typed (dt, zone), Tdate, Date ms | None -> lexical ()
    else Typed (dt, ""), Ttext, Text lex

(* the type of a property of a kind *)
let typ_of = function
  | Link -> Value.Tlink
  | Lang -> Ttext
  | Typed (_, "lex") -> Ttext
  | Typed (dt, _) ->
    if dt = T.xsd_string then Ttext
    else if List.mem dt int_types then Tint
    else if dt = T.xsd_decimal then Tmoney decimal_digits
    else if dt = T.xsd_double || dt = xsd_float then Tfloat
    else if dt = T.xsd_boolean then Tbool
    else if dt = xsd_datetime || dt = xsd_date then Tdate
    else Ttext

(* a value of a property of that kind, as an RDF literal *)
let to_literal kind (x : Value.t) : T.t =
  match kind, x with
  | Lang, Text s -> (
    match String.index_opt s '@' with
    | Some k -> Literal { lex = String.sub s (k + 1) (String.length s - k - 1); dt = T.lang_string; lang = String.sub s 0 k }
    | None -> Literal { lex = s; dt = T.xsd_string; lang = "" })
  | Typed (dt, _), Text s -> Literal { lex = s; dt; lang = "" }
  | Typed (dt, _), Int n -> Literal { lex = string_of_int n; dt; lang = "" }
  | Typed (dt, _), Money m -> Literal { lex = decimal_text m decimal_digits; dt; lang = "" }
  | Typed (dt, _), Float f -> Literal { lex = float_text ~single:(dt = xsd_float) f; dt; lang = "" }
  | Typed (dt, _), Bool b -> Literal { lex = (if b then "true" else "false"); dt; lang = "" }
  | Typed (dt, zone), Date ms -> Literal { lex = date_text ~time:(dt = xsd_datetime) ms zone; dt; lang = "" }
  | _, x -> Literal { lex = Value.to_string x; dt = T.xsd_string; lang = "" }

(* ---- the database's side: the vocabulary, the built-in things, the members of the rules' predicates ---- *)

let ( let* ) = Result.bind

(* where a load reads and writes: a database of this process ([backend db]), or a server's (bin/rdf_cmd.ml: its
   writes through a connection, its reads in this process's copy, followed) *)
type backend = {
  view : unit -> view;  (* the newest state, holding every group this backend wrote *)
  write : why:string -> op list -> (receipt, error) result;
  declare : prop list -> (int list, error) result;
  define : rule list -> (unit, error) result;
}

let backend db =
  { view = (fun () -> Cepheus.view db); write = (fun ~why ops -> Cepheus.write db ~why ops); declare = Cepheus.declare db;
    define = (fun rs -> Result.map ignore (Cepheus.define db rs)) }

(* Cepheus.Owl.setup over a backend: the vocabulary declared, owl:Thing and owl:Nothing made, once *)
let rec owl_setup (b : backend) =
  let* ids = b.declare (List.map (fun (n, typ, many, unique) -> prop ~many ~unique n typ) Owl.vocabulary) in
  let builtin = List.nth ids (List.length ids - 1) in
  let v = b.view () in
  let find s = match things v builtin (Text s) with t :: _ -> Some t | [] -> None in
  match find "Thing", find "Nothing" with
  | Some thing, Some nothing -> Ok (Cepheus__Owl.make ids ~thing ~nothing)
  | t, n -> (
    let ops = (match t with None -> [ Add (-1, builtin, Text "Thing") ] | Some _ -> []) @ (match n with None -> [ Add (-2, builtin, Text "Nothing") ] | Some _ -> []) in
    match b.write ~why:"cepheus: owl" ops with
    | Ok _ | Error (Not_unique _) -> owl_setup b
    | Error e -> Error e)

(* the classes and predicates the rules name, by IRI *)
let characteristic_classes =
  [ "FunctionalProperty", `All; "InverseFunctionalProperty", `All; "TransitiveProperty", `Link; "SymmetricProperty", `Link;
    "AsymmetricProperty", `Link; "IrreflexiveProperty", `Link ]

let nn_integer = T.xsd ^ "nonNegativeInteger"

(* the members the rules read: (predicate, suffix) *)
let rule_members =
  List.map (fun p -> p, "")
    [ T.rdfs ^ "subPropertyOf"; T.owl ^ "equivalentProperty"; T.owl ^ "inverseOf"; T.owl ^ "propertyDisjointWith";
      T.owl ^ "onProperty"; T.owl ^ "assertionProperty" ]
  @ List.concat_map (fun p -> [ p, " ^^" ^ nn_integer; p, " ^^" ^ T.xsd_integer ]) [ T.owl ^ "maxCardinality"; T.owl ^ "maxQualifiedCardinality" ]

(* the thing of an IRI in a view, if it has one. rdf/iri is many-valued and not unique: OWL's equality makes two
   things one, and the representative holds both IRIs (the engine's rewriting); the load keeps the table one thing an
   IRI. *)
let thing_of (v : view) (vo : vocab) iri = match things v vo.iri (Text iri) with t :: _ -> Some t | [] -> None

(* the property of a predicate's kind: a mapped one of the library, or "rdf/P suffix" *)
let property_of (v : view) (vo : vocab) ~pred ~suffix =
  if suffix = "" then match List.assoc_opt pred (mapped vo.o) with Some p -> Some p | None -> property v (name_of ~pred ~suffix)
  else property v (name_of ~pred ~suffix)

(* the member thing of a property (its description with rdf/predicate), if it has one *)
let member_of (v : view) (vo : vocab) p = List.find_opt (fun m -> values v m vo.predicate <> []) (things v vo.o.property (Link p))

let setup_via (b : backend) : (vocab, error) result =
  let view _ = b.view () and declare _ props = b.declare props and write _ ~why ops = b.write ~why ops in
  let db = () in
  let* o = owl_setup b in
  let* ids = declare db rdf_vocabulary in
  let vo =
    match ids with
    | [ iri; predicate; kind; source; loaded; disjoint_pair; different_pair; pdw_pair ] ->
      { o; iri; predicate; kind; source; loaded; disjoint_pair; different_pair; pdw_pair }
    | _ -> assert false
  in
  (* the rules' members: properties first *)
  let* _ = declare db (List.map (fun (pred, suffix) -> let k, _ = split_suffix suffix in prop ~many:true (name_of ~pred ~suffix) (typ_of k)) rule_members) in
  let v = view db in
  let ops = ref [] and next = ref 0 in
  let add op = ops := op :: !ops in
  let named = Hashtbl.create 16 in
  (* an IRI's thing, made in this group when missing *)
  let thing iri =
    match thing_of v vo iri with
    | Some t -> t
    | None -> (
      match Hashtbl.find_opt named iri with
      | Some k -> k
      | None -> decr next; let k = !next in Hashtbl.replace named iri k; add (Add (k, vo.iri, Text iri)); k)
  in
  let name_builtin t iri = if values v t vo.iri = [] && thing_of v vo iri = None then add (Add (t, vo.iri, Text iri)) in
  name_builtin o.thing (T.owl ^ "Thing");
  name_builtin o.nothing (T.owl ^ "Nothing");
  List.iter (fun (c, _) -> ignore (thing (T.owl ^ c))) characteristic_classes;
  ignore (thing T.rdf_nil);
  List.iter
    (fun (pred, suffix) ->
      match property_of v vo ~pred ~suffix with
      | Some p when member_of v vo p = None ->
        let t = thing pred in
        decr next;
        let m = !next in
        add (Add (m, vo.predicate, Link t)); add (Add (m, vo.kind, Text suffix)); add (Add (m, o.property, Link p))
      | _ -> ())
    (List.map (fun (p, _) -> p, "") (mapped o) @ rule_members);
  if !ops = [] then Ok vo
  else
    let* _ = write db ~why:"rdf: setup" (List.rev !ops) in
    Ok vo

let setup db = setup_via (backend db)

(* ---- the rules that give the members what is written about their predicates ----
   m, m2: members; t, t2: predicates' things; k: a member's suffix (two members of one kind: the same suffix). A
   property of literals takes no range, no inverse, no symmetry or transitivity: their heads would put a literal where a
   thing goes, which refuses the group (so those go to the members of links, suffix ""). *)

let rules (v : view) (vo : vocab) : rule list =
  let o = vo.o in
  let var n = Var n in
  let t = var 0 and m = var 1 and k = var 2 and t2 = var 3 and m2 = var 4 and q = var 5 and c = var 6 and r = var 7 in
  let pat e p v : pattern = { e; p; v } in
  let link_only = pat m vo.kind (Val (Text "")) in
  (* a rule, its variables numbered densely in the order they appear *)
  let rule name _ where head =
    let map = Hashtbl.create 8 and n = ref 0 in
    let tm = function Var x -> Var (match Hashtbl.find_opt map x with Some j -> j | None -> let j = !n in Hashtbl.replace map x j; incr n; j) | x -> x in
    let pt (a : pattern) = let e = tm a.e in let v = tm a.v in { a with e; v } in
    let where = List.map pt where in
    let head = pt head in
    { name = "rdf/map-" ^ name; vars = !n; where; ranges = []; head = Give head }
  in
  let need what = function Some x -> x | None -> failwith ("Rdf_map.rules: " ^ what ^ " is missing: run setup first") in
  let raw pred suffix = need pred (property_of v vo ~pred ~suffix) in
  let cls name = need name (thing_of v vo (T.owl ^ name)) in
  let tru = Val (Bool true) in
  let characteristic (cname, scope) field =
    rule ("char-" ^ cname) 3
      ([ pat t o.type_ (Thing (cls cname)); pat m vo.predicate t ] @ if scope = `Link then [ link_only ] else [])
      (pat m field tru)
  in
  let fields = [ o.functional; o.inverse_functional; o.transitive; o.symmetric; o.asymmetric; o.irreflexive ] in
  let per_kind name pred field ~links =
    rule name 6
      ([ pat t (raw pred "") t2; pat m vo.predicate t; pat m vo.kind k; pat m2 vo.predicate t2; pat m2 vo.kind k; pat m2 o.property q ]
       @ if links then [ link_only ] else [])
      (pat m field q)
  in
  let onp = raw (T.owl ^ "onProperty") "" in
  let on_property name extra ~links =
    rule ("onProperty-" ^ name) 8
      ([ pat r onp t; extra; pat m vo.predicate t; pat m o.property q ] @ if links then [ link_only ] else [])
      (pat r o.on_property q)
  in
  List.map2 characteristic characteristic_classes fields
  @ [ rule "domain" 7 [ pat t o.domain c; pat m vo.predicate t ] (pat m o.domain c);
      rule "range" 7 [ pat t o.range c; pat m vo.predicate t; link_only ] (pat m o.range c);
      per_kind "subPropertyOf" (T.rdfs ^ "subPropertyOf") o.sub_property_of ~links:false;
      per_kind "equivalentProperty" (T.owl ^ "equivalentProperty") o.equivalent_property ~links:false;
      per_kind "propertyDisjointWith" (T.owl ^ "propertyDisjointWith") o.property_disjoint_with ~links:false;
      per_kind "inverseOf" (T.owl ^ "inverseOf") o.inverse_of ~links:true;
      rule "disjointPair" 2 [ pat t vo.disjoint_pair t2 ] (pat t o.disjoint_with t2);
      rule "differentPair" 2 [ pat t vo.different_pair t2 ] (pat t o.different_from t2);
      rule "disjointPropertyPair" 6
        [ pat t vo.pdw_pair t2; pat m vo.predicate t; pat m vo.kind k; pat m2 vo.predicate t2; pat m2 vo.kind k; pat m2 o.property q ]
        (pat m o.property_disjoint_with q);
      on_property "someValuesFrom" (pat r o.some_values_from c) ~links:false;
      on_property "maxCardinality" (pat r o.max_cardinality (var 2)) ~links:false;
      on_property "maxQualifiedCardinality" (pat r o.max_qualified_cardinality (var 2)) ~links:false;
      on_property "allValuesFrom" (pat r o.all_values_from c) ~links:true;
      on_property "hasValue" (pat r o.has_value c) ~links:true;
      rule "assertionProperty" 8 [ pat r (raw (T.owl ^ "assertionProperty") "") t; pat m vo.predicate t; pat m o.property q ] (pat r o.assertion_property q) ]
  @ List.concat_map
      (fun (pred, field) ->
        List.map
          (fun dt -> rule (pred ^ "-" ^ dt) 2 [ pat r (raw (T.owl ^ pred) (" ^^" ^ T.xsd ^ dt)) (var 2) ] (pat r field (var 2)))
          [ "nonNegativeInteger"; "integer" ])
      [ "maxCardinality", o.max_cardinality; "maxQualifiedCardinality", o.max_qualified_cardinality ]

(* a literal as the database gives it back: its value's canonical form (the identity on canonical literals) *)
let canonical (t : T.t) =
  match t with
  | Literal { lex; dt; lang } -> let kind, _, value = of_literal ~lex ~dt ~lang in to_literal kind value
  | t -> t
