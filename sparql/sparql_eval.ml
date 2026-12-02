(* The algebra evaluated (SPARQL 1.1 Query Language, section 18.5) over a Cepheus view: a basic graph pattern is
   Cepheus questions (Sparql_data.bgp), the operators above it work on solution sequences, lists of arrays of terms
   (bag semantics: duplicates until DISTINCT). A join whose right side is a basic graph pattern or a path, and whose
   left side is small, asks the right side once for each left solution with its values in place (a bind join), so
   that "the products of this producer" is an index lookup, not a scan joined later. EXISTS substitutes the row's
   values in its pattern (18.6). Limits: a deadline (looked at in every loop), a bound on the rows any step holds. *)

open Sparql_ast
module S = Sparql_term
module D = Sparql_data
module F = Sparql_func

type sol = S.t option array

exception Limit of string

type dataset = { default : D.gkey list; named : string list option (* None: every named graph of the store *) }

type limits = { max_rows : int; bind_join : int; max_path_nodes : int }

(* the bounds of a query: the solutions a step may hold (each step's answer is held whole: this bounds a query's
   memory, about 100 bytes a solution), the left side's size under which a join asks the right side row by row, the
   nodes a path's closure may reach from one start *)
let default_limits = { max_rows = 1_000_000; bind_join = 256; max_path_nodes = 1_000_000 }

(* SERVICE: what asks a remote endpoint (Cepheus_sparql's, off unless its IRI is allowed): the pattern's text and
   the variables, the rows back *)
type service = string -> string -> string list -> (string list * S.t option list list, string) result

type env = {
  d : D.t;
  gs : D.gkey list;  (* the active graphs *)
  vars : (string, int) Hashtbl.t;
  nv : int;
  fctx : F.ctx;
  ds : dataset;
  fixed : sol option;  (* EXISTS's row: its variables are constants *)
  limits : limits;
  service : service option;
}

let var_index env v = match Hashtbl.find_opt env.vars v with Some i -> i | None -> -1

let check env n = D.check_time env.d; if n > env.limits.max_rows then raise (Limit (Printf.sprintf "more than %d solutions in one step" env.limits.max_rows))

(* ---- solutions ---- *)

let compatible (a : sol) (b : sol) =
  let ok = ref true and i = ref 0 and n = Array.length a in
  while !ok && !i < n do
    (match a.(!i), b.(!i) with Some x, Some y -> if x <> y then ok := false | _ -> ());
    incr i
  done;
  !ok

let merge (a : sol) (b : sol) = Array.mapi (fun i x -> match x with Some _ -> x | None -> b.(i)) a

(* the variables bound in every solution of a list *)
let always_bound nv (l : sol list) =
  match l with
  | [] -> []
  | _ -> List.filter (fun i -> List.for_all (fun s -> s.(i) <> None) l) (List.init nv Fun.id)

(* a hash join of two lists: the pairs that are compatible, merged, in left order *)
let join_lists env (l : sol list) (r : sol list) (f : sol -> sol -> unit) =
  let keys = List.filter (fun i -> List.mem i (always_bound env.nv r)) (always_bound env.nv l) in
  if keys = [] || List.length l * List.length r < 4096 then List.iter (fun a -> List.iter (fun b -> if compatible a b then f a b) r) l
  else begin
    let h = Hashtbl.create (List.length r) in
    List.iter (fun b -> let k = List.map (fun i -> b.(i)) keys in Hashtbl.replace h k (b :: Option.value (Hashtbl.find_opt h k) ~default:[])) r;
    List.iter (fun a -> match Hashtbl.find_opt h (List.map (fun i -> a.(i)) keys) with Some bs -> List.iter (fun b -> if compatible a b then f a b) (List.rev bs) | None -> ()) l
  end

(* ---- expressions ---- *)

let err = S.error

let dedup l = let h = Hashtbl.create 64 in List.filter (fun k -> if Hashtbl.mem h k then false else (Hashtbl.replace h k (); true)) l

let rec compile env (e : expr) : sol -> S.t =
  match e with
  | Evar v -> (
    let i = var_index env v in
    let fixed = match env.fixed with Some f when i >= 0 -> f.(i) | _ -> None in
    match fixed with
    | Some t -> fun _ -> t
    | None -> if i < 0 then fun _ -> err "?%s is unbound" v else fun s -> (match s.(i) with Some t -> t | None -> err "?%s is unbound" v))
  | Econst t -> let t = D.resolve env.d t in fun _ -> t
  | Eor (a, b) ->
    let a = compile env a and b = compile env b in
    fun s -> (
      match S.ebv (a s) with
      | true -> S.true_
      | false -> S.bool (S.ebv (b s))
      | exception S.Error m -> if (try S.ebv (b s) with S.Error _ -> false) then S.true_ else raise (S.Error m))
  | Eand (a, b) ->
    let a = compile env a and b = compile env b in
    fun s -> (
      match S.ebv (a s) with
      | false -> S.false_
      | true -> S.bool (S.ebv (b s))
      | exception S.Error m -> if (try not (S.ebv (b s)) with S.Error _ -> false) then S.false_ else raise (S.Error m))
  | Ecmp (op, a, b) -> (
    let a = compile env a and b = compile env b in
    match op with
    | `Eq -> fun s -> S.bool (S.equal (a s) (b s))
    | `Ne -> fun s -> S.bool (not (S.equal (a s) (b s)))
    | `Lt -> fun s -> S.bool (S.compare_values (a s) (b s) < 0)
    | `Gt -> fun s -> S.bool (S.compare_values (a s) (b s) > 0)
    | `Le -> fun s -> S.bool (S.compare_values (a s) (b s) <= 0)
    | `Ge -> fun s -> S.bool (S.compare_values (a s) (b s) >= 0))
  | Ein (a, l, neg) ->
    let a = compile env a and l = List.map (compile env) l in
    fun s ->
      let x = a s in
      let found = ref false and error = ref None in
      List.iter (fun e -> if not !found then match S.equal x (e s) with true -> found := true | false -> () | exception S.Error m -> error := Some m) l;
      if !found then S.bool (not neg) else (match !error with Some m -> raise (S.Error m) | None -> S.bool neg)
  | Earith (op, a, b) ->
    let a = compile env a and b = compile env b in
    fun s ->
      let x = a s and y = b s in
      (match S.num x, S.num y with Some p, Some q -> S.of_num (S.arith op p q) | _ -> err "arithmetic on other than numbers")
  | Eneg a ->
    let a = compile env a in
    fun s -> (
      match S.num (a s) with
      | Some (S.I n) -> S.of_num (S.I (S.sub_exact 0 n))
      | Some (S.D d) -> S.of_num (S.D { d with m = -d.m })
      | Some (S.F f) -> S.of_num (S.F (-.f))
      | Some (S.Db f) -> S.of_num (S.Db (-.f))
      | None -> err "minus of other than a number")
  | Eplus a -> let a = compile env a in fun s -> (match S.num (a s) with Some n -> S.of_num n | None -> err "plus of other than a number")
  | Enot a -> let a = compile env a in fun s -> S.bool (not (S.ebv (a s)))
  | Ecall ("BOUND", [ Evar v ]) -> (
    let i = var_index env v in
    let fixed = match env.fixed with Some f when i >= 0 -> f.(i) <> None | _ -> false in
    if fixed then fun _ -> S.true_ else if i < 0 then fun _ -> S.false_ else fun s -> S.bool (s.(i) <> None))
  | Ecall ("IF", [ c; a; b ]) ->
    let c = compile env c and a = compile env a and b = compile env b in
    fun s -> if S.ebv (c s) then a s else b s
  | Ecall ("COALESCE", l) ->
    let l = List.map (compile env) l in
    fun s ->
      let rec go = function [] -> err "COALESCE: no value" | e :: r -> (match e s with t -> t | exception S.Error _ -> go r) in
      go l
  | Ecall (name, args) ->
    let args = List.map (compile env) args in
    fun s -> F.call env.fctx name (List.map (fun a -> a s) args)
  | Efunc (iri, args) ->
    let args = List.map (compile env) args in
    fun s -> F.call_iri env.fctx iri (List.map (fun a -> a s) args)
  | Xexists (b, a) ->
    fun s ->
      let fixed = match env.fixed with Some f -> merge s f | None -> s in
      let rows = eval { env with fixed = Some fixed } env.gs a in
      S.bool (if b then rows <> [] else rows = [])
  | Eexists _ -> err "EXISTS not translated"
  | Eagg _ -> err "an aggregate where none is allowed"

and ebv_of env e = let f = compile env e in fun s -> try S.ebv (f s) with S.Error _ -> false

(* ---- patterns ---- *)

and place env (n : node) : D.place =
  match n with
  | Var v -> (
    let i = var_index env v in
    match env.fixed with
    | Some f when i >= 0 && f.(i) <> None -> D.C (Option.get f.(i))
    | _ -> D.V i)
  | Const t -> D.C (D.resolve env.d t)
  | Blank l -> D.V (var_index env ("_:" ^ l))

and eval env (gs : D.gkey list) (a : alg) : sol list =
  let env = if env.gs == gs then env else { env with gs } in
  D.check_time env.d;
  let r =
    match a with
    | Bgp ts -> D.bgp env.d gs env.nv (List.map (fun (t : triple) -> { D.ps = place env t.s; pp = place env t.p; po = place env t.o }) ts)
    | Path (s, p, o) -> path env gs s p o
    | Join (l, r) -> join env gs l r
    | Leftjoin (l, r, e) -> leftjoin env gs l r e
    | Afilter (es, Bgp ts) when langs_of env es <> [] ->
      (* lang(?x) = "tag" pushed into the basic graph pattern's questions; the filter still applies *)
      let rows = D.bgp ~langs:(langs_of env es) env.d gs env.nv (List.map (fun (t : triple) -> { D.ps = place env t.s; pp = place env t.p; po = place env t.o }) ts) in
      let fs = List.map (ebv_of env) es in
      List.filter (fun s -> List.for_all (fun f -> f s) fs) rows
    | Afilter (es, a) ->
      let rows = eval env gs a in
      let fs = List.map (ebv_of env) es in
      List.filter (fun s -> List.for_all (fun f -> f s) fs) rows
    | Aunion (a, b) -> let x = eval env gs a in let y = eval env gs b in x @ y
    | Agraph (n, a) -> graph env gs n a
    | Extend _ ->
      (* consecutive Extends (SELECT's expressions) in one pass a row: BNODE(str) is one blank node a solution *)
      let rec flat acc = function Extend (a, v, e) -> flat ((v, e) :: acc) a | a -> a, acc in
      let a, exts = flat [] a in
      let rows = eval env gs a in
      let fs = List.map (fun (v, e) -> var_index env v, compile env e) exts in
      List.map
        (fun s ->
          Hashtbl.reset env.fctx.bnodes;
          let s' = Array.copy s in
          List.iter (fun (i, f) -> match f s' with t -> s'.(i) <- Some t | exception S.Error _ -> ()) fs;
          s')
        rows
    | Aminus (a, b) ->
      let x = eval env gs a in
      let y = eval env gs b in
      List.filter
        (fun s ->
          not (List.exists (fun t -> compatible s t && (let shared = ref false in Array.iteri (fun i v -> if v <> None && t.(i) <> None then shared := true) s; !shared)) y))
        x
    | Table (vs, rows) ->
      let idx = List.map (var_index env) vs in
      List.map
        (fun row ->
          let s = Array.make env.nv None in
          List.iter2 (fun i v -> if i >= 0 then s.(i) <- Option.map (D.resolve env.d) v) idx row;
          s)
        rows
      |> List.filter (fun s -> match env.fixed with Some f -> compatible s f | None -> true)
    | Aservice (n, a, silent, text) -> service env gs n a silent text
    | Agroup (keys, aggs, a) -> group env gs keys aggs a
    | Project (a, vs) ->
      let rows = eval env gs a in
      let keep = Array.make env.nv false in
      List.iter (fun v -> let i = var_index env v in if i >= 0 then keep.(i) <- true) vs;
      List.map (fun s -> Array.mapi (fun i x -> if keep.(i) then x else None) s) rows
    | Distinct a | Reduced a ->
      let rows = eval env gs a in
      let h = Hashtbl.create (List.length rows) in
      List.filter (fun s -> if Hashtbl.mem h s then false else (Hashtbl.replace h s (); true)) rows
    | Orderby (a, conds) ->
      let rows = eval env gs a in
      let fs = List.map (fun (desc, e) -> desc, compile env e) conds in
      let keyed = List.map (fun s -> List.map (fun (_, f) -> try Some (f s) with S.Error _ -> None) fs, s) rows in
      let resolve t = D.out env.d t in
      let cmp (ka, _) (kb, _) =
        let rec go ks1 ks2 fs =
          match ks1, ks2, fs with
          | x :: r1, y :: r2, (desc, _) :: rf ->
            let c = S.order resolve x y in
            if c <> 0 then (if desc then -c else c) else go r1 r2 rf
          | _ -> 0
        in
        go ka kb fs
      in
      List.map snd (List.stable_sort cmp keyed)
    | Slice (a, off, lim) ->
      let rows = eval env gs a in
      let rec drop k l = if k <= 0 then l else match l with [] -> [] | _ :: r -> drop (k - 1) r in
      let rec take k l = if k <= 0 then [] else match l with [] -> [] | x :: r -> x :: take (k - 1) r in
      let rows = drop off rows in
      (match lim with Some k -> take k rows | None -> rows)
  in
  check env (List.length r);
  r

(* a pattern a bind join may ask with the left side's values in place: a BGP, a path with no zero-length step (a
   zero-length path from a constant would match the constant itself, outside the graph) *)
(* the filters [lang(?x) = "tag"] (either side), conjuncts of the filter's list: (x's index, tag); a tag of BCP 47's
   characters only, x not fixed *)
and langs_of env es =
  let rec conj acc = function
    | Eand (a, b) -> conj (conj acc a) b
    | Ecmp (`Eq, Ecall ("LANG", [ Evar v ]), Econst (S.Lit { lex; lang = ""; dt })) | Ecmp (`Eq, Econst (S.Lit { lex; lang = ""; dt }), Ecall ("LANG", [ Evar v ]))
      when dt = S.xsd_string && Cepheus_rdf_base.Rdf_kinds.tag_ok lex ->
      let i = var_index env v in
      let fixed = match env.fixed with Some f -> i >= 0 && f.(i) <> None | None -> false in
      if i >= 0 && not fixed then (i, lex) :: acc else acc
    | _ -> acc
  in
  List.fold_left conj [] es

and is_lookup = function Bgp _ -> true | Path (_, p, _) -> zero_free p | Join (a, b) -> is_lookup a && is_lookup b | _ -> false

and zero_free = function
  | Link _ | Neg _ -> true
  | Inv p | Plus p -> zero_free p
  | Seq (a, b) -> zero_free a || zero_free b
  | Alt (a, b) -> zero_free a && zero_free b
  | Star _ | Opt _ -> false

(* the right side asked once for each left solution, its values in place *)
and bound_each env gs (l : sol list) (r : alg) (f : sol -> sol -> unit) =
  List.iter
    (fun s ->
      let fixed = match env.fixed with Some x -> merge s x | None -> s in
      let rows = eval { env with fixed = Some fixed } gs r in
      List.iter (fun t -> f s t) rows)
    l

and join env gs l r =
  let left = eval env gs l in
  if left = [] then []
  else begin
    let out = ref [] and n = ref 0 in
    let add a b = out := merge a b :: !out; incr n; if !n land 4095 = 0 then check env !n in
    let per_row = match r with Aservice (Var _, _, _, _) -> true | _ -> false in
    if per_row || (is_lookup r && List.length left <= env.limits.bind_join) then bound_each env gs left r add
    else begin
      let right = eval env gs r in
      join_lists env left right add
    end;
    List.rev !out
  end

and leftjoin env gs l r e =
  let left = eval env gs l in
  if left = [] then []
  else begin
    let cond = match e with Some e -> Some (ebv_of env e) | None -> None in
    let ok m = match cond with Some f -> f m | None -> true in
    let out = ref [] in
    if is_lookup r && List.length left <= env.limits.bind_join then
      List.iter
        (fun s ->
          let fixed = match env.fixed with Some x -> merge s x | None -> s in
          let rows = eval { env with fixed = Some fixed } gs r in
          let any = ref false in
          List.iter (fun t -> let m = merge s t in if ok m then (any := true; out := m :: !out)) rows;
          if not !any then out := s :: !out)
        left
    else begin
      let right = eval env gs r in
      let keys = List.filter (fun i -> List.mem i (always_bound env.nv right)) (always_bound env.nv left) in
      let lookup =
        if keys = [] then fun _ -> right
        else begin
          let h = Hashtbl.create (List.length right) in
          List.iter (fun b -> let k = List.map (fun i -> b.(i)) keys in Hashtbl.replace h k (b :: Option.value (Hashtbl.find_opt h k) ~default:[])) right;
          fun a -> List.rev (Option.value (Hashtbl.find_opt h (List.map (fun i -> a.(i)) keys)) ~default:[])
        end
      in
      List.iter
        (fun s ->
          let any = ref false in
          List.iter (fun t -> if compatible s t then (let m = merge s t in if ok m then (any := true; out := m :: !out))) (lookup s);
          if not !any then out := s :: !out)
        left
    end;
    List.rev !out
  end

and named_graphs env = match env.ds.named with Some l -> l | None -> D.named_graphs env.d

and graph env _gs n a =
  match place env n with
  | D.C t -> (
    match D.key_of_term env.d t with
    | Some (Some g) when List.mem g (named_graphs env) -> eval env [ Some g ] a
    | _ -> [])
  | D.V i ->
    List.concat_map
      (fun g ->
        let gt = D.graph_name env.d g in
        let rows = eval env [ Some g ] a in
        List.filter_map
          (fun s -> match s.(i) with Some t when t <> gt -> None | Some _ -> Some s | None -> let s' = Array.copy s in s'.(i) <- Some gt; Some s')
          rows)
      (named_graphs env)

and service env gs n a silent text =
  let fail m = if silent then [ Array.make env.nv None ] else raise (S.Error m) in
  match place env n, env.service with
  | D.C t, Some ask -> (
    match D.iri_of env.d t with
    | None -> fail "SERVICE of no IRI"
    | Some iri -> (
      let vs = List.filter (fun v -> var_index env v >= 0) (in_scope a) in
      match ask iri text vs with
      | Ok (cols, rows) ->
        let idx = List.map (var_index env) cols in
        ignore gs;
        List.map
          (fun row ->
            let s = Array.make env.nv None in
            List.iter2 (fun i v -> if i >= 0 then s.(i) <- Option.map (D.resolve env.d) v) idx row;
            s)
          rows
      | Error m -> fail m))
  | D.C _, None -> fail "SERVICE is off on this server (its endpoints must be allowed)"
  | D.V _, _ -> fail "SERVICE with a variable endpoint is not taken"

(* ---- property paths (18.5: ALP) ---- *)

and path env gs s p o =
  let ps = place env s and po = place env o in
  let x = match ps with D.C t -> Some t | D.V _ -> None in
  let y = match po with D.C t -> Some t | D.V _ -> None in
  let pairs = eval_path env gs p x y in
  List.filter_map
    (fun (a, b) ->
      let sol = Array.make env.nv None in
      let ok = ref true in
      let bind pl t = match pl with D.V i -> (match sol.(i) with None -> sol.(i) <- Some t | Some u -> if u <> t then ok := false) | D.C c -> if c <> t then ok := false in
      bind ps a; bind po b;
      if !ok then Some sol else None)
    pairs

(* the (start, end) pairs of a path, the given ends in place *)
and eval_path env gs (p : Sparql_ast.path) (x : S.t option) (y : S.t option) : (S.t * S.t) list =
  let d = env.d in
  match p with
  | Link i ->
    let out = ref [] and n = ref 0 in
    D.triples d gs ?s:x ~p:(D.resolve d (S.Iri i)) ?o:y (fun s _ o -> out := (s, o) :: !out; incr n; if !n land 4095 = 0 then check env !n);
    List.rev !out
  | Inv q -> List.map (fun (a, b) -> b, a) (eval_path env gs q y x)
  | Seq (a, b) -> (
    match x, y with
    | _, Some _ when x = None ->
      let right = eval_path env gs b None y in
      List.concat_map (fun (m, e) -> List.map (fun (s, _) -> s, e) (eval_path env gs a None (Some m))) right
    | _ ->
      let left = eval_path env gs a x None in
      List.concat_map (fun (s, m) -> List.map (fun (_, e) -> s, e) (eval_path env gs b (Some m) y)) left)
  | Alt (a, b) -> eval_path env gs a x y @ eval_path env gs b x y
  | Neg set ->
    let fwd = List.filter_map (fun (inv, i) -> if inv then None else Some i) set in
    let bwd = List.filter_map (fun (inv, i) -> if inv then Some i else None) set in
    let out = ref [] in
    let not_in l pt = match D.iri_of d pt with Some i -> not (List.mem i l) | None -> true in
    if fwd <> [] || bwd = [] then D.triples d gs ?s:x ?o:y (fun s pt o -> if not_in fwd pt then out := (s, o) :: !out);
    if bwd <> [] then D.triples d gs ?s:y ?o:x (fun s pt o -> if not_in bwd pt then out := (o, s) :: !out);
    List.rev !out
  | Opt q ->
    let zero = zero_pairs env gs x y in
    let one = eval_path env gs q x y in
    dedup (zero @ one)
  | Star q -> closure env gs q x y ~zero:true
  | Plus q -> closure env gs q x y ~zero:false

(* the zero-length pairs: a given end with itself (even outside the graph), else every node of the graphs *)
and zero_pairs env gs x y =
  match x, y with
  | Some a, Some b -> if a = b then [ a, a ] else []
  | Some a, None | None, Some a -> [ a, a ]
  | None, None -> List.map (fun n -> n, n) (nodes env gs)

and nodes env gs =
  let h = Hashtbl.create 1024 and out = ref [] in
  D.triples env.d gs (fun s _ o ->
      if not (Hashtbl.mem h s) then (Hashtbl.replace h s (); out := s :: !out);
      if not (Hashtbl.mem h o) then (Hashtbl.replace h o (); out := o :: !out));
  List.rev !out

(* p* and p+ from each start: the nodes reached, each once (ALP) *)
and closure env gs q x y ~zero =
  let reach start forward =
    let seen = Hashtbl.create 64 and out = ref [] and frontier = ref [ start ] in
    if zero then (Hashtbl.replace seen start (); out := start :: !out);
    let count = ref 0 in
    while !frontier <> [] do
      D.check_time env.d;
      let next = ref [] in
      List.iter
        (fun n ->
          let step = if forward then eval_path env gs q (Some n) None else List.map (fun (a, b) -> b, a) (eval_path env gs q None (Some n)) in
          List.iter
            (fun (_, m) ->
              if not (Hashtbl.mem seen m) then begin
                Hashtbl.replace seen m ();
                out := m :: !out;
                next := m :: !next;
                incr count;
                if !count > env.limits.max_path_nodes then raise (Limit "a path past its bound of nodes")
              end
              else if (not zero) && m = start && not (List.mem start !out) then out := m :: !out)
            step)
        !frontier;
      frontier := List.rev !next
    done;
    List.rev !out
  in
  match x, y with
  | Some a, Some b -> if List.mem b (reach a true) then [ a, b ] else []
  | Some a, None -> List.map (fun m -> a, m) (reach a true)
  | None, Some b -> List.map (fun m -> m, b) (reach b false)
  | None, None ->
    let starts = if zero then nodes env gs else List.sort_uniq compare (List.map fst (eval_path env gs q None None)) in
    (* every start's reach: their pairs counted as they come, within the bound of a step *)
    let total = ref 0 in
    List.concat_map
      (fun a ->
        let r = reach a true in
        total := !total + List.length r;
        check env !total;
        List.map (fun m -> a, m) r)
      starts

(* ---- groups and aggregates (18.5.1) ---- *)

and group env gs keys aggs a =
  let rows = eval env gs a in
  let kf = List.map (fun (e, v) -> compile env e, Option.map (var_index env) v, (match e with Evar x -> Some (var_index env x) | _ -> None)) keys in
  let groups : (S.t option list, sol list ref) Hashtbl.t = Hashtbl.create 64 and order = ref [] in
  List.iter
    (fun s ->
      let k = List.map (fun (f, _, _) -> try Some (f s) with S.Error _ -> None) kf in
      match Hashtbl.find_opt groups k with
      | Some l -> l := s :: !l
      | None -> Hashtbl.replace groups k (ref [ s ]); order := k :: !order)
    rows;
  (* no GROUP BY: one group, even of no rows *)
  if keys = [] && Hashtbl.length groups = 0 then (Hashtbl.replace groups [] (ref []); order := [ [] ]);
  let af = List.map (fun (v, e) -> var_index env v, e) aggs in
  List.map
    (fun k ->
      let members = List.rev !(Hashtbl.find groups k) in
      let s = Array.make env.nv None in
      List.iter2 (fun (_, bind, plain) key -> (match bind with Some i when i >= 0 -> s.(i) <- key | _ -> ()); match plain with Some i when i >= 0 -> s.(i) <- key | _ -> ()) kf k;
      List.iter (fun (i, e) -> if i >= 0 then s.(i) <- aggregate env e members) af;
      s)
    (List.rev !order)

and aggregate env e members =
  match e with
  | Eagg (fn, distinct, arg, sep) -> (
    let values =
      match arg with
      | None -> List.map (fun _ -> None) members
      | Some e ->
        let f = compile env e in
        List.map (fun s -> try Some (f s) with S.Error _ -> None) members
    in
    let values = if distinct then (match arg with None -> List.map (fun _ -> None) (dedup members) | Some _ -> dedup values) else values in
    let defined = List.filter_map Fun.id values in
    try
      match fn with
      | Count -> Some (S.int (match arg with None -> List.length values | Some _ -> List.length defined))
      | Sum ->
        if List.length defined <> List.length values then None
        else Some (S.of_num (List.fold_left (fun acc t -> match S.num t with Some n -> S.arith `Add acc n | None -> err "SUM of a non-number") (S.I 0) defined))
      | Avg ->
        if List.length defined <> List.length values then None
        else if defined = [] then Some (S.int 0)
        else
          let sum = List.fold_left (fun acc t -> match S.num t with Some n -> S.arith `Add acc n | None -> err "AVG of a non-number") (S.I 0) defined in
          Some (S.of_num (S.arith `Div sum (S.I (List.length defined))))
      | Min | Max -> (
        let resolve t = D.out env.d t in
        let pick a b = let c = S.order resolve (Some a) (Some b) in if (fn = Min && c <= 0) || (fn = Max && c >= 0) then a else b in
        match defined with [] -> None | x :: r -> Some (List.fold_left pick x r))
      | Sample -> (match defined with x :: _ -> Some x | [] -> None)
      | Group_concat ->
        if List.length defined <> List.length values then None
        else begin
          let parts = List.map (fun t -> match t with S.Lit l -> l | _ -> err "GROUP_CONCAT of a non-literal") defined in
          Some (S.str (String.concat sep (List.map (fun (l : S.lit) -> l.lex) parts)))
        end
    with S.Error _ -> None)
  | _ -> None
