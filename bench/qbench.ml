(* SPARQL queries timed in one process on a database's directory: each query file N rounds (the first not counted:
   it warms the page cache as a server's first query would), its answer read whole (rows decoded and named); a line a
   query: its name, its rows, its median and fastest time in milliseconds; an update (a .ru file) once, durable, its
   triples changed. bench/sparql.sh runs it beside the giants.
     qbench.exe DIR ROUNDS QUERY.rq... *)

let () =
  let dir = Sys.argv.(1) and rounds = int_of_string Sys.argv.(2) in
  let files = Array.to_list (Array.sub Sys.argv 3 (Array.length Sys.argv - 3)) in
  let db = match Cepheus.open_ dir with Ok db -> db | Error e -> prerr_endline (Cepheus.message e); exit 2 in
  List.iter
    (fun f ->
      let text = In_channel.with_open_bin f In_channel.input_all in
      if Filename.check_suffix f ".ru" then begin
        (* an update: once (a second time would change nothing), durable as any group *)
        let t = Unix.gettimeofday () in
        let n =
          match Cepheus_sparql.update (Cepheus_rdf.backend db) text with
          | Ok s -> s.added + s.removed
          | Error e -> prerr_endline (f ^ ": " ^ Cepheus_sparql.Sparql_update.error_message e); -1
        in
        Printf.printf "%s rows %d median %.3f ms min %.3f ms n=1\n%!" (Filename.basename f) n ((Unix.gettimeofday () -. t) *. 1000.) ((Unix.gettimeofday () -. t) *. 1000.)
      end
      else
      let v = Cepheus.view db in
      let run () =
        let t = Unix.gettimeofday () in
        let n =
          match Cepheus_sparql.query v text with
          | Ok (Rows r) -> List.length r.rows
          | Ok (Bool _) -> 1
          | Ok (Graph g) -> List.length g
          | Error e -> prerr_endline (f ^ ": " ^ Cepheus_sparql.Sparql_query.error_message e); -1
        in
        n, (Unix.gettimeofday () -. t) *. 1000.
      in
      let n, _ = run () in
      let times = List.sort compare (List.init rounds (fun _ -> snd (run ()))) in
      Printf.printf "%s rows %d median %.3f ms min %.3f ms n=%d\n%!" (Filename.basename f) n (List.nth times (rounds / 2)) (List.hd times) rounds)
    files;
  Cepheus.close db
