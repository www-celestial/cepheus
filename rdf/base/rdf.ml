(* The RDF syntaxes Cepheus reads and writes, by name, and the parsers behind one function. OWL 2's own syntaxes
   (Functional-Style, OWL/XML) are read as their triples, through the W3C mapping. *)

type syntax = Ntriples | Nquads | Turtle | Trig | Rdfxml | Jsonld | Functional | Owlxml

let syntax_name = function
  | Ntriples -> "N-Triples" | Nquads -> "N-Quads" | Turtle -> "Turtle" | Trig -> "TriG" | Rdfxml -> "RDF/XML" | Jsonld -> "JSON-LD"
  | Functional -> "OWL Functional-Style" | Owlxml -> "OWL/XML"

let syntax_of_name s =
  match String.lowercase_ascii s with
  | "nt" | "ntriples" | "n-triples" -> Some Ntriples
  | "nq" | "nquads" | "n-quads" -> Some Nquads
  | "ttl" | "turtle" -> Some Turtle
  | "trig" -> Some Trig
  | "rdf" | "xml" | "owl" | "rdfxml" | "rdf/xml" -> Some Rdfxml
  | "jsonld" | "json-ld" | "json" -> Some Jsonld
  | "functional" | "ofn" | "fss" -> Some Functional
  | "owlxml" | "owx" | "owl/xml" -> Some Owlxml
  | _ -> None

(* by a file's extension (a final .gz, .bz2, .zst is not read here: the caller decompresses) *)
let syntax_of_file f =
  match Filename.extension f with "" -> None | e -> syntax_of_name (String.sub e 1 (String.length e - 1))

(* does a syntax hold named graphs *)
let has_graphs = function Nquads | Trig | Jsonld -> true | Ntriples | Turtle | Rdfxml | Functional | Owlxml -> false

(** The syntax of an OWL document by its head (its first 4 KiB or less): OWL/XML when its root element is <Ontology>
    in the OWL namespace, Functional-Style when its first token past comments is Prefix( or Ontology(; None otherwise,
    where a .owl file is RDF/XML, as it always was. Protégé saves .owl files in any of the three. *)
let sniff head =
  let head = if String.length head > 4096 then String.sub head 0 4096 else head in
  let n = String.length head in
  let rec skip i =
    if i + 2 < n && head.[i] = '\xEF' && head.[i + 1] = '\xBB' && head.[i + 2] = '\xBF' then skip (i + 3)
    else if i < n && (head.[i] = ' ' || head.[i] = '\t' || head.[i] = '\n' || head.[i] = '\r') then skip (i + 1)
    else if i < n && head.[i] = '#' then (match String.index_from_opt head i '\n' with Some j -> skip (j + 1) | None -> n)
    else i
  in
  let i = skip 0 in
  let word w =
    let k = String.length w in
    i + k <= n && String.sub head i k = w
    && (let rec paren j = j < n && (head.[j] = '(' || ((head.[j] = ' ' || head.[j] = '\t' || head.[j] = '\n' || head.[j] = '\r') && paren (j + 1))) in
        paren (i + k))
  in
  if word "Prefix" || word "Ontology" then Some Functional
  else
    match
      let x = Rdf_xmllex.make ~max_depth:8 (Rdf_src.of_string head) in
      Rdf_xmllex.prolog x;
      Rdf_xmllex.start_tag x []
    with
    | t when t.tns = Rdf_term.owl && t.tlocal = "Ontology" -> Some Owlxml
    | _ -> None
    | exception Rdf_src.Error _ -> None

(** The syntax a document is read in by its name (Rdf.syntax_of_name's, or a file's extension), its head read when
    the name is "owl" (see [sniff]) *)
let syntax_of_document name head =
  match String.lowercase_ascii name with
  | "owl" -> Some (match sniff (Lazy.force head) with Some s -> s | None -> Rdfxml)
  | n -> syntax_of_name n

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
  | Owlxml -> Rdf_owx.parse ~base ?max_depth src ~quad ~boundary

(* every quad of a string or a file, in order (for tests and small files) *)
let quads_of ?base ?max_depth ?jsonld syntax src =
  let l = ref [] in
  parse ?base ?max_depth ?jsonld syntax src ~quad:(fun q -> l := q :: !l) ~boundary:ignore;
  List.rev !l

let parse_string ?base ?max_depth ?jsonld syntax s = quads_of ?base ?max_depth ?jsonld syntax (Rdf_src.of_string s)

let parse_file ?base ?max_depth ?jsonld syntax path =
  let fd = Unix.openfile path [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> quads_of ?base ?max_depth ?jsonld syntax (Rdf_src.of_fd fd))
