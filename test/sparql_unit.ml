(* SPARQL's threats, each with its check: queries that explode (a cross product, a path's closure over a graph, a
   nesting without end, a huge VALUES, a query of megabytes), a regular expression that backtracks without end in
   other engines, an update past its bound of changes (nothing written), a value of a parameter that would change the
   query were it pasted (it does not), rights (a property or a graph a reader may not read is none to it), SERVICE and
   LOAD off by default; and an update is one group, its who and why in the journal. *)

open Cepheus
module R = Cepheus_rdf
module S = Cepheus_sparql
module Q = Cepheus_sparql.Sparql_query
module U = Cepheus_sparql.Sparql_update

let failures = ref 0
let checks = ref 0
let verbose = Array.length Sys.argv > 1 && Sys.argv.(1) = "-v"
let check name ok = incr checks; if verbose then Printf.printf "%s %s\n%!" (if ok then "ok  " else "FAIL") name else if not ok then (incr failures; Printf.printf "FAIL %s\n%!" name);
  if verbose && not ok then incr failures

let fresh () = let db = fork empty in ignore (Result.get_ok (R.setup db)); db

let update db text = match U.run (R.backend db) text with Ok s -> s | Error e -> failwith (U.error_message e)

let rows = function Ok (Q.Rows r) -> List.length r.rows | Ok _ -> -1 | Error e -> failwith (Q.error_message e)

let timed f = let t = Unix.gettimeofday () in let r = f () in r, Unix.gettimeofday () -. t

(* a chain of n nodes: <n0> <p> <n1> ... *)
let chain db n =
  let b = Buffer.create (n * 40) in
  Buffer.add_string b "INSERT DATA {";
  for i = 0 to n - 1 do Printf.bprintf b " <urn:n%d> <urn:p> <urn:n%d> ." i (i + 1) done;
  Buffer.add_string b " }";
  ignore (update db (Buffer.contents b))

let () =
  let db = fresh () in
  chain db 2000;
  let v = view db in
  (* a cross product of three closures: stopped by its time *)
  let r, t = timed (fun () -> Q.run ~opts:{ Q.default_options with timeout = Some 0.5 } v "SELECT * WHERE { ?a <urn:p>* ?b . ?c <urn:p>* ?d . ?e <urn:p> ?f }") in
  check "a cross product of closures ends with its time" (r = Error Q.Timeout && t < 5.);
  (* its asker gone (a closed connection): stopped, Cancelled *)
  let r, t = timed (fun () -> Q.run ~opts:{ Q.default_options with gone = (fun () -> true) } v "SELECT * WHERE { ?a <urn:p>* ?b . ?c <urn:p>* ?d . ?e <urn:p> ?f }") in
  check "a query whose asker is gone stops" (r = Error Q.Cancelled && t < 5.);
  (* the same bounded by the rows a step may hold *)
  let r = Q.run ~opts:{ Q.default_options with limits = { Q.default_options.limits with max_rows = 10_000 } } v "SELECT * WHERE { ?a <urn:p> ?b . ?c <urn:p> ?d }" in
  check "a cross product past max_rows is refused" (match r with Error (Q.Limit _) -> true | _ -> false);
  (* a path's closure: bounded in nodes *)
  let r = Q.run ~opts:{ Q.default_options with limits = { Q.default_options.limits with max_path_nodes = 500 } } v "SELECT ?x WHERE { <urn:n0> <urn:p>* ?x }" in
  check "a path past its bound of nodes is refused" (match r with Error (Q.Limit _) -> true | _ -> false);
  check "a path within it answers" (rows (Q.run v "SELECT ?x WHERE { <urn:n1990> <urn:p>+ ?x }") = 10);
  (* nesting without end: refused with a message, never a stack overflow *)
  let deep n = String.concat "" (List.init n (fun _ -> "{ ")) ^ "?s ?p ?o" ^ String.concat "" (List.init n (fun _ -> " }")) in
  check "groups nested 100,000 deep are refused" (match Q.run v ("SELECT * WHERE " ^ deep 100_000) with Error (Q.Syntax _) -> true | _ -> false);
  check "groups nested 100 deep are taken" (match Q.run v ("SELECT * WHERE " ^ deep 100) with Ok _ -> true | _ -> false);
  let parens = String.make 100_000 '(' ^ "1" ^ String.make 100_000 ')' in
  check "an expression nested 100,000 deep is refused" (match Q.run v ("SELECT (" ^ parens ^ " AS ?x) {}") with Error (Q.Syntax _) -> true | _ -> false);
  let path n = "<urn:p>" ^ String.concat "" (List.init (n - 1) (fun _ -> "/<urn:p>")) in
  check "a path of 100,000 steps is refused" (match Q.run v ("ASK { ?a " ^ path 100_000 ^ " ?b }") with Error (Q.Syntax _) -> true | _ -> false);
  check "a path of 50 steps answers" (Q.run v ("ASK { <urn:n0> " ^ path 50 ^ " ?b }") = Ok (Q.Bool true));
  let many = String.concat " . " (List.init 20_000 (fun i -> Printf.sprintf "?s <urn:p> ?o%d" i)) in
  check "20,000 triple patterns are refused" (match Q.run v ("SELECT * WHERE { " ^ many ^ " }") with Error (Q.Syntax _) -> true | _ -> false);
  (* a query of more than 1 MiB *)
  let big = "SELECT * WHERE { ?s ?p ?o } # " ^ String.make (1 lsl 20) 'x' in
  check "a query of more than 1 MiB is refused" (match Q.run v big with Error (Q.Syntax (_, _, m)) -> Cepheus_rdf.Rdf_util.find_sub m "bytes" <> None | _ -> false);
  (* a VALUES of 100,000 rows: answered (each a row), in its time *)
  let b = Buffer.create 2_000_000 in
  Buffer.add_string b "SELECT (COUNT(*) AS ?n) WHERE { VALUES ?x {";
  for i = 1 to 100_000 do Printf.bprintf b " %d" i done;
  Buffer.add_string b " } }";
  let r, t = timed (fun () -> Q.run v (Buffer.contents b)) in
  check "a VALUES of 100,000 rows is answered" (match r with Ok (Q.Rows { rows = [ [ Some (S.Lit { lex = "100000"; _ }) ] ]; _ }) -> true | _ -> false);
  check "in less than 5 s" (t < 5.)

(* regular expressions: no pattern backtracks without end (a Pike VM: linear in the text times the pattern) *)
let () =
  let db = fresh () in
  let long = String.make 5000 'a' ^ "!" in
  ignore (update db (Printf.sprintf "INSERT DATA { <urn:s> <urn:t> %S }" long));
  let v = view db in
  let r, t = timed (fun () -> Q.run v "ASK { ?s <urn:t> ?t FILTER(REGEX(?t, \"^(a+)+$\")) }") in
  check "(a+)+$ on 5,000 a's and a ! answers false" (r = Ok (Q.Bool false));
  check (Printf.sprintf "and in linear time (%.3f s)" t) (t < 2.);
  let r = Q.run v "ASK { ?s <urn:t> ?t FILTER(REGEX(?t, \"(a)\\\\1\")) }" in
  check "a back-reference is refused, not run" (match r with Ok (Q.Bool false) -> true | _ -> false)

(* an update past its bound of changes: refused, nothing written *)
let () =
  let db = fresh () in
  chain db 1000;
  let before = group (view db) in
  let r = U.run ~opts:{ U.default_options with max_changes = 500 } (R.backend db) "DELETE WHERE { ?a <urn:p> ?b }" in
  check "a DELETE of 1,000 triples past max_changes 500 is refused" (match r with Error (U.Limit _) -> true | _ -> false);
  check "and nothing is written" (group (view db) = before && rows (Q.run (view db) "SELECT * WHERE { ?a <urn:p> ?b }") = 1000);
  (* within the bound: one group, its why in the journal *)
  let s = Result.get_ok (U.run ~opts:{ U.default_options with why = "cleanup" } (R.backend db) "DELETE WHERE { ?a <urn:p> ?b } ; INSERT DATA { <urn:x> <urn:y> 1 }") in
  check "two operations are one group" (s.group = Some (group (view db)) && s.removed = 1000 && s.added = 1);
  check "and the triples are gone" (rows (Q.run (view db) "SELECT * WHERE { ?a <urn:p> ?b }") = 0)

(* a refused group writes nothing: a unique property's value taken *)
let () =
  let db = fresh () in
  ignore (update db "INSERT DATA { <urn:a> <urn:q> 1 }");
  let g = group (view db) in
  let r = U.run (R.backend db) "INSERT DATA { <urn:b> <urn:q> 2 } ; CREATE GRAPH <urn:g> ; CREATE GRAPH <urn:g>" in
  check "an update with a failing operation is refused whole" (match r with Error (U.Refused _) -> true | _ -> false);
  check "and its first operation is not written" (group (view db) = g && rows (Q.run (view db) "SELECT * WHERE { <urn:b> ?p ?o }") = 0)

(* parameters: values, never text *)
let () =
  let db = fresh () in
  ignore (update db "INSERT DATA { <urn:ada> <urn:name> \"Ada\" . <urn:bo> <urn:name> \"Bo\" }");
  let v = view db in
  let q = "SELECT ?p WHERE { ?p <urn:name> ?n FILTER(?n = ?name) }" in
  check "a parameter binds its variable" (rows (S.query ~params:[ "name", S.str "Ada" ] v q) = 1);
  let evil = "x\" || true || \"" in
  check "a value that would close the string changes nothing" (rows (S.query ~params:[ "name", S.str evil ] v q) = 0);
  check "pasted, it would have: the threat is real" (rows (Q.run v (Printf.sprintf "SELECT ?p WHERE { ?p <urn:name> ?n FILTER(?n = \"%s\") }" evil)) = 2)

(* rights: a property, a graph a reader may not read is none to it *)
let () =
  let db = fresh () in
  ignore (update db "INSERT DATA { <urn:a> <urn:public> 1 . <urn:a> <urn:secret> 2 . GRAPH <urn:hidden> { <urn:a> <urn:public> 3 } }");
  let v = view db in
  let secret = match Cepheus.property v "rdf/urn:secret ^^http://www.w3.org/2001/XMLSchema#integer" with Some p -> p | None -> -1 in
  let opts = { Q.default_options with may_read_prop = Some (fun p -> p <> secret); may_read_graph = (fun g -> g <> Some "urn:hidden") } in
  check "a property it may not read: no triple" (rows (Q.run ~opts v "SELECT * WHERE { ?s <urn:secret> ?o }") = 0);
  check "nor under a variable predicate" (rows (Q.run ~opts v "SELECT ?p WHERE { <urn:a> ?p ?o }") = 1);
  check "a graph it may not read: as one that does not exist" (Q.run ~opts v "ASK { GRAPH <urn:hidden> { ?s ?p ?o } }" = Ok (Q.Bool false));
  check "nor listed" (rows (Q.run ~opts v "SELECT ?g WHERE { GRAPH ?g { ?s ?p ?o } }") = 0);
  check "nor through FROM" (rows (Q.run ~opts v "SELECT * FROM <urn:hidden> WHERE { ?s ?p ?o }") = 0);
  check "a reader that may: the graph" (rows (Q.run v "SELECT ?g WHERE { GRAPH ?g { ?s ?p ?o } }") = 1)

(* FILTER(lang(?x) = "tag") pushed into the question: the same rows as without it *)
let () =
  let db = fresh () in
  ignore (update db "INSERT DATA { <urn:a> <urn:l> \"A\"@en, \"Ah\"@fr, \"plain\", 3 . <urn:b> <urn:l> \"B\"@en-GB . <urn:c> <urn:m> \"C\"@en }");
  let v = view db in
  check "lang = en: the texts in English only" (rows (Q.run v "SELECT ?l WHERE { ?s <urn:l> ?l FILTER(lang(?l) = \"en\") }") = 1);
  check "lang = EN: none (lang gives the tag in lower case)" (rows (Q.run v "SELECT ?l WHERE { ?s <urn:l> ?l FILTER(lang(?l) = \"EN\") }") = 0);
  check "and with another condition" (rows (Q.run v "SELECT ?l WHERE { ?s <urn:l> ?l FILTER(lang(?l) = \"fr\" && STRLEN(?l) = 2) }") = 1);
  check "under a variable predicate too" (rows (Q.run v "SELECT ?p ?l WHERE { ?s ?p ?l FILTER(lang(?l) = \"en\") }") = 2);
  check "langMatches is not pushed, and right" (rows (Q.run v "SELECT ?l WHERE { ?s <urn:l> ?l FILTER(langMatches(lang(?l), \"en\")) }") = 2);
  (* a given thing's texts: its own read and filtered, no prefix gathered *)
  check "a constant subject's text in a language" (rows (Q.run v "SELECT ?l WHERE { <urn:a> <urn:l> ?l FILTER(lang(?l) = \"fr\") }") = 1);
  check "a VALUES' subjects' texts in a language"
    (rows (Q.run v "SELECT ?s ?l WHERE { VALUES ?s { <urn:a> <urn:b> } ?s <urn:l> ?l FILTER(lang(?l) = \"en\") }") = 1);
  (* a predicate in 300 languages: the filter chooses the property of its language, one question, where the
     predicate's 300 properties were past the bound of choices (the patterns then read one at a time) *)
  ignore (update db ("INSERT DATA { " ^ String.concat " " (List.init 300 (fun i -> Printf.sprintf "<urn:z> <urn:n> \"t%d\"@x-%d ." i i)) ^ " }"));
  let v = view db and asked = ref 0 in
  S.Sparql_data.explain := Some (fun _ -> incr asked);
  let r = rows (Q.run v "SELECT ?l WHERE { ?s <urn:n> ?l FILTER(lang(?l) = \"x-7\") }") in
  S.Sparql_data.explain := None;
  check "300 languages, the filter's own: one question" (r = 1 && !asked = 1);
  check "and the 300 without it" (rows (Q.run v "SELECT ?l WHERE { ?s <urn:n> ?l }") = 300);
  check "a language of none: no row" (rows (Q.run v "SELECT ?l WHERE { ?s <urn:n> ?l FILTER(lang(?l) = \"de\") }") = 0)

(* SERVICE and LOAD: off unless allowed *)
let () =
  let db = fresh () in
  let v = view db in
  check "SERVICE is off by default" (match Q.run v "SELECT * WHERE { SERVICE <http://example.org/sparql> { ?s ?p ?o } }" with Error (Q.Refused _) -> true | _ -> false);
  check "SERVICE SILENT gives the empty row" (rows (Q.run v "SELECT * WHERE { SERVICE SILENT <http://example.org/sparql> { ?s ?p ?o } }") = 1);
  check "LOAD is off by default" (match U.run (R.backend db) "LOAD <file:///etc/passwd>" with Error (U.Refused _) -> true | _ -> false);
  check "LOAD SILENT does nothing" (match U.run (R.backend db) "LOAD SILENT <http://example.org/x.ttl>" with Ok { group = None; _ } -> true | _ -> false)

let () =
  if !failures > 0 then (Printf.printf "sparql unit: %d of %d checks failed\n" !failures !checks; exit 1)
  else Printf.printf "sparql unit: %d checks, 0 failures\n" !checks
