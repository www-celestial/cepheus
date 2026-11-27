(* The EL reasoner in a database (Cepheus.Dl): its rule turns it on and off, an ontology written as facts of the owl/
   vocabulary is classified and its individuals realised, the results are derived facts of the dl/ properties kept
   up to date at each group (an axiom added, one retracted, data written), writes of them are refused, why gives a
   justification, an inconsistent ontology is reported. *)

open Cepheus
module C = Check

let ok = function Ok x -> x | Error e -> failwith (message e)
let section name = Printf.printf "- %s\n%!" name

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

let off e =
  ignore (ok (undefine e.db [ "dl/el" ]));
  let v = view e.db in
  C.check (List.for_all (fun p -> n_facts v p = 0) [ e.d.sub_class_of; e.d.direct_sub_class_of; e.d.equivalent_class; e.d.type_; e.d.direct_type ])
    "undefined: every dl/ fact is gone";
  ignore (ok (define e.db [ Dl.el e.d ]));
  C.check (n_facts (view e.db) e.d.sub_class_of > 0) "defined again: classified again"

let () =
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
  section "el: the rule undefined and defined again";
  off e;
  C.finish "el"
