(* The ontology as the saturation reads it: every class expression interned once, with its polarity (positive: it
   occurs on a right side, so it is decomposed; negative: on a left side, so it is composed), and the told axioms,
   indexed by their left side. As ELK indexes it (Kazakov, Krötzsch, Simančík, "The incredible ELK", JAR 2014, §3):
   no full normal form, only conjunctions made binary and the expressions outside EL that a rewriting brings back
   into it.

   Concepts are ints 0 .. n-1. Their kinds:
   - Named c (a class of the signature), Atom (a data restriction kept as an atomic class), Nominal a (the class {a}
     of an individual), Top, Bottom;
   - Conj (x, y): x ⊓ y, binary;
   - Some (r, x): ∃r.x; Self r: ∃r.Self;
   - Edge (r, b): a property assertion's right side, "an r-link to the individual b itself" (positive only);
   - Filler (r, x): the root of the context an ∃r.x on a right side links to when r or a super-property has ranges:
     x ⊓ ran*(r), a concept of its own (ELK 0.5's sub-contexts do the same). *)

let k_named = 0
let k_top = 1
let k_bottom = 2
let k_conj = 3
let k_some = 4
let k_nominal = 5
let k_self = 6
let k_edge = 7
let k_filler = 8
let k_atom = 9

(* a growable int array *)
type dyn = { mutable a : int array; mutable n : int }

let dyn () = { a = Array.make 16 0; n = 0 }

let push d x =
  if d.n = Array.length d.a then begin
    let b = Array.make (2 * d.n) 0 in
    Array.blit d.a 0 b 0 d.n;
    d.a <- b
  end;
  Array.unsafe_set d.a d.n x;
  d.n <- d.n + 1

let get d i = Array.unsafe_get d.a i

(* compressed rows: the values of row i are vals.(off.(i)) .. vals.(off.(i+1) - 1) *)
type csr = { off : int array; vals : int array }

let csr_of (rows : (int * int) list array) ~width =
  (* each row a list of tuples of [width] ints packed: width 1 or 2 (pairs stored side by side) *)
  let n = Array.length rows in
  let off = Array.make (n + 1) 0 in
  Array.iteri (fun i l -> off.(i + 1) <- off.(i) + (width * List.length l)) rows;
  let vals = Array.make off.(n) 0 in
  Array.iteri
    (fun i l ->
      let j = ref off.(i) in
      List.iter (fun (x, y) -> vals.(!j) <- x; if width = 2 then vals.(!j + 1) <- y; j := !j + width) (List.rev l))
    rows;
  { off; vals }

type report = {
  mutable axioms : int;  (* in the input *)
  mutable kept : int;  (* reasoned with, whole or rewritten into EL *)
  mutable skipped : (string * int) list;  (* outside EL, by the construct that put them out: their number *)
  mutable approximated : int;  (* data restrictions kept as atomic classes *)
  mutable nominals : bool;  (* class expressions name individuals: reasoned as ELK does (sound, maybe incomplete) *)
  mutable union_parts : int;  (* the union part of DisjointUnion axioms, skipped *)
}

type t = {
  n : int;  (* concepts *)
  kind : int array;
  a1 : int array;  (* Named: the class; Nominal: the individual; Conj: x; Some, Self, Edge, Filler: the role *)
  a2 : int array;  (* Conj: y; Some, Filler: the filler concept; Edge: the individual's Nominal concept *)
  pos : Bytes.t;  (* 1: occurs positively *)
  neg : Bytes.t;  (* 1: occurs negatively *)
  told : csr;  (* concept -> (super concept, src) pairs *)
  conj_by : csr;  (* concept x -> (y, x ⊓ y) for each negative conjunction it is a member of *)
  some_by : csr;  (* concept x -> (r, ∃r.x) for each negative existential with filler x *)
  self_neg : (int * int) array;  (* (r, ∃r.Self) negative *)
  filler : int array;  (* a positive ∃r.x: the root concept of the context it links to; -1 otherwise *)
  fill_src : int array array;  (* a Filler concept: the srcs of the range axioms it holds, by its ranges' order *)
  fill_ran : int array array;  (* a Filler concept: the range concepts it adds *)
  ran : int array array;  (* ran*(r): the range concepts of r and its super-properties *)
  edge_ran : int array array;  (* an Edge (r, b): the range concepts b gets, *)
  edge_ran_src : int array array;  (* and their range axioms' srcs *)
  top : int;
  bottom : int;
  top_used : bool;  (* ⊤ occurs negatively or has told supers: every context gets it *)
  (* properties, interned 0 .. nr-1 (fresh ones for long chains after the named ones) *)
  nr : int;
  role_name : int array;  (* the caller's property id; -1 for a fresh one *)
  le : Bytes.t;  (* r ⊑* s: bit (r * nr + s) *)
  sups : int array array;  (* sup*(r), r included *)
  comp : (int, int array) Hashtbl.t;  (* r1 * nr + r2 -> the s with r1 ∘ r2 ⊑ s through super-properties, as
                                         s * 2 + 1 (a chain), s * 2 (only a transitivity) *)
  comp_src : (int, int array) Hashtbl.t;  (* the same key -> the chain axiom src of each s, in the same order *)
  first : Bytes.t;  (* r can be the first link of a chain *)
  second : Bytes.t;  (* r can be the second *)
  top_role : int;  (* owl:topObjectProperty's number, -1 if unused: reflexive, and what one individual makes true
                     of ∃U.x holds of everything (El_sat broadcasts it) *)
  reflexive : Bytes.t;  (* r is reflexive (a reflexive property is below it) *)
  subs_of : int array array;  (* sub*(r), r excluded *)
  refl : int array;  (* reflexive properties *)
  refl_src : int array;
  role_sub_src : (int, int) Hashtbl.t;  (* r * nr + s for a told r ⊑ s: its src *)
  (* names *)
  named : (int, int) Hashtbl.t;  (* class -> its Named concept *)
  nominal : (int, int) Hashtbl.t;  (* individual -> its Nominal concept *)
  memo : (int * int * int, int) Hashtbl.t;  (* (kind, a1, a2) -> the concept: read only after the build *)
  atoms : (string, int) Hashtbl.t;
  roles : (int, int) Hashtbl.t;  (* the caller's property -> its number *)
  classes : int array;  (* Named concepts to classify, in the order of the input's classes *)
  individuals : int array;  (* Nominal concepts to realise *)
  report : report;
}

let le_bit t r s = let i = (r * t.nr) + s in Char.code (Bytes.unsafe_get t.le (i lsr 3)) land (1 lsl (i land 7)) <> 0

(* ---- building ---- *)

type b = {
  kind_d : dyn;
  a1_d : dyn;
  a2_d : dyn;
  pol_d : dyn;  (* bit 1 pos, bit 2 neg *)
  memo : (int * int * int, int) Hashtbl.t;
  atoms : (string, int) Hashtbl.t;
  roles : (int, int) Hashtbl.t;  (* the caller's property -> its interned number *)
  rname : dyn;
  mutable told_l : (int * int * int) list;  (* (sub, super, src) *)
  mutable rsub : (int * int * int) list;  (* (r, s, src) *)
  mutable chains : (int * int * int * int) list;  (* (r1, r2, s, src) *)
  mutable trans : (int * int) list;
  mutable reflx : (int * int) list;
  mutable ranges : (int * int * int) list;  (* (r, concept, src) *)
  mutable edges : int list;  (* Edge concepts *)
  mutable somes : int list;  (* positive Some concepts *)
  b_named : (int, int) Hashtbl.t;
  b_nominal : (int, int) Hashtbl.t;
  rep : report;
  mutable cur : int;  (* the src of the axiom being added *)
  same_rep : (int, int) Hashtbl.t;  (* an individual -> the representative of its SameIndividual class *)
  negated : (int, unit) Hashtbl.t;  (* complements whose disjointness is told *)
  edge_set : (int, unit) Hashtbl.t;
}

let concept b k x y =
  (* equal individuals (SameIndividual) are one {a}: their class's representative's *)
  let x = if k = 5 then (match Hashtbl.find_opt b.same_rep x with Some r -> r | None -> x) else x in
  match Hashtbl.find_opt b.memo (k, x, y) with
  | Some c -> c
  | None ->
    let c = b.kind_d.n in
    push b.kind_d k; push b.a1_d x; push b.a2_d y; push b.pol_d 0;
    Hashtbl.replace b.memo (k, x, y) c;
    (match k with
     | 0 -> Hashtbl.replace b.b_named x c
     | 5 -> Hashtbl.replace b.b_nominal x c
     | _ -> ());
    c

let mark b c pol = b.pol_d.a.(c) <- b.pol_d.a.(c) lor pol

let role b r =
  match Hashtbl.find_opt b.roles r with
  | Some i -> i
  | None -> let i = b.rname.n in push b.rname r; Hashtbl.replace b.roles r i; i

let fresh_role b = let i = b.rname.n in push b.rname (-1); i

let pos = 1
let neg = 2

(* an expression outside EL is an atomic class of its own, keyed by its text (structural reasoning: A ⊑ X ⊔ Y and
   X ⊔ Y ⊑ B give A ⊑ B, as ELK's tests ask); what EL can say of it is told beside: each member of a union is below
   it, a complement ¬x on a right side is disjoint from x, each individual of a one-of is in it *)
let construct key = match String.index_opt key '(' with Some i -> String.sub key 0 i | None -> key

let note b name =
  b.rep.skipped <- (match List.assoc_opt name b.rep.skipped with Some n -> (name, n + 1) :: List.remove_assoc name b.rep.skipped | None -> (name, 1) :: b.rep.skipped)

let atom b key =
  match Hashtbl.find_opt b.atoms key with
  | Some i -> concept b k_atom i 0, false
  | None -> let i = Hashtbl.length b.atoms in Hashtbl.replace b.atoms key i; concept b k_atom i 0, true

let rec intern b pol (c : El_ast.cls) =
  let r =
    match c with
    | Named x -> concept b k_named x 0
    | Thing -> concept b k_top 0 0
    | Nothing -> concept b k_bottom 0 0
    | And [] -> concept b k_top 0 0
    | And [ x ] -> intern b pol x
    | And l ->
      let ms = List.sort_uniq compare (List.map (intern b pol) l) in
      let rec fold = function
        | [] -> concept b k_top 0 0
        | [ x ] -> x
        | x :: rest -> let y = fold rest in let c = concept b k_conj x y in mark b c pol; c
      in
      fold ms
    | Some_ (p, x) ->
      let f = intern b pol x in
      let c = concept b k_some (role b p) f in
      if pol land pos <> 0 && b.pol_d.a.(c) land pos = 0 then b.somes <- c :: b.somes;
      c
    | Value (p, a) ->
      b.rep.nominals <- true;
      let f = concept b k_nominal a 0 in
      mark b f pol;
      let c = concept b k_some (role b p) f in
      if pol land pos <> 0 && b.pol_d.a.(c) land pos = 0 then b.somes <- c :: b.somes;
      c
    | One [ a ] -> b.rep.nominals <- true; concept b k_nominal a 0
    | One l ->
      b.rep.nominals <- true;
      let c, fresh = atom b (El_ast.text c) in
      if fresh then begin
        note b "ObjectOneOf";
        List.iter (fun a -> let x = concept b k_nominal a 0 in mark b x (pos lor neg); b.told_l <- (x, c, b.cur) :: b.told_l) l
      end;
      c
    | Self p -> concept b k_self (role b p) 0
    | Data _ ->
      let c, fresh = atom b (El_ast.text c) in
      if fresh then b.rep.approximated <- b.rep.approximated + 1;
      c
    | Or l ->
      let c, fresh = atom b (El_ast.text c) in
      if fresh then begin
        note b "ObjectUnionOf";
        List.iter (fun x -> let x = intern b neg x in b.told_l <- (x, c, b.cur) :: b.told_l) l
      end;
      c
    | Not x ->
      let key = El_ast.text c in
      let c, fresh = atom b key in
      if fresh then note b "ObjectComplementOf";
      if pol land pos <> 0 && not (Hashtbl.mem b.negated c) then begin
        Hashtbl.replace b.negated c ();
        let both = concept b k_conj (min c (intern b neg x)) (max c (intern b neg x)) in
        mark b both neg;
        b.told_l <- (both, concept b k_bottom 0 0, b.cur) :: b.told_l
      end;
      c
    | Other key ->
      let c, fresh = atom b key in
      if fresh then note b (construct key);
      c
  in
  mark b r pol;
  r

(* the alternatives of a left side: a union on the left splits, inside conjunctions and existentials too
   (∃r.(x ⊔ y) ⊑ z is ∃r.x ⊑ z and ∃r.y ⊑ z); past 64 alternatives, none (the structural form stays) *)
exception Many

let rec alternatives (c : El_ast.cls) : El_ast.cls list =
  match c with
  | Or l -> List.concat_map alternatives l
  | One (_ :: _ :: _ as l) -> List.map (fun a -> El_ast.One [ a ]) l
  | And l ->
    List.fold_right
      (fun x acc ->
        let xs = alternatives x in
        if List.length xs * List.length acc > 64 then raise Many;
        List.concat_map (fun a -> List.map (fun rest -> El_ast.And (a :: (match rest with El_ast.And r -> r | r -> [ r ]))) acc) xs)
      l [ El_ast.And [] ]
  | Some_ (p, x) -> List.map (fun a -> El_ast.Some_ (p, a)) (alternatives x)
  | c -> [ c ]

let rec has_union (c : El_ast.cls) =
  match c with
  | Or _ | One (_ :: _ :: _) -> true
  | And l -> List.exists has_union l
  | Some_ (_, x) -> has_union x
  | _ -> false

(* the parts of a right side: a conjunction splits *)
let rec parts (c : El_ast.cls) : El_ast.cls list =
  match c with
  | And l -> List.concat_map parts l
  | Thing -> []
  | c -> [ c ]

(* x ⊑ y: told, its left side split on its unions (and kept whole beside, for the structural reading) *)
let sub b (x : El_ast.cls) (y : El_ast.cls) =
  let rights = List.map (intern b pos) (parts y) in
  let lefts =
    if not (has_union x) then [ x ]
    else x :: (try alternatives x with Many -> [])
  in
  List.iter
    (fun l ->
      let lc = intern b neg l in
      List.iter (fun rc -> b.told_l <- (lc, rc, b.cur) :: b.told_l) rights)
    lefts

let add_axiom b ({ ax; src } : El_ast.item) =
  b.rep.axioms <- b.rep.axioms + 1;
  b.cur <- src;
  let pairs l f = List.iteri (fun i x -> List.iteri (fun j y -> if i < j then f x y) l) l in
  let kept = ref true in
  (match ax with
   | Sub (x, y) -> sub b x y
   | Equiv l -> pairs l (fun x y -> sub b x y; sub b y x)
   | Disjoint l -> pairs l (fun x y -> sub b (El_ast.And [ x; y ]) Nothing)
   | Disjoint_union (c, l) ->
     (* c ≡ ⊔l: its ⊔l ⊑ c part is EL (each member below c), c ⊑ ⊔l structural *)
     sub b (Named c) (Or l);
     List.iter (fun x -> sub b x (Named c)) l;
     pairs l (fun x y -> sub b (El_ast.And [ x; y ]) Nothing)
   | Role_sub (r, s) -> b.rsub <- (role b r, role b s, src) :: b.rsub
   | Role_equiv l -> pairs l (fun r s -> b.rsub <- (role b r, role b s, src) :: (role b s, role b r, src) :: b.rsub)
   | Chain ([], _) -> kept := false; note b "an empty property chain"
   | Chain ([ r ], s) -> b.rsub <- (role b r, role b s, src) :: b.rsub
   | Chain (r1 :: rest, s) ->
     (* r1 ∘ r2 ⊑ f1, f1 ∘ r3 ⊑ f2, ..., f ∘ rn ⊑ s *)
     let rec go acc = function
       | [ last ] -> b.chains <- (acc, role b last, role b s, src) :: b.chains
       | x :: rest -> let f = fresh_role b in b.chains <- (acc, role b x, f, src) :: b.chains; go f rest
       | [] -> ()
     in
     go (role b r1) rest
   | Transitive r -> let r = role b r in b.chains <- (r, r, r, src) :: b.chains
   | Reflexive r -> b.reflx <- (role b r, src) :: b.reflx
   | Domain (r, c) -> sub b (Some_ (r, Thing)) c
   | Range (r, c) -> List.iter (fun c -> let rc = intern b pos c in b.ranges <- (role b r, rc, src) :: b.ranges) (parts c)
   | Inst (a, c) -> sub b (One [ a ]) c
   | Rel (a, r, c) ->
     let x = concept b k_nominal a 0 and y = concept b k_nominal c 0 in
     mark b x neg; mark b y pos;
     let e = concept b k_edge (role b r) y in
     mark b e pos;
     if not (Hashtbl.mem b.edge_set e) then (Hashtbl.replace b.edge_set e (); b.edges <- e :: b.edges);
     b.told_l <- (x, e, src) :: b.told_l
   | Same l -> List.iter (fun x -> mark b (concept b k_nominal x 0) (pos lor neg)) l
   | Different l -> pairs l (fun x y -> sub b (El_ast.And [ One [ x ]; One [ y ] ]) Nothing)
   | Unsupported s -> kept := false; note b s);
  if !kept then b.rep.kept <- b.rep.kept + 1

let set_bit (bs : Bytes.t) i = Bytes.unsafe_set bs (i lsr 3) (Char.unsafe_chr (Char.code (Bytes.unsafe_get bs (i lsr 3)) lor (1 lsl (i land 7))))

let build (o : El_ast.t) : t =
  let b =
    { kind_d = dyn (); a1_d = dyn (); a2_d = dyn (); pol_d = dyn (); memo = Hashtbl.create 4096; atoms = Hashtbl.create 16;
      roles = Hashtbl.create 64; rname = dyn (); told_l = []; rsub = []; chains = []; trans = []; reflx = []; ranges = [];
      edges = []; somes = []; b_named = Hashtbl.create 4096; b_nominal = Hashtbl.create 64;
      rep = { axioms = 0; kept = 0; skipped = []; approximated = 0; nominals = false; union_parts = 0 }; cur = -1;
      negated = Hashtbl.create 16; edge_set = Hashtbl.create 64; same_rep = Hashtbl.create 16 }
  in
  (* the classes of SameIndividual, by union-find, the smallest name the representative *)
  let up = Hashtbl.create 16 in
  let rec find a = match Hashtbl.find_opt up a with Some p when p <> a -> let r = find p in Hashtbl.replace up a r; r | _ -> a in
  Array.iter
    (fun ({ ax; _ } : El_ast.item) ->
      match ax with
      | Same (a :: rest) -> List.iter (fun x -> let ra = find a and rx = find x in if ra <> rx then Hashtbl.replace up (max ra rx) (min ra rx)) rest
      | _ -> ())
    o.items;
  Hashtbl.iter (fun a _ -> Hashtbl.replace b.same_rep a (find a)) (Hashtbl.copy up);
  let top = concept b k_top 0 0 and bottom = concept b k_bottom 0 0 in
  Array.iter (fun c -> ignore (concept b k_named c 0)) o.classes;
  Array.iter (fun a -> let c = concept b k_nominal a 0 in mark b c (pos lor neg)) o.individuals;
  Array.iter (add_axiom b) o.items;
  (* the properties: sup* by a walk from each, the bit matrix, chains through super-properties *)
  let top_role = match Hashtbl.find_opt b.roles El_ast.top_property with Some r -> r | None -> -1 in
  if top_role >= 0 then b.reflx <- (top_role, -1) :: b.reflx;
  let nr = b.rname.n in
  let closure () =
    let up = Array.make nr [] in
    List.iter (fun (r, s, _) -> if r <> s then up.(r) <- s :: up.(r)) b.rsub;
    Array.init nr (fun r ->
        let seen = Hashtbl.create 8 in
        let rec go x = if not (Hashtbl.mem seen x) then (Hashtbl.replace seen x (); List.iter go up.(x)) in
        go r;
        let a = Array.of_seq (Hashtbl.to_seq_keys seen) in
        Array.sort compare a; a)
  in
  (* a chain s1 ∘ s2 ⊑ s whose s2 is reflexive (a reflexive property is below it) holds s1 ⊑ s (s1 = s1 ∘ id), and
     whose s1 is reflexive holds s2 ⊑ s: told, so that a context's own reflexive link composes with nothing (each
     composition with it gives a link a super-property gives already) *)
  let rec fix sups =
    let refl = Bytes.make nr '\000' in
    List.iter (fun (r, _) -> Array.iter (fun s -> Bytes.set refl s '\001') sups.(r)) b.reflx;
    let added = ref false in
    let leq x y = Array.mem y sups.(x) in
    List.iter
      (fun (s1, s2, s, src) ->
        if Bytes.get refl s2 <> '\000' && not (leq s1 s) then (b.rsub <- (s1, s, src) :: b.rsub; added := true);
        if Bytes.get refl s1 <> '\000' && not (leq s2 s) then (b.rsub <- (s2, s, src) :: b.rsub; added := true))
      b.chains;
    if !added then fix (closure ()) else sups, refl
  in
  let sups, reflexive = fix (closure ()) in
  let le = Bytes.make (((nr * nr) + 7) / 8) '\000' in
  Array.iteri (fun r ss -> Array.iter (fun s -> set_bit le ((r * nr) + s)) ss) sups;
  let subs = Array.make nr [] in
  Array.iteri (fun r ss -> Array.iter (fun s -> subs.(s) <- r :: subs.(s)) ss) sups;
  let comp = Hashtbl.create 64 and comp_src = Hashtbl.create 64 in
  let first = Bytes.make nr '\000' and second = Bytes.make nr '\000' in
  List.iter
    (fun (s1, s2, s, src) ->
      List.iter
        (fun r1 ->
          Bytes.set first r1 '\001';
          List.iter
            (fun r2 ->
              Bytes.set second r2 '\001';
              let k = (r1 * nr) + r2 in
              (* an entry s * 2 + 1 when a chain other than a transitivity gives s (it composes with every link),
                 s * 2 when only a transitivity does (with base links only: El_sat) *)
              let general = if s1 = s2 && s2 = s then 0 else 1 in
              let cur = Option.value (Hashtbl.find_opt comp k) ~default:[||] in
              match Array.find_index (fun e -> e lsr 1 = s) cur with
              | Some i -> if general = 1 then cur.(i) <- (s lsl 1) lor 1
              | None ->
                Hashtbl.replace comp k (Array.append cur [| (s lsl 1) lor general |]);
                Hashtbl.replace comp_src k (Array.append (Option.value (Hashtbl.find_opt comp_src k) ~default:[||]) [| src |]))
            subs.(s2))
        subs.(s1))
    (List.rev b.chains);
  let role_sub_src = Hashtbl.create 64 in
  List.iter (fun (r, s, src) -> if not (Hashtbl.mem role_sub_src ((r * nr) + s)) then Hashtbl.replace role_sub_src ((r * nr) + s) src) (List.rev b.rsub);
  (* ranges: ran*(r) over sup*(r), with their srcs *)
  let ran = Array.make nr [] in
  List.iter (fun (r, c, src) -> ran.(r) <- (c, src) :: ran.(r)) (List.rev b.ranges);
  let ran_star = Array.init nr (fun r -> List.sort_uniq compare (List.concat_map (fun s -> ran.(s)) (Array.to_list sups.(r)))) in
  (* the fillers of positive existentials: x itself, or Filler (r, x) when r has ranges *)
  let somes = List.rev b.somes in
  let fill_of = Hashtbl.create 1024 in
  List.iter
    (fun c ->
      let r = b.a1_d.a.(c) and x = b.a2_d.a.(c) in
      let root =
        match ran_star.(r) with
        | [] -> x
        | _ -> let f = concept b k_filler r x in mark b f pos; f
      in
      Hashtbl.replace fill_of c root)
    somes;
  let n = b.kind_d.n in
  let kind = Array.sub b.kind_d.a 0 n and a1 = Array.sub b.a1_d.a 0 n and a2 = Array.sub b.a2_d.a 0 n in
  let pol = Array.sub b.pol_d.a 0 n in
  let posb = Bytes.make n '\000' and negb = Bytes.make n '\000' in
  Array.iteri (fun c p -> if p land pos <> 0 then Bytes.set posb c '\001'; if p land neg <> 0 then Bytes.set negb c '\001') pol;
  let filler = Array.make n (-1) in
  Hashtbl.iter (fun c root -> filler.(c) <- root) fill_of;
  let fill_ran = Array.make n [||] and fill_src = Array.make n [||] in
  Array.iteri
    (fun c k ->
      if k = k_filler then begin
        let l = ran_star.(a1.(c)) in
        fill_ran.(c) <- Array.of_list (List.map fst l);
        fill_src.(c) <- Array.of_list (List.map snd l)
      end)
    kind;
  let edge_ran = Array.make n [||] and edge_ran_src = Array.make n [||] in
  List.iter
    (fun e ->
      let l = ran_star.(a1.(e)) in
      edge_ran.(e) <- Array.of_list (List.map fst l);
      edge_ran_src.(e) <- Array.of_list (List.map snd l))
    b.edges;
  (* reflexive properties: every element is its own r-successor, so it is in ran*(r): ⊤ ⊑ ran*(r); the universal
     property is reflexive; a property below owl:bottomObjectProperty is empty: ∃r.x, Self r and an assertion of r
     are unsatisfiable, a reflexive one makes ⊤ unsatisfiable *)
  List.iter (fun (r, src) -> List.iter (fun (c, _) -> b.told_l <- (top, c, src) :: b.told_l) ran_star.(r)) b.reflx;
  (match Hashtbl.find_opt b.roles El_ast.bottom_property with
   | None -> ()
   | Some bot ->
     let empty r = Array.mem bot sups.(r) in
     for c = 0 to b.kind_d.n - 1 do
       let k = b.kind_d.a.(c) in
       if (k = k_some || k = k_self || k = k_edge) && empty b.a1_d.a.(c) then b.told_l <- (c, bottom, -1) :: b.told_l
     done;
     List.iter (fun (r, src) -> if empty r then b.told_l <- (top, bottom, src) :: b.told_l) b.reflx);
  (* told, by the left side *)
  let told_rows = Array.make n [] in
  List.iter (fun (x, y, src) -> if x <> y then told_rows.(x) <- (y, src) :: told_rows.(x)) (List.rev b.told_l);
  let conj_rows = Array.make n [] and some_rows = Array.make n [] and self_neg = ref [] in
  for c = 0 to n - 1 do
    if Bytes.get negb c <> '\000' then begin
      if kind.(c) = k_conj then begin
        conj_rows.(a1.(c)) <- (a2.(c), c) :: conj_rows.(a1.(c));
        conj_rows.(a2.(c)) <- (a1.(c), c) :: conj_rows.(a2.(c))
      end
      else if kind.(c) = k_some then some_rows.(a2.(c)) <- (a1.(c), c) :: some_rows.(a2.(c))
      else if kind.(c) = k_self then self_neg := (a1.(c), c) :: !self_neg
    end
  done;
  let told = csr_of told_rows ~width:2 in
  let top_used = Bytes.get negb top <> '\000' || told.off.(top + 1) > told.off.(top) in
  let refl = Array.of_list (List.map fst (List.rev b.reflx)) and refl_src = Array.of_list (List.map snd (List.rev b.reflx)) in
  let classes = Array.map (fun c -> Hashtbl.find b.b_named c) o.classes in
  Hashtbl.iter (fun a r -> match Hashtbl.find_opt b.b_nominal r with Some c -> Hashtbl.replace b.b_nominal a c | None -> ()) b.same_rep;
  let individuals = Array.map (fun a -> Hashtbl.find b.b_nominal a) o.individuals in
  ignore b.trans;
  { n; kind; a1; a2; pos = posb; neg = negb; told; conj_by = csr_of conj_rows ~width:2; some_by = csr_of some_rows ~width:2;
    self_neg = Array.of_list !self_neg; filler; fill_src; fill_ran; ran = Array.map (fun l -> Array.of_list (List.map fst l)) ran_star; edge_ran; edge_ran_src; top; bottom; top_used; nr; top_role; reflexive;
    subs_of = Array.init nr (fun r -> Array.of_list (List.filter (fun x -> x <> r) subs.(r)));
    role_name = Array.sub b.rname.a 0 nr; le; sups; comp; comp_src; first; second; refl; refl_src; role_sub_src;
    named = b.b_named; nominal = b.b_nominal; memo = b.memo; atoms = b.atoms; roles = b.roles; classes; individuals; report = b.rep }

(* the concept of an expression, if the index holds it (no new concept is made) *)
let rec lookup (t : t) (c : El_ast.cls) =
  let find k x y = Hashtbl.find_opt t.memo (k, x, y) in
  let ( let* ) = Option.bind in
  match c with
  | Named x -> find k_named x 0
  | Thing -> Some t.top
  | Nothing -> Some t.bottom
  | And [] -> Some t.top
  | And [ x ] -> lookup t x
  | And l ->
    let rec all acc = function [] -> Some acc | x :: r -> let* c = lookup t x in all (c :: acc) r in
    let* ms = all [] l in
    let ms = List.sort_uniq compare ms in
    let rec fold = function [] -> Some t.top | [ x ] -> Some x | x :: rest -> let* y = fold rest in find k_conj x y in
    fold ms
  | Some_ (p, x) -> let* r = Hashtbl.find_opt t.roles p in let* f = lookup t x in find k_some r f
  | Value (p, a) -> let* r = Hashtbl.find_opt t.roles p in let* f = find k_nominal a 0 in find k_some r f
  | One [ a ] -> find k_nominal a 0
  | Self p -> let* r = Hashtbl.find_opt t.roles p in find k_self r 0
  | Other key -> let* i = Hashtbl.find_opt t.atoms key in find k_atom i 0
  | One _ | Or _ | Not _ | Data _ -> let* i = Hashtbl.find_opt t.atoms (El_ast.text c) in find k_atom i 0
