(* cepheus sparql: a SPARQL 1.1 query or update on a database's directory, opened in this process (as cepheus load
   opens one: a database a server holds is busy; a server answers SPARQL over HTTP, its [sparql] section).

     cepheus sparql DIR QUERY [--format json|xml|csv|tsv|nt|ttl|nq|trig|jsonld] [--timeout S] [--base IRI]
     cepheus sparql DIR --file F ...
     cepheus sparql DIR --update UPDATE [--why TEXT]
     cepheus sparql DIR QUERY --at-group N           the database as it was after group N (time travel)
     cepheus sparql DIR QUERY --explain              the algebra and each Cepheus question asked, with its rows *)

open Cepheus

let die fmt = Printf.ksprintf (fun m -> prerr_endline ("cepheus: " ^ m); exit 2) fmt

let help =
  "usage: cepheus sparql DIR QUERY [--format F] [--timeout S] [--base IRI]\n\
  \       cepheus sparql DIR --file FILE [options]\n\
  \       cepheus sparql DIR --update UPDATE|--update-file FILE [--why TEXT]\n\
  \       cepheus sparql DIR QUERY --at-group N | --explain\n\n\
   Answers a SPARQL 1.1 query over the database of DIR at its newest group (the facts written and those the rules\n\
   derived): SELECT and ASK as JSON (the default), xml, csv or tsv; CONSTRUCT and DESCRIBE as N-Triples (the\n\
   default), ttl, nq, trig, xml or jsonld. --timeout S stops it after S seconds (exit 1). An update is one group of\n\
   the database, all or nothing (--why says why, in the journal). LOAD reads no file and no URL here. --at-group N\n\
   asks the database as it was right after its group N: the journal read from its start and its groups up to N\n\
   replayed in memory (its time grows with the journal; the files are not changed). --explain writes to the standard\n\
   error the query's algebra and each Cepheus question its basic graph patterns asked, with its rows and the time.\n\n\
   Exit status: 0 answered or written; 1 the query or update has an error, or passed its time; 2 refused.\n"

let main args =
  let dir = ref None and query = ref None and file = ref None and update = ref None and update_file = ref None in
  let format = ref None and timeout = ref None and base = ref "" and why = ref "sparql update" and at = ref None and explain = ref false in
  let rec parse = function
    | [] -> ()
    | ("-h" | "--help") :: _ -> print_string help; exit 0
    | "--format" :: f :: r -> format := Some f; parse r
    | "--timeout" :: s :: r -> (match float_of_string_opt s with Some t when t > 0. -> timeout := Some t | _ -> die "--timeout takes seconds"); parse r
    | "--base" :: b :: r -> base := b; parse r
    | "--file" :: f :: r -> file := Some f; parse r
    | "--update" :: u :: r -> update := Some u; parse r
    | "--update-file" :: f :: r -> update_file := Some f; parse r
    | "--why" :: w :: r -> why := w; parse r
    | "--explain" :: r -> explain := true; parse r
    | "--at-group" :: n :: r -> (match int_of_string_opt n with Some g when g >= 0 -> at := Some g | _ -> die "--at-group takes a group's number"); parse r
    | x :: _ when String.length x > 1 && x.[0] = '-' -> die "%s: no such option (cepheus sparql --help)" x
    | x :: r -> if !dir = None then dir := Some x else if !query = None then query := Some x else die "%s: one query at a time" x; parse r
  in
  parse args;
  let dir = match !dir with Some d -> d | None -> prerr_string help; exit 2 in
  let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error m -> die "%s" m in
  let db = match open_ dir with Ok db -> db | Error e -> die "%s: %s" dir (message e) in
  let out s = print_string s in
  let status =
    match !update, !update_file with
    | Some _, _ | _, Some _ -> (
      let text = match !update with Some u -> u | None -> read (Option.get !update_file) in
      let opts = { Cepheus_sparql.Sparql_update.default_options with base = !base; timeout = !timeout; why = !why } in
      match Cepheus_sparql.Sparql_update.run ~opts (Cepheus_rdf.backend db) text with
      | Ok s ->
        (match s.group with
         | Some g -> Printf.eprintf "cepheus: group %d: %d triples added, %d removed\n" g s.added s.removed
         | None -> prerr_endline "cepheus: nothing changed");
        0
      | Error e -> prerr_endline ("cepheus: " ^ Cepheus_sparql.Sparql_update.error_message e); 1)
    | None, None -> (
      let text = match !query, !file with Some q, _ -> q | None, Some f -> read f | None, None -> prerr_string help; exit 2 in
      let opts = { Cepheus_sparql.Sparql_query.default_options with base = !base; timeout = !timeout } in
      let v =
        match !at with
        | None -> view db
        | Some n ->
          if n > group (view db) then die "--at-group %d: the database is at group %d" n (group (view db));
          (* the journal from its start, its groups up to n replayed (Resolve.replay, as a replica applies them) *)
          let id = try Engine.read_meta Disk.read_only dir with Journal.Damaged m | Disk.Io m -> die "%s: %s" dir m in
          let v = ref empty in
          (try Journal.read_after Disk.read_only (Filename.concat dir "journal") id 0 (fun g -> if g.Group.n <= n then v := Resolve.replay !v g)
           with Journal.Damaged m -> die "%s: %s (cepheus verify names every damage)" dir m);
          !v
      in
      if !explain then begin
        (match Cepheus_sparql.Sparql_parse.query ~base:!base text with
         | q -> (match Cepheus_sparql.Sparql_alg.query q with a, _ -> prerr_string (Cepheus_sparql.Sparql_ast.show_alg a) | exception Cepheus_sparql.Sparql_alg.Bad _ -> ())
         | exception Cepheus_sparql.Sparql_parse.Syntax _ -> ());
        Cepheus_sparql.Sparql_data.explain := Some prerr_endline
      end;
      let t0 = Unix.gettimeofday () in
      let r = Cepheus_sparql.answer ~opts ?format:!format v text out in
      if !explain then Printf.eprintf "answered in %.3f ms\n" ((Unix.gettimeofday () -. t0) *. 1000.);
      match r with
      | Ok () -> 0
      | Error m -> prerr_endline ("cepheus: " ^ m); 1)
  in
  close db;
  exit status

(* the command's place for cepheus sparql, filled as this plugin loads *)
let () = Cepheus_server.Sparql_hook.command := Some main
