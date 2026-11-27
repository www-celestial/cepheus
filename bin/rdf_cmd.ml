(* cepheus load and cepheus dump: RDF files into a database's directory, and a database out as RDF (Cepheus_rdf). The
   directory is opened in this process, as cepheus restore opens one: a database a server holds is busy.

     cepheus load DIR FILE... [--format F] [--base IRI] [--graph keep|merge|IRI] [--group N] [--blank-scope S]
                  [--again] [--reason] [--quiet]
     cepheus dump DIR [--format F] [--derived] > FILE *)

open Cepheus
open Cepheus_rdf

let die fmt = Printf.ksprintf (fun m -> prerr_endline ("cepheus: " ^ m); exit 2) fmt

let load_help =
  "usage: cepheus load DIR FILE... [--format F] [--base IRI] [--graph keep|merge|IRI] [--group N] [--blank-scope S]\n\
  \                    [--again] [--reason] [--quiet]\n\n\
   Loads RDF files into the database of DIR (made when missing), streaming, in groups of N triples (250,000),\n\
   each atomic and recording how far in its file it reached: a load stopped (a crash, an error) goes on from its\n\
   last group when run again; a file loaded whole already is not loaded again (--again loads it again, which\n\
   changes nothing). The format comes from the name (.nt .nq .ttl .trig .rdf .owl .xml .jsonld, and .gz .bz2\n\
   .zst .xz around them) or --format nt|nq|ttl|trig|xml|jsonld. An IRI is one thing of the database (rdf/iri), a\n\
   predicate a property a kind of object, a literal its exact value (else its text). --graph keep (the default)\n\
   keeps named graphs apart, merge loads them into the default graph, IRI loads a file's default graph into that\n\
   graph. --reason defines OWL 2 RL (Cepheus.Owl's rules and the mapping's) once in the database: the ontology and\n\
   data loaded are reasoned on from then on, at each group. After the files, the OWL constructs the rules cannot\n\
   map (lists, chains, keys, n-ary axioms) are written in the library's vocabulary, and what no rule reasons on\n\
   is listed.\n\n\
   Exit status: 0 loaded; 1 a file has an error (line and column; its groups before the error are written, the\n\
   rest not) or the database refused a group; 2 refused or failed.\n"

let dump_help =
  "usage: cepheus dump DIR [--format nt|nq|ttl|trig|xml|jsonld] [--derived] > FILE\n\n\
   Writes the RDF of the database of DIR, at its newest group: the facts written (with --derived, the facts the\n\
   rules derived too), N-Quads by default. The mapping's own records are left out.\n"

let count n =
  let s = string_of_int n in
  let b = Buffer.create 16 in
  String.iteri (fun i c -> if i > 0 && (String.length s - i) mod 3 = 0 then Buffer.add_char b ','; Buffer.add_char b c) s;
  Buffer.contents b

let syntax_of s = match Rdf.syntax_of_name s with Some x -> x | None -> die "--format %s: nt, nq, ttl, trig, xml or jsonld" s

(* a compressed file's decompressor, and the name without the extension *)
let compression f =
  match Filename.extension f with
  | ".gz" -> Some [| "gzip"; "-dc"; f |], Filename.remove_extension f
  | ".bz2" -> Some [| "bzip2"; "-dc"; f |], Filename.remove_extension f
  | ".zst" -> Some [| "zstd"; "-dc"; "-q"; f |], Filename.remove_extension f
  | ".xz" -> Some [| "xz"; "-dc"; f |], Filename.remove_extension f
  | _ -> None, f

let open_db dir = match open_ dir with Ok db -> db | Error e -> die "%s: %s" dir (message e)

let load args =
  let format = ref None and base = ref None and graphs = ref Rdf_load.Keep and group = ref 250_000 and scope = ref None in
  let again = ref false and reason = ref false and quiet = ref false and pos = ref [] in
  let rec go = function
    | ("--help" | "-h") :: _ -> print_string load_help; exit 0
    | "--format" :: f :: r -> format := Some (syntax_of f); go r
    | "--base" :: b :: r -> base := Some b; go r
    | "--graph" :: g :: r -> graphs := (match g with "keep" -> Keep | "merge" -> Merge | iri when Rdf_term.is_absolute iri -> Into iri | _ -> die "--graph %s: keep, merge or an absolute IRI" g); go r
    | "--group" :: n :: r -> group := (match int_of_string_opt n with Some n when n >= 1000 -> n | _ -> die "--group %s: a number of triples, 1,000 or more" n); go r
    | "--blank-scope" :: s :: r -> scope := Some s; go r
    | "--again" :: r -> again := true; go r
    | "--reason" :: r -> reason := true; go r
    | "--quiet" :: r -> quiet := true; go r
    | x :: _ when String.length x > 1 && x.[0] = '-' -> die "unknown option %s (cepheus load --help)" x
    | x :: r -> pos := x :: !pos; go r
    | [] -> ()
  in
  go args;
  match List.rev !pos with
  | [] | [ _ ] -> prerr_string load_help; exit 2
  | dir :: files ->
    let db = open_db dir in
    let code = ref 0 in
    (try
       let vo = match Rdf_map.setup db with Ok vo -> vo | Error e -> die "%s: %s" dir (message e) in
       if !reason then (match define db (Owl.rl vo.o @ Rdf_map.rules (view db) vo) with Ok _ -> () | Error e -> die "%s: the rules: %s" dir (message e));
       List.iter
         (fun file ->
           if !code = 0 then begin
             let decompress, inner = compression file in
             let syntax = match !format, Rdf.syntax_of_file inner with Some s, _ | None, Some s -> s | None, None -> die "%s: --format nt|nq|ttl|trig|xml|jsonld (its name says none)" file in
             let base = match !base with Some b -> b | None -> "file://" ^ (if Filename.is_relative file then Filename.concat (Sys.getcwd ()) file else file) in
             let opt = { (Rdf_load.default syntax) with base; graphs = !graphs; group = !group; scope = !scope; again = !again; why = "cepheus load " ^ Filename.basename file } in
             let result =
               match decompress with
               | None -> Rdf_load.load_file db vo opt file
               | Some argv -> Rdf_load.load_command db vo opt ~file argv
             in
             let say (r : Rdf_load.report) =
               if not !quiet then
                 if r.already then Printf.eprintf "cepheus: %s is in the database whole already (--again to load it again)\n%!" file
                 else
                   Printf.eprintf "cepheus: %s: %s triples in %d groups%s, %s things and %s properties made, in %.2f s (%s triples/s)\n%!" file (count r.triples)
                     (List.length r.groups) (if r.resumed > 0 then Printf.sprintf " (resumed at byte %s)" (count r.resumed) else "") (count r.things)
                     (count r.properties) r.seconds (count (int_of_float (float r.triples /. Float.max r.seconds 1e-6)))
             in
             match result with
             | Ok r -> say r
             | Error (e, r) ->
               Printf.eprintf "cepheus: %s: %s; written before it: %s triples%s\n%!" file (Rdf_load.error_message e) (count r.triples)
                 (match r.groups with [] -> "" | g :: _ -> Printf.sprintf ", up to group %d (run the load again to go on after the fix)" g);
               code := 1
           end)
         files;
       if !code = 0 then
         match Rdf_owl.map db vo with
         | Ok rep ->
           if not !quiet then begin
             if rep.written > 0 || rep.made > 0 then Printf.eprintf "cepheus: OWL: %s facts of lists, chains and pairs written, %s properties made\n%!" (count rep.written) (count rep.made);
             List.iter (fun l -> Printf.eprintf "cepheus: OWL, not reasoned: %s\n%!" l) (Rdf_owl.report_lines rep)
           end
         | Error e -> Printf.eprintf "cepheus: OWL's last step: %s\n%!" (message e); code := 1
     with e -> close db; raise e);
    close db;
    exit !code

let dump args =
  let format = ref Rdf.Nquads and derived = ref false and pos = ref [] in
  let rec go = function
    | ("--help" | "-h") :: _ -> print_string dump_help; exit 0
    | "--format" :: f :: r -> format := syntax_of f; go r
    | "--derived" :: r -> derived := true; go r
    | x :: _ when String.length x > 1 && x.[0] = '-' -> die "unknown option %s (cepheus dump --help)" x
    | x :: r -> pos := x :: !pos; go r
    | [] -> ()
  in
  go args;
  match List.rev !pos with
  | [ dir ] ->
    if not (Sys.file_exists dir) then die "%s: no database there" dir;
    let db = open_db dir in
    if property (view db) "rdf/iri" = None then (close db; die "%s: the database holds no RDF (cepheus load writes it)" dir);
    let code =
      match Rdf_map.setup db with
      | Error e -> prerr_endline ("cepheus: " ^ dir ^ ": " ^ message e); 2
      | Ok vo -> (
        let t0 = Unix.gettimeofday () in
        let v = view db in
        match Rdf_dump.dump ~derived:!derived v vo (Rdf_out.writer !format print_string) with
        | st ->
          flush stdout;
          Printf.eprintf "cepheus: %s at group %d: %s quads of %s subjects, as %s, in %.2f s\n%!" dir (group v) (count st.quads) (count st.subjects)
            (Rdf.syntax_name !format) (Unix.gettimeofday () -. t0);
          0
        | exception Rdf_out.Unwritable m -> prerr_endline ("cepheus: " ^ m); 1)
    in
    close db;
    exit code
  | _ -> prerr_string dump_help; exit 2

let main cmd args = if cmd = "load" then load args else dump args
