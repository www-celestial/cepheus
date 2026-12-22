(* What a LAMBDA computes once: a call in its body that depends on none of its parameters, as SUM(col) in
   MAP(col, LAMBDA(x, x / SUM(col))), has one value for all the turns, so it is computed at its first use and kept: n
   steps, not n x n (the loop-invariant code motion of compilers, done at the first use: a branch not taken is still
   not evaluated, an error is raised where it was).

   An expression made ready marks each such call with the outermost LAMBDA around it on whose parameters, and whose
   volatile functions, it does not depend: its closure keeps the value (Fx_value.Shared), so that a call that depends on
   x alone, in a LAMBDA of y in one of x, is computed once an x. The marks are calls of names that are no function's
   (the static check refuses them in a formula given):
     closure (LAMBDA, depth, n)   the LAMBDA at this depth (1: the outermost), n calls kept in its closure
     home depth (call, k)         the k-th call kept in the closure of the LAMBDA at this depth

   A volatile function written in the text is seen here; one reached through a name (LET(f, RAND, ...)) when it runs:
   what depends on a volatile function called since the closure was made is not kept (Fx_eval.once). *)

module M = Map.Make (String)

let closure = "\002"
let home depth = "\001" ^ string_of_int depth
let is_home name = name <> "" && name.[0] = '\001'

(* The LAMBDAs whose parameters an expression depends on, a bit each by their depth; those past [deepest] share a bit
   and keep nothing. [volatile]: a volatile function is written in it. *)
let deepest = 59
let bit depth = 1 lsl (if depth > deepest then deepest + 1 else depth)
let volatile = 1 lsl (deepest + 2)

let rec top m = if m <= 1 then 0 else 1 + top (m lsr 1)

(* a function's name: a volatile one *)
let named n = match Fx_lib.find n with Some ((en : Formula_hook.entry), _) when en.volatile -> volatile | _ -> 0

(* what holds a volatile function is made again at each turn of the LAMBDA it is written in *)
let now depth on = if on land volatile <> 0 then on lor bit depth else on

(* [e] ready, and how many nodes it has *)
let ready (e : Expr.t) =
  let nodes = ref 0 in
  (* [kept]: the calls kept so far by each LAMBDA around, innermost first; [bound]: what each name depends on *)
  let rec go depth kept bound (e : Expr.t) : Expr.t * int =
    incr nodes;
    match e with
    | Lit _ | Blank | Var _ -> e, 0
    | Name n -> e, (match M.find_opt (Fx_value.key n) bound with Some on -> on | None -> named n)
    | Lambda (ps, body) ->
      let d = depth + 1 and n = ref 0 in
      let bound = List.fold_left (fun b p -> M.add (Fx_value.key p) (bit d) b) bound ps in
      let body, on = go d (n :: kept) bound body in
      let on = if d > deepest then on else on land lnot (bit d) in
      Call (closure, [ Lambda (ps, body); Lit (Int d, Tint); Lit (Int !n, Tint) ]), on
    | Call (name, args) ->
      let own = M.find_opt (Fx_value.key name) bound in
      let lets = own = None && (match Fx_lib.find name with Some ((en : Formula_hook.entry), _) -> en.name = "LET" | None -> false) in
      let args, on = if lets then names depth kept bound args else all depth kept bound args in
      let on = on lor (match own with Some on -> on | None -> named name) in
      let e : Expr.t = Call (name, args) in
      let at = 1 + top (now depth on land lnot volatile) in
      if depth > deepest || at > depth then e, on
      else begin
        let n = List.nth kept (depth - at) in
        incr n;
        Call (home at, [ e; Lit (Int (!n - 1), Tint) ]), on
      end
  and all depth kept bound args =
    let on = ref 0 in
    let args = List.map (fun a -> let a, o = go depth kept bound a in on := !on lor o; a) args in
    args, !on
  (* LET's names: each depends on what its value does *)
  and names depth kept bound = function
    | (Expr.Name n as x) :: v :: (_ :: _ as rest) ->
      let v, o = go depth kept bound v in
      let rest, on = names depth kept (M.add (Fx_value.key n) (now depth o land lnot volatile) bound) rest in
      x :: v :: rest, o lor on
    | args -> all depth kept bound args
  in
  let e, _ = go 0 [] M.empty e in
  e, !nodes
