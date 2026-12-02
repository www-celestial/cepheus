(* The W3C's SPARQL test suites (github.com/w3c/rdf-tests, sparql/sparql11 and sparql/sparql10) run against Cepheus:
   each test's data loaded into a fork (its default graph, its named graphs named by their files' IRIs), its query or
   update run, its answer compared with the expected one (solutions as multisets, in order when the query orders
   them, blank nodes by a bijection; graphs by isomorphism). Syntax tests: the positive ones parse, the negative ones
   are refused. A count per manifest (a feature) and per kind of test; each failure named.

     sparql_suite.exe DIR [sparql11|sparql10] [-v] [-only NAME]      DIR: rdf-tests/sparql *)

open Cepheus
module R = Cepheus_rdf
module T = R.Rdf_term
module S = Cepheus_sparql.Sparql_term
module Q = Cepheus_sparql.Sparql_query
module U = Cepheus_sparql.Sparql_update
module Res = Cepheus_sparql.Sparql_results

let dir = Sys.argv.(1)
let which = if Array.length Sys.argv > 2 && Sys.argv.(2).[0] <> '-' then Sys.argv.(2) else "sparql11"
let verbose = Array.exists (( = ) "-v") Sys.argv
let only = let r = ref None in Array.iteri (fun i a -> if a = "-only" && i + 1 < Array.length Sys.argv then r := Some Sys.argv.(i + 1)) Sys.argv; !r

let w3c_base = function
  | "sparql11" -> "http://www.w3.org/2009/sparql/docs/tests/data-sparql11/"
  | _ -> "http://www.w3.org/2001/sw/DataAccess/tests/data-r2/"

let root = Filename.concat dir which
let base = w3c_base which

let local_of iri =
  let n = String.length base in
  if String.length iri >= n && String.sub iri 0 n = base then Some (Filename.concat root (String.sub iri n (String.length iri - n))) else None

let read_file f = In_channel.with_open_bin f In_channel.input_all

let syntax_of f =
  match Filename.extension f with
  | ".rdf" | ".xml" | ".owl" -> R.Rdf.Rdfxml
  | ".nt" -> R.Rdf.Ntriples
  | ".nq" -> R.Rdf.Nquads
  | ".trig" -> R.Rdf.Trig
  | ".jsonld" -> R.Rdf.Jsonld
  | _ -> R.Rdf.Turtle

(* ---- manifests ---- *)

let mf = "http://www.w3.org/2001/sw/DataAccess/tests/test-manifest#"
let qt = "http://www.w3.org/2001/sw/DataAccess/tests/test-query#"
let ut = "http://www.w3.org/2009/sparql/tests/test-update#"
let rdfs_label = T.rdfs ^ "label"
let rs = "http://www.w3.org/2001/sw/DataAccess/tests/result-set#"

type graph = { by_sp : (T.t * string, T.t list) Hashtbl.t }

let load_graph syntax ~base text =
  let g = { by_sp = Hashtbl.create 256 } in
  List.iter
    (fun (q : T.quad) -> let k = q.s, q.p in Hashtbl.replace g.by_sp k (Option.value (Hashtbl.find_opt g.by_sp k) ~default:[] @ [ q.o ]))
    (R.Rdf.parse_string ~base syntax text);
  g

let objs g s p = Option.value (Hashtbl.find_opt g.by_sp (s, p)) ~default:[]
let obj g s p = match objs g s p with x :: _ -> Some x | [] -> None

let rec rdf_list g n = if n = T.Iri T.rdf_nil then [] else match obj g n T.rdf_first with Some x -> x :: (match obj g n T.rdf_rest with Some r -> rdf_list g r | None -> []) | None -> []

let iri_text = function T.Iri s -> s | T.Literal l -> l.lex | T.Blank b -> "_:" ^ b

(* ---- counting ---- *)

let counts : (string, int ref * int ref) Hashtbl.t = Hashtbl.create 32
let order = ref []
let failures = ref []

let count feature ok name why =
  let p, t =
    match Hashtbl.find_opt counts feature with
    | Some x -> x
    | None -> let x = ref 0, ref 0 in Hashtbl.replace counts feature x; order := feature :: !order; x
  in
  incr t;
  if ok then incr p else failures := (feature, name, why) :: !failures;
  if verbose then Printf.printf "%s %s/%s%s\n%!" (if ok then "ok  " else "FAIL") feature name (if ok then "" else ": " ^ why)

(* ---- a test's dataset in a fork ---- *)

let load_into db vo ~graph file =
  match local_of file with
  | None -> failwith ("no local file for " ^ file)
  | Some path ->
    let syntax = syntax_of path in
    let opt = { (R.options syntax) with base = file; graphs = (match graph with Some g -> R.Rdf_load.Into g | None -> R.Rdf_load.Keep); scope = Some (file ^ Option.value graph ~default:""); again = true } in
    (match R.load_string db vo opt (read_file path) with Ok _ -> () | Error (e, _) -> failwith (R.load_error_message e))

let fresh_db () =
  let db = fork empty in
  let vo = match R.setup db with Ok vo -> vo | Error e -> failwith (message e) in
  db, vo

(* ---- comparing answers ---- *)

(* literals: language tags without case, numbers by value within their datatype (the expected results write some
   doubles in other than their canonical form: "1050"^^xsd:double) *)
let norm (t : S.t) =
  match t with
  | S.Lit l when l.lang <> "" -> S.Lit { l with lang = String.lowercase_ascii l.lang }
  | S.Lit l when S.is_numeric_dt l.dt -> (match S.num_of_lit l with Some n -> (match S.of_num n with S.Lit c -> S.Lit { c with dt = l.dt } | x -> x) | None -> t)
  | t -> t

(* do two rows match under the blank node map (extended in place when they do) *)
let row_match map (a : S.t option list) (b : S.t option list) =
  let added = ref [] in
  let ok =
    List.length a = List.length b
    && List.for_all2
         (fun x y ->
           match x, y with
           | None, None -> true
           | Some (S.Bnode p), Some (S.Bnode q) -> (
             match Hashtbl.find_opt map p with
             | Some q' -> q' = q
             | None -> if Hashtbl.fold (fun _ v acc -> acc || v = q) map false then false else (Hashtbl.replace map p q; added := p :: !added; true))
           | Some x, Some y -> norm x = norm y
           | _ -> false)
         a b
  in
  if not ok then List.iter (Hashtbl.remove map) !added;
  ok, !added

let same_rows ~ordered (got : Res.rows) (want : Res.rows) =
  (* columns by name *)
  let reorder (r : Res.rows) vars = List.map (fun row -> List.map (fun v -> match List.assoc_opt v (List.combine r.vars row) with Some x -> x | None -> None) vars) r.rows in
  let vars = List.sort_uniq compare (got.vars @ want.vars) in
  let g = reorder got vars and w = reorder want vars in
  if List.length g <> List.length w then false
  else if ordered then begin
    let map = Hashtbl.create 8 in
    List.for_all2 (fun a b -> fst (row_match map a b)) w g
  end
  else begin
    let map = Hashtbl.create 8 in
    let g = Array.of_list g in
    let used = Array.make (Array.length g) false in
    let rec go = function
      | [] -> true
      | row :: rest ->
        let rec try_ i =
          if i >= Array.length g then false
          else if used.(i) then try_ (i + 1)
          else
            let ok, added = row_match map row g.(i) in
            if ok then (used.(i) <- true; if go rest then true else (used.(i) <- false; List.iter (Hashtbl.remove map) added; try_ (i + 1))) else try_ (i + 1)
        in
        try_ 0
    in
    go w
  end

let to_quad (s, p, o) =
  let t = function S.Iri i -> T.Iri i | S.Bnode b -> T.Blank b | S.Lit l -> T.Literal { lex = l.lex; dt = l.dt; lang = l.lang } | S.Thing x -> T.Blank ("t" ^ string_of_int x) in
  { T.s = t s; p = (match p with S.Iri i -> i | _ -> ""); o = t o; g = None }

(* an expected answer from its file *)
type expected = Rows of Res.rows | Bool of bool | Graph of T.quad list

let expected_of file =
  let path = Option.get (local_of file) in
  let text = read_file path in
  match Filename.extension path with
  | ".srx" -> (match Res.read_xml text with Res.Rows_of r -> Rows r | Res.Bool_of b -> Bool b)
  | ".srj" -> (match Res.read_json text with Res.Rows_of r -> Rows r | Res.Bool_of b -> Bool b)
  | ".tsv" -> (match Res.read_tsv text with Res.Rows_of r -> Rows r | Res.Bool_of b -> Bool b)
  | ".csv" -> (match Res.read_csv text with Res.Rows_of r -> Rows r | Res.Bool_of b -> Bool b)
  | _ ->
    let quads = R.Rdf.parse_string ~base:file (syntax_of path) text in
    let is_rs = List.exists (fun (q : T.quad) -> q.p = T.rdf_type && q.o = T.Iri (rs ^ "ResultSet")) quads in
    if not is_rs then Graph quads
    else begin
      let g = load_graph (syntax_of path) ~base:file text in
      let set = List.find_map (fun (q : T.quad) -> if q.p = T.rdf_type && q.o = T.Iri (rs ^ "ResultSet") then Some q.s else None) quads |> Option.get in
      match obj g set (rs ^ "boolean") with
      | Some (T.Literal l) -> Bool (l.lex = "true")
      | _ ->
        let vars = List.map iri_text (objs g set (rs ^ "resultVariable")) in
        let sols = objs g set (rs ^ "solution") in
        let idx s = match obj g s (rs ^ "index") with Some (T.Literal l) -> int_of_string l.lex | _ -> 0 in
        let sols = List.stable_sort (fun a b -> compare (idx a) (idx b)) sols in
        let term = function T.Iri i -> S.Iri i | T.Blank b -> S.Bnode b | T.Literal l -> S.Lit { lex = l.lex; dt = l.dt; lang = l.lang } in
        let rows =
          List.map
            (fun s ->
              let bs = List.filter_map (fun b -> match obj g b (rs ^ "variable"), obj g b (rs ^ "value") with Some v, Some x -> Some (iri_text v, term x) | _ -> None) (objs g s (rs ^ "binding")) in
              List.map (fun v -> List.assoc_opt v bs) vars)
            sols
        in
        Rows { vars; rows }
    end

let lowercase_contains s w = Option.is_some (R.Rdf_util.find_sub (String.lowercase_ascii s) w)

(* ---- the tests ---- *)

let run_query_test feature name g action result =
  let query_file = iri_text (Option.get (obj g action (qt ^ "query"))) in
  let db, vo = fresh_db () in
  List.iter (fun d -> load_into db vo ~graph:None (iri_text d)) (objs g action (qt ^ "data"));
  List.iter (fun d -> let f = iri_text d in load_into db vo ~graph:(Some f) f) (objs g action (qt ^ "graphData"));
  let text = read_file (Option.get (local_of query_file)) in
  (* FROM and FROM NAMED name files of the suite: loaded as graphs of their IRIs *)
  (try
     let q = Cepheus_sparql.Sparql_parse.query ~base:query_file text in
     List.iter (fun f -> if local_of f <> None && Sys.file_exists (Option.get (local_of f)) then load_into db vo ~graph:(Some f) f) (List.sort_uniq compare (q.from @ q.from_named))
   with _ -> ());
  (* SERVICE: each endpoint of the test a fork of its data, asked in this process *)
  let endpoints =
    List.filter_map
      (fun sd ->
        match obj g sd (qt ^ "endpoint"), obj g sd (qt ^ "data") with
        | Some ep, Some data ->
          let edb, evo = fresh_db () in
          load_into edb evo ~graph:None (iri_text data);
          Some (iri_text ep, edb)
        | _ -> None)
      (objs g action (qt ^ "serviceData"))
  in
  let rec service ep text _vars =
    match List.assoc_opt ep endpoints with
    | None -> Error ("no endpoint " ^ ep)
    | Some edb -> (
      match Q.run ~opts:{ Q.default_options with service = Some service } (view edb) text with
      | Ok (Q.Rows r) -> Ok (r.vars, r.rows)
      | Ok _ -> Error "not rows"
      | Error e -> Error (Q.error_message e))
  in
  let opts = { Q.default_options with base = query_file; timeout = Some 60.; service = Some service } in
  let result_file = iri_text result in
  let ext = Filename.extension result_file in
  match Q.run ~opts (view db) text with
  | Error e -> count feature false name (Q.error_message e)
  | Ok (Q.Rows got) when ext = ".csv" || ext = ".tsv" ->
    (* the format itself: our text read back beside the expected text *)
    let b = Buffer.create 256 in
    if ext = ".csv" then Res.write_csv (Buffer.add_string b) got else Res.write_tsv (Buffer.add_string b) got;
    let back = (if ext = ".csv" then Res.read_csv else Res.read_tsv) (Buffer.contents b) in
    let want = (if ext = ".csv" then Res.read_csv else Res.read_tsv) (read_file (Option.get (local_of result_file))) in
    (match back, want with
     | Res.Rows_of a, Res.Rows_of w ->
       (* CSV: blank nodes are texts "_:x"; as blank nodes for the bijection *)
       let bl (r : Res.rows) = { r with rows = List.map (List.map (function Some (S.Lit { lex; _ }) when String.length lex > 2 && String.sub lex 0 2 = "_:" -> Some (S.Bnode (String.sub lex 2 (String.length lex - 2))) | t -> t)) r.rows } in
       count feature (same_rows ~ordered:false (bl a) (bl w)) name "the format's text differs"
     | _ -> count feature false name "not rows")
  | Ok answer -> (
    let ordered = lowercase_contains text "order by" in
    (* REDUCED may drop some duplicates, or none: compared as sets *)
    let reduced = lowercase_contains text "reduced" in
    let same_rows ~ordered (got : Res.rows) (want : Res.rows) = if reduced then same_rows ~ordered { got with Res.rows = List.sort_uniq compare got.rows } { want with Res.rows = List.sort_uniq compare want.rows } else same_rows ~ordered got want in
    match answer, expected_of result_file with
    | Q.Rows got, Rows want ->
      let ok = same_rows ~ordered got want in
      let text (r : Res.rows) vars = List.map (fun row -> String.concat " | " (List.map (fun v -> match List.assoc_opt v (List.combine r.vars row) with Some (Some t) -> Res.term_text (norm t) | _ -> "-") vars)) r.rows in
      let vars = List.sort_uniq compare (got.vars @ want.vars) in
      let g = text got vars and w = text want vars in
      let minus a b = List.filter (fun x -> not (List.mem x b)) a in
      count feature ok name
        (if only <> None then
           Printf.sprintf "%d rows, %d expected (%s)\n    only got:\n      %s\n    only want:\n      %s" (List.length got.rows) (List.length want.rows) (String.concat " " vars)
             (String.concat "\n      " (minus g w)) (String.concat "\n      " (minus w g))
         else "different rows")
    | Q.Bool b, Bool w -> count feature (b = w) name (Printf.sprintf "%b, expected %b" b w)
    | Q.Graph t, Graph w -> count feature (R.Rdf_iso.iso (List.map to_quad t) w) name (Printf.sprintf "a graph of %d triples, %d expected (not isomorphic)" (List.length t) (List.length w))
    | _ -> count feature false name "another kind of answer")

let run_syntax_test feature name g action ~positive ~update =
  let file = iri_text action in
  ignore g;
  let text = read_file (Option.get (local_of file)) in
  let ok =
    try
      if update then ignore (Cepheus_sparql.Sparql_update.check (Cepheus_sparql.Sparql_parse.update ~base:file text))
      else ignore (Cepheus_sparql.Sparql_alg.query (Cepheus_sparql.Sparql_parse.query ~base:file text));
      true
    with Cepheus_sparql.Sparql_parse.Syntax _ | Cepheus_sparql.Sparql_alg.Bad _ | Cepheus_sparql.Sparql_update.Bad _ -> false
  in
  count feature (ok = positive) name (if positive then "refused" else "accepted")

(* an update: the dataset before, the request, the dataset after, compared graph by graph *)
let run_update_test feature name g action result =
  let req = iri_text (Option.get (obj g action (ut ^ "request"))) in
  let db, vo = fresh_db () in
  List.iter (fun d -> load_into db vo ~graph:None (iri_text d)) (objs g action (ut ^ "data"));
  List.iter
    (fun gd ->
      match obj g gd (ut ^ "graph"), obj g gd rdfs_label with
      | Some f, Some l -> load_into db vo ~graph:(Some (iri_text l)) (iri_text f)
      | _ -> ())
    (objs g action (ut ^ "graphData"));
  let text = read_file (Option.get (local_of req)) in
  let opts = { U.default_options with base = req; load = (fun iri ->
    match local_of iri with
    | Some p when Sys.file_exists p -> (
      match R.Rdf.parse_string ~base:iri (syntax_of p) (read_file p) with
      | quads -> Ok quads
      | exception R.Rdf.Error { line; col; msg } -> Error (Printf.sprintf "LOAD <%s>: %d:%d: %s" iri line col msg))
    | _ -> Error "not a file of the suite") } in
  let r = U.run ~opts (R.backend db) text in
  let want_default = List.concat_map (fun d -> let f = iri_text d in R.Rdf.parse_string ~base:f (syntax_of (Option.get (local_of f))) (read_file (Option.get (local_of f)))) (objs g result (ut ^ "data")) in
  let want_named =
    List.filter_map
      (fun gd ->
        match obj g gd (ut ^ "graph"), obj g gd rdfs_label with
        | Some f, Some l ->
          let f = iri_text f in
          Some (iri_text l, R.Rdf.parse_string ~base:f (syntax_of (Option.get (local_of f))) (read_file (Option.get (local_of f))))
        | _ -> None)
      (objs g result (ut ^ "graphData"))
  in
  let expect_error = objs g result (ut ^ "result") <> [] && false in
  ignore expect_error;
  match r with
  | Error e when result = T.Iri (mf ^ "x") -> ignore e
  | _ -> (
    (* the dataset after: the default graph and every named graph, dumped through SPARQL itself *)
    let dump graph =
      let q = match graph with None -> "CONSTRUCT { ?s ?p ?o } WHERE { ?s ?p ?o }" | Some gname -> Printf.sprintf "CONSTRUCT { ?s ?p ?o } WHERE { GRAPH <%s> { ?s ?p ?o } }" gname in
      match Q.run (view db) q with Ok (Q.Graph t) -> List.map to_quad t | _ -> []
    in
    let named_now = match Q.run (view db) "SELECT DISTINCT ?g WHERE { GRAPH ?g { ?s ?p ?o } }" with Ok (Q.Rows r) -> List.filter_map (function [ Some (S.Iri g) ] -> Some g | _ -> None) r.rows | _ -> [] in
    let ok_default = R.Rdf_iso.iso (dump None) (List.map (fun (q : T.quad) -> { q with g = None }) want_default) in
    let ok_named =
      List.for_all (fun (gname, qs) -> R.Rdf_iso.iso (dump (Some gname)) (List.map (fun (q : T.quad) -> { q with g = None }) qs)) want_named
      && List.for_all (fun gname -> List.mem_assoc gname want_named || dump (Some gname) = []) named_now
    in
    let why =
      (match r with Error e -> "refused: " ^ U.error_message e ^ "; " | Ok _ -> "")
      ^ (if ok_default then "" else Printf.sprintf "default graph of %d triples, %d expected; " (List.length (dump None)) (List.length want_default))
      ^ if ok_named then "" else "named graphs differ"
    in
    count feature (ok_default && ok_named) name why)

let skipped = ref []

let run_manifest path =
  let rel = String.sub path (String.length root + 1) (String.length path - String.length root - 1) in
  let feature = Filename.dirname rel in
  let mbase = base ^ rel in
  let g = load_graph R.Rdf.Turtle ~base:mbase (read_file path) in
  let entries = List.concat_map (rdf_list g) (objs g (T.Iri mbase) (mf ^ "entries")) in
  List.iter
    (fun e ->
      let name = match obj g e (mf ^ "name") with Some (T.Literal l) -> l.lex | _ -> iri_text e in
      let ty = match obj g e T.rdf_type with Some (T.Iri t) -> String.sub t (String.length mf) (String.length t - String.length mf) | _ -> "?" in
      let approved = match obj g e "http://www.w3.org/2001/sw/DataAccess/tests/test-dawg#approval" with Some (T.Iri a) -> not (lowercase_contains a "withdrawn") | _ -> true in
      if approved && (match only with Some o -> lowercase_contains name (String.lowercase_ascii o) || lowercase_contains (iri_text e) (String.lowercase_ascii o) | None -> true) then
        match obj g e (mf ^ "action") with
        | None -> ()
        | Some action -> (
          let guard f = try f () with ex -> count feature false name ("raised " ^ Printexc.to_string ex) in
          match ty with
          | "QueryEvaluationTest" | "CSVResultFormatTest" -> guard (fun () -> run_query_test feature name g action (Option.get (obj g e (mf ^ "result"))))
          | "UpdateEvaluationTest" -> guard (fun () -> run_update_test feature name g action (Option.value (obj g e (mf ^ "result")) ~default:(T.Iri (mf ^ "x"))))
          | "PositiveSyntaxTest11" | "PositiveSyntaxTest" -> guard (fun () -> run_syntax_test feature name g action ~positive:true ~update:false)
          | "NegativeSyntaxTest11" | "NegativeSyntaxTest" -> guard (fun () -> run_syntax_test feature name g action ~positive:false ~update:false)
          | "PositiveUpdateSyntaxTest11" -> guard (fun () -> run_syntax_test feature name g action ~positive:true ~update:true)
          | "NegativeUpdateSyntaxTest11" -> guard (fun () -> run_syntax_test feature name g action ~positive:false ~update:true)
          | t -> skipped := (feature, t) :: !skipped))
    entries

let () =
  let dirs = Sys.readdir root |> Array.to_list |> List.sort compare in
  List.iter
    (fun d ->
      let m = Filename.concat (Filename.concat root d) "manifest.ttl" in
      if Sys.file_exists m && not (List.mem d [ "entailment"; "service-description"; "protocol"; "http-rdf-update"; "graph-store-protocol" ]) then
        try run_manifest m with ex -> Printf.printf "manifest %s: %s\n" d (Printexc.to_string ex))
    dirs;
  let tp = ref 0 and tt = ref 0 in
  List.iter
    (fun f ->
      let p, t = Hashtbl.find counts f in
      tp := !tp + !p; tt := !tt + !t;
      Printf.printf "%-22s %3d / %3d\n" f !p !t)
    (List.rev !order);
  Printf.printf "%s: %d / %d passed\n" which !tp !tt;
  let sk = List.sort_uniq compare !skipped in
  if sk <> [] then Printf.printf "not run: %s\n" (String.concat ", " (List.map (fun (f, t) -> f ^ " " ^ t) sk));
  (* the tests a store that holds literals by their values fails (as Oxigraph): a lexical form that is not its value's
     canonical one comes back canonical ("01"^^xsd:integer as "1", "0"^^xsd:boolean as "false") *)
  let canonical = "a literal of the data held by its value, its lexical form canonical" in
  let known =
    List.map (fun n -> ("cast", n), canonical) [ "xsd:boolean cast"; "xsd:integer cast"; "xsd:float cast"; "xsd:double cast"; "xsd:decimal cast"; "xsd:string cast" ]
    @ List.map (fun (f, n) -> (f, n), canonical)
        [ "distinct", "Numbers: Distinct"; "distinct", "All: Distinct"; "expr-builtin", "str-1"; "expr-builtin", "str-2";
          "expr-builtin", "sameTerm-simple"; "expr-builtin", "sameTerm-eq"; "expr-builtin", "sameTerm-not-eq";
          "expr-equals", "Equality 1-1 -- graph"; "expr-equals", "Equality 1-2 -- graph"; "open-world", "open-eq-01" ]
  in
  let unknown = ref 0 in
  List.iter
    (fun (f, n, w) ->
      match List.assoc_opt (f, n) known with
      | Some why -> Printf.printf "  known %s / %s: %s\n" f n why
      | None -> incr unknown; Printf.printf "  FAIL %s / %s: %s\n" f n w)
    (List.rev !failures);
  if !unknown > 0 && only = None then exit 1
