(* The OWL 2 structural model (W3C, OWL 2 Web Ontology Language Structural Specification and Functional-Style Syntax
   (Second Edition), 2012, sections 5 to 11): entities, property expressions, data ranges, class expressions, axioms
   with their annotations, and a document's header; and its mapping to RDF triples (W3C, OWL 2 Mapping to RDF Graphs
   (Second Edition), 2012, section 2: Table 1, the annotations of Table 2, the annotated axioms of 2.3). The readers of
   the functional syntax and of OWL/XML build an axiom at a time and give its triples at once through [quad], as the
   RDF parsers do: the database holds RDF, one way in.

   Every blank node the mapping makes comes from [blank], fresh at each use (2.1); an anonymous individual is the
   blank node of its node ID, the same one wherever the document names it. An operand that two main triples share (the
   middle classes of EquivalentClasses( A B C )) is mapped once, its node used by both.

   The way back (OWL 2 Mapping to RDF Graphs, section 3) reads a whole graph into axioms, its tables in their order:
   the header (Table 4), the redundant triples (Table 5), the declarations (Tables 6 to 8), the kinds of the names
   (Table 9), the annotations (Table 10), the expressions (Tables 11 to 15, until none is left to read), the annotated
   axioms (Table 17) before the others (Table 16), then OWL 1's forms (Table 18). A name used with no declaration is
   declared by its use, as the OWL API's parser does, since OWL 2 DL declares every class, datatype and property it
   names (Structural Specification, 5.8.1). Each axiom comes with the triples it was read from; a triple no axiom
   reads is given back apart. The printer writes an axiom in the functional syntax, on one line. *)

open Rdf_term

type iri = string

(** A literal as RDF 1.1 holds it: "abc" is xsd:string, "abc"@en is rdf:langString with its tag *)
type literal = { lex : string; dt : iri; lang : string }

(** A named individual, or an anonymous one by its node ID (without "_:") *)
type individual = Named of iri | Anonymous of string

(** An object property, or the inverse of one (ObjectInverseOf) *)
type object_property = Prop of iri | Inverse of iri

type data_range =
  | Datatype of iri
  | DataIntersectionOf of data_range list
  | DataUnionOf of data_range list
  | DataComplementOf of data_range
  | DataOneOf of literal list
  | DatatypeRestriction of iri * (iri * literal) list  (* the datatype, its facets and their values *)

type class_expr =
  | Class of iri
  | ObjectIntersectionOf of class_expr list
  | ObjectUnionOf of class_expr list
  | ObjectComplementOf of class_expr
  | ObjectOneOf of individual list
  | ObjectSomeValuesFrom of object_property * class_expr
  | ObjectAllValuesFrom of object_property * class_expr
  | ObjectHasValue of object_property * individual
  | ObjectHasSelf of object_property
  | ObjectMinCardinality of int * object_property * class_expr option
  | ObjectMaxCardinality of int * object_property * class_expr option
  | ObjectExactCardinality of int * object_property * class_expr option
  | DataSomeValuesFrom of iri list * data_range
  | DataAllValuesFrom of iri list * data_range
  | DataHasValue of iri * literal
  | DataMinCardinality of int * iri * data_range option
  | DataMaxCardinality of int * iri * data_range option
  | DataExactCardinality of int * iri * data_range option

type entity =
  | Class_entity of iri
  | Datatype_entity of iri
  | Object_property_entity of iri
  | Data_property_entity of iri
  | Annotation_property_entity of iri
  | Named_individual_entity of iri

type annotation_value = Iri_value of iri | Anonymous_value of string | Literal_value of literal

(** An annotation: its property, its value, and the annotations of the annotation *)
type annotation = { property : iri; value : annotation_value; nested : annotation list }

(** The sub-property side of SubObjectPropertyOf: a property expression, or a chain of them *)
type sub_object = Sub of object_property | Chain of object_property list

type axiom_kind =
  | Declaration of entity
  | SubClassOf of class_expr * class_expr
  | EquivalentClasses of class_expr list
  | DisjointClasses of class_expr list
  | DisjointUnion of iri * class_expr list
  | SubObjectPropertyOf of sub_object * object_property
  | EquivalentObjectProperties of object_property list
  | DisjointObjectProperties of object_property list
  | InverseObjectProperties of object_property * object_property
  | ObjectPropertyDomain of object_property * class_expr
  | ObjectPropertyRange of object_property * class_expr
  | FunctionalObjectProperty of object_property
  | InverseFunctionalObjectProperty of object_property
  | ReflexiveObjectProperty of object_property
  | IrreflexiveObjectProperty of object_property
  | SymmetricObjectProperty of object_property
  | AsymmetricObjectProperty of object_property
  | TransitiveObjectProperty of object_property
  | SubDataPropertyOf of iri * iri
  | EquivalentDataProperties of iri list
  | DisjointDataProperties of iri list
  | DataPropertyDomain of iri * class_expr
  | DataPropertyRange of iri * data_range
  | FunctionalDataProperty of iri
  | DatatypeDefinition of iri * data_range
  | HasKey of class_expr * object_property list * iri list
  | SameIndividual of individual list
  | DifferentIndividuals of individual list
  | ClassAssertion of class_expr * individual
  | ObjectPropertyAssertion of object_property * individual * individual
  | NegativeObjectPropertyAssertion of object_property * individual * individual
  | DataPropertyAssertion of iri * individual * literal
  | NegativeDataPropertyAssertion of iri * individual * literal
  | AnnotationAssertion of iri * individual * annotation_value  (* the property, the subject (an IRI or a node ID), the value *)
  | SubAnnotationPropertyOf of iri * iri
  | AnnotationPropertyDomain of iri * iri
  | AnnotationPropertyRange of iri * iri

(** An axiom and its annotations *)
type axiom = { annotations : annotation list; kind : axiom_kind }

(** A document: its owl:Ontology IRI and version IRI, its imports (kept, never followed), its annotations, its axioms *)
type ontology = { iri : string option; version : string option; imports : string list; annotations : annotation list; axioms : axiom list }

(* ---- the mapping to triples ---- *)

let rdf_plain_literal = rdf ^ "PlainLiteral"
let xsd_non_negative_integer = xsd ^ "nonNegativeInteger"

(** A literal's RDF term: "abc@"^^rdf:PlainLiteral is "abc", "abc@en"^^rdf:PlainLiteral is "abc"@en (Table 1) *)
let literal_term (l : literal) =
  if l.dt = rdf_plain_literal then
    match String.rindex_opt l.lex '@' with
    | Some i ->
      let lex = String.sub l.lex 0 i and lang = String.sub l.lex (i + 1) (String.length l.lex - i - 1) in
      Rdf_term.literal ~lang lex
    | None -> Literal { lex = l.lex; dt = l.dt; lang = "" }
  else Literal { lex = l.lex; dt = l.dt; lang = l.lang }

let individual_term = function Named i -> Iri i | Anonymous b -> Blank b

let value_term = function Iri_value i -> Iri i | Anonymous_value b -> Blank b | Literal_value l -> literal_term l

type out = { quad : quad -> unit; blank : unit -> t }

let emit o s p x = o.quad { s; p; o = x; g = None }

let o_ s = owl ^ s

(* T(SEQ y1 ... yn) *)
let rec seq o f = function
  | [] -> Iri rdf_nil
  | y :: r ->
    let x = o.blank () in
    emit o x rdf_first (f y);
    emit o x rdf_rest (seq o f r);
    x

let ope o = function
  | Prop p -> Iri p
  | Inverse p -> let x = o.blank () in emit o x (o_ "inverseOf") (Iri p); x

let rec data_range o = function
  | Datatype d -> Iri d
  | DataIntersectionOf l -> datatype_node o (o_ "intersectionOf") (seq o (data_range o) l)
  | DataUnionOf l -> datatype_node o (o_ "unionOf") (seq o (data_range o) l)
  | DataComplementOf d -> datatype_node o (o_ "datatypeComplementOf") (data_range o d)
  | DataOneOf l -> datatype_node o (o_ "oneOf") (seq o literal_term l)
  | DatatypeRestriction (dt, facets) ->
    let x = o.blank () in
    emit o x rdf_type (Iri (rdfs ^ "Datatype"));
    emit o x (o_ "onDatatype") (Iri dt);
    emit o x (o_ "withRestrictions") (seq o (fun (f, v) -> let y = o.blank () in emit o y f (literal_term v); y) facets);
    x

and datatype_node o p v =
  let x = o.blank () in
  emit o x rdf_type (Iri (rdfs ^ "Datatype"));
  emit o x p v;
  x

let cardinality n = Literal { lex = string_of_int n; dt = xsd_non_negative_integer; lang = "" }

let rec class_expr o = function
  | Class c -> Iri c
  | ObjectIntersectionOf l -> class_node o (o_ "intersectionOf") (seq o (class_expr o) l)
  | ObjectUnionOf l -> class_node o (o_ "unionOf") (seq o (class_expr o) l)
  | ObjectComplementOf c -> class_node o (o_ "complementOf") (class_expr o c)
  | ObjectOneOf l -> class_node o (o_ "oneOf") (seq o individual_term l)
  | ObjectSomeValuesFrom (p, c) -> restriction o (ope o p) [ o_ "someValuesFrom", class_expr o c ]
  | ObjectAllValuesFrom (p, c) -> restriction o (ope o p) [ o_ "allValuesFrom", class_expr o c ]
  | ObjectHasValue (p, a) -> restriction o (ope o p) [ o_ "hasValue", individual_term a ]
  | ObjectHasSelf p -> restriction o (ope o p) [ o_ "hasSelf", Literal { lex = "true"; dt = xsd_boolean; lang = "" } ]
  | ObjectMinCardinality (n, p, c) -> object_card o "minCardinality" "minQualifiedCardinality" n p c
  | ObjectMaxCardinality (n, p, c) -> object_card o "maxCardinality" "maxQualifiedCardinality" n p c
  | ObjectExactCardinality (n, p, c) -> object_card o "cardinality" "qualifiedCardinality" n p c
  | DataSomeValuesFrom (ps, d) -> data_quantified o "someValuesFrom" ps d
  | DataAllValuesFrom (ps, d) -> data_quantified o "allValuesFrom" ps d
  | DataHasValue (p, l) -> restriction o (Iri p) [ o_ "hasValue", literal_term l ]
  | DataMinCardinality (n, p, d) -> data_card o "minCardinality" "minQualifiedCardinality" n p d
  | DataMaxCardinality (n, p, d) -> data_card o "maxCardinality" "maxQualifiedCardinality" n p d
  | DataExactCardinality (n, p, d) -> data_card o "cardinality" "qualifiedCardinality" n p d

and class_node o p v =
  let x = o.blank () in
  emit o x rdf_type (Iri (o_ "Class"));
  emit o x p v;
  x

(* _:x rdf:type owl:Restriction . _:x owl:onProperty T(P) . and the rest *)
and restriction o p rest =
  let x = o.blank () in
  emit o x rdf_type (Iri (o_ "Restriction"));
  emit o x (o_ "onProperty") p;
  List.iter (fun (q, v) -> emit o x q v) rest;
  x

and object_card o plain qualified n p = function
  | None -> restriction o (ope o p) [ o_ plain, cardinality n ]
  | Some c -> restriction o (ope o p) [ o_ qualified, cardinality n; o_ "onClass", class_expr o c ]

and data_card o plain qualified n p = function
  | None -> restriction o (Iri p) [ o_ plain, cardinality n ]
  | Some d -> restriction o (Iri p) [ o_ qualified, cardinality n; o_ "onDataRange", data_range o d ]

and data_quantified o q ps d =
  match ps with
  | [ p ] -> restriction o (Iri p) [ o_ q, data_range o d ]
  | ps ->
    (* n >= 2: owl:onProperties in place of owl:onProperty *)
    let x = o.blank () in
    emit o x rdf_type (Iri (o_ "Restriction"));
    emit o x (o_ "onProperties") (seq o (fun p -> Iri p) ps);
    emit o x (o_ q) (data_range o d);
    x

(* TANN(ann, y), Table 2 *)
let rec annotate o y (a : annotation) =
  let v = value_term a.value in
  emit o y a.property v;
  if a.nested <> [] then begin
    let x = o.blank () in
    emit o x rdf_type (Iri (o_ "Annotation"));
    emit o x (o_ "annotatedSource") y;
    emit o x (o_ "annotatedProperty") (Iri a.property);
    emit o x (o_ "annotatedTarget") v;
    List.iter (annotate o x) a.nested
  end

(* An axiom without its annotations: its main triples (2.3.1; one each pair of 2.3.2's), which the caller emits, or
   the blank node that stands for it (2.3.3); every other triple (its operands', its lists') is emitted here *)
type shape = Main of (t * string * t) list | Node of t

(* the main triples of consecutive pairs, each operand mapped once *)
let pairs f p l =
  let ts = List.map f l in
  let rec go = function a :: (b :: _ as r) -> (a, p, b) :: go r | _ -> [] in
  Main (go ts)

(* _:x rdf:type C . _:x owl:members T(SEQ ...) . *)
let members o c ts =
  let x = o.blank () in
  emit o x rdf_type (Iri (o_ c));
  emit o x (o_ "members") (seq o Fun.id ts);
  Node x

let typed s c = Main [ s, rdf_type, Iri c ]

(* a negative assertion's node: its source, its property, its target *)
let negative o source prop target_p target =
  let x = o.blank () in
  emit o x rdf_type (Iri (o_ "NegativePropertyAssertion"));
  emit o x (o_ "sourceIndividual") source;
  emit o x (o_ "assertionProperty") prop;
  emit o x target_p target;
  Node x

let shape o = function
  | Declaration e ->
    let i, c =
      match e with
      | Class_entity i -> i, o_ "Class"
      | Datatype_entity i -> i, rdfs ^ "Datatype"
      | Object_property_entity i -> i, o_ "ObjectProperty"
      | Data_property_entity i -> i, o_ "DatatypeProperty"
      | Annotation_property_entity i -> i, o_ "AnnotationProperty"
      | Named_individual_entity i -> i, o_ "NamedIndividual"
    in
    typed (Iri i) c
  | SubClassOf (a, b) -> let a = class_expr o a in Main [ a, rdfs ^ "subClassOf", class_expr o b ]
  | EquivalentClasses l -> pairs (class_expr o) (o_ "equivalentClass") l
  | DisjointClasses [ a; b ] -> let a = class_expr o a in Main [ a, o_ "disjointWith", class_expr o b ]
  | DisjointClasses l -> members o "AllDisjointClasses" (List.map (class_expr o) l)
  | DisjointUnion (c, l) -> Main [ Iri c, o_ "disjointUnionOf", seq o (class_expr o) l ]
  | SubObjectPropertyOf (Sub a, b) -> let a = ope o a in Main [ a, rdfs ^ "subPropertyOf", ope o b ]
  | SubObjectPropertyOf (Chain l, b) -> let b = ope o b in Main [ b, o_ "propertyChainAxiom", seq o (ope o) l ]
  | EquivalentObjectProperties l -> pairs (ope o) (o_ "equivalentProperty") l
  | DisjointObjectProperties [ a; b ] -> let a = ope o a in Main [ a, o_ "propertyDisjointWith", ope o b ]
  | DisjointObjectProperties l -> members o "AllDisjointProperties" (List.map (ope o) l)
  | InverseObjectProperties (a, b) -> let a = ope o a in Main [ a, o_ "inverseOf", ope o b ]
  | ObjectPropertyDomain (p, c) -> let p = ope o p in Main [ p, rdfs ^ "domain", class_expr o c ]
  | ObjectPropertyRange (p, c) -> let p = ope o p in Main [ p, rdfs ^ "range", class_expr o c ]
  | FunctionalObjectProperty p -> typed (ope o p) (o_ "FunctionalProperty")
  | InverseFunctionalObjectProperty p -> typed (ope o p) (o_ "InverseFunctionalProperty")
  | ReflexiveObjectProperty p -> typed (ope o p) (o_ "ReflexiveProperty")
  | IrreflexiveObjectProperty p -> typed (ope o p) (o_ "IrreflexiveProperty")
  | SymmetricObjectProperty p -> typed (ope o p) (o_ "SymmetricProperty")
  | AsymmetricObjectProperty p -> typed (ope o p) (o_ "AsymmetricProperty")
  | TransitiveObjectProperty p -> typed (ope o p) (o_ "TransitiveProperty")
  | SubDataPropertyOf (a, b) -> Main [ Iri a, rdfs ^ "subPropertyOf", Iri b ]
  | EquivalentDataProperties l -> pairs (fun p -> Iri p) (o_ "equivalentProperty") l
  | DisjointDataProperties [ a; b ] -> Main [ Iri a, o_ "propertyDisjointWith", Iri b ]
  | DisjointDataProperties l -> members o "AllDisjointProperties" (List.map (fun p -> Iri p) l)
  | DataPropertyDomain (p, c) -> Main [ Iri p, rdfs ^ "domain", class_expr o c ]
  | DataPropertyRange (p, d) -> Main [ Iri p, rdfs ^ "range", data_range o d ]
  | FunctionalDataProperty p -> typed (Iri p) (o_ "FunctionalProperty")
  | DatatypeDefinition (dt, d) -> Main [ Iri dt, o_ "equivalentClass", data_range o d ]
  | HasKey (c, ops, dps) ->
    let c = class_expr o c in
    Main [ c, o_ "hasKey", seq o Fun.id (List.map (ope o) ops @ List.map (fun p -> Iri p) dps) ]
  | SameIndividual l -> pairs individual_term (o_ "sameAs") l
  | DifferentIndividuals [ a; b ] -> Main [ individual_term a, o_ "differentFrom", individual_term b ]
  | DifferentIndividuals l -> members o "AllDifferent" (List.map individual_term l)
  | ClassAssertion (c, a) -> Main [ individual_term a, rdf_type, class_expr o c ]
  | ObjectPropertyAssertion (Prop p, a, b) -> Main [ individual_term a, p, individual_term b ]
  | ObjectPropertyAssertion (Inverse p, a, b) -> Main [ individual_term b, p, individual_term a ]
  | NegativeObjectPropertyAssertion (p, a, b) -> negative o (individual_term a) (ope o p) (o_ "targetIndividual") (individual_term b)
  | DataPropertyAssertion (p, a, l) -> Main [ individual_term a, p, literal_term l ]
  | NegativeDataPropertyAssertion (p, a, l) -> negative o (individual_term a) (Iri p) (o_ "targetValue") (literal_term l)
  | AnnotationAssertion (p, s, v) -> Main [ individual_term s, p, value_term v ]
  | SubAnnotationPropertyOf (a, b) -> Main [ Iri a, rdfs ^ "subPropertyOf", Iri b ]
  | AnnotationPropertyDomain (p, u) -> Main [ Iri p, rdfs ^ "domain", Iri u ]
  | AnnotationPropertyRange (p, u) -> Main [ Iri p, rdfs ^ "range", Iri u ]

(** The triples of an axiom (Table 1), its annotations on an owl:Axiom node for each main triple (2.3.1, 2.3.2) or
    on the node that stands for it (2.3.3) *)
let to_triples ~quad ~blank (ax : axiom) =
  let o = { quad; blank } in
  match shape o ax.kind with
  | Main ts ->
    List.iter
      (fun (s, p, v) ->
        emit o s p v;
        if ax.annotations <> [] then begin
          let x = blank () in
          emit o x rdf_type (Iri (o_ "Axiom"));
          emit o x (o_ "annotatedSource") s;
          emit o x (o_ "annotatedProperty") (Iri p);
          emit o x (o_ "annotatedTarget") v;
          List.iter (annotate o x) ax.annotations
        end)
      ts
  | Node x -> List.iter (annotate o x) ax.annotations

(** The triples of a document's header (Table 1's first rows): its node (the owl:Ontology IRI, or a blank node) typed
    owl:Ontology, its version IRI, its imports, its annotations; the axioms are not read *)
let header_triples ~quad ~blank (h : ontology) =
  let o = { quad; blank } in
  let node = match h.iri with Some i -> Iri i | None -> blank () in
  emit o node rdf_type (Iri (o_ "Ontology"));
  Option.iter (fun v -> emit o node (o_ "versionIRI") (Iri v)) h.version;
  List.iter (fun i -> emit o node (o_ "imports") (Iri i)) h.imports;
  List.iter (annotate o node) h.annotations

(** The triples of a whole document: its header, then each axiom's *)
let ontology_triples ~quad ~blank (h : ontology) =
  header_triples ~quad ~blank h;
  List.iter (to_triples ~quad ~blank) h.axioms

(* ---- the entities an axiom names ---- *)

(** Every entity an axiom names, with repeats: its classes, datatypes (a literal's too), object, data and annotation
    properties and named individuals, those of its annotations included. An annotation assertion's subject and an IRI
    value are no entity (structural specification, 10.1) *)
let iter_entities f (ax : axiom) =
  let cls i = f (Class_entity i) and dt i = f (Datatype_entity i) and op i = f (Object_property_entity i) in
  let dp i = f (Data_property_entity i) and ap i = f (Annotation_property_entity i) in
  let ind = function Named i -> f (Named_individual_entity i) | Anonymous _ -> () in
  let lit (l : literal) = dt l.dt in
  let ope = function Prop p | Inverse p -> op p in
  let rec dr = function
    | Datatype d -> dt d
    | DataIntersectionOf l | DataUnionOf l -> List.iter dr l
    | DataComplementOf d -> dr d
    | DataOneOf l -> List.iter lit l
    | DatatypeRestriction (d, fs) -> dt d; List.iter (fun (_, v) -> lit v) fs
  in
  let rec ce = function
    | Class c -> cls c
    | ObjectIntersectionOf l | ObjectUnionOf l -> List.iter ce l
    | ObjectComplementOf c -> ce c
    | ObjectOneOf l -> List.iter ind l
    | ObjectSomeValuesFrom (p, c) | ObjectAllValuesFrom (p, c) -> ope p; ce c
    | ObjectHasValue (p, a) -> ope p; ind a
    | ObjectHasSelf p -> ope p
    | ObjectMinCardinality (_, p, c) | ObjectMaxCardinality (_, p, c) | ObjectExactCardinality (_, p, c) -> ope p; Option.iter ce c
    | DataSomeValuesFrom (ps, d) | DataAllValuesFrom (ps, d) -> List.iter dp ps; dr d
    | DataHasValue (p, l) -> dp p; lit l
    | DataMinCardinality (_, p, d) | DataMaxCardinality (_, p, d) | DataExactCardinality (_, p, d) -> dp p; Option.iter dr d
  in
  let value = function Iri_value _ | Anonymous_value _ -> () | Literal_value l -> lit l in
  let rec ann (a : annotation) = ap a.property; value a.value; List.iter ann a.nested in
  List.iter ann ax.annotations;
  match ax.kind with
  | Declaration e -> f e
  | SubClassOf (a, b) -> ce a; ce b
  | EquivalentClasses l | DisjointClasses l -> List.iter ce l
  | DisjointUnion (c, l) -> cls c; List.iter ce l
  | SubObjectPropertyOf (Sub a, b) -> ope a; ope b
  | SubObjectPropertyOf (Chain l, b) -> List.iter ope l; ope b
  | EquivalentObjectProperties l | DisjointObjectProperties l -> List.iter ope l
  | InverseObjectProperties (a, b) -> ope a; ope b
  | ObjectPropertyDomain (p, c) | ObjectPropertyRange (p, c) -> ope p; ce c
  | FunctionalObjectProperty p | InverseFunctionalObjectProperty p | ReflexiveObjectProperty p | IrreflexiveObjectProperty p
  | SymmetricObjectProperty p | AsymmetricObjectProperty p | TransitiveObjectProperty p ->
    ope p
  | SubDataPropertyOf (a, b) -> dp a; dp b
  | EquivalentDataProperties l | DisjointDataProperties l -> List.iter dp l
  | DataPropertyDomain (p, c) -> dp p; ce c
  | DataPropertyRange (p, d) -> dp p; dr d
  | FunctionalDataProperty p -> dp p
  | DatatypeDefinition (d, r) -> dt d; dr r
  | HasKey (c, ops, dps) -> ce c; List.iter ope ops; List.iter dp dps
  | SameIndividual l | DifferentIndividuals l -> List.iter ind l
  | ClassAssertion (c, a) -> ce c; ind a
  | ObjectPropertyAssertion (p, a, b) | NegativeObjectPropertyAssertion (p, a, b) -> ope p; ind a; ind b
  | DataPropertyAssertion (p, a, l) | NegativeDataPropertyAssertion (p, a, l) -> dp p; ind a; lit l
  | AnnotationAssertion (p, _, v) -> ap p; value v
  | SubAnnotationPropertyOf (a, b) -> ap a; ap b
  | AnnotationPropertyDomain (p, _) | AnnotationPropertyRange (p, _) -> ap p

(* ---- the mapping from triples back to axioms (W3C mapping, section 3) ---- *)

let starts_with p s = String.length s >= String.length p && String.sub s 0 (String.length p) = p

(* the reserved vocabulary: the IRIs in the rdf:, rdfs:, xsd: and owl: namespaces (structural specification, 2.4) *)
let reserved i = starts_with rdf i || starts_with rdfs i || starts_with xsd i || starts_with owl i

type ckind = Kclass | Kdatatype
type pkind = Kobject | Kdata | Kannotation

(* the built-in entities (structural specification, Table 5): owl:Thing and owl:Nothing, the datatypes of the OWL 2
   datatype map and rdfs:Literal, the top and bottom properties, the annotation properties of the reserved
   vocabulary *)
let builtin_ckind i =
  if i = owl ^ "Thing" || i = owl ^ "Nothing" then Some Kclass
  else if
    starts_with xsd i || i = rdfs ^ "Literal" || i = rdf_plain_literal || i = rdf ^ "XMLLiteral" || i = lang_string || i = owl ^ "real"
    || i = owl ^ "rational"
  then Some Kdatatype
  else None

let builtin_annotation =
  List.map (fun s -> rdfs ^ s) [ "label"; "comment"; "seeAlso"; "isDefinedBy" ]
  @ List.map (fun s -> owl ^ s) [ "deprecated"; "versionInfo"; "priorVersion"; "backwardCompatibleWith"; "incompatibleWith" ]

let builtin_pkind i =
  if i = owl ^ "topObjectProperty" || i = owl ^ "bottomObjectProperty" then Some Kobject
  else if i = owl ^ "topDataProperty" || i = owl ^ "bottomDataProperty" then Some Kdata
  else if List.mem i builtin_annotation then Some Kannotation
  else None

(* the graph: its triples each once, which are not matched yet, a subject's triples, a triple's place, and how many
   live triples hold a blank node as their object *)
type graph = {
  qs : quad array;
  alive : bool array;
  by_s : (t, int list) Hashtbl.t;
  place : (t * string * t, int) Hashtbl.t;
  refs : (t, int) Hashtbl.t;
}

let graph (src : quad Seq.t) named =
  let place = Hashtbl.create 4096 and l = ref [] and n = ref 0 in
  Seq.iter
    (fun (q : quad) ->
      if q.g <> None then named := q :: !named
      else if not (Hashtbl.mem place (q.s, q.p, q.o)) then (Hashtbl.add place (q.s, q.p, q.o) !n; incr n; l := q :: !l))
    src;
  let qs = Array.of_list (List.rev !l) in
  let by_s = Hashtbl.create 4096 and refs = Hashtbl.create 1024 in
  for i = Array.length qs - 1 downto 0 do
    let q = qs.(i) in
    Hashtbl.replace by_s q.s (i :: Option.value (Hashtbl.find_opt by_s q.s) ~default:[]);
    match q.o with Blank _ -> Hashtbl.replace refs q.o (1 + Option.value (Hashtbl.find_opt refs q.o) ~default:0) | _ -> ()
  done;
  { qs; alive = Array.make (Array.length qs) true; by_s; place; refs }

let kill g i =
  if g.alive.(i) then begin
    g.alive.(i) <- false;
    match g.qs.(i).o with Blank _ as o -> Hashtbl.replace g.refs o (Hashtbl.find g.refs o - 1) | _ -> ()
  end

let revive g i =
  if not g.alive.(i) then begin
    g.alive.(i) <- true;
    match g.qs.(i).o with Blank _ as o -> Hashtbl.replace g.refs o (Hashtbl.find g.refs o + 1) | _ -> ()
  end

let live g s = List.filter (fun i -> g.alive.(i)) (Option.value (Hashtbl.find_opt g.by_s s) ~default:[])
let values g s p = List.filter_map (fun i -> if g.qs.(i).p = p then Some (i, g.qs.(i).o) else None) (live g s)

(* the one live value of [p] on [s] *)
let value g s p = match values g s p with [ x ] -> Some x | _ -> None

let find g s p o = match Hashtbl.find_opt g.place (s, p, o) with Some i when g.alive.(i) -> Some i | _ -> None
let has_type g s c = find g s rdf_type (Iri c) <> None
let refs g x = Option.value (Hashtbl.find_opt g.refs x) ~default:0

(* T(SEQ y1 ... yn) from its node (Table 3): the items and the list's triples when it is well formed, each node a
   blank node that one live triple holds, with one rdf:first, one rdf:rest and nothing else (so no cycle, no shared
   tail, no crossing) *)
let list g x =
  let rec go x acc ts fuel =
    match x with
    | Iri i when i = rdf_nil -> Some (List.rev acc, List.rev ts)
    | Blank _ when fuel > 0 && refs g x = 1 -> (
      match live g x with
      | [ a; b ] ->
        let a, b = if g.qs.(a).p = rdf_first then a, b else b, a in
        if g.qs.(a).p = rdf_first && g.qs.(b).p = rdf_rest then go g.qs.(b).o (g.qs.(a).o :: acc) (b :: a :: ts) (fuel - 1) else None
      | _ -> None)
    | _ -> None
  in
  go x [] [] (Array.length g.qs)

(* the items of a list as far as it goes, for the guesses of [infer] *)
let items g x =
  let rec go x acc fuel =
    if fuel = 0 then List.rev acc
    else
      match value g x rdf_first, value g x rdf_rest with
      | Some (_, y), Some (_, r) -> go r (y :: acc) (fuel - 1)
      | Some (_, y), None -> List.rev (y :: acc)
      | _ -> List.rev acc
  in
  go x [] (Array.length g.qs)

type reader = {
  g : graph;
  ck : (string, ckind) Hashtbl.t;
  pk : (string, pkind) Hashtbl.t;
  rind : (t, unit) Hashtbl.t;  (* the blank nodes of reification (Table 8) *)
  mutable rind_order : t list;
  mutable head : t option;  (* the header's node *)
  ce_b : (t, class_expr * int list) Hashtbl.t;  (* CE, DR and OPE of the blank nodes, each with its triples *)
  dr_b : (t, data_range * int list) Hashtbl.t;
  ope_b : (t, object_property * int list) Hashtbl.t;
  ann : (t, (annotation * int list) list) Hashtbl.t;  (* ANN(x), the last first *)
  mutable ann_order : t list;
}

let ckind r i = match builtin_ckind i with Some k -> Some k | None -> Hashtbl.find_opt r.ck i
let pkind r i = match builtin_pkind i with Some k -> Some k | None -> Hashtbl.find_opt r.pk i

(* CE, DR, OPE, DPE and AP (3.2.1), each with the triples its value came from *)
let ce r = function Iri i when ckind r i = Some Kclass -> Some (Class i, []) | Blank _ as x -> Hashtbl.find_opt r.ce_b x | _ -> None
let dr r = function Iri i when ckind r i = Some Kdatatype -> Some (Datatype i, []) | Blank _ as x -> Hashtbl.find_opt r.dr_b x | _ -> None
let ope r = function Iri i when pkind r i = Some Kobject -> Some (Prop i, []) | Blank _ as x -> Hashtbl.find_opt r.ope_b x | _ -> None
let dpe r = function Iri i when pkind r i = Some Kdata -> Some (i, []) | _ -> None
let ap r = function Iri i when pkind r i = Some Kannotation -> Some i | _ -> None
let ind = function Iri i -> Some (Named i, []) | Blank b -> Some (Anonymous b, []) | Literal _ -> None
let lit = function Literal l -> Some ({ lex = l.lex; dt = l.dt; lang = l.lang }, []) | _ -> None
let value_of = function Iri i -> Iri_value i | Blank b -> Anonymous_value b | Literal l -> Literal_value { lex = l.lex; dt = l.dt; lang = l.lang }

(* each item mapped by [f], with all their triples, or None *)
let all f l =
  let rec go acc tr = function [] -> Some (List.rev acc, tr) | y :: rest -> (match f y with Some (v, t) -> go (v :: acc) (t @ tr) rest | None -> None) in
  go [] [] l

let ( let* ) = Option.bind
let ( ||| ) a b = match a with Some _ -> a | None -> b ()

let add_ann r x a tr =
  if not (Hashtbl.mem r.ann x) then r.ann_order <- x :: r.ann_order;
  Hashtbl.replace r.ann x ((a, tr) :: Option.value (Hashtbl.find_opt r.ann x) ~default:[])

let take_ann r x = match Hashtbl.find_opt r.ann x with Some l -> Hashtbl.remove r.ann x; List.rev l | None -> []

(* 3.1.2, Table 4: the header's node, the one owl:Ontology no other names through an ontology property ([prefer]
   when several are), its version IRI and imports; the triples read *)
let header r prefer =
  let g = r.g in
  let onto = Iri (owl ^ "Ontology") in
  let nodes = ref [] and props = Hashtbl.create 4 in
  Array.iteri
    (fun i (q : quad) ->
      if g.alive.(i) && q.p = rdf_type then
        if q.o = onto then nodes := q.s :: !nodes
        else if q.o = Iri (owl ^ "OntologyProperty") then match q.s with Iri w -> Hashtbl.replace props w () | _ -> ())
    g.qs;
  let nodes = List.rev !nodes in
  let named = Hashtbl.create 4 in
  Array.iteri
    (fun i (q : quad) -> if g.alive.(i) && Hashtbl.mem props q.p && List.mem q.s nodes && List.mem q.o nodes then Hashtbl.replace named q.o ())
    g.qs;
  let free = List.filter (fun x -> not (Hashtbl.mem named x)) nodes in
  let chosen = match prefer with Some i when List.mem (Iri i) free -> Some (Iri i) | _ -> (match free with [ x ] -> Some x | _ -> None) in
  r.head <- chosen;
  match chosen with
  | None -> [], None, []
  | Some x ->
    let ti = Option.get (find g x rdf_type onto) in
    let version = match x with Iri _ -> (match value g x (owl ^ "versionIRI") with Some (i, Iri v) -> Some (i, v) | _ -> None) | _ -> None in
    let imports = List.filter_map (fun (i, o) -> match o with Iri z -> Some (i, z) | _ -> None) (values g x (owl ^ "imports")) in
    let read = ti :: (Option.to_list (Option.map fst version) @ List.map fst imports) in
    List.iter (kill g) read;
    read, Option.map snd version, List.map snd imports

(* Table 5: the triples OWL 1 DL wrote that say again what others say; removed, and read *)
let redundant r =
  let g = r.g in
  let gone = ref [] in
  let drop i = kill g i; gone := i :: !gone in
  let typed x c = has_type g x (owl ^ c) in
  let property_types = [ "ObjectProperty"; "FunctionalProperty"; "InverseFunctionalProperty"; "TransitiveProperty"; "DatatypeProperty"; "AnnotationProperty"; "OntologyProperty" ] in
  Array.iteri
    (fun i (q : quad) ->
      if g.alive.(i) && q.p = rdf_type then
        match q.o with
        | Iri o when o = owl ^ "Ontology" -> drop i
        | Iri o when o = rdfs ^ "Class" ->
          if typed q.s "Class" || has_type g q.s (rdfs ^ "Datatype") || typed q.s "DataRange" || typed q.s "Restriction" then drop i
        | Iri o when o = owl ^ "Class" -> if typed q.s "Restriction" then drop i
        | Iri o when o = rdf ^ "Property" -> if List.exists (typed q.s) property_types then drop i
        | Iri o when o = rdf ^ "List" -> if values g q.s rdf_first <> [] && values g q.s rdf_rest <> [] then drop i
        | _ -> ())
    g.qs;
  !gone

(* Tables 6, 7 and 9: the kinds the declarations give; Table 8: the blank nodes of reification *)
let declarations r =
  let g = r.g in
  let set_c i k = if not (Hashtbl.mem r.ck i) then Hashtbl.replace r.ck i k in
  let set_p i k = if not (Hashtbl.mem r.pk i) then Hashtbl.replace r.pk i k in
  let rind = List.map (fun c -> Iri (owl ^ c)) [ "Axiom"; "Annotation"; "AllDisjointClasses"; "AllDisjointProperties"; "AllDifferent"; "NegativePropertyAssertion" ] in
  Array.iteri
    (fun i (q : quad) ->
      if g.alive.(i) && q.p = rdf_type then
        match q.s, q.o with
        | Iri x, Iri c ->
          if c = owl ^ "Class" then set_c x Kclass
          else if c = rdfs ^ "Datatype" then set_c x Kdatatype
          else if c = owl ^ "ObjectProperty" then set_p x Kobject
          else if c = owl ^ "DatatypeProperty" then set_p x Kdata
          else if c = owl ^ "AnnotationProperty" || c = owl ^ "OntologyProperty" then set_p x Kannotation
        | (Blank _ as x), c when List.mem c rind ->
          if not (Hashtbl.mem r.rind x) then (Hashtbl.replace r.rind x (); r.rind_order <- x :: r.rind_order)
        | _ -> ())
    g.qs;
  r.rind_order <- List.rev r.rind_order

(* The kinds of the IRIs no declaration gives, from their use, as the OWL API's RDF parser does: first what the
   triples leave no doubt of (rdf:type's object is a class, the filler of a restriction on an object property a class,
   a predicate on an owl:Axiom, owl:Annotation or header node an annotation property...), then a predicate by its
   objects (literals: a data property; IRIs or blank nodes: an object property; both: an annotation property), last
   the property of a restriction, of a domain or range, of a sub-property axiom an object property, the two sides of
   an owl:equivalentClass classes; each step followed by the certain ones again. A kind once given stays. *)
let infer r =
  let g = r.g in
  let changed = ref false in
  let c t k = match t with Iri i when (not (reserved i)) && not (Hashtbl.mem r.ck i) -> Hashtbl.replace r.ck i k; changed := true | _ -> () in
  let p t k = match t with Iri i when (not (reserved i)) && not (Hashtbl.mem r.pk i) -> Hashtbl.replace r.pk i k; changed := true | _ -> () in
  let typed x t = has_type g x t in
  let pk = function Iri i -> pkind r i | Blank _ as x -> if values g x (owl ^ "inverseOf") <> [] then Some Kobject else None | _ -> None in
  let class_like = function Iri i -> ckind r i = Some Kclass | Blank _ as x -> typed x (owl ^ "Class") || typed x (owl ^ "Restriction") | _ -> false in
  let range_like = function Iri i -> ckind r i = Some Kdatatype | Blank _ as x -> typed x (rdfs ^ "Datatype") || typed x (owl ^ "DataRange") | _ -> false in
  let characteristics = List.map (fun s -> Iri (owl ^ s ^ "Property")) [ "Transitive"; "Symmetric"; "Asymmetric"; "Reflexive"; "Irreflexive"; "InverseFunctional" ] in
  let has x q = values g x (owl ^ q) <> [] in
  let certain () =
    Array.iteri
      (fun i (q : quad) ->
        if g.alive.(i) then
          let s = q.s and o = q.o and pr = q.p in
          if pr = rdf_type then (
            match o with
            | Iri t when not (reserved t) -> c o Kclass
            | _ when List.mem o characteristics -> p s Kobject
            | _ -> ())
          else if pr = rdfs ^ "subClassOf" || pr = owl ^ "disjointWith" then (c s Kclass; c o Kclass)
          else if pr = owl ^ "complementOf" then (match s with Iri _ -> c s Kclass; c o Kclass | _ -> if typed s (owl ^ "Class") then c o Kclass)
          else if pr = owl ^ "disjointUnionOf" then (c s Kclass; List.iter (fun y -> c y Kclass) (items g o))
          else if pr = owl ^ "members" then (
            if typed s (owl ^ "AllDisjointClasses") then List.iter (fun y -> c y Kclass) (items g o)
            else if typed s (owl ^ "AllDisjointProperties") then
              let l = items g o in
              match List.find_map pk l with Some k -> List.iter (fun y -> p y k) l | None -> ())
          else if pr = owl ^ "intersectionOf" || pr = owl ^ "unionOf" then (
            if typed s (rdfs ^ "Datatype") then List.iter (fun y -> c y Kdatatype) (items g o)
            else if (match s with Iri _ -> true | _ -> false) || typed s (owl ^ "Class") then (c s Kclass; List.iter (fun y -> c y Kclass) (items g o)))
          else if pr = owl ^ "oneOf" then (match s with Iri _ -> c s Kclass | _ -> ())
          else if pr = owl ^ "datatypeComplementOf" || pr = owl ^ "onDatatype" || pr = owl ^ "onDataRange" then c o Kdatatype
          else if pr = owl ^ "onClass" then c o Kclass
          else if pr = owl ^ "onProperty" then (
            if has s "hasSelf" || has s "onClass" then p o Kobject
            else if has s "onDataRange" then p o Kdata
            else
              match value g s (owl ^ "hasValue") with
              | Some (_, Literal _) -> p o Kdata
              | Some _ -> p o Kobject
              | None ->
                List.iter
                  (fun f ->
                    match value g s (owl ^ f) with
                    | Some (_, z) -> (
                      match pk o with
                      | Some Kobject -> c z Kclass
                      | Some Kdata -> c z Kdatatype
                      | _ -> if class_like z then p o Kobject else if range_like z then p o Kdata)
                    | None -> ())
                  [ "someValuesFrom"; "allValuesFrom" ])
          else if pr = owl ^ "onProperties" then List.iter (fun y -> p y Kdata) (items g o)
          else if pr = owl ^ "inverseOf" then (p s Kobject; p o Kobject)
          else if pr = owl ^ "propertyChainAxiom" then (p s Kobject; List.iter (fun y -> p y Kobject) (items g o))
          else if pr = rdfs ^ "subPropertyOf" || pr = owl ^ "equivalentProperty" || pr = owl ^ "propertyDisjointWith" then (
            match pk s, pk o with Some k, None -> p o k | None, Some k -> p s k | _ -> ())
          else if pr = rdfs ^ "domain" then (match pk s with Some (Kobject | Kdata) -> c o Kclass | _ -> ())
          else if pr = rdfs ^ "range" then (
            match pk s with
            | Some Kobject -> c o Kclass
            | Some Kdata -> c o Kdatatype
            | Some Kannotation -> ()
            | None -> if range_like o then p s Kdata else if class_like o then p s Kobject)
          else if pr = owl ^ "hasKey" then c s Kclass
          else if pr = owl ^ "equivalentClass" then (
            if range_like s || range_like o then (c s Kdatatype; c o Kdatatype) else if class_like s || class_like o then (c s Kclass; c o Kclass))
          else if pr = owl ^ "assertionProperty" then (if has s "targetValue" then p o Kdata else if has s "targetIndividual" then p o Kobject)
          else if (not (reserved pr)) && (Hashtbl.mem r.rind s || Some s = r.head) then p (Iri pr) Kannotation)
      g.qs
  in
  let by_objects () =
    let use = Hashtbl.create 64 in
    Array.iteri
      (fun i (q : quad) ->
        if g.alive.(i) && (not (reserved q.p)) && pkind r q.p = None then
          let l, b = Option.value (Hashtbl.find_opt use q.p) ~default:(false, false) in
          Hashtbl.replace use q.p (match q.o with Literal _ -> true, b | _ -> l, true))
      g.qs;
    Hashtbl.iter (fun pr (l, b) -> p (Iri pr) (if l && b then Kannotation else if l then Kdata else Kobject)) use
  in
  let defaults () =
    let obj t = if pk t = None then p t Kobject in
    Array.iteri
      (fun i (q : quad) ->
        if g.alive.(i) then
          let s = q.s and o = q.o and pr = q.p in
          if pr = owl ^ "onProperty" then obj o
          else if pr = rdfs ^ "subPropertyOf" || pr = owl ^ "equivalentProperty" || pr = owl ^ "propertyDisjointWith" then (obj s; obj o)
          else if pr = rdfs ^ "domain" || pr = rdfs ^ "range" || (pr = rdf_type && o = Iri (owl ^ "FunctionalProperty")) then obj s
          else if pr = owl ^ "members" && typed s (owl ^ "AllDisjointProperties") then List.iter obj (items g o)
          else if pr = owl ^ "hasKey" then List.iter obj (items g o)
          else if pr = owl ^ "equivalentClass" then (c s Kclass; c o Kclass))
      g.qs
  in
  let rec loop () =
    changed := false;
    certain ();
    if !changed then loop ()
    else begin
      by_objects ();
      if !changed then loop ()
      else begin
        defaults ();
        if !changed then loop ()
      end
    end
  in
  loop ()

(* 3.2.2, Table 10: the annotations, ANN(x) for each x; a triple that an owl:Axiom node reifies is an annotated
   annotation assertion, left to Table 17 *)
let annotations r =
  let g = r.g in
  let reif = Hashtbl.create 64 in
  List.iter
    (fun x ->
      let axiom = has_type g x (owl ^ "Axiom") in
      if axiom || has_type g x (owl ^ "Annotation") then
        match value g x (owl ^ "annotatedSource"), value g x (owl ^ "annotatedProperty"), value g x (owl ^ "annotatedTarget") with
        | Some (_, s), Some (_, Iri pr), Some (_, t) -> Hashtbl.add reif (s, pr, t) (x, axiom)
        | _ -> ())
    r.rind_order;
  (* an owl:Annotation node read, when its four triples are all that hold it *)
  let ready w = List.length (live g w) = 4 && refs g w = 0 in
  let todo = ref [] in
  Array.iteri (fun i (q : quad) -> if g.alive.(i) && pkind r q.p = Some Kannotation then todo := i :: !todo) g.qs;
  todo := List.rev !todo;
  let progress = ref true in
  while !progress do
    progress := false;
    todo :=
      List.filter
        (fun i ->
          if not g.alive.(i) then false
          else
            let q = g.qs.(i) in
            let rs = Hashtbl.find_all reif (q.s, q.p, q.o) in
            if List.exists snd rs then false
            else
              let ws = List.map fst rs in
              if not (List.for_all ready ws) then true
              else begin
                let v = value_of q.o in
                if ws = [] then add_ann r q.s { property = q.p; value = v; nested = [] } [ i ]
                else
                  List.iter
                    (fun w ->
                      let nested = take_ann r w and own = live g w in
                      add_ann r q.s { property = q.p; value = v; nested = List.map fst nested } ((i :: own) @ List.concat_map snd nested);
                      List.iter (kill g) own)
                    ws;
                kill g i;
                progress := true;
                false
              end)
        !todo
  done

(* a nonnegative integer literal (NN_INT): an integer type's digits *)
let integer_types =
  List.map (fun s -> xsd ^ s)
    [ "nonNegativeInteger"; "integer"; "positiveInteger"; "int"; "long"; "short"; "byte"; "unsignedLong"; "unsignedInt"; "unsignedShort"; "unsignedByte" ]

let nn_int = function
  | Literal l when List.mem l.dt integer_types ->
    let s = if String.length l.lex > 0 && l.lex.[0] = '+' then String.sub l.lex 1 (String.length l.lex - 1) else l.lex in
    if s <> "" && String.for_all (fun c -> c >= '0' && c <= '9') s then int_of_string_opt s else None
  | _ -> None

(* 3.2.4, Tables 11 to 15: the expression a blank node stands for, once its parts are read: true when it is *)
let define r x =
  let g = r.g in
  let one p = value g x p in
  let o_ = ( ^ ) owl in
  (* the list under [p], its length allowed by [ok], each item read by [f]: the values, the triples (the one holding
     the list and the list's own), the items' triples *)
  let seq p ok f =
    let* i, l = one (o_ p) in
    let* xs, lt = list g l in
    if ok (List.length xs) then let* vs, tr = all f xs in Some (vs, (i :: lt), tr) else None
  in
  let set tbl ti (v, own, tr) =
    let all = (ti :: own) @ tr in
    Hashtbl.replace tbl x (v, all);
    List.iter (kill g) all;
    true
  in
  let typed t = find g x rdf_type (Iri t) in
  let at_least n k = k >= n in
  let inverse () =
    match one (o_ "inverseOf") with
    | Some (i, (Iri _ as y)) when not (Hashtbl.mem r.ope_b x) -> (
      match ope r y with Some (Prop p, _) -> Hashtbl.replace r.ope_b x (Inverse p, [ i ]); kill g i; true | _ -> false)
    | _ -> false
  in
  match typed (rdfs ^ "Datatype"), typed (o_ "DataRange"), typed (o_ "Class"), typed (o_ "Restriction") with
  | Some ti, _, _, _ when not (Hashtbl.mem r.dr_b x) -> (
    let r' =
      (let* l, own, tr = seq "intersectionOf" (at_least 2) (dr r) in Some (DataIntersectionOf l, own, tr))
      ||| (fun () -> let* l, own, tr = seq "unionOf" (at_least 2) (dr r) in Some (DataUnionOf l, own, tr))
      ||| (fun () -> let* i, y = one (o_ "datatypeComplementOf") in let* d, tr = dr r y in Some (DataComplementOf d, [ i ], tr))
      ||| (fun () -> let* l, own, tr = seq "oneOf" (at_least 1) lit in Some (DataOneOf l, own, tr))
      ||| fun () ->
      let* i, y = one (o_ "onDatatype") in
      let* d = match y with Iri d when ckind r d = Some Kdatatype -> Some d | _ -> None in
      let* fs, own, tr =
        seq "withRestrictions" (at_least 0) (fun z ->
            match z with
            | Blank _ when refs g z = 1 -> (
              match live g z with
              | [ k ] -> let* l, _ = lit g.qs.(k).o in Some ((g.qs.(k).p, l), [ k ])
              | _ -> None)
            | _ -> None)
      in
      Some (DatatypeRestriction (d, fs), i :: own, tr)
    in
    match r' with Some v -> set r.dr_b ti v | None -> false)
  | _, Some ti, _, _ when not (Hashtbl.mem r.dr_b x) -> (
    (* Table 14 *)
    match one (o_ "oneOf") with
    | Some (i, Iri n) when n = rdf_nil -> set r.dr_b ti (DataComplementOf (Datatype (rdfs ^ "Literal")), [ i ], [])
    | _ -> (match seq "oneOf" (at_least 1) lit with Some (l, own, tr) -> set r.dr_b ti (DataOneOf l, own, tr) | None -> false))
  | _, _, Some ti, None when not (Hashtbl.mem r.ce_b x) -> (
    let short p none join =
      (* Tables 13 and 15: none, one or several items *)
      let* i, l = one (o_ p) in
      let* xs, lt = list g l in
      match xs with
      | [] -> Some (Class (o_ none), i :: lt, [])
      | [ y ] -> let* cl, tr = ce r y in Some (cl, i :: lt, tr)
      | _ -> let* cs, tr = all (ce r) xs in Some (join cs, i :: lt, tr)
    in
    let r' =
      short "intersectionOf" "Thing" (fun l -> ObjectIntersectionOf l)
      ||| (fun () -> short "unionOf" "Nothing" (fun l -> ObjectUnionOf l))
      ||| (fun () -> let* i, y = one (o_ "complementOf") in let* cl, tr = ce r y in Some (ObjectComplementOf cl, [ i ], tr))
      ||| fun () ->
      match one (o_ "oneOf") with
      | Some (i, Iri n) when n = rdf_nil -> Some (Class (o_ "Nothing"), [ i ], [])
      | _ -> let* l, own, tr = seq "oneOf" (at_least 1) ind in Some (ObjectOneOf l, own, tr)
    in
    match r' with Some v -> set r.ce_b ti v | None -> false)
  | _, _, _, Some ti when not (Hashtbl.mem r.ce_b x) -> (
    let filler f = let* i, z = one (o_ f) in Some (i, z) in
    let on_object k =
      let* i, y = one (o_ "onProperty") in
      let* pe, tp = ope r y in
      let* v, own, tr = k pe in
      Some (v, i :: own, tp @ tr)
    in
    let on_data k =
      (let* i, y = one (o_ "onProperty") in
       let* pe, _ = dpe r y in
       let* v, own, tr = k [ pe ] in
       Some (v, i :: own, tr))
      ||| fun () ->
      let* ps, own0, _ = seq "onProperties" (at_least 1) (dpe r) in
      let* v, own, tr = k ps in
      Some (v, own0 @ own, tr)
    in
    let count p = let* i, l = one (o_ p) in let* n = nn_int l in Some (i, n) in
    let card plain qualified make_o make_d =
      (* the qualified forms first: their onClass or onDataRange *)
      (let* i, n = count qualified in
       (on_object (fun pe -> let* j, z = filler "onClass" in let* cl, tr = ce r z in Some (make_o n pe (Some cl), [ i; j ], tr)))
       ||| fun () ->
       on_data (function
         | [ pe ] -> let* j, z = filler "onDataRange" in let* d, tr = dr r z in Some (make_d n pe (Some d), [ i; j ], tr)
         | _ -> None))
      ||| fun () ->
      let* i, n = count plain in
      on_object (fun pe -> Some (make_o n pe None, [ i ], []))
      ||| fun () -> on_data (function [ pe ] -> Some (make_d n pe None, [ i ], []) | _ -> None)
    in
    let quantified f make_o make_d =
      let* i, z = filler f in
      on_object (fun pe -> let* cl, tr = ce r z in Some (make_o pe cl, [ i ], tr))
      ||| fun () -> on_data (fun ps -> let* d, tr = dr r z in Some (make_d ps d, [ i ], tr))
    in
    let r' =
      quantified "someValuesFrom" (fun p cl -> ObjectSomeValuesFrom (p, cl)) (fun ps d -> DataSomeValuesFrom (ps, d))
      ||| (fun () -> quantified "allValuesFrom" (fun p cl -> ObjectAllValuesFrom (p, cl)) (fun ps d -> DataAllValuesFrom (ps, d)))
      ||| (fun () ->
            let* i, v = filler "hasValue" in
            match v with
            | Literal _ -> on_data (function [ pe ] -> let* l, _ = lit v in Some (DataHasValue (pe, l), [ i ], []) | _ -> None)
            | _ -> on_object (fun pe -> let* a, _ = ind v in Some (ObjectHasValue (pe, a), [ i ], [])))
      ||| (fun () ->
            let* i, v = filler "hasSelf" in
            match v with
            | Literal l when l.dt = xsd_boolean && (l.lex = "true" || l.lex = "1") -> on_object (fun pe -> Some (ObjectHasSelf pe, [ i ], []))
            | _ -> None)
      ||| (fun () ->
            card "minCardinality" "minQualifiedCardinality" (fun n p c -> ObjectMinCardinality (n, p, c)) (fun n p d -> DataMinCardinality (n, p, d)))
      ||| (fun () ->
            card "maxCardinality" "maxQualifiedCardinality" (fun n p c -> ObjectMaxCardinality (n, p, c)) (fun n p d -> DataMaxCardinality (n, p, d)))
      ||| fun () -> card "cardinality" "qualifiedCardinality" (fun n p c -> ObjectExactCardinality (n, p, c)) (fun n p d -> DataExactCardinality (n, p, d))
    in
    match r' with Some v -> set r.ce_b ti v | None -> false)
  | _ -> inverse ()

(* 3.2.5, Table 16: the axiom whose main triple is [i] (not the four whose node stands for them), its other triples *)
let main r i =
  let g = r.g in
  let q = g.qs.(i) in
  let s = q.s and o = q.o and pr = q.p in
  let o_ = ( ^ ) owl in
  let two f h k = let* a, ta = f s in let* b, tb = h o in Some (k a b, ta @ tb) in
  let decl e = match s with Iri x -> Some (Declaration (e x), []) | _ -> None in
  let iri_of = function Iri x -> Some x | _ -> None in
  let chain f ok =
    let* xs, lt = list g o in
    if ok (List.length xs) then let* vs, tr = all f xs in Some (vs, lt @ tr) else None
  in
  if pr = rdf_type then
    match o with
    | Iri t when t = o_ "Class" -> decl (fun x -> Class_entity x)
    | Iri t when t = rdfs ^ "Datatype" -> decl (fun x -> Datatype_entity x)
    | Iri t when t = o_ "ObjectProperty" -> decl (fun x -> Object_property_entity x)
    | Iri t when t = o_ "DatatypeProperty" -> decl (fun x -> Data_property_entity x)
    | Iri t when t = o_ "AnnotationProperty" || t = o_ "OntologyProperty" -> decl (fun x -> Annotation_property_entity x)
    | Iri t when t = o_ "NamedIndividual" -> decl (fun x -> Named_individual_entity x)
    | Iri t when t = o_ "FunctionalProperty" -> (
      (let* p, tr = ope r s in Some (FunctionalObjectProperty p, tr)) ||| fun () -> let* d, _ = dpe r s in Some (FunctionalDataProperty d, []))
    | Iri t when t = o_ "InverseFunctionalProperty" -> let* p, tr = ope r s in Some (InverseFunctionalObjectProperty p, tr)
    | Iri t when t = o_ "ReflexiveProperty" -> let* p, tr = ope r s in Some (ReflexiveObjectProperty p, tr)
    | Iri t when t = o_ "IrreflexiveProperty" -> let* p, tr = ope r s in Some (IrreflexiveObjectProperty p, tr)
    | Iri t when t = o_ "SymmetricProperty" -> let* p, tr = ope r s in Some (SymmetricObjectProperty p, tr)
    | Iri t when t = o_ "AsymmetricProperty" -> let* p, tr = ope r s in Some (AsymmetricObjectProperty p, tr)
    | Iri t when t = o_ "TransitiveProperty" -> let* p, tr = ope r s in Some (TransitiveObjectProperty p, tr)
    | Iri t when t = o_ "DeprecatedClass" || t = o_ "DeprecatedProperty" ->
      let* x = iri_of s in
      Some (AnnotationAssertion (o_ "deprecated", Named x, Literal_value { lex = "true"; dt = xsd_boolean; lang = "" }), [])
    | _ -> let* cl, tr = ce r o in let* a, _ = ind s in Some (ClassAssertion (cl, a), tr)
  else if pr = rdfs ^ "subClassOf" then two (ce r) (ce r) (fun a b -> SubClassOf (a, b))
  else if pr = o_ "equivalentClass" then
    two (ce r) (ce r) (fun a b -> EquivalentClasses [ a; b ])
    ||| fun () ->
    let* x = match s with Iri x when ckind r x = Some Kdatatype -> Some x | _ -> None in
    let* d, tr = dr r o in
    Some (DatatypeDefinition (x, d), tr)
  else if pr = o_ "disjointWith" then two (ce r) (ce r) (fun a b -> DisjointClasses [ a; b ])
  else if pr = o_ "disjointUnionOf" then
    let* x = match s with Iri x when ckind r x = Some Kclass -> Some x | _ -> None in
    let* l, tr = chain (ce r) (fun n -> n >= 2) in
    Some (DisjointUnion (x, l), tr)
  else if pr = rdfs ^ "subPropertyOf" then
    two (ope r) (ope r) (fun a b -> SubObjectPropertyOf (Sub a, b))
    ||| (fun () -> two (dpe r) (dpe r) (fun a b -> SubDataPropertyOf (a, b)))
    ||| fun () -> let* a = ap r s in let* b = ap r o in Some (SubAnnotationPropertyOf (a, b), [])
  else if pr = o_ "propertyChainAxiom" then
    let* b, tb = ope r s in
    let* l, tr = chain (ope r) (fun n -> n >= 2) in
    Some (SubObjectPropertyOf (Chain l, b), tb @ tr)
  else if pr = o_ "equivalentProperty" then
    two (ope r) (ope r) (fun a b -> EquivalentObjectProperties [ a; b ]) ||| fun () -> two (dpe r) (dpe r) (fun a b -> EquivalentDataProperties [ a; b ])
  else if pr = o_ "propertyDisjointWith" then
    two (ope r) (ope r) (fun a b -> DisjointObjectProperties [ a; b ]) ||| fun () -> two (dpe r) (dpe r) (fun a b -> DisjointDataProperties [ a; b ])
  else if pr = rdfs ^ "domain" then
    two (ope r) (ce r) (fun a b -> ObjectPropertyDomain (a, b))
    ||| (fun () -> two (dpe r) (ce r) (fun a b -> DataPropertyDomain (a, b)))
    ||| fun () -> let* a = ap r s in let* u = iri_of o in Some (AnnotationPropertyDomain (a, u), [])
  else if pr = rdfs ^ "range" then
    two (ope r) (ce r) (fun a b -> ObjectPropertyRange (a, b))
    ||| (fun () -> two (dpe r) (dr r) (fun a b -> DataPropertyRange (a, b)))
    ||| fun () -> let* a = ap r s in let* u = iri_of o in Some (AnnotationPropertyRange (a, u), [])
  else if pr = o_ "inverseOf" then two (ope r) (ope r) (fun a b -> InverseObjectProperties (a, b))
  else if pr = o_ "hasKey" then
    let* cl, tc = ce r s in
    let* xs, lt = list g o in
    let* keys, tr = all (fun y -> (let* p, t = ope r y in Some (`O p, t)) ||| fun () -> let* d, _ = dpe r y in Some (`D d, [])) xs in
    let ops = List.filter_map (function `O p -> Some p | `D _ -> None) keys and dps = List.filter_map (function `D d -> Some d | `O _ -> None) keys in
    (* no key (rdf:nil): Table 16 asks for one, but the mapping writes HasKey( C () () ) so, and reads it back *)
    Some (HasKey (cl, ops, dps), tc @ lt @ tr)
  else if pr = o_ "sameAs" then two ind ind (fun a b -> SameIndividual [ a; b ])
  else if pr = o_ "differentFrom" then two ind ind (fun a b -> DifferentIndividuals [ a; b ])
  else
    match pkind r pr with
    | Some Kobject -> let* a, _ = ind s in let* b, _ = ind o in Some (ObjectPropertyAssertion (Prop pr, a, b), [])
    | Some Kdata -> let* a, _ = ind s in let* l, _ = lit o in Some (DataPropertyAssertion (pr, a, l), [])
    | Some Kannotation -> let* a, _ = ind s in Some (AnnotationAssertion (pr, a, value_of o), [])
    | None -> None

(* Table 16's four axioms a blank node stands for: the axiom and all its triples *)
let node_axiom r x =
  let g = r.g in
  let o_ = ( ^ ) owl in
  let one p = value g x (o_ p) in
  let members p f k =
    let* i, l = one p in
    let* xs, lt = list g l in
    if List.length xs >= 2 then let* vs, tr = all f xs in Some (k vs, (i :: lt) @ tr) else None
  in
  let typed t = find g x rdf_type (Iri (o_ t)) in
  let with_type t f = let* ti = typed t in let* k, tr = f () in Some (k, ti :: tr) in
  with_type "AllDisjointClasses" (fun () -> members "members" (ce r) (fun l -> DisjointClasses l))
  ||| (fun () ->
        with_type "AllDisjointProperties" (fun () ->
            members "members" (ope r) (fun l -> DisjointObjectProperties l) ||| fun () -> members "members" (dpe r) (fun l -> DisjointDataProperties l)))
  ||| (fun () ->
        with_type "AllDifferent" (fun () ->
            members "members" ind (fun l -> DifferentIndividuals l) ||| fun () -> members "distinctMembers" ind (fun l -> DifferentIndividuals l)))
  ||| fun () ->
  with_type "NegativePropertyAssertion" (fun () ->
      let* i, w = one "sourceIndividual" in
      let* a, _ = ind w in
      let* j, y = one "assertionProperty" in
      (let* k, z = one "targetIndividual" in
       let* p, tp = ope r y in
       let* b, _ = ind z in
       Some (NegativeObjectPropertyAssertion (p, a, b), [ i; j; k ] @ tp))
      ||| fun () ->
      let* k, v = one "targetValue" in
      let* p, _ = dpe r y in
      let* l, _ = lit v in
      Some (NegativeDataPropertyAssertion (p, a, l), [ i; j; k ]))

(* Table 18: an OWL 1 DL class axiom on a named class, its other triples *)
let owl1_axiom r i =
  let g = r.g in
  let q = g.qs.(i) in
  let o_ = ( ^ ) owl in
  let* x = match q.s with Iri x when ckind r x = Some Kclass -> Some x | _ -> None in
  let eq cl tr = Some (EquivalentClasses [ Class x; cl ], tr) in
  (* a list of classes: none is [none], one is itself, several are joined *)
  let classes none join =
    let* xs, lt = list g q.o in
    match xs with
    | [] -> eq (Class (o_ none)) lt
    | [ y ] -> let* cl, tr = ce r y in eq cl (lt @ tr)
    | _ -> let* cs, tr = all (ce r) xs in eq (join cs) (lt @ tr)
  in
  if q.p = o_ "complementOf" then let* cl, tr = ce r q.o in eq (ObjectComplementOf cl) tr
  else if q.p = o_ "unionOf" then classes "Nothing" (fun l -> ObjectUnionOf l)
  else if q.p = o_ "intersectionOf" then classes "Thing" (fun l -> ObjectIntersectionOf l)
  else if q.p = o_ "oneOf" then
    let* xs, lt = list g q.o in
    match xs with
    | [] -> eq (Class (o_ "Nothing")) lt
    | _ -> let* l, tr = all (function Iri _ as y -> ind y | _ -> None) xs in eq (ObjectOneOf l) (lt @ tr)
  else None

(** What [read_triples] finds in a graph *)
type reading = {
  document : ontology;  (** its header (from Table 4's node, and the node's annotations) and every axiom *)
  node : t option;  (** the header's node, when the graph holds one *)
  sources : (axiom * quad list) list;
      (** each axiom with the triples it came from, in the graph's order; none for a declaration made from use *)
  unread : quad list;  (** the triples that make no axiom, named graphs' included *)
}

(** The axioms of a graph, by the W3C mapping from RDF graphs (OWL 2 Mapping to RDF Graphs, section 3): the header
    (Table 4: the one owl:Ontology node no other names, [ontology] when several are), the declarations, the
    annotations, the expressions and the axioms, annotated ones first (Tables 5 to 18). An IRI no declaration types is
    typed by its use (see [infer]), and every class, datatype and property an axiom names that no axiom declares is
    declared, as OWL 2 DL's typing constraints ask (structural specification, 5.8.1). A triple that Table 5 calls
    redundant (rdfs:Class beside owl:Class...) is read and dropped. *)
let read_triples ?ontology (src : quad Seq.t) =
  let named = ref [] in
  let g = graph src named in
  let r =
    { g; ck = Hashtbl.create 256; pk = Hashtbl.create 64; rind = Hashtbl.create 64; rind_order = []; head = None; ce_b = Hashtbl.create 256;
      dr_b = Hashtbl.create 16; ope_b = Hashtbl.create 16; ann = Hashtbl.create 256; ann_order = [] }
  in
  let head_read, version, imports = header r ontology in
  let dropped = redundant r in
  declarations r;
  infer r;
  annotations r;
  (* Tables 11 to 15, until no blank node is left to read *)
  let todo = ref [] and seen = Hashtbl.create 256 in
  let kinds = List.map (fun c -> Iri c) [ owl ^ "Class"; owl ^ "Restriction"; rdfs ^ "Datatype"; owl ^ "DataRange" ] in
  Array.iteri
    (fun i (q : quad) ->
      match q.s with
      | Blank _ when g.alive.(i) && ((q.p = rdf_type && List.mem q.o kinds) || q.p = owl ^ "inverseOf") && not (Hashtbl.mem seen q.s) ->
        Hashtbl.replace seen q.s (); todo := q.s :: !todo
      | _ -> ())
    g.qs;
  todo := List.rev !todo;
  let progress = ref true in
  while !progress do
    progress := false;
    todo := List.filter (fun x -> if define r x then (progress := true; false) else true) !todo
  done;
  let out = ref [] in
  let emit kind annotations tr = out := ({ annotations; kind }, tr) :: !out in
  (* Table 17: the annotated axioms, each main triple once for all the owl:Axiom nodes that reify it *)
  let groups = Hashtbl.create 64 and order = ref [] in
  List.iter
    (fun x ->
      match find g x rdf_type (Iri (owl ^ "Axiom")) with
      | Some ti -> (
        match value g x (owl ^ "annotatedSource"), value g x (owl ^ "annotatedProperty"), value g x (owl ^ "annotatedTarget") with
        | Some (a, s), Some (b, Iri pr), Some (c, t) -> (
          match find g s pr t with
          | Some m ->
            if not (Hashtbl.mem groups m) then order := m :: !order;
            Hashtbl.add groups m (x, [ ti; a; b; c ])
          | None -> ())
        | _ -> ())
      | None -> ())
    r.rind_order;
  List.iter
    (fun m ->
      let ws = List.rev (Hashtbl.find_all groups m) in
      (* the reifications taken out first: a list the main triple holds is then held by it alone *)
      List.iter (fun (_, own) -> List.iter (kill g) own) ws;
      match main r m with
      | Some (kind, tr) ->
        List.iter (fun (x, own) -> let anns = take_ann r x in emit kind (List.map fst anns) ((m :: tr) @ own @ List.concat_map snd anns)) ws;
        kill g m;
        List.iter (kill g) tr
      | None -> List.iter (fun (_, own) -> List.iter (revive g) own) ws)
    (List.rev !order);
  (* Table 16 *)
  Array.iteri
    (fun i _ ->
      if g.alive.(i) then
        match main r i with
        | Some (kind, tr) -> emit kind [] (i :: tr); kill g i; List.iter (kill g) tr
        | None -> ())
    g.qs;
  List.iter
    (fun x ->
      match node_axiom r x with
      | Some (kind, own) ->
        let anns = take_ann r x in
        emit kind (List.map fst anns) (own @ List.concat_map snd anns);
        List.iter (kill g) own
      | None -> ())
    r.rind_order;
  (* the annotation assertions: ANN(x) of each x but the reification nodes and the header's *)
  let head_anns = match r.head with Some x -> take_ann r x | None -> [] in
  List.iter
    (fun x ->
      if not (Hashtbl.mem r.rind x) then
        match ind x with
        | Some (a, _) -> List.iter (fun ((an : annotation), tr) -> emit (AnnotationAssertion (an.property, a, an.value)) an.nested tr) (take_ann r x)
        | None -> ())
    (List.rev r.ann_order);
  (* Table 18 *)
  Array.iteri
    (fun i _ -> if g.alive.(i) then match owl1_axiom r i with Some (kind, tr) -> emit kind [] (i :: tr); kill g i; List.iter (kill g) tr | None -> ())
    g.qs;
  let found = List.rev !out in
  (* the declarations OWL 2 DL asks for, of what no axiom declares *)
  let declared = Hashtbl.create 256 and wanted = Hashtbl.create 256 and missing = ref [] in
  List.iter (fun ((ax : axiom), _) -> match ax.kind with Declaration e -> Hashtbl.replace declared e () | _ -> ()) found;
  let want e =
    match e with
    | Named_individual_entity _ -> ()
    | Class_entity i | Datatype_entity i | Object_property_entity i | Data_property_entity i | Annotation_property_entity i ->
      if (not (reserved i)) && (not (Hashtbl.mem declared e)) && not (Hashtbl.mem wanted e) then (Hashtbl.replace wanted e (); missing := e :: !missing)
  in
  List.iter (fun (ax, _) -> iter_entities want ax) found;
  (* the header's annotations name their properties too (an axiom of owl:Thing's, whose class no declaration wants) *)
  List.iter (fun ((a : annotation), _) -> iter_entities want { annotations = [ a ]; kind = Declaration (Class_entity (owl ^ "Thing")) }) head_anns;
  let made = List.map (fun e -> { annotations = []; kind = Declaration e }, []) (List.sort compare !missing) in
  let read = Array.make (Array.length g.qs) false in
  List.iter (fun i -> read.(i) <- true) (head_read @ dropped @ List.concat_map snd head_anns);
  let sources =
    List.map
      (fun (ax, tr) ->
        List.iter (fun i -> read.(i) <- true) tr;
        ax, List.map (fun i -> g.qs.(i)) (List.sort_uniq compare tr))
      found
    @ made
  in
  let unread = List.rev !named @ List.filteri (fun i _ -> not read.(i)) (Array.to_list g.qs) in
  let iri = match r.head with Some (Iri i) -> Some i | _ -> None in
  { document = { iri; version; imports; annotations = List.map fst head_anns; axioms = List.map fst sources }; node = r.head; sources; unread }

(** The structural model of a graph and the triples that make no axiom: [read_triples]'s two results *)
let of_triples src =
  let r = read_triples src in
  r.document, r.unread

(* ---- the functional-style syntax, written ---- *)

(** Prefix names and their namespaces, as a document declares them ("" for ':') *)
type prefixes = (string * string) list

(** What the functional syntax cannot hold: an IRI with a space, a control character, a double quote or one of
    < > { } | ^ ` and the backslash *)
exception Unprintable of string

(* is a local name written as is after a prefix: ASCII letters, digits, '_', '-' and inner '.' (SPARQL's PN_LOCAL,
   its ASCII part), a letter, digit or '_' first *)
let plain_local l =
  let n = String.length l in
  n > 0
  && (match l.[0] with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false)
  && l.[n - 1] <> '.'
  && String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' | '.' -> true | _ -> false) l

(** Whether an IRI holds only characters an IRI may hold in full (RFC 3987): no control character, space, double
    quote, or one of < > { } | ^ ` and the backslash *)
let iri_ok i = not (String.exists (function '\000' .. ' ' | '<' | '>' | '"' | '{' | '}' | '|' | '\\' | '^' | '`' -> true | _ -> false) i)

let print_full b i =
  if not (iri_ok i) then raise (Unprintable (Printf.sprintf "the IRI <%s> holds a character the functional syntax cannot write" i));
  Buffer.add_char b '<';
  Buffer.add_string b i;
  Buffer.add_char b '>'

(** How an IRI is abbreviated by [prefixes]: the longest namespace it starts with whose local name is plain (ASCII
    letters, digits, '_', '-' and inner '.'), as its prefix name and that local name; None when none fits *)
let abbreviation (px : prefixes) i =
  let n = String.length i in
  List.fold_left
    (fun acc (p, ns) ->
      let k = String.length ns in
      if k < n && starts_with ns i && plain_local (String.sub i k (n - k)) then match acc with Some (_, l) when n - String.length l >= k -> acc | _ -> Some (p, String.sub i k (n - k))
      else acc)
    None px

(* an IRI by its abbreviation, else in full *)
let print_iri b (px : prefixes) i =
  match abbreviation px i with
  | Some (p, l) -> Buffer.add_string b p; Buffer.add_char b ':'; Buffer.add_string b l
  | None -> print_full b i

(* a node ID: its letters and digits as they are, any other byte as '_' and two hexadecimal digits (so two labels
   stay two) *)
let print_node b l =
  Buffer.add_string b "_:";
  String.iter (function ('a' .. 'z' | 'A' .. 'Z' | '0' .. '9') as c -> Buffer.add_char b c | c -> Printf.bprintf b "_%02X" (Char.code c)) l

let print_literal b px (l : literal) =
  Buffer.add_char b '"';
  String.iter (fun c -> if c = '"' || c = '\\' then Buffer.add_char b '\\'; Buffer.add_char b c) l.lex;
  Buffer.add_char b '"';
  if l.lang <> "" then (Buffer.add_char b '@'; Buffer.add_string b l.lang)
  else if l.dt <> xsd_string then (Buffer.add_string b "^^"; print_iri b px l.dt)

let print_value b px = function Iri_value i -> print_iri b px i | Anonymous_value n -> print_node b n | Literal_value l -> print_literal b px l

let rec print_annotation b px (a : annotation) =
  Buffer.add_string b "Annotation(";
  List.iter (fun a -> print_annotation b px a; Buffer.add_char b ' ') a.nested;
  print_iri b px a.property;
  Buffer.add_char b ' ';
  print_value b px a.value;
  Buffer.add_char b ')'

let print_into b px (ax : axiom) =
  let sp () = Buffer.add_char b ' ' in
  let iri = print_iri b px in
  let open_ name = Buffer.add_string b name; Buffer.add_char b '(' in
  let close () = Buffer.add_char b ')' in
  let items f l = List.iteri (fun k x -> if k > 0 then sp (); f x) l in
  let node name f = open_ name; f (); close () in
  let ind = function Named i -> iri i | Anonymous n -> print_node b n in
  let lit = print_literal b px in
  let ope = function Prop p -> iri p | Inverse p -> node "ObjectInverseOf" (fun () -> iri p) in
  let rec dr = function
    | Datatype d -> iri d
    | DataIntersectionOf l -> node "DataIntersectionOf" (fun () -> items dr l)
    | DataUnionOf l -> node "DataUnionOf" (fun () -> items dr l)
    | DataComplementOf d -> node "DataComplementOf" (fun () -> dr d)
    | DataOneOf l -> node "DataOneOf" (fun () -> items lit l)
    | DatatypeRestriction (d, fs) -> node "DatatypeRestriction" (fun () -> iri d; List.iter (fun (f, v) -> sp (); iri f; sp (); lit v) fs)
  in
  let card name n p f c = node name (fun () -> Buffer.add_string b (string_of_int n); sp (); p (); Option.iter (fun c -> sp (); f c) c) in
  let rec ce = function
    | Class c -> iri c
    | ObjectIntersectionOf l -> node "ObjectIntersectionOf" (fun () -> items ce l)
    | ObjectUnionOf l -> node "ObjectUnionOf" (fun () -> items ce l)
    | ObjectComplementOf c -> node "ObjectComplementOf" (fun () -> ce c)
    | ObjectOneOf l -> node "ObjectOneOf" (fun () -> items ind l)
    | ObjectSomeValuesFrom (p, c) -> node "ObjectSomeValuesFrom" (fun () -> ope p; sp (); ce c)
    | ObjectAllValuesFrom (p, c) -> node "ObjectAllValuesFrom" (fun () -> ope p; sp (); ce c)
    | ObjectHasValue (p, a) -> node "ObjectHasValue" (fun () -> ope p; sp (); ind a)
    | ObjectHasSelf p -> node "ObjectHasSelf" (fun () -> ope p)
    | ObjectMinCardinality (n, p, c) -> card "ObjectMinCardinality" n (fun () -> ope p) ce c
    | ObjectMaxCardinality (n, p, c) -> card "ObjectMaxCardinality" n (fun () -> ope p) ce c
    | ObjectExactCardinality (n, p, c) -> card "ObjectExactCardinality" n (fun () -> ope p) ce c
    | DataSomeValuesFrom (ps, d) -> node "DataSomeValuesFrom" (fun () -> List.iter (fun p -> iri p; sp ()) ps; dr d)
    | DataAllValuesFrom (ps, d) -> node "DataAllValuesFrom" (fun () -> List.iter (fun p -> iri p; sp ()) ps; dr d)
    | DataHasValue (p, l) -> node "DataHasValue" (fun () -> iri p; sp (); lit l)
    | DataMinCardinality (n, p, d) -> card "DataMinCardinality" n (fun () -> iri p) dr d
    | DataMaxCardinality (n, p, d) -> card "DataMaxCardinality" n (fun () -> iri p) dr d
    | DataExactCardinality (n, p, d) -> card "DataExactCardinality" n (fun () -> iri p) dr d
  in
  let value = print_value b px in
  let axiom name f = node name (fun () -> List.iter (fun a -> print_annotation b px a; sp ()) ax.annotations; f ()) in
  let pair f g' a c () = f a; sp (); g' c in
  match ax.kind with
  | Declaration e ->
    let k, i =
      match e with
      | Class_entity i -> "Class", i
      | Datatype_entity i -> "Datatype", i
      | Object_property_entity i -> "ObjectProperty", i
      | Data_property_entity i -> "DataProperty", i
      | Annotation_property_entity i -> "AnnotationProperty", i
      | Named_individual_entity i -> "NamedIndividual", i
    in
    axiom "Declaration" (fun () -> node k (fun () -> iri i))
  | SubClassOf (a, c) -> axiom "SubClassOf" (pair ce ce a c)
  | EquivalentClasses l -> axiom "EquivalentClasses" (fun () -> items ce l)
  | DisjointClasses l -> axiom "DisjointClasses" (fun () -> items ce l)
  | DisjointUnion (c, l) -> axiom "DisjointUnion" (fun () -> iri c; sp (); items ce l)
  | SubObjectPropertyOf (Sub a, p) -> axiom "SubObjectPropertyOf" (pair ope ope a p)
  | SubObjectPropertyOf (Chain l, p) -> axiom "SubObjectPropertyOf" (fun () -> node "ObjectPropertyChain" (fun () -> items ope l); sp (); ope p)
  | EquivalentObjectProperties l -> axiom "EquivalentObjectProperties" (fun () -> items ope l)
  | DisjointObjectProperties l -> axiom "DisjointObjectProperties" (fun () -> items ope l)
  | InverseObjectProperties (a, c) -> axiom "InverseObjectProperties" (pair ope ope a c)
  | ObjectPropertyDomain (p, c) -> axiom "ObjectPropertyDomain" (pair ope ce p c)
  | ObjectPropertyRange (p, c) -> axiom "ObjectPropertyRange" (pair ope ce p c)
  | FunctionalObjectProperty p -> axiom "FunctionalObjectProperty" (fun () -> ope p)
  | InverseFunctionalObjectProperty p -> axiom "InverseFunctionalObjectProperty" (fun () -> ope p)
  | ReflexiveObjectProperty p -> axiom "ReflexiveObjectProperty" (fun () -> ope p)
  | IrreflexiveObjectProperty p -> axiom "IrreflexiveObjectProperty" (fun () -> ope p)
  | SymmetricObjectProperty p -> axiom "SymmetricObjectProperty" (fun () -> ope p)
  | AsymmetricObjectProperty p -> axiom "AsymmetricObjectProperty" (fun () -> ope p)
  | TransitiveObjectProperty p -> axiom "TransitiveObjectProperty" (fun () -> ope p)
  | SubDataPropertyOf (a, c) -> axiom "SubDataPropertyOf" (pair iri iri a c)
  | EquivalentDataProperties l -> axiom "EquivalentDataProperties" (fun () -> items iri l)
  | DisjointDataProperties l -> axiom "DisjointDataProperties" (fun () -> items iri l)
  | DataPropertyDomain (p, c) -> axiom "DataPropertyDomain" (pair iri ce p c)
  | DataPropertyRange (p, d) -> axiom "DataPropertyRange" (pair iri dr p d)
  | FunctionalDataProperty p -> axiom "FunctionalDataProperty" (fun () -> iri p)
  | DatatypeDefinition (d, r) -> axiom "DatatypeDefinition" (pair iri dr d r)
  | HasKey (c, ops, dps) ->
    axiom "HasKey" (fun () -> ce c; sp (); node "" (fun () -> items ope ops); sp (); node "" (fun () -> items iri dps))
  | SameIndividual l -> axiom "SameIndividual" (fun () -> items ind l)
  | DifferentIndividuals l -> axiom "DifferentIndividuals" (fun () -> items ind l)
  | ClassAssertion (c, a) -> axiom "ClassAssertion" (pair ce ind c a)
  | ObjectPropertyAssertion (p, a, c) -> axiom "ObjectPropertyAssertion" (fun () -> ope p; sp (); ind a; sp (); ind c)
  | NegativeObjectPropertyAssertion (p, a, c) -> axiom "NegativeObjectPropertyAssertion" (fun () -> ope p; sp (); ind a; sp (); ind c)
  | DataPropertyAssertion (p, a, l) -> axiom "DataPropertyAssertion" (fun () -> iri p; sp (); ind a; sp (); lit l)
  | NegativeDataPropertyAssertion (p, a, l) -> axiom "NegativeDataPropertyAssertion" (fun () -> iri p; sp (); ind a; sp (); lit l)
  | AnnotationAssertion (p, s, v) -> axiom "AnnotationAssertion" (fun () -> iri p; sp (); ind s; sp (); value v)
  | SubAnnotationPropertyOf (a, c) -> axiom "SubAnnotationPropertyOf" (pair iri iri a c)
  | AnnotationPropertyDomain (p, u) -> axiom "AnnotationPropertyDomain" (pair iri iri p u)
  | AnnotationPropertyRange (p, u) -> axiom "AnnotationPropertyRange" (pair iri iri p u)

(** An axiom in the functional syntax, on one line, its IRIs abbreviated by [prefixes] where the local name allows
    (Unprintable for an IRI the syntax cannot hold) *)
let print_axiom px ax =
  let b = Buffer.create 128 in
  print_into b px ax;
  Buffer.contents b

(** A document's text in the functional syntax up to its axioms: its prefixes, then Ontology( with its IRI, version
    IRI, imports and annotations; the axioms follow, one a line, then ")" *)
let print_header px (o : ontology) =
  let b = Buffer.create 1024 in
  List.iter (fun (p, ns) -> Buffer.add_string b "Prefix("; Buffer.add_string b p; Buffer.add_string b ":="; print_full b ns; Buffer.add_string b ")\n") px;
  Buffer.add_string b "\n\nOntology(";
  Option.iter (fun i -> print_full b i; Option.iter (fun v -> Buffer.add_char b '\n'; print_full b v) o.version) o.iri;
  List.iter (fun i -> Buffer.add_string b "\nImport("; print_full b i; Buffer.add_char b ')') o.imports;
  List.iter (fun a -> Buffer.add_char b '\n'; print_annotation b px a) o.annotations;
  Buffer.add_string b "\n\n";
  Buffer.contents b
