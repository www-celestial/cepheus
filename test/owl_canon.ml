(* How the W3C mapping from RDF graphs gives axioms back (OWL 2 Mapping to RDF Graphs, section 3), for the tests
   that compare axioms: the canonical form of an axiom list, declared as OWL 2 DL asks; and a document written in
   OWL/XML, with the order its axioms come back in. *)

open Cepheus_rdf
module T = Rdf_term
module O = Owl_struct

(* an axiom as the mapping gives it back: an n-ary EquivalentClasses, EquivalentObjectProperties,
   EquivalentDataProperties or SameIndividual as its consecutive pairs (2.3.2's main triples, Table 16's binary
   axioms); an inverse's assertion as its property's; "x@l"^^rdf:PlainLiteral as the RDF 1.1 literal it is; the
   annotations a set *)
(* the form literals are compared in: their terms as they are, or as a database gives them back (Rdf_kinds.canonical) *)
let literal_form : (T.t -> T.t) ref = ref Fun.id

let c_lit (l : O.literal) = match !literal_form (O.literal_term l) with T.Literal x -> { O.lex = x.lex; dt = x.dt; lang = x.lang } | _ -> l
let c_value = function O.Literal_value l -> O.Literal_value (c_lit l) | v -> v
let rec c_ann (a : O.annotation) = { a with value = c_value a.value; nested = c_anns a.nested }
and c_anns l = List.sort_uniq compare (List.map c_ann l)

let rec c_dr = function
  | O.DataIntersectionOf l -> O.DataIntersectionOf (List.map c_dr l)
  | DataUnionOf l -> DataUnionOf (List.map c_dr l)
  | DataComplementOf d -> DataComplementOf (c_dr d)
  | DataOneOf l -> DataOneOf (List.map c_lit l)
  | DatatypeRestriction (d, fs) -> DatatypeRestriction (d, List.map (fun (f, v) -> f, c_lit v) fs)
  | d -> d

let rec c_ce = function
  | O.ObjectIntersectionOf l -> O.ObjectIntersectionOf (List.map c_ce l)
  | ObjectUnionOf l -> ObjectUnionOf (List.map c_ce l)
  | ObjectComplementOf c -> ObjectComplementOf (c_ce c)
  | ObjectSomeValuesFrom (p, c) -> ObjectSomeValuesFrom (p, c_ce c)
  | ObjectAllValuesFrom (p, c) -> ObjectAllValuesFrom (p, c_ce c)
  | ObjectMinCardinality (n, p, c) -> ObjectMinCardinality (n, p, Option.map c_ce c)
  | ObjectMaxCardinality (n, p, c) -> ObjectMaxCardinality (n, p, Option.map c_ce c)
  | ObjectExactCardinality (n, p, c) -> ObjectExactCardinality (n, p, Option.map c_ce c)
  | DataSomeValuesFrom (ps, d) -> DataSomeValuesFrom (ps, c_dr d)
  | DataAllValuesFrom (ps, d) -> DataAllValuesFrom (ps, c_dr d)
  | DataHasValue (p, l) -> DataHasValue (p, c_lit l)
  | DataMinCardinality (n, p, d) -> DataMinCardinality (n, p, Option.map c_dr d)
  | DataMaxCardinality (n, p, d) -> DataMaxCardinality (n, p, Option.map c_dr d)
  | DataExactCardinality (n, p, d) -> DataExactCardinality (n, p, Option.map c_dr d)
  | c -> c

let pairs l = let rec go = function a :: (b :: _ as r) -> [ a; b ] :: go r | _ -> [] in go l

let canon (ax : O.axiom) =
  let annotations = c_anns ax.annotations in
  let mk kind = { O.annotations; kind } in
  match ax.kind with
  | EquivalentClasses l -> List.map (fun p -> mk (O.EquivalentClasses (List.map c_ce p))) (pairs l)
  | EquivalentObjectProperties l -> List.map (fun p -> mk (O.EquivalentObjectProperties p)) (pairs l)
  | EquivalentDataProperties l -> List.map (fun p -> mk (O.EquivalentDataProperties p)) (pairs l)
  | SameIndividual l -> List.map (fun p -> mk (O.SameIndividual p)) (pairs l)
  | k ->
    [ mk
        (match k with
         | ObjectPropertyAssertion (Inverse p, a, b) -> ObjectPropertyAssertion (Prop p, b, a)
         | SubClassOf (a, b) -> SubClassOf (c_ce a, c_ce b)
         | DisjointClasses l -> DisjointClasses (List.map c_ce l)
         | DisjointUnion (c, l) -> DisjointUnion (c, List.map c_ce l)
         | ObjectPropertyDomain (p, c) -> ObjectPropertyDomain (p, c_ce c)
         | ObjectPropertyRange (p, c) -> ObjectPropertyRange (p, c_ce c)
         | DataPropertyDomain (p, c) -> DataPropertyDomain (p, c_ce c)
         | DataPropertyRange (p, d) -> DataPropertyRange (p, c_dr d)
         | DatatypeDefinition (d, r) -> DatatypeDefinition (d, c_dr r)
         | HasKey (c, o, d) -> HasKey (c_ce c, o, d)
         | ClassAssertion (c, a) -> ClassAssertion (c_ce c, a)
         | DataPropertyAssertion (p, a, l) -> DataPropertyAssertion (p, a, c_lit l)
         | NegativeDataPropertyAssertion (p, a, l) -> NegativeDataPropertyAssertion (p, a, c_lit l)
         | AnnotationAssertion (p, s, v) -> AnnotationAssertion (p, s, c_value v)
         | k -> k) ]

(* the axioms with a declaration of each class, datatype and property they name that none declares: OWL 2 DL's
   typing (structural specification, 5.8.1), which the way back gives *)
let declare_all (axs : O.axiom list) =
  let declared = Hashtbl.create 16 and extra = ref [] in
  List.iter (fun (a : O.axiom) -> match a.kind with Declaration e -> Hashtbl.replace declared e () | _ -> ()) axs;
  List.iter
    (O.iter_entities (fun e ->
         match e with
         | O.Named_individual_entity _ -> ()
         | Class_entity i | Datatype_entity i | Object_property_entity i | Data_property_entity i | Annotation_property_entity i ->
           if (not (O.reserved i)) && not (Hashtbl.mem declared e) then (Hashtbl.replace declared e (); extra := { O.annotations = []; kind = Declaration e } :: !extra)))
    axs;
  axs @ List.rev !extra

let canon_set axs = List.sort_uniq compare (List.concat_map canon (declare_all axs))

(* a document's axioms, its header's annotation properties declared too (on an axiom of owl:Thing's, a class built in
   and never declared), in the canonical form *)
let canon_document (o : O.ontology) =
  let decl = List.tl (declare_all ({ O.annotations = o.annotations; kind = Declaration (Class_entity (T.owl ^ "Thing")) } :: o.axioms)) in
  List.sort_uniq compare (List.concat_map canon decl)

(* a document written in OWL/XML by Rdf_owx_out, with the prefixes a dump gives it *)
let owx_text (o : O.ontology) = let b = Buffer.create 4096 in Rdf_owx_out.write ~out:(Buffer.add_string b) (Rdf_out.owl_prefixes o) o; Buffer.contents b

(* the axioms in the order the OWL/XML writer gives them: the declarations first, then the others as they were *)
let written_order (axs : O.axiom list) = let d, r = List.partition (fun (a : O.axiom) -> match a.kind with Declaration _ -> true | _ -> false) axs in d @ r

(* a document and the one read back from its OWL/XML: the same header and axioms *)
let same_owx (o : O.ontology) (back : O.ontology) =
  back.iri = o.iri && back.version = o.version && back.imports = o.imports && back.annotations = o.annotations && back.axioms = written_order o.axioms
