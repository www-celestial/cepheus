(* The EL reasoner's data, group by group: an ontology file loaded by Cepheus_rdf (bench/ontofile.ml), the reasoner
   defined, then WRITES groups of one new individual each, typed with a random class of the ontology and linked by a
   random object property of it to an earlier individual: each group's time (the write, its realisation in the
   group, the derived facts in the view), its median and percentiles; then the whole realisation of those
   individuals again (the rule undefined and defined: the ontology and every individual saturated at once).
   Usage: elwrite.exe FILE [WRITES (10000)] [SEED] *)

open Cepheus

let ok = Ontofile.ok
let pct a p = a.(min (Array.length a - 1) (int_of_float (p *. float (Array.length a))))

let () =
  let file = Sys.argv.(1) in
  let writes = if Array.length Sys.argv > 2 then int_of_string Sys.argv.(2) else 10_000 in
  let seed = if Array.length Sys.argv > 3 then int_of_string Sys.argv.(3) else 1 in
  let db = fork empty in
  let _, d = Ontofile.load db file in
  ignore (ok (define db [ Dl.el d ]));
  let v = view db in
  (* the classes classified (each has a direct parent), the object properties the restrictions name *)
  let cs = Hashtbl.create 1024 and ps = Hashtbl.create 64 in
  Store.iter_prop v d.direct_sub_class_of (fun c _ -> Hashtbl.replace cs c ());
  Store.iter_prop v d.owl.on_property (fun _ w -> Hashtbl.replace ps w ());
  let classes = Array.of_seq (Hashtbl.to_seq_keys cs) and props = Array.of_seq (Hashtbl.to_seq_keys ps) in
  Array.sort compare classes;
  Array.sort compare props;
  let rng = Random.State.make [| seed |] in
  let inds = Array.make writes 0 in
  let times = Array.make writes 0. in
  let types = ref 0 in
  for i = 0 to writes - 1 do
    let c = classes.(Random.State.int rng (Array.length classes)) in
    let ops =
      Add (-1, d.owl.type_, Link c)
      :: (if i > 0 && Array.length props > 0 && Random.State.int rng 2 = 0 then [ Add (-1, props.(Random.State.int rng (Array.length props)), Link inds.(Random.State.int rng i)) ] else [])
    in
    let t0 = Unix.gettimeofday () in
    let rc = ok (write db ops) in
    times.(i) <- Unix.gettimeofday () -. t0;
    inds.(i) <- thing rc (-1);
    types := !types + List.length (values (view db) inds.(i) d.type_)
  done;
  let sorted = Array.copy times in
  Array.sort compare sorted;
  let us x = x *. 1e6 in
  let t0 = Unix.gettimeofday () in
  ignore (ok (undefine db [ "dl/el" ]));
  let t1 = Unix.gettimeofday () in
  ignore (ok (define db [ Dl.el d ]));
  let t2 = Unix.gettimeofday () in
  let n = ref 0 in
  Store.iter_prop (view db) d.type_ (fun _ _ -> incr n);
  Printf.printf
    "{\"file\":%S,\"writes\":%d,\"classes\":%d,\"properties\":%d,\"median_us\":%.1f,\"p90_us\":%.1f,\"p99_us\":%.1f,\"max_us\":%.1f,\"mean_types\":%.1f,\"undefine_ms\":%.1f,\"realise_all_ms\":%.1f,\"type_facts\":%d}\n%!"
    file writes (Array.length classes) (Array.length props) (us (pct sorted 0.5)) (us (pct sorted 0.9)) (us (pct sorted 0.99)) (us sorted.(writes - 1))
    (float !types /. float writes) ((t1 -. t0) *. 1000.) ((t2 -. t1) *. 1000.) !n
