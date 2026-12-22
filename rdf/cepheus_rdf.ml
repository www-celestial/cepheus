(* RDF in Cepheus: the six syntaxes read and written, RDF loaded into a database and dumped from it. This module is
   the library's interface (the modules below it are its parts, for the tests, the tools and the benchmarks).

   Read and write, with no database:
     Cepheus_rdf.read Turtle "onto.ttl" (fun q -> ...)          every quad, streaming; Syntax_error with line, column
     let w = Cepheus_rdf.writer Nquads print_string in w.quad q; w.finish ()

   Into a database and out:
     let vo = Result.get_ok (Cepheus_rdf.setup db) in           the vocabulary (rdf/iri ...), once a database
     Cepheus_rdf.reason db vo                                   OWL 2 RL from now on (optional)
     Cepheus_rdf.load db vo (Cepheus_rdf.options Turtle) "onto.ttl"   streaming, in groups, resumable
     Cepheus_rdf.map_owl db vo                                  lists, chains, keys, n-ary axioms; the report
     Cepheus_rdf.dump (Cepheus.view db) vo (Cepheus_rdf.writer Turtle print_string)

   The mapping (an IRI is a thing, a predicate a property a kind of object, a literal its exact value):
     Cepheus_rdf.thing v vo "http://..."      the thing of an IRI          Cepheus_rdf.iri v vo t   back
     Cepheus_rdf.properties v vo pred         a predicate's properties, by their suffix ("" for links) *)

module Rdf_term = Rdf_term
module Rdf_src = Rdf_src
module Rdf_lex = Rdf_lex
module Rdf_nt = Rdf_nt
module Rdf_ttl = Rdf_ttl
module Rdf_xml = Rdf_xml
module Rdf_json = Rdf_json
module Rdf_iso = Rdf_iso
module Rdf_util = Rdf_util
module Rdf = Rdf
module Rdf_out = Rdf_out
module Rdf_map = Rdf_map

(* the loader, its groups written by a thread of their own while the next group is read *)
let () = Rdf_load.start := fun f -> let th = Thread.create f () in fun () -> Thread.join th

module Rdf_load = struct
  include Rdf_load

  let load_file db = load_file_via (Rdf_map.backend db)
  let load_command db = load_command_via (Rdf_map.backend db)
  let load_string db = load_string_via (Rdf_map.backend db)
end

module Rdf_owl = struct
  include Rdf_owl

  let map db vo = map_via (Rdf_map.backend db) vo
end

module Rdf_dump = Rdf_dump
module Owl_struct = Owl_struct
module Rdf_ofn = Rdf_ofn
module Rdf_owx = Rdf_owx
module Rdf_owx_out = Rdf_owx_out

type term = Rdf_term.t = Iri of string | Blank of string | Literal of { lex : string; dt : string; lang : string }
type quad = Rdf_term.quad = { s : term; p : string; o : term; g : term option }
type syntax = Rdf.syntax = Ntriples | Nquads | Turtle | Trig | Rdfxml | Jsonld | Functional | Owlxml

(* a document's error: its line and column (from 1; the column in characters) and what is wrong *)
exception Syntax_error = Rdf_src.Error

let syntax_of_file = Rdf.syntax_of_file
let syntax_of_name = Rdf.syntax_of_name

(** an OWL document's syntax by its first 4 KiB, and a document's by its name, its head read for "owl" *)
let sniff = Rdf.sniff
let syntax_of_document = Rdf.syntax_of_document

(* every quad of a file, streaming, in the file's order (JSON-LD: read whole first) *)
let read ?base ?jsonld syntax path (f : quad -> unit) =
  let fd = Unix.openfile path [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> Rdf.parse ?base ?jsonld syntax (Rdf_src.of_fd fd) ~quad:f ~boundary:ignore)

let read_string ?base ?jsonld syntax s (f : quad -> unit) = Rdf.parse ?base ?jsonld syntax (Rdf_src.of_string s) ~quad:f ~boundary:ignore

(* a writer: [quad] each quad (a subject's quads together make the shortest text), then [finish] *)
type writer = Rdf_out.t = { quad : quad -> unit; finish : unit -> unit }

exception Unwritable = Rdf_out.Unwritable

let writer = Rdf_out.writer

(* ---- a database ---- *)

type vocab = Rdf_map.vocab

let setup = Rdf_map.setup

(* the same over a backend (a database of this process: [backend db]; a server's: bin/rdf_cmd.ml) *)
type backend = Rdf_map.backend = {
  view : unit -> Cepheus.view;
  write : why:string -> Cepheus.op list -> (Cepheus.receipt, Cepheus.error) result;
  declare : Cepheus.prop list -> (int list, Cepheus.error) result;
  define : Cepheus.rule list -> (unit, Cepheus.error) result;
}

let backend = Rdf_map.backend
let setup_via = Rdf_map.setup_via

(* OWL 2 RL defined in the database: Cepheus.Owl's rules and the mapping's (a predicate's axioms given to its
   properties kind by kind); defined once, kept by the database *)
let reason_via (b : backend) (vo : vocab) = b.define (Cepheus.Owl.rl vo.o @ Rdf_map.rules (b.view ()) vo)
let reason db vo = reason_via (backend db) vo

let rules = Rdf_map.rules

type options = Rdf_load.options
type report = Rdf_load.report
type load_error = Rdf_load.error

let options = Rdf_load.default
let load = Rdf_load.load_file
let load_string = Rdf_load.load_string
let load_via = Rdf_load.load_file_via
let load_string_via = Rdf_load.load_string_via
let load_error_message = Rdf_load.error_message

let map_owl = Rdf_owl.map
let map_owl_via = Rdf_owl.map_via
let owl_report_lines = Rdf_owl.report_lines

let dump = Rdf_dump.dump

(** each OWL axiom a view's asserted facts make, with the triples it came from (Owl_struct.read_triples) *)
let axioms = Rdf_axioms.axioms

module Rdf_module = Rdf_module

type module_ = Rdf_module.module_ = { signature : string list; axioms : (Owl_struct.axiom * Rdf_term.quad list) list; rules : string list }

(** the ⊥-module of a signature: the axioms and rules it needs (Rdf_module) *)
let module_of = Rdf_module.module_of

(* the thing of an IRI (or of a blank node's skolem name "_:scope:label"), if the database has one *)
let thing = Rdf_map.thing_of

(* a thing as an RDF term: its IRI, or a blank node *)
let iri (v : Cepheus.view) (vo : vocab) e =
  let r = ref None in
  Cepheus.Store.iter_values_st v e vo.iri (fun x st -> if st = 1 || !r = None then r := Some x);
  match Option.map (fun x -> Cepheus.Store.value v Cepheus.Ttext x) !r with
  | Some (Text s) when not (String.length s > 2 && s.[0] = '_' && s.[1] = ':') -> Iri s
  | _ -> Blank ("b" ^ string_of_int e)

(* a predicate's properties: (suffix, property), the suffix "" for IRIs and blank nodes (the default graph's),
   " @tag" (its texts in a language, the tag in lower case), " ^^D", " ^^D SHAPE", and " graph G" for a named
   graph's *)
let properties (v : Cepheus.view) (vo : vocab) pred =
  let sch = v.schema and l = ref [] in
  for p = Cepheus.Schema.first_prop to Cepheus.Schema.count sch - 1 do
    match Cepheus.Schema.find sch p with
    | Some d -> (match Rdf_map.parse_name d.name with Some (pr, sfx) when pr = pred -> l := (sfx, p) :: !l | _ -> ())
    | None -> ()
  done;
  (match List.assoc_opt pred (Rdf_map.mapped vo.o) with Some p -> [ "", p ] | None -> []) @ List.rev !l

let property = Rdf_map.property_of

(* a literal as a value, and back *)
let value_of_literal ~lex ~dt ~lang = Rdf_map.of_literal ~lex ~dt ~lang
let literal_of_value = Rdf_map.to_literal
