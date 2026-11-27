(* The EL reasoner in a database: an ontology in OWL functional syntax loaded as facts of the owl/ vocabulary
   (bench/elload.ml), then the reasoner's rule defined: the time of the load and of the classification (the group
   that defines the rule: reading the ontology from the view, the saturation, the derived facts put into the view),
   the facts given, and the lines of the giants' harness. Usage: eldb.exe FILE.ofn [OUT.tax] [DIR (on disk)] *)

open Cepheus

let () =
  let file = Sys.argv.(1) in
  let out = if Array.length Sys.argv > 2 && Sys.argv.(2) <> "-" then Some Sys.argv.(2) else None in
  let dir = if Array.length Sys.argv > 3 then Some Sys.argv.(3) else None in
  let t0 = Unix.gettimeofday () in
  let r = Ofn.read file in
  let t1 = Unix.gettimeofday () in
  let db = match dir with Some d -> Elload.ok (open_ d) | None -> fork empty in
  let t = Elload.load db r in
  let t2 = Unix.gettimeofday () in
  let facts0 = Store.facts (view db) in
  Reason.el_seconds := 0.;
  ignore (Elload.ok (define db [ Dl.el t.d ]));
  let t3 = Unix.gettimeofday () in
  let v = view db in
  let n p = let k = ref 0 in Store.iter_prop v p (fun _ _ -> incr k); !k in
  Printf.printf
    "{\"file\":%S,\"disk\":%b,\"parse_ms\":%.1f,\"load_ms\":%.1f,\"facts\":%d,\"define_ms\":%.1f,\"reasoner_ms\":%.1f,\"subclassof\":%d,\"direct\":%d,\"equivalent\":%d,\"types\":%d,\"top_heap_mb\":%d}\n%!"
    file (dir <> None) ((t1 -. t0) *. 1000.) ((t2 -. t1) *. 1000.) facts0 ((t3 -. t2) *. 1000.) (!Reason.el_seconds *. 1000.)
    (n t.d.sub_class_of) (n t.d.direct_sub_class_of) (n t.d.equivalent_class) (n t.d.type_)
    ((Gc.quick_stat ()).top_heap_words * 8 / 1048576);
  (match out with
   | Some path ->
     let oc = open_out_bin path in
     List.iter (fun l -> output_string oc l; output_char oc '\n') (Elload.lines t v);
     close_out oc
   | None -> ());
  if dir <> None then close db
