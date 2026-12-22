(* A view's OWL axioms: its asserted facts as the dump gives them (the predicates' properties, the OWL library's
   mapped ones), read back by the W3C mapping from RDF graphs (Owl_struct.read_triples), each axiom with the triples
   it came from. The database's one loaded document, when it holds one, names the header's node. *)

(* an individual: a subject typed by a class of its own (not OWL's, RDF's or RDFS's, but owl:Thing and
   owl:NamedIndividual), with no fact of OWL's other mapped properties: an assertion's subject, read by a module
   only with its data *)
let individual (v : Cepheus.view) (vo : Rdf_kinds.vocab) =
  let others = List.filter_map (fun (_, p) -> if p = vo.o.type_ then None else Some p) (Rdf_kinds.mapped vo.o) in
  let meta = [ Rdf_term.owl; Rdf_term.rdf; Rdf_term.rdfs ] in
  let own c =
    match Rdf_kinds.term_of_thing v vo c with
    | Rdf_term.Iri i -> i = Rdf_term.owl ^ "Thing" || i = Rdf_term.owl ^ "NamedIndividual" || not (List.exists (fun ns -> String.starts_with ~prefix:ns i) meta)
    | _ -> true
  in
  fun e ->
    List.exists (function Cepheus.Link c -> own c | _ -> false) (Rdf_kinds.values v e vo.o.type_)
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
