(* From a query's syntax to SPARQL's algebra (SPARQL 1.1 Query Language, section 18.2): group graph patterns (18.2.2),
   property paths (18.2.2.4), aggregates and the solution modifiers (18.2.4, 18.2.5). The checks the grammar's notes
   ask (19.8, notes 12 and 13; 18.2.4.1) are made here: a variable a BIND or a SELECT expression binds may not be in
   scope already, a grouped query projects only its keys and aggregates, an aggregate is no argument of another nor
   of a WHERE. A subquery's variables that it does not project are its own: renamed apart ("name#k"). *)

open Sparql_ast

exception Bad of string

let bad fmt = Printf.ksprintf (fun s -> raise (Bad s)) fmt

type st = { mutable n : int }

let fresh st prefix = st.n <- st.n + 1; prefix ^ string_of_int st.n

(* ---- renaming ---- *)

let rec map_expr f = function
  | Evar v -> Evar (f v)
  | Econst _ as e -> e
  | Eor (a, b) -> Eor (map_expr f a, map_expr f b)
  | Eand (a, b) -> Eand (map_expr f a, map_expr f b)
  | Ecmp (o, a, b) -> Ecmp (o, map_expr f a, map_expr f b)
  | Ein (a, l, n) -> Ein (map_expr f a, List.map (map_expr f) l, n)
  | Earith (o, a, b) -> Earith (o, map_expr f a, map_expr f b)
  | Eneg a -> Eneg (map_expr f a)
  | Eplus a -> Eplus (map_expr f a)
  | Enot a -> Enot (map_expr f a)
  | Ecall (n, l) -> Ecall (n, List.map (map_expr f) l)
  | Efunc (n, l) -> Efunc (n, List.map (map_expr f) l)
  | Eexists _ as e -> e
  | Eagg (g, d, a, s) -> Eagg (g, d, Option.map (map_expr f) a, s)
  | Xexists (b, a) -> Xexists (b, map_alg f a)

and map_node f = function Var v -> Var (f v) | n -> n

and map_triple f t = { s = map_node f t.s; p = map_node f t.p; o = map_node f t.o }

and map_alg f = function
  | Bgp ts -> Bgp (List.map (map_triple f) ts)
  | Path (s, p, o) -> Path (map_node f s, p, map_node f o)
  | Join (a, b) -> Join (map_alg f a, map_alg f b)
  | Leftjoin (a, b, e) -> Leftjoin (map_alg f a, map_alg f b, Option.map (map_expr f) e)
  | Afilter (es, a) -> Afilter (List.map (map_expr f) es, map_alg f a)
  | Aunion (a, b) -> Aunion (map_alg f a, map_alg f b)
  | Agraph (g, a) -> Agraph (map_node f g, map_alg f a)
  | Extend (a, v, e) -> Extend (map_alg f a, f v, map_expr f e)
  | Aminus (a, b) -> Aminus (map_alg f a, map_alg f b)
  | Table (vs, rows) -> Table (List.map f vs, rows)
  | Aservice (g, a, s, text) -> Aservice (map_node f g, map_alg f a, s, text)
  | Agroup (keys, aggs, a) -> Agroup (List.map (fun (e, v) -> map_expr f e, Option.map f v) keys, List.map (fun (v, e) -> f v, map_expr f e) aggs, map_alg f a)
  | Project (a, vs) -> Project (map_alg f a, List.map f vs)
  | Distinct a -> Distinct (map_alg f a)
  | Reduced a -> Reduced (map_alg f a)
  | Orderby (a, l) -> Orderby (map_alg f a, List.map (fun (d, e) -> d, map_expr f e) l)
  | Slice (a, o, l) -> Slice (map_alg f a, o, l)

(* ---- expressions ---- *)

let rec has_agg = function
  | Eagg _ -> true
  | Evar _ | Econst _ | Eexists _ | Xexists _ -> false
  | Eor (a, b) | Eand (a, b) | Ecmp (_, a, b) | Earith (_, a, b) -> has_agg a || has_agg b
  | Ein (a, l, _) -> has_agg a || List.exists has_agg l
  | Eneg a | Eplus a | Enot a -> has_agg a
  | Ecall (_, l) | Efunc (_, l) -> List.exists has_agg l

(* the variables an expression reads outside its aggregates *)
let rec free_vars acc = function
  | Evar v -> v :: acc
  | Econst _ | Eagg _ | Eexists _ | Xexists _ -> acc
  | Eor (a, b) | Eand (a, b) | Ecmp (_, a, b) | Earith (_, a, b) -> free_vars (free_vars acc a) b
  | Ein (a, l, _) -> List.fold_left free_vars (free_vars acc a) l
  | Eneg a | Eplus a | Enot a -> free_vars acc a
  | Ecall (_, l) | Efunc (_, l) -> List.fold_left free_vars acc l

(* ---- property paths ---- *)

let rec invert = function
  | Link _ as p -> Inv p
  | Inv p -> p
  | Seq (a, b) -> Seq (invert b, invert a)
  | Alt (a, b) -> Alt (invert a, invert b)
  | Star p -> Star (invert p)
  | Plus p -> Plus (invert p)
  | Opt p -> Opt (invert p)
  | Neg l -> Neg (List.map (fun (i, p) -> not i, p) l)

(* a path triple: simple triples (to the BGP) and path nodes *)
let rec path_triples st s p o (simple : triple list ref) (paths : alg list ref) =
  match p with
  | Link i -> simple := { s; p = Const (Sparql_term.Iri i); o } :: !simple
  | Inv (Link i) -> simple := { s = o; p = Const (Sparql_term.Iri i); o = s } :: !simple
  | Inv q -> path_triples st s (invert q) o simple paths
  | Seq (a, b) ->
    let v = Var (fresh st "_:p") in
    path_triples st s a v simple paths;
    path_triples st v b o simple paths
  | Alt _ | Star _ | Plus _ | Opt _ | Neg _ -> paths := Path (s, p, o) :: !paths

(* ---- group graph patterns ---- *)

let join a b = match a, b with Bgp [], x | x, Bgp [] -> x | _ -> Join (a, b)

let rec expr st = function
  | Eexists (b, g) -> Xexists (b, group st g)
  | Eagg (f, d, a, s) -> Eagg (f, d, Option.map (no_agg st) a, s)
  | Evar _ | Econst _ | Xexists _ as e -> e
  | Eor (a, b) -> Eor (expr st a, expr st b)
  | Eand (a, b) -> Eand (expr st a, expr st b)
  | Ecmp (o, a, b) -> Ecmp (o, expr st a, expr st b)
  | Ein (a, l, n) -> Ein (expr st a, List.map (expr st) l, n)
  | Earith (o, a, b) -> Earith (o, expr st a, expr st b)
  | Eneg a -> Eneg (expr st a)
  | Eplus a -> Eplus (expr st a)
  | Enot a -> Enot (expr st a)
  | Ecall (n, l) -> Ecall (n, List.map (expr st) l)
  | Efunc (n, l) -> Efunc (n, List.map (expr st) l)

(* an aggregate's argument: no aggregate in it *)
and no_agg st e = if has_agg e then bad "an aggregate inside an aggregate" else expr st e

and where_expr st e = if has_agg e then bad "an aggregate outside SELECT, HAVING and ORDER BY" else expr st e

and triples st (tps : tp list) =
  let simple = ref [] and paths = ref [] in
  List.iter (function Tp t -> simple := t :: !simple | Tpath (s, p, o) -> path_triples st s p o simple paths) tps;
  List.fold_left (fun a p -> join a p) (Bgp (List.rev !simple)) (List.rev !paths)

and group st (g : group) : alg = match group_parts st g with a, [] -> a | a, fs -> Afilter (fs, a)

(* a group's pattern and its own FILTERs (in order) *)
and group_parts st (g : group) : alg * expr list =
  let filters = ref [] in
  let acc = ref (Bgp []) in
  List.iter
    (fun el ->
      match el with
      | Triples tps -> (
        let a = triples st tps in
        (* adjacent triples blocks are one BGP *)
        match !acc, a with
        | Bgp x, Bgp y -> acc := Bgp (x @ y)
        | Join (l, Bgp x), Bgp y -> acc := Join (l, Bgp (x @ y))
        | _ -> acc := join !acc a)
      | Filter e -> filters := where_expr st e :: !filters
      | Optional g -> (
        (* the OPTIONAL group's own FILTERs are the left join's condition; a nested group's stay inside it *)
        match group_parts st g with
        | a, [] -> acc := Leftjoin (!acc, a, None)
        | a, f -> acc := Leftjoin (!acc, a, Some (List.fold_left (fun x y -> Eand (x, y)) (List.hd f) (List.tl f))))
      | Minus g -> acc := Aminus (!acc, group st g)
      | Bind (e, v) ->
        if List.mem v (in_scope !acc) then bad "BIND's variable ?%s is in scope already" v;
        acc := Extend (!acc, v, where_expr st e)
      | Group g -> acc := join !acc (group st g)
      | Union gs -> acc := join !acc (List.fold_left (fun a g -> Aunion (a, group st g)) (group st (List.hd gs)) (List.tl gs))
      | Graph (n, g) -> acc := join !acc (Agraph (n, group st g))
      | Service (silent, n, g, text) -> acc := join !acc (Aservice (n, group st g, silent, text))
      | Values (vs, rows) -> acc := join !acc (Table (vs, rows))
      | Subselect q -> acc := join !acc (subquery st q))
    g;
  !acc, List.rev !filters

(* ---- a query ---- *)

and modifiers st (q : query) (p : alg) ~(select : (string * expr option) list option) =
  (* aggregates: each one a variable of its own *)
  let aggs = ref [] in
  let rec lift e =
    match e with
    | Eagg _ ->
      let v = fresh st ".agg" in
      aggs := (v, expr st e) :: !aggs;
      Evar v
    | Evar _ | Econst _ | Eexists _ | Xexists _ -> e
    | Eor (a, b) -> Eor (lift a, lift b)
    | Eand (a, b) -> Eand (lift a, lift b)
    | Ecmp (o, a, b) -> Ecmp (o, lift a, lift b)
    | Ein (a, l, n) -> Ein (lift a, List.map lift l, n)
    | Earith (o, a, b) -> Earith (o, lift a, lift b)
    | Eneg a -> Eneg (lift a)
    | Eplus a -> Eplus (lift a)
    | Enot a -> Enot (lift a)
    | Ecall (n, l) -> Ecall (n, List.map lift l)
    | Efunc (n, l) -> Efunc (n, List.map lift l)
  in
  let select = Option.map (List.map (fun (v, e) -> v, Option.map lift e)) select in
  let having = List.map lift q.having in
  let order = List.map (fun (d, e) -> d, lift e) q.order_by in
  let grouped = q.group_by <> [] || !aggs <> [] in
  let keys = List.map (fun (e, v) -> where_expr st e, v) q.group_by in
  let key_vars = List.filter_map (fun (e, v) -> match v, e with Some v, _ -> Some v | None, Evar v -> Some v | _ -> None) keys in
  (* a trailing VALUES is joined after the groups: its variables are in scope too *)
  let key_vars = key_vars @ match q.values with Some (vs, _) -> vs | None -> [] in
  let p =
    if grouped then begin
      (match select with None when q.form <> Ask && (match q.form with Select _ -> true | _ -> false) -> bad "SELECT * with GROUP BY or an aggregate" | _ -> ());
      List.iter (fun (_, v) -> match v with Some v when List.mem v (in_scope p) -> bad "GROUP BY's ?%s is in scope already" v | _ -> ()) keys;
      Agroup (keys, List.rev !aggs, p)
    end
    else p
  in
  let p = match having with [] -> p | hs -> Afilter (List.map (expr st) hs, p) in
  let p = match q.values with Some (vs, rows) -> join p (Table (vs, rows)) | None -> p in
  (* SELECT's expressions, left to right *)
  let p, proj =
    match select with
    | None -> p, None
    | Some l ->
      let p = ref p and seen = ref [] in
      List.iter
        (fun (v, e) ->
          (match e with
           | Some e ->
             if List.mem v (in_scope !p) || List.mem v !seen then bad "SELECT's ?%s is in scope already" v;
             if grouped then
               List.iter (fun x -> if not (List.mem x key_vars || List.mem x !seen || (String.length x > 4 && String.sub x 0 4 = ".agg")) then bad "?%s is neither grouped nor aggregated" x) (free_vars [] e);
             p := Extend (!p, v, expr st e)
           | None ->
             if grouped && not (List.mem v key_vars || List.mem v !seen) then bad "?%s is projected but not grouped" v;
             if List.mem v !seen then bad "?%s is projected twice" v);
          seen := v :: !seen)
        l;
      !p, Some (List.map fst l)
  in
  let p = match order with [] -> p | l -> Orderby (p, List.map (fun (d, e) -> d, expr st e) l) in
  p, proj

and visible v = not (String.length v > 2 && String.sub v 0 2 = "_:") && not (String.contains v '#') && not (String.length v > 0 && v.[0] = '.')

and select_alg st (q : query) : alg * string list =
  let modifier, sel = match q.form with Select { modifier; proj } -> modifier, proj | _ -> `None, Star in
  let p = group st q.where in
  let select = match sel with Star -> None | Vars l -> Some l in
  let p, proj = modifiers st q p ~select in
  let vars = match proj with Some l -> l | None -> List.filter visible (in_scope p) in
  let p = Project (p, vars) in
  let p = match modifier with `Distinct -> Distinct p | `Reduced -> Reduced p | `None -> p in
  let p = if q.offset > 0 || q.limit <> None then Slice (p, q.offset, q.limit) else p in
  p, vars

and subquery st (q : query) =
  let p, vars = select_alg st q in
  let k = fresh st "" in
  map_alg (fun v -> if List.mem v vars then v else v ^ "#" ^ k) p

(* a query: its algebra, and the variables it gives (SELECT's columns; for the other forms, every variable in scope) *)
let query (q : query) : alg * string list =
  let st = { n = 0 } in
  match q.form with
  | Select _ -> select_alg st q
  | Construct _ | Describe _ | Ask ->
    let p = group st q.where in
    let p, _ = modifiers st q p ~select:None in
    let vars = in_scope p in
    let p = if q.offset > 0 || q.limit <> None then Slice (p, q.offset, q.limit) else p in
    p, vars

(* a pattern of Update's WHERE *)
let pattern (g : Sparql_ast.group) = group { n = 1000 } g
