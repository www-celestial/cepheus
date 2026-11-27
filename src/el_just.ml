(* Justifications: a minimal set of axioms that entails a conclusion (Schlobach and Cornet 2003 named them; Kalyanpur
   et al. 2007 gave the black-box method used here). In two steps:
   - the reachability-based module of the conclusion's left side (Baader and Suntisrivaraporn 2008, for EL+): from
     its signature, every axiom whose left side's signature is reached adds its right side's; every justification
     lies inside it, and it is small (tens of axioms for one subsumption of a large medical ontology);
   - deletion inside the module, by halves (an axiom set's entailment checked by a saturation of that set alone):
     a block that can go goes whole, one that cannot is split, so a justification of k axioms in a module of m
     costs about k log (m / k) saturations of at most m axioms.
   The result is minimal: removing any one of its axioms loses the conclusion (each was tried alone). *)

type goal =
  | Sub of int * int  (* the class a ⊑ the class b (b = -1: ⊥, a unsatisfiable) *)
  | Type of int * int  (* the individual x is in the class c *)
  | Inconsistent

(* the signature of an expression: classes (as 2i), individuals (2i + 1), properties (by their own table) *)
type sym = C of int | I of int | P of int

let rec sig_cls acc (c : El_ast.cls) =
  match c with
  | Named x -> C x :: acc
  | Thing | Nothing | Data _ -> acc
  | And l | Or l -> List.fold_left sig_cls acc l
  | Some_ (p, x) -> sig_cls (P p :: acc) x
  | Value (p, a) -> P p :: I a :: acc
  | One l -> List.map (fun a -> I a) l @ acc
  | Self p -> P p :: acc
  | Not x -> sig_cls acc x
  | Other _ -> acc

(* the axiom as (left side's signature, right side's signature) parts: it is reached when one part's left is *)
let parts (ax : El_ast.axiom) : (sym list * sym list) list =
  match ax with
  | Sub (a, b) -> [ sig_cls [] a, sig_cls [] b ]
  | Equiv l | Disjoint l ->
    let all = List.fold_left sig_cls [] l in
    List.map (fun c -> sig_cls [] c, all) l
  | Disjoint_union (c, l) -> (([ C c ], List.fold_left sig_cls [] l)) :: List.map (fun x -> sig_cls [] x, C c :: List.fold_left sig_cls [] l) l
  | Role_sub (r, s) -> [ [ P r ], [ P s ] ]
  | Role_equiv l -> List.map (fun r -> [ P r ], List.map (fun s -> P s) l) l
  | Chain (rs, s) -> [ List.map (fun r -> P r) rs, [ P s ] ]
  | Transitive r -> [ [ P r ], [] ]
  | Reflexive r -> [ [], [ P r ] ]
  | Domain (r, c) -> [ [ P r ], sig_cls [] c ]
  | Range (r, c) -> [ [ P r ], sig_cls [] c ]
  | Inst (a, c) -> [ [ I a ], sig_cls [] c ]
  | Rel (a, r, b) -> [ [ I a ], [ P r; I b ] ]
  | Same l -> List.map (fun a -> [ I a ], List.map (fun b -> I b) l) l
  | Different l -> [ List.map (fun a -> I a) l, [] ]
  | Unsupported _ -> []

let module_of (items : El_ast.item array) (start : sym list) =
  let reached = Hashtbl.create 256 in
  (* the axioms waiting for each symbol of a part's left side: a part fires when its last left symbol is reached *)
  let waiting = Hashtbl.create 1024 in
  let need = Hashtbl.create 1024 in
  let inm = Array.make (Array.length items) false in
  let queue = Queue.create () in
  let reach s = if not (Hashtbl.mem reached s) then (Hashtbl.replace reached s (); Queue.add s queue) in
  let fire i rhs = inm.(i) <- true; List.iter reach rhs in
  Array.iteri
    (fun i (it : El_ast.item) ->
      List.iteri
        (fun j (lhs, rhs) ->
          let lhs = List.sort_uniq compare lhs in
          match lhs with
          | [] -> fire i rhs
          | l ->
            Hashtbl.replace need (i, j) (List.length l, rhs);
            List.iter (fun s -> Hashtbl.add waiting s (i, j)) l)
        (parts it.ax))
    items;
  List.iter reach start;
  while not (Queue.is_empty queue) do
    let s = Queue.pop queue in
    List.iter
      (fun (i, j) ->
        match Hashtbl.find_opt need (i, j) with
        | Some (k, rhs) -> if k = 1 then (Hashtbl.remove need (i, j); fire i rhs) else Hashtbl.replace need (i, j) (k - 1, rhs)
        | None -> ())
      (Hashtbl.find_all waiting s)
  done;
  let l = ref [] in
  Array.iteri (fun i b -> if b then l := items.(i) :: !l) inm;
  Array.of_list (List.rev !l)

let entails (items : El_ast.item array) goal =
  let o = El_ast.make items in
  let ix = El_index.build o in
  let s = El_sat.saturate ~threads:1 ix in
  match goal with
  | Inconsistent -> El_sat.inconsistent s
  | Sub (a, b) -> (
    match Hashtbl.find_opt ix.named a with
    | None -> false
    | Some ca -> El_sat.unsat s ca || (b >= 0 && match Hashtbl.find_opt ix.named b with Some cb -> El_sat.mem s ca cb | None -> false))
  | Type (x, c) -> (
    El_sat.inconsistent s
    ||
    match Hashtbl.find_opt ix.nominal x with
    | None -> false
    | Some cx -> El_sat.unsat s cx || (match Hashtbl.find_opt ix.named c with Some cc -> El_sat.mem s cx cc | None -> false))

(* the srcs of a minimal set of items that entails the goal, or None when the items do not *)
let minimal (items : El_ast.item array) goal =
  let start = match goal with Sub (a, _) -> [ C a ] | Type (x, _) -> [ I x ] | Inconsistent -> [] in
  let m =
    match goal with
    | Inconsistent ->
      (* from every individual, and the axioms whose left side is ⊤ *)
      let inds = List.concat_map (fun (it : El_ast.item) -> match it.ax with Inst (a, _) | Rel (a, _, _) -> [ I a ] | _ -> []) (Array.to_list items) in
      module_of items (start @ inds)
    | _ -> module_of items start
  in
  let ent l = entails (Array.of_list l) goal in
  (* [keep]: needed so far; [block]: to decide; [pending]: decided after it, present meanwhile. An item kept could not
     go given the others then present, and stays needed as others go (entailment is monotone): the result is minimal *)
  let rec shrink keep block pending =
    match block with
    | [] -> keep
    | [ x ] -> if ent (keep @ pending) then keep else x :: keep
    | l ->
      let n = List.length l / 2 in
      let a = List.filteri (fun i _ -> i < n) l and b = List.filteri (fun i _ -> i >= n) l in
      let keep = if ent (keep @ b @ pending) then keep else shrink keep a (b @ pending) in
      if ent (keep @ pending) then keep else shrink keep b pending
  in
  if not (ent (Array.to_list m)) then None
  else Some (List.sort_uniq compare (List.map (fun (it : El_ast.item) -> it.src) (shrink [] (Array.to_list m) [])))
