(* A view's OWL axioms: its asserted facts as the dump gives them (the predicates' properties, the OWL library's
   mapped ones), read back by the W3C mapping from RDF graphs (Owl_struct.read_triples), each axiom with the triples
   it came from. The database's one loaded document, when it holds one, names the header's node. *)

(* the vocabulary's predicates that say what a class, a property or a list is: OWL's but its annotation properties and
   its top and bottom properties, rdfs:subPropertyOf, and a list's two (the others of RDF and RDFS, a label's or
   rdf:value, are an individual's as well; those the OWL library holds are its mapped properties) *)
let structural pred =
  let local ns = if String.starts_with ~prefix:ns pred then Some (String.sub pred (String.length ns) (String.length pred - String.length ns)) else None in
  match local Rdf_term.owl with
  | Some
      ( "versionInfo" | "deprecated" | "backwardCompatibleWith" | "incompatibleWith" | "priorVersion" | "topObjectProperty"
      | "bottomObjectProperty" | "topDataProperty" | "bottomDataProperty" ) -> false
  | Some _ -> true
  | None -> pred = Rdf_term.rdfs ^ "subPropertyOf" || pred = Rdf_term.rdf_first || pred = Rdf_term.rdf_rest

(* an individual: a subject whose types are all classes of its own (not OWL's, RDF's or RDFS's, but owl:Thing and
   owl:NamedIndividual), one at least, with no fact of OWL's other mapped properties nor of a structural predicate: an
   assertion's subject, read by a module only with its data. A property that is a class's individual too
   (ex:hasPart a owl:ObjectProperty, ex:CoreRelation) is none: its axioms are the ontology's *)
let individual (v : Cepheus.view) (vo : Rdf_kinds.vocab) =
  let others = List.filter_map (fun (_, p) -> if p = vo.o.type_ then None else Some p) (Rdf_kinds.mapped vo.o) in
  let others = ref others in
  for p = Cepheus.Schema.first_prop to Cepheus.Schema.count v.schema - 1 do
    match Option.bind (Cepheus.Schema.find v.schema p) (fun (d : Cepheus.Schema.prop) -> Rdf_kinds.parse_name d.name) with
    | Some (pred, _) when structural pred -> others := p :: !others
    | _ -> ()
  done;
  let others = !others in
  let meta = [ Rdf_term.owl; Rdf_term.rdf; Rdf_term.rdfs ] in
  let own c =
    match Rdf_kinds.term_of_thing v vo c with
    | Rdf_term.Iri i -> i = Rdf_term.owl ^ "Thing" || i = Rdf_term.owl ^ "NamedIndividual" || not (List.exists (fun ns -> String.starts_with ~prefix:ns i) meta)
    | _ -> true
  in
  fun e ->
    let types = Rdf_kinds.values v e vo.o.type_ in
    types <> []
    && List.for_all (function Cepheus.Link c -> own c | _ -> false) types
    && not (List.exists (fun p -> Rdf_kinds.values v e p <> []) others)

(** Each OWL axiom a view's asserted facts make, with the triples it came from (none for a declaration made from
    use), in the order the mapping's tables read them. [tbox]: the individuals' facts left out (a module without its
    data); [max]: the triples read whole, Rdf_out.Too_large past them (no bound by default) *)
let axioms ?(max = max_int) ?(tbox = false) (v : Cepheus.view) (vo : Rdf_kinds.vocab) =
  let qs = ref [] and n = ref 0 in
  let keep = if tbox then (let ind = individual v vo in fun e -> not (ind e)) else fun _ -> true in
  let quad q = incr n; if !n > max then Rdf_out.too_large "a module" max; qs := q :: !qs in
  ignore (Rdf_dump.dump ~keep v vo { Rdf_out.quad; finish = ignore });
  let ontology = Option.bind (Rdf_load.document_header v vo) (fun (h : Owl_struct.ontology) -> h.iri) in
  (Owl_struct.read_triples ?ontology (List.to_seq (List.rev !qs))).sources
