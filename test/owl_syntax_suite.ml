(* OWL 2's functional syntax and OWL/XML against outside suites, fetched by tools/owl-suites.sh (never committed):
   owl_syntax_suite.exe DIR, DIR holding

   - elk-main/: ELK's repository (Apache-2.0), its test_input/classification and realization, each document in
     functional syntax with its expected taxonomy (.taxonomy, .instancetaxonomy). Each is loaded through Cepheus_rdf
     (the functional reader, the W3C mapping, the facts) and classified by the reasoner's rule dl/el; its subsumptions,
     unsatisfiable classes and types must equal the reasoner's on the same file read straight into it (bench/ofn.ml),
     and ELK's taxonomy, read by the same functional reader. At least 68 of the 71 pass, as through the OWL API.
   - owl2-tests/all.rdf: the W3C OWL 2 test cases, the approved ones (W3C Software and Document License): every test
     that gives its premise in both the functional syntax and RDF/XML, the two graphs isomorphic. No approved test
     gives an OWL/XML premise.
   - owl2-primer/primer.html: the W3C OWL 2 Primer (Second Edition, 2012), whose 58 examples and complete sample
     document are each written in the functional syntax and OWL/XML (and RDF/XML, Turtle, Manchester): each
     example's two texts read to isomorphic graphs. The page's RDF/XML of the complete document is no copy of its
     functional text (other axioms, declarations missing), so it is not compared; functional = RDF/XML is the W3C
     tests' check above. *)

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

(* ---- the W3C OWL 2 Primer: each example in OWL/XML and the functional syntax ---- *)

(* the page's examples, in its order: for each syntax (the class of the example's block), the text of its <pre>,
   tags taken out and entities read (&nbsp; is a space: the page indents with it) *)
let primer_examples html cls =
  let find_from i s = Rdf_util.find_sub (String.sub html i (String.length html - i)) s |> Option.map (( + ) i) in
  let unescape t =
    let b = Buffer.create (String.length t) in
    let n = String.length t in
    let rec go i =
      if i < n then
        if t.[i] = '<' then (match String.index_from_opt t i '>' with Some j -> go (j + 1) | None -> ())
        else if t.[i] = '&' then (
          match String.index_from_opt t i ';' with
          | Some j when j - i < 10 ->
            (match String.sub t (i + 1) (j - i - 1) with
             | "lt" -> Buffer.add_char b '<' | "gt" -> Buffer.add_char b '>' | "amp" -> Buffer.add_char b '&'
             | "quot" -> Buffer.add_char b '"' | "nbsp" -> Buffer.add_char b ' '
             | e -> Buffer.add_string b ("&" ^ e ^ ";"));
            go (j + 1)
          | _ -> Buffer.add_char b '&'; go (i + 1))
        else (Buffer.add_char b t.[i]; go (i + 1))
    in
    go 0;
    Buffer.contents b
  in
  let rec go i acc =
    match find_from i ("<div class=\"" ^ cls ^ "\">") with
    | None -> List.rev acc
    | Some k -> (
      match find_from k "<pre" with
      | None -> List.rev acc
      | Some p ->
        let a = String.index_from html p '>' + 1 in
        let e = Option.get (find_from a "</pre>") in
        go e (unescape (String.sub html a (e - a)) :: acc))
  in
  go 0 []

(* the members of an RDF list in sorted order when the list stands for a set of IRIs or literals: every n-ary axiom
   and expression of OWL 2 holds a set (structural specification, section 9), but for property chains and the
   properties of an n-ary data restriction, which are sequences; so a text that lists them in another order writes the
   same axiom, where the mapping keeps the order written *)
let canon_lists (qs : T.quad list) =
  let first = Hashtbl.create 64 and rest = Hashtbl.create 64 and is_rest = Hashtbl.create 64 and seq = Hashtbl.create 16 in
  List.iter
    (fun (q : T.quad) ->
      if q.p = T.rdf_first then Hashtbl.replace first q.s q.o
      else if q.p = T.rdf_rest then (Hashtbl.replace rest q.s q.o; Hashtbl.replace is_rest q.o ())
      else if q.p = T.owl ^ "propertyChainAxiom" || q.p = T.owl ^ "onProperties" then Hashtbl.replace seq q.o ())
    qs;
  let ground = function T.Blank _ -> false | _ -> true in
  let sorted = Hashtbl.create 64 in
  Hashtbl.iter
    (fun node _ ->
      if not (Hashtbl.mem is_rest node || Hashtbl.mem seq node) then begin
        let rec cells n acc =
          match Hashtbl.find_opt first n with
          | Some x -> (match Hashtbl.find_opt rest n with Some r -> cells r ((n, x) :: acc) | None -> (n, x) :: acc)
          | None -> acc
        in
        let cs = List.rev (cells node []) in
        if List.for_all (fun (_, x) -> ground x) cs then List.iter2 (fun (n, _) x -> Hashtbl.replace sorted n x) cs (List.sort compare (List.map snd cs))
      end)
    first;
  List.map (fun (q : T.quad) -> if q.p = T.rdf_first then (match Hashtbl.find_opt sorted q.s with Some x -> { q with o = x } | None -> q) else q) qs

(* The Primer's examples whose texts differ in the page itself, each with the changes that make the one text the
   other's: the changes are made (each text once in its example), then the graphs must be isomorphic, so that nothing
   else differs *)
let quoted = `Owx, ">\"States that every man is a person.\"<", ">States that every man is a person.<"

let primer_errata =
  [ 22, "its OWL/XML names the class Happy where the functional syntax names HappyPerson", [ `Owx, "IRI=\"Happy\"/>", "IRI=\"HappyPerson\"/>" ];
    49, "its OWL/XML writes the comment's quotes inside the literal", [ quoted ];
    ( 59,
      "its functional text does not declare Meg a NamedIndividual as its OWL/XML does; its OWL/XML writes the comment's quotes inside the literal, and the hasUncle chain twice (the same axiom, but its triples twice, with blank nodes of their own)",
      [ `Fss, "Declaration( NamedIndividual( :John ) )", "Declaration( NamedIndividual( :John ) ) Declaration( NamedIndividual( :Meg ) )"; quoted;
        `Owx, "   <SubObjectPropertyOf>\n     <ObjectPropertyChain>\n       <ObjectProperty IRI=\"hasFather\"/>\n       <ObjectProperty IRI=\"hasBrother\"/>\n     </ObjectPropertyChain>\n     <ObjectProperty IRI=\"hasUncle\"/>\n   </SubObjectPropertyOf>\n   <SubObjectPropertyOf>\n     <ObjectPropertyChain>\n       <ObjectProperty IRI=\"hasFather\"/>\n       <ObjectProperty IRI=\"hasBrother\"/>\n     </ObjectPropertyChain>\n     <ObjectProperty IRI=\"hasUncle\"/>\n   </SubObjectPropertyOf>\n", "   <SubObjectPropertyOf>\n     <ObjectPropertyChain>\n       <ObjectProperty IRI=\"hasFather\"/>\n       <ObjectProperty IRI=\"hasBrother\"/>\n     </ObjectPropertyChain>\n     <ObjectProperty IRI=\"hasUncle\"/>\n   </SubObjectPropertyOf>\n" ] ) ]

let primer dir =
  let file = Filename.concat dir "owl2-primer/primer.html" in
  let html = read_file file in
  let fss = primer_examples html "fssyntax" and owx = primer_examples html "owlxml" in
  let base = "http://example.com/owl/families/" in
  (* an example alone: in a document of the Primer's prefixes; the complete one as it is *)
  let whole_fss t =
    if Rdf_util.find_sub t "Ontology(" <> None then t
    else "Prefix(:=<" ^ base ^ ">)\nPrefix(otherOnt:=<http://example.org/otherOntologies/families/>)\nOntology(<http://example.com/owl/families>\n" ^ t ^ "\n)\n"
  in
  let whole_owx t =
    if Rdf_util.find_sub t "<Ontology" <> None then t
    else
      "<!DOCTYPE Ontology [ <!ENTITY xsd \"http://www.w3.org/2001/XMLSchema#\"> <!ENTITY rdfs \"http://www.w3.org/2000/01/rdf-schema#\"> ]>\n\
       <Ontology xmlns=\"http://www.w3.org/2002/07/owl#\" xml:base=\"" ^ base ^ "\" ontologyIRI=\"http://example.com/owl/families\">\n"
      ^ (if Rdf_util.find_sub t "<Prefix" <> None then "" else "<Prefix name=\"otherOnt\" IRI=\"http://example.org/otherOntologies/families/\"/>\n")
      ^ t ^ "\n</Ontology>\n"
  in
  let passed = ref 0 and failed = ref 0 and skipped = ref 0 and known = ref 0 and rewritten = ref 0 in
  let read name syntax t =
    match Rdf.parse_string ~base syntax t with q -> Ok (canon_lists q) | exception Rdf.Error { line; col; msg } -> Error (Printf.sprintf "%s %d:%d %s" name line col msg)
  in
  let change t a b =
    match Rdf_util.find_sub t a with
    | Some i when Rdf_util.find_sub (String.sub t (i + 1) (String.length t - i - 1)) a = None ->
      String.sub t 0 i ^ b ^ String.sub t (i + String.length a) (String.length t - i - String.length a)
    | _ -> "the erratum's text is not once in the example"
  in
  let show l =
    let buf = Buffer.create 256 in
    let w = Rdf_out.writer Rdf.Ntriples (Buffer.add_string buf) in
    List.iter w.quad l;
    w.finish ();
    Buffer.contents buf
  in
  List.iteri
    (fun i (f, x) ->
      let k = i + 1 in
      let erratum = List.find_opt (fun (e, _, _) -> e = k) primer_errata in
      let f, x =
        List.fold_left
          (fun (f, x) -> function `Fss, a, b -> change f a b, x | `Owx, a, b -> f, change x a b)
          (f, x) (match erratum with Some (_, _, cs) -> cs | None -> [])
      in
      (* the page's outlines of a document ("...") are not documents *)
      if Rdf_util.find_sub f "..." <> None then incr skipped
      else begin
        (* its OWL/XML read, written by us and read again: the same axioms *)
        (match Rdf_owx.document ~base (Rdf_src.of_string (whole_owx x)) with
         | o -> (
           match Rdf_owx.document (Rdf_src.of_string (Owl_canon.owx_text o)) with
           | back when Owl_canon.same_owx o back -> incr rewritten
           | _ -> incr failed; Printf.printf "  example %d: its OWL/XML written again reads to other axioms\n" k
           | exception Rdf.Error { msg; _ } -> incr failed; Printf.printf "  example %d: its OWL/XML written again does not read: %s\n" k msg)
         | exception Rdf.Error _ -> ());
        match read "functional" Rdf.Functional (whole_fss f), read "OWL/XML" Rdf.Owlxml (whole_owx x) with
        | Error m, _ | _, Error m -> incr failed; Printf.printf "  example %d: %s\n" k m
        | Ok a, Ok b when Rdf_iso.iso a b -> (
          match erratum with
          | Some (_, why, _) -> incr known; Printf.printf "  example %d: as the page's defect says: %s\n" k why
          | None -> incr passed)
        | Ok a, Ok b ->
          incr failed;
          let ground l = List.filter (fun (q : T.quad) -> (match q.s with T.Blank _ -> false | _ -> true) && match q.o with T.Blank _ -> false | _ -> true) l in
          let only x y = List.filter (fun q -> not (List.mem q y)) (ground x) in
          Printf.printf "  example %d: OWL/XML %d triples, functional %d; ground triples only in OWL/XML:\n%s  only in the functional text:\n%s" k
            (List.length b) (List.length a) (show (only b a)) (show (only a b))
      end)
    (List.combine fss owx);
  Printf.printf "owx-out: the W3C OWL 2 Primer's OWL/XML read, written by us and read again: %d / %d\n%!" !rewritten (List.length fss - !skipped);
  Printf.printf "owx: the W3C OWL 2 Primer, OWL/XML = functional: %d / %d, %d more as the page's defect says (%d outlines skipped)\n%!" !passed
    (List.length fss - !skipped) !known !skipped;
  !failed = 0

(* ---- the way back: each functional input through the database, the functional dump, and read again ---- *)

module O = Owl_struct

(* a document loaded whole into a database (as the server loads it: its record gives the header), dumped in the
   functional syntax *)
let through_dump ~base doc =
  let db = fork empty in
  let vo = ok (setup db) in
  let digest = String.sub (Digest.BLAKE128.to_hex (Digest.BLAKE128.string doc)) 0 16 in
  (match
     Rdf_load.load_document_via (Rdf_map.backend db) vo { (Rdf_load.default Rdf.Functional) with base } ~digest ~size:(String.length doc) (Rdf_src.of_string doc)
   with
   | Ok _ -> ()
   | Error (e, _) -> failwith ("the load: " ^ Rdf_load.error_message e));
  let v = view db in
  let b = Buffer.create 65536 in
  ignore (Rdf_dump.dump v vo (Rdf_out.writer ?header:(Rdf_load.document_header v vo) Rdf.Functional (Buffer.add_string b)));
  Buffer.contents b

let triples_of axs =
  let l = ref [] and n = ref 0 in
  List.iter (O.to_triples ~quad:(fun q -> l := q :: !l) ~blank:(fun () -> incr n; T.Blank ("#" ^ string_of_int !n))) axs;
  !l

(* two documents' headers equal, their axioms the same up to the names of anonymous individuals (the database names
   its blank nodes) and the lexical forms of typed literals (the database keeps a value, given back in its canonical
   form): as many, in the canonical form, their triples isomorphic *)
let same_document (a : O.ontology) (b : O.ontology) =
  Owl_canon.literal_form := Cepheus_rdf_base.Rdf_kinds.canonical;
  let ca = Owl_canon.canon_document a and cb = Owl_canon.canon_document b in
  a.iri = b.iri && a.version = b.version
  && List.sort compare a.imports = List.sort compare b.imports
  && Owl_canon.c_anns a.annotations = Owl_canon.c_anns b.annotations
  && List.length ca = List.length cb
  && (ca = cb || Rdf_iso.iso (triples_of ca) (triples_of cb))

let px = [ "owl", T.owl; "xsd", T.xsd; "rdfs", T.rdfs; "rdf", T.rdf ]

let round_trip ?(base = "") name doc =
  match Rdf_ofn.document ~base (Rdf_src.of_string doc) with
  | exception Rdf.Error { line; col; msg } -> Error (Printf.sprintf "%s: not read: %d:%d %s" name line col msg)
  | o -> (
    match through_dump ~base doc with
    | exception Rdf_out.Unwritable m -> Error (name ^ ": the dump: " ^ m)
    | exception Failure m -> Error (name ^ ": " ^ m)
    | text -> (
      match Rdf_ofn.document (Rdf_src.of_string text) with
      | exception Rdf.Error { line; col; msg } -> Error (Printf.sprintf "%s: the dump does not read: %d:%d %s" name line col msg)
      | back when same_document o back -> Ok ()
      | back ->
        Owl_canon.literal_form := Cepheus_rdf_base.Rdf_kinds.canonical;
        let ca = Owl_canon.canon_document o and cb = Owl_canon.canon_document back in
        let only x y = List.filter (fun a -> not (List.mem a y)) x in
        let shown l = String.concat " " (List.filteri (fun i _ -> i < 3) (List.map (O.print_axiom px) l)) in
        Error (Printf.sprintf "%s: %d axioms, %d read back; only given: %s | only read back: %s" name (List.length ca) (List.length cb) (shown (only ca cb)) (shown (only cb ca)))))

(* ELK's functional inputs, and the W3C tests' functional documents (premises, conclusions, non-conclusions): their
   names, bases and texts *)
let elk_inputs dir =
  let root = Filename.concat dir "elk-main/elk-reasoner/src/test/resources/test_input" in
  List.concat_map
      (fun sub ->
        let d = Filename.concat root sub in
        Sys.readdir d |> Array.to_list |> List.filter (fun f -> Filename.check_suffix f ".owl") |> List.sort compare
        |> List.map (fun f -> sub ^ "/" ^ f, "", read_file (Filename.concat d f)))
      [ "classification"; "realization" ]

let w3c_inputs dir =
  let t = "http://www.w3.org/2007/OWL/testOntology#" in
  let qs = Rdf.parse_file ~base:"http://owl.semanticweb.org/id/" Rdf.Rdfxml (Filename.concat dir "owl2-tests/all.rdf") in
  List.filter_map
      (fun (q : T.quad) ->
        match q.o with
        | T.Literal l when List.mem q.p (List.map (( ^ ) t) [ "fsPremiseOntology"; "fsConclusionOntology"; "fsNonConclusionOntology" ]) ->
          let id =
            List.find_map (fun (q' : T.quad) -> if q'.s = q.s && q'.p = t ^ "identifier" then (match q'.o with T.Literal l -> Some l.lex | _ -> None) else None) qs
            |> Option.value ~default:"?"
          in
          let part = String.sub q.p (String.length t + 2) (String.length q.p - String.length t - 2 - String.length "Ontology") in
          Some (id ^ " (" ^ part ^ ")", "http://owl.semanticweb.org/id/" ^ id, l.lex)
        | _ -> None)
      qs
    |> List.sort compare

let round_trips dir =
  let elk = elk_inputs dir and w3c = w3c_inputs dir in
  let run label docs =
    let passed = ref 0 in
    List.iter (fun (name, base, doc) -> match round_trip ~base name doc with Ok () -> incr passed | Error m -> Printf.printf "  %s\n" m) docs;
    Printf.printf "ofn: %s functional inputs through the database and the functional dump: %d / %d\n%!" label !passed (List.length docs);
    !passed, List.length docs
  in
  let a = run "ELK's" elk and b = run "the W3C tests'" w3c in
  a, b

(* ---- OWL/XML written: each functional input read, written in OWL/XML and read again; the W3C tests' triples ---- *)

let owx_out dir =
  let run label docs =
    let passed = ref 0 in
    List.iter
      (fun (name, base, doc) ->
        match Rdf_ofn.document ~base (Rdf_src.of_string doc) with
        | exception Rdf.Error { line; col; msg } -> Printf.printf "  %s: not read: %d:%d %s\n" name line col msg
        | o -> (
          match Owl_canon.owx_text o with
          | exception O.Unprintable m -> Printf.printf "  %s: not written: %s\n" name m
          | text -> (
            match Rdf_owx.document (Rdf_src.of_string text) with
            | back when Owl_canon.same_owx o back -> incr passed
            | _ -> Printf.printf "  %s: read back other axioms\n" name
            | exception Rdf.Error { line; col; msg } -> Printf.printf "  %s: what we wrote does not read: %d:%d %s\n" name line col msg)))
      docs;
    Printf.printf "owx-out: %s functional inputs read, written in OWL/XML and read again: %d / %d\n%!" label !passed (List.length docs);
    !passed = List.length docs
  in
  let a = run "ELK's" (elk_inputs dir) and b = run "the W3C tests'" (w3c_inputs dir) in
  (* the W3C tests with a functional and an RDF/XML premise: the triples of the OWL/XML we write from the first are the
     second's, but for their data's known defects *)
  let file = Filename.concat dir "owl2-tests/all.rdf" in
  let t = "http://www.w3.org/2007/OWL/testOntology#" in
  let qs = Rdf.parse_file ~base:"http://owl.semanticweb.org/id/" Rdf.Rdfxml file in
  let get s p = List.find_map (fun (q : T.quad) -> if q.s = s && q.p = t ^ p then (match q.o with T.Literal l -> Some l.lex | _ -> None) else None) qs in
  let tests = List.sort_uniq compare (List.filter_map (fun (q : T.quad) -> if q.p = t ^ "fsPremiseOntology" then Some q.s else None) qs) in
  let both = List.filter_map (fun s -> match get s "fsPremiseOntology", get s "rdfXmlPremiseOntology" with Some f, Some x -> Some (s, f, x) | _ -> None) tests in
  let passed = ref 0 and known = ref 0 and failed = ref 0 in
  List.iter
    (fun (s, fs, xml) ->
      let id = match get s "identifier" with Some i -> i | None -> "?" in
      let base = "http://owl.semanticweb.org/id/" ^ id in
      match Rdf.parse_string Rdf.Owlxml (Owl_canon.owx_text (Rdf_ofn.document ~base (Rdf_src.of_string fs))), Rdf.parse_string ~base Rdf.Rdfxml xml with
      | a, b when Rdf_iso.iso a b && not (List.exists (fun (i, _, _) -> i = id) errata) -> incr passed
      | a, b -> (
        match List.find_opt (fun (i, _, _) -> i = id) errata with
        | Some (_, _, fix) when Rdf_iso.iso a (fix b) -> incr known
        | _ -> incr failed; Printf.printf "  %s: the OWL/XML written is not the RDF/XML premise\n" id)
      | exception Rdf.Error { line; col; msg } -> incr failed; Printf.printf "  %s: %d:%d %s\n" id line col msg
      | exception O.Unprintable m -> incr failed; Printf.printf "  %s: not written: %s\n" id m)
    both;
  Printf.printf "owx-out: the W3C tests' functional premises written in OWL/XML = their RDF/XML premises: %d / %d, %d more as their data's defect says\n%!"
    !passed (List.length both) !known;
  a && b && !failed = 0

(* ---- ⊥-modules on ELK's inputs: random signatures, each module classified alone ---- *)

(* the classification's lines of a database classified by dl/el, those about [sigma]'s classes: SUB between two of
   them, UNSAT of one, or INCONSISTENT. Each class of [sigma] is named by the tautology C ⊑ owl:Thing, as the reasoner
   classifies the classes an axiom names and a module may hold one only by its declaration *)
let classified ~sigma syntax text =
  let db = fork empty in
  let vo = ok (setup db) in
  let d = ok (Dl.setup db) in
  let load syntax text =
    match Rdf_load.load_string db vo (Rdf_load.default syntax) text with Ok _ -> () | Error (e, _) -> failwith (Rdf_load.error_message e)
  in
  load syntax text;
  load Rdf.Ntriples (String.concat "" (List.map (fun c -> Printf.sprintf "<%s> <%ssubClassOf> <%sThing> .\n" c T.rdfs T.owl) sigma));
  ignore (ok (map_owl db vo));
  ignore (ok (define db (rules (view db) vo)));
  ignore (ok (define db [ Dl.el d ]));
  let v = view db in
  let named x = match iri v vo x with Iri s when List.mem s sigma -> Some s | _ -> None in
  if Store.mem v d.owl.thing d.equivalent_class d.owl.nothing then [ "INCONSISTENT" ]
  else begin
    let l = ref [] in
    Store.iter_prop v d.sub_class_of (fun e w -> match named e, named w with Some a, Some b -> l := Printf.sprintf "SUB %s %s" a b :: !l | _ -> ());
    Store.iter_prop v d.equivalent_class (fun e w -> match named e with Some a when w = d.owl.nothing -> l := ("UNSAT " ^ a) :: !l | _ -> ());
    List.sort_uniq compare !l
  end

let modules dir =
  let inputs = elk_inputs dir in
  let rng = Random.State.make [| 23 |] in
  let passed = ref 0 and total = ref 0 and sizes = ref 0 and whole = ref 0 in
  List.iter
    (fun (name, _, text) ->
      let db = fork empty in
      let vo = ok (setup db) in
      (match Rdf_load.load_string db vo (Rdf_load.default Rdf.Functional) text with Ok _ -> () | Error (e, _) -> failwith (Rdf_load.error_message e));
      let v = view db in
      let all = axioms v vo in
      let classes =
        Array.of_list
          (List.sort_uniq compare
             (List.concat_map
                (fun ((a : O.axiom), _) -> let l = ref [] in O.iter_entities (function O.Class_entity c when not (O.reserved c) -> l := c :: !l | _ -> ()) a; !l)
                all))
      in
      if Array.length classes > 0 then
        for _ = 1 to 20 do
          incr total;
          let sigma = List.sort_uniq compare (List.init (1 + Random.State.int rng 3) (fun _ -> classes.(Random.State.int rng (Array.length classes)))) in
          let m = module_of v vo ~signature:sigma ~data:true in
          sizes := !sizes + List.length m.axioms;
          whole := !whole + List.length all;
          let inside = Hashtbl.create 64 in
          List.iter (fun s -> Hashtbl.replace inside s ()) m.signature;
          let kept = Hashtbl.create 64 in
          List.iter (fun (a, _) -> Hashtbl.replace kept a ()) m.axioms;
          let not_local =
            List.filter (fun ((a : O.axiom), _) -> (not (Hashtbl.mem kept a)) && not (Rdf_module.local (fun s -> O.reserved s || Hashtbl.mem inside s) a)) all
          in
          let w = classified ~sigma Rdf.Functional text and md = classified ~sigma Rdf.Ntriples (Rdf_module.text m Rdf.Ntriples) in
          if not_local = [] && w = md then incr passed
          else begin
            Printf.printf "  %s, Σ = %s: " name (String.concat " " sigma);
            if not_local <> [] then Printf.printf "%d axioms left out are not local (%s); " (List.length not_local) (O.print_axiom [] (fst (List.hd not_local)));
            if w <> md then Printf.printf "the whole: %s; the module: %s" (String.concat ", " w) (String.concat ", " md);
            print_newline ()
          end
        done)
    inputs;
  Printf.printf "module: ELK's inputs, 20 random signatures each: %d / %d modules entail what the whole does about Σ, every axiom left out local (%d of %d axioms kept)\n%!"
    !passed !total !sizes !whole;
  !passed = !total

let () =
  El_view.install ();
  let dir = Sys.argv.(1) in
  let a = elk dir in
  let b = w3c dir in
  let c = primer dir in
  let (ep, en), (wp, wn) = round_trips dir in
  let d = owx_out dir in
  let e = modules dir in
  exit (if a && b && c && ep = en && wp = wn && d && e then 0 else 1)
