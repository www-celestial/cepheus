(* An ontology of the reasoner's input (Cepheus.El_ast, from bench/ofn.ml) written into a database as facts of the
   owl/ vocabulary, for the benches and the suites of the reasoner in a database (bench/eldb.ml): each named class
   and individual a thing with its IRI (t/iri), each expression a thing of its own with its defining facts, each
   property a Cepheus property, its axioms on its description thing. *)

open Cepheus

type t = {
  db : db;
  d : Dl.t;
  iri : int;  (* t/iri *)
  ent : (int, int) Hashtbl.t;  (* the reader's class or individual number -> its thing *)
  props : (int, int) Hashtbl.t;  (* the reader's property number -> its Cepheus property *)
}

let ok = function Ok x -> x | Error e -> failwith (message e)

(* the ops of an ontology, in groups of [chunk] facts; returns the loader's tables *)
let load ?(chunk = 1_000_000) db (r : Ofn.result) =
  let d = ok (Dl.setup db) in
  let o = d.owl in
  let iri = List.hd (ok (declare db [ prop "t/iri" Ttext ])) in
  (* the properties used *)
  let used = Hashtbl.create 64 in
  let rec pc (c : El_ast.cls) =
    match c with
    | Some_ (p, x) -> Hashtbl.replace used p (); pc x
    | Value (p, _) | Self p -> Hashtbl.replace used p ()
    | And l | Or l -> List.iter pc l
    | Not x -> pc x
    | _ -> ()
  in
  Array.iter
    (fun (it : El_ast.item) ->
      match it.ax with
      | Sub (a, b) -> pc a; pc b
      | Equiv l | Disjoint l -> List.iter pc l
      | Disjoint_union (_, l) -> List.iter pc l
      | Role_sub (a, b) -> Hashtbl.replace used a (); Hashtbl.replace used b ()
      | Role_equiv l -> List.iter (fun p -> Hashtbl.replace used p ()) l
      | Chain (l, s) -> List.iter (fun p -> Hashtbl.replace used p ()) (s :: l)
      | Transitive p | Reflexive p -> Hashtbl.replace used p ()
      | Domain (p, c) | Range (p, c) -> Hashtbl.replace used p (); pc c
      | Inst (_, c) -> pc c
      | Rel (_, p, _) -> Hashtbl.replace used p ()
      | _ -> ())
    r.onto.items;
  let plist = List.filter (fun p -> p >= 0) (List.of_seq (Hashtbl.to_seq_keys used)) in
  let pids = ok (declare db (List.map (fun p -> prop ~many:true (Printf.sprintf "o/%d" p) Tlink) plist)) in
  let props = Hashtbl.create 64 in
  List.iter2 (fun p id -> Hashtbl.replace props p id) plist pids;
  (* the ops: temporary ids, a group every [chunk] facts (a group's temporary ids are its own: the named things are
     made first, in groups, and named by their real ids after) *)
  let ent = Hashtbl.create 65536 in
  let pending = ref [] and n = ref 0 in
  let flush () =
    if !pending <> [] then begin
      let ops = List.rev !pending in
      pending := [];
      n := 0;
      Some (ok (write db ops))
    end
    else None
  in
  (* named things *)
  let names = Hashtbl.fold (fun i s acc -> (i, s) :: acc) r.nm.ent_names [] in
  let batch = ref [] in
  let made () =
    match flush () with
    | Some rc ->
      let tbl = Hashtbl.create (List.length rc.things) in
      List.iter (fun (k, id) -> Hashtbl.replace tbl k id) rc.things;
      List.iter (fun (i, k) -> Hashtbl.replace ent i (Hashtbl.find tbl k)) !batch;
      batch := []
    | None -> ()
  in
  List.iteri
    (fun j (i, s) ->
      let k = -(List.length !batch + 1) in
      pending := Add (k, iri, Text s) :: !pending;
      batch := (i, k) :: !batch;
      if j mod chunk = chunk - 1 then made ())
    names;
  made ();
  (* the axioms: one temporary counter a group *)
  let tmp = ref 0 in
  let fresh () = decr tmp; !tmp in
  let add op = pending := op :: !pending; incr n in
  let thing_of i = Hashtbl.find ent i in
  let prop_of p = Hashtbl.find props p in
  let texts = Hashtbl.create 16 in
  let rec cls (c : El_ast.cls) =
    match c with
    | Named x -> thing_of x
    | Thing -> o.thing
    | Nothing -> o.nothing
    | And l -> let t = fresh () in List.iter (fun m -> add (Add (t, o.intersection_of, Link (cls m)))) l; t
    | Or l -> let t = fresh () in List.iter (fun m -> add (Add (t, o.union_of, Link (cls m)))) l; t
    | Not x -> let t = fresh () in add (Add (t, o.complement_of, Link (cls x))); t
    | Some_ (p, x) when p >= 0 -> let t = fresh () in add (Add (t, o.on_property, Link (prop_of p))); add (Add (t, o.some_values_from, Link (cls x))); t
    | Value (p, a) when p >= 0 -> let t = fresh () in add (Add (t, o.on_property, Link (prop_of p))); add (Add (t, o.has_value, Link (thing_of a))); t
    | Self p when p >= 0 -> let t = fresh () in add (Add (t, o.on_property, Link (prop_of p))); add (Add (t, d.has_self, Bool true)); t
    | One l -> let t = fresh () in List.iter (fun a -> add (Add (t, o.one_of, Link (thing_of a)))) l; t
    | Some_ _ | Value _ | Self _ | Data _ | Other _ ->
      (* an expression the vocabulary has no facts for: an atomic class of its own, one a text *)
      let key = El_ast.text c in
      (match Hashtbl.find_opt texts key with
       | Some t -> t
       | None -> let rc = ok (write db [ Add (-1, iri, Text ("opaque:" ^ key)) ]) in let t = thing rc (-1) in Hashtbl.replace texts key t; t)
  in
  let desc = Hashtbl.create 64 in
  let description p =
    match Hashtbl.find_opt desc p with
    | Some t -> t
    | None -> let rc = ok (write db [ Add (-1, o.property, Link (prop_of p)) ]) in let t = thing rc (-1) in Hashtbl.replace desc p t; t
  in
  (* descriptions first, outside the axioms' groups *)
  List.iter (fun p -> ignore (description p)) plist;
  let chains = ref 0 in
  let pairs l f = List.iteri (fun i x -> List.iteri (fun j y -> if i < j then f x y) l) l in
  let item (it : El_ast.item) =
    let ok_p p = p >= 0 in
    match it.ax with
    | Sub (a, b) -> add (Add (cls a, o.sub_class_of, Link (cls b)))
    | Equiv l -> (match List.map cls l with x :: rest -> List.iter (fun y -> add (Add (x, o.equivalent_class, Link y))) rest | [] -> ())
    | Disjoint l -> pairs (List.map cls l) (fun x y -> add (Add (x, o.disjoint_with, Link y)))
    | Disjoint_union (c, l) ->
      let u = fresh () in
      let ms = List.map cls l in
      List.iter (fun m -> add (Add (u, o.union_of, Link m))) ms;
      add (Add (thing_of c, o.equivalent_class, Link u));
      pairs ms (fun x y -> add (Add (x, o.disjoint_with, Link y)))
    | Role_sub (a, b) when ok_p a && ok_p b -> add (Add (description a, o.sub_property_of, Link (prop_of b)))
    | Role_equiv l -> pairs (List.filter ok_p l) (fun a b -> add (Add (description a, o.equivalent_property, Link (prop_of b))))
    | Transitive p when ok_p p -> add (Add (description p, o.transitive, Bool true))
    | Reflexive p when ok_p p -> add (Add (description p, d.reflexive, Bool true))
    | Domain (p, c) when ok_p p -> add (Add (description p, o.domain, Link (cls c)))
    | Range (p, c) when ok_p p -> add (Add (description p, o.range, Link (cls c)))
    | Chain (l, s) when List.for_all ok_p (s :: l) -> (
      match l with
      | [ p ] -> add (Add (description p, o.sub_property_of, Link (prop_of s)))
      | p1 :: rest ->
        (* p1 ∘ p2 ⊑ f1, f1 ∘ p3 ⊑ f2, ..., through properties of the loader's own *)
        let rec go acc = function
          | [ last ] ->
            let ch = fresh () in
            add (Add (ch, o.chain_of, Link (prop_of s))); add (Add (ch, o.first, Link acc)); add (Add (ch, o.second, Link (prop_of last)))
          | x :: rest ->
            incr chains;
            let f = List.hd (ok (declare db [ prop ~many:true (Printf.sprintf "o/chain%d" !chains) Tlink ])) in
            let ch = fresh () in
            add (Add (ch, o.chain_of, Link f)); add (Add (ch, o.first, Link acc)); add (Add (ch, o.second, Link (prop_of x)));
            go f rest
          | [] -> ()
        in
        go (prop_of p1) rest
      | [] -> ())
    | Inst (a, c) -> add (Add (thing_of a, o.type_, Link (cls c)))
    | Rel (a, p, b) when ok_p p -> add (Add (thing_of a, prop_of p, Link (thing_of b)))
    | Same l -> (match l with x :: rest -> List.iter (fun y -> add (Add (thing_of x, o.same_as, Link (thing_of y)))) rest | [] -> ())
    | Different l -> pairs l (fun x y -> add (Add (thing_of x, o.different_from, Link (thing_of y))))
    | _ -> ()
  in
  Array.iter
    (fun it ->
      item it;
      if !n >= chunk then (ignore (flush ()); tmp := 0))
    r.onto.items;
  ignore (flush ());
  { db; d; iri; ent; props }

(* the reasoner's facts of a view as the lines of the giants' harness, over the IRIs (the classes and individuals
   of the file only: the loader's opaque classes left out) *)
let lines (t : t) (v : view) =
  let name = Hashtbl.create 65536 in
  Hashtbl.iter (fun _ th -> match values v th t.iri with [ Text s ] -> Hashtbl.replace name th s | _ -> ()) t.ent;
  let nm th = Hashtbl.find_opt name th in
  let l = ref [] in
  let o = t.d.owl in
  if List.mem (Link o.nothing) (values v o.thing t.d.equivalent_class) then [ "INCONSISTENT" ]
  else begin
    let each p f = Store.iter_prop v p (fun e w -> match nm e, (if w = o.nothing then Some "" else nm w) with Some a, Some b -> f a b w | _ -> ()) in
    each t.d.sub_class_of (fun a b _ -> l := Printf.sprintf "SUB <%s> <%s>" a b :: !l);
    each t.d.equivalent_class (fun a b w -> if w = o.nothing then l := Printf.sprintf "UNSAT <%s>" a :: !l else l := Printf.sprintf "SUB <%s> <%s>" a b :: !l);
    each t.d.type_ (fun a b _ -> l := Printf.sprintf "TYPE <%s> <%s>" a b :: !l);
    List.sort_uniq compare !l
  end
