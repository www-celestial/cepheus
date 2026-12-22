(* The EL reasoner in a database (Cepheus.Dl): its rule turns it on and off, an ontology written as facts of the owl/
   vocabulary is classified and its individuals realised, the results are derived facts of the dl/ properties kept
   up to date at each group (an axiom added, one retracted, data written), writes of them are refused, why gives a
   justification, an inconsistent ontology is reported. *)

open Cepheus
open Cepheus_dl
module C = Check

let ok = function Ok x -> x | Error e -> failwith (message e)
let section name = Printf.printf "- %s\n%!" name
let contains s sub = let n = String.length sub in let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in go 0

type env = {
  db : db;
  d : Dl.t;
  site : int;
  part : int;
  cls : (string, int) Hashtbl.t;
}

let o e = e.d.owl

let setup () =
  let db = fork empty in
  let d = ok (Dl.setup db) in
  let[@warning "-8"] [ name; site; part ] =
    ok (declare db [ prop "t/name" Ttext; prop ~many:true "t/site" Tlink; prop ~many:true "t/partOf" Tlink ])
  in
  let names = [ "Heart"; "Organ"; "BodyPart"; "Disease"; "HeartDisease"; "OrganDisease"; "Endocarditis"; "Inflammation"; "Endocardium"; "Bad"; "X" ] in
  let r = ok (write db (List.mapi (fun i n -> Add (-(i + 1), name, Text n)) names)) in
  let cls = Hashtbl.create 16 in
  List.iteri (fun i n -> Hashtbl.replace cls n (thing r (-(i + 1)))) names;
  { db; d; site; part; cls }

let c e n = Hashtbl.find e.cls n

(* the ontology of bench t1: chains, ranges, disjointness *)
let ontology e =
  let o = o e in
  let sub a b = Add (c e a, o.sub_class_of, Link (c e b)) in
  ok (write e.db
        [ sub "Heart" "Organ"; sub "Organ" "BodyPart";
          (* HeartDisease ≡ Disease ⊓ ∃site.Heart, OrganDisease ≡ Disease ⊓ ∃site.Organ: -1, -2 restrictions, -3, -4 intersections *)
          Add (-1, o.on_property, Link e.site); Add (-1, o.some_values_from, Link (c e "Heart"));
          Add (-3, o.intersection_of, Link (c e "Disease")); Add (-3, o.intersection_of, Link (-1));
          Add (c e "HeartDisease", o.equivalent_class, Link (-3));
          Add (-2, o.on_property, Link e.site); Add (-2, o.some_values_from, Link (c e "Organ"));
          Add (-4, o.intersection_of, Link (c e "Disease")); Add (-4, o.intersection_of, Link (-2));
          Add (c e "OrganDisease", o.equivalent_class, Link (-4));
          (* Endocarditis ⊑ Inflammation ⊓ ∃site.Endocardium; Endocardium ⊑ ∃partOf.Heart *)
          sub "Endocarditis" "Inflammation"; Add (-5, o.on_property, Link e.site); Add (-5, o.some_values_from, Link (c e "Endocardium"));
          Add (c e "Endocarditis", o.sub_class_of, Link (-5)); sub "Inflammation" "Disease";
          Add (-6, o.on_property, Link e.part); Add (-6, o.some_values_from, Link (c e "Heart"));
          Add (c e "Endocardium", o.sub_class_of, Link (-6));
          (* partOf transitive, site ∘ partOf ⊑ site, the range of site is BodyPart *)
          Add (-7, o.property, Link e.part); Add (-7, o.transitive, Bool true);
          Add (-8, o.chain_of, Link e.site); Add (-8, o.first, Link e.site); Add (-8, o.second, Link e.part);
          Add (-9, o.property, Link e.site); Add (-9, o.range, Link (c e "BodyPart"));
          Add (c e "Disease", o.disjoint_with, Link (c e "BodyPart"));
          (* Bad ⊑ Disease ⊓ Organ, X ⊑ ∃site.Disease: both unsatisfiable *)
          sub "Bad" "Disease"; sub "Bad" "Organ";
          Add (-10, o.on_property, Link e.site); Add (-10, o.some_values_from, Link (c e "Disease"));
          Add (c e "X", o.sub_class_of, Link (-10)) ])

let has v e p x = List.mem x (values v e p)
let n_facts v p = let n = ref 0 in Store.iter_prop v p (fun _ _ -> incr n); !n

let classification () =
  let e = setup () in
  let r = ontology e in
  ignore r;
  ignore (ok (define e.db [ Dl.el e.d ]));
  let v = view e.db in
  let sub a b = has v (c e a) e.d.sub_class_of (Link (c e b)) in
  C.check (sub "Endocarditis" "HeartDisease") "Endocarditis ⊑ HeartDisease (the chain)";
  C.check (sub "Endocarditis" "OrganDisease") "Endocarditis ⊑ OrganDisease";
  C.check (sub "HeartDisease" "OrganDisease") "HeartDisease ⊑ OrganDisease";
  C.check (sub "Heart" "BodyPart") "Heart ⊑ BodyPart (closure)";
  C.check (not (sub "OrganDisease" "HeartDisease")) "OrganDisease is not below HeartDisease";
  C.check (has v (c e "Bad") e.d.equivalent_class (Link (o e).nothing)) "Bad is unsatisfiable";
  C.check (has v (c e "X") e.d.equivalent_class (Link (o e).nothing)) "X is unsatisfiable (the range)";
  C.check (has v (c e "Heart") e.d.direct_sub_class_of (Link (c e "Organ"))) "Heart's direct parent is Organ";
  C.check (not (has v (c e "Heart") e.d.direct_sub_class_of (Link (c e "BodyPart")))) "BodyPart is not a direct parent of Heart";
  C.check (has v (c e "BodyPart") e.d.direct_sub_class_of (Link (o e).thing)) "BodyPart's parent is owl:Thing";
  C.check (has v (c e "HeartDisease") e.d.direct_sub_class_of (Link (c e "OrganDisease"))) "HeartDisease's parent is OrganDisease";
  (* the anonymous expressions are not classified *)
  C.check (List.for_all (fun (_, x) -> x <> Link 0) (get v (c e "Heart"))) "no fact names thing 0";
  (* an axiom retracted: the subsumptions it made go *)
  ignore (ok (write e.db [ Retract (c e "Organ", (o e).sub_class_of, Link (c e "BodyPart")) ]));
  let v = view e.db in
  C.check (not (has v (c e "Heart") e.d.sub_class_of (Link (c e "BodyPart")))) "after the retraction, Heart is not below BodyPart";
  C.check (has v (c e "X") e.d.equivalent_class (Link (o e).nothing)) "X still unsatisfiable (it needs no Organ ⊑ BodyPart)";
  C.check (not (has v (c e "Bad") e.d.equivalent_class (Link (o e).nothing))) "Bad satisfiable now (a Disease and an Organ, no longer a BodyPart)";
  (* written again *)
  ignore (ok (write e.db [ Add (c e "Organ", (o e).sub_class_of, Link (c e "BodyPart")) ]));
  let v = view e.db in
  C.check (has v (c e "Heart") e.d.sub_class_of (Link (c e "BodyPart"))) "written again, Heart ⊑ BodyPart again";
  e

let realisation e =
  let o = o e in
  let r = ok (write e.db [ Add (-1, o.type_, Link (c e "Endocarditis")); Add (-2, o.type_, Link (c e "Disease")); Add (-2, e.site, Link (-3)); Add (-3, o.type_, Link (c e "Heart")) ]) in
  let e1 = thing r (-1) and d2 = thing r (-2) and h2 = thing r (-3) in
  let v = view e.db in
  C.check (has v e1 e.d.type_ (Link (c e "HeartDisease"))) "e1 is a HeartDisease";
  C.check (has v e1 e.d.direct_type (Link (c e "Endocarditis"))) "e1's most specific type is Endocarditis";
  C.check (not (has v e1 e.d.direct_type (Link (c e "Disease")))) "Disease is not e1's most specific type";
  C.check (has v d2 e.d.type_ (Link (c e "HeartDisease"))) "d2 (site h2, a heart) is a HeartDisease";
  C.check (has v h2 e.d.type_ (Link (c e "BodyPart"))) "h2 is a BodyPart (the range of site, and Heart ⊑ BodyPart)";
  (* the data retracted: its types go *)
  ignore (ok (write e.db [ Retract (d2, e.site, Link h2) ]));
  let v = view e.db in
  C.check (not (has v d2 e.d.type_ (Link (c e "HeartDisease")))) "without its site, d2 is no HeartDisease";
  C.check (has v d2 e.d.type_ (Link (c e "Disease"))) "d2 is still a Disease"

let refusals e =
  let v = view e.db in
  (match write e.db [ Add (c e "Heart", e.d.sub_class_of, Link (c e "Disease")) ] with
   | Error (Invalid m) -> C.check (String.length m > 0) "asserting a dl/ fact is refused: %s" m
   | Ok _ -> C.fail "asserting a dl/ fact is accepted"
   | Error e -> C.fail "asserting a dl/ fact: %s" (message e));
  (match write e.db [ Retract (c e "Heart", e.d.sub_class_of, Link (c e "BodyPart")) ] with
   | Error (Invalid m) ->
     let contains s sub = let n = String.length sub in let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in go 0 in
     C.check (contains m "dl/el") "retracting a dl/ fact is refused, naming the reasoner: %s" m
   | Ok _ -> C.fail "retracting a dl/ fact is accepted"
   | Error e -> C.fail "retracting a dl/ fact: %s" (message e));
  C.check (group (view e.db) = group v) "nothing written"

let proofs e =
  let v = view e.db in
  match why v (c e "Endocarditis") e.d.sub_class_of (Link (c e "HeartDisease")) with
  | Some (By { rule; from; _ }) ->
    C.check (rule = "dl/el") "the proof's rule is dl/el (%s)" rule;
    let leaves = List.filter_map (function Given g -> Some (g.e, g.p, g.v) | By _ -> None) from in
    let o = o e in
    C.check (List.mem (c e "Endocarditis", o.sub_class_of, Link (c e "Inflammation")) leaves) "the justification holds Endocarditis ⊑ Inflammation";
    C.check (not (List.exists (fun (x, p, _) -> x = c e "Bad" && p = o.sub_class_of) leaves)) "it does not hold Bad's axioms (minimal)";
    Printf.printf "  justification of Endocarditis ⊑ HeartDisease: %d facts\n" (List.length leaves)
  | Some (Given _) -> C.fail "a dl/ fact given"
  | None -> C.fail "no proof of a dl/ fact"

let inconsistent e =
  let o = o e in
  (* an individual both a Disease and a BodyPart *)
  let r = ok (write e.db [ Add (-1, o.type_, Link (c e "Disease")); Add (-1, o.type_, Link (c e "Heart")) ]) in
  let x = thing r (-1) in
  let v = view e.db in
  C.check (has v o.thing e.d.equivalent_class (Link o.nothing)) "inconsistent: owl:Thing ≡ owl:Nothing";
  C.check (n_facts v e.d.sub_class_of = 0) "inconsistent: no subsumption is given";
  C.check (values v x o.type_ <> []) "the data reads on";
  ignore (ok (write e.db [ Retract (x, o.type_, Link (c e "Heart")) ]));
  let v = view e.db in
  C.check (not (has v o.thing e.d.equivalent_class (Link o.nothing))) "consistent again";
  C.check (n_facts v e.d.sub_class_of > 0) "the subsumptions are back"

(* ---- rules above the reasoner: they read its facts, and run after it ---- *)

type shop = { sdb : db; sd : Dl.t; laptop : int; computer : int; warranty : int; covers : int }

let shop () =
  let db = fork empty in
  let d = ok (Dl.setup db) in
  let[@warning "-8"] [ name; warranty; covers ] =
    ok (declare db [ prop "t/name" Ttext; prop ~many:true "t/warranty" Tbool; prop ~many:true "t/covers" Tlink ])
  in
  let r = ok (write db [ Add (-1, name, Text "Laptop"); Add (-2, name, Text "Computer") ]) in
  let laptop = thing r (-1) and computer = thing r (-2) in
  ignore (ok (write db [ Add (laptop, d.owl.sub_class_of, Link computer) ]));
  ignore (ok (define db [ Dl.el d ]));
  { sdb = db; sd = d; laptop; computer; warranty; covers }

(* every inferred Computer has a warranty *)
let warranty_rule s =
  { name = "t/warranties"; vars = 1; where = [ { e = Var 0; p = s.sd.type_; v = Thing s.computer } ]; ranges = [];
    head = Give { e = Var 0; p = s.warranty; v = Val (Bool true) } }

let reads_type () =
  let s = shop () in
  ignore (ok (define s.sdb [ warranty_rule s ]));
  let r = ok (write s.sdb [ Add (-1, s.sd.owl.type_, Link s.laptop) ]) in
  let i = thing r (-1) in
  C.check (has (view s.sdb) i s.sd.type_ (Link s.computer)) "the reasoner: an inferred Computer";
  C.check (has (view s.sdb) i s.warranty (Bool true)) "a rule reads dl/Type: the Laptop has a warranty";
  s, i

let follows_retraction (s, i) =
  ignore (ok (write s.sdb [ Retract (s.laptop, s.sd.owl.sub_class_of, Link s.computer) ]));
  C.check (not (has (view s.sdb) i s.sd.type_ (Link s.computer))) "the axiom retracted: no longer a Computer";
  C.check (values (view s.sdb) i s.warranty = []) "and its warranty is gone";
  ignore (ok (write s.sdb [ Add (s.laptop, s.sd.owl.sub_class_of, Link s.computer) ]));
  C.check (has (view s.sdb) i s.warranty (Bool true)) "written again: the warranty again"

let cycle_refused () =
  let s = shop () in
  let back = { name = "t/back"; vars = 2; where = [ { e = Var 0; p = s.sd.sub_class_of; v = Var 1 } ]; ranges = [];
               head = Give { e = Var 0; p = s.sd.owl.sub_class_of; v = Var 1 } } in
  (match define s.sdb [ back ] with
   | Error (Invalid m) ->
     C.check (contains m "cycle: t/back reads dl/SubClassOf and gives owl/SubClassOf, which the reasoner reads") "refused with its cycle: %s" m
   | Ok _ -> C.fail "a rule that gives owl/SubClassOf from dl/SubClassOf is accepted"
   | Error e -> C.fail "the cycle: %s" (message e));
  (* through another rule *)
  let mid = ok (declare s.sdb [ prop ~many:true "t/mid" Tlink ]) |> List.hd in
  let r1 = { name = "t/one"; vars = 2; where = [ { e = Var 0; p = s.sd.type_; v = Var 1 } ]; ranges = []; head = Give { e = Var 0; p = mid; v = Var 1 } } in
  let r2 = { name = "t/two"; vars = 2; where = [ { e = Var 0; p = mid; v = Var 1 } ]; ranges = []; head = Give { e = Var 0; p = s.sd.owl.type_; v = Var 1 } } in
  (match define s.sdb [ r1; r2 ] with
   | Error (Invalid m) -> C.check (contains m "cycle: t/two reads dl/Type and gives owl/Type, which the reasoner reads") "through a rule: %s" m
   | Ok _ -> C.fail "a cycle through a rule is accepted"
   | Error e -> C.fail "the cycle through a rule: %s" (message e));
  C.check (Schema.rules (view s.sdb).schema |> List.length = 1) "nothing defined but dl/el"

let axioms_name_upper () =
  let s = shop () in
  let covering = { name = "t/covering"; vars = 1; where = [ { e = Var 0; p = s.sd.type_; v = Thing s.computer } ]; ranges = [];
                   head = Give { e = Var 0; p = s.covers; v = Var 0 } } in
  ignore (ok (define s.sdb [ covering ]));
  (match write s.sdb [ Add (-1, s.sd.owl.on_property, Link s.covers); Add (-1, s.sd.owl.some_values_from, Link s.computer);
                       Add (s.laptop, s.sd.owl.sub_class_of, Link (-1)) ] with
   | Error (Invalid m) -> C.check (contains m "the axioms now name t/covers, which rule t/covering gives from the reasoner's facts") "refused: %s" m
   | Ok _ -> C.fail "an axiom naming t/covers, which an upper rule gives, is accepted"
   | Error e -> C.fail "the axiom naming t/covers: %s" (message e));
  match write s.sdb [ Add (-1, s.sd.owl.property, Link s.covers); Add (-1, s.sd.owl.transitive, Bool true) ] with
  | Error (Invalid m) -> C.check (contains m "t/covers") "a description of it refused too: %s" m
  | Ok _ -> C.fail "a description of t/covers is accepted"
  | Error e -> C.fail "the description of t/covers: %s" (message e)

(* the rules above the reasoner: found in time linear in the rules (a chain of 1,000 rules, in the order that took one
   pass a step), and kept per rule set, two databases written in turn each keeping theirs *)
let upper_index () =
  let n = 1000 in
  let rule j : Rules.t =
    { name = Printf.sprintf "t/r%d" j; vars = 2; where = [ { e = Var 0; p = 100 + j; v = Var 1 } ]; ranges = [];
      head = Give { e = Var 0; p = 101 + j; v = Var 1 } }
  in
  let rules = Array.init n (fun i -> rule (n - 1 - i)) in
  let t0 = Unix.gettimeofday () in
  let reads = Rules.upper ~out:(fun p -> p = 100) rules in
  let dt = Unix.gettimeofday () -. t0 in
  C.check (Array.for_all (fun o -> o = Some 100) reads && dt < 0.5) "a chain of %d rules above the reasoner, each found, in %.3f s" n dt;
  let a = shop () and b = shop () in
  ignore (ok (define a.sdb [ warranty_rule a ]));
  ignore (ok (define b.sdb [ { (warranty_rule b) with name = "t/other" } ]));
  let ua = Reason.upper_rules (view a.sdb) in
  ignore (Reason.upper_rules (view b.sdb));
  C.check (Reason.upper_rules (view a.sdb) == ua && List.length ua = 1) "the rules above the reasoner kept per rule set: two databases in turn"

let off e =
  ignore (ok (undefine e.db [ "dl/el" ]));
  let v = view e.db in
  C.check (List.for_all (fun p -> n_facts v p = 0) [ e.d.sub_class_of; e.d.direct_sub_class_of; e.d.equivalent_class; e.d.type_; e.d.direct_type ])
    "undefined: every dl/ fact is gone";
  ignore (ok (define e.db [ Dl.el e.d ]));
  C.check (n_facts (view e.db) e.d.sub_class_of > 0) "defined again: classified again"

(* ---- an ontology as an RDF load leaves it ---- *)

(* the facts Cepheus_rdf writes for a Turtle ontology: each IRI a thing with rdf/iri, the triples as loaded in the
   loader's properties (rdf/<predicate IRI>), the OWL vocabulary mapped to owl/ facts, every rdf:type an owl/Type:
   blank nodes are anonymous (a labelled one too), declarations (rdf:type owl:Class, owl:NamedIndividual,
   owl:Restriction) are no class assertions *)
let rdf_load () =
  let db = fork empty in
  let d = ok (Dl.setup db) in
  let o = d.owl in
  let owl = "http://www.w3.org/2002/07/owl#" and ex = "http://example.org/med#" in
  let[@warning "-8"] [ iri; raw_onp; raw_type; part ] =
    ok (declare db [ prop ~many:true "rdf/iri" Ttext; prop ~many:true ("rdf/" ^ owl ^ "onProperty") Tlink;
                     prop ~many:true "rdf/http://www.w3.org/1999/02/22-rdf-syntax-ns#type" Tlink; prop ~many:true "rdf/http://example.org/med#partOf" Tlink ])
  in
  let names = [ ex ^ "Heart"; ex ^ "Organ"; ex ^ "Endocardium"; owl ^ "Class"; owl ^ "Restriction"; owl ^ "NamedIndividual"; ex ^ "e1"; "_:f00d:r2"; ex ^ "partOf" ] in
  let r = ok (write db (List.mapi (fun i n -> Add (-(i + 1), iri, Text n)) names)) in
  let t n = thing r (-(1 + Option.get (List.find_index (( = ) n) names))) in
  let heart = t (ex ^ "Heart") and organ = t (ex ^ "Organ") and endo = t (ex ^ "Endocardium") and cls = t (owl ^ "Class")
  and restr = t (owl ^ "Restriction") and ni = t (owl ^ "NamedIndividual") and e1 = t (ex ^ "e1") and r2 = t "_:f00d:r2" in
  (* Endocardium ⊑ ∃partOf.Heart through a blank node (no IRI) and Heart ⊑ ∃partOf.Organ through a labelled one *)
  let r =
    ok (write db
          ([ Add (heart, o.sub_class_of, Link r2); Add (r2, o.on_property, Link part); Add (r2, o.some_values_from, Link organ);
             Add (r2, raw_onp, Link (t (ex ^ "partOf"))); Add (r2, o.type_, Link restr); Add (r2, raw_type, Link restr);
             Add (-1, o.on_property, Link part); Add (-1, o.some_values_from, Link heart); Add (-1, raw_onp, Link (t (ex ^ "partOf")));
             Add (-1, o.type_, Link restr); Add (-1, raw_type, Link restr); Add (endo, o.sub_class_of, Link (-1));
             Add (e1, o.type_, Link ni); Add (e1, o.type_, Link endo) ]
           @ List.concat_map (fun c -> [ Add (c, o.type_, Link cls); Add (c, raw_type, Link cls) ]) [ heart; organ; endo ]))
  in
  let blank = thing r (-1) in
  ignore (ok (define db [ Dl.el d ]));
  let v = view db in
  C.check (values v endo d.sub_class_of = []) "rdf: Endocardium's subsumers are no blank nodes";
  C.check (values v heart d.sub_class_of = []) "rdf: a labelled blank node is anonymous";
  C.check (n_facts v d.sub_class_of = 0 && values v blank d.sub_class_of = [] && values v r2 d.sub_class_of = []) "rdf: no subsumption of a blank node";
  C.check (List.sort compare (values v e1 d.type_) = [ Link endo ]) "rdf: e1 is an Endocardium, its declaration no type";
  C.check (values v heart d.type_ = [] && values v cls d.type_ = []) "rdf: a declared class is no individual";
  (* the realisation of a later group skips declarations too *)
  let r = ok (write db [ Add (-1, iri, Text (ex ^ "e2")); Add (-1, o.type_, Link ni); Add (-1, o.type_, Link heart); Add (-2, iri, Text (ex ^ "Lung")); Add (-2, o.type_, Link cls) ]) in
  let v = view db in
  C.check (values v (thing r (-1)) d.type_ = [ Link heart ] && values v (thing r (-1)) d.direct_type = [ Link heart ]) "rdf: e2, written later, is a Heart only";
  C.check (values v (thing r (-2)) d.type_ = []) "rdf: Lung, declared later, is no individual"

(* ---- an ontology in Turtle, through Cepheus_rdf ---- *)

let turtle = {|@prefix : <http://example.org/med#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix xsd: <http://www.w3.org/2001/XMLSchema#> .
<http://example.org/med> a owl:Ontology .
:Heart a owl:Class ; rdfs:subClassOf :Organ .
:Organ a owl:Class .
:Disease a owl:Class .
:Inflammation a owl:Class ; rdfs:subClassOf :Disease .
:Endocardium a owl:Class ; rdfs:subClassOf [ a owl:Restriction ; owl:onProperty :partOf ; owl:someValuesFrom :Heart ] .
:HeartDisease a owl:Class ; owl:equivalentClass [ a owl:Class ; owl:intersectionOf ( :Disease [ a owl:Restriction ; owl:onProperty :findingSite ; owl:someValuesFrom :Heart ] ) ] .
:Endocarditis a owl:Class ; rdfs:subClassOf :Inflammation , [ a owl:Restriction ; owl:onProperty :findingSite ; owl:someValuesFrom :Endocardium ] .
:partOf a owl:ObjectProperty , owl:TransitiveProperty , owl:ReflexiveProperty .
:findingSite a owl:ObjectProperty ; owl:propertyChainAxiom ( :findingSite :partOf ) .
:HeartPart a owl:Class ; owl:equivalentClass [ a owl:Restriction ; owl:onProperty :partOf ; owl:someValuesFrom :Heart ] .
:loves a owl:ObjectProperty .
:Narcissist a owl:Class ; owl:equivalentClass [ a owl:Restriction ; owl:onProperty :loves ; owl:hasSelf true ] .
:Lover a owl:Class ; owl:equivalentClass [ a owl:Restriction ; owl:onProperty :loves ; owl:someValuesFrom owl:Thing ] .
:finding a owl:NamedIndividual , :Endocarditis .
:Q1 rdfs:subClassOf [ a owl:Restriction ; owl:onProperty :hasPart ; owl:qualifiedCardinality "1"^^xsd:nonNegativeInteger ; owl:onClass :Heart ] .
:Q2 owl:equivalentClass [ a owl:Restriction ; owl:onProperty :hasPart ; owl:qualifiedCardinality "1"^^xsd:nonNegativeInteger ; owl:onClass :Organ ] .
:Q3 rdfs:subClassOf [ a owl:Restriction ; owl:onProperty :hasPart ; owl:qualifiedCardinality "1"^^xsd:nonNegativeInteger ; owl:onClass :Organ ] .
:Q4 rdfs:subClassOf _:q4 .
_:q4 a owl:Restriction ; owl:onProperty :hasPart ; owl:qualifiedCardinality "1"^^xsd:nonNegativeInteger ; owl:onClass :Organ .
:weight a owl:DatatypeProperty .
:V1 owl:equivalentClass _:v1 .
_:v1 a owl:Restriction ; owl:onProperty :weight ; owl:hasValue 11 .
:V2 owl:equivalentClass _:v2 .
_:v2 a owl:Restriction ; owl:onProperty :weight ; owl:hasValue 11 .
|}

let rdf_turtle () =
  let db = fork empty in
  let vo = ok (Cepheus_rdf.setup db) in
  let d = ok (Dl.setup db) in
  (match Cepheus_rdf.load_string db vo (Cepheus_rdf.options Cepheus_rdf.Turtle) turtle with
   | Ok _ -> ()
   | Error (e, _) -> failwith (Cepheus_rdf.load_error_message e));
  let rep = ok (Cepheus_rdf.map_owl db vo) in
  ignore (ok (define db (Cepheus_rdf.rules (view db) vo)));
  ignore (ok (define db [ Dl.el d ]));
  let v = view db in
  let t n = Option.get (Cepheus_rdf.thing v vo ("http://example.org/med#" ^ n)) in
  let is a b = has v (t a) d.sub_class_of (Link (t b)) in
  C.check (is "Endocarditis" "HeartDisease" && is "Endocarditis" "Disease" && is "HeartDisease" "Disease") "turtle: Endocarditis is a HeartDisease";
  C.check (is "Heart" "HeartPart" && is "Endocardium" "HeartPart") "turtle: owl:ReflexiveProperty: a Heart is part of a Heart";
  C.check (is "Narcissist" "Lover") "turtle: owl:hasSelf: a Narcissist loves someone";
  (* cardinalities, outside EL: atomic classes keyed by all their triples, never two different ones made one *)
  C.check (not (is "Q1" "Q2")) "turtle: exactly 1 hasPart Heart is not exactly 1 hasPart Organ";
  C.check (is "Q3" "Q2") "turtle: the same cardinality written twice is one class";
  C.check (is "Q4" "Q2" && is "V1" "V2" && is "V2" "V1") "turtle: and so under two blank node labels (a cardinality, a data hasValue)";
  if Sys.getenv_opt "EL_DEBUG" <> None then begin
    let name x = match Cepheus_rdf.iri v vo x with Cepheus_rdf.Iri s -> s | Blank b -> "_:" ^ b | _ -> "?" in
    Store.iter_prop v d.sub_class_of (fun e w -> Printf.printf "  SUB %s %s\n" (name e) (name w));
    List.iter print_endline (Cepheus_rdf.owl_report_lines rep);
    let r = El_view.read v (Option.get (El_view.vocab v)) in
    Array.iter (fun (it : El_ast.item) -> match it.ax with Sub (a, b) -> Printf.printf "  ax sub %s %s\n" (El_ast.text a) (El_ast.text b) | Equiv l -> Printf.printf "  ax equiv %s\n" (String.concat " " (List.map El_ast.text l)) | _ -> ()) r.onto.items
  end;
  C.check (n_facts v d.sub_class_of = 13) "turtle: 13 subsumptions, no blank node (%d)" (n_facts v d.sub_class_of);
  C.check (List.sort compare (values v (t "finding") d.type_) = List.sort compare (List.map (fun n -> Link (t n)) [ "Disease"; "Endocarditis"; "HeartDisease"; "Inflammation" ]))
    "turtle: the finding's four types, owl:NamedIndividual none";
  C.check (n_facts v d.type_ = 4) "turtle: no declaration is a type";
  C.check (not (List.exists (fun l -> Cepheus_rdf.Rdf_util.find_sub l "hasSelf" <> None || Cepheus_rdf.Rdf_util.find_sub l "Reflexive" <> None) (Cepheus_rdf.owl_report_lines rep)))
    "turtle: hasSelf and ReflexiveProperty are not reported as not reasoned"

(* ---- random ontologies and data, group by group, against a saturation of everything from scratch ---- *)

(* the reference: the whole view read again (axioms and data), saturated together (El_sat with the individuals'
   contexts, not El_abox's overlay), its subsumptions, unsatisfiable classes and types; and the direct ones found by
   brute force from the saturation's subsumers (not from El_tax's marking): a class's direct parents are the minimal
   ones of its strict subsumers, all the members of each (owl:Thing when it has none, none when it is ⊤), an
   individual's direct types the minimal ones of its types *)
let reference (v : view) =
  match El_view.vocab v with
  | None -> []
  | Some o ->
    let r = El_view.read v o in
    let ix = El_index.build r.onto in
    let s = El_sat.saturate ix in
    let tax = El_tax.build s in
    let named c = Hashtbl.mem r.named c in
    (* the ontology's classes: those its axioms name (a class only the data names is a type, not classified) *)
    let tbn = (El_view.read ~abox:false v o).classified in
    let classified c = Hashtbl.mem tbn c in
    if tax.inconsistent then [ (o.thing, o.out_equiv, o.nothing) ]
    else begin
      let l = ref [] in
      El_tax.iter_closure tax (fun a b -> if classified a && classified b then l := (a, o.out_sub, b) :: !l);
      El_tax.iter_unsat tax (fun a -> if classified a then l := (a, o.out_equiv, o.nothing) :: !l);
      Array.iter (fun a -> List.iter (fun t -> if named t then l := (a, o.out_type, t) :: !l) (El_tax.types tax a)) r.onto.individuals;
      (* the direct ones, by brute force over the saturation of the ontology alone (the base the view's are of) *)
      let tb = El_view.read ~abox:false v o in
      let tix = El_index.build tb.onto in
      let ts = El_sat.saturate tix in
      let sup c = match Hashtbl.find_opt tix.named c with
        | Some k -> let l = ref [] in El_sat.subsumers ts k (fun j -> if tix.kind.(j) = El_index.k_named then l := tix.a1.(j) :: !l); !l
        | None -> [] in
      let below a b = List.mem b (sup a) in
      let unsat c = match Hashtbl.find_opt tix.named c with Some k -> El_sat.unsat ts k | None -> false in
      let tops = if El_sat.unsat ts tix.top then [] else (let l = ref [] in El_sat.subsumers ts tix.top (fun j -> if tix.kind.(j) = El_index.k_named then l := tix.a1.(j) :: !l); !l) in
      Hashtbl.iter
        (fun a () ->
          if classified a && not (unsat a) then
            if List.mem a tops then ()
            else begin
              let strict = List.filter (fun b -> b <> a && classified b && not (List.mem b tops) && not (below b a)) (sup a) in
              let minimal = List.filter (fun b -> not (List.exists (fun c -> below c b && not (below b c)) strict)) strict in
              List.iter (fun b -> l := (a, o.out_direct, b) :: !l) (if minimal = [] then [ o.thing ] else minimal)
            end)
        tbn;
      (* the direct types: over the whole saturation (a type only the data names has its subsumers there) *)
      let wsup c = match Hashtbl.find_opt ix.named c with
        | Some k -> let l = ref [] in El_sat.subsumers s k (fun j -> if ix.kind.(j) = El_index.k_named then l := ix.a1.(j) :: !l); !l
        | None -> [] in
      Array.iter
        (fun a ->
          let types = List.filter named (El_tax.types tax a) in
          List.iter
            (fun t -> if not (List.exists (fun u -> u <> t && List.mem t (wsup u) && not (List.mem u (wsup t))) types) then l := (a, o.out_direct_type, t) :: !l)
            types)
        r.onto.individuals;
      List.sort_uniq compare !l
    end

let observed (v : view) (d : Dl.t) =
  let l = ref [] in
  Store.iter_prop v d.sub_class_of (fun e w -> l := (e, d.sub_class_of, w) :: !l);
  Store.iter_prop v d.equivalent_class (fun e w -> if w = d.owl.nothing then l := (e, d.equivalent_class, w) :: !l);
  Store.iter_prop v d.type_ (fun e w -> l := (e, d.type_, w) :: !l);
  Store.iter_prop v d.direct_sub_class_of (fun e w -> l := (e, d.direct_sub_class_of, w) :: !l);
  Store.iter_prop v d.direct_type (fun e w -> l := (e, d.direct_type, w) :: !l);
  List.sort_uniq compare !l

(* the taxonomy on several domains, its chunks of 3 classes, against one domain: the same supers, direct parents and
   representatives, on random ontologies of [n] classes *)
let taxonomy_domains seeds =
  let chunk = !El_tax.chunk and from = !El_tax.parallel_from in
  El_tax.chunk := 3;
  El_tax.parallel_from := 0;
  for seed = 1 to seeds do
    let rng = Random.State.make [| seed |] in
    let n = 40 in
    let c i = El_ast.Named i in
    let items =
      List.init 60 (fun _ ->
          let a = Random.State.int rng n and b = Random.State.int rng n in
          let ax = match Random.State.int rng 6 with
            | 0 -> El_ast.Equiv [ c a; c b ]
            | 1 -> El_ast.Sub (c a, El_ast.Some_ (0, c b))
            | 2 -> El_ast.Sub (El_ast.Some_ (0, c a), c b)
            | _ -> El_ast.Sub (c a, c b)
          in
          { El_ast.ax; src = 0 })
    in
    let onto = El_ast.make ~classes:(Array.init n Fun.id) (Array.of_list items) in
    let ix = El_index.build onto in
    let s = El_sat.saturate ix in
    let t1 = El_tax.build ~threads:1 s and t4 = El_tax.build ~threads:4 s in
    C.check (t1.rep = t4.rep && t1.supers = t4.supers && t1.direct = t4.direct) "el taxonomy seed %d: 4 domains as 1" seed
  done;
  El_tax.chunk := chunk;
  El_tax.parallel_from := from

let random_sequences ?(upper = false) ?(first = 1) seeds =
  for seed = first to seeds do
    let rng = Random.State.make [| seed |] in
    let db = fork empty in
    let d = ok (Dl.setup db) in
    let o = d.owl in
    let[@warning "-8"] (name :: roles) = ok (declare db (prop "t/name" Ttext :: List.init 3 (fun i -> prop ~many:true (Printf.sprintf "t/r%d" i) Tlink))) in
    let roles = Array.of_list roles in
    (* 8 classes, 6 restrictions and 3 intersections (anonymous), 4 property descriptions, 2 chains, 10 individuals *)
    let r = ok (write db (List.init 8 (fun i -> Add (-(i + 1), name, Text (Printf.sprintf "C%d" i))) @ List.init 10 (fun i -> Add (-(i + 20), name, Text (Printf.sprintf "i%d" i))))) in
    let cls = Array.init 8 (fun i -> thing r (-(i + 1))) and ind = Array.init 10 (fun i -> thing r (-(i + 20))) in
    let pick a = a.(Random.State.int rng (Array.length a)) in
    let r = ok (write db
                  (List.concat (List.init 6 (fun i -> [ Add (-(i + 1), o.on_property, Link (pick roles)); Add (-(i + 1), o.some_values_from, Link (pick cls)) ]))
                   @ List.concat (List.init 3 (fun i -> [ Add (-(i + 10), o.intersection_of, Link (pick cls)); Add (-(i + 10), o.intersection_of, Link (-(1 + Random.State.int rng 6))) ]))
                   @ List.init 3 (fun i -> Add (-(i + 20), o.property, Link roles.(i)))
                   @ List.concat (List.init 2 (fun i -> [ Add (-(i + 30), o.chain_of, Link (pick roles)); Add (-(i + 30), o.first, Link (pick roles)); Add (-(i + 30), o.second, Link (pick roles)) ])))) in
    let rs = Array.init 6 (fun i -> thing r (-(i + 1))) and is = Array.init 3 (fun i -> thing r (-(i + 10))) and ds = Array.init 3 (fun i -> thing r (-(i + 20))) in
    let exprs = Array.concat [ cls; rs; is ] in
    (* above the reasoner: [y t/up c] for each [x dl/Type c] and [x r0 y], data and the reasoner's facts joined *)
    let up = if upper then List.hd (ok (declare db [ prop ~many:true "t/up" Tlink ])) else -1 in
    let up_rule =
      { name = "t/ups"; vars = 3; where = [ { e = Var 0; p = d.type_; v = Var 1 }; { e = Var 0; p = roles.(0); v = Var 2 } ]; ranges = [];
        head = Give { e = Var 2; p = up; v = Var 1 } }
    in
    if upper then ignore (ok (define db [ up_rule ]));
    if Random.State.bool rng then ignore (ok (define db [ Dl.el d ]));
    let defined = ref false in
    (* a random fact of the ontology or the data *)
    let fact () =
      match Random.State.int rng 10 with
      | 0 | 1 -> (pick exprs, o.sub_class_of, Link (pick exprs))
      | 2 -> (pick cls, o.equivalent_class, Link (pick exprs))
      | 3 -> if Random.State.int rng 4 = 0 then (pick cls, o.disjoint_with, Link (pick cls)) else (pick ds, o.transitive, Bool true)
      | 4 -> (pick ds, o.range, Link (pick cls))
      | 5 | 6 -> (pick ind, o.type_, Link (pick exprs))
      | 7 | 8 -> (pick ind, pick roles, Link (pick ind))
      | _ -> (
        match Random.State.int rng 4 with
        | 0 -> (pick ind, o.same_as, Link (pick ind))
        | 1 -> (pick ds, d.reflexive, Bool true)
        | 2 -> (pick rs, o.has_value, Link (pick ind))  (* a nominal: ∃r.{a} beside ∃r.C *)
        | _ -> (pick ind, o.different_from, Link (pick ind)))
    in
    for step = 1 to 25 do
      if step = 8 && not !defined then (defined := true; ignore (define db [ Dl.el d ]));
      let ops = List.init (1 + Random.State.int rng 3) (fun _ -> let e, p, x = fact () in if Random.State.int rng 3 = 0 then Retract (e, p, x) else Add (e, p, x)) in
      (match write db ops with
       | Ok _ -> ()
       | Error e -> if Sys.getenv_opt "EL_DEBUG" <> None then Printf.printf "  step %d refused: %s\n" step (message e));
      if Sys.getenv_opt "EL_DEBUG" <> None then
        Printf.printf "  step %d: %s\n" step (String.concat "; " (List.map (function Add (e, p, x) -> Printf.sprintf "+%d %d %s" e p (Value.to_string x) | Retract (e, p, x) -> Printf.sprintf "-%d %d %s" e p (Value.to_string x) | _ -> "") ops));
      let v = view db in
      if upper then begin
        (* the rule evaluated from scratch on the asserted facts and the reasoner's from scratch *)
        let dl = List.filter_map (fun (e, p, w) -> if p = d.type_ then Some (e, p, Value.Link w) else None) (if El_view.enabled v then reference v else []) in
        let base = C.F.union (C.F.of_list dl) (C.F.filter (fun (_, p, _) -> p = roles.(0)) (C.facts_of_view v)) in
        let want = C.F.filter (fun (_, p, _) -> p = up) (C.least [ up_rule ] base) in
        let got = C.F.filter (fun (_, p, _) -> p = up) (C.facts_of_view v) in
        C.check (C.F.equal want got) "el upper rule seed %d step %d: %d facts of t/up, %d expected" seed step (C.F.cardinal got) (C.F.cardinal want);
        if Sys.getenv_opt "EL_DEBUG" <> None && not (C.F.equal want got) then begin
          let show s = String.concat " " (List.map (fun (e, _, x) -> Printf.sprintf "[%d up %s]" e (Value.to_string x)) (C.F.elements s)) in
          Printf.printf "  up missing: %s\n  up extra: %s\n" (show (C.F.diff want got)) (show (C.F.diff got want))
        end
      end;
      if El_view.enabled v then begin
        let want = reference v and got = observed v d in
        if want <> got then begin
          C.fail "el random seed %d step %d: %d facts, %d expected" seed step (List.length got) (List.length want);
          let show l = String.concat " " (List.map (fun (e, p, w) -> Printf.sprintf "[%d %d %d]" e p w) l) in
          Printf.printf "  missing: %s\n  extra: %s\n" (show (List.filter (fun x -> not (List.mem x got)) want)) (show (List.filter (fun x -> not (List.mem x want)) got));
          if Sys.getenv_opt "EL_DEBUG" <> None then begin
            match El_view.vocab v with
            | Some o ->
              let r = El_view.read v o in
              Array.iter
                (fun (it : El_ast.item) ->
                  let c = El_ast.text in
                  Printf.printf "    %s\n"
                    (match it.ax with
                     | Sub (a, b) -> "sub " ^ c a ^ " " ^ c b
                     | Equiv l -> "equiv " ^ String.concat " " (List.map c l)
                     | Disjoint l -> "disjoint " ^ String.concat " " (List.map c l)
                     | Inst (a, x) -> Printf.sprintf "inst %d %s" a (c x)
                     | Rel (a, p, b) -> Printf.sprintf "rel %d %d %d" a p b
                     | Range (p, x) -> Printf.sprintf "range %d %s" p (c x)
                     | Chain (l, p) -> Printf.sprintf "chain %s %d" (String.concat " " (List.map string_of_int l)) p
                     | Transitive p -> Printf.sprintf "trans %d" p
                     | Reflexive p -> Printf.sprintf "refl %d" p
                     | Same l -> "same " ^ String.concat " " (List.map string_of_int l)
                     | _ -> "other"))
                r.onto.items
            | None -> ()
          end
        end
        else incr C.checks
      end
    done
  done

(* ---- threats ---- *)

(* a tree of classes, [n] of them, each below its parent (n / 2): its classification has about n log n facts *)
let tree db (d : Dl.t) n =
  let[@warning "-8"] [ name ] = ok (declare db [ prop "t/name" Ttext ]) in
  let r = ok (write db (List.init n (fun i -> Add (-(i + 1), name, Text (Printf.sprintf "T%d" i))))) in
  let tbl = Hashtbl.create n in
  List.iter (fun (k, id) -> Hashtbl.replace tbl k id) r.things;
  let c i = Hashtbl.find tbl (-(i + 1)) in
  ignore (ok (write db (List.init (n - 1) (fun i -> Add (c (i + 1), d.owl.sub_class_of, Link (c ((i + 1) / 2)))))));
  ignore c

let count v p = let k = ref 0 in Store.iter_prop v p (fun _ _ -> incr k); !k

let blowup () =
  let db = fork empty in
  let d = ok (Dl.setup db) in
  ignore (tree db d 3000);
  let g = group (view db) in
  let saved = !El_view.caps in
  El_view.caps := { saved with max_conclusions = 20_000 };
  (match define db [ Dl.el d ] with
   | Error (Invalid m) ->
     C.check (String.length m > 0) "an ontology past the reasoner's caps is refused: %s" m;
     C.check (group (view db) = g) "the view is the one before (group %d)" g;
     C.check (count (view db) d.sub_class_of = 0) "no dl/ fact"
   | Ok _ -> C.fail "an ontology past the caps is accepted"
   | Error e -> C.fail "past the caps: %s" (message e));
  El_view.caps := { saved with max_seconds = 0. };
  (match define db [ Dl.el d ] with
   | Error (Invalid m) -> C.check (group (view db) = g) "past the time cap, refused: %s" m
   | Ok _ -> C.fail "past the time cap, accepted"
   | Error e -> C.fail "past the time cap: %s" (message e));
  El_view.caps := saved;
  ignore (ok (define db [ Dl.el d ]));
  C.check (count (view db) d.sub_class_of > 20_000) "within the caps, classified (%d subsumptions)" (count (view db) d.sub_class_of)

let tmp name = C.tmpdir name

(* a database on disk: the classification is a change in the background; readers see no dl/ fact or all of them *)
let readers () =
  let dir = tmp "el-readers" in
  let db = ok (open_ dir) in
  let d = ok (Dl.setup db) in
  ignore (tree db d 4000);
  let expected = (let f = fork (view db) in ignore (ok (define f [ Dl.el d ])); count (view f) d.sub_class_of) in
  let seen = ref [] and stop = Atomic.make false in
  let t = Thread.create (fun () -> while not (Atomic.get stop) do let n = count (view db) d.sub_class_of in if not (List.mem n !seen) then seen := n :: !seen; Thread.yield () done) () in
  ignore (ok (define db [ Dl.el d ]));
  Unix.sleepf 0.05;
  Atomic.set stop true;
  Thread.join t;
  C.check (List.for_all (fun n -> n = 0 || n = expected) !seen) "readers during the change saw %s (0 or %d)" (String.concat ", " (List.map string_of_int !seen)) expected;
  C.check (count (view db) d.sub_class_of = expected) "after the change, every subsumption (%d)" expected;
  close db;
  let db = ok (open_ dir) in
  C.check (count (view db) d.sub_class_of = expected) "reopened: the journal holds them (%d), no reasoning at open" expected;
  (* a write after the open: the reasoner's saturation is made again, the data realised *)
  let v = view db in
  let c0 = (match Store.word v (Text "T5") with Some w -> (let r = ref 0 in Store.iter_things v (Option.get (Cepheus.property v "t/name")) w (fun e -> r := e); !r) | None -> 0) in
  let r = ok (write db [ Add (-1, d.owl.type_, Link c0) ]) in
  C.check (List.length (values (view db) (thing r (-1)) d.type_) >= 3) "after the open, a new individual of T5 realised (%d types)" (List.length (values (view db) (thing r (-1)) d.type_));
  close db;
  C.rmrf dir

(* kill -9 during the classification change: after recovery, no dl/ fact or all of them *)
let child dir =
  let db = ok (open_ dir) in
  let d = ok (Dl.setup db) in
  ignore (define db [ Dl.el d ]);
  close db

let kills rounds =
  let dir = tmp "el-kill" in
  let db = ok (open_ dir) in
  let d = ok (Dl.setup db) in
  ignore (tree db d 6000);
  let expected = (let f = fork (view db) in ignore (ok (define f [ Dl.el d ])); count (view f) d.sub_class_of) in
  close db;
  let r = Random.State.make [| 7 |] and outcomes = ref [] in
  for round = 1 to rounds do
    (* the first rounds before the change ends, the last after *)
    (match open_ dir with Ok db -> (if El_view.enabled (view db) then ignore (undefine db [ "dl/el" ])); close db | Error _ -> ());
    let pid = Unix.create_process Sys.executable_name [| Sys.executable_name; "--child"; dir |] Unix.stdin Unix.stdout Unix.stderr in
    Unix.sleepf (0.05 +. Random.State.float r 0.6);
    Unix.kill pid Sys.sigkill;
    ignore (Unix.waitpid [] pid);
    match open_ dir with
    | Error e -> C.fail "kill round %d: reopen: %s" round (message e)
    | Ok db ->
      let v = view db in
      let n = count v d.sub_class_of in
      outcomes := n :: !outcomes;
      C.check ((n = 0 && not (El_view.enabled v)) || (n = expected && El_view.enabled v)) "kill round %d: %d subsumptions after recovery (0 or %d)" round n expected;
      close db
  done;
  Printf.printf "  recovered: %s\n" (String.concat " " (List.map string_of_int (List.rev !outcomes)));
  C.rmrf dir

let () =
  (match Sys.argv with [| _; "--child"; d |] -> child d; exit 0 | _ -> ());
  section "el: classification in a fork, an axiom retracted and written again";
  let e = classification () in
  section "el: realisation, data written and retracted";
  realisation e;
  section "el: writes of the reasoner's facts are refused";
  refusals e;
  section "el: why gives a justification";
  proofs e;
  section "el: an inconsistent ontology";
  inconsistent e;
  section "el: a rule reads dl/Type";
  let si = reads_type () in
  section "el: an upper rule follows an axiom's retraction";
  follows_retraction si;
  section "el: an upper rule giving owl/SubClassOf is refused with its cycle";
  cycle_refused ();
  section "el: an axiom naming a property an upper rule gives is refused";
  axioms_name_upper ();
  section "el: the rules above the reasoner, found by an index and kept per rule set";
  upper_index ();
  section "el: the rule undefined and defined again";
  off e;
  section "el: an ontology past the reasoner's caps (conclusions, seconds)";
  blowup ();
  section "el: readers during a classification change on disk, then a reopen";
  readers ();
  let rounds = try int_of_string (Sys.getenv "EL_KILLS") with _ -> 5 in
  section (Printf.sprintf "el: kill -9 during a classification change, %d rounds" rounds);
  kills rounds;
  section "el: an ontology as an RDF load leaves it (blank nodes, declarations)";
  rdf_load ();
  section "el: an ontology in Turtle, through Cepheus_rdf";
  rdf_turtle ();
  section "el: the taxonomy on 4 domains, chunks of 3 classes, against 1";
  taxonomy_domains 200;
  let seeds = try int_of_string Sys.argv.(1) with _ -> 200 in
  section (Printf.sprintf "el: random ontologies and data, %d seeds of 25 groups, against a saturation from scratch" seeds);
  (match Sys.getenv_opt "EL_SEED" with Some k -> random_sequences ~first:(int_of_string k) (int_of_string k) | None -> random_sequences seeds);
  section (Printf.sprintf "el: random axioms and an upper rule against from-scratch, %d seeds" seeds);
  (match Sys.getenv_opt "EL_SEED" with Some k -> random_sequences ~upper:true ~first:(int_of_string k) (int_of_string k) | None -> random_sequences ~upper:true seeds);
  C.finish "el"
