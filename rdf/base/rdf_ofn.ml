(* OWL 2 Functional-Style Syntax (W3C, OWL 2 Structural Specification and Functional-Style Syntax (Second Edition),
   2012: its grammar, sections 3.7 to 11 and 13, its terminal symbols, sections 2.2 to 2.4): a recursive-descent reader
   that reads one axiom at a time into Owl_struct and gives its triples at once through the W3C mapping
   (Owl_struct.to_triples), then calls [boundary] (a load cuts a group only between axioms). Memory holds one axiom.

   Terminal symbols as 2.2 cuts them: the delimiters = ( ) < > @ ^ end a name; a name holding ':' is an abbreviated
   IRI ("_:" a node ID), digits a number, letters a keyword; a string escapes only a quote and a backslash (a
   backslash before each), and it may span lines. The prefixes rdf:, rdfs:, xsd: and owl: are known (its Table 2); a
   prefix declared again takes its new IRI, the standard ones too (the approved W3C test FS2RDF-no-builtin-prefixes
   reads them so; tools declare them to their own IRIs). Relative IRIs are resolved against the base. Class
   expressions and data ranges nest at most [max_depth] deep. *)

module S = Rdf_src
module L = Rdf_lex
module O = Owl_struct
open Rdf_term

type tok =
  | Lp
  | Rp
  | Eq
  | Hats
  | Lang of string  (* a language tag, without '@' *)
  | Str of string  (* a quoted string, its escapes decoded *)
  | Full of string  (* a full IRI, resolved *)
  | Name of string  (* a name holding ':' (an abbreviated IRI, a prefix name), as written *)
  | Node of string  (* a node ID, without "_:" *)
  | Num of string
  | Word of string  (* a keyword *)
  | Eof

type st = {
  s : S.t;
  b : Buffer.t;
  base : string;
  prefixes : (string, string) Hashtbl.t;
  mutable tok : tok option;  (* the token read ahead *)
  mutable line : int;  (* where it starts *)
  mutable col : int;
  mutable depth : int;
  max_depth : int;
}

let fail_at st fmt = Printf.ksprintf (fun msg -> raise (S.Error { line = st.line; col = st.col; msg })) fmt

let standard = [ "rdf", rdf; "rdfs", rdfs; "xsd", xsd; "owl", owl ]

(* ---- the terminal symbols ---- *)

let delimiter c = c = 61 || c = 40 || c = 41 || c = 60 || c = 62 || c = 64 || c = 94

(* what may follow a terminal symbol that ends with no delimiter (2.2, step 6) *)
let after st what =
  let c = S.peek st.s in
  if not (c < 0 || c = 32 || c = 9 || c = 10 || c = 13 || c = 35 || delimiter c) then
    S.fail st.s "%s runs into the next character: a space, a comment or a delimiter = ( ) < > @ ^ goes between" what

(* quotedString, the opening quote consumed: a backslash escapes a quote or a backslash, a line break is its own *)
let quoted st =
  let b = st.b in
  Buffer.clear b;
  let rec go () =
    L.room st.s b;
    let c = S.peek st.s in
    if c < 0 then S.fail st.s "a string not closed by '\"'"
    else if c = 34 then S.skip st.s
    else if c = 92 then begin
      S.skip st.s;
      match S.peek st.s with
      | 34 -> Buffer.add_char b '"'; S.skip st.s; go ()
      | 92 -> Buffer.add_char b '\\'; S.skip st.s; go ()
      | _ -> S.fail st.s "a string's escapes are \\\" and \\\\ alone"
    end
    else if c < 0x80 then (Buffer.add_char b (Char.unsafe_chr c); S.skip st.s; go ())
    else (S.skip st.s; L.add_cp b (L.utf8_rest st.s c); go ())
  in
  go ();
  Buffer.contents b

let word_end c = c < 0 || c = 32 || c = 9 || c = 10 || c = 13 || c = 35 || c = 34 || delimiter c

let resolve st iri =
  if is_absolute iri then iri
  else if st.base = "" then fail_at st "a relative IRI <%s> and no base to resolve it against" iri
  else Rdf_term.resolve ~base:st.base iri

let lex st =
  ignore (L.ws st.s);
  st.line <- st.s.line;
  st.col <- S.col st.s;
  let c = S.peek st.s in
  if c < 0 then Eof
  else
    match c with
    | 40 -> S.skip st.s; Lp
    | 41 -> S.skip st.s; Rp
    | 61 -> S.skip st.s; Eq
    | 94 -> if S.peek_at st.s 1 = 94 then (S.skip st.s; S.skip st.s; Hats) else fail_at st "'^^' was expected"
    | 64 -> S.skip st.s; let t = L.langtag st.s st.b in after st "a language tag"; Lang t
    | 60 -> S.skip st.s; Full (resolve st (L.iriref st.s st.b))
    | 34 -> S.skip st.s; let v = quoted st in after st "a string"; Str v
    | 62 -> fail_at st "'>' closes no IRI"
    | _ ->
      let b = st.b in
      Buffer.clear b;
      let rec go () = L.room st.s b; let c = S.peek st.s in if not (word_end c) then (Buffer.add_char b (Char.unsafe_chr c); S.skip st.s; go ()) in
      go ();
      let w = Buffer.contents b in
      if S.peek st.s = 34 then fail_at st "%s runs into a string" w;
      if bad_utf8 w >= 0 then fail_at st "a name that is not UTF-8";
      if String.length w >= 2 && w.[0] = '_' && w.[1] = ':' then
        if String.length w = 2 then fail_at st "a node ID needs a name after \"_:\"" else Node (String.sub w 2 (String.length w - 2))
      else if String.contains w ':' then Name w
      else if String.for_all (fun c -> c >= '0' && c <= '9') w then Num w
      else Word w

let peek st = match st.tok with Some t -> t | None -> let t = lex st in st.tok <- Some t; t
let next st = let t = peek st in st.tok <- None; t

let describe = function
  | Lp -> "'('"
  | Rp -> "')'"
  | Eq -> "'='"
  | Hats -> "'^^'"
  | Lang l -> "the language tag @" ^ l
  | Str _ -> "a string"
  | Full i -> "<" ^ i ^ ">"
  | Name n -> n
  | Node n -> "_:" ^ n
  | Num n -> n
  | Word w -> w
  | Eof -> "the end of the document"

let expect st t what = match next st with x when x = t -> () | x -> fail_at st "%s was expected, not %s" what (describe x)
let lp st kw = expect st Lp (Printf.sprintf "'(' after %s" kw)
let rp st kw = expect st Rp (Printf.sprintf "')' closing %s" kw)

(* an abbreviated IRI expanded: the part up to its first ':' names a prefix *)
let expand st n =
  let i = String.index n ':' in
  let p = String.sub n 0 i in
  match Hashtbl.find_opt st.prefixes p with
  | Some ns -> ns ^ String.sub n (i + 1) (String.length n - i - 1)
  | None -> fail_at st "the prefix %s: is not declared" p

(* ---- the grammar ---- *)

let iri st what = match next st with Full i -> i | Name n -> expand st n | t -> fail_at st "%s (an IRI) was expected, not %s" what (describe t)

let is_iri = function Full _ | Name _ -> true | _ -> false

let deeper st = st.depth <- st.depth + 1; if st.depth > st.max_depth then fail_at st "expressions nested deeper than %d" st.max_depth
let shallower st = st.depth <- st.depth - 1

let individual st what =
  match next st with
  | Full i -> O.Named i
  | Name n -> O.Named (expand st n)
  | Node n -> O.Anonymous n
  | t -> fail_at st "%s (an individual) was expected, not %s" what (describe t)

let literal st =
  match next st with
  | Str lex -> (
    match peek st with
    | Hats -> ignore (next st); let dt = iri st "a datatype after '^^'" in { O.lex; dt; lang = "" }
    | Lang lang -> ignore (next st); { O.lex; dt = lang_string; lang }
    | _ -> { O.lex; dt = xsd_string; lang = "" })
  | t -> fail_at st "a literal was expected, not %s" (describe t)

let number st what =
  match next st with
  | Num n -> (match int_of_string_opt n with Some k -> k | None -> fail_at st "%s %s is too large" what n)
  | t -> fail_at st "%s (a nonnegative integer) was expected, not %s" what (describe t)

(* items until ')' (consumed): at least [least] *)
let items st kw least f =
  let rec go acc = match peek st with Rp -> ignore (next st); List.rev acc | _ -> go (f () :: acc) in
  let l = go [] in
  if List.length l < least then fail_at st "%s holds at least %d operands" kw least;
  l

let object_property st =
  match next st with
  | Full i -> O.Prop i
  | Name n -> O.Prop (expand st n)
  | Word "ObjectInverseOf" -> lp st "ObjectInverseOf"; let p = iri st "an object property" in rp st "ObjectInverseOf"; O.Inverse p
  | t -> fail_at st "an object property expression was expected, not %s" (describe t)

let data_ranges = [ "DataIntersectionOf"; "DataUnionOf"; "DataComplementOf"; "DataOneOf"; "DatatypeRestriction" ]

let class_exprs =
  [ "ObjectIntersectionOf"; "ObjectUnionOf"; "ObjectComplementOf"; "ObjectOneOf"; "ObjectSomeValuesFrom"; "ObjectAllValuesFrom";
    "ObjectHasValue"; "ObjectHasSelf"; "ObjectMinCardinality"; "ObjectMaxCardinality"; "ObjectExactCardinality"; "DataSomeValuesFrom";
    "DataAllValuesFrom"; "DataHasValue"; "DataMinCardinality"; "DataMaxCardinality"; "DataExactCardinality" ]

let axioms =
  [ "Declaration"; "SubClassOf"; "EquivalentClasses"; "DisjointClasses"; "DisjointUnion"; "SubObjectPropertyOf"; "EquivalentObjectProperties";
    "DisjointObjectProperties"; "InverseObjectProperties"; "ObjectPropertyDomain"; "ObjectPropertyRange"; "FunctionalObjectProperty";
    "InverseFunctionalObjectProperty"; "ReflexiveObjectProperty"; "IrreflexiveObjectProperty"; "SymmetricObjectProperty";
    "AsymmetricObjectProperty"; "TransitiveObjectProperty"; "SubDataPropertyOf"; "EquivalentDataProperties"; "DisjointDataProperties";
    "DataPropertyDomain"; "DataPropertyRange"; "FunctionalDataProperty"; "DatatypeDefinition"; "HasKey"; "SameIndividual";
    "DifferentIndividuals"; "ClassAssertion"; "ObjectPropertyAssertion"; "NegativeObjectPropertyAssertion"; "DataPropertyAssertion";
    "NegativeDataPropertyAssertion"; "AnnotationAssertion"; "SubAnnotationPropertyOf"; "AnnotationPropertyDomain"; "AnnotationPropertyRange" ]

let rec data_range st =
  match next st with
  | Full i -> O.Datatype i
  | Name n -> O.Datatype (expand st n)
  | Word kw when not (List.mem kw data_ranges) -> fail_at st "a data range was expected, not %s" kw
  | Word kw -> (
    deeper st;
    lp st kw;
    let r =
      match kw with
      | "DataIntersectionOf" -> O.DataIntersectionOf (items st kw 2 (fun () -> data_range st))
      | "DataUnionOf" -> O.DataUnionOf (items st kw 2 (fun () -> data_range st))
      | "DataComplementOf" -> let d = data_range st in rp st kw; O.DataComplementOf d
      | "DataOneOf" -> O.DataOneOf (items st kw 1 (fun () -> literal st))
      | "DatatypeRestriction" ->
        let dt = iri st "a datatype" in
        O.DatatypeRestriction (dt, items st kw 1 (fun () -> let f = iri st "a facet" in f, literal st))
      | _ -> assert false
    in
    shallower st;
    r)
  | t -> fail_at st "a data range was expected, not %s" (describe t)

let rec class_expr st =
  match next st with
  | Full i -> O.Class i
  | Name n -> O.Class (expand st n)
  | Word kw when not (List.mem kw class_exprs) -> fail_at st "a class expression was expected, not %s" kw
  | Word kw ->
    deeper st;
    lp st kw;
    let card k =
      let n = number st "a cardinality" in
      let p = object_property st in
      let c = match peek st with Rp -> None | _ -> Some (class_expr st) in
      rp st kw;
      k n p c
    in
    let dcard k =
      let n = number st "a cardinality" in
      let p = iri st "a data property" in
      let d = match peek st with Rp -> None | _ -> Some (data_range st) in
      rp st kw;
      k n p d
    in
    (* DPE1 ... DPEn DR: data properties, then the range *)
    let quantified k =
      let l = items st kw 2 (fun () -> if is_iri (peek st) then `Iri (iri st "") else `Range (data_range st)) in
      let rec split = function
        | [ `Iri d ] -> [], O.Datatype d
        | [ `Range r ] -> [], r
        | `Iri p :: r -> let ps, d = split r in p :: ps, d
        | `Range _ :: _ -> fail_at st "%s names its data properties, then one data range" kw
        | [] -> assert false
      in
      let ps, d = split l in
      k ps d
    in
    let r =
      match kw with
      | "ObjectIntersectionOf" -> O.ObjectIntersectionOf (items st kw 2 (fun () -> class_expr st))
      | "ObjectUnionOf" -> O.ObjectUnionOf (items st kw 2 (fun () -> class_expr st))
      | "ObjectComplementOf" -> let c = class_expr st in rp st kw; O.ObjectComplementOf c
      | "ObjectOneOf" -> O.ObjectOneOf (items st kw 1 (fun () -> individual st "an individual"))
      | "ObjectSomeValuesFrom" -> let p = object_property st in let c = class_expr st in rp st kw; O.ObjectSomeValuesFrom (p, c)
      | "ObjectAllValuesFrom" -> let p = object_property st in let c = class_expr st in rp st kw; O.ObjectAllValuesFrom (p, c)
      | "ObjectHasValue" -> let p = object_property st in let a = individual st "the value" in rp st kw; O.ObjectHasValue (p, a)
      | "ObjectHasSelf" -> let p = object_property st in rp st kw; O.ObjectHasSelf p
      | "ObjectMinCardinality" -> card (fun n p c -> O.ObjectMinCardinality (n, p, c))
      | "ObjectMaxCardinality" -> card (fun n p c -> O.ObjectMaxCardinality (n, p, c))
      | "ObjectExactCardinality" -> card (fun n p c -> O.ObjectExactCardinality (n, p, c))
      | "DataSomeValuesFrom" -> quantified (fun ps d -> O.DataSomeValuesFrom (ps, d))
      | "DataAllValuesFrom" -> quantified (fun ps d -> O.DataAllValuesFrom (ps, d))
      | "DataHasValue" -> let p = iri st "a data property" in let l = literal st in rp st kw; O.DataHasValue (p, l)
      | "DataMinCardinality" -> dcard (fun n p d -> O.DataMinCardinality (n, p, d))
      | "DataMaxCardinality" -> dcard (fun n p d -> O.DataMaxCardinality (n, p, d))
      | "DataExactCardinality" -> dcard (fun n p d -> O.DataExactCardinality (n, p, d))
      | _ -> assert false
    in
    shallower st;
    r
  | t -> fail_at st "a class expression was expected, not %s" (describe t)

let annotation_value st =
  match peek st with
  | Full _ | Name _ -> O.Iri_value (iri st "")
  | Node n -> ignore (next st); O.Anonymous_value n
  | Str _ -> O.Literal_value (literal st)
  | t -> fail_at st "an annotation's value (an IRI, a node ID or a literal) was expected, not %s" (describe t)

let rec annotations st =
  match peek st with
  | Word "Annotation" ->
    ignore (next st);
    deeper st;
    lp st "Annotation";
    let nested = annotations st in
    let property = iri st "an annotation property" in
    let value = annotation_value st in
    rp st "Annotation";
    shallower st;
    let a = { O.property; value; nested } in
    a :: annotations st
  | _ -> []

let entity st =
  match next st with
  | Word kw ->
    lp st kw;
    let i = iri st kw in
    rp st kw;
    (match kw with
     | "Class" -> O.Class_entity i
     | "Datatype" -> O.Datatype_entity i
     | "ObjectProperty" -> O.Object_property_entity i
     | "DataProperty" -> O.Data_property_entity i
     | "AnnotationProperty" -> O.Annotation_property_entity i
     | "NamedIndividual" -> O.Named_individual_entity i
     | _ -> fail_at st "an entity (Class, Datatype, ObjectProperty, DataProperty, AnnotationProperty, NamedIndividual) was expected, not %s" kw)
  | t -> fail_at st "an entity was expected, not %s" (describe t)

(* an axiom, its keyword read: its '(' to its ')' *)
let axiom st kw =
  if not (List.mem kw axioms) then fail_at st "no axiom is named %s" kw;
  lp st kw;
  let anns = annotations st in
  let close k = rp st kw; k in
  let one f = let x = f () in close x in
  let two f g = let x = f () in let y = g () in close (x, y) in
  let ce () = class_expr st and op () = object_property st and dp () = iri st "a data property" and ind () = individual st "an individual" in
  let kind =
    match kw with
    | "Declaration" -> O.Declaration (one (fun () -> entity st))
    | "SubClassOf" -> let a, b = two ce ce in O.SubClassOf (a, b)
    | "EquivalentClasses" -> O.EquivalentClasses (items st kw 2 ce)
    | "DisjointClasses" -> O.DisjointClasses (items st kw 2 ce)
    | "DisjointUnion" -> let c = iri st "a class" in O.DisjointUnion (c, items st kw 2 ce)
    | "SubObjectPropertyOf" ->
      let sub =
        match peek st with
        | Word "ObjectPropertyChain" -> ignore (next st); lp st "ObjectPropertyChain"; O.Chain (items st "ObjectPropertyChain" 2 op)
        | _ -> O.Sub (op ())
      in
      O.SubObjectPropertyOf (sub, one op)
    | "EquivalentObjectProperties" -> O.EquivalentObjectProperties (items st kw 2 op)
    | "DisjointObjectProperties" -> O.DisjointObjectProperties (items st kw 2 op)
    | "InverseObjectProperties" -> let a, b = two op op in O.InverseObjectProperties (a, b)
    | "ObjectPropertyDomain" -> let p, c = two op ce in O.ObjectPropertyDomain (p, c)
    | "ObjectPropertyRange" -> let p, c = two op ce in O.ObjectPropertyRange (p, c)
    | "FunctionalObjectProperty" -> O.FunctionalObjectProperty (one op)
    | "InverseFunctionalObjectProperty" -> O.InverseFunctionalObjectProperty (one op)
    | "ReflexiveObjectProperty" -> O.ReflexiveObjectProperty (one op)
    | "IrreflexiveObjectProperty" -> O.IrreflexiveObjectProperty (one op)
    | "SymmetricObjectProperty" -> O.SymmetricObjectProperty (one op)
    | "AsymmetricObjectProperty" -> O.AsymmetricObjectProperty (one op)
    | "TransitiveObjectProperty" -> O.TransitiveObjectProperty (one op)
    | "SubDataPropertyOf" -> let a, b = two dp dp in O.SubDataPropertyOf (a, b)
    | "EquivalentDataProperties" -> O.EquivalentDataProperties (items st kw 2 dp)
    | "DisjointDataProperties" -> O.DisjointDataProperties (items st kw 2 dp)
    | "DataPropertyDomain" -> let p, c = two dp ce in O.DataPropertyDomain (p, c)
    | "DataPropertyRange" -> let p, d = two dp (fun () -> data_range st) in O.DataPropertyRange (p, d)
    | "FunctionalDataProperty" -> O.FunctionalDataProperty (one dp)
    | "DatatypeDefinition" -> let t, d = two (fun () -> iri st "a datatype") (fun () -> data_range st) in O.DatatypeDefinition (t, d)
    | "HasKey" ->
      let c = ce () in
      lp st "HasKey's object properties";
      let ops = items st kw 0 op in
      lp st "HasKey's data properties";
      let dps = items st kw 0 dp in
      O.HasKey (close c, ops, dps)
    | "SameIndividual" -> O.SameIndividual (items st kw 2 ind)
    | "DifferentIndividuals" -> O.DifferentIndividuals (items st kw 2 ind)
    | "ClassAssertion" -> let c, a = two ce ind in O.ClassAssertion (c, a)
    | "ObjectPropertyAssertion" -> let p = op () in let a, b = two ind ind in O.ObjectPropertyAssertion (p, a, b)
    | "NegativeObjectPropertyAssertion" -> let p = op () in let a, b = two ind ind in O.NegativeObjectPropertyAssertion (p, a, b)
    | "DataPropertyAssertion" -> let p = dp () in let a, l = two ind (fun () -> literal st) in O.DataPropertyAssertion (p, a, l)
    | "NegativeDataPropertyAssertion" -> let p = dp () in let a, l = two ind (fun () -> literal st) in O.NegativeDataPropertyAssertion (p, a, l)
    | "AnnotationAssertion" ->
      let p = iri st "an annotation property" in
      let s = match next st with Full i -> O.Named i | Name n -> O.Named (expand st n) | Node n -> O.Anonymous n | t -> fail_at st "an annotation's subject (an IRI or a node ID) was expected, not %s" (describe t) in
      O.AnnotationAssertion (p, s, one (fun () -> annotation_value st))
    | "SubAnnotationPropertyOf" -> let a, b = two (fun () -> iri st "an annotation property") (fun () -> iri st "an annotation property") in O.SubAnnotationPropertyOf (a, b)
    | "AnnotationPropertyDomain" -> let p, u = two (fun () -> iri st "an annotation property") (fun () -> iri st "a domain") in O.AnnotationPropertyDomain (p, u)
    | "AnnotationPropertyRange" -> let p, u = two (fun () -> iri st "an annotation property") (fun () -> iri st "a range") in O.AnnotationPropertyRange (p, u)
    | _ -> assert false
  in
  { O.annotations = anns; kind }

(* ---- the document ---- *)

let prefix st =
  lp st "Prefix";
  let n = match next st with Name n -> n | t -> fail_at st "a prefix name (letters and ':') was expected, not %s" (describe t) in
  let k = String.length n in
  if n.[k - 1] <> ':' || String.index n ':' <> k - 1 then fail_at st "a prefix name ends with its one ':', not %s" n;
  let p = String.sub n 0 (k - 1) in
  expect st Eq "'=' after the prefix name";
  let ns = match next st with Full i -> i | t -> fail_at st "the prefix's IRI <...> was expected, not %s" (describe t) in
  rp st "Prefix";
  Hashtbl.replace st.prefixes p ns

(* a document: [header] once its header is read, [axiom] for each axiom, in order *)
let read ?(base = "") ?(max_depth = 256) (s : S.t) ~header ~axiom:axiom_ =
  let st = { s; b = Buffer.create 256; base; prefixes = Hashtbl.create 16; tok = None; line = 1; col = 1; depth = 0; max_depth } in
  List.iter (fun (p, ns) -> Hashtbl.replace st.prefixes p ns) standard;
  (* a UTF-8 byte order mark, as some editors write one *)
  if S.peek_at s 0 = 0xEF && S.peek_at s 1 = 0xBB && S.peek_at s 2 = 0xBF then (S.skip s; S.skip s; S.skip s);
  let rec prefixes () =
    match next st with
    | Word "Prefix" -> prefix st; prefixes ()
    | Word "Ontology" -> ()
    | t -> fail_at st "Prefix(...) or Ontology(...) was expected, not %s" (describe t)
  in
  prefixes ();
  lp st "Ontology";
  let iri_opt () = if is_iri (peek st) then Some (iri st "") else None in
  let o_iri = iri_opt () in
  let version = if o_iri <> None then iri_opt () else None in
  let rec imports () =
    match peek st with
    | Word "Import" -> ignore (next st); lp st "Import"; let i = iri st "the imported document" in rp st "Import"; i :: imports ()
    | _ -> []
  in
  let imports = imports () in
  let annotations = annotations st in
  header { O.iri = o_iri; version; imports; annotations; axioms = [] };
  let rec axioms () =
    match next st with
    | Rp -> ()
    | Word kw -> axiom_ (axiom st kw); axioms ()
    | t -> fail_at st "an axiom or the ')' closing Ontology was expected, not %s" (describe t)
  in
  axioms ();
  match next st with Eof -> () | t -> fail_at st "nothing may follow the closing ')' of Ontology(, not %s" (describe t)

(** Read a document: [quad] for each triple of the W3C mapping, [boundary] after the header and after each axiom *)
let parse ?base ?max_depth (s : S.t) ~(quad : quad -> unit) ~(boundary : unit -> unit) =
  let blanks = ref 0 in
  let blank () = incr blanks; Blank ("#" ^ string_of_int !blanks) in
  read ?base ?max_depth s
    ~header:(fun h -> O.header_triples ~quad ~blank h; boundary ())
    ~axiom:(fun a -> O.to_triples ~quad ~blank a; boundary ())

(** A whole document as the structural model: its header and its axioms in their order *)
let document ?base ?max_depth (s : S.t) =
  let h = ref None and l = ref [] in
  read ?base ?max_depth s ~header:(fun x -> h := Some x) ~axiom:(fun a -> l := a :: !l);
  { (Option.get !h) with O.axioms = List.rev !l }
