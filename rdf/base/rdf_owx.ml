(* OWL/XML (W3C, OWL 2 Web Ontology Language XML Serialization (Second Edition), 2012: its schema and the rules of
   its section 3), the format Protégé saves .owx files in, and often .owl ones: the root <Ontology> in the OWL
   namespace, its children read one at a time over Rdf_xmllex, each axiom into Owl_struct and its triples given at once
   through the W3C mapping (Owl_struct.to_triples), then [boundary] (a load cuts a group only between axioms). Memory
   holds one axiom.

   As 3.1 says: every value the schema types xsd:anyURI (the IRI attributes, ontologyIRI, versionIRI, datatypeIRI,
   facet, the text of <IRI> and <Import>) is resolved against the base in scope (xml:base, else the document's); an
   abbreviatedIRI is expanded by the document's <Prefix> elements, each name declared once. The prefixes rdf:,
   rdfs:, xsd: and owl: are known, as in the functional syntax; a <Prefix> may give them another IRI. A literal's
   xml:lang is read on <Literal> itself; with no datatypeIRI (or rdf:PlainLiteral, as older Protégé writes it) a
   literal with a language is "abc"@en, one without is "abc"^^xsd:string. Every element is in the OWL namespace, in
   the order the schema gives: <Prefix>es, <Import>s, the annotations of the document, then the axioms. *)

module S = Rdf_src
module O = Owl_struct
open Rdf_term
open Rdf_xmllex

type st = {
  prefixes : (string, string) Hashtbl.t;
  declared : (string, unit) Hashtbl.t;  (* the prefix names a <Prefix> gave *)
}

let standard = [ "rdf", rdf; "rdfs", rdfs; "xsd", xsd; "owl", owl ]

(* an error at an element's '<' *)
let bad (n : node) fmt =
  let line, col = match n with Element e -> e.line, e.col | Text _ -> 0, 0 in
  Printf.ksprintf (fun msg -> raise (S.Error { line; col; msg })) fmt

let local = function Element e -> e.local | Text _ -> ""
let attrs = function Element e -> e.attrs | Text _ -> []
let tag = function Element e -> "<" ^ e.qname ^ ">" | Text _ -> "text"

(* the base inside an element: its xml:base resolved against the one outside *)
let base_in base n = fst (base_lang (attrs n) base "")

(* an element's child elements, each in the OWL namespace; text between them only space *)
let kids n =
  match n with
  | Text _ -> []
  | Element e ->
    List.filter_map
      (function
        | Element c as k -> if c.ns <> owl then bad k "<%s> is not an element of OWL/XML (its namespace is <%s>, not <%s>)" c.qname c.ns owl else Some k
        | Text t -> if only_space t then None else bad n "text inside %s, which holds elements only" (tag n))
      e.children

(* an element's text; no element inside *)
let text n =
  match n with
  | Text t -> t
  | Element e ->
    String.concat "" (List.map (function Text t -> t | Element _ as k -> bad k "an element inside %s, which holds text only" (tag n)) e.children)

let absolute n base r =
  let r' = Rdf_term.resolve ~base r in
  if not (is_absolute r') then bad n "the IRI %s is relative and no base resolves it" r else r'

(* an xsd:anyURI value: its spaces collapsed (xsd:anyURI's whiteSpace is collapse), resolved against the base *)
let any_uri n base v = absolute n base (String.trim v)

let attr n a = attr_find (attrs n) "" a

let expand st n s =
  match String.index_opt s ':' with
  | None -> bad n "the abbreviated IRI %s has no prefix name (pre:local)" s
  | Some k -> (
    let p = String.sub s 0 k and l = String.sub s (k + 1) (String.length s - k - 1) in
    match Hashtbl.find_opt st.prefixes p with
    | Some ns -> ns ^ l
    | None -> bad n "the prefix %s: of %s is not declared by a <Prefix>" p s)

(* an entity's IRI: exactly one of its IRI and abbreviatedIRI attributes *)
let entity_iri st base n =
  match attr n "IRI", attr n "abbreviatedIRI" with
  | Some i, None -> any_uri n base i
  | None, Some a -> expand st n (String.trim a)
  | Some _, Some _ -> bad n "%s has both an IRI and an abbreviatedIRI: one only" (tag n)
  | None, None -> bad n "%s needs an IRI or an abbreviatedIRI attribute" (tag n)

(* <IRI> or <AbbreviatedIRI>: its text *)
let iri_element st base n =
  let base = base_in base n in
  match local n with
  | "IRI" -> Some (any_uri n base (text n))
  | "AbbreviatedIRI" -> Some (expand st n (String.trim (text n)))
  | _ -> None

let expect what n = function Some x -> x | None -> bad n "%s was expected, not %s" what (tag n)

let named st base kind n = if local n = kind then entity_iri st (base_in base n) n else bad n "<%s> was expected, not %s" kind (tag n)

let individual st base n =
  let base = base_in base n in
  match local n with
  | "NamedIndividual" -> O.Named (entity_iri st base n)
  | "AnonymousIndividual" -> (match attr n "nodeID" with Some id when id <> "" -> O.Anonymous id | _ -> bad n "<AnonymousIndividual> needs a nodeID")
  | _ -> bad n "an individual (<NamedIndividual>, <AnonymousIndividual>) was expected, not %s" (tag n)

let literal base n =
  if local n <> "Literal" then bad n "<Literal> was expected, not %s" (tag n);
  let base = base_in base n in
  let lex = text n in
  let lang = match attr_find (attrs n) xml_ns "lang" with Some l -> l | None -> "" in
  let dt = match attr n "datatypeIRI" with Some d -> Some (any_uri n base d) | None -> None in
  match dt, lang with
  | None, "" -> { O.lex; dt = xsd_string; lang = "" }
  | Some d, "" -> { O.lex; dt = d; lang = "" }
  | None, l -> { O.lex; dt = lang_string; lang = l }
  | Some d, l when d = O.rdf_plain_literal || d = lang_string -> { O.lex; dt = lang_string; lang = l }
  | Some d, _ -> bad n "a <Literal> of datatype <%s> with an xml:lang: a language goes with rdf:langString only" d

let object_property st base n =
  let base = base_in base n in
  match local n with
  | "ObjectProperty" -> O.Prop (entity_iri st base n)
  | "ObjectInverseOf" -> (match kids n with [ p ] -> O.Inverse (named st base "ObjectProperty" p) | _ -> bad n "<ObjectInverseOf> holds one <ObjectProperty>")
  | _ -> bad n "an object property expression (<ObjectProperty>, <ObjectInverseOf>) was expected, not %s" (tag n)

let is_object_property n = match local n with "ObjectProperty" | "ObjectInverseOf" -> true | _ -> false

let at_least n k l = if List.length l < k then bad n "%s holds at least %d operands" (tag n) k else l

let cardinality n =
  match attr n "cardinality" with
  | Some c when c <> "" && String.for_all (fun ch -> ch >= '0' && ch <= '9') (String.trim c) -> (
    match int_of_string_opt (String.trim c) with Some k -> k | None -> bad n "the cardinality %s is too large" c)
  | Some c -> bad n "the cardinality %S is not a nonnegative integer" c
  | None -> bad n "%s needs a cardinality attribute" (tag n)

let rec data_range st base n =
  let base = base_in base n in
  let ks = kids n in
  match local n with
  | "Datatype" -> O.Datatype (entity_iri st base n)
  | "DataIntersectionOf" -> O.DataIntersectionOf (at_least n 2 (List.map (data_range st base) ks))
  | "DataUnionOf" -> O.DataUnionOf (at_least n 2 (List.map (data_range st base) ks))
  | "DataComplementOf" -> (match ks with [ d ] -> O.DataComplementOf (data_range st base d) | _ -> bad n "<DataComplementOf> holds one data range")
  | "DataOneOf" -> O.DataOneOf (at_least n 1 (List.map (literal base) ks))
  | "DatatypeRestriction" -> (
    match ks with
    | d :: (_ :: _ as fs) ->
      let facet f =
        if local f <> "FacetRestriction" then bad f "<FacetRestriction> was expected, not %s" (tag f);
        let fb = base_in base f in
        let iri = match attr f "facet" with Some i -> any_uri f fb i | None -> bad f "<FacetRestriction> needs a facet attribute" in
        match kids f with [ l ] -> iri, literal fb l | _ -> bad f "<FacetRestriction> holds one <Literal>"
      in
      O.DatatypeRestriction (named st base "Datatype" d, List.map facet fs)
    | _ -> bad n "<DatatypeRestriction> holds a <Datatype> and its <FacetRestriction>s")
  | _ -> bad n "a data range was expected, not %s" (tag n)

let rec class_expr st base n =
  let base = base_in base n in
  let ks = kids n in
  let ce = class_expr st base and ope = object_property st base and dp = named st base "DataProperty" in
  let card k =
    let c = cardinality n in
    match ks with
    | [ p ] -> k c (ope p) None
    | [ p; e ] -> k c (ope p) (Some (ce e))
    | _ -> bad n "%s holds an object property expression and at most one class expression" (tag n)
  in
  let dcard k =
    let c = cardinality n in
    match ks with
    | [ p ] -> k c (dp p) None
    | [ p; d ] -> k c (dp p) (Some (data_range st base d))
    | _ -> bad n "%s holds a <DataProperty> and at most one data range" (tag n)
  in
  (* DataProperty+ then a data range *)
  let quantified k =
    match List.rev ks with
    | d :: (_ :: _ as ps) -> k (List.rev_map dp ps) (data_range st base d)
    | _ -> bad n "%s holds its <DataProperty>s, then one data range" (tag n)
  in
  match local n with
  | "Class" -> O.Class (entity_iri st base n)
  | "ObjectIntersectionOf" -> O.ObjectIntersectionOf (at_least n 2 (List.map ce ks))
  | "ObjectUnionOf" -> O.ObjectUnionOf (at_least n 2 (List.map ce ks))
  | "ObjectComplementOf" -> (match ks with [ c ] -> O.ObjectComplementOf (ce c) | _ -> bad n "<ObjectComplementOf> holds one class expression")
  | "ObjectOneOf" -> O.ObjectOneOf (at_least n 1 (List.map (individual st base) ks))
  | "ObjectSomeValuesFrom" -> (match ks with [ p; c ] -> O.ObjectSomeValuesFrom (ope p, ce c) | _ -> bad n "<ObjectSomeValuesFrom> holds a property and a class expression")
  | "ObjectAllValuesFrom" -> (match ks with [ p; c ] -> O.ObjectAllValuesFrom (ope p, ce c) | _ -> bad n "<ObjectAllValuesFrom> holds a property and a class expression")
  | "ObjectHasValue" -> (match ks with [ p; a ] -> O.ObjectHasValue (ope p, individual st base a) | _ -> bad n "<ObjectHasValue> holds a property and an individual")
  | "ObjectHasSelf" -> (match ks with [ p ] -> O.ObjectHasSelf (ope p) | _ -> bad n "<ObjectHasSelf> holds one property")
  | "ObjectMinCardinality" -> card (fun c p e -> O.ObjectMinCardinality (c, p, e))
  | "ObjectMaxCardinality" -> card (fun c p e -> O.ObjectMaxCardinality (c, p, e))
  | "ObjectExactCardinality" -> card (fun c p e -> O.ObjectExactCardinality (c, p, e))
  | "DataSomeValuesFrom" -> quantified (fun ps d -> O.DataSomeValuesFrom (ps, d))
  | "DataAllValuesFrom" -> quantified (fun ps d -> O.DataAllValuesFrom (ps, d))
  | "DataHasValue" -> (match ks with [ p; l ] -> O.DataHasValue (dp p, literal base l) | _ -> bad n "<DataHasValue> holds a <DataProperty> and a <Literal>")
  | "DataMinCardinality" -> dcard (fun c p d -> O.DataMinCardinality (c, p, d))
  | "DataMaxCardinality" -> dcard (fun c p d -> O.DataMaxCardinality (c, p, d))
  | "DataExactCardinality" -> dcard (fun c p d -> O.DataExactCardinality (c, p, d))
  | _ -> bad n "a class expression was expected, not %s" (tag n)

let annotation_value st base n =
  match local n with
  | "Literal" -> O.Literal_value (literal base n)
  | "AnonymousIndividual" -> (match individual st base n with O.Anonymous a -> O.Anonymous_value a | O.Named _ -> assert false)
  | _ -> O.Iri_value (expect "an annotation's value (<IRI>, <AbbreviatedIRI>, <AnonymousIndividual>, <Literal>)" n (iri_element st base n))

(* the leading <Annotation>s of a list of children, and the rest *)
let rec annotations st base = function
  | a :: r when local a = "Annotation" ->
    let ab = base_in base a in
    let ann =
      let nested, rest = annotations st ab (kids a) in
      match rest with
      | [ p; v ] -> { O.property = named st ab "AnnotationProperty" p; value = annotation_value st ab v; nested }
      | _ -> bad a "<Annotation> holds its annotations, an <AnnotationProperty> and a value"
    in
    let more, rest = annotations st base r in
    ann :: more, rest
  | l -> [], l

let entity st base n =
  let base = base_in base n in
  let i = entity_iri st base n in
  match local n with
  | "Class" -> O.Class_entity i
  | "Datatype" -> O.Datatype_entity i
  | "ObjectProperty" -> O.Object_property_entity i
  | "DataProperty" -> O.Data_property_entity i
  | "AnnotationProperty" -> O.Annotation_property_entity i
  | "NamedIndividual" -> O.Named_individual_entity i
  | _ -> bad n "an entity (<Class>, <Datatype>, <ObjectProperty>, <DataProperty>, <AnnotationProperty>, <NamedIndividual>) was expected, not %s" (tag n)

let axiom st base n =
  let base = base_in base n in
  let anns, ks = annotations st base (kids n) in
  let ce = class_expr st base and ope = object_property st base and dp = named st base "DataProperty" and ind = individual st base in
  let ap = named st base "AnnotationProperty" in
  let shape what = bad n "<%s> holds %s" (local n) what in
  let many k f = at_least n k (List.map f ks) in
  let kind =
    match local n, ks with
    | "Declaration", [ e ] -> O.Declaration (entity st base e)
    | "Declaration", _ -> shape "one entity"
    | "SubClassOf", [ a; b ] -> O.SubClassOf (ce a, ce b)
    | "SubClassOf", _ -> shape "two class expressions"
    | "EquivalentClasses", _ -> O.EquivalentClasses (many 2 ce)
    | "DisjointClasses", _ -> O.DisjointClasses (many 2 ce)
    | "DisjointUnion", c :: (_ :: _ :: _ as l) -> O.DisjointUnion (named st base "Class" c, List.map ce l)
    | "DisjointUnion", _ -> shape "a <Class> and at least two class expressions"
    | "SubObjectPropertyOf", [ s; p ] ->
      let sub =
        if local s = "ObjectPropertyChain" then O.Chain (at_least s 2 (List.map (object_property st (base_in base s)) (kids s)))
        else O.Sub (ope s)
      in
      O.SubObjectPropertyOf (sub, ope p)
    | "SubObjectPropertyOf", _ -> shape "a property expression (or an <ObjectPropertyChain>) and a property expression"
    | "EquivalentObjectProperties", _ -> O.EquivalentObjectProperties (many 2 ope)
    | "DisjointObjectProperties", _ -> O.DisjointObjectProperties (many 2 ope)
    | "InverseObjectProperties", [ a; b ] -> O.InverseObjectProperties (ope a, ope b)
    | "InverseObjectProperties", _ -> shape "two property expressions"
    | "ObjectPropertyDomain", [ p; c ] -> O.ObjectPropertyDomain (ope p, ce c)
    | "ObjectPropertyRange", [ p; c ] -> O.ObjectPropertyRange (ope p, ce c)
    | ("ObjectPropertyDomain" | "ObjectPropertyRange"), _ -> shape "a property expression and a class expression"
    | "FunctionalObjectProperty", [ p ] -> O.FunctionalObjectProperty (ope p)
    | "InverseFunctionalObjectProperty", [ p ] -> O.InverseFunctionalObjectProperty (ope p)
    | "ReflexiveObjectProperty", [ p ] -> O.ReflexiveObjectProperty (ope p)
    | "IrreflexiveObjectProperty", [ p ] -> O.IrreflexiveObjectProperty (ope p)
    | "SymmetricObjectProperty", [ p ] -> O.SymmetricObjectProperty (ope p)
    | "AsymmetricObjectProperty", [ p ] -> O.AsymmetricObjectProperty (ope p)
    | "TransitiveObjectProperty", [ p ] -> O.TransitiveObjectProperty (ope p)
    | ( "FunctionalObjectProperty" | "InverseFunctionalObjectProperty" | "ReflexiveObjectProperty" | "IrreflexiveObjectProperty"
      | "SymmetricObjectProperty" | "AsymmetricObjectProperty" | "TransitiveObjectProperty" ), _ -> shape "one property expression"
    | "SubDataPropertyOf", [ a; b ] -> O.SubDataPropertyOf (dp a, dp b)
    | "SubDataPropertyOf", _ -> shape "two <DataProperty>s"
    | "EquivalentDataProperties", _ -> O.EquivalentDataProperties (many 2 dp)
    | "DisjointDataProperties", _ -> O.DisjointDataProperties (many 2 dp)
    | "DataPropertyDomain", [ p; c ] -> O.DataPropertyDomain (dp p, ce c)
    | "DataPropertyDomain", _ -> shape "a <DataProperty> and a class expression"
    | "DataPropertyRange", [ p; d ] -> O.DataPropertyRange (dp p, data_range st base d)
    | "DataPropertyRange", _ -> shape "a <DataProperty> and a data range"
    | "FunctionalDataProperty", [ p ] -> O.FunctionalDataProperty (dp p)
    | "FunctionalDataProperty", _ -> shape "one <DataProperty>"
    | "DatatypeDefinition", [ t; d ] -> O.DatatypeDefinition (named st base "Datatype" t, data_range st base d)
    | "DatatypeDefinition", _ -> shape "a <Datatype> and a data range"
    | "HasKey", c :: r ->
      let rec split = function p :: r when is_object_property p -> let a, b = split r in ope p :: a, b | r -> [], List.map dp r in
      let ops, dps = split r in
      O.HasKey (ce c, ops, dps)
    | "HasKey", [] -> shape "a class expression, then its object properties, then its data properties"
    | "SameIndividual", _ -> O.SameIndividual (many 2 ind)
    | "DifferentIndividuals", _ -> O.DifferentIndividuals (many 2 ind)
    | "ClassAssertion", [ c; a ] -> O.ClassAssertion (ce c, ind a)
    | "ClassAssertion", _ -> shape "a class expression and an individual"
    | "ObjectPropertyAssertion", [ p; a; b ] -> O.ObjectPropertyAssertion (ope p, ind a, ind b)
    | "NegativeObjectPropertyAssertion", [ p; a; b ] -> O.NegativeObjectPropertyAssertion (ope p, ind a, ind b)
    | ("ObjectPropertyAssertion" | "NegativeObjectPropertyAssertion"), _ -> shape "a property expression and two individuals"
    | "DataPropertyAssertion", [ p; a; l ] -> O.DataPropertyAssertion (dp p, ind a, literal base l)
    | "NegativeDataPropertyAssertion", [ p; a; l ] -> O.NegativeDataPropertyAssertion (dp p, ind a, literal base l)
    | ("DataPropertyAssertion" | "NegativeDataPropertyAssertion"), _ -> shape "a <DataProperty>, an individual and a <Literal>"
    | "AnnotationAssertion", [ p; s; v ] ->
      let subject =
        if local s = "AnonymousIndividual" then ind s
        else O.Named (expect "an annotation's subject (<IRI>, <AbbreviatedIRI>, <AnonymousIndividual>)" s (iri_element st base s))
      in
      O.AnnotationAssertion (ap p, subject, annotation_value st base v)
    | "AnnotationAssertion", _ -> shape "an <AnnotationProperty>, a subject and a value"
    | "SubAnnotationPropertyOf", [ a; b ] -> O.SubAnnotationPropertyOf (ap a, ap b)
    | "SubAnnotationPropertyOf", _ -> shape "two <AnnotationProperty>s"
    | "AnnotationPropertyDomain", [ p; i ] -> O.AnnotationPropertyDomain (ap p, expect "<IRI> or <AbbreviatedIRI>" i (iri_element st base i))
    | "AnnotationPropertyRange", [ p; i ] -> O.AnnotationPropertyRange (ap p, expect "<IRI> or <AbbreviatedIRI>" i (iri_element st base i))
    | ("AnnotationPropertyDomain" | "AnnotationPropertyRange"), _ -> shape "an <AnnotationProperty> and an <IRI> or <AbbreviatedIRI>"
    | l, _ -> bad n "no axiom is named %s" l
  in
  { O.annotations = anns; kind }

(* a document: [header] once its header is read, [axiom] for each axiom, in order *)
let read ?(base = "") ?(max_depth = 256) (s : S.t) ~header:header_ ~axiom:axiom_ =
  let x = make ~max_depth s in
  let st = { prefixes = Hashtbl.create 16; declared = Hashtbl.create 16 } in
  List.iter (fun (p, ns) -> Hashtbl.replace st.prefixes p ns) standard;
  let base = match String.index_opt base '#' with Some k -> String.sub base 0 k | None -> base in
  prolog x;
  if peek x <> 60 then fail s "OWL/XML: an element was expected";
  let line = s.line and col = S.col s in
  let t = start_tag x [] in
  let root = Element { ns = t.tns; local = t.tlocal; qname = t.tqname; attrs = t.tattrs; children = []; scope = t.tscope; line; col } in
  if t.tns <> owl || t.tlocal <> "Ontology" then bad root "OWL/XML: the root element is <%s>, not <Ontology> in the namespace <%s>" t.tqname owl;
  let base = base_in base root in
  let o_iri = Option.map (any_uri root base) (attr root "ontologyIRI") in
  let version = Option.map (any_uri root base) (attr root "versionIRI") in
  if version <> None && o_iri = None then bad root "a versionIRI with no ontologyIRI";
  (* the schema's order: Prefix*, Import*, Annotation*, then the axioms; the header's triples before the first axiom *)
  let phase = ref 0 and imports = ref [] and anns = ref [] in
  let header () =
    if !phase < 3 then begin
      phase := 3;
      header_ { O.iri = o_iri; version; imports = List.rev !imports; annotations = List.rev !anns; axioms = [] }
    end
  in
  let child n =
    (match n with Element e when e.ns <> owl -> bad n "<%s> is not an element of OWL/XML (its namespace is <%s>, not <%s>)" e.qname e.ns owl | _ -> ());
    let after what k = if !phase > k then bad n "a <%s> after %s: the order is <Prefix>es, <Import>s, the annotations, then the axioms" (local n) what in
    let nb = base_in base n in
    match local n with
    | "Prefix" ->
      after "the imports, annotations or axioms" 0;
      let name = match attr n "name" with Some p when not (String.contains p ':') -> p | Some p -> bad n "the prefix name %S holds ':'" p | None -> bad n "<Prefix> needs a name" in
      let iri = match attr n "IRI" with Some i -> any_uri n nb i | None -> bad n "<Prefix> needs an IRI" in
      if Hashtbl.mem st.declared name then bad n "the prefix %s: is declared by two <Prefix> elements" name;
      Hashtbl.replace st.declared name ();
      Hashtbl.replace st.prefixes name iri
    | "Import" -> after "the annotations or axioms" 1; phase := 1; imports := any_uri n nb (text n) :: !imports
    | "Annotation" when !phase < 3 -> phase := 2; anns := List.rev_append (fst (annotations st base [ n ])) !anns
    | _ ->
      header ();
      axiom_ (axiom st base n)
  in
  if not t.empty then root_children x t ~text:(fun s' -> if not (only_space s') then fail s "OWL/XML: text inside <Ontology>") child;
  header ();
  after_root x

(** Reads an OWL/XML document from [s]: its triples through [quad] (blank nodes the mapping makes are "#1", "#2"...;
    an anonymous individual is the blank node of its nodeID), [boundary] after the document's header and after each
    axiom. Relative IRIs are resolved against [base] (or the root's xml:base); elements nest at most [max_depth]
    deep. Raises [Rdf_src.Error] with the line and column of the element at fault. *)
let parse ?base ?max_depth (s : S.t) ~(quad : quad -> unit) ~(boundary : unit -> unit) =
  let blanks = ref 0 in
  let blank () = incr blanks; Blank ("#" ^ string_of_int !blanks) in
  read ?base ?max_depth s
    ~header:(fun h -> O.header_triples ~quad ~blank h; boundary ())
    ~axiom:(fun a -> O.to_triples ~quad ~blank a; boundary ())

(** A whole OWL/XML document as the structural model: its header and its axioms in their order (no triple made) *)
let document ?base ?max_depth (s : S.t) =
  let h = ref None and l = ref [] in
  read ?base ?max_depth s ~header:(fun x -> h := Some x) ~axiom:(fun a -> l := a :: !l);
  { (Option.get !h) with O.axioms = List.rev !l }
