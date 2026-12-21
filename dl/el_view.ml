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
   equivalent to it (OWL's RDF mapping: the class and the expression are one set).

   An ontology loaded from RDF (Cepheus_rdf) is read the same: the loader's own properties (its vocabulary, and the
   triples of the OWL, RDF and RDFS predicates as loaded, which the owl/ facts say again) name nothing, rdf/iri names
   when it holds an IRI (a blank node's is "_:..."); so a blank node is anonymous, a class with an IRI is named. Its rdf:type triples are owl/Type facts: one whose class is of the OWL, RDF or RDFS
   vocabulary (owl:Class, owl:ObjectProperty, owl:NamedIndividual, owl:Axiom, ...) declares an entity and is no class
   assertion: the reasoner skips it. *)

(* the reasoner's names, its exception, and whether a view has it on: in the core (El_hook), which loads this code at
   its first use *)
let outputs = El_hook.outputs
let enabled = El_hook.enabled
let is_output = El_hook.is_output

exception Refused = El_hook.Refused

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
  iri : int;  (* rdf/iri, when the RDF loader's vocabulary is declared, else -1 *)
  loader : (int, unit) Hashtbl.t;  (* the RDF loader's own properties ([loader_property]): they name nothing *)
}

(* the namespaces of the OWL, RDF and RDFS vocabularies *)
let w3c = [ "http://www.w3.org/2002/07/owl#"; "http://www.w3.org/1999/02/22-rdf-syntax-ns#"; "http://www.w3.org/2000/01/rdf-schema#" ]

(* a property the RDF loader keeps for itself, by its name: its own vocabulary (rdf/predicate, rdf/kind, ...: a
   word, no IRI) and the triples of the OWL, RDF and RDFS predicates as loaded (rdf/<their IRI>, with a suffix of
   their objects' kind), which the owl/ facts say again; the triples of every other predicate (rdf/<its IRI>) are
   data. rdf/iri is apart: it names a thing when it holds an IRI *)
let loader_property name =
  String.starts_with ~prefix:"rdf/" name && name <> "rdf/iri"
  && (let rest = String.sub name 4 (String.length name - 4) in
      (not (String.contains rest ':')) || List.exists (fun ns -> String.starts_with ~prefix:ns rest) w3c)

let find_builtin (v : Store.view) builtin s =
  match Store.word v (Value.Text s) with
  | None -> None
  | Some w -> let r = ref None in Store.iter_things v builtin w (fun e -> if !r = None then r := Some e); !r

let vocab_cache : (Schema.t * vocab option) option Atomic.t = Atomic.make None

(* the vocabulary of a view: found again only when its schema is another (a schema is persistent: the same object
   while no group declares a property or changes a rule; owl:Thing and owl:Nothing, once found, stay) *)
let rec vocab (v : Store.view) =
  match Atomic.get vocab_cache with
  | Some (sc, Some o) when sc == v.schema -> Some o
  | _ -> let r = vocab_ v in Atomic.set vocab_cache (Some (v.schema, r)); r

and vocab_ (v : Store.view) =
  let p n = match Schema.by_name v.schema n with Some p -> p | None -> -1 in
  let need n = match Schema.by_name v.schema n with Some p -> p | None -> raise Not_found in
  match need "owl/Builtin" with
  | exception Not_found -> None
  | builtin -> (
    match find_builtin v builtin "Thing", find_builtin v builtin "Nothing" with
    | Some thing, Some nothing -> (
      try
        (* every owl/ property: Owl's vocabulary and the reasoner's extra inputs (Owl itself is above Reason) *)
        let owl_props = Hashtbl.create 64 and loader = Hashtbl.create 64 in
        for p = 0 to Schema.count v.schema - 1 do
          match Schema.find v.schema p with
          | Some d when String.starts_with ~prefix:"owl/" d.name -> Hashtbl.replace owl_props p ()
          | Some d when loader_property d.name -> Hashtbl.replace loader p ()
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
            out_direct_type = outs.(4); owl_props; iri = p "rdf/iri"; loader }
      with Not_found -> None)
    | _ -> None)

(* ---- the ontology of a view ---- *)

(* does a fact of property p, value word w, name its thing: a fact outside the owl/ vocabulary, the reasoner's
   outputs and the RDF loader's own properties; rdf/iri when it holds an IRI, not a blank node's label *)
let names (v : Store.view) (o : vocab) p w =
  if p = o.iri then (match Store.value v Value.Ttext w with Value.Text s -> not (String.starts_with ~prefix:"_:" s) | _ -> true)
  else not (Hashtbl.mem o.owl_props p || Array.mem p o.outs || Hashtbl.mem o.loader p)

(* is c a class of the OWL, RDF or RDFS vocabulary (by its rdf/iri): a type of it declares, it asserts nothing *)
let declaration (v : Store.view) (o : vocab) c =
  o.iri >= 0 && c <> o.thing && c <> o.nothing
  && (let r = ref false in
      Store.iter_values v c o.iri (fun w ->
          match Store.value v Value.Ttext w with
          | Value.Text s -> if List.exists (fun ns -> String.starts_with ~prefix:ns s) w3c then r := true
          | _ -> ());
      !r)

(* the same, remembered for the classes of one read *)
let declarations (v : Store.view) (o : vocab) =
  let h = Hashtbl.create 16 in
  fun c -> match Hashtbl.find_opt h c with Some b -> b | None -> let b = declaration v o c in Hashtbl.replace h c b; b

(* a thing with a defining fact and no fact that names it: an expression, not a named class *)
let is_anonymous (v : Store.view) (o : vocab) x =
  let def = ref false and own = ref false in
  Store.iter_facts v x (fun p w ->
      if p = o.intersection_of || p = o.union_of || p = o.one_of || p = o.complement_of || p = o.on_property then def := true
      else if names v o p w then own := true);
  !def && not !own

type read = {
  onto : El_ast.t;
  facts : (int * int * int) list array;  (* src -> the facts of its axiom: (thing, property, value word) *)
  named : (int, unit) Hashtbl.t;  (* the named classes (not anonymous) *)
  classified : (int, unit) Hashtbl.t;  (* those the axioms name: the classes classified *)
  roles : (int, unit) Hashtbl.t;  (* the object properties the ontology names *)
  nodes : (int, El_ast.cls) Hashtbl.t;  (* an anonymous thing -> its expression *)
  nominals : (int, unit) Hashtbl.t;  (* the individuals the class expressions name, and those they reach *)
}

(* the ontology of a view: its axioms, and its data ([abox]: every individual's; else only the individuals the
   axioms name, which are part of the ontology) *)
let read ?(abox = true) (v : Store.view) (o : vocab) : read =
  let items = ref [] and srcs = ref [] and n = ref 0 in
  let add ax facts = items := { El_ast.ax; src = !n } :: !items; srcs := facts :: !srcs; incr n in
  let values e p = let l = ref [] in Store.iter_values v e p (fun w -> l := w :: !l); List.rev !l in
  let first e p = match values e p with w :: _ -> Some w | [] -> None in
  let is_link p = match Schema.find v.schema p with Some d -> d.typ = Value.Tlink | None -> false in
  let defining p =
    p = o.intersection_of || p = o.union_of || p = o.one_of || p = o.complement_of || p = o.on_property
  in
  (* the things with a defining fact, found once from the defining properties: only they can be anonymous, and only
     their facts are looked at *)
  let anon = Hashtbl.create 1024 in
  List.iter (fun p -> Store.iter_prop v p (fun x _ -> Hashtbl.replace anon x None)) [ o.intersection_of; o.union_of; o.one_of; o.complement_of; o.on_property ];
  let anonymous x =
    match Hashtbl.find_opt anon x with
    | None -> false
    | Some (Some b) -> b
    | Some None ->
      let own = ref false in
      Store.iter_facts v x (fun p w -> if (not (defining p)) && names v o p w then own := true);
      Hashtbl.replace anon x (Some (not !own));
      not !own
  in
  let roles = Hashtbl.create 64 and named = Hashtbl.create 1024 and nodes = Hashtbl.create 1024 and nominals = Hashtbl.create 16 in
  (* an object property of the ontology: a property of links, not of the owl/ vocabulary or the reasoner's (an RDF
     load's own link properties count: the middle links of its long chains are) *)
  let role p =
    if is_link p && not (Hashtbl.mem o.owl_props p || Array.mem p o.outs) then (Hashtbl.replace roles p (); true)
    else false
  in
  (* an expression an RDF load left without a defining owl/ fact (a data restriction, a cardinality, an inverse
     property's restriction, ...): a blank node with only the loader's facts and owl/ ones, among them a triple of the
     OWL, RDF or RDFS vocabulary. An atomic class keyed by all those facts but the axioms about it (its subclasses,
     equivalents, disjoint classes, types) and its blank node's label (rdf/iri "_:..."), so that the same restriction
     written twice is one class (structural reasoning), under two labels too, and two that differ in what defines them
     are two; no named class *)
  let blank = Hashtbl.create 64 in
  let axioms = [ o.sub_class_of; o.equivalent_class; o.disjoint_with; o.type_; o.same_as; o.different_from ] in
  let rdf_expression x =
    o.iri >= 0
    &&
    match Hashtbl.find_opt blank x with
    | Some k -> k <> None
    | None ->
      let own = ref false and w3c = ref false and l = ref [] in
      Store.iter_facts v x (fun p w ->
          if names v o p w then own := true
          else begin
            if Hashtbl.mem o.loader p then w3c := true;
            if not (Array.mem p o.outs || List.mem p axioms || p = o.iri) then l := (p, w) :: !l
          end);
      let k = if !own || not !w3c then None else Some (String.concat " " (List.map (fun (p, w) -> Printf.sprintf "%d:%d" p w) (List.sort compare !l))) in
      Hashtbl.replace blank x k;
      k <> None
  in
  (* an expression's class and the defining facts it reads *)
  let rec cls depth facts x : El_ast.cls =
    if x = o.thing then Thing
    else if x = o.nothing then Nothing
    else if anonymous x && depth < 64 then begin
      let c = def (depth + 1) facts x in
      Hashtbl.replace nodes x c;
      c
    end
    else if rdf_expression x then begin
      let c = El_ast.Other ("rdf " ^ Option.get (Hashtbl.find blank x)) in
      Hashtbl.replace nodes x c;
      c
    end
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
    (match members o.one_of with [] -> () | l -> List.iter (fun a -> Hashtbl.replace nominals a ()) l; parts := El_ast.One l :: !parts);
    (match members o.complement_of with [] -> () | l -> List.iter (fun d -> parts := El_ast.Not (cls depth facts d) :: !parts) l);
    (match List.filter role (members o.on_property) with
     | [] -> ()
     | ps ->
       let one p : El_ast.cls list =
         let l = ref [] in
         List.iter (fun c -> fact o.some_values_from c; l := El_ast.Some_ (p, cls depth facts c) :: !l) (values x o.some_values_from);
         List.iter (fun a -> fact o.has_value a; Hashtbl.replace nominals a (); l := El_ast.Value (p, a) :: !l) (values x o.has_value);
         List.iter (fun c -> fact o.all_values_from c; l := El_ast.Other (Printf.sprintf "ObjectAllValuesFrom(%d %s)" p (El_ast.text (cls depth facts c))) :: !l) (values x o.all_values_from);
         List.iter (fun k -> fact o.max_cardinality k; l := El_ast.Other (Printf.sprintf "ObjectMaxCardinality(%d %d)" k p) :: !l) (values x o.max_cardinality);
         List.iter
           (fun k ->
             fact o.max_qualified_cardinality k;
             let on = match first x o.on_class with Some c -> fact o.on_class c; El_ast.text (cls depth facts c) | None -> "T" in
             l := El_ast.Other (Printf.sprintf "ObjectMaxCardinality(%d %d %s)" k p on) :: !l)
           (values x o.max_qualified_cardinality);
         if o.has_self >= 0 then List.iter (fun b -> fact o.has_self b; if b = 1 then l := El_ast.Self p :: !l) (values x o.has_self);
         (* the kinds of one property's restriction hold together (owl:someValuesFrom and owl:hasValue on one node) *)
         match !l with [] -> [] | [ c ] -> [ c ] | l -> [ El_ast.And l ]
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
  (* a description names its property only with an axiom (an RDF load describes every predicate it meets) *)
  let has_axiom d =
    List.exists
      (fun q -> q >= 0 && (try Store.iter_values v d q (fun _ -> raise_notrace Exit); false with Exit -> true))
      [ o.sub_property_of; o.equivalent_property; o.transitive; o.reflexive; o.domain; o.range ]
  in
  Store.iter_prop v o.property (fun d p ->
      if has_axiom d && role p then begin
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
  let classified = Hashtbl.copy named in
  let declaration = declarations v o in
  if not abox then begin
    let seen = Hashtbl.create 64 in
    Store.iter_prop v o.type_ (fun _ c ->
        if c <> o.thing && c <> o.nothing && not (Hashtbl.mem seen c) && not (declaration c) then begin
          Hashtbl.replace seen c ();
          (* a named class only the data names is no class of the ontology: not classified (its individuals get it
             as a type, and what ⊤ gets) *)
          if anonymous c then (let cc, _ = cl c in add (El_ast.Sub (cc, cc)) [])
        end)
  end;
  (* the data: types, equalities, the facts of the ontology's object properties; without [abox], only those of the
     individuals the axioms name, and of those they reach by these properties *)
  if not abox then begin
    let q = Queue.create () in
    Hashtbl.iter (fun a () -> Queue.add a q) nominals;
    let visit b = if not (Hashtbl.mem nominals b) then (Hashtbl.replace nominals b (); Queue.add b q) in
    while not (Queue.is_empty q) do
      let a = Queue.pop q in
      Hashtbl.iter (fun p () -> List.iter visit (values a p)) roles;
      (* an individual equal to one of them is one of them *)
      List.iter visit (values a o.same_as);
      Store.iter_things v o.same_as a visit
    done
  end;
  let mine x = abox || Hashtbl.mem nominals x in
  (* without the data, the expressions its types name are still the ontology's: interned (as x ⊑ x), so that a
     group's realisation finds them *)
  let individuals = Hashtbl.create 1024 in
  Store.iter_prop v o.type_ (fun x c ->
      if c <> o.thing && mine x && not (declaration c) then begin
        Hashtbl.replace individuals x ();
        let cc, fc = cl c in
        add (El_ast.Inst (x, cc)) ((x, o.type_, c) :: fc)
      end);
  Store.iter_prop v o.same_as (fun x y -> if mine x || mine y then add (El_ast.Same [ x; y ]) [ (x, o.same_as, y) ]);
  Store.iter_prop v o.different_from (fun x y -> if mine x || mine y then add (El_ast.Different [ x; y ]) [ (x, o.different_from, y) ]);
  Hashtbl.iter
    (fun p () ->
      if abox then
        Store.iter_prop v p (fun x y -> Hashtbl.replace individuals x (); Hashtbl.replace individuals y (); add (El_ast.Rel (x, p, y)) [ (x, p, y) ])
      else
        Hashtbl.iter
          (fun x () ->
            List.iter (fun y -> Hashtbl.replace individuals x (); add (El_ast.Rel (x, p, y)) [ (x, p, y) ]) (values x p);
            (* a link into one of them gives it its property's ranges, from wherever it comes *)
            Store.iter_things v p x (fun w -> if not (Hashtbl.mem nominals w) then (Hashtbl.replace individuals w (); add (El_ast.Rel (w, p, x)) [ (w, p, x) ])))
          nominals)
    (Hashtbl.copy roles);
  if not abox then Hashtbl.iter (fun a () -> Hashtbl.replace individuals a ()) nominals;
  let items = Array.of_list (List.rev !items) in
  let named_a = Array.of_seq (Hashtbl.to_seq_keys named) in
  let onto = El_ast.make ~classes:named_a ~individuals:(Array.of_seq (Hashtbl.to_seq_keys individuals)) items in
  { onto; facts = Array.of_list (List.rev !srcs); named; classified; roles; nodes; nominals }

(* ---- the ontology's saturation, kept between groups ---- *)

exception Too_big of string

(* the axioms saturated without the data (but for the individuals they name), with what the data's realisation
   reads of them; kept for the groups that write data only, while the ontology's facts stay *)
type base = {
  tb : read;
  ix : El_index.t;
  sat : El_sat.t;
  tax : El_tax.t;
  out : (int * int * int) array;  (* the ontology's outputs (no dl/Type), sorted *)
  mutable runs : Store.run array;
  mutable stamps : (int * Store.stamp) list;
  key : int;  (* the rules' key it was made under *)
}

let tbox_props (o : vocab) = Hashtbl.fold (fun p () acc -> if p <> o.type_ && p <> o.same_as && p <> o.different_from then p :: acc else acc) o.owl_props []

let cmp3 (a, b, c) (x, y, z) = match Int.compare a x with 0 -> (match Int.compare b y with 0 -> Int.compare c z | k -> k) | k -> k

let sorted_unique (l : (int * int * int) list) =
  let a = Array.of_list l in
  Array.sort cmp3 a;
  let out = ref [] and prev = ref (-1, -1, -1) in
  Array.iter (fun x -> if cmp3 x !prev <> 0 then (out := x :: !out; prev := x)) a;
  Array.of_list (List.rev !out)

let trace = Sys.getenv_opt "EL_TRACE" <> None
let ms t0 = (Unix.gettimeofday () -. t0) *. 1000.

let make_base ~caps ~threads (v : Store.view) (o : vocab) =
  let t0 = Unix.gettimeofday () in
  let tb = read ~abox:false v o in
  let t1 = Unix.gettimeofday () in
  let ix = El_index.build tb.onto in
  let sat = try El_sat.saturate ~threads ~caps ~seeds:`Roots ix with El_sat.Stopped m -> raise (Too_big m) in
  let t2 = Unix.gettimeofday () in
  let tax = El_tax.build ~threads sat in
  (* the ontology's facts, made in (thing, property, value) order: the classes by their thing, for each its three
     properties in the order of their ids, each property's values sorted (no sort of the whole) *)
  let named c = Hashtbl.mem tb.classified c in
  let out = ref [] in
  if not tax.inconsistent then begin
    let members = Hashtbl.create 1024 in
    Array.iter (fun d -> if named ix.a1.(d) && not (El_tax.unsat tax d) then Hashtbl.add members tax.rep.(d) ix.a1.(d)) ix.classes;
    let top_eq = List.filter named (List.map (fun d -> ix.a1.(d)) tax.top_eq) in
    let cls = Array.of_list (List.filter (fun c -> named ix.a1.(c)) (Array.to_list ix.classes)) in
    Array.sort (fun x y -> Int.compare ix.a1.(x) ix.a1.(y)) cls;
    let props = List.sort compare (List.filter (fun p -> p >= 0) [ o.out_sub; o.out_direct; o.out_equiv ]) in
    let sorted l = List.sort_uniq Int.compare l in
    Array.iter
      (fun c ->
        let a = ix.a1.(c) in
        let lists =
          if El_tax.unsat tax c then [ (o.out_equiv, [ o.nothing ]) ]
          else begin
            let r = tax.rep.(c) in
            let eq = if r = ix.top then List.filter (fun b -> b <> a) top_eq else List.filter (fun b -> b <> a) (Hashtbl.find_all members r) in
            let sup = Array.fold_left (fun acc s -> Hashtbl.find_all members s @ acc) [] tax.supers.(c) in
            let sup = if r = ix.top then eq else eq @ sup @ top_eq in
            let dir =
              if r = ix.top then []
              else Array.fold_left (fun acc p -> if p = ix.top then o.thing :: acc else Hashtbl.find_all members p @ acc) [] tax.direct.(c)
            in
            [ (o.out_sub, List.filter (fun b -> b <> a) sup); (o.out_direct, dir); (o.out_equiv, if r = ix.top then [] else eq) ]
          end
        in
        List.iter
          (fun p -> match List.assoc_opt p lists with Some l -> List.iter (fun w -> out := (a, p, w) :: !out) (sorted l) | None -> ())
          props)
      cls
  end;
  let out = Array.of_list (List.rev !out) in

  if trace then
    Printf.eprintf "dl/el: the ontology read %.1f ms (%d axioms), indexed and saturated %.1f ms, its taxonomy and %d facts %.1f ms\n%!"
      ((t1 -. t0) *. 1000.) (Array.length tb.onto.items) ((t2 -. t1) *. 1000.) (Array.length out) (ms t2);
  { tb; ix; sat; tax; out; runs = v.runs; stamps = List.map (fun p -> p, Store.stamp v p (-1)) (tbox_props o); key = Schema.rules_key v.schema }

let cache : base option Atomic.t = Atomic.make None

(* the kept saturation, if the view's ontology is the one it was made of: by identity (the runs and the stamps of the
   ontology's properties), else by the axioms read again *)
let cached (v : Store.view) (o : vocab) =
  match Atomic.get cache with
  | Some b when b.key = Schema.rules_key v.schema ->
    if v.runs == b.runs && List.for_all (fun (p, st) -> Store.same_stamp (Store.stamp v p (-1)) st) b.stamps then Some b
    else begin
      let tb = read ~abox:false v o in
      if Array.map (fun (i : El_ast.item) -> i.ax) tb.onto.items = Array.map (fun (i : El_ast.item) -> i.ax) b.tb.onto.items then begin
        b.runs <- v.runs;
        b.stamps <- List.map (fun p -> p, Store.stamp v p (-1)) (tbox_props o);
        Some b
      end
      else None
    end
  | _ -> None

let base ~caps ~threads v o =
  match cached v o with
  | Some b -> b
  | None -> let b = make_base ~caps ~threads v o in Atomic.set cache (Some b); b

(* ---- the data's realisation ---- *)

(* the individuals of a view: every thing with a type (owl/Type) or a fact of an object property the ontology names,
   but those the ontology names (they are in the base) *)
let all_individuals (v : Store.view) (o : vocab) (b : base) =
  let h = Hashtbl.create 1024 in
  let add x = if not (Hashtbl.mem b.tb.nominals x) then Hashtbl.replace h x () in
  let declaration = declarations v o in
  Store.iter_prop v o.type_ (fun x c -> if not (declaration c) then add x);
  List.iter (fun p -> Store.iter_prop v p (fun x y -> add x; add y)) [ o.same_as; o.different_from ];
  Hashtbl.iter (fun p () -> Store.iter_prop v p (fun x y -> add x; add y)) b.tb.roles;
  h

(* the region of a group: the individuals it touched, those that reach them by the ontology's properties, and then
   everything these reach (the realisation of the first two may change; the rest is read) *)
let region (v : Store.view) (o : vocab) (b : base) (touched : int list) =
  let changed = Hashtbl.create 64 and q = Queue.create () in
  let visit x = if not (Hashtbl.mem changed x || Hashtbl.mem b.tb.nominals x) then (Hashtbl.replace changed x (); Queue.add x q) in
  (* equal individuals (owl/SameAs, both ways) are one: each reaches what the other does *)
  let same x f = Store.iter_values v x o.same_as f; Store.iter_things v o.same_as x f in
  List.iter visit touched;
  while not (Queue.is_empty q) do
    let y = Queue.pop q in
    Hashtbl.iter (fun p () -> Store.iter_things v p y (fun x -> visit x)) b.tb.roles;
    same y visit
  done;
  let reach = Hashtbl.copy changed in
  Hashtbl.iter (fun x () -> Queue.add x q) changed;
  let go y = if not (Hashtbl.mem reach y || Hashtbl.mem b.tb.nominals y) then (Hashtbl.replace reach y (); Queue.add y q) in
  while not (Queue.is_empty q) do
    let x = Queue.pop q in
    Hashtbl.iter (fun p () -> Store.iter_values v x p go) b.tb.roles;
    same x go
  done;
  changed, reach

(* the realisation of [reach] (a region closed under links): the named types of each individual of [out] *)
let realise (v : Store.view) (o : vocab) (b : base) (reach : (int, unit) Hashtbl.t) (out : (int, unit) Hashtbl.t) =
  let ix = b.ix in
  let inds = Array.of_seq (Hashtbl.to_seq_keys reach) in
  Array.sort compare inds;
  let idx = Hashtbl.create (Array.length inds) in
  Array.iteri (fun i x -> Hashtbl.replace idx x i) inds;
  let unknown = Array.make (Array.length inds) [] in
  let unknown_of = unknown in
  let declaration = declarations v o in
  let types =
    Array.map
      (fun x ->
        let l = ref [] in
        Store.iter_values v x o.type_ (fun c ->
            if c <> o.thing && not (declaration c) then
              let cls =
                match Hashtbl.find_opt b.tb.nodes c with
                | Some e -> e
                | None -> if is_anonymous v o c then raise El_abox.Full else El_ast.Named c
              in
              (* an expression the ontology's saturation does not know, or holds only on left sides (it was not
                 decomposed): made again with the data's types; a named class it does not know: the data's own *)
              match El_index.lookup ix cls, cls with
              | Some k, _ when ix.kind.(k) = El_index.k_named || Bytes.get ix.pos k <> '\000' -> l := k :: !l
              | None, El_ast.Named c -> unknown_of.(Hashtbl.find idx x) <- c :: unknown_of.(Hashtbl.find idx x)
              | _ -> raise El_abox.Full);
        !l)
      inds
  in
  let links =
    Array.map
      (fun x ->
        let l = ref [] in
        Hashtbl.iter
          (fun p () ->
            match Hashtbl.find_opt ix.roles p with
            | None -> ()
            | Some r ->
              Store.iter_values v x p (fun y ->
                  match Hashtbl.find_opt idx y with
                  | Some j -> l := (r, j) :: !l
                  | None -> (match Hashtbl.find_opt ix.nominal y with Some c -> l := (r, -1 - c) :: !l | None -> raise El_abox.Full)))
          b.tb.roles;
        !l)
      inds
  in
  (* a link into an individual gives it the ranges of its property, wherever the link comes from (the region holds
     the individuals the data's links reach, not those that reach them) *)
  let types =
    Array.mapi
      (fun i x ->
        let l = ref types.(i) in
        Hashtbl.iter
          (fun p () ->
            match Hashtbl.find_opt ix.roles p with
            | Some r when Array.length ix.ran.(r) > 0 ->
              let any = ref false in
              Store.iter_things v p x (fun _ -> any := true);
              if !any then l := Array.to_list ix.ran.(r) @ !l
            | _ -> ())
          b.tb.roles;
        !l)
      inds
  in
  (* equal individuals: one context, a class's representative's, with the types and links of all its members *)
  let n = Array.length inds in
  let up = Array.init n Fun.id in
  let rec find i = if up.(i) = i then i else (let r = find up.(i) in up.(i) <- r; r) in
  Array.iteri
    (fun i x ->
      Store.iter_values v x o.same_as (fun y ->
          match Hashtbl.find_opt idx y with
          | Some j -> let a = find i and c = find j in if a <> c then up.(max a c) <- min a c
          | None -> raise El_abox.Full))
    inds;
  let bad = ref false in
  Array.iteri
    (fun i x -> Store.iter_values v x o.different_from (fun y -> match Hashtbl.find_opt idx y with Some j -> if find i = find j then bad := true | None -> ()))
    inds;
  let types0 = types and links0 = links and unknown0 = Array.copy unknown in
  let types = Array.make n [] and links = Array.make n [] in
  Array.fill unknown 0 n [];
  for i = 0 to n - 1 do
    let r = find i in
    types.(r) <- types0.(i) @ types.(r);
    unknown.(r) <- unknown0.(i) @ unknown.(r);
    links.(r) <- List.map (fun (p, t) -> if t >= 0 then (p, find t) else (p, t)) links0.(i) @ links.(r)
  done;
  let cs = El_abox.saturate b.sat { types; links } in
  let res = ref [] in
  Array.iteri
    (fun i x ->
      let i = find i in
      if cs.(i).bot then bad := true
      else if Hashtbl.mem out x then begin
        let ts = El_abox.types b.sat cs.(i) @ unknown.(i) in
        (* i is the representative here *)
        (* a thing is an individual while it has a type, an equality or a fact of the ontology's properties *)
        let any = ref false in
        let some p = if not !any then (Store.iter_values v x p (fun _ -> any := true); if not !any then Store.iter_things v p x (fun _ -> any := true)) in
        Store.iter_values v x o.type_ (fun c -> if not (declaration c) then any := true);
        List.iter some [ o.same_as; o.different_from ];
        Hashtbl.iter (fun p () -> some p) b.tb.roles;
        let ts = if !any then List.sort_uniq compare ts else [] in
        List.iter (fun c -> res := (x, o.out_type, c) :: !res) ts;
        (* the most specific: no other type of x strictly below it *)
        let concept c = Hashtbl.find_opt ix.named c in
        List.iter
          (fun c ->
            let below =
              match concept c with
              | None -> false
              | Some cc ->
                List.exists
                  (fun d ->
                    d <> c
                    && match concept d with
                    | Some cd -> b.tax.rep.(cd) <> b.tax.rep.(cc) && El_sat.mem b.sat cd cc
                    | None -> El_sat.mem b.sat ix.top cc (* the data's own class: below what ⊤ is below *))
                  ts
            in
            if not below then res := (x, o.out_direct_type, c) :: !res)
          ts
      end)
    inds;
  if !bad then None else Some !res

(* the types the ontology's own individuals (its nominals) have in the base *)
let nominal_types (o : vocab) (b : base) =
  let ix = b.ix in
  let res = ref [] in
  Hashtbl.iter
    (fun a () ->
      match Hashtbl.find_opt ix.nominal a with
      | Some c ->
        let ts = El_tax.types b.tax a in
        List.iter (fun t -> res := (a, o.out_type, t) :: !res) ts;
        List.iter
          (fun t ->
            let ct = Hashtbl.find ix.named t in
            if not (List.exists (fun d -> d <> t && let cd = Hashtbl.find ix.named d in b.tax.rep.(cd) <> b.tax.rep.(ct) && El_sat.mem b.sat cd ct) ts) then
              res := (a, o.out_direct_type, t) :: !res)
          ts;
        ignore c
      | None -> ())
    b.tb.nominals;
  !res

(* ---- in a group ---- *)

let caps = ref { El_sat.max_conclusions = 200_000_000; max_seconds = 600. }
let threads = ref 0  (* 0: Bulk.threads *)

let value_of_word (v : Store.view) p w = Store.value v (match Schema.find v.schema p with Some d -> d.typ | None -> Value.Tlink) w

(* the dl/ facts a view holds (all, or those of some individuals), sorted *)
let current ?only (v : Store.view) (o : vocab) =
  let l = ref [] in
  (match only with
   | None -> Array.iter (fun p -> if p >= 0 then Store.iter_prop v p (fun e w -> l := (e, p, w) :: !l)) o.outs
   | Some xs -> Hashtbl.iter (fun x () -> List.iter (fun p -> if p >= 0 then Store.iter_values v x p (fun w -> l := (x, p, w) :: !l)) [ o.out_type; o.out_direct_type ]) xs);
  sorted_unique !l

(* does a group touch the ontology's axioms (not only its data) *)
let tbox_change (o : vocab) (changes : Group.change array) =
  Array.exists (fun (ch : Group.change) -> Hashtbl.mem o.owl_props ch.p && ch.p <> o.type_ && ch.p <> o.same_as && ch.p <> o.different_from) changes

let inconsistent_in (v : Store.view) (o : vocab) = o.out_equiv >= 0 && Store.mem v o.thing o.out_equiv o.nothing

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
          | Derived | Underived | Erased -> ())
        changes;
      let t0 = Unix.gettimeofday () in
      let threads = if !threads > 0 then !threads else !Bulk.threads in
      let caps = !caps in
      let rules_changed = Schema.rules_key v0.schema <> Schema.rules_key v.schema in
      (* what to do: everything (the rules or the ontology changed, or it is inconsistent), the data a group touched,
         or nothing *)
      let plan =
        if not on then `Off
        else if rules_changed || on0 <> on || tbox_change o changes || inconsistent_in v o then `All
        else
          match cached v o with
          | None ->
            (* no saturation kept (a new process, another database): made once, the data's part then as a group's *)
            `Some
          | Some b ->
            let touched = ref [] in
            Array.iter
              (fun (ch : Group.change) ->
                if ch.p = o.type_ then (match ch.v with Value.Link c when declaration v o c -> () | _ -> touched := ch.e :: !touched)
                else if Hashtbl.mem b.tb.roles ch.p || ch.p = o.same_as || ch.p = o.different_from then (
                  touched := ch.e :: !touched;
                  match ch.v with Value.Link y -> touched := y :: !touched | _ -> ()))
              changes;
            if !touched = [] then `Nothing
            else if List.exists (fun x -> Hashtbl.mem b.tb.nominals x) !touched then `All
            else `Some
      in
      let diff ~now ~next =
        let m = Array.length now + Array.length next in
        let es = Array.make m 0 and ps = Array.make m 0 and ws = Array.make m 0 and ss = Array.make m 0 and olds = Array.make m 0 in
        let k = ref 0 in
        let put (e, p, w) st old = es.(!k) <- e; ps.(!k) <- p; ws.(!k) <- w; ss.(!k) <- st; olds.(!k) <- old; incr k in
        let i = ref 0 and j = ref 0 in
        while !i < Array.length now || !j < Array.length next do
          if !j >= Array.length next || (!i < Array.length now && cmp3 now.(!i) next.(!j) < 0) then (put now.(!i) 0 2; incr i)
          else if !i >= Array.length now || cmp3 next.(!j) now.(!i) < 0 then (put next.(!j) 2 0; incr j)
          else (incr i; incr j)
        done;
        let n = !k in
        if n > limit then
          raise (Refused (Printf.sprintf "the reasoner dl/el derived more than %d facts from a group of %d facts" limit (Array.length changes)));
        let v = Store.set_sorted ~olds v es ps ws ss n in
        let ch st kind = List.init n Fun.id |> List.filter (fun x -> ss.(x) = st) |> List.map (fun x -> { Group.kind; e = es.(x); p = ps.(x); v = value_of_word v ps.(x) ws.(x) }) in
        let out = Array.of_list (ch 0 Group.Underived @ ch 2 Group.Derived) in
        if trace then Printf.eprintf "dl/el: %d changes, the group's reasoning %.1f ms\n%!" n (ms t0);
        v, Array.append changes out
      in
      let everything () =
        let b = match make_base ~caps ~threads v o with b -> Atomic.set cache (Some b); b | exception Too_big m -> raise (Refused (Printf.sprintf "the reasoner dl/el stopped: %s" m)) in
        let next =
          if b.tax.inconsistent then [| (o.thing, o.out_equiv, o.nothing) |]
          else
            let inds = all_individuals v o b in
            match realise v o b inds inds with
            | Some ts -> sorted_unique (Array.to_list b.out @ nominal_types o b @ ts)
            | None -> [| (o.thing, o.out_equiv, o.nothing) |]
            | exception El_abox.Full -> raise (Refused "the reasoner dl/el: the universal property with data is not reasoned yet")
        in
        diff ~now:(current v o) ~next
      in
      if trace then Array.iter (fun (ch : Group.change) -> Printf.eprintf "dl/el: change %d %d %s kind %d\n" ch.e ch.p (Value.to_string ch.v) (Group.code ch.kind)) changes;
      if trace then Printf.eprintf "dl/el: plan %s\n%!" (match plan with `Nothing -> "nothing" | `Off -> "off" | `All -> "all" | `Some -> "region");
      match plan with
      | `Nothing -> v, changes
      | `Off -> diff ~now:(current v o) ~next:[||]
      | `All -> everything ()
      | `Some -> (
        let b = match base ~caps ~threads v o with b -> b | exception Too_big m -> raise (Refused (Printf.sprintf "the reasoner dl/el stopped: %s" m)) in
        let touched = ref [] in
        Array.iter
          (fun (ch : Group.change) ->
            if ch.p = o.type_ then (match ch.v with Value.Link c when declaration v o c -> () | _ -> touched := ch.e :: !touched)
            else if Hashtbl.mem b.tb.roles ch.p || ch.p = o.same_as || ch.p = o.different_from then (
              touched := ch.e :: !touched;
              match ch.v with Value.Link y -> touched := y :: !touched | _ -> ()))
          changes;
        if List.exists (fun x -> Hashtbl.mem b.tb.nominals x) !touched then everything ()
        else
        let changed, reach = region v o b !touched in
        if trace then Printf.eprintf "dl/el: region %d individuals, %d to realise again\n%!" (Hashtbl.length reach) (Hashtbl.length changed);
        match realise v o b reach changed with
        | Some ts -> diff ~now:(current ~only:changed v o) ~next:(sorted_unique ts)
        | None | (exception El_abox.Full) -> everything ())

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

(* ---- the reasoner, given to the core ---- *)

let impl =
  { El_hook.tbox_change = (fun v changes -> match vocab v with Some o -> tbox_change o changes | None -> false);
    after;
    justification }

(* the properties the reasoner reads: the owl/ vocabulary's, the object properties the axioms name (its roles), an
   RDF load's own *)
let inputs (v : Store.view) =
  match vocab v with
  | None -> []
  | Some o ->
    let r = read ~abox:false v o in
    let l = ref [] in
    Hashtbl.iter (fun p () -> l := p :: !l) o.owl_props;
    Hashtbl.iter (fun p () -> l := p :: !l) r.roles;
    Hashtbl.iter (fun p _ -> l := p :: !l) o.loader;
    List.sort_uniq compare !l

(* at the plugin's load, or at the start of a program that links this library: the core calls this code from then *)
let install () = El_hook.install_inputs inputs; El_hook.install impl
let () = install ()
