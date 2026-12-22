(* ⊥-modules: the part of a database's OWL axioms and rules that a signature needs, as a template takes it.

   An axiom is ⊥-local with respect to a signature Σ when it holds in every interpretation in which the classes and
   properties outside Σ are empty (Cuenca Grau, Horrocks, Kazakov and Sattler, "Modular Reuse of Ontologies: Theory
   and Practice", JAIR 31, 2008: Definition 24 and the grammar of its Fig. 3, read syntactically). The ⊥-module of Σ
   (section 5's algorithm) holds the axioms that are not local with respect to Σ grown by the signature of every axiom
   it takes, until none is left; it entails everything the whole entails over Σ (the paper's Theorem 21). Of the
   kinds of syntactic module (Sattler, Schneider and Zakharyaschev, "Which Kind of Module Should I Extract?", DL
   2009), the ⊥-module holds what lies above Σ's classes (their superclasses, what they need), not what lies below
   them: what a template takes. Only an axiom that names an entity just added is checked again, through an index from
   entity to axioms.

   OWL 2's constructs beyond the paper's (keys, data properties and ranges, self restrictions, chains, assertions)
   follow the case analysis of the OWL API's SyntacticLocalityEvaluator (uk.ac.manchester.cs.owlapi.modularity),
   Copyright the University of Manchester, used under the Apache License, Version 2.0
   (http://www.apache.org/licenses/LICENSE-2.0); no code of it is copied here. A DatatypeDefinition is local while
   its datatype is outside Σ.

   Cepheus's rules join as the axioms do: a rule outside the libraries (names under owl/, rdf/, dl/ or cepheus/) is
   local when one of its positive patterns (not a Not's, an Optional's, a template's or a formula's) names a
   property or a class (the thing in the value of an rdf:type pattern) outside Σ: it gives nothing there. A rule that is not local
   joins, and every property and class it names joins Σ. A property is named by its predicate's IRI, or, holding no
   triple, by its name in the schema.

   The declarations of the entities of the final Σ and the annotation assertions about them are kept, with the
   declarations of the annotation properties the kept axioms use. Class and property assertions about individuals
   (and SameIndividual, DifferentIndividuals) are left out unless [data]. *)

open Cepheus
module O = Owl_struct
module T = Rdf_term

(** A module: its final signature (IRIs, and the schema names of properties no IRI names), sorted; its axioms in
    the database's order, each with the triples it came from (Cepheus_rdf.axioms); the names of its rules, sorted *)
type module_ = { signature : string list; axioms : (O.axiom * T.quad list) list; rules : string list }

let thing = T.owl ^ "Thing"
let nothing = T.owl ^ "Nothing"
let top_object = T.owl ^ "topObjectProperty"
let bottom_object = T.owl ^ "bottomObjectProperty"
let top_data = T.owl ^ "topDataProperty"
let bottom_data = T.owl ^ "bottomDataProperty"
let rdfs_literal = T.rdfs ^ "Literal"

(** Whether an axiom is ⊥-local with respect to the signature [inside] tells: true for declarations and annotation
    axioms, which say nothing of the classes and properties *)
let local (inside : string -> bool) (ax : O.axiom) =
  let bot_class c = c = nothing || (c <> thing && not (inside c)) in
  let bot_op = function O.Prop p | O.Inverse p -> p = bottom_object || (p <> top_object && not (inside p)) in
  let top_op = function O.Prop p | O.Inverse p -> p = top_object in
  let bot_dp p = p = bottom_data || (p <> top_data && not (inside p)) in
  let some_bot f = function Some c -> f c | None -> false in
  (* a class expression empty in every such interpretation, and one that is everything *)
  let rec bot = function
    | O.Class c -> bot_class c
    | ObjectIntersectionOf l -> List.exists bot l
    | ObjectUnionOf l -> List.for_all bot l
    | ObjectComplementOf c -> top c
    | ObjectOneOf l -> l = []
    | ObjectSomeValuesFrom (p, c) -> bot_op p || bot c
    | ObjectAllValuesFrom _ | ObjectMaxCardinality _ | DataAllValuesFrom _ | DataMaxCardinality _ -> false
    | ObjectHasValue (p, _) | ObjectHasSelf p -> bot_op p
    | ObjectMinCardinality (n, p, c) | ObjectExactCardinality (n, p, c) -> n > 0 && (bot_op p || some_bot bot c)
    | DataSomeValuesFrom (ps, _) -> List.exists bot_dp ps
    | DataHasValue (p, _) -> bot_dp p
    | DataMinCardinality (n, p, _) | DataExactCardinality (n, p, _) -> n > 0 && bot_dp p
  and top = function
    | O.Class c -> c = thing
    | ObjectIntersectionOf l -> List.for_all top l
    | ObjectUnionOf l -> List.exists top l
    | ObjectComplementOf c -> bot c
    | ObjectOneOf _ | ObjectSomeValuesFrom _ | ObjectHasValue _ | ObjectHasSelf _ | DataSomeValuesFrom _ | DataHasValue _ -> false
    | ObjectAllValuesFrom (p, c) -> bot_op p || top c
    | ObjectMinCardinality (n, _, _) | DataMinCardinality (n, _, _) -> n = 0
    | ObjectMaxCardinality (_, p, c) -> bot_op p || some_bot bot c
    | ObjectExactCardinality (n, p, c) -> n = 0 && (bot_op p || some_bot bot c)
    | DataAllValuesFrom (ps, d) -> List.exists bot_dp ps || d = O.Datatype rdfs_literal
    | DataMaxCardinality (_, p, _) -> bot_dp p
    | DataExactCardinality (n, p, _) -> n = 0 && bot_dp p
  in
  let all_but_one f l = List.length (List.filter (fun x -> not (f x)) l) <= 1 in
  match ax.kind with
  | Declaration _ | AnnotationAssertion _ | SubAnnotationPropertyOf _ | AnnotationPropertyDomain _ | AnnotationPropertyRange _ -> true
  | SubClassOf (a, b) -> bot a || top b
  | EquivalentClasses l -> List.for_all bot l || List.for_all top l
  | DisjointClasses l -> all_but_one bot l
  | DisjointUnion (c, l) -> bot_class c && List.for_all bot l
  | SubObjectPropertyOf (Sub p, q) -> bot_op p || top_op q
  | SubObjectPropertyOf (Chain l, q) -> List.exists bot_op l || top_op q
  | EquivalentObjectProperties l -> List.for_all bot_op l || List.for_all top_op l
  | DisjointObjectProperties l -> all_but_one bot_op l
  | InverseObjectProperties (p, q) -> (bot_op p && bot_op q) || (top_op p && top_op q)
  | ObjectPropertyDomain (p, c) | ObjectPropertyRange (p, c) -> bot_op p || top c
  | FunctionalObjectProperty p | InverseFunctionalObjectProperty p | IrreflexiveObjectProperty p | SymmetricObjectProperty p
  | AsymmetricObjectProperty p | TransitiveObjectProperty p ->
    bot_op p
  | ReflexiveObjectProperty p -> top_op p
  | SubDataPropertyOf (p, q) -> bot_dp p || q = top_data
  | EquivalentDataProperties l -> List.for_all bot_dp l || List.for_all (( = ) top_data) l
  | DisjointDataProperties l -> all_but_one bot_dp l
  | DataPropertyDomain (p, c) -> bot_dp p || top c
  | DataPropertyRange (p, d) -> bot_dp p || d = O.Datatype rdfs_literal
  | FunctionalDataProperty p -> bot_dp p
  | DatatypeDefinition (d, _) -> not (inside d)
  | HasKey (c, _, _) -> bot c
  | SameIndividual _ | DifferentIndividuals _ -> false
  | ClassAssertion (c, _) -> top c
  | ObjectPropertyAssertion (p, _, _) -> top_op p
  | NegativeObjectPropertyAssertion (p, _, _) -> bot_op p
  | DataPropertyAssertion (p, _, _) -> p = top_data
  | NegativeDataPropertyAssertion (p, _, _) -> bot_dp p

(* the entities an axiom names, but its annotation properties and the built-in ones *)
let entities (ax : O.axiom) =
  let l = ref [] and seen = Hashtbl.create 8 in
  O.iter_entities
    (function
      | O.Annotation_property_entity _ -> ()
      | Class_entity i | Datatype_entity i | Object_property_entity i | Data_property_entity i | Named_individual_entity i ->
        if not (O.reserved i || Hashtbl.mem seen i) then (Hashtbl.replace seen i (); l := i :: !l))
    ax;
  !l

(* an assertion about individuals, left out unless [data] *)
let assertion (ax : O.axiom) =
  match ax.kind with
  | ClassAssertion _ | ObjectPropertyAssertion _ | NegativeObjectPropertyAssertion _ | DataPropertyAssertion _ | NegativeDataPropertyAssertion _
  | SameIndividual _ | DifferentIndividuals _ ->
    true
  | _ -> false

(* a declaration or an annotation axiom: kept by what the final signature and the kept axioms name, not by locality *)
let annotation_axiom (ax : O.axiom) =
  match ax.kind with
  | Declaration _ | AnnotationAssertion _ | SubAnnotationPropertyOf _ | AnnotationPropertyDomain _ | AnnotationPropertyRange _ -> true
  | _ -> false

(* a rule or a property of the libraries (owl/, rdf/, dl/, cepheus/): never a module's own *)
let library name = List.exists (fun p -> String.starts_with ~prefix:p name) [ "owl/"; "rdf/"; "dl/"; "cepheus/" ]

(** The ⊥-module of [signature] in view [v]: [signature] holds IRIs, and the names of properties in the schema (a
    predicate's, "rdf/IRI…", stands for its IRI); [data] keeps the assertions about individuals in play, read only
    then; [max]: the triples read, Rdf_out.Too_large past them *)
let module_of ?max (v : view) (vo : Rdf_kinds.vocab) ~signature ~data =
  let sigma = Hashtbl.create 64 and fresh = Queue.create () in
  let add s = if not (O.reserved s || Hashtbl.mem sigma s) then (Hashtbl.replace sigma s (); Queue.push s fresh) in
  let inside s = O.reserved s || library s || Hashtbl.mem sigma s in
  List.iter (fun s -> add (match Rdf_kinds.parse_name s with Some (pred, _) -> pred | None -> s)) signature;
  (* the axioms, those in play indexed by the entities they name *)
  let all = Array.of_list (Rdf_axioms.axioms ?max ~tbox:(not data) v vo) in
  let n = Array.length all in
  let in_play = Array.map (fun ((a : O.axiom), _) -> not (annotation_axiom a) && (data || not (assertion a))) all in
  let ents = Array.map (fun (a, _) -> entities a) all in
  let by_entity = Hashtbl.create 1024 in
  Array.iteri (fun i l -> if in_play.(i) then List.iter (fun e -> Hashtbl.add by_entity e (`Axiom i)) l) ents;
  let taken = Array.make n false in
  let check_axiom i = if in_play.(i) && (not taken.(i)) && not (local inside (fst all.(i))) then (taken.(i) <- true; List.iter add ents.(i)) in
  (* the rules outside the libraries: the symbols of their positive patterns, and all they name *)
  let mapped = Rdf_kinds.mapped vo.o in
  let prop_symbol p =
    match List.find_opt (fun (_, q) -> q = p) mapped with
    | Some (pred, _) -> Some pred
    | None -> (
      match Schema.find v.schema p with
      | Some d -> Some (match Rdf_kinds.parse_name d.name with Some (pred, _) -> pred | None -> d.name)
      | None -> None)
  in
  let class_symbol = function
    | Thing c | Val (Link c) -> (match Rdf_kinds.term_of_thing v vo c with T.Iri i -> Some i | _ -> None)
    | _ -> None
  in
  let symbols p (x : term) =
    if p < 0 then [] else Option.to_list (prop_symbol p) @ if p = vo.o.type_ then Option.to_list (class_symbol x) else []
  in
  let rules =
    Array.of_list
      (List.filter_map
         (fun (_, (name, text)) -> if library name then None else match Rules.of_text name text with Ok r -> Some r | Error _ -> None)
         (Schema.rules v.schema))
  in
  let positive (r : rule) =
    List.concat_map (fun (q : pattern) -> if q.p >= 0 && Rules.base_prop q.p = q.p then symbols q.p q.v else []) r.where
  in
  let named (r : rule) =
    List.concat_map (fun (q : pattern) -> symbols (Rules.base_prop q.p) q.v) r.where
    @ match r.head with Give h -> symbols (Rules.head_prop h.p) h.v | Never -> []
  in
  let rule_taken = Array.make (Array.length rules) false in
  Array.iteri (fun j r -> List.iter (fun s -> Hashtbl.add by_entity s (`Rule j)) (positive r)) rules;
  let check_rule j =
    if (not rule_taken.(j)) && List.for_all inside (positive rules.(j)) then (rule_taken.(j) <- true; List.iter add (named rules.(j)))
  in
  (* every axiom and rule once, then again only those that name an entity just added *)
  for i = 0 to n - 1 do check_axiom i done;
  Array.iteri (fun j _ -> check_rule j) rules;
  while not (Queue.is_empty fresh) do
    let s = Queue.pop fresh in
    List.iter (function `Axiom i -> check_axiom i | `Rule j -> check_rule j) (Hashtbl.find_all by_entity s)
  done;
  (* the annotations of the final signature, and the annotation properties of all that is kept *)
  let used = Hashtbl.create 16 in
  let rec use (a : O.annotation) = Hashtbl.replace used a.property (); List.iter use a.nested in
  let about (a : O.axiom) =
    match a.kind with
    | AnnotationAssertion (_, O.Named s, _) -> Hashtbl.mem sigma s
    | _ -> false
  in
  Array.iteri
    (fun i ((a : O.axiom), _) ->
      if taken.(i) || about a then begin
        List.iter use a.annotations;
        match a.kind with AnnotationAssertion (p, _, _) -> Hashtbl.replace used p () | _ -> ()
      end)
    all;
  let kept i ((a : O.axiom), _) =
    taken.(i) || about a
    ||
    match a.kind with
    | Declaration (Annotation_property_entity p) -> Hashtbl.mem used p
    | Declaration (Class_entity e | Datatype_entity e | Object_property_entity e | Data_property_entity e | Named_individual_entity e) -> Hashtbl.mem sigma e
    | SubAnnotationPropertyOf (p, _) | AnnotationPropertyDomain (p, _) | AnnotationPropertyRange (p, _) -> Hashtbl.mem used p
    | _ -> false
  in
  { signature = List.sort compare (Hashtbl.fold (fun s () l -> s :: l) sigma []);
    axioms = List.filteri kept (Array.to_list all);
    rules = List.sort compare (List.filteri (fun j _ -> rule_taken.(j)) (List.map (fun (r : rule) -> r.name) (Array.to_list rules))) }

(** Each axiom of a module in the functional syntax, on one line, its IRIs in full but those of rdf:, rdfs:, xsd: and
    owl: (the prefixes the syntax knows). Raises [Owl_struct.Unprintable] on an IRI the syntax cannot hold. *)
let axiom_texts (m : module_) =
  let px = [ "owl", T.owl; "rdf", T.rdf; "xsd", T.xsd; "rdfs", T.rdfs ] in
  List.map (fun (a, _) -> O.print_axiom px a) m.axioms

(** A module's triples written in [syntax], each once; a declaration the database made from use, which has no triple
    there, is written as its own (an entity the module names only by its declaration keeps its kind). Raises
    [Rdf_out.Unwritable] as the writer does. *)
let text (m : module_) (syntax : Rdf.syntax) =
  let b = Buffer.create 4096 in
  let w = Rdf_out.writer syntax (Buffer.add_string b) in
  let seen = Hashtbl.create 256 in
  let quad q = if not (Hashtbl.mem seen q) then (Hashtbl.replace seen q (); w.quad q) in
  let blanks = ref 0 in
  let blank () = incr blanks; T.Blank (Printf.sprintf "d%d" !blanks) in
  List.iter
    (fun ((a : O.axiom), qs) ->
      match a.kind, qs with Declaration _, [] -> O.to_triples ~quad ~blank { a with annotations = [] } | _ -> List.iter quad qs)
    m.axioms;
  w.finish ();
  Buffer.contents b
