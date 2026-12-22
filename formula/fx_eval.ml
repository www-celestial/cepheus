(* The evaluator of expressions (Expr), and the core of the language: OpenFormula's operators (ODF 1.3 Part 4,
   sections 6.2 to 6.4), IF, IFS, SWITCH, AND, OR (each evaluates only what it needs: the branch not taken, the
   arguments after the answer is known), Excel's LET and LAMBDA, NA, and array constants (ARRAY, ARRAYROW).

   Errors are values: an operator's leftmost error is its value, and an expression's error is its outcome. Past its
   steps (1,000,000 unless its database says so), a depth of 256 calls or an array of 1,000,000 cells, the outcome is
   #CALC!. *)

open Fx_value

(* a volatile function called now; a dependence on one called at [at] *)
let volatile c = c.clock <- c.clock + 1; c.latest <- c.clock
let depends c at = if at > c.latest then c.latest <- at

(* [f ()], and the time of the latest volatile function it depends on *)
let dated c f =
  let before = c.latest in
  c.latest <- 0;
  let r = f () in
  let at = c.latest in
  depends c before;
  r, at

let rec eval c sc (e : Expr.t) =
  step c;
  match e with
  | Lit (Text s, _) -> text s
  | Lit (Float f, _) -> float f
  | Lit (v, t) -> Val (v, t)
  | Blank -> Blank
  | Var i -> (match c.env.var i with Some (Text s, _) -> text s | Some (v, t) -> Val (v, t) | None -> Blank)
  | Name n -> (
    match lookup c sc n with
    | Some b -> depends c b.made; b.value
    | None -> (match Fx_lib.find n with Some (en, _) -> Fn (Builtin en.name) | None -> Err e_name))
  | Lambda _ ->
    (* the outermost one: those inside it are made ready with it (Fx_share.closure) *)
    let e, nodes = Fx_share.ready e in
    steps c (nodes lsr 3);
    eval c sc e
  | Call (name, [ Lambda (params, body); Lit (Int depth, _); Lit (Int n, _) ]) when String.equal name Fx_share.closure ->
    steps c (n lsr 4);
    let scope =
      if n = 0 then sc
      else (Fx_share.home depth, { value = Fn (Shared { born = c.clock; kept = Array.make n None }); omitted = false; made = 0 }) :: sc
    in
    Fn (Closure { params; body; scope })
  | Call (name, [ e; Lit (Int k, _) ]) when Fx_share.is_home name -> once c sc name e k
  | Call ("", f :: args) -> nest c (fun () -> let f = eval c sc f in charged c (apply c f (List.map (eval c sc) args)))
  | Call ("", []) -> Err e_value
  | Call (name, args) ->
    nest c (fun () ->
        match lookup c sc name with
        | Some b -> depends c b.made; apply c b.value (List.map (eval c sc) args)
        | None -> (
          match Fx_lib.find name with
          | None -> Err e_name
          | Some (en, impl) -> (
            let n = List.length args in
            if n < en.min_args || n > en.max_args then Err e_value
            else begin
              if en.volatile then volatile c;
              match impl with
              | Special f -> f c sc args
              | Strict f -> let args = List.map (eval c sc) args in scan c args; charged c (f c args)
              | Own f -> let args = List.map (eval c sc) args in texts c args; charged c (f c args)
              | Lifted f -> charged c (lift c (f c) (List.map (eval c sc) args))
            end)))

(* a call that depends on none of the parameters of the LAMBDA whose closure keeps it under [name]: its value there, or
   computed now and kept, unless it depends on a volatile function called since the closure was made *)
and once c sc name e k =
  match lookup c sc name with
  | Some { value = Fn (Shared s); _ } -> (
    let give = function Ok v -> v | Error code -> raise (E code) in
    match s.kept.(k) with
    | Some o -> depends c o.at; give o.result
    | None ->
      let result, at = dated c (fun () -> match eval c sc e with v -> Ok v | exception E code -> Error code) in
      if at <= s.born then s.kept.(k) <- Some { result; at };
      give result)
  | _ -> eval c sc e

and nest c f =
  c.depth <- c.depth + 1;
  if c.depth > max_depth then raise Calc;
  match f () with
  | r -> c.depth <- c.depth - 1; r
  | exception ex -> c.depth <- c.depth - 1; raise ex

(* a function value applied to argument values: a LAMBDA's parameters not given are omitted (blank) *)
and apply c f args =
  match f with
  | Fn (Closure { params; body; scope }) ->
    let given = List.length params in
    if List.length args > given then Err e_value
    else begin
      steps c (given lsr 2);
      let rec bind_all sc ps xs =
        match ps, xs with
        | p :: ps, x :: xs -> bind_all ((key p, { value = x; omitted = false; made = 0 }) :: sc) ps xs
        | p :: ps, [] -> bind_all ((key p, { value = Blank; omitted = true; made = 0 }) :: sc) ps []
        | [], _ -> sc
      in
      nest c (fun () -> eval c (bind_all scope params args) body)
    end
  | Fn (Builtin name) -> (
    match Fx_lib.find name with
    | None -> Err e_name
    | Some (en, impl) -> (
      let n = List.length args in
      if n < en.min_args || n > en.max_args then Err e_value
      else begin
        if en.volatile then volatile c;
        match impl with
        | Strict f -> scan c args; charged c (f c args)
        | Own f -> texts c args; charged c (f c args)
        | Lifted f -> charged c (lift c (f c) args)
        | Special f ->
          (* its arguments are values already: given to it as names bound to them *)
          let names = List.mapi (fun i _ -> "\000" ^ string_of_int i) args in
          let sc = List.fold_left2 (fun sc n x -> bind n x sc) [] names args in
          f c sc (List.map (fun n -> Expr.Name n) names)
      end))
  | Err e -> Err e
  | _ -> Err e_value

(* ---- the core of the language ---- *)

let if_ c sc = function
  | cond :: yes :: rest -> (
    let no = match rest with [ n ] -> Some n | _ -> None in
    match c.eval c sc cond with
    | Err e -> Err e
    | Arr _ as a ->
      (* a condition array: both branches, chosen cell by cell *)
      let y = c.eval c sc yes and n = match no with Some n -> c.eval c sc n | None -> bool false in
      lift c (function [ k; y; n ] -> if to_bool k then y else n | _ -> Err e_value) [ a; y; n ]
    | v -> (
      match truth c v with
      | true -> c.eval c sc yes
      | false -> (match no with Some n -> c.eval c sc n | None -> bool false)
      | exception E e -> Err e))
  | _ -> Err e_value

let ifs c sc args =
  let rec go = function
    | cond :: value :: rest -> (
      match c.eval c sc cond with
      | Err e -> Err e
      | v -> (match truth c v with true -> c.eval c sc value | false -> go rest | exception E e -> Err e))
    | [] -> Err e_na
    | [ _ ] -> Err e_value
  in
  if List.length args mod 2 = 1 then Err e_value else go args

let switch c sc = function
  | x :: cases -> (
    match c.eval c sc x with
    | Err e -> Err e
    | x ->
      let rec go = function
        | [ default ] -> c.eval c sc default
        | v :: r :: rest -> (
          match c.eval c sc v with
          | Err e -> Err e
          | v -> (match compare_v c x v = 0 && rank x = rank v with true -> c.eval c sc r | false -> go rest | exception E e -> Err e))
        | [] -> Err e_na
      in
      go cases)
  | [] -> Err e_value

(* AND (stop at false) and OR (stop at true): logicals and numbers count; in an array texts and blanks are left out;
   no value at all is #VALUE! *)
let logic ~stop c sc args =
  let seen = ref false in
  let one v = match truth c v with b -> seen := true; b = stop | exception E e -> raise (E e) in
  let rec go = function
    | [] -> if !seen then bool (not stop) else Err e_value
    | a :: rest -> (
      match c.eval c sc a with
      | Err e -> Err e
      | Blank -> go rest
      | Arr arr -> (
        steps c (Array.length arr.cells);
        let hit = ref None in
        Array.iter
          (fun x ->
            if !hit = None then
              match x with
              | Err e -> hit := Some (Err e)
              | Val (Text _, _) | Blank -> ()
              | x -> (match one x with true -> hit := Some (bool stop) | false -> () | exception E e -> hit := Some (Err e)))
          arr.cells;
        match !hit with Some r -> r | None -> go rest)
      | v -> (match one v with true -> bool stop | false -> go rest | exception E e -> Err e))
  in
  go args

let let_ c sc args =
  let rec go sc = function
    | [ body ] -> c.eval c sc body
    | Expr.Name n :: v :: rest -> let value, made = dated c (fun () -> c.eval c sc v) in go (bind ~made n value sc) rest
    | _ -> Err e_value
  in
  if List.length args mod 2 = 0 then Err e_value else go sc args

let arrayrow c args =
  if List.exists (function Arr _ | Fn _ -> true | _ -> false) args then Err e_value
  else make c 1 (List.length args) (Array.of_list args)

let array c args =
  let rows = List.map (function Arr a when a.rows = 1 -> Some a.cells | Arr _ | Fn _ -> None | x -> Some [| x |]) args in
  match rows with
  | [] -> Err e_value
  | Some first :: _ when List.for_all (function Some r -> Array.length r = Array.length first | None -> false) rows ->
    make c (List.length rows) (Array.length first) (Array.concat (List.map Option.get rows))
  | _ -> Err e_value

(* arguments converted left to right: the leftmost that is no number is the error *)
let num2 f = function [ a; b ] -> let x = to_num a in let y = to_num b in of_num (f x y) | _ -> Err e_value
let num1 f = function [ a ] -> of_num (f (to_num a)) | _ -> Err e_value
let cmp f c = function [ a; b ] -> bool (f (compare_v c a b)) | _ -> Err e_value

let () =
  let compared name f = Fx_lib.register name ~category:"operator" ~min:2 ~max:2 (Lifted (cmp f)) in
  let op name f = Fx_lib.register name ~category:"operator" ~min:2 ~max:2 (Lifted (fun _ -> f)) in
  op "+" (num2 add);
  op "-" (num2 sub);
  op "*" (num2 mul);
  op "/" (num2 div);
  op "^" (num2 pow);
  Fx_lib.register "&" ~category:"operator" ~min:2 ~max:2
    (Lifted (fun c -> function [ a; b ] -> let x = to_text c.env.zone a in let y = to_text c.env.zone b in text (x ^ y) | _ -> Err e_value));
  compared "=" (fun r -> r = 0);
  compared "<>" (fun r -> r <> 0);
  compared "<" (fun r -> r < 0);
  compared "<=" (fun r -> r <= 0);
  compared ">" (fun r -> r > 0);
  compared ">=" (fun r -> r >= 0);
  Fx_lib.register "NEG" ~category:"operator" ~min:1 ~max:1 (Lifted (fun _ -> num1 neg));
  Fx_lib.register "%" ~category:"operator" ~min:1 ~max:1 (Lifted (fun _ -> num1 percent));
  Fx_lib.register "IF" ~category:"logic" ~min:2 ~max:3 (Special if_);
  Fx_lib.register "IFS" ~category:"logic" ~min:2 ~max:Fx_lib.many (Special ifs);
  Fx_lib.register "SWITCH" ~category:"logic" ~min:3 ~max:Fx_lib.many (Special switch);
  Fx_lib.register "AND" ~category:"logic" ~min:1 ~max:Fx_lib.many (Special (logic ~stop:false));
  Fx_lib.register "OR" ~category:"logic" ~min:1 ~max:Fx_lib.many (Special (logic ~stop:true));
  Fx_lib.register "LET" ~category:"logic" ~min:3 ~max:Fx_lib.many (Special let_);
  Fx_lib.register "NA" ~category:"info" ~min:0 ~max:0 (Strict (fun _ _ -> Err e_na));
  Fx_lib.register "ARRAY" ~category:"array" ~min:1 ~max:Fx_lib.many (Own array);
  Fx_lib.register "ARRAYROW" ~category:"array" ~min:1 ~max:Fx_lib.many (Own arrayrow)

(* ---- outcomes ---- *)

let outcome = function
  | Val (Text s, _) when String.length s > max_text -> Formula_hook.Error e_value
  | Val (v, t) -> Formula_hook.Value (v, t)
  | Blank -> Formula_hook.Blank
  | Err e -> Formula_hook.Error e
  | Fn _ -> Formula_hook.Error e_calc
  | Arr a -> (
    match Array.find_opt is_err a.cells with
    | Some (Err e) -> Formula_hook.Error e
    | _ -> Formula_hook.Values (Array.fold_right (fun x l -> match x with Val (v, t) -> (v, t) :: l | _ -> l) a.cells []))

(* the run boundary: an error is a value, never an exception. Past a limit (steps, depth, cells, memory) the outcome
   is #CALC!; an error raised as an exception is that error; any other exception (an argument no function expected)
   is #VALUE! *)
let run ~steps env f =
  let c = start ~limit:steps env eval in
  match f c with
  | v -> (try outcome v with _ -> Formula_hook.Error e_value)
  | exception (Calc | Stack_overflow | Out_of_memory) -> Formula_hook.Error e_calc
  | exception E e -> Formula_hook.Error e
  | exception _ -> Formula_hook.Error e_value

let eval_env ~steps env e = run ~steps env (fun c -> eval c [] e)

let eval_over ~steps env cells e =
  run ~steps env (fun c ->
      let col = make c (Array.length cells) 1 (Array.map (function Some (v, t) -> Val (v, t) | None -> Blank) cells) in
      apply c (eval c [] e) [ col ])

(* ---- the static check: names known, arguments counted, LET and LAMBDA well formed ---- *)

let check e =
  let fail fmt = Printf.ksprintf (fun m -> raise (E m)) fmt in
  let rec go bound (e : Expr.t) =
    match e with
    | Lit _ | Blank | Var _ -> ()
    | Name n -> if not (List.mem (key n) bound) && Fx_lib.find n = None then fail "%s is neither a name of LET or LAMBDA nor a function" n
    | Lambda (ps, body) ->
      let ks = List.map key ps in
      if List.length (List.sort_uniq compare ks) <> List.length ks then fail "LAMBDA names a parameter twice";
      go (ks @ bound) body
    | Call ("", f :: args) -> go bound f; List.iter (go bound) args
    | Call ("", []) -> fail "a call of nothing"
    | Call (name, args) when List.mem (key name) bound -> List.iter (go bound) args
    | Call (name, args) -> (
      match Fx_lib.find name with
      | None -> fail "%s is not a function" name
      | Some (en, _) ->
        let n = List.length args in
        if en.name = "LET" && n mod 2 = 0 then fail "LET takes names and values in pairs, then its result";
        if n < en.min_args || n > en.max_args then
          if en.min_args = en.max_args then fail "%s takes %d argument%s, not %d" en.name en.min_args (if en.min_args = 1 then "" else "s") n
          else if en.max_args = Fx_lib.many then fail "%s takes at least %d arguments, not %d" en.name en.min_args n
          else fail "%s takes %d to %d arguments, not %d" en.name en.min_args en.max_args n;
        if en.name = "LET" then (
          let rec lets bound = function
            | [ body ] -> go bound body
            | Expr.Name x :: v :: rest -> go bound v; lets (key x :: bound) rest
            | _ -> fail "LET's names are names"
          in
          lets bound args)
        else List.iter (go bound) args)
  in
  match go [] e with () -> Ok () | exception E m -> Error m
