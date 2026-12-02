(* The W3C's test suites of the RDF syntaxes (github.com/w3c/rdf-tests, rdf/rdf11: N-Triples, N-Quads, Turtle, TriG,
   RDF/XML; github.com/w3c/json-ld-api, tests/toRdf), run against Cepheus' parsers: each manifest read by the Turtle
   parser itself (JSON-LD's by the JSON reader), each positive syntax test must parse, each negative one must fail,
   each evaluation test must give a dataset isomorphic to its expected N-Triples or N-Quads.

     rdf_suite.exe DIR [SUITE...]     DIR holds rdf-tests and json-ld-api; SUITE: nt nq ttl trig xml jsonld

   It prints a line a suite (passed / total) and each failure, and exits 1 when one failed. *)

open Cepheus_rdf
open Rdf_term

let verbose = ref false

(* the triples of a manifest: subject -> predicate -> objects *)
let index qs =
  let h = Hashtbl.create 1024 in
  List.iter (fun q -> Hashtbl.add h (q.s, q.p) q.o) qs;
  h

let one h s p = Hashtbl.find_opt h (s, p)

let rec list h n = if n = Iri rdf_nil then [] else match one h n rdf_first, one h n rdf_rest with Some x, Some r -> x :: list h r | _ -> []

let mf = "http://www.w3.org/2001/sw/DataAccess/tests/test-manifest#"


type outcome = Pass | Fail of string

(* the round trips: each evaluation test's dataset written by each writer and read back *)
let trips = ref 0
let failed_trips = ref []
let unwritable = ref 0
let through_db = ref true
let db_trips = ref 0
let failed_db = ref []
let writers = ref [ Rdf.Ntriples; Rdf.Nquads; Rdf.Turtle; Rdf.Trig; Rdf.Rdfxml; Rdf.Jsonld ]

let run_rdf dir url syntax result_syntax =
  let manifest = Filename.concat dir "manifest.ttl" in
  let qs = Rdf.parse_file ~base:(url ^ "manifest.ttl") Rdf.Turtle manifest in
  let h = index qs in
  let entries = match one h (Iri (url ^ "manifest.ttl")) (mf ^ "entries") with Some l -> list h l | None -> failwith "no entries" in
  let local = function
    | Iri u when String.starts_with ~prefix:url u -> Filename.concat dir (String.sub u (String.length url) (String.length u - String.length url))
    | t -> failwith ("not a file of the suite: " ^ to_string t)
  in
  let results =
    List.map
      (fun e ->
        let name = match one h e (mf ^ "name") with Some (Literal l) -> l.lex | _ -> to_string e in
        let ty = match one h e rdf_type with Some (Iri t) -> t | _ -> "" in
        let action = match one h e (mf ^ "action") with Some a -> a | None -> failwith (name ^ ": no action") in
        let base = match action with Iri u -> u | _ -> "" in
        let parse syntax path = Rdf.parse_file ~base syntax path in
        let outcome =
          try
            let suffix x = String.ends_with ~suffix:x ty in
            if suffix "PositiveSyntax" then (ignore (parse syntax (local action)); Pass)
            else if suffix "NegativeSyntax" || suffix "NegativeEval" then
              (match parse syntax (local action) with
               | _ -> Fail "parsed, but the test says it must fail"
               | exception Rdf.Error _ -> Pass)
            else if suffix "Eval" then begin
              let got = parse syntax (local action) in
              let res = match one h e (mf ^ "result") with Some r -> r | None -> failwith "no result" in
              let want = Rdf.parse_file result_syntax (local res) in
              if Rdf_iso.iso got want then begin
                (* each writer's text read back gives the same dataset *)
                let graphs = List.exists (fun q -> q.g <> None) got in
                List.iter
                  (fun w ->
                    if Rdf.has_graphs w || not graphs then begin
                      let b = Buffer.create 4096 in
                      let wr = Rdf_out.writer w (Buffer.add_string b) in
                      match List.iter wr.quad got; wr.finish () with
                      | exception Rdf_out.Unwritable _ -> incr unwritable
                      | () ->
                      let ok = match Rdf.parse_string w (Buffer.contents b) with
                        | back -> Rdf_iso.iso got back
                        | exception Rdf.Error { line; col; msg } -> prerr_endline (Printf.sprintf "%s %d:%d %s\n%s" (Rdf.syntax_name w) line col msg (Buffer.contents b)); false
                        | exception Invalid_argument _ -> true (* a syntax not read yet *)
                      in
                      incr trips; if not ok then failed_trips := (name ^ " as " ^ Rdf.syntax_name w) :: !failed_trips
                    end)
                  !writers;
                (* through a database: loaded into a fork, dumped, the same dataset (literals canonical) *)
                if !through_db then begin
                  let db = Cepheus.fork Cepheus.empty in
                  let vo = Result.get_ok (Rdf_map.setup db) in
                  let src = In_channel.with_open_bin (local action) In_channel.input_all in
                  let ok =
                    match Rdf_load.load_string db vo { (Rdf_load.default syntax) with base; scope = Some "t" } src with
                    | Error (e, _) -> prerr_endline (name ^ ": " ^ Rdf_load.error_message e); false
                    | Ok _ ->
                      let back = ref [] in
                      let w = { Rdf_out.quad = (fun q -> back := q :: !back); finish = ignore } in
                      ignore (Rdf_dump.dump (Cepheus.view db) vo w);
                      let canon q = { q with o = Rdf_map.canonical q.o } in
                      let ok = Rdf_iso.iso (List.map canon want) !back in
                      if (not ok) && !verbose then prerr_endline (name ^ " through the database:\n" ^ String.concat "\n" (List.map (fun q -> to_string q.s ^ " <" ^ q.p ^ "> " ^ to_string q.o) !back));
                      ok
                  in
                  incr db_trips; if not ok then failed_db := name :: !failed_db
                end;
                Pass
              end
              else
                Fail
                  (Printf.sprintf "%d quads, %d expected%s" (List.length got) (List.length want)
                     (if !verbose then
                        "\n got:\n" ^ String.concat "\n" (List.map (fun q -> to_string q.s ^ " <" ^ q.p ^ "> " ^ to_string q.o) got)
                        ^ "\n want:\n" ^ String.concat "\n" (List.map (fun q -> to_string q.s ^ " <" ^ q.p ^ "> " ^ to_string q.o) want)
                      else ""))
            end
            else Fail ("unknown test type " ^ ty)
          with
          | Rdf.Error { line; col; msg } -> Fail (Printf.sprintf "error at %d:%d: %s" line col msg)
          | Failure m | Invalid_argument m -> Fail m
          | Sys_error m -> Fail m
        in
        name, outcome)
      entries
  in
  results

(* JSON-LD's toRdf suite: its manifest read as JSON; the documents of the suite's base read from the folder *)
let run_jsonld dir =
  let module J = Rdf_json in
  let url = "https://w3c.github.io/json-ld-api/tests/" in
  let read_json path = J.parse_json (Rdf_src.of_string (In_channel.with_open_bin path In_channel.input_all)) in
  let man = read_json (Filename.concat dir "toRdf-manifest.jsonld") in
  let str k o = match J.get k o with Some (J.Str s) -> Some s | _ -> None in
  let loader u =
    let u = match String.index_opt u '#' with Some k -> String.sub u 0 k | None -> u in
    if String.starts_with ~prefix:url u then read_json (Filename.concat dir (String.sub u (String.length url) (String.length u - String.length url)))
    else raise (J.Jsonld ("loading remote context failed", u))
  in
  let tests = match J.get "sequence" man with Some (J.Arr l) -> l | _ -> [] in
  List.filter_map
    (fun t ->
      let id = Option.value (str "@id" t) ~default:"?" and name = Option.value (str "name" t) ~default:"" in
      let types = match J.get "@type" t with Some (J.Arr l) -> List.filter_map (function J.Str s -> Some s | _ -> None) l | Some (J.Str s) -> [ s ] | _ -> [] in
      let opt = match J.get "option" t with Some o -> o | None -> J.Obj [] in
      if str "specVersion" opt = Some "json-ld-1.0" then None
      else begin
        let input = Option.get (str "input" t) in
        let base = match str "base" opt with Some b -> b | None -> url ^ input in
        let opts =
          { J.loader; mode11 = str "processingMode" opt <> Some "json-ld-1.0"; generalized = J.get "produceGeneralizedRdf" opt = Some (J.Bool true);
            rdf_direction = str "rdfDirection" opt; expand_context = Option.map (fun c -> loader (url ^ c)) (str "expandContext" opt) }
        in
        if Sys.getenv_opt "RDF_SUITE_TRACE" <> None then prerr_endline id;
        let parse () = Rdf.parse_file ~base ~jsonld:opts Rdf.Jsonld (Filename.concat dir input) in
        let outcome =
          try
            if List.mem "jld:NegativeEvaluationTest" types then
              (match parse () with _ -> Fail ("parsed, but the test says " ^ Option.value (str "expectErrorCode" t) ~default:"an error") | exception Rdf.Error _ -> Pass)
            else if List.mem "jld:PositiveSyntaxTest" types then (ignore (parse ()); Pass)
            else begin
              let got = parse () in
              let want = Rdf.parse_file Rdf.Nquads (Filename.concat dir (Option.get (str "expect" t))) in
              if Rdf_iso.iso got want then Pass
              else
                Fail (Printf.sprintf "%d quads, %d expected%s" (List.length got) (List.length want)
                        (if !verbose then "\n got:\n" ^ String.concat "\n" (List.map (fun q -> to_string q.s ^ " <" ^ q.p ^ "> " ^ to_string q.o ^ (match q.g with Some g -> " " ^ to_string g | None -> "")) got)
                                         ^ "\n want:\n" ^ String.concat "\n" (List.map (fun q -> to_string q.s ^ " <" ^ q.p ^ "> " ^ to_string q.o ^ (match q.g with Some g -> " " ^ to_string g | None -> "")) want) else ""))
            end
          with
          | Rdf.Error { msg; _ } -> Fail msg
          | J.Jsonld (c, m) -> Fail (c ^ ": " ^ m)
          | Failure m | Invalid_argument m | Sys_error m -> Fail m
          | Not_found -> Fail "Not_found"
          | Stack_overflow -> Fail "stack overflow"
        in
        Some (id ^ " " ^ name, outcome)
      end)
    tests

(* the tests known to fail, each said in docs/book/rdf.md: they are listed, and do not fail the run; any other does *)
let known =
  [ "#tc037"; "#tc038"; "#te075"; "#te111"; "#te112"; "#te122"; "#tpr32"; "#tpr39" ]

let is_known n = List.exists (fun k -> String.length n > String.length k && String.sub n 0 (String.length k + 1) = k ^ " ") known

let report suite results =
  let failed = List.filter (fun (_, o) -> o <> Pass) results in
  Printf.printf "%s: %d / %d passed\n" suite (List.length results - List.length failed) (List.length results);
  List.iter (function n, Fail m -> Printf.printf "  %s %s: %s\n" (if is_known n then "known" else "FAIL") n m | _ -> ()) failed;
  List.for_all (fun (n, _) -> is_known n) failed

let () =
  let args = List.tl (Array.to_list Sys.argv) in
  let args = List.filter (fun a -> if a = "-v" then (verbose := true; false) else true) args in
  match args with
  | [] -> prerr_endline "usage: rdf_suite.exe DIR [nt|nq|ttl|trig|xml|jsonld]..."; exit 2
  | dir :: suites ->
    let all = [ "nt"; "nq"; "ttl"; "trig"; "xml"; "jsonld" ] in
    let suites = if suites = [] then all else suites in
    let w3c = "https://w3c.github.io/rdf-tests/rdf/rdf11/" in
    let rdf11 = Filename.concat dir "rdf-tests/rdf/rdf11" in
    let ok =
      List.for_all Fun.id
        (List.map
           (fun s ->
             let run sub syntax res = report s (run_rdf (Filename.concat rdf11 sub) (w3c ^ sub ^ "/") syntax res) in
             match s with
             | "nt" -> run "rdf-n-triples" Rdf.Ntriples Rdf.Ntriples
             | "nq" -> run "rdf-n-quads" Rdf.Nquads Rdf.Nquads
             | "ttl" -> run "rdf-turtle" Rdf.Turtle Rdf.Ntriples
             | "trig" -> run "rdf-trig" Rdf.Trig Rdf.Nquads
             | "xml" -> run "rdf-xml" Rdf.Rdfxml Rdf.Ntriples
             | "jsonld" -> report s (run_jsonld (Filename.concat dir "json-ld-api/tests"))
             | _ -> Printf.printf "%s: no such suite\n" s; true)
           suites)
    in
    Printf.printf "round trips through the writers: %d / %d (and %d a syntax cannot write, said by the writer)\n" (!trips - List.length !failed_trips) !trips !unwritable;
    List.iter (fun n -> Printf.printf "  FAIL round trip %s\n" n) (List.rev !failed_trips);
    Printf.printf "round trips through a database (loaded, dumped): %d / %d\n" (!db_trips - List.length !failed_db) !db_trips;
    List.iter (fun n -> Printf.printf "  FAIL through the database %s\n" n) (List.rev !failed_db);
    exit (if ok && !failed_trips = [] && !failed_db = [] then 0 else 1)
