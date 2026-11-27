(* The EL reasoner's data, group by group: an ontology in OWL functional syntax loaded as facts (bench/elload.ml), the
   reasoner defined, then WRITES groups of one new individual each, typed with a random class of the ontology and
   linked by a random property of it to an earlier individual: each group's time (the write, its realisation in the
   group, the derived facts in the view), its median and percentiles; then the whole realisation of those
   individuals again (the rule undefined and defined: the ontology and every individual saturated at once).
   Usage: elwrite.exe FILE.ofn [WRITES (10000)] [SEED] *)

open Cepheus

let pct a p = a.(min (Array.length a - 1) (int_of_float (p *. float (Array.length a))))

let () =
  let file = Sys.argv.(1) in
  let writes = if Array.length Sys.argv > 2 then int_of_string Sys.argv.(2) else 10_000 in
  let seed = if Array.length Sys.argv > 3 then int_of_string Sys.argv.(3) else 1 in
  let r = Ofn.read file in
  let db = fork empty in
  let t = Elload.load db r in
  ignore (Elload.ok (define db [ Dl.el t.d ]));
  let rng = Random.State.make [| seed |] in
  let classes = Array.of_list (List.filter_map (fun c -> Hashtbl.find_opt t.ent c) (Array.to_list r.onto.classes)) in
  let props = Array.of_seq (Hashtbl.to_seq_values t.props) in
  let inds = Array.make writes 0 in
  let times = Array.make writes 0. in
  let types = ref 0 in
  for i = 0 to writes - 1 do
    let c = classes.(Random.State.int rng (Array.length classes)) in
    let ops =
      Add (-1, t.d.owl.type_, Link c)
      :: (if i > 0 && Array.length props > 0 && Random.State.int rng 2 = 0 then [ Add (-1, props.(Random.State.int rng (Array.length props)), Link inds.(Random.State.int rng i)) ] else [])
    in
    let t0 = Unix.gettimeofday () in
    let rc = Elload.ok (write db ops) in
    times.(i) <- Unix.gettimeofday () -. t0;
    inds.(i) <- thing rc (-1);
    types := !types + List.length (values (view db) inds.(i) t.d.type_)
  done;
  let sorted = Array.copy times in
  Array.sort compare sorted;
  let us x = x *. 1e6 in
  let t0 = Unix.gettimeofday () in
  ignore (Elload.ok (undefine db [ "dl/el" ]));
  let t1 = Unix.gettimeofday () in
  ignore (Elload.ok (define db [ Dl.el t.d ]));
  let t2 = Unix.gettimeofday () in
  let n = ref 0 in
  Store.iter_prop (view db) t.d.type_ (fun _ _ -> incr n);
  Printf.printf
    "{\"file\":%S,\"writes\":%d,\"median_us\":%.1f,\"p90_us\":%.1f,\"p99_us\":%.1f,\"max_us\":%.1f,\"mean_types\":%.1f,\"undefine_ms\":%.1f,\"realise_all_ms\":%.1f,\"type_facts\":%d}\n%!"
    file writes (us (pct sorted 0.5)) (us (pct sorted 0.9)) (us (pct sorted 0.99)) (us sorted.(writes - 1))
    (float !types /. float writes) ((t1 -. t0) *. 1000.) ((t2 -. t1) *. 1000.) !n
