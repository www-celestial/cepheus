(* The EL reasoner over a database: the ontology read from a view's facts in the owl/ vocabulary (Owl), and the
   reasoner's outputs, the facts of the dl/ properties, computed for a view and put into a group as derived facts
   (Reason.run calls [after] once the rules are done).

   The reasoner is on in a view when its rule is defined: the rule [dl/el], whose body is empty and whose head is
   [owl:Thing dl/Reasoner "el"] (Rules.is_reasoner). It reads the facts of the owl/ vocabulary, asserted or derived
   by any rule, and the facts of the object properties the ontology names (the data); it gives the dl/ properties
   only, which nothing it reads holds, so it is the top stratum and never reads what it gave.

   A thing in a class position is a named class, unless it is anonymous: it has a defining fact (owl/IntersectionOf,
   owl/UnionOf, owl/OneOf, owl/ComplementOf, owl/OnProperty) and no fact outside the owl/ vocabulary (no name, no
   IRI). An anonymous thing is read as its expression wherever it is named; a named one with a definition is
   equivalent to it (OWL's RDF mapping: the class and the expression are one set). *)

let reasoner_prop = "dl/Reasoner"
let el = "el"

(* the outputs, in the order of Dl.vocabulary *)
let outputs = [ "dl/SubClassOf"; "dl/DirectSubClassOf"; "dl/EquivalentClass"; "dl/Type"; "dl/DirectType" ]

(* the inputs the reasoner adds to Owl's vocabulary (OWL 2 EL has them, OWL 2 RL's library does not) *)
let extra_inputs = [ "owl/Reflexive"; "owl/HasSelf" ]

type vocab = {
  type_ : int;
  same_as : int;
  different_from : int;
  sub_class_of : int;
  equivalent_class : int;
  disjoint_with : int;
  complement_of : int;
  intersection_of : int;
  union_of : int;
  one_of : int;
  on_property : int;
  some_values_from : int;
  all_values_from : int;
  has_value : int;
  max_cardinality : int;
  max_qualified_cardinality : int;
  on_class : int;
  property : int;
  domain : int;
  range : int;
  sub_property_of : int;
  equivalent_property : int;
  transitive : int;
  chain_of : int;
  first : int;
  second : int;
  reflexive : int;  (* -1 when not declared *)
  has_self : int;
  thing : int;
  nothing : int;
  outs : int array;  (* the dl/ outputs' property ids (-1 when not declared) *)
  out_sub : int;
  out_direct : int;
  out_equiv : int;
  out_type : int;
  out_direct_type : int;
  owl_props : (int, unit) Hashtbl.t;  (* every owl/ property: the ontology's own facts *)
}

let find_builtin (v : Store.view) builtin s =
  match Store.word v (Value.Text s) with
  | None -> None
  | Some w -> let r = ref None in Store.iter_things v builtin w (fun e -> if !r = None then r := Some e); !r

let vocab (v : Store.view) =
  let p n = match Schema.by_name v.schema n with Some p -> p | None -> -1 in
  let need n = match Schema.by_name v.schema n with Some p -> p | None -> raise Not_found in
  match need "owl/Builtin" with
  | exception Not_found -> None
  | builtin -> (
    match find_builtin v builtin "Thing", find_builtin v builtin "Nothing" with
    | Some thing, Some nothing -> (
      try
        (* every owl/ property: Owl's vocabulary and the reasoner's extra inputs (Owl itself is above Reason) *)
        let owl_props = Hashtbl.create 64 in
        for p = 0 to Schema.count v.schema - 1 do
          match Schema.find v.schema p with
          | Some d when String.length d.name > 4 && String.sub d.name 0 4 = "owl/" -> Hashtbl.replace owl_props p ()
          | _ -> ()
        done;
        let outs = Array.of_list (List.map p outputs) in
        Some
          { type_ = need "owl/Type"; same_as = need "owl/SameAs"; different_from = need "owl/DifferentFrom";
            sub_class_of = need "owl/SubClassOf"; equivalent_class = need "owl/EquivalentClass"; disjoint_with = need "owl/DisjointWith";
            complement_of = need "owl/ComplementOf"; intersection_of = need "owl/IntersectionOf"; union_of = need "owl/UnionOf";
            one_of = need "owl/OneOf"; on_property = need "owl/OnProperty"; some_values_from = need "owl/SomeValuesFrom";
            all_values_from = need "owl/AllValuesFrom"; has_value = need "owl/HasValue"; max_cardinality = need "owl/MaxCardinality";
            max_qualified_cardinality = need "owl/MaxQualifiedCardinality"; on_class = need "owl/OnClass"; property = need "owl/Property";
            domain = need "owl/Domain"; range = need "owl/Range"; sub_property_of = need "owl/SubPropertyOf";
            equivalent_property = need "owl/EquivalentProperty"; transitive = need "owl/Transitive"; chain_of = need "owl/ChainOf";
            first = need "owl/First"; second = need "owl/Second"; reflexive = p "owl/Reflexive"; has_self = p "owl/HasSelf"; thing;
            nothing; outs; out_sub = outs.(0); out_direct = outs.(1); out_equiv = outs.(2); out_type = outs.(3);
            out_direct_type = outs.(4); owl_props }
      with Not_found -> None)
    | _ -> None)

(* ---- is the reasoner on ---- *)

let rules_on : (int * bool) option Atomic.t = Atomic.make None

let enabled (v : Store.view) =
  let key = Schema.rules_key v.schema in
  match Atomic.get rules_on with
  | Some (k, b) when k = key -> b
  | _ ->
    let b =
      List.exists
        (fun (_, (name, text)) -> match Rules.of_text name text with Ok r -> Rules.is_reasoner v r | Error _ -> false)
        (Schema.rules v.schema)
    in
    Atomic.set rules_on (Some (key, b));
    b

let is_output (v : Store.view) p =
  p >= 0
  && match Schema.find v.schema p with Some d -> List.mem d.name outputs | None -> false

(* ---- the ontology of a view ---- *)

type read = {
  onto : El_ast.t;
  facts : (int * int * int) list array;  (* src -> the facts of its axiom: (thing, property, value word) *)
  named : (int, unit) Hashtbl.t;  (* the named classes (not anonymous) *)
  roles : (int, unit) Hashtbl.t;  (* the object properties the ontology names *)
}

let read (v : Store.view) (o : vocab) : read =
  let items = ref [] and srcs = ref [] and n = ref 0 in
  let add ax facts = items := { El_ast.ax; src = !n } :: !items; srcs := facts :: !srcs; incr n in
  let values e p = let l = ref [] in Store.iter_values v e p (fun w -> l := w :: !l); List.rev !l in
  let first e p = match values e p with w :: _ -> Some w | [] -> None in
  let is_link p = match Schema.find v.schema p with Some d -> d.typ = Value.Tlink | None -> false in
  let defining p =
    p = o.intersection_of || p = o.union_of || p = o.one_of || p = o.complement_of || p = o.on_property
  in
  let anon = Hashtbl.create 1024 in
  let anonymous x =
    match Hashtbl.find_opt anon x with
    | Some b -> b
    | None ->
      let def = ref false and own = ref false in
      Store.iter_facts v x (fun p _ -> if defining p then def := true else if not (Hashtbl.mem o.owl_props p) && not (Array.mem p o.outs) then own := true);
      let b = !def && not !own in
      Hashtbl.replace anon x b;
      b
  in
  let roles = Hashtbl.create 64 and named = Hashtbl.create 1024 in
  let role p = if is_link p then (Hashtbl.replace roles p (); true) else false in
  (* an expression's class and the defining facts it reads *)
  let rec cls depth facts x : El_ast.cls =
    if x = o.thing then Thing
    else if x = o.nothing then Nothing
    else if anonymous x && depth < 64 then def (depth + 1) facts x
    else begin
      Hashtbl.replace named x ();
      Named x
    end
  and def depth facts x : El_ast.cls =
    let fact p w = facts := (x, p, w) :: !facts in
    let parts = ref [] in
    let members p = List.map (fun w -> fact p w; w) (values x p) in
    (match members o.intersection_of with [] -> () | l -> parts := El_ast.And (List.map (cls depth facts) l) :: !parts);
    (match members o.union_of with [] -> () | l -> parts := El_ast.Or (List.map (cls depth facts) l) :: !parts);
    (match members o.one_of with [] -> () | l -> parts := El_ast.One l :: !parts);
    (match members o.complement_of with [] -> () | l -> List.iter (fun d -> parts := El_ast.Not (cls depth facts d) :: !parts) l);
    (match List.filter role (members o.on_property) with
     | [] -> ()
     | ps ->
       let one p : El_ast.cls list =
         let l = ref [] in
         List.iter (fun c -> fact o.some_values_from c; l := El_ast.Some_ (p, cls depth facts c) :: !l) (values x o.some_values_from);
         List.iter (fun a -> fact o.has_value a; l := El_ast.Value (p, a) :: !l) (values x o.has_value);
         List.iter (fun c -> fact o.all_values_from c; l := El_ast.Other (Printf.sprintf "ObjectAllValuesFrom(%d %s)" p (El_ast.text (cls depth facts c))) :: !l) (values x o.all_values_from);
         List.iter (fun k -> fact o.max_cardinality k; l := El_ast.Other (Printf.sprintf "ObjectMaxCardinality(%d %d)" k p) :: !l) (values x o.max_cardinality);
         List.iter
           (fun k ->
             fact o.max_qualified_cardinality k;
             let on = match first x o.on_class with Some c -> fact o.on_class c; El_ast.text (cls depth facts c) | None -> "T" in
             l := El_ast.Other (Printf.sprintf "ObjectMaxCardinality(%d %d %s)" k p on) :: !l)
           (values x o.max_qualified_cardinality);
         if o.has_self >= 0 then List.iter (fun b -> fact o.has_self b; if b = 1 then l := El_ast.Self p :: !l) (values x o.has_self);
         !l
       in
       match List.concat_map one ps with
       | [] -> ()
       | [ c ] -> parts := c :: !parts
       | l -> parts := El_ast.Or l :: !parts);
    match !parts with [] -> Named x | [ c ] -> c | l -> And l
  in
  let cl x = let facts = ref [] in let c = cls 0 facts x in c, !facts in
  (* class axioms *)
  let pair p mk =
    Store.iter_prop v p (fun a b ->
        let ca, fa = cl a and cb, fb = cl b in
        add (mk ca cb) (((a, p, b) :: fa) @ fb))
  in
  pair o.sub_class_of (fun a b -> El_ast.Sub (a, b));
  pair o.equivalent_class (fun a b -> El_ast.Equiv [ a; b ]);
  pair o.disjoint_with (fun a b -> El_ast.Disjoint [ a; b ]);
  (* a named class with a definition is equivalent to it *)
  let defined = Hashtbl.create 64 in
  List.iter
    (fun p ->
      Store.iter_prop v p (fun x _ ->
          if (not (Hashtbl.mem defined x)) && not (anonymous x) && x <> o.thing && x <> o.nothing then begin
            Hashtbl.replace defined x ();
            let facts = ref [] in
            let d = def 1 facts x in
            Hashtbl.replace named x ();
            add (El_ast.Equiv [ Named x; d ]) !facts
          end))
    [ o.intersection_of; o.union_of; o.one_of; o.complement_of; o.on_property ];
  (* the properties: descriptions and chains *)
  Store.iter_prop v o.property (fun d p ->
      if role p then begin
        let f q w = (d, q, w) in
        let base = (d, o.property, p) in
        List.iter (fun q -> if role q then add (El_ast.Role_sub (p, q)) [ base; f o.sub_property_of q ]) (values d o.sub_property_of);
        List.iter (fun q -> if role q then add (El_ast.Role_equiv [ p; q ]) [ base; f o.equivalent_property q ]) (values d o.equivalent_property);
        List.iter (fun b -> if b = 1 then add (El_ast.Transitive p) [ base; f o.transitive b ]) (values d o.transitive);
        if o.reflexive >= 0 then List.iter (fun b -> if b = 1 then add (El_ast.Reflexive p) [ base; f o.reflexive b ]) (values d o.reflexive);
        List.iter (fun c -> let cc, fc = cl c in add (El_ast.Domain (p, cc)) (base :: f o.domain c :: fc)) (values d o.domain);
        List.iter (fun c -> let cc, fc = cl c in add (El_ast.Range (p, cc)) (base :: f o.range c :: fc)) (values d o.range)
      end);
  Store.iter_prop v o.chain_of (fun ch s ->
      match first ch o.first, first ch o.second with
      | Some p1, Some p2 when role s && role p1 && role p2 ->
        add (El_ast.Chain ([ p1; p2 ], s)) [ (ch, o.chain_of, s); (ch, o.first, p1); (ch, o.second, p2) ]
      | _ -> ());
  (* the data: types, equalities, the facts of the ontology's object properties *)
  let individuals = Hashtbl.create 1024 in
  Store.iter_prop v o.type_ (fun x c ->
      if c <> o.thing then begin
        Hashtbl.replace individuals x ();
        let cc, fc = cl c in
        add (El_ast.Inst (x, cc)) ((x, o.type_, c) :: fc)
      end);
  Store.iter_prop v o.same_as (fun x y -> add (El_ast.Same [ x; y ]) [ (x, o.same_as, y) ]);
  Store.iter_prop v o.different_from (fun x y -> add (El_ast.Different [ x; y ]) [ (x, o.different_from, y) ]);
  Hashtbl.iter (fun p () -> Store.iter_prop v p (fun x y -> Hashtbl.replace individuals x (); Hashtbl.replace individuals y (); add (El_ast.Rel (x, p, y)) [ (x, p, y) ])) (Hashtbl.copy roles);
  let items = Array.of_list (List.rev !items) in
  let named_a = Array.of_seq (Hashtbl.to_seq_keys named) in
  let onto = El_ast.make ~classes:named_a ~individuals:(Array.of_seq (Hashtbl.to_seq_keys individuals)) items in
  { onto; facts = Array.of_list (List.rev !srcs); named; roles }

(* ---- the outputs ---- *)

exception Too_big of string

(* the reasoner's facts of a view, sorted: (thing, property, value word); the words are links (thing ids) *)
let compute ?(caps = El_sat.no_caps) ?(threads = 1) (v : Store.view) (o : vocab) =
  let r = read v o in
  let ix = El_index.build r.onto in
  let s = try El_sat.saturate ~threads ~caps ix with El_sat.Stopped m -> raise (Too_big m) in
  let tax = El_tax.build s in
  let out = ref [] in
  let add e p w = if p >= 0 then out := (e, p, w) :: !out in
  let named c = Hashtbl.mem r.named c in
  if tax.inconsistent then add o.thing o.out_equiv o.nothing
  else begin
    El_tax.iter_closure tax (fun a b -> if named a && named b then add a o.out_sub b);
    El_tax.iter_unsat tax (fun a -> if named a then add a o.out_equiv o.nothing);
    (* equivalents and direct parents, over the representatives *)
    let ix = tax.ix in
    Array.iter
      (fun c ->
        let a = ix.a1.(c) in
        if named a && not (El_tax.unsat tax c) then begin
          let r = tax.rep.(c) in
          Array.iter
            (fun d -> let b = ix.a1.(d) in if d <> c && tax.rep.(d) = r && r <> ix.top && named b then add a o.out_equiv b)
            ix.classes;
          if r <> ix.top then
            Array.iter
              (fun p ->
                if p = ix.top then add a o.out_direct o.thing
                else begin
                  (* the parent node's named members *)
                  Array.iter (fun d -> let b = ix.a1.(d) in if tax.rep.(d) = p && named b then add a o.out_direct b) ix.classes
                end)
              tax.direct.(c)
        end)
      ix.classes;
    (* realisation *)
    Array.iter
      (fun ind ->
        let a = ix.a1.(ind) in
        let ts = List.filter named (El_tax.types tax a) in
        List.iter (fun c -> add a o.out_type c) ts;
        (* the most specific: no other type below it *)
        let tset = Hashtbl.create 8 in
        List.iter (fun c -> Hashtbl.replace tset c ()) ts;
        List.iter
          (fun c ->
            let cc = Hashtbl.find ix.named c in
            let below =
              List.exists
                (fun d -> d <> c && (let cd = Hashtbl.find ix.named d in tax.rep.(cd) <> tax.rep.(cc) && El_sat.mem s cd cc))
                ts
            in
            if not below then add a o.out_direct_type c)
          ts)
      ix.individuals
  end;
  let a = Array.of_list !out in
  Array.sort compare a;
  (* without duplicates *)
  let l = ref [] and prev = ref (-1, -1, -1) in
  Array.iter (fun x -> if x <> !prev then (l := x :: !l; prev := x)) a;
  Array.of_list (List.rev !l), r, tax

(* ---- in a group ---- *)

exception Refused of string

let caps = ref { El_sat.max_conclusions = 200_000_000; max_seconds = 600. }
let threads = ref 0  (* 0: Bulk.threads *)

(* the dl/ facts a view holds, sorted *)
let current (v : Store.view) (o : vocab) =
  let l = ref [] in
  Array.iter (fun p -> if p >= 0 then Store.iter_prop v p (fun e w -> l := (e, p, w) :: !l)) o.outs;
  let a = Array.of_list !l in
  Array.sort compare a;
  a

(* does a group touch what the reasoner reads: a fact of the owl/ vocabulary, or of an object property the ontology
   names (in the state before or after) *)
let touches (v0 : Store.view) (v : Store.view) (o : vocab) (changes : Group.change array) =
  let roles = Hashtbl.create 16 in
  let add_roles (v : Store.view) =
    match Schema.by_name v.schema "owl/OnProperty", Schema.by_name v.schema "owl/Property" with
    | Some op, Some pr ->
      Store.iter_prop v op (fun _ w -> Hashtbl.replace roles w ());
      Store.iter_prop v pr (fun _ w -> Hashtbl.replace roles w ())
    | _ -> ()
  in
  let owl_change = Array.exists (fun (ch : Group.change) -> Hashtbl.mem o.owl_props ch.p) changes in
  owl_change
  || begin
    add_roles v0; add_roles v;
    (match Schema.by_name v.schema "owl/ChainOf" with
     | Some c -> List.iter (fun p -> match Schema.by_name v.schema p with Some q -> Store.iter_prop v q (fun _ w -> Hashtbl.replace roles w ()) | None -> ()) [ "owl/ChainOf"; "owl/First"; "owl/Second" ]; ignore c
     | None -> ());
    Array.exists (fun (ch : Group.change) -> Hashtbl.mem roles ch.p) changes
  end

(* does a group touch the ontology's axioms (not only its data) *)
let tbox_change (o : vocab) (changes : Group.change array) =
  Array.exists (fun (ch : Group.change) -> Hashtbl.mem o.owl_props ch.p && ch.p <> o.type_ && ch.p <> o.same_as && ch.p <> o.different_from) changes

let value_of_word (v : Store.view) p w = Store.value v (match Schema.find v.schema p with Some d -> d.typ | None -> Value.Tlink) w

(* the outputs after a group: the view with them, and the changes with theirs appended *)
let after ~(v0 : Store.view) ~limit (v : Store.view) (changes : Group.change array) =
  let on0 = Schema.has_rules v0.schema && enabled v0 and on = Schema.has_rules v.schema && enabled v in
  if (not on0) && not on then v, changes
  else
    match vocab v with
    | None -> v, changes
    | Some o ->
      (* a write of an output is the reasoner's alone *)
      Array.iter
        (fun (ch : Group.change) ->
          match ch.kind with
          | Added | Retracted | Now_asserted | Now_derived ->
            if Array.mem ch.p o.outs then
              raise (Refused (Printf.sprintf "%s is given by the reasoner dl/el only" (match Schema.find v.schema ch.p with Some d -> d.name | None -> string_of_int ch.p)))
          | Derived | Underived -> ())
        changes;
      let rules_changed = Schema.rules_key v0.schema <> Schema.rules_key v.schema in
      if on0 = on && (not rules_changed) && not (touches v0 v o changes) then v, changes
      else begin
        let now = current v o in
        let next =
          if not on then [||]
          else
            let threads = if !threads > 0 then !threads else !Bulk.threads in
            match compute ~caps:!caps ~threads v o with
            | a, _, _ -> a
            | exception Too_big m -> raise (Refused (Printf.sprintf "the reasoner dl/el stopped: %s" m))
        in
        (* the difference, both sorted *)
        let adds = ref [] and dels = ref [] in
        let i = ref 0 and j = ref 0 in
        while !i < Array.length now || !j < Array.length next do
          if !j >= Array.length next || (!i < Array.length now && compare now.(!i) next.(!j) < 0) then (dels := now.(!i) :: !dels; incr i)
          else if !i >= Array.length now || compare next.(!j) now.(!i) < 0 then (adds := next.(!j) :: !adds; incr j)
          else (incr i; incr j)
        done;
        let n = List.length !adds + List.length !dels in
        if n > limit then
          raise (Refused (Printf.sprintf "the reasoner dl/el derived more than %d facts from a group of %d facts" limit (Array.length changes)));
        let v = ref v and out = ref [] in
        List.iter
          (fun (e, p, w) -> v := Store.set !v e p w 0; out := { Group.kind = Underived; e; p; v = value_of_word !v p w } :: !out)
          (List.rev !dels);
        List.iter
          (fun (e, p, w) -> v := Store.set !v e p w 2; out := { Group.kind = Derived; e; p; v = value_of_word !v p w } :: !out)
          (List.rev !adds);
        !v, Array.append changes (Array.of_list (List.rev !out))
      end

(* ---- justifications ---- *)

(* the facts a dl/ fact of a view follows from: a minimal set of the ontology's axioms (El_just), as the facts that
   make them *)
let justification (v : Store.view) e p w =
  match vocab v with
  | None -> []
  | Some o ->
    let r = read v o in
    let goal : El_just.goal =
      if e = o.thing && p = o.out_equiv && w = o.nothing then Inconsistent
      else if p = o.out_type || p = o.out_direct_type then Type (e, w)
      else if p = o.out_equiv && w = o.nothing then Sub (e, -1)
      else Sub (e, w)
    in
    let srcs =
      match El_just.minimal r.onto.items goal with
      | Some l -> l
      | None -> []
    in
    (* an equivalence: both ways *)
    let srcs =
      if p = o.out_equiv && w <> o.nothing then
        List.sort_uniq compare (srcs @ Option.value (El_just.minimal r.onto.items (Sub (w, e))) ~default:[])
      else srcs
    in
    List.sort_uniq compare (List.concat_map (fun i -> r.facts.(i)) srcs)
