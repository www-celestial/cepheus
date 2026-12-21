(* A view's OWL axioms: its asserted facts as the dump gives them (the predicates' properties, the OWL library's
   mapped ones), read back by the W3C mapping from RDF graphs (Owl_struct.read_triples), each axiom with the triples
   it came from. The database's one loaded document, when it holds one, names the header's node. *)

(** Each OWL axiom a view's asserted facts make, with the triples it came from (none for a declaration made from
    use), in the order the mapping's tables read them *)
let axioms (v : Cepheus.view) (vo : Rdf_kinds.vocab) =
  let qs = ref [] in
  ignore (Rdf_dump.dump v vo { Rdf_out.quad = (fun q -> qs := q :: !qs); finish = ignore });
  let ontology = Option.bind (Rdf_load.document_header v vo) (fun (h : Owl_struct.ontology) -> h.iri) in
  (Owl_struct.read_triples ?ontology (List.to_seq (List.rev !qs))).sources
