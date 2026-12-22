(* The last step of a load: what of OWL's RDF form the rules cannot map, written as the OWL library's vocabulary, and
   a report of what it leaves to no rule. Idempotent: it writes only what is missing, so it runs after every load
   (and alone: [map]).

   - Lists (rdf:first, rdf:rest, kept as loaded so that a dump gives them back): owl:intersectionOf, owl:unionOf,
     owl:oneOf and owl:disjointUnionOf give owl/IntersectionOf, owl/UnionOf, owl/OneOf a member (a list's property may
     not be a rule's head: the templates read it); owl:hasKey gives owl/HasKey of each key property's one member.
   - owl:propertyChainAxiom (p1 ... pn) gives chains of two on the list's nodes (owl/ChainOf, owl/First,
     owl/Second), through a property of its own for each middle step when n > 2.
   - AllDisjointClasses, AllDifferent, AllDisjointProperties (owl:members, owl:distinctMembers) and
     owl:disjointUnionOf give their pairs, in rdf/ pair properties that rules turn into owl/DisjointWith,
     owl/DifferentFrom, owl/PropertyDisjointWith (a pair needs two places of the list, which no rule says). A pair is
     two places, not two members (OWL 2 Direct Semantics, 2.3: CEi and CEj for i < j): a class twice in the list is
     disjoint with itself, so empty, and an individual twice different from itself. The pairs of n places are
     n(n-1)/2: they are made one at a time, written in groups of [batch], and counted against [max_pairs] for the
     whole run; an axiom whose pairs would pass it is left out, named in the report.
   - A predicate under another (rdfs:subPropertyOf, owl:equivalentProperty, owl:inverseOf, owl:propertyDisjointWith):
     the other's member of each kind the first has is made, so that the rules have a property to give. *)

open Rdf_kinds

(* Value's constructors in front of the mapping's kinds: [Link x] a value, [M.Link] a kind of object *)
type value = Value.t = Int of int | Float of float | Bool of bool | Text of string | Date of int | Money of int | Link of int
module T = Rdf_term
module M = Rdf_kinds

type report = {
  mutable written : int;  (* facts written *)
  mutable made : int;  (* properties made *)
  outside : (string, int * string list) Hashtbl.t;  (* what no rule reasons on: count, first examples *)
}

let note rep what example =
  let n, ex = Option.value (Hashtbl.find_opt rep.outside what) ~default:(0, []) in
  Hashtbl.replace rep.outside what (n + 1, if List.length ex < 3 then ex @ [ example ] else ex)

let ( let* ) = Result.bind

(* the pairs a run writes by default: 1,000,000 (an axiom of 1,414 members, or many smaller ones) *)
let max_pairs = 1_000_000

let map_via ?(max_pairs = max_pairs) ?(batch = 100_000) (b : M.backend) (vo : M.vocab) : (report, error) result =
  let view _ = b.view () and declare _ props = b.declare props and write _ ~why ops = b.write ~why ops in
  let db = () in
  let o = vo.o in
  let rep = { written = 0; made = 0; outside = Hashtbl.create 16 } in
  let v = ref (view db) in
  let raw pred = M.property_of !v vo ~pred ~suffix:"" in
  let iri_of e = match values !v e vo.iri with [ Text s ] -> s | _ -> "#" ^ string_of_int e in
  let facts pred = match raw pred with None -> [] | Some p -> let l = ref [] in Store.iter_prop !v p (fun e w -> l := (e, w) :: !l); List.rev !l in
  let first = raw T.rdf_first and rest = raw T.rdf_rest in
  let nil = M.thing_of !v vo T.rdf_nil in
  (* the properties of rdf:first's literal members *)
  let first_literals =
    let sch = !v.schema and l = ref [] in
    for p = Schema.first_prop to Schema.count sch - 1 do
      match Schema.find sch p with
      | Some d -> (match M.parse_name d.name with Some (pr, sfx) when pr = T.rdf_first && sfx <> "" -> l := p :: !l | _ -> ())
      | None -> ()
    done;
    !l
  in
  (* a list's members (links, and literals as None) and its nodes, or Error for a list that does not end in rdf:nil *)
  let list_of l =
    let rec go node acc nodes k =
      if Some node = nil then Ok (List.rev acc, List.rev nodes)
      else if k > 100_000 then Error "a list of more than 100,000 members, or a cycle"
      else
        let firsts = match first with Some p -> values !v node p | None -> [] in
        let literal_first = List.exists (fun p -> values !v node p <> []) first_literals in
        match firsts, (match rest with Some p -> values !v node p | None -> []) with
        | [ Link x ], [ Link nx ] -> go nx (Some x :: acc) (node :: nodes) (k + 1)
        | [], [ Link nx ] when literal_first -> go nx (None :: acc) (node :: nodes) (k + 1)
        | _ -> Error "a list whose node has not one rdf:first and one rdf:rest"
    in
    go l [] [] 0
  in
  let ops = ref [] in
  let add e p x = if not (List.mem x (values !v e p)) then ops := Add (e, p, x) :: !ops in
  let commit why =
    if !ops = [] then Ok ()
    else
      let* _ = write db ~why (List.rev !ops) in
      rep.written <- rep.written + List.length !ops;
      ops := [];
      v := view db;
      Ok ()
  in
  (* the default graph's members of a predicate's thing: (suffix, property) *)
  let members_of t =
    List.filter_map
      (fun m ->
        match values !v m vo.kind, values !v m o.property with
        | [ Text k ], [ Link p ] -> Some (k, p)
        | _ -> None)
      (things !v vo.predicate (Link t))
  in
  (* a predicate's member of a kind, made when missing *)
  let ensure t suffix =
    match List.assoc_opt suffix (members_of t) with
    | Some p -> Ok p
    | None ->
      let pred = iri_of t in
      let kind, _ = M.split_suffix suffix in
      let* ids = declare db [ prop ~many:true (M.name_of ~pred ~suffix) (M.typ_of kind) ] in
      let p = List.hd ids in
      rep.made <- rep.made + 1;
      let* _ = write db ~why:"rdf: a member" [ Add (-1, vo.predicate, Link t); Add (-1, vo.kind, Text suffix); Add (-1, o.property, Link p) ] in
      v := view db;
      Ok p
  in
  (* many members made at once: one declaration, one group (each group of the ontology is a change of the rules) *)
  let ensure_many (need : (int * string) list) =
    let need = List.sort_uniq compare (List.filter (fun (t, k) -> not (List.mem_assoc k (members_of t))) need) in
    if need = [] then Ok ()
    else begin
      let props = List.map (fun (t, k) -> let kind, _ = M.split_suffix k in prop ~many:true (M.name_of ~pred:(iri_of t) ~suffix:k) (M.typ_of kind)) need in
      let* ids = declare db props in
      rep.made <- rep.made + List.length ids;
      let ops = List.concat (List.mapi (fun i ((t, k), p) -> let m = -(i + 1) in [ Add (m, vo.predicate, Link t); Add (m, vo.kind, Text k); Add (m, o.property, Link p) ]) (List.combine need ids)) in
      let* _ = write db ~why:"rdf: members" ops in
      v := view db;
      Ok ()
    end
  in
  (* the pairs of n-ary axioms: each pair of places (i < j) once, those the view holds left out, the others written
     [batch] at a time; [budget] the pairs left for the run *)
  let budget = ref max_pairs and batched = Hashtbl.create 1024 in
  let flush () =
    if Hashtbl.length batched = 0 then Ok ()
    else begin
      let ops = Hashtbl.fold (fun (a, p, x) () l -> Add (a, p, Link x) :: l) batched [] in
      Hashtbl.reset batched;
      let* _ = write db ~why:"rdf: pairs" ops in
      rep.written <- rep.written + List.length ops;
      v := view db;
      Ok ()
    end
  in
  let pairs_of what x field (xs : int array) =
    let n = Array.length xs in
    let count = n * (n - 1) / 2 in
    if count > !budget then begin
      note rep (Printf.sprintf "<owl:%s> of %d members: its %d pairs pass the %d left of the run's %d (a limit): not reasoned" what n count !budget max_pairs) (iri_of x);
      Ok ()
    end
    else begin
      budget := !budget - count;
      let rec go i j =
        if i >= n - 1 then Ok ()
        else if j >= n then go (i + 1) (i + 2)
        else begin
          let a = xs.(i) and b = xs.(j) in
          if not (Store.mem !v (Query.rep !v a) field b) then Hashtbl.replace batched (a, field, b) ();
          if Hashtbl.length batched >= batch then (match flush () with Ok () -> go i (j + 1) | Error e -> Error e) else go i (j + 1)
        end
      in
      go 0 1
    end
  in
  let lists = [ T.owl ^ "intersectionOf", o.intersection_of; T.owl ^ "unionOf", o.union_of; T.owl ^ "oneOf", o.one_of ] in
  (* 1. lists of classes and things *)
  List.iter
    (fun (pred, field) ->
      List.iter
        (fun (c, l) ->
          match list_of l with
          | Error m -> note rep ("<" ^ pred ^ ">: " ^ m) (iri_of c)
          | Ok (xs, _) ->
            if List.mem None xs then note rep ("<" ^ pred ^ "> of literals (a data range): no rule reasons on it") (iri_of c)
            else List.iter (function Some x -> add c field (Link x) | None -> ()) xs)
        (facts pred))
    lists;
  (* owl:disjointUnionOf: the union, and its members' pairs (written in step 3) *)
  let unions =
    List.filter_map
      (fun (c, l) ->
        match list_of l with
        | Ok (xs, _) when not (List.mem None xs) ->
          let xs = List.filter_map Fun.id xs in
          List.iter (fun x -> add c o.union_of (Link x)) xs;
          Some ("disjointUnionOf", c, vo.disjoint_pair, Array.of_list xs)
        | _ -> note rep "<owl:disjointUnionOf> whose list is not of classes" (iri_of c); None)
      (facts (T.owl ^ "disjointUnionOf"))
  in
  (* 2. keys *)
  List.iter
    (fun (c, l) ->
      match list_of l with
      | Ok (xs, _) when not (List.mem None xs) ->
        List.iter
          (function
            | Some t -> (
              match members_of t with
              | [ (_, p) ] -> add c o.has_key (Link p)
              | [] -> note rep "<owl:hasKey> of a property with no value yet: load the data first, then run the last step again" (iri_of c)
              | _ -> note rep "<owl:hasKey> of a property with values of several kinds: not reasoned" (iri_of c))
            | None -> ())
          xs
      | _ -> note rep "<owl:hasKey> whose list is not of properties" (iri_of c))
    (facts (T.owl ^ "hasKey"));
  (* 3. AllDisjointClasses, AllDifferent, AllDisjointProperties *)
  let typed cls = match M.thing_of !v vo (T.owl ^ cls) with Some c -> things !v o.type_ (Link c) | None -> [] in
  let members_list x pred = match raw pred with Some p -> (match values !v x p with [ Link l ] -> Some l | _ -> None) | None -> None in
  let nary =
    List.concat_map
      (fun (cls, field) ->
        List.filter_map
          (fun x ->
            let l = match members_list x (T.owl ^ "members") with Some l -> Some l | None -> members_list x (T.owl ^ "distinctMembers") in
            match Option.map list_of l with
            | Some (Ok (xs, _)) when not (List.mem None xs) -> Some (cls, x, field, Array.of_list (List.filter_map Fun.id xs))
            | _ -> note rep ("<owl:" ^ cls ^ "> without a list of members") (iri_of x); None)
          (typed cls))
      [ "AllDisjointClasses", vo.disjoint_pair; "AllDifferent", vo.different_pair; "AllDisjointProperties", vo.pdw_pair ]
  in
  let* () = commit "rdf: lists" in
  let* () = List.fold_left (fun acc (what, x, field, xs) -> let* () = acc in pairs_of what x field xs) (Ok ()) (unions @ nary) in
  let* () = flush () in
  (* 4. the members the hierarchy of predicates needs: Q's member of each kind P has, up to a fixpoint *)
  let edges =
    List.concat_map
      (fun (pred, both, links) -> List.concat_map (fun (a, b) -> (a, b, links) :: if both then [ (b, a, links) ] else []) (facts pred))
      [ T.rdfs ^ "subPropertyOf", false, false; T.owl ^ "equivalentProperty", true, false; T.owl ^ "inverseOf", true, true;
        T.owl ^ "propertyDisjointWith", true, false ]
  in
  let pdw = let l = ref [] in Store.iter_prop !v vo.pdw_pair (fun a b -> l := (a, b, false) :: (b, a, false) :: !l); !l in
  let rec fix () =
    let need =
      List.concat_map
        (fun (a, b, links) ->
          List.filter_map (fun (k, _) -> if (links && k <> "") || List.mem_assoc k (members_of b) then None else Some (b, k)) (members_of a))
        (edges @ pdw)
    in
    if need = [] then Ok () else let* () = ensure_many need in fix ()
  in
  let* () = fix () in
  (* the members the chains need, at once *)
  let* () =
    ensure_many
      (List.concat_map
         (fun (r, l) -> match list_of l with Ok (ts, _) -> (r, "") :: List.filter_map (Option.map (fun t -> t, "")) ts | Error _ -> [])
         (facts (T.owl ^ "propertyChainAxiom")))
  in
  (* 5. chains *)
  let* () =
    List.fold_left
      (fun acc (r, l) ->
        let* () = acc in
        match list_of l with
        | Ok (ts, nodes) when List.length ts >= 2 && not (List.mem None ts) ->
          let ts = List.filter_map Fun.id ts in
          let* pr = ensure r "" in
          let* ps = List.fold_right (fun t acc -> let* l = acc in let* p = ensure t "" in Ok (p :: l)) ts (Ok []) in
          let n = List.length ps in
          let nodes = Array.of_list nodes and ps = Array.of_list ps in
          (* the middle steps' properties: q1 .. q(n-2) *)
          let* qs =
            if n = 2 then Ok [||]
            else
              let names = List.init (n - 2) (fun i -> prop ~many:true (Printf.sprintf "rdf/chain %d %d" nodes.(0) (i + 1)) Tlink) in
              let* ids = declare db names in
              Ok (Array.of_list ids)
          in
          for i = 0 to n - 2 do
            let ch = nodes.(i) in
            add ch o.chain_of (Link (if i = n - 2 then pr else qs.(i)));
            add ch o.first (Link (if i = 0 then ps.(0) else qs.(i - 1)));
            add ch o.second (Link ps.(i + 1))
          done;
          Ok ()
        | Ok _ -> note rep "<owl:propertyChainAxiom> of fewer than two properties, or of literals" (iri_of r); Ok ()
        | Error m -> note rep ("<owl:propertyChainAxiom>: " ^ m) (iri_of r); Ok ())
      (Ok ()) (facts (T.owl ^ "propertyChainAxiom"))
  in
  let* () = commit "rdf: chains" in
  (* 6. what no rule reasons on (owl:hasSelf and owl:ReflexiveProperty are the EL reasoner's when its vocabulary is
     declared: Rdf_map.rules maps them) *)
  let sch = !v.schema in
  let el = Schema.by_name sch "owl/Reflexive" <> None && Schema.by_name sch "owl/HasSelf" <> None in
  for p = Schema.first_prop to Schema.count sch - 1 do
    match Schema.find sch p with
    | Some d -> (
      match M.parse_name d.name with
      | Some (pred, suffix) ->
        let local = if String.length pred > String.length T.owl && String.sub pred 0 (String.length T.owl) = T.owl then String.sub pred (String.length T.owl) (String.length pred - String.length T.owl) else "" in
        let say what = Store.iter_prop !v p (fun e _ -> note rep what (iri_of e)) in
        (match local with
         | "hasSelf" when el -> ()
         | "minCardinality" | "cardinality" | "qualifiedCardinality" | "minQualifiedCardinality" | "hasSelf" | "onDatatype"
         | "withRestrictions" | "datatypeComplementOf" | "onProperties" ->
           say ("owl:" ^ local ^ ": outside OWL 2 RL, kept as loaded, not reasoned")
         | "maxCardinality" | "maxQualifiedCardinality" ->
           Store.iter_prop !v p (fun e w ->
               match Store.value !v d.typ w with
               | Int (0 | 1) -> ()
               | _ -> note rep ("owl:" ^ local ^ " above 1 (or not an integer): outside OWL 2 RL, not reasoned") (iri_of e))
         | "hasValue" when suffix <> "" -> say "owl:hasValue of a literal: no rule of the library reasons on it"
         | "targetValue" when suffix <> "" -> say "owl:targetValue: a negative assertion of a literal is not checked"
         | _ -> ());
      | None -> ())
    | None -> ()
  done;
  if not el then
    List.iter
      (fun (cls, what) -> List.iter (fun x -> note rep what (iri_of x)) (typed cls))
      [ "ReflexiveProperty", "owl:ReflexiveProperty: outside OWL 2 RL, not reasoned" ];
  Ok rep

let report_lines rep =
  Hashtbl.fold (fun what (n, ex) acc -> (what, n, ex) :: acc) rep.outside [] |> List.sort compare
  |> List.map (fun (what, n, ex) -> Printf.sprintf "%s: %d (%s%s)" what n (String.concat ", " ex) (if n > List.length ex then ", ..." else ""))

