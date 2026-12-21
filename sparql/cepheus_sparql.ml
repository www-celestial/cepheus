(* SPARQL 1.1 over Cepheus: Query and Update, the results formats, our own parser, algebra and evaluator, one engine
   (a basic graph pattern is Cepheus questions), one store (an update is one Cepheus group). This module is the
   library's interface; the modules below it are its parts.

     Cepheus_sparql.query view "SELECT ?s WHERE { ?s a <http://...> }"      Ok (Rows { vars; rows }) | Ok (Bool _) | Ok (Graph _)
     Cepheus_sparql.answer view text print_string ~format:"json"            the answer written in a results format
     Cepheus_sparql.update (Cepheus_rdf.backend db, from the library cepheus_rdf) "INSERT DATA { ... }"   one group of the database
     Cepheus_sparql.query ~params:[ "name", Cepheus_sparql.str "Ada" ] view "SELECT ... WHERE { ?p :name ?name }"
                                                                           typed parameters: never text concatenated *)

module Sparql_term = Sparql_term
module Sparql_ast = Sparql_ast
module Sparql_parse = Sparql_parse
module Sparql_alg = Sparql_alg
module Sparql_regex = Cepheus.Regex  (* its old name: the regex engine is the core's now *)
module Sparql_hash = Sparql_hash
module Sparql_func = Sparql_func
module Sparql_data = Sparql_data
module Sparql_eval = Sparql_eval
module Sparql_results = Sparql_results
module Sparql_query = Sparql_query
module Sparql_update = Sparql_update

type term = Sparql_term.t = Thing of int | Iri of string | Bnode of string | Lit of Sparql_term.lit
type answer = Sparql_query.answer = Rows of Sparql_results.rows | Bool of bool | Graph of (term * term * term) list

let iri s = Iri s
let str s = Sparql_term.str s
let int n = Sparql_term.int n
let lit = Sparql_term.lit

(* ---- typed parameters: a query's variables given values before it runs (a VALUES block joined to its pattern),
   never pasted into its text: a value cannot change what the query says ---- *)

let with_params (q : Sparql_ast.query) params =
  if params = [] then q
  else
    let vs = List.map fst params and row = List.map (fun (_, t) -> Some t) params in
    let table = Sparql_ast.Values (vs, [ row ]) in
    { q with where = table :: q.where }

let query ?(opts = Sparql_query.default_options) ?(params = []) v text =
  if params = [] then Sparql_query.run ~opts v text
  else
    (* the parameters as an inline VALUES at the head of the WHERE: their variables bound before any pattern *)
    try
      let q = Sparql_parse.query ~base:opts.base ~prefixes:opts.prefixes text in
      Sparql_query.run_parsed ~opts v (with_params q params)
    with Sparql_parse.Syntax (l, c, m) -> Error (Sparql_query.Syntax (l, c, m))

let update = Sparql_update.run

(* ---- writing an answer ---- *)

let media_type = function
  | "json" -> "application/sparql-results+json"
  | "xml" -> "application/sparql-results+xml"
  | "csv" -> "text/csv; charset=utf-8"
  | "tsv" -> "text/tab-separated-values; charset=utf-8"
  | "nt" -> "application/n-triples"
  | "ttl" -> "text/turtle"
  | "nq" -> "application/n-quads"
  | "trig" -> "application/trig"
  | "rdfxml" -> "application/rdf+xml"
  | "jsonld" -> "application/ld+json"
  | _ -> "application/octet-stream"

let rdf_syntax = function
  | "nt" -> Some Cepheus_rdf_base.Rdf.Ntriples
  | "ttl" -> Some Cepheus_rdf_base.Rdf.Turtle
  | "nq" -> Some Cepheus_rdf_base.Rdf.Nquads
  | "trig" -> Some Cepheus_rdf_base.Rdf.Trig
  | "rdfxml" | "xml" -> Some Cepheus_rdf_base.Rdf.Rdfxml
  | "jsonld" -> Some Cepheus_rdf_base.Rdf.Jsonld
  | _ -> None

let term_rdf (t : term) : Cepheus_rdf_base.Rdf_term.t =
  match t with
  | Iri i -> Cepheus_rdf_base.Rdf_term.Iri i
  | Bnode b -> Cepheus_rdf_base.Rdf_term.Blank b
  | Thing x -> Cepheus_rdf_base.Rdf_term.Blank ("b" ^ string_of_int x)
  | Lit l -> Cepheus_rdf_base.Rdf_term.Literal { lex = l.lex; dt = l.dt; lang = l.lang }

(* the format of an answer: the one asked if it fits, else JSON for rows and booleans, N-Triples for graphs *)
let format_for (a : answer) asked =
  match a, asked with
  | (Rows _ | Bool _), Some (("json" | "xml" | "csv" | "tsv") as f) -> f
  | (Rows _ | Bool _), _ -> "json"
  | Graph _, Some f when rdf_syntax f <> None -> (if f = "xml" then "rdfxml" else f)
  | Graph _, _ -> "nt"

let write (a : answer) fmt (out : string -> unit) =
  let module W = Sparql_results in
  match a with
  | Rows r -> (match fmt with "xml" -> W.write_xml out r | "csv" -> W.write_csv out r | "tsv" -> W.write_tsv out r | _ -> W.write_json out r)
  | Bool b -> (match fmt with "xml" -> W.write_xml_bool out b | "csv" -> W.write_csv_bool out b | "tsv" -> W.write_tsv_bool out b | _ -> W.write_json_bool out b)
  | Graph ts ->
    let w = Cepheus_rdf_base.Rdf_out.writer (Option.get (rdf_syntax fmt)) out in
    List.iter (fun (s, p, o) -> w.quad { s = term_rdf s; p = (match p with Iri i -> i | _ -> ""); o = term_rdf o; g = None }) ts;
    w.finish ()

(* a query answered and written: Error its message *)
let answer ?opts ?params ?format v text out =
  match query ?opts ?params v text with
  | Ok a -> write a (format_for a format) out; Ok ()
  | Error e -> Error (Sparql_query.error_message e)
