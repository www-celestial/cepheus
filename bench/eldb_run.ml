(* The EL reasoner in a database: an ontology file (RDF/XML, Turtle, ...) loaded by Cepheus_rdf as facts, its OWL
   mapped (the last step of the load, and the mapping's rules), then the reasoner's rule defined: the time of the load
   and of the classification (the group that defines the rule: the ontology read from the view, the saturation, the
   derived facts put into the view), the facts given, and the lines of the giants' harness (SUB, UNSAT, TYPE, by IRI).
   Usage: eldb.exe FILE [OUT.tax|-] [DIR (on disk)]. eldb.exe reasons through the plugin (lib/cepheus/cepheus_dl.cmxs,
   loaded by the group that defines the rule, as in the server); eldb_linked.exe, the same with the reasoner linked in
   (bench/eldb_linked.ml): the two measure what the plugin costs the reasoner's own work. *)

open Cepheus

let ok = Ontofile.ok

let run () =
  let file = Sys.argv.(1) in
  let out = if Array.length Sys.argv > 2 && Sys.argv.(2) <> "-" then Some Sys.argv.(2) else None in
  let dir = if Array.length Sys.argv > 3 then Some Sys.argv.(3) else None in
  let db = match dir with Some d -> ok (open_ d) | None -> fork empty in
  let t0 = Unix.gettimeofday () in
  let vo, d = Ontofile.load db file in
  let t1 = Unix.gettimeofday () in
  let facts0 = Store.facts (view db) in
  Reason.el_seconds := 0.;
  ignore (ok (define db [ Dl.el d ]));
  let t2 = Unix.gettimeofday () in
  let v = view db in
  let n p = let k = ref 0 in Store.iter_prop v p (fun _ _ -> incr k); !k in
  Printf.printf
    "{\"file\":%S,\"disk\":%b,\"load_ms\":%.1f,\"facts\":%d,\"define_ms\":%.1f,\"reasoner_ms\":%.1f,\"subclassof\":%d,\"direct\":%d,\"equivalent\":%d,\"types\":%d,\"top_heap_mb\":%d}\n%!"
    file (dir <> None) ((t1 -. t0) *. 1000.) facts0 ((t2 -. t1) *. 1000.) (!Reason.el_seconds *. 1000.)
    (n d.sub_class_of) (n d.direct_sub_class_of) (n d.equivalent_class) (n d.type_)
    ((Gc.quick_stat ()).top_heap_words * 8 / 1048576);
  (match out with
   | Some path ->
     let oc = open_out_bin path in
     List.iter (fun l -> output_string oc l; output_char oc '\n') (Ontofile.lines v vo d);
     close_out oc
   | None -> ());
  if dir <> None then close db
