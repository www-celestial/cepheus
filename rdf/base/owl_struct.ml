(* The OWL 2 structural model (W3C, OWL 2 Web Ontology Language Structural Specification and Functional-Style Syntax
   (Second Edition), 2012, sections 5 to 11): entities, property expressions, data ranges, class expressions, axioms
   with their annotations, and a document's header; and its mapping to RDF triples (W3C, OWL 2 Mapping to RDF Graphs
   (Second Edition), 2012, section 2: Table 1, the annotations of Table 2, the annotated axioms of 2.3). The readers of
   the functional syntax and of OWL/XML build an axiom at a time and give its triples at once through [quad], as the
   RDF parsers do: the database holds RDF, one way in.

   Every blank node the mapping makes comes from [blank], fresh at each use (2.1); an anonymous individual is the
   blank node of its node ID, the same one wherever the document names it. An operand that two main triples share (the
   middle classes of EquivalentClasses( A B C )) is mapped once, its node used by both. *)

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
