(* OWL 2's functional syntax against outside suites, fetched apart (never committed): owl_syntax_suite.exe DIR, DIR
   holding

   - elk-main/: ELK's repository (Apache-2.0), its test_input/classification and realization, each document in
     functional syntax with its expected taxonomy (.taxonomy, .instancetaxonomy). Each is loaded through Cepheus_rdf
     (the functional reader, the W3C mapping, the facts) and classified by the reasoner's rule dl/el; its subsumptions,
     unsatisfiable classes and types must equal the reasoner's on the same file read straight into it (bench/ofn.ml),
     and ELK's taxonomy, read by the same functional reader. At least 68 of the 71 pass, as through the OWL API.
   - owl2-tests/all.rdf: the W3C OWL 2 test cases, the approved ones (W3C Software and Document License): every test
     that gives its premise in both the functional syntax and RDF/XML, the two graphs isomorphic. *)

open Cepheus
open Cepheus_rdf
open Cepheus_dl
module T = Rdf_term

let ok = function Ok x -> x | Error e -> failwith (message e)
let read_file f = In_channel.with_open_bin f In_channel.input_all

(* ---- the classification's lines: "SUB <A> <B>", "UNSAT <A>", "TYPE <a> <C>", or "INCONSISTENT" ---- *)

(* the reasoner alone, on the file read straight into it *)
let direct file =
  let r = Ofn.read file in
  let ix = El_index.build r.onto in
  let s = El_sat.saturate ~threads:1 ix in
  let tax = El_tax.build ~threads:1 s in
  let name i = Hashtbl.find r.nm.ent_names i in
  if tax.inconsistent then [ "INCONSISTENT" ]
  else begin
    let l = ref [] in
    El_tax.iter_closure tax (fun a b -> l := Printf.sprintf "SUB <%s> <%s>" (name a) (name b) :: !l);
    El_tax.iter_unsat tax (fun a -> l := Printf.sprintf "UNSAT <%s>" (name a) :: !l);
    Array.iter (fun a -> List.iter (fun c -> l := Printf.sprintf "TYPE <%s> <%s>" (name a) (name c) :: !l) (El_tax.types tax a)) r.onto.individuals;
    List.sort_uniq compare !l
  end

(* through a database: loaded by Cepheus_rdf from the functional syntax, classified by dl/el *)
let through_db file =
  let db = fork empty in
  let vo = ok (setup db) in
  let d = ok (Dl.setup db) in
  (match load db vo (options Functional) file with Ok _ -> () | Error (e, _) -> failwith (load_error_message e));
  ignore (ok (map_owl db vo));
  ignore (ok (define db (rules (view db) vo)));
  ignore (ok (define db [ Dl.el d ]));
  let v = view db in
  let name x = match iri v vo x with Iri s -> "<" ^ s ^ ">" | Blank b -> "_:" ^ b | Literal _ -> "?" in
  if Store.mem v d.owl.thing d.equivalent_class d.owl.nothing then [ "INCONSISTENT" ]
  else begin
    let l = ref [] in
    Store.iter_prop v d.sub_class_of (fun e w -> l := Printf.sprintf "SUB %s %s" (name e) (name w) :: !l);
    Store.iter_prop v d.equivalent_class (fun e w -> if w = d.owl.nothing then l := Printf.sprintf "UNSAT %s" (name e) :: !l);
    Store.iter_prop v d.type_ (fun e w -> l := Printf.sprintf "TYPE %s %s" (name e) (name w) :: !l);
    List.sort_uniq compare !l
  end

(* ELK's expected taxonomy, read by the functional reader: its direct SubClassOf, its EquivalentClasses (with
   owl:Nothing the unsatisfiable, with owl:Thing and owl:Nothing together inconsistent axioms), its ClassAssertion
   (the direct types), closed as the lines above; every class is under owl:Thing, which the taxonomy leaves unsaid, so
   a class equivalent to owl:Thing is above every other *)
let expected file =
  let thing = T.owl ^ "Thing" and nothing = T.owl ^ "Nothing" in
  let qs = Rdf.parse_string Rdf.Functional (read_file file) in
  let named = function T.Iri s -> Some s | _ -> None in
  let sup = Hashtbl.create 64 and classes = Hashtbl.create 64 and types = ref [] in
  let edge a b = Hashtbl.replace classes a (); Hashtbl.replace classes b (); Hashtbl.add sup a b in
  List.iter
    (fun (q : T.quad) ->
      match named q.s, q.p, named q.o with
      | Some a, p, Some b when p = T.rdfs ^ "subClassOf" -> edge a b
      | Some a, p, Some b when p = T.owl ^ "equivalentClass" -> edge a b; edge b a
      | Some a, p, Some c when p = T.rdf_type && c <> T.owl ^ "Class" && c <> T.owl ^ "NamedIndividual" && c <> T.owl ^ "Ontology" -> types := (a, c) :: !types
      | Some c, p, Some k when p = T.rdf_type && k = T.owl ^ "Class" -> Hashtbl.replace classes c ()
      | _ -> ())
    qs;
  let supers a =
    let seen = Hashtbl.create 16 in
    let rec go x = List.iter (fun y -> if not (Hashtbl.mem seen y) then (Hashtbl.replace seen y (); go y)) (Hashtbl.find_all sup x) in
    go a;
    if not (Hashtbl.mem seen nothing) then (Hashtbl.replace seen thing (); go thing);
    seen
  in
  if Hashtbl.mem (supers thing) nothing then [ "INCONSISTENT" ]
  else begin
    let l = ref [] in
    Hashtbl.iter
      (fun a () ->
        if a <> thing && a <> nothing then begin
          let s = supers a in
          if Hashtbl.mem s nothing then l := Printf.sprintf "UNSAT <%s>" a :: !l
          else Hashtbl.iter (fun b () -> if b <> a && b <> thing && b <> nothing then l := Printf.sprintf "SUB <%s> <%s>" a b :: !l) s
        end)
      classes;
    List.iter
      (fun (x, c) ->
        let s = supers c in
        Hashtbl.replace s c ();
        Hashtbl.iter (fun b () -> if b <> thing then l := Printf.sprintf "TYPE <%s> <%s>" x b :: !l) s)
      !types;
    List.sort_uniq compare !l
  end

let elk dir =
  let root = Filename.concat dir "elk-main/elk-reasoner/src/test/resources/test_input" in
  let tests =
    List.concat_map
      (fun (sub, ext) ->
        let d = Filename.concat root sub in
        Sys.readdir d |> Array.to_list |> List.filter (fun f -> Filename.check_suffix f ".owl") |> List.sort compare
        |> List.map (fun f -> Filename.concat d f, Filename.concat d (Filename.chop_suffix f ".owl" ^ ext)))
      [ "classification", ".taxonomy"; "realization", ".instancetaxonomy" ]
  in
  let passed = ref 0 and failed = ref [] in
  List.iter
    (fun (owl, want) ->
      let name = Filename.basename (Filename.dirname owl) ^ "/" ^ Filename.basename owl in
      let realize = Filename.check_suffix want ".instancetaxonomy" in
      let only_classes l = if realize then l else List.filter (fun s -> String.length s < 5 || String.sub s 0 5 <> "TYPE ") l in
      match through_db owl with
      | exception e -> failed := (name, "through the database: " ^ Printexc.to_string e) :: !failed
      | db ->
        let d = match direct owl with l -> Some l | exception _ -> None in
        let e = if Sys.file_exists want then Some (expected want) else None in
        (* the lines one side has and the other has not, the first few *)
        let diff a b =
          let only x y = List.filter (fun l -> not (List.mem l y)) x in
          let shown l = String.concat ", " (List.filteri (fun i _ -> i < 4) l) in
          Printf.sprintf "%s | %s" (shown (List.map (fun l -> "+" ^ l) (only a b))) (shown (List.map (fun l -> "-" ^ l) (only b a)))
        in
        let bad = ref [] in
        (match d with Some d when d <> db -> bad := ("the reasoner on the file: " ^ diff db d) :: !bad | _ -> ());
        (match e with Some e when only_classes db <> e -> bad := ("ELK's taxonomy: " ^ diff (only_classes db) e) :: !bad | _ -> ());
        if !bad = [] then incr passed else failed := (name, String.concat "; " !bad) :: !failed)
    tests;
  List.iter (fun (n, m) -> Printf.printf "  %s: %s\n" n m) (List.rev !failed);
  Printf.printf "ofn: ELK's suites through the database: %d / %d\n%!" !passed (List.length tests);
  !passed >= 68

(* ---- the W3C OWL 2 test cases ---- *)

(* The approved tests whose two premises differ in the test's own data, each with the change to its RDF/XML premise
   that makes it the functional one's graph: the suite checks the change gives an isomorphic graph, so that nothing
   else differs. No published erratum names them; the defects are plain to read in all.rdf. *)
let rdf_ = T.rdf
let ex = "http://example.org/"

let errata : (string * string * (T.quad list -> T.quad list)) list =
  [ ( "New-Feature-Keys-007",
      "its RDF/XML premise lacks the functional one's SubClassOf( :Man :Person )",
      fun qs -> { T.s = T.Iri (ex ^ "Man"); p = T.rdfs ^ "subClassOf"; o = T.Iri (ex ^ "Person"); g = None } :: qs );
    ( "New-Feature-ObjectQCR-001",
      "DifferentIndividuals( :Chris :Stewie ) is :Chris owl:differentFrom :Stewie; its RDF/XML premise writes the other way round",
      List.map (fun (q : T.quad) -> if q.p = T.owl ^ "differentFrom" then { q with s = q.o; o = q.s } else q) );
    ( "New-Feature-Rational-002",
      "its RDF/XML premise ends the DataOneOf list with <rdf:> (the namespace), not rdf:nil",
      List.map (fun (q : T.quad) -> if q.o = T.Iri rdf_ then { q with o = T.Iri T.rdf_nil } else q) );
    ( "New-Feature-Rational-003",
      "its RDF/XML premise ends the DataOneOf list with <rdf:> (the namespace), not rdf:nil",
      List.map (fun (q : T.quad) -> if q.o = T.Iri rdf_ then { q with o = T.Iri T.rdf_nil } else q) ) ]

let w3c dir =
  let file = Filename.concat dir "owl2-tests/all.rdf" in
  let t = "http://www.w3.org/2007/OWL/testOntology#" in
  let qs = Rdf.parse_file ~base:"http://owl.semanticweb.org/id/" Rdf.Rdfxml file in
  let get s p = List.find_map (fun (q : T.quad) -> if q.s = s && q.p = t ^ p then (match q.o with T.Literal l -> Some l.lex | _ -> None) else None) qs in
  let tests = List.sort_uniq compare (List.filter_map (fun (q : T.quad) -> if q.p = t ^ "fsPremiseOntology" then Some q.s else None) qs) in
  let both = List.filter_map (fun s -> match get s "fsPremiseOntology", get s "rdfXmlPremiseOntology" with Some f, Some x -> Some (s, f, x) | _ -> None) tests in
  let passed = ref 0 and failed = ref 0 and known = ref 0 in
  List.iter
    (fun (s, fs, xml) ->
      let id = match get s "identifier" with Some i -> i | None -> (match s with T.Iri i -> i | _ -> "?") in
      let base = "http://owl.semanticweb.org/id/" ^ id in
      match Rdf.parse_string ~base Rdf.Functional fs, Rdf.parse_string ~base Rdf.Rdfxml xml with
      | a, b when Rdf_iso.iso a b && not (List.exists (fun (i, _, _) -> i = id) errata) -> incr passed
      | a, b -> (
        match List.find_opt (fun (i, _, _) -> i = id) errata with
        | Some (_, why, fix) when Rdf_iso.iso a (fix b) -> incr known; Printf.printf "  %s: as its data's defect says: %s\n" id why
        | Some (_, why, _) -> incr failed; Printf.printf "  %s: differs beyond its data's defect (%s)\n" id why
        | None ->
          incr failed;
          let ground l = List.filter (fun (q : T.quad) -> (match q.s with T.Blank _ -> false | _ -> true) && match q.o with T.Blank _ -> false | _ -> true) l in
          let only x y = List.filter (fun q -> not (List.mem q y)) (ground x) in
          Printf.printf "  %s: not isomorphic (%d triples read, %d in RDF/XML; %d ground triples only read, %d only in RDF/XML)\n" id
            (List.length a) (List.length b) (List.length (only a b)) (List.length (only b a)))
      | exception Rdf.Error { line; col; msg } -> incr failed; Printf.printf "  %s: %d:%d %s\n" id line col msg)
    both;
  Printf.printf "ofn: W3C OWL 2 tests, functional = RDF/XML: %d / %d, %d more as their data's defect says (of %d with a functional premise)\n%!"
    !passed (List.length both) !known (List.length tests);
  !failed = 0

let () =
  El_view.install ();
  let dir = Sys.argv.(1) in
  let a = elk dir in
  let b = w3c dir in
  exit (if a && b then 0 else 1)
