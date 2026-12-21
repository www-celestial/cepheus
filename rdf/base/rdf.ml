(* The RDF syntaxes Cepheus reads and writes, by name, and the parsers behind one function. OWL 2's own syntaxes
   (Functional-Style) are read as their triples, through the W3C mapping. *)

type syntax = Ntriples | Nquads | Turtle | Trig | Rdfxml | Jsonld | Functional

let syntax_name = function
  | Ntriples -> "N-Triples" | Nquads -> "N-Quads" | Turtle -> "Turtle" | Trig -> "TriG" | Rdfxml -> "RDF/XML" | Jsonld -> "JSON-LD"
  | Functional -> "OWL Functional-Style"

let syntax_of_name s =
  match String.lowercase_ascii s with
  | "nt" | "ntriples" | "n-triples" -> Some Ntriples
  | "nq" | "nquads" | "n-quads" -> Some Nquads
  | "ttl" | "turtle" -> Some Turtle
  | "trig" -> Some Trig
  | "rdf" | "xml" | "owl" | "rdfxml" | "rdf/xml" -> Some Rdfxml
  | "jsonld" | "json-ld" | "json" -> Some Jsonld
  | "functional" | "ofn" | "fss" -> Some Functional
  | _ -> None

(* by a file's extension (a final .gz, .bz2, .zst is not read here: the caller decompresses) *)
let syntax_of_file f =
  match Filename.extension f with "" -> None | e -> syntax_of_name (String.sub e 1 (String.length e - 1))

(* does a syntax hold named graphs *)
let has_graphs = function Nquads | Trig | Jsonld -> true | Ntriples | Turtle | Rdfxml | Functional -> false

exception Error = Rdf_src.Error

(* parse a source: [quad] for each quad, [boundary] between statements (where a load may cut a group) *)
let parse ?(base = "") ?max_depth ?jsonld syntax (src : Rdf_src.t) ~quad ~boundary =
  match syntax with
  | Ntriples -> Rdf_nt.parse ~quads:false src ~quad ~boundary
  | Nquads -> Rdf_nt.parse ~quads:true src ~quad ~boundary
  | Turtle -> Rdf_ttl.parse ~trig:false ~base ?max_depth src ~quad ~boundary
  | Trig -> Rdf_ttl.parse ~trig:true ~base ?max_depth src ~quad ~boundary
  | Rdfxml -> Rdf_xml.parse ~base ?max_depth src ~quad ~boundary
  | Jsonld -> Rdf_json.parse ~base ?max_depth ?opts:jsonld src ~quad ~boundary
  | Functional -> Rdf_ofn.parse ~base ?max_depth src ~quad ~boundary

(* every quad of a string or a file, in order (for tests and small files) *)
let quads_of ?base ?max_depth ?jsonld syntax src =
  let l = ref [] in
  parse ?base ?max_depth ?jsonld syntax src ~quad:(fun q -> l := q :: !l) ~boundary:ignore;
  List.rev !l

let parse_string ?base ?max_depth ?jsonld syntax s = quads_of ?base ?max_depth ?jsonld syntax (Rdf_src.of_string s)

let parse_file ?base ?max_depth ?jsonld syntax path =
  let fd = Unix.openfile path [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> quads_of ?base ?max_depth ?jsonld syntax (Rdf_src.of_fd fd))
