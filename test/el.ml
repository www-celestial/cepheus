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

(* ---- random ontologies and data, group by group, against a saturation of everything from scratch ---- *)

(* the reference: the whole view read again (axioms and data), saturated together (El_sat with the individuals'
   contexts, not El_abox's overlay), its subsumptions, unsatisfiable classes and types *)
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
      List.sort_uniq compare !l
    end

let observed (v : view) (d : Dl.t) =
  let l = ref [] in
  Store.iter_prop v d.sub_class_of (fun e w -> l := (e, d.sub_class_of, w) :: !l);
  Store.iter_prop v d.equivalent_class (fun e w -> if w = d.owl.nothing then l := (e, d.equivalent_class, w) :: !l);
  Store.iter_prop v d.type_ (fun e w -> l := (e, d.type_, w) :: !l);
  List.sort_uniq compare !l

let random_sequences ?(first = 1) seeds =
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
  let seeds = try int_of_string Sys.argv.(1) with _ -> 200 in
  section (Printf.sprintf "el: random ontologies and data, %d seeds of 25 groups, against a saturation from scratch" seeds);
  (match Sys.getenv_opt "EL_SEED" with Some k -> random_sequences ~first:(int_of_string k) (int_of_string k) | None -> random_sequences seeds);
  C.finish "el"
