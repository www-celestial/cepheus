(* An ontology file in a database for the EL reasoner's benches (bench/eldb.ml, bench/elwrite.ml): loaded by
   Cepheus_rdf (RDF/XML, Turtle, ...) as facts, its OWL mapped (the load's last step and the mapping's rules), the
   reasoner's vocabulary declared; and the reasoner's facts as the lines of the giants' harness. *)

open Cepheus

let ok = function Ok x -> x | Error e -> failwith (message e)

(* the ontology of [file] in [db], the mapping's rules defined: its vocabularies *)
let load db file =
  let vo = ok (Cepheus_rdf.setup db) in
  let d = ok (Dl.setup db) in
  let syntax = match Cepheus_rdf.syntax_of_file file with Some s -> s | None -> Cepheus_rdf.Rdfxml in
  (match Cepheus_rdf.load db vo (Cepheus_rdf.options syntax) file with
   | Ok _ -> ()
   | Error (e, _) -> failwith (Cepheus_rdf.load_error_message e));
  ignore (ok (Cepheus_rdf.map_owl db vo));
  ignore (ok (define db (Cepheus_rdf.rules (view db) vo)));
  vo, d

(* the harness's lines: every subsumption, unsatisfiable class and type, by IRI, sorted *)
let lines v vo (d : Dl.t) =
  let name x = match Cepheus_rdf.iri v vo x with Cepheus_rdf.Iri s -> "<" ^ s ^ ">" | Blank b -> "_:" ^ b | Literal _ -> "?" in
  let l = ref [] in
  if Store.mem v d.owl.thing d.equivalent_class d.owl.nothing then [ "INCONSISTENT" ]
  else begin
    Store.iter_prop v d.sub_class_of (fun e w -> l := Printf.sprintf "SUB %s %s" (name e) (name w) :: !l);
    Store.iter_prop v d.equivalent_class (fun e w -> if w = d.owl.nothing then l := Printf.sprintf "UNSAT %s" (name e) :: !l);
    Store.iter_prop v d.type_ (fun e w -> l := Printf.sprintf "TYPE %s %s" (name e) (name w) :: !l);
    List.sort compare !l
  end
