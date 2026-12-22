(* ⊥-modules (Cepheus_rdf.module_of): a park's classes in the functional syntax, its rules, and what a
   signature takes of them: the axioms that matter, the rules that read the signature's properties, the module alone
   entailing what the whole does about the signature (each classified by the EL reasoner), and the assertions with
   [data]. ELK's inputs with random signatures are owl_syntax_suite.exe's (OWL_SUITES). *)

open Cepheus
open Cepheus_rdf
open Cepheus_dl
module T = Rdf_term
module O = Owl_struct

let failures = ref 0
let checks = ref 0
let check name ok = incr checks; if not ok then (incr failures; Printf.printf "FAIL %s\n%!" name)
let ok = function Ok x -> x | Error e -> failwith (message e)

let ns = "https://celestial.app/o/park#"

let park =
  String.concat "\n"
    [ "Prefix(:=<" ^ ns ^ ">)";
      "Ontology(<https://celestial.app/o/park>";
      "SubClassOf(:Laptop :Computer) SubClassOf(:Computer :Equipment) SubClassOf(:Equipment :Asset)";
      "EquivalentClasses(:Portable ObjectIntersectionOf(:Computer ObjectSomeValuesFrom(:hasBattery :Battery)))";
      "SubClassOf(:Laptop ObjectSomeValuesFrom(:hasBattery :Battery))";
      "SubObjectPropertyOf(:hasBattery :hasPart)";
      "ObjectPropertyDomain(:locatedIn :Asset)";
      "SubClassOf(:Invoice :Document) SubClassOf(:Pet :Animal)";
      "AnnotationAssertion(rdfs:label :Laptop \"Ordinateur portable\"@fr)";
      "ClassAssertion(:Laptop :lea-screen)";
      "DataPropertyAssertion(:bought :lea-screen \"2024-03-01\"^^xsd:date)";
      "Declaration(Class(:UnderWarranty)) Declaration(Class(:Late))";
      ")" ]

(* a database of a document in [syntax], classified by the EL reasoner when [el] *)
let db_of ?(el = false) syntax text =
  let db = fork empty in
  let vo = ok (setup db) in
  let d = ok (Dl.setup db) in
  (match Rdf_load.load_string db vo (Rdf_load.default syntax) text with Ok _ -> () | Error (e, _) -> failwith (Rdf_load.error_message e));
  if el then begin
    ignore (ok (map_owl db vo));
    ignore (ok (define db (rules (view db) vo)));
    ignore (ok (define db [ Dl.el d ]))
  end;
  db, vo, d

let thing_named v vo s = match thing v vo (ns ^ s) with Some t -> t | None -> failwith ("no thing " ^ s)

(* the named classes a class is under (dl/SubClassOf) *)
let supers db vo (d : Dl.t) c =
  let v = view db in
  match thing v vo c with
  | None -> []
  | Some e -> List.sort compare (List.filter_map (function p, Link w when p = d.sub_class_of -> (match iri v vo w with T.Iri s -> Some s | _ -> None) | _ -> None) (get v e))

let () =
  El_view.install ();
  let db, vo, _ = db_of Rdf.Functional park in
  let v = view db in
  (* the rules: warranty reads bought on Computer, late reads Invoice *)
  let bought =
    List.find
      (fun p -> match Schema.find v.schema p with Some d -> String.starts_with ~prefix:("rdf/" ^ ns ^ "bought") d.name | None -> false)
      (List.init (Schema.count v.schema) Fun.id)
  in
  let ty = vo.o.type_ in
  let warranty =
    { name = "warranty"; vars = 2; ranges = [];
      where = [ { e = Var 0; p = ty; v = Thing (thing_named v vo "Computer") }; { e = Var 0; p = bought; v = Var 1 } ];
      head = Give { e = Var 0; p = ty; v = Thing (thing_named v vo "UnderWarranty") } }
  and late =
    { name = "late"; vars = 1; ranges = []; where = [ { e = Var 0; p = ty; v = Val (Link (thing_named v vo "Invoice")) } ];
      head = Give { e = Var 0; p = ty; v = Thing (thing_named v vo "Late") } }
  in
  ignore (ok (define db [ warranty; late ]));
  let v = view db in
  let px = [ "", ns; "rdfs", T.rdfs; "xsd", T.xsd ] in
  let printed (m : module_) = List.sort compare (List.map (fun (a, _) -> O.print_axiom px a) m.axioms) in
  let show (m : module_) = List.iter (fun l -> print_endline ("    " ^ l)) (printed m) in
  print_endline "- module: the axioms a signature takes";
  let m = module_of v vo ~signature:[ ns ^ "Laptop" ] ~data:false in
  let want =
    List.sort compare
      [ "SubClassOf(:Laptop :Computer)"; "SubClassOf(:Computer :Equipment)"; "SubClassOf(:Equipment :Asset)";
        "SubClassOf(:Laptop ObjectSomeValuesFrom(:hasBattery :Battery))"; "SubObjectPropertyOf(:hasBattery :hasPart)";
        "EquivalentClasses(:Portable ObjectIntersectionOf(:Computer ObjectSomeValuesFrom(:hasBattery :Battery)))";
        "Declaration(Class(:Laptop))"; "Declaration(Class(:Computer))"; "Declaration(Class(:Equipment))"; "Declaration(Class(:Asset))";
        "Declaration(Class(:Portable))"; "Declaration(Class(:Battery))"; "Declaration(ObjectProperty(:hasBattery))";
        "Declaration(ObjectProperty(:hasPart))"; "AnnotationAssertion(rdfs:label :Laptop \"Ordinateur portable\"@fr)" ]
  in
  let ok1 = printed m = want in
  if not ok1 then show m;
  check "module: Σ = {Laptop} keeps the axioms that matter, and not locatedIn's domain, Invoice, Pet or the assertion" ok1;
  check "module: its signature, grown"
    (m.signature = List.sort compare (List.map (( ^ ) ns) [ "Laptop"; "Computer"; "Equipment"; "Asset"; "Portable"; "Battery"; "hasBattery"; "hasPart" ]));
  check "module: no rule reads only Σ: none" (m.rules = []);
  print_endline "- module: rules";
  let mb = module_of v vo ~signature:[ ns ^ "Laptop"; ns ^ "bought" ] ~data:false in
  check "module: rules: warranty in, late out (its class a value, as a Cesia rule names it), once bought is in Σ" (mb.rules = [ "warranty" ]);
  check "module: a rule's symbols join Σ: the class it gives" (List.mem (ns ^ "UnderWarranty") mb.signature && List.mem "Declaration(Class(:UnderWarranty))" (printed mb));
  check "module: a property by its handle's name, as by its IRI"
    (let name = (Option.get (Schema.find v.schema bought)).name in
     (module_of v vo ~signature:[ ns ^ "Laptop"; name ] ~data:false).rules = [ "warranty" ]);
  print_endline "- module: the module alone entails the same about Σ";
  let turtle = Rdf_module.text m Rdf.Turtle in
  let mdb, mvo, md = db_of ~el:true Rdf.Turtle turtle in
  let wdb, wvo, wd = db_of ~el:true Rdf.Functional park in
  let laptop = ns ^ "Laptop" in
  let expected = List.sort compare (List.map (( ^ ) ns) [ "Asset"; "Computer"; "Equipment"; "Portable" ]) in
  let got_m = supers mdb mvo md laptop and got_w = supers wdb wvo wd laptop in
  if got_m <> expected then List.iter print_endline got_m;
  check "module: the module alone entails the same about Σ: Laptop under Computer, Equipment, Asset and Portable" (got_m = expected && got_w = expected);
  print_endline "- module: data";
  let md_ = module_of v vo ~signature:[ laptop ] ~data:true in
  check "module: data = true keeps the assertion" (List.mem "ClassAssertion(:Laptop :lea-screen)" (printed md_) && not (List.mem "ClassAssertion(:Laptop :lea-screen)" (printed m)));
  check "module: data = true, the bought fact joins, and with it warranty" (md_.rules = [ "warranty" ]);
  print_endline "- module: without data the individuals are not read; past their bound, a module and an OWL dump stop";
  let assertion (a, _) = let t = O.print_axiom px a in String.starts_with ~prefix:"ClassAssertion(" t || String.starts_with ~prefix:"DataPropertyAssertion(" t in
  check "module: data = false reads no individual's fact, data = true reads them"
    ((not (List.exists assertion (axioms ~tbox:true v vo))) && List.exists assertion (axioms v vo));
  check "module: past its bound of triples, Too_large" (match module_of ~max:5 v vo ~signature:[ laptop ] ~data:false with _ -> false | exception Rdf_out.Too_large _ -> true);
  check "dump: the functional syntax past its bound, Too_large"
    (match Rdf_dump.dump v vo (Rdf_out.writer ~max:5 Rdf.Functional ignore) with _ -> false | exception Rdf_out.Too_large _ -> true);
  check "dump: the functional syntax within it, written" (match Rdf_dump.dump v vo (Rdf_out.writer ~max:10_000 Rdf.Functional ignore) with _ -> true | exception Rdf_out.Too_large _ -> false);
  print_endline "- module: a property that is an individual of the ontology's own classes keeps its axioms without the data";
  (let doc =
     "@prefix : <" ^ ns ^ "> . @prefix owl: <http://www.w3.org/2002/07/owl#> . @prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .\n"
     ^ ":hasPart a owl:ObjectProperty, :CoreRelation ; rdfs:subPropertyOf :related . :related a owl:ObjectProperty .\n"
     ^ ":partOf a :CoreRelation ; owl:inverseOf :hasPart .\n"
     ^ ":Engine a owl:Class ; rdfs:subClassOf [ a owl:Restriction ; owl:onProperty :hasPart ; owl:someValuesFrom :Bolt ] .\n"
     ^ ":v8 a :Engine ; rdfs:label \"V8\" ; :hasPart :b1 .\n"
   in
   let db, vo, _ = db_of Rdf.Turtle doc in
   let m = printed (module_of (view db) vo ~signature:[ ns ^ "Engine" ] ~data:false) in
   if not (List.mem "SubObjectPropertyOf(:hasPart :related)" m) then List.iter print_endline m;
   check "module: hasPart typed by CoreRelation keeps its superproperty" (List.mem "SubObjectPropertyOf(:hasPart :related)" m);
   let all = List.map (fun (a, _) -> O.print_axiom px a) (axioms ~tbox:true (view db) vo) in
   check "axioms: partOf, typed by CoreRelation alone, keeps its inverse"
     (List.exists (fun a -> String.starts_with ~prefix:"InverseObjectProperties(" a) all);
   check "axioms: without data, v8's assertions are left out" (not (List.exists (fun a -> Rdf_util.find_sub a ":v8" <> None) all)));
  print_endline "- module: locality, case by case";
  let inside s = List.mem s [ "http://e/A"; "http://e/r"; "http://e/d" ] in
  let ax text = List.hd (Rdf_ofn.document (Rdf_src.of_string ("Prefix(:=<http://e/>)\nOntology(" ^ text ^ ")"))).axioms in
  let local_ text = Rdf_module.local inside (ax text) in
  List.iter
    (fun (text, want) -> check (Printf.sprintf "module: %s is %slocal" text (if want then "" else "not ")) (local_ text = want))
    [ "SubClassOf(:B :A)", true; "SubClassOf(:A :B)", false; "SubClassOf(:A owl:Thing)", true;
      "SubClassOf(owl:Thing ObjectSomeValuesFrom(:s :B))", false; "SubClassOf(:A ObjectAllValuesFrom(:s :B))", true;
      "SubClassOf(:A ObjectMaxCardinality(1 :s))", true; "SubClassOf(:A ObjectMinCardinality(0 :r :A))", true;
      "SubClassOf(ObjectSomeValuesFrom(:r :B) :A)", true; "SubClassOf(ObjectIntersectionOf(:A :B) :C)", true;
      "SubClassOf(ObjectUnionOf(:A :B) :C)", false; "SubClassOf(ObjectComplementOf(:A) :B)", false;
      "EquivalentClasses(:B :C)", true; "EquivalentClasses(:A :C)", false; "DisjointClasses(:A :B :C)", true; "DisjointClasses(:A owl:Thing :B)", false;
      "DisjointUnion(:B :C :D)", true; "DisjointUnion(:A :C :D)", false;
      "SubObjectPropertyOf(:s :r)", true; "SubObjectPropertyOf(ObjectPropertyChain(:r :s) :t)", true; "SubObjectPropertyOf(:r :s)", false;
      "SubObjectPropertyOf(:r owl:topObjectProperty)", true; "InverseObjectProperties(:s :t)", true; "InverseObjectProperties(:r :t)", false;
      "ObjectPropertyDomain(:s :A)", true; "ObjectPropertyRange(:r :B)", false; "TransitiveObjectProperty(:s)", true;
      "ReflexiveObjectProperty(:s)", false; "FunctionalObjectProperty(ObjectInverseOf(:r))", false;
      "SubDataPropertyOf(:e :d)", true; "DataPropertyRange(:d xsd:integer)", false; "DataPropertyRange(:d rdfs:Literal)", true;
      "SubClassOf(:A DataSomeValuesFrom(:e xsd:integer))", false; "SubClassOf(DataHasValue(:e \"1\") :B)", true;
      "HasKey(:B (:r) ())", true; "HasKey(:A (:r) ())", false; "DatatypeDefinition(:t xsd:integer)", true;
      "ClassAssertion(:A :a)", false; "ClassAssertion(owl:Thing :a)", true; "ObjectPropertyAssertion(:s :a :b)", false;
      "NegativeObjectPropertyAssertion(:s :a :b)", true; "SameIndividual(:a :b)", false;
      "Declaration(Class(:B))", true; "AnnotationAssertion(rdfs:label :B \"b\")", true ];
  Printf.printf "module: %d checks, %d failures\n" !checks !failures;
  exit (if !failures = 0 then 0 else 1)
