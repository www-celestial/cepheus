(* Classify an ontology in OWL functional syntax with Cepheus's EL reasoner, alone (no database): the time of each
   phase, the conclusions, and the classification as sorted lines, the format the giants' harness writes:
   "SUB <A> <B>" for every entailed A ⊑ B between named classes (A satisfiable, A ≠ B, B not owl:Thing) and
   "UNSAT <A>". Usage: elclassify.exe FILE.ofn [THREADS] [OUT.tax] [realize] *)

open Cepheus

let () =
  let file = Sys.argv.(1) in
  let threads = if Array.length Sys.argv > 2 then int_of_string Sys.argv.(2) else 1 in
  let out = if Array.length Sys.argv > 3 then Some Sys.argv.(3) else None in
  let realize = Array.length Sys.argv > 4 && Sys.argv.(4) = "realize" in
  let t0 = Unix.gettimeofday () in
  let r = Ofn.read file in
  let t1 = Unix.gettimeofday () in
  let ix = El_index.build r.onto in
  let t2 = Unix.gettimeofday () in
  let s = El_sat.saturate ~threads ix in
  let t3 = Unix.gettimeofday () in
  let tax = El_tax.build s in
  let t4 = Unix.gettimeofday () in
  let rep = ix.report in
  let mem = (Gc.quick_stat ()).top_heap_words * (Sys.word_size / 8) in
  Printf.printf
    "{\"reasoner\":\"cepheus\",\"file\":%S,\"threads\":%d,\"load_ms\":%.1f,\"index_ms\":%.1f,\"saturate_ms\":%.1f,\"taxonomy_ms\":%.1f,\"classify_ms\":%.1f,\"classes\":%d,\"concepts\":%d,\"roles\":%d,\"conclusions\":%d,\"consistent\":%b,\"axioms\":%d,\"kept\":%d,\"skipped\":%d,\"approximated\":%d,\"nominals\":%b,\"top_heap_mb\":%d}\n%!"
    file threads ((t1 -. t0) *. 1000.) ((t2 -. t1) *. 1000.) ((t3 -. t2) *. 1000.) ((t4 -. t3) *. 1000.) ((t4 -. t1) *. 1000.)
    (Array.length ix.classes) ix.n ix.nr s.conclusions (not tax.inconsistent) rep.axioms rep.kept
    (List.fold_left (fun n (_, k) -> n + k) 0 rep.skipped) rep.approximated rep.nominals (mem / 1048576);
  List.iter (fun (name, k) -> Printf.eprintf "skipped %d: %s\n" k name) rep.skipped;
  match out with
  | None -> ()
  | Some path ->
    let name i = Hashtbl.find r.nm.ent_names i in
    let lines = ref [] in
    if tax.inconsistent then lines := [ "INCONSISTENT" ]
    else begin
      El_tax.iter_closure tax (fun a b -> lines := Printf.sprintf "SUB <%s> <%s>" (name a) (name b) :: !lines);
      El_tax.iter_unsat tax (fun a -> lines := Printf.sprintf "UNSAT <%s>" (name a) :: !lines);
      if realize then
        Array.iter
          (fun a -> List.iter (fun c -> lines := Printf.sprintf "TYPE <%s> <%s>" (name a) (name c) :: !lines) (El_tax.types tax a))
          r.onto.individuals
    end;
    let a = Array.of_list !lines in
    Array.sort compare a;
    let oc = open_out_bin path in
    let prev = ref "" in
    Array.iter (fun l -> if l <> !prev then (output_string oc l; output_char oc '\n'; prev := l)) a;
    close_out oc
