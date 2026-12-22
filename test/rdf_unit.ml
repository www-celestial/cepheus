(* RDF in Cepheus, unit by unit: literals to values and back, an ontology in OWL's RDF form loaded and reasoned on by
   OWL 2 RL through the mapping rules, a dump giving the load back, a load twice changing nothing, a load resumed after
   it stopped, and the threats (a deep file, a malformed literal in the middle of a group: nothing of it written). *)

open Cepheus
open Cepheus_rdf
module T = Rdf_term

let failures = ref 0
let check name ok = if not ok then (incr failures; Printf.printf "FAIL %s\n%!" name)
let ok_or name = function Ok x -> x | Error e -> Printf.printf "FAIL %s: %s\n%!" name e; exit 1

let load_err name = function Ok r -> r | Error (e, _) -> ok_or name (Error (Rdf_load.error_message e))

let tmp = match Sys.getenv_opt "CEPHEUS_TMP" with Some d -> d | None -> Filename.get_temp_dir_name ()

(* ---- literals ---- *)
let () =
  let round lex dt =
    let kind, _, v = Rdf_map.of_literal ~lex ~dt ~lang:"" in
    match Rdf_map.to_literal kind v with T.Literal l -> l.lex | _ -> "?"
  in
  let x = T.xsd in
  List.iter
    (fun (lex, dt, want) -> let got = round lex (x ^ dt) in check (Printf.sprintf "literal %s^^%s: %s, want %s" lex dt got want) (got = want))
    [ "42", "integer", "42"; "-0", "integer", "0"; "+017", "integer", "17"; "99999999999999999999", "integer", "99999999999999999999";
      "300", "byte", "300"; "12.50", "decimal", "12.5"; "-0.5", "decimal", "-0.5"; ".5", "decimal", "0.5"; "3", "decimal", "3.0";
      "+11825551", "decimal", "11825551.0"; "0.1234567", "decimal", "0.1234567"; "0.1234560", "decimal", "0.123456";
      "4611686.018427387904", "decimal", "4611686.018427387904";
      "1.5", "double", "1.5E0"; "1e10", "double", "1.0E10"; "INF", "double", "INF"; "NaN", "double", "NaN"; "0.1", "float", "1.0E-1";
      "true", "boolean", "true"; "0", "boolean", "false"; "maybe", "boolean", "maybe";
      "2026-11-27T10:30:00Z", "dateTime", "2026-11-27T10:30:00Z"; "2026-11-27T10:30:00.5+02:00", "dateTime", "2026-11-27T10:30:00.5+02:00";
      "2026-11-27T10:30:00", "dateTime", "2026-11-27T10:30:00"; "2026-11-27T10:30:00.123456Z", "dateTime", "2026-11-27T10:30:00.123456Z";
      "-0044-03-15", "date", "-0044-03-15"; "2026-02-30", "date", "2026-02-30"; "2026-11-27-05:00", "date", "2026-11-27-05:00";
      "P1Y", "duration", "P1Y"; "2026", "gYear", "2026" ];
  (* the kinds: an exact value, or the text *)
  let kind lex dt = let k, _, _ = Rdf_map.of_literal ~lex ~dt:(x ^ dt) ~lang:"" in Rdf_map.suffix_of k None in
  check "an integer past 63 bits is its text" (kind "99999999999999999999" "integer" = " ^^" ^ x ^ "integer lex");
  check "a decimal of any digits up to 6 is one property" (kind "12.50" "decimal" = " ^^" ^ x ^ "decimal" && kind "1.123456" "decimal" = " ^^" ^ x ^ "decimal");
  check "a decimal of 7 digits is its text" (kind "0.1234567" "decimal" = " ^^" ^ x ^ "decimal lex");
  check "a decimal past 4.6 x 10^12 is its text" (kind "4611687000000" "decimal" = " ^^" ^ x ^ "decimal lex");
  (* a language's texts: one property a language, its tag in lower case in the property's name *)
  let lk, _, lv = Rdf_map.of_literal ~lex:"Bonjour @ vous" ~dt:T.lang_string ~lang:"fr-CA" in
  check "a language is one property" (Rdf_map.suffix_of lk None = " @fr-ca" && lv = Text "Bonjour @ vous");
  check "its name parses back" (fst (Rdf_map.split_suffix " @fr-ca") = lk);
  check "a language's text back, its tag in lower case" (Rdf_map.to_literal lk lv = T.Literal { lex = "Bonjour @ vous"; dt = T.lang_string; lang = "fr-ca" });
  check "a tag that is not BCP 47's characters is refused"
    (match Rdf_map.of_literal ~lex:"x" ~dt:T.lang_string ~lang:"a@b" with exception Rdf_map.Bad_tag _ -> true | _ -> false);
  check "a date's zone shapes its property" (kind "2026-11-27T10:30:00+02:00" "dateTime" = " ^^" ^ x ^ "dateTime +02:00")

(* ---- an ontology and its data, reasoned ---- *)
let onto =
  {|@prefix : <http://ex.org/> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix xsd: <http://www.w3.org/2001/XMLSchema#> .
:Person a owl:Class .
:Student rdfs:subClassOf :Person .
:Professor rdfs:subClassOf :Person .
:Course a owl:Class .
:name a owl:DatatypeProperty ; rdfs:domain :Person ; rdfs:range xsd:string ; rdfs:subPropertyOf rdfs:label .
:advisor a owl:ObjectProperty ; rdfs:range :Professor ; owl:inverseOf :advises .
:partOf a owl:TransitiveProperty .
:email a owl:InverseFunctionalProperty .
:takes rdfs:domain :Student .
:Learner owl:equivalentClass [ a owl:Restriction ; owl:onProperty :takes ; owl:someValuesFrom :Course ] .
:Busy owl:intersectionOf ( :Student [ a owl:Restriction ; owl:onProperty :advisor ; owl:someValuesFrom :Professor ] ) .
:Member owl:unionOf ( :Student :Professor ) .
[] a owl:AllDisjointClasses ; owl:members ( :Student :Course :Professor ) .
:grandAdvisor owl:propertyChainAxiom ( :advisor :advisor ) .
:lineage owl:propertyChainAxiom ( :advisor :advisor :advisor ) .
|}

let data =
  {|@prefix : <http://ex.org/> .
@prefix xsd: <http://www.w3.org/2001/XMLSchema#> .
:ada :name "Ada" ; :email "ada@ex.org" ; :advisor :bob ; :takes :c1 .
:c1 a :Course .
:bob :advisor :cy ; :name "Bob"@en .
:cy :advisor :dee .
:ada2 :email "ada@ex.org" .
:g1 :partOf :g2 . :g2 :partOf :g3 .
:ada :age "36"^^xsd:integer ; :born "1990-12-10"^^xsd:date .
|}

let () =
  let db = fork empty in
  let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
  ignore (ok_or "define" (Result.map_error message (define db (Owl.rl vo.o @ Rdf_map.rules (view db) vo))));
  let opt = { (Rdf_load.default Rdf.Turtle) with scope = Some "onto" } in
  ignore (load_err "load the ontology" (Rdf_load.load_string db vo opt onto));
  let rep = ok_or "last step" (Result.map_error message (Rdf_owl.map db vo)) in
  List.iter print_endline (Rdf_owl.report_lines rep);
  ignore (load_err "load the data" (Rdf_load.load_string db vo { opt with scope = Some "data" } data));
  ignore (ok_or "last step again" (Result.map_error message (Rdf_owl.map db vo)));
  let v = view db in
  let th iri = match Rdf_map.thing_of v vo ("http://ex.org/" ^ iri) with Some t -> t | None -> Printf.printf "FAIL no thing %s\n" iri; exit 1 in
  let types e = List.filter_map (function Link c -> (match values v c vo.iri with [ Text s ] -> Some s | _ -> None) | _ -> None) (values v (th e) vo.o.type_) in
  let has e c = List.mem ("http://ex.org/" ^ c) (types e) in
  let prop name suffix = match Rdf_map.property_of v vo ~pred:("http://ex.org/" ^ name) ~suffix with Some p -> p | None -> -1 in
  check "domain: ada is a Person" (has "ada" "Person");
  check "domain over a subproperty of a data property: ada is a Student (takes)" (has "ada" "Student");
  check "range of an object property: bob is a Professor" (has "bob" "Professor");
  check "subclass: bob is a Person" (has "bob" "Person");
  check "someValuesFrom: ada is a Learner" (has "ada" "Learner");
  check "intersection with a restriction: ada is Busy" (has "ada" "Busy");
  check "union: ada is a Member" (has "ada" "Member");
  check "inverse: bob advises ada" (List.mem (Link (th "ada")) (values v (th "bob") (prop "advises" "")));
  check "chain of two: ada's grandAdvisor is cy" (List.mem (Link (th "cy")) (values v (th "ada") (prop "grandAdvisor" "")));
  check "chain of three: ada's lineage is dee" (List.mem (Link (th "dee")) (values v (th "ada") (prop "lineage" "")));
  check "transitive: g1 partOf g3" (List.mem (Link (th "g3")) (values v (th "g1") (prop "partOf" "")));
  check "inverse functional: ada and ada2 are one" (List.length (same v (th "ada")) = 2);
  let label = Rdf_map.property_of v vo ~pred:(T.rdfs ^ "label") ~suffix:(" ^^" ^ T.xsd_string) in
  check "a data property's superproperty of the same kind: ada's label is Ada"
    (match label with Some p -> List.mem (Text "Ada") (values v (th "ada") p) | None -> false);
  let label_en = Rdf_map.property_of v vo ~pred:(T.rdfs ^ "label") ~suffix:" @en" in
  check "and of its own kind: bob's label is Bob@en" (match label_en with Some p -> List.mem (Text "Bob") (values v (th "bob") p) | None -> false);
  (* a disjointness broken: refused, naming the rule *)
  (match Rdf_load.load_string db vo { opt with scope = Some "bad" } "<http://ex.org/c1> a <http://ex.org/Student> ." with
   | Error (Rdf_load.Refused e, _) -> check ("AllDisjointClasses refuses: " ^ message e) (Rdf_util.find_sub (message e) "cax-dw" <> None)
   | _ -> check "AllDisjointClasses refuses a course that is a student" false);
  (* the dump of the asserted facts is the ontology and the data again *)
  let back = ref [] in
  ignore (Rdf_dump.dump (view db) vo { Rdf_out.quad = (fun q -> back := q :: !back); finish = ignore });
  let src = Rdf.parse_string Rdf.Turtle onto @ Rdf.parse_string Rdf.Turtle data in
  let canon (q : T.quad) = { q with o = Rdf_map.canonical q.o } in
  check (Printf.sprintf "the dump gives the load back (%d quads, %d loaded)" (List.length !back) (List.length src)) (Rdf_iso.iso (List.map canon src) !back);
  let derived = ref 0 in
  ignore (Rdf_dump.dump ~derived:true (view db) vo { Rdf_out.quad = (fun _ -> incr derived); finish = ignore });
  check "a dump with the derived facts holds more" (!derived > List.length !back);
  (* a class twice in AllDisjointClasses: disjoint with itself (a pair is two places of the list) *)
  let db = fork empty in
  let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
  ignore (ok_or "define" (Result.map_error message (define db (Owl.rl vo.o @ Rdf_map.rules (view db) vo))));
  ignore
    (load_err "load AllDisjointClasses (A B A)"
       (Rdf_load.load_string db vo (Rdf_load.default Rdf.Turtle)
          "@prefix owl: <http://www.w3.org/2002/07/owl#> . [] a owl:AllDisjointClasses ; owl:members ( <http://ex.org/A> <http://ex.org/B> <http://ex.org/A> ) ."));
  ignore (ok_or "last step" (Result.map_error message (Rdf_owl.map db vo)));
  let v = view db in
  let th iri = match Rdf_map.thing_of v vo ("http://ex.org/" ^ iri) with Some t -> t | None -> -1 in
  check "AllDisjointClasses (A B A): A disjoint with A" (List.mem (Link (th "A")) (values v (th "A") vo.o.disjoint_with));
  check "AllDisjointClasses (A B A): A disjoint with B" (List.mem (Link (th "B")) (values v (th "A") vo.o.disjoint_with))

(* ---- a file loaded twice, a load resumed ---- *)
let () =
  let dir = Filename.concat tmp (Printf.sprintf "cepheus-rdf-unit-%d" (Unix.getpid ())) in
  let file = dir ^ ".nt" in
  let lines = 50_000 in
  Out_channel.with_open_bin file (fun oc ->
      for i = 1 to lines do
        Printf.fprintf oc "<http://ex.org/s%d> <http://ex.org/p> \"v%d\" .\n_:b%d <http://ex.org/q> <http://ex.org/s%d> .\n" i i (i mod 1000) i
      done);
  let db = ok_or "open" (Result.map_error message (open_ dir)) in
  let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
  let opt = { (Rdf_load.default Rdf.Ntriples) with group = 30_000 } in
  let r = load_err "load" (Rdf_load.load_file db vo opt file) in
  check (Printf.sprintf "a load of %d triples in %d groups" r.triples (List.length r.groups)) (r.triples = 2 * lines && List.length r.groups = 4);
  let facts = Store.facts (view db) in
  let r2 = load_err "load again" (Rdf_load.load_file db vo opt file) in
  check "a second load sees the first and does nothing" (r2.already && Store.facts (view db) = facts);
  let r3 = load_err "load again, --again" (Rdf_load.load_file db vo { opt with again = true } file) in
  check (Printf.sprintf "loaded again from the start: no fact more (%d, %d)" (Store.facts (view db)) facts) (r3.triples = 2 * lines && Store.facts (view db) = facts);
  close db;
  (* a load stopped after its second group: its third goes on from there *)
  let dir2 = dir ^ "-b" in
  let db = ok_or "open" (Result.map_error message (open_ dir2)) in
  let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
  let opt = { opt with scope = Some "resume" } in
  (* the file cut after its 30,000th line's statement: as a crash leaves a load *)
  let part = dir ^ "-part.nt" in
  let all = In_channel.with_open_bin file In_channel.input_all in
  let cut = let rec nth i k = if k = 0 then i else nth (String.index_from all i '\n' + 1) (k - 1) in nth 0 60_000 in
  Out_channel.with_open_bin part (fun oc -> output_string oc (String.sub all 0 cut));
  let r = load_err "the first part" (Rdf_load.load_file db vo opt part) in
  check "the first part" (r.triples = 60_000);
  (* the whole file now: its first 60,000 triples are those of the first part's groups, the load resumes after them *)
  let r = load_err "the rest" (Rdf_load.load_file db vo opt file) in
  check (Printf.sprintf "resumed at %d, %d triples read after it" r.resumed r.triples) (r.resumed = cut && r.triples = (2 * lines) - 60_000);
  let back = ref 0 in
  ignore (Rdf_dump.dump (view db) vo { Rdf_out.quad = (fun _ -> incr back); finish = ignore });
  check (Printf.sprintf "the resumed load holds every triple once (%d)" !back) (!back = 2 * lines);
  close db;
  (* a malformed literal in the middle of a group: the group is not written, the groups before it are *)
  let dir3 = dir ^ "-c" in
  let db = ok_or "open" (Result.map_error message (open_ dir3)) in
  let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
  let bad = dir ^ "-bad.nt" in
  Out_channel.with_open_bin bad (fun oc -> output_string oc (String.sub all 0 cut); output_string oc "<http://ex.org/x> <http://ex.org/p> \"open .\n"; output_string oc (String.sub all cut 1000));
  (match Rdf_load.load_file db vo { opt with scope = Some "bad" } bad with
   | Error (Rdf_load.Syntax { line; _ }, r) -> check (Printf.sprintf "the error names line %d, %d triples written before" line r.triples) (line = 60_001 && r.triples = 60_000)
   | _ -> check "a malformed literal stops the load" false);
  close db;
  List.iter (fun f -> try Sys.remove f with _ -> ()) [ file; part; bad ];
  List.iter (fun d -> ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote d)))) [ dir; dir2; dir3 ]

(* ---- threats ---- *)
let () =
  let deep = String.concat "" (List.init 10_000 (fun _ -> "[ <http://ex.org/p> ")) in
  (match Rdf.parse_string Rdf.Turtle ("<http://ex.org/s> <http://ex.org/p> " ^ deep) with
   | _ -> check "a file nested 10,000 deep is refused" false
   | exception Rdf.Error { msg; _ } -> check ("a file nested 10,000 deep is refused: " ^ msg) (Rdf_util.find_sub msg "nested deeper" <> None));
  let bad_iri = "<http://ex.org/a b> <http://ex.org/p> <http://ex.org/o> .\n" in
  (match Rdf.parse_string Rdf.Ntriples bad_iri with
   | _ -> check "an IRI with a space is refused" false
   | exception Rdf.Error { line; col; _ } -> check (Printf.sprintf "an IRI with a space is refused at %d:%d" line col) (line = 1 && col = 17))

(* ---- a term of more than 16 MiB, in each syntax, and an RDF/XML node of more than 16 MiB: refused as they are read
   under a server's limit, the reader's memory bounded; read by the library and the command, whose files are their owner's
   (v0.1.0 read them) ---- *)
let () =
  let big = String.make ((16 lsl 20) + 2) 'a' in
  let refused name syntax doc frag =
    let quads = ref 0 in
    (match Rdf.parse syntax (Rdf_src.of_string doc) ~quad:(fun _ -> incr quads) ~boundary:ignore with
     | () -> check (Printf.sprintf "%s: read without a limit (%d quads)" name !quads) (!quads > 0)
     | exception Rdf.Error { msg; _ } -> check (Printf.sprintf "%s: read without a limit (refused: %s)" name msg) false);
    match Rdf.parse syntax (Rdf_src.of_string ~limit:Rdf_src.served doc) ~quad:ignore ~boundary:ignore with
    | () -> check (name ^ ": refused") false
    | exception Rdf.Error { msg; _ } -> check (Printf.sprintf "%s: refused (%s)" name msg) (Rdf_util.find_sub msg frag <> None)
  in
  let term = "a term of more than" in
  refused "Turtle: a literal of 16 MiB and 2 bytes" Rdf.Turtle ("<http://ex.org/s> <http://ex.org/p> \"\"\"" ^ big ^ "\"\"\" .") term;
  refused "N-Triples: a literal past it" Rdf.Ntriples ("<http://ex.org/s> <http://ex.org/p> \"" ^ big ^ "\" .\n") term;
  refused "N-Triples: an IRI past it" Rdf.Ntriples ("<http://ex.org/s> <http://ex.org/p> <http://ex.org/" ^ big ^ "> .\n") term;
  refused "Turtle: a local name past it" Rdf.Turtle ("@prefix e: <http://ex.org/> . e:s e:p e:" ^ big ^ " .") term;
  refused "Turtle: a number past it" Rdf.Turtle ("<http://ex.org/s> <http://ex.org/p> 1" ^ String.make ((16 lsl 20) + 2) '0' ^ " .") term;
  refused "functional syntax: a string past it" Rdf.Functional ("Ontology( Declaration(Class(<http://ex.org/C>)) AnnotationAssertion(<http://www.w3.org/2000/01/rdf-schema#label> <http://ex.org/C> \"" ^ big ^ "\") )") term;
  refused "RDF/XML: a text past it" Rdf.Rdfxml
    ({|<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:e="http://ex.org/"><rdf:Description rdf:about="http://ex.org/s"><e:p>|} ^ big ^ "</e:p></rdf:Description></rdf:RDF>") term;
  refused "RDF/XML: an attribute's value past it" Rdf.Rdfxml
    ({|<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:e="http://ex.org/"><rdf:Description rdf:about="http://ex.org/s" e:p="|} ^ big ^ {|"/></rdf:RDF>|}) term;
  (* a node of 20 MiB of small properties: refused at 16 MiB, not held whole *)
  let prop = {|<e:p>x</e:p>|} in
  let n = (20 lsl 20) / String.length prop in
  let b = Buffer.create (20 lsl 20 + 512) in
  Buffer.add_string b {|<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:e="http://ex.org/"><rdf:Description rdf:about="http://ex.org/s">|};
  for _ = 1 to n do Buffer.add_string b prop done;
  Buffer.add_string b "</rdf:Description></rdf:RDF>";
  refused "RDF/XML: a node of 20 MiB" Rdf.Rdfxml (Buffer.contents b) "a child of the root of more than";
  refused "RDF/XML: a root node of 20 MiB" Rdf.Rdfxml
    ({|<rdf:Description xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:e="http://ex.org/" rdf:about="http://ex.org/s">|}
     ^ String.concat "" (List.init n (fun _ -> prop)) ^ "</rdf:Description>")
    "a root node element of more than"

(* ---- threats of RDF/XML and JSON-LD ---- *)
let () =
  let refused name syntax doc frag =
    match Rdf.parse_string syntax doc with
    | _ -> check (name ^ ": refused") false
    | exception Rdf.Error { msg; _ } -> check (Printf.sprintf "%s: refused (%s)" name msg) (Rdf_util.find_sub msg frag <> None)
  in
  let laughs =
    {|<?xml version="1.0"?>
<!DOCTYPE rdf:RDF [ <!ENTITY a "ha"> <!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;"> <!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;"> ]>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:e="http://ex.org/"><rdf:Description rdf:about="http://ex.org/s" e:p="&c;"/></rdf:RDF>|}
  in
  refused "billion laughs (an entity made of entities)" Rdf.Rdfxml laughs "holds a reference";
  refused "an external entity (XXE)" Rdf.Rdfxml
    {|<?xml version="1.0"?><!DOCTYPE r [ <!ENTITY x SYSTEM "file:///etc/passwd"> ]><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"/>|} "external entity";
  refused "a parameter entity" Rdf.Rdfxml {|<?xml version="1.0"?><!DOCTYPE r [ <!ENTITY % x "y"> ]><r/>|} "parameter entity";
  refused "an external DTD" Rdf.Rdfxml {|<?xml version="1.0"?><!DOCTYPE r SYSTEM "http://ex.org/x.dtd"><r/>|} "external DTD";
  (* a flat entity, as OWL files write their namespaces, is read *)
  (match Rdf.parse_string Rdf.Rdfxml
           {|<?xml version="1.0"?><!DOCTYPE rdf:RDF [ <!ENTITY ex "http://ex.org/"> ]>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="&ex;s"><rdf:type rdf:resource="&ex;C"/></rdf:Description></rdf:RDF>|} with
   | [ q ] -> check "a flat entity is expanded" (q.s = T.Iri "http://ex.org/s" && q.o = T.Iri "http://ex.org/C")
   | _ -> check "a flat entity is expanded" false);
  let deep_xml = "<?xml version=\"1.0\"?><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns:e=\"http://ex.org/\">"
                 ^ String.concat "" (List.init 1000 (fun _ -> "<rdf:Description><e:p>")) in
  refused "RDF/XML nested 1,000 deep" Rdf.Rdfxml deep_xml "nested deeper";
  refused "JSON nested 1,000 deep" Rdf.Jsonld (String.make 1000 '[') "nested deeper";
  refused "a JSON-LD remote context, no loader" Rdf.Jsonld {|{"@context": "https://schema.org/", "name": "x"}|} "remote context";
  (* a predicate flood: the property ids run out with a message, before any group of the flood is written *)
  let db = fork empty in
  let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
  let flood = Buffer.create (1 lsl 22) in
  for i = 1 to 70_000 do Printf.bprintf flood "<http://ex.org/s> <http://ex.org/p%d> \"x\" .\n" i done;
  (match Rdf_load.load_string db vo { (Rdf_load.default Rdf.Ntriples) with group = 1_000_000 } (Buffer.contents flood) with
   | Error (Rdf_load.Failed m, r) -> check (Printf.sprintf "a flood of 70,000 predicates: %s; %d triples written" m r.triples) (Rdf_util.find_sub m "at their limit" <> None && r.triples = 0)
   | _ -> check "a flood of 70,000 predicates is refused" false)

(* ---- a program's predicate is the loader's: Rdf_kinds.prop_name_of gives the property a loaded literal lands on ---- *)
let () =
  let x = T.xsd in
  let p = "http://ex.org/p" in
  List.iter
    (fun (obj, typ, lang, datatype) ->
      let db = fork empty in
      let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
      ignore (load_err ("load " ^ obj) (Rdf_load.load_string db vo (Rdf_load.default Rdf.Turtle) (Printf.sprintf "<http://ex.org/s> <%s> %s ." p obj)));
      let v = view db in
      let loaded =
        List.filter_map
          (fun i -> match describe v i with Some d when String.starts_with ~prefix:("rdf/" ^ p) d.name -> Some d.name | _ -> None)
          (List.init 400 (fun i -> Schema.first_prop + i))
      in
      let named = Rdf_map.prop_name_of ~pred:p ~typ ?lang ?datatype () in
      check (Printf.sprintf "rdf: a program's predicate for %s: %s, loaded %s" obj (match named with Ok n -> n | Error m -> "Error " ^ m) (String.concat ", " loaded))
        (match named with Ok n -> loaded = [ n ] | Error _ -> false))
    [ {|"Léa"@fr|}, Value.Ttext, Some "fr", None; {|"x"|}, Ttext, None, None; {|"3"^^<http://www.w3.org/2001/XMLSchema#integer>|}, Tint, None, None;
      {|"2.5"^^<http://www.w3.org/2001/XMLSchema#double>|}, Tfloat, None, None; {|"true"^^<http://www.w3.org/2001/XMLSchema#boolean>|}, Tbool, None, None;
      {|"2026-12-21T10:00:00Z"^^<http://www.w3.org/2001/XMLSchema#dateTime>|}, Tdate, None, None;
      {|"2026-12-21"^^<http://www.w3.org/2001/XMLSchema#date>|}, Tdate, None, Some (x ^ "date");
      {|"12.50"^^<http://www.w3.org/2001/XMLSchema#decimal>|}, Tmoney 6, None, None; "<http://ex.org/o>", Tlink, None, None ];
  let bad typ ?lang ?datatype want =
    match Rdf_map.prop_name_of ~pred:p ~typ ?lang ?datatype () with
    | Error m -> check (Printf.sprintf "rdf: refused, %S names %s" m want) (Rdf_util.find_sub m want <> None)
    | Ok n -> check ("rdf: refused, not " ^ n) false
  in
  bad (Tmoney 2) "Money(6)";
  bad Tint ~datatype:(x ^ "boolean") "boolean";
  bad Tint ~lang:"fr" "language";
  (* a link of an IRI the loader maps to an owl/ property: refused, naming the field where a load puts it *)
  List.iter
    (fun (iri, field) ->
      match Rdf_map.prop_name_of ~pred:iri ~typ:Tlink () with
      | Error m -> check (Printf.sprintf "rdf: Predicate(%s, Link) refused, %S names owl.%s" iri m field) (Rdf_util.find_sub m ("owl." ^ field) <> None)
      | Ok n -> check (Printf.sprintf "rdf: Predicate(%s, Link) refused, not %s" iri n) false)
    [ T.rdf_type, "Type"; T.rdfs ^ "subClassOf", "SubClassOf"; T.owl ^ "sameAs", "SameAs"; T.rdfs ^ "range", "Range"; T.owl ^ "targetIndividual", "TargetIndividual" ];
  check "rdf: Predicate(rdf:type, Text) is its own property (a literal is not mapped)" (Result.is_ok (Rdf_map.prop_name_of ~pred:T.rdf_type ~typ:Ttext ()))

(* n-ary axioms: their pairs made one at a time, written in bounded groups, counted against the run's budget; one past
   it left out and named, never expanded in one write *)
let () =
  let db = fork empty in
  let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
  let members n prefix = String.concat " " (List.init n (fun i -> Printf.sprintf "<http://ex.org/%s%d>" prefix i)) in
  let doc =
    Printf.sprintf "@prefix owl: <http://www.w3.org/2002/07/owl#> . [] a owl:AllDifferent ; owl:distinctMembers ( %s ) . [] a owl:AllDifferent ; owl:distinctMembers ( %s ) ."
      (members 600 "i") (members 10_000 "j")
  in
  ignore (load_err "load two AllDifferent, of 600 and of 10,000" (Rdf_load.load_string db vo (Rdf_load.default Rdf.Turtle) doc));
  let g0 = group (view db) in
  let rep = ok_or "last step" (Result.map_error message (Rdf_owl.map_via ~batch:50_000 (Rdf_map.backend db) vo)) in
  let v = view db in
  let pairs = ref 0 in
  Store.iter_prop v vo.different_pair (fun _ _ -> incr pairs);
  check (Printf.sprintf "the 600 members give their 179,700 pairs (got %d)" !pairs) (!pairs = 179_700);
  check (Printf.sprintf "in groups of 50,000 at most: 4 groups (got %d)" (group v - g0)) (group v - g0 = 4);
  check "the 10,000 members' 49,995,000 pairs pass the budget: named, not written"
    (List.exists (fun l -> String.length l > 40 && String.sub l 0 40 = "<owl:AllDifferent> of 10000 members: its") (Rdf_owl.report_lines rep))

(* lists named by many axioms: the members read again count against the run's budget, and the facts are written in
   bounded groups: a document of 2n triples never makes n^2 facts *)
let () =
  let n = 2_000 in
  let doc =
    "@prefix owl: <http://www.w3.org/2002/07/owl#> . @prefix e: <http://ex.org/> . e:c0 owl:unionOf _:l . _:l "
    ^ String.concat " ; <http://www.w3.org/1999/02/22-rdf-syntax-ns#rest> [ "
        (List.init n (fun i -> Printf.sprintf "<http://www.w3.org/1999/02/22-rdf-syntax-ns#first> e:m%d" i))
    ^ " ; <http://www.w3.org/1999/02/22-rdf-syntax-ns#rest> () " ^ String.make (n - 1) ']' ^ " .\n"
  in
  let shared pred k = String.concat "" (List.init k (fun i -> Printf.sprintf "e:%s%d owl:%s _:l .\n" pred i pred)) in
  let run name ?(batch = 10_000) axioms expect =
    let db = fork empty in
    let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
    ignore (load_err name (Rdf_load.load_string db vo { (Rdf_load.default Rdf.Turtle) with max_depth = 10_000 } (doc ^ axioms)));
    let most = ref 0 and total = ref 0 in
    let b = Rdf_map.backend db in
    let b = { b with write = (fun ~why ops -> let k = List.length ops in most := max !most k; total := !total + k; b.write ~why ops) } in
    let t = Unix.gettimeofday () in
    let rep = ok_or name (Result.map_error message (Rdf_owl.map_via ~max_pairs:20_000 ~batch b vo)) in
    let t = Unix.gettimeofday () -. t in
    check (Printf.sprintf "%s: groups of %d operations at most (got %d)" name (batch + n) !most) (!most <= batch + (2 * n));
    check (Printf.sprintf "%s: %d facts at most (got %d)" name (20_000 + (4 * n)) !total) (!total <= 20_000 + (4 * n));
    check (Printf.sprintf "%s: under 5 s (%.1f)" name t) (t < 5.);
    let lines = Rdf_owl.report_lines rep in
    check (Printf.sprintf "%s: what is left out, named (%s)" name (String.concat " | " lines)) (List.exists (fun l -> Rdf_util.find_sub l expect <> None) lines);
    view db, vo
  in
  let v, vo = run "1,000 unions of one list" (shared "unionOf" 1000) "<http://www.w3.org/2002/07/owl#unionOf>: a list other axioms name too" in
  let union e = match Rdf_map.thing_of v vo ("http://ex.org/" ^ e) with Some t -> List.length (values v t vo.o.union_of) | None -> -1 in
  let whole = List.filter (fun i -> union (Printf.sprintf "unionOf%d" i) = n) (List.init 1000 Fun.id) in
  let none = List.filter (fun i -> union (Printf.sprintf "unionOf%d" i) = 0) (List.init 1000 Fun.id) in
  check (Printf.sprintf "a union has all its members or none (%d whole, %d none)" (List.length whole) (List.length none))
    (List.length whole >= 9 && List.length whole + List.length none = 1000);
  ignore (run "1,000 disjoint unions of one list" (shared "disjointUnionOf" 1000) "<owl:disjointUnionOf>: a list other axioms name too");
  ignore
    (run "1,000 AllDisjointClasses of one list"
       (String.concat "" (List.init 1000 (fun _ -> "[] a owl:AllDisjointClasses ; owl:members _:l .\n")))
       "a list other axioms name too")

(* ---- several documents and their versions: a fact is taken back by the document that writes it, and it alone ---- *)
let () =
  let history db =
    let gs = ok_or "groups" (Result.map_error message (groups db { any_group with limit = max_int })) |> fst in
    let gs = List.sort (fun (a : Group.t) (b : Group.t) -> compare b.n a.n) gs in
    let back ~before f =
      let rec go = function [] -> () | (g : Group.t) :: r -> if g.n >= before then go r else (match f g with `Go -> go r | `Stop -> ()) in
      go gs
    in
    { History.newest = view db; first = (match List.rev gs with g :: _ -> g.n | [] -> 1); back }
  in
  let fresh () =
    let db = fork empty in
    ignore (groups db any_group);
    db, ok_or "setup" (Result.map_error message (Rdf_map.setup db))
  in
  let facts l = String.concat "" (List.map (fun p -> Printf.sprintf "<http://ex.org/%s> <http://ex.org/p> <http://ex.org/x> .\n" p) l) in
  let load ?replaces (db, vo) name l =
    let doc = "# " ^ name ^ "\n" ^ facts l in
    let replaces = Option.map (fun r -> r, history db) replaces in
    let digest = String.sub (Digest.BLAKE128.to_hex (Digest.BLAKE128.string doc)) 0 16 in
    match Rdf_load.load_document_via (Rdf_map.backend db) vo (Rdf_load.default Rdf.Turtle) ~name ?replaces ~digest ~size:(String.length doc) (Rdf_src.of_string doc) with
    | Ok o -> o
    | Error (e, _) -> failwith (name ^ ": " ^ Rdf_load.error_message e)
  in
  let holds (db, vo) s =
    let v = view db in
    match Rdf_map.thing_of v vo ("http://ex.org/" ^ s), Rdf_map.property_of v vo ~pred:"http://ex.org/p" ~suffix:"" with
    | Some t, Some p -> values v t p <> []
    | _ -> false
  in
  let revert (db, _) (o : Rdf_load.outcome) =
    let src = history db in
    match History.revert src o.doc_groups ~partial:false with
    | Ok (ops, _) -> ignore (ok_or "revert" (Result.map_error message (write db ~why:"revert" ops)))
    | Error _ -> check "revert" false
  in
  let program ((db, vo) as d) s op =
    let v = view db in
    match Rdf_map.thing_of v vo ("http://ex.org/" ^ s), Rdf_map.thing_of v vo "http://ex.org/x", Rdf_map.property_of v vo ~pred:"http://ex.org/p" ~suffix:"" with
    | Some t, Some x, Some p -> ignore (ok_or "write" (Result.map_error message (write db [ op t p x ]))); ignore d
    | _ -> check "the program's fact" false
  in
  (* v1 states P, v2 drops it, b writes it, v3 lacks it still *)
  let d = fresh () in
  let a1 = load d "a1" [ "P"; "Q" ] in
  ignore (load d ~replaces:a1.thing "a2" [ "Q" ]);
  check "versions: P goes with the version that drops it" (not (holds d "P"));
  let b = load d "b" [ "P"; "R" ] in
  ignore (load d ~replaces:a1.thing "a3" [ "Q"; "S" ]);
  check "versions: P that b wrote after a dropped it stays through a's next version" (holds d "P" && holds d "Q" && holds d "S");
  (* v4 states P again, found held: b's revert keeps it, a's next version without it takes it *)
  ignore (load d ~replaces:a1.thing "a4" [ "Q"; "S"; "P" ]);
  revert d b;
  check "versions: P that a states again stays when b is reverted" (holds d "P" && not (holds d "R"));
  ignore (load d ~replaces:a1.thing "a5" [ "Q" ]);
  check "versions: and goes with the last document that states it" (not (holds d "P") && not (holds d "S") && holds d "Q");
  (* the same with a program's fact *)
  let d = fresh () in
  let a1 = load d "a1" [ "P"; "Q" ] in
  ignore (load d ~replaces:a1.thing "a2" [ "Q" ]);
  program d "P" (fun t p x -> Add (t, p, Link x));
  ignore (load d ~replaces:a1.thing "a3" [ "Q"; "S" ]);
  check "versions: P that a program wrote after a dropped it stays" (holds d "P")

(* ---- a document whose facts are all held already: what the loader keeps of them is a group's, not the document's ---- *)
let () =
  let n = 60_000 in
  let one_by_one = String.concat "" (List.init n (fun i -> Printf.sprintf "<http://ex.org/s> <http://ex.org/p> %d .\n" i)) in
  let one_statement = "<http://ex.org/s> <http://ex.org/p> " ^ String.concat " , " (List.init n string_of_int) ^ " .\n" in
  List.iter
    (fun (name, again) ->
      let db = fork empty in
      let vo = ok_or "setup" (Result.map_error message (Rdf_map.setup db)) in
      ignore (load_err "load" (Rdf_load.load_string db vo (Rdf_load.default Rdf.Turtle) one_by_one));
      let b = Rdf_map.backend db in
      ignore (Rdf_load.record_props b);
      (* the writes discarded: what lives is the loader's *)
      let live = ref [] and writes = ref 0 in
      let b =
        { b with
          write =
            (fun ~why:_ ops ->
              ignore (Sys.opaque_identity ops);
              incr writes;
              if !writes mod 10 = 0 then begin Gc.full_major (); live := (Gc.quick_stat ()).heap_words :: !live; live := (Gc.stat ()).live_words :: List.tl !live end;
              Ok { group = group (view db); things = List.filter_map (function Add (k, _, _) when k < 0 -> Some (k, 1_000_000 - k) | _ -> None) ops }) }
      in
      (match
         Rdf_load.load_document_via b vo { (Rdf_load.default Rdf.Turtle) with group = 250 } ~digest:"0123456789abcdef" ~size:(String.length again)
           (Rdf_src.of_string again)
       with
       | Ok _ -> ()
       | Error (e, _) -> check (name ^ ": " ^ Rdf_load.error_message e) false);
      match List.rev !live with
      | first :: _ :: _ as l ->
        let most = List.fold_left max 0 l in
        check (Printf.sprintf "%s: the loader's memory does not grow with the document (%d words, then %d)" name first most) (most - first < 150_000)
      | l -> check (Printf.sprintf "%s: %d writes seen" name (List.length l)) false)
    [ "60,000 statements held already", one_by_one; "one statement of 60,000 held triples", one_statement ]

let () =
  if !failures > 0 then (Printf.printf "%d failures\n" !failures; exit 1) else print_endline "rdf unit: every check passed"
