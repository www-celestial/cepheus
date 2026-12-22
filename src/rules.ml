(* The rule language: Datalog over facts. A rule is a question's patterns (Query.pattern: thing, property, value, the
   property a constant) and ranges, and a head: one pattern, the fact the rule gives for each answer of its body, or
   [Never], a constraint (an answer refuses the group). Its variables are typed as a question's are; every variable of
   the head appears in the body (range restriction, or safety); the head names no new thing, so the least model is
   finite and its evaluation always ends (Abiteboul, Hull, Vianu 1995, ch. 12-13). A rule is a schema thing: its
   cepheus/name and its cepheus/rule, the canonical text below, written in a group like any fact, so the journal keeps
   every version of it.

   A pattern's property is a property id, or a variable: [prop_var k] (a negative number) for ?k. A variable property
   is bound by another pattern of the body, whose property is a constant, that has it as its thing or its value
   ([[c, domain, p], [x, p, y]]: the W3C's form of OWL 2 RL's rules); the engine specialises such rules on the facts
   of that pattern when they are few (Reason). A variable that appears only as the value of patterns whose property
   is a variable has no type of its own: it takes the type of the property it is read from, checked when a fact is
   derived.

   Negation and aggregates (the reasoner design, section 5.9), written into a pattern's property so that the record
   keeps its fields (as [prop_var]): a pattern whose property is [absent k p] is a pattern of the rule's k-th Not
   ("there is no value of the Not's own variables that makes all of its patterns facts"); a head whose property is
   [aggregate f p] gives p the sum, the count, the smallest or the largest value over the answers of the body, one
   fact a value of its thing (the group). Their meaning is the perfect model of the stratified rules (Apt, Blair,
   Walker 1988; Przymusinski 1988), aggregates stratified as Mumick, Pirahesh, Ramakrishnan (1990) and Soufflé have
   them: a rule set where a property depends on its own absence, or on its own aggregate, is refused ([strata]).

   The canonical text, one line:
     vars N; where [E P V] [E P V] ...; optional [E P V]; ...; bind ?X "expr"; bind ?X ?ERR "expr"; test "expr"; ...;
     range ?X LO HI; ...; not [E P V] ...; ...; errors P; give [E P V]
   or give never, or give F [E P V] with F one of sum, count, min, max (count's value is i0), or give over [E P ?X]
   "lambda" (a function of the group's values of ?X); a term is ?k (a
   variable), #n (a thing), or a value: iN (int), fH (float, hexadecimal, exact), b0 / b1, t"..." (text, OCaml's
   escapes), dN (date, ms), mN (money, minor units), lN (link); a property is its id or ?k; an expression is its
   canonical text (Expr) escaped as a text's. A text without "not" and aggregates is the text of the rules before
   them, unchanged, and one without optional, bind, test and errors the text of the rules before those. *)

type head = Give of Query.pattern | Never

type t = { name : string; vars : int; where : Query.pattern list; ranges : (int * Value.t * Value.t) list; head : head }

(* the property of a pattern as the variable ?k, and back (-1: a constant property) *)
let prop_var k = -1 - k
let[@inline] pvar p = if p < 0 then -1 - p else -1

(* a pattern of the k-th Not (0 to 15) of a rule, property p; an aggregate head of property p. Property ids are
   below 65,536 (Schema.first_thing): the encodings are above them, and a code that does not decode them reads no
   property *)
let absent_base = 0x4000_0000
let agg_base = 0x8000_0000
let max_nots = 16
let absent k p = absent_base + (k lsl 16) + p
let[@inline] is_absent p = p >= absent_base && p < agg_base
let absent_of p = (p - absent_base) lsr 16, (p - absent_base) land 0xffff

(* A template's list pattern (the reasoner design, section 5.16): [c, every L, m] reads "for every value m of c's L";
   the patterns that name m are written once for each member, the variables only they hold fresh in each copy (the
   W3C's LIST[...] of OWL 2 RL: cls-int1 over an intersection's members, prp-key over a key's properties). The engine
   unfolds a template on L's facts (Reason), so a write of L is a change of the rules. *)
let every_base = 0x2000_0000
let every p = every_base + p
let[@inline] is_every p = p >= every_base && p < every_base + 0x1_0000
let every_of p = p - every_base

(* Expressions in a body (functors in Datalog, as Soufflé's: Jordan, Scholz, Subotić, CAV 2016), written into a
   pattern's property as the Nots are, the expression its canonical text (Expr) in the pattern's value:
   - [bind ?error x e]: x is the value of e (each element of an array in turn), its property [bind_p] + the error
     variable + 1 (0 when there is none: an error makes the row an error);
   - [test e]: the row holds when e is true (or a number other than 0);
   - [optional q]: q's value when its thing has one, else Blank;
   - [errors_into p]: the row's errors go to p, a many-valued Text property, as [subject, p, "#DIV/0!"].
   The engine runs such a rule as internal variants under its one rule thing ([variants]). *)
let bind_p = 0x0800_0000
let test_p = 0x0400_0000
let optional_base = 0x0200_0000
let errors_p = 0x0100_0000

(* the error twin's mark (internal, never in a rule's text): the head of the rule it stands beside *)
let twin_base = 0x0080_0000

(* an Over rule's variant's mark (internal, never in a rule's text), its value its part: Int -1 the rule itself (its
   groups' answers), -2 its Errors' head, -3 a watcher (a pattern its groups read, for their changes only), c >= 0 a
   pattern read on an error link, the code in ?c (Reason's [over]) *)
let over_mark = 0x0040_0000

(* the environment of a variant's formulas (internal, never in a rule's text), its value "zone|language", and
   "|day" (the clock's day in ms, empty for none) for a rule that calls TODAY: a variant is a function of the rule and
   of the database's clock (Formula_clock), so that a change of the clock is a change of the variants that read it *)
let env_mark = 0x0020_0000

let[@inline] is_bind p = p >= bind_p && p < bind_p + 0x1_0000
let[@inline] is_test p = p = test_p
let[@inline] is_optional p = p >= optional_base && p < optional_base + 0x1_0000
let[@inline] is_errors p = p >= errors_p && p < errors_p + 0x1_0000
let[@inline] is_twin p = p >= twin_base && p < twin_base + 0x1_0000
let[@inline] is_over_mark p = p = over_mark
let[@inline] is_env_mark p = p = env_mark

(* a pattern that is no fact's: a Bind, a Test, an Optional (read apart), Errors, a twin's, an Over's or an
   environment's mark *)
let[@inline] is_expr p =
  p >= env_mark && p < bind_p + 0x1_0000
  && (is_bind p || is_test p || is_optional p || is_errors p || is_twin p || is_over_mark p || is_env_mark p)

let bind_error p = p - bind_p - 1
let optional_of p = p - optional_base
let errors_of p = p - errors_p
let twin_of p = p - twin_base

let bind ?error x e =
  { Query.e = Var x; p = bind_p + (match error with Some k -> k + 1 | None -> 0); v = Val (Text (Expr.text e)) }

let test e = { Query.e = Thing 0; p = test_p; v = Val (Text (Expr.text e)) }
let optional (q : Query.pattern) = { q with p = optional_base + q.p }
let errors_into p = { Query.e = Thing 0; p = errors_p + p; v = Val (Int 0) }

(* Over (a function of a group's values): the head [e, over_head p x f, _] gives e's p the function f (a LAMBDA of
   one parameter) applied to the values of ?x over the answers of the body whose head thing is e, one value an
   answer, in ascending order, Blanks kept (an absent Optional's): [p] is one-valued and this rule's alone, as an
   aggregate's. Its code: [over_base] + x * 65,536 + p, the function's canonical text the pattern's value *)
let over_base = 0x1000_0000
let over_head e p ~var f = { Query.e; p = over_base + (var lsl 16) + p; v = Val (Text (Expr.text f)) }
let[@inline] is_over p = p >= over_base && p < every_base
let over_of p = (p - over_base) lsr 16, (p - over_base) land 0xffff

let is_over_rule r = match r.head with Give h -> is_over h.p | Never -> false

let has_exprs r = List.exists (fun (q : Query.pattern) -> is_expr q.p) r.where || is_over_rule r

(* Optionals a rule, at most: a rule runs as one variant a subset of them present (2^4 = 16) *)
let max_optionals = 4

(* the property a pattern reads: its own, decoded from a Not's, a template's or an Optional's; -1 for a Bind, a Test,
   Errors and a twin's mark, which read none *)
let base_prop p =
  if is_every p then every_of p
  else if p >= absent_base && p < absent_base + (max_nots lsl 16) then (p - absent_base) land 0xffff
  else if is_optional p then optional_of p
  else if is_expr p then -1
  else p

type agg = [ `Sum | `Count | `Min | `Max ]

(* a head over a group: an aggregate, or Over *)
type kind = [ agg | `Over ]

let agg_code : agg -> int = function `Sum -> 0 | `Count -> 1 | `Min -> 2 | `Max -> 3
let agg_name : agg -> string = function `Sum -> "sum" | `Count -> "count" | `Min -> "min" | `Max -> "max"
let aggregate (f : agg) p = agg_base + (agg_code f lsl 16) + p
(* the four codes [aggregate] makes, no other: a larger number is no property, refused as such *)
let[@inline] is_agg p = p >= agg_base && p < agg_base + (4 lsl 16)

let agg_of p : agg * int =
  (match (p - agg_base) lsr 16 with 0 -> `Sum | 1 -> `Count | 2 -> `Min | _ -> `Max), (p - agg_base) land 0xffff

let kind_name : kind -> string = function #agg as f -> agg_name f | `Over -> "over"

(* the property a head gives: an aggregate's or an Over's decoded *)
let head_prop p = if is_agg p then snd (agg_of p) else if is_over p then snd (over_of p) else p

(* an Over head's function (its pattern's value), #NAME? when it does not read *)
let over_fn (h : Query.pattern) = match h.v with Query.Val (Value.Text s) -> (match Expr.of_text s with Ok e -> e | Error _ -> Expr.Name "#bad") | _ -> Expr.Name "#bad"

(* A rule as the engine runs it: its positive patterns (its where without the Nots' patterns), each Not's patterns and
   own variables (those in no positive pattern), and its aggregate: [pos]'s head has the plain property. *)
type shape = { pos : t; nots : Query.pattern array array; own : int list array; agg : kind option }

let[@inline never] split r =
  let positive = List.filter (fun (q : Query.pattern) -> not (is_absent q.p || is_expr q.p)) r.where in
  let ks = List.sort_uniq compare (List.filter_map (fun (q : Query.pattern) -> if is_absent q.p then Some (fst (absent_of q.p)) else None) r.where) in
  let plain (q : Query.pattern) = { q with p = snd (absent_of q.p) } in
  let nots =
    Array.of_list
      (List.map
         (fun k -> Array.of_list (List.filter_map (fun (q : Query.pattern) -> if is_absent q.p && fst (absent_of q.p) = k then Some (plain q) else None) r.where))
         ks)
  in
  let outer = Array.make (max 1 r.vars) false in
  let mark = function Query.Var x when x >= 0 && x < r.vars -> outer.(x) <- true | _ -> () in
  List.iter (fun (q : Query.pattern) -> mark q.e; mark q.v; if q.p < 0 && pvar q.p < r.vars then outer.(pvar q.p) <- true) positive;
  let own =
    Array.map
      (fun ps ->
        List.sort_uniq compare
          (List.concat_map (fun (q : Query.pattern) -> List.filter_map (function Query.Var x when x >= 0 && x < r.vars && not outer.(x) -> Some x | _ -> None) [ q.e; q.v ]) (Array.to_list ps)))
      nots
  in
  let head, agg =
    match r.head with
    | Give h when is_agg h.p -> let f, p = agg_of h.p in Give { h with p }, Some (f :> kind)
    | Give h when is_over h.p -> let x, p = over_of h.p in Give { h with p; v = Var x }, Some `Over
    | h -> h, None
  in
  { pos = { r with where = positive; head }; nots; own; agg }

let is_plain r =
  List.for_all (fun (q : Query.pattern) -> not (is_absent q.p || is_expr q.p)) r.where && match r.head with Give h -> not (is_agg h.p || is_over h.p) | Never -> true

(* A rule's computations, in their order: a Bind's variable, its error variable (-1 none) and expression, or a Test's
   expression. An expression that does not read (never in a rule a Define accepted) is a name no function has:
   #NAME? *)
type step = Bind of int * int * Expr.t | Test of Expr.t

let expr_of_term = function
  | Query.Val (Value.Text s) -> (match Expr.of_text s with Ok e -> e | Error _ -> Expr.Name "#bad")
  | _ -> Expr.Name "#bad"

let steps r =
  List.filter_map
    (fun (q : Query.pattern) ->
      if is_bind q.p then (match q.e with Query.Var x -> Some (Bind (x, bind_error q.p, expr_of_term q.v)) | _ -> None)
      else if is_test q.p then Some (Test (expr_of_term q.v))
      else None)
    r.where

(* the head an error twin stands beside (its mark), None for any other rule *)
let twin_head r =
  List.find_map (fun (q : Query.pattern) -> if is_twin q.p then Some { q with p = twin_of q.p } else None) r.where

(* does a rule's formula (a Bind's, a Test's, its Over's) call TODAY *)
let uses_today r =
  let calls e = Expr.first_call (String.equal "TODAY") e <> None in
  List.exists (function Bind (_, _, e) | Test e -> calls e) (steps r)
  || match r.head with Give h when is_over h.p -> calls (over_fn h) | _ -> false

(* the environment a variant's formulas read: the clock's zone and language, and its day for a rule that calls TODAY
   (Formula_clock); a variant with no mark: "UTC", "en", no day *)
type env = { zone : string; language : string; today : int option }

let default_env = { zone = "UTC"; language = "en"; today = None }

(* "zone|language", then "|day" for a rule that calls TODAY, then "|steps" for a budget of the database's own (the day
   then empty for the others) *)
let env_mark_of r (env : env) steps =
  let own = steps <> Formula_hook.default_steps in
  let day = if uses_today r then "|" ^ (match env.today with Some d -> string_of_int d | None -> "") else if own then "|" else "" in
  let text = env.zone ^ "|" ^ env.language ^ day ^ if own then "|" ^ string_of_int steps else "" in
  { Query.e = Thing 0; p = env_mark; v = Val (Text text) }

let env_of r =
  match List.find_opt (fun (q : Query.pattern) -> is_env_mark q.p) r.where with
  | Some { v = Query.Val (Value.Text t); _ } -> (
    match String.split_on_char '|' t with
    | z :: l :: rest -> { zone = z; language = l; today = (match rest with d :: _ -> int_of_string_opt d | [] -> None) }
    | _ -> default_env)
  | _ -> default_env

(* the steps each evaluation of a variant's formulas may take *)
let budget_of r =
  match List.find_opt (fun (q : Query.pattern) -> is_env_mark q.p) r.where with
  | Some { v = Query.Val (Value.Text t); _ } -> (
    match String.split_on_char '|' t with
    | [ _; _; _; n ] -> Option.value (int_of_string_opt n) ~default:Formula_hook.default_steps
    | _ -> Formula_hook.default_steps)
  | _ -> Formula_hook.default_steps

(* ---- the canonical text ---- *)

let value_text (x : Value.t) =
  match x with
  | Int n -> Printf.sprintf "i%d" n
  | Float f -> Printf.sprintf "f%h" f
  | Bool b -> if b then "b1" else "b0"
  | Text s -> Printf.sprintf "t%S" s
  | Date n -> Printf.sprintf "d%d" n
  | Money n -> Printf.sprintf "m%d" n
  | Link n -> Printf.sprintf "l%d" n

let term_text = function Query.Var k -> Printf.sprintf "?%d" k | Thing n -> Printf.sprintf "#%d" n | Val x -> value_text x
let prop_text p = if p < 0 then Printf.sprintf "?%d" (-1 - p) else if is_every p then Printf.sprintf "*%d" (every_of p) else string_of_int p
let pattern_text (q : Query.pattern) = Printf.sprintf "[%s %s %s]" (term_text q.e) (prop_text q.p) (term_text q.v)

let[@inline never] to_text r =
  let s = split r in
  let b = Buffer.create 64 in
  Printf.bprintf b "vars %d; where" r.vars;
  List.iter (fun q -> Printf.bprintf b " %s" (pattern_text q)) s.pos.where;
  (* the Optionals, then the Binds and Tests in their order: an expression's text as a text constant's *)
  List.iter
    (fun (q : Query.pattern) -> if is_optional q.p then Printf.bprintf b "; optional %s" (pattern_text { q with p = optional_of q.p }))
    r.where;
  let expr = function Query.Val (Value.Text t) -> Printf.sprintf "%S" t | _ -> "\"\"" in
  List.iter
    (fun (q : Query.pattern) ->
      if is_bind q.p then begin
        let x = match q.e with Query.Var x -> x | _ -> -1 in
        let k = bind_error q.p in
        if k >= 0 then Printf.bprintf b "; bind ?%d ?%d %s" x k (expr q.v) else Printf.bprintf b "; bind ?%d %s" x (expr q.v)
      end
      else if is_test q.p then Printf.bprintf b "; test %s" (expr q.v))
    r.where;
  List.iter (fun (x, lo, hi) -> Printf.bprintf b "; range ?%d %s %s" x (value_text lo) (value_text hi)) r.ranges;
  Array.iter (fun ps -> Buffer.add_string b "; not"; Array.iter (fun q -> Printf.bprintf b " %s" (pattern_text q)) ps) s.nots;
  List.iter (fun (q : Query.pattern) -> if is_errors q.p then Printf.bprintf b "; errors %d" (errors_of q.p)) r.where;
  (match s.pos.head, s.agg with
   | Give q, None -> Printf.bprintf b "; give %s" (pattern_text q)
   | Give q, Some `Over -> Printf.bprintf b "; give over %s %s" (pattern_text q) (match r.head with Give ({ v = Val (Text t); _ } : Query.pattern) -> Printf.sprintf "%S" t | _ -> "\"\"")
   | Give q, Some (#agg as f) -> Printf.bprintf b "; give %s %s" (agg_name f) (pattern_text q)
   | Never, _ -> Buffer.add_string b "; give never");
  Buffer.contents b

exception Parse of string

let[@inline never] of_text name text =
  let n = String.length text and i = ref 0 in
  let fail () = raise (Parse (Printf.sprintf "rule %s: cannot read its definition at character %d" name !i)) in
  let peek () = if !i < n then text.[!i] else '\000' in
  let skip () = while !i < n && text.[!i] = ' ' do incr i done in
  let word w = skip (); let l = String.length w in if !i + l <= n && String.sub text !i l = w then i := !i + l else fail () in
  let int () =
    let j = !i in
    if peek () = '-' then incr i;
    while !i < n && text.[!i] >= '0' && text.[!i] <= '9' do incr i done;
    match int_of_string_opt (String.sub text j (!i - j)) with Some k -> k | None -> fail ()
  in
  (* a text as Printf's %S writes it (String.escaped between quotes), read without Scanf, which the Cesia client's
     engine file cannot hold: a definition that is not exactly that fails here or at the canonical check *)
  let literal () =
    if peek () <> '"' then fail ();
    incr i;
    let b = Buffer.create 16 in
    let digit k = if k < n && text.[k] >= '0' && text.[k] <= '9' then Char.code text.[k] - 48 else fail () in
    let rec go () =
      if !i >= n then fail ();
      let c = text.[!i] in
      incr i;
      if c = '"' then Buffer.contents b
      else if c <> '\\' then (Buffer.add_char b c; go ())
      else begin
        let e = peek () in
        incr i;
        (match e with
         | '"' | '\\' -> Buffer.add_char b e
         | 'n' -> Buffer.add_char b '\n'
         | 't' -> Buffer.add_char b '\t'
         | 'r' -> Buffer.add_char b '\r'
         | 'b' -> Buffer.add_char b '\b'
         | '0' .. '9' ->
           let x = (100 * (Char.code e - 48)) + (10 * digit !i) + digit (!i + 1) in
           if x > 255 then fail ();
           Buffer.add_char b (Char.chr x);
           i := !i + 2
         | _ -> fail ());
        go ()
      end
    in
    go ()
  in
  let value () =
    let c = peek () in
    incr i;
    match c with
    | 'i' -> Value.Int (int ())
    | 'd' -> Date (int ())
    | 'm' -> Money (int ())
    | 'l' -> Link (int ())
    | 'b' -> (match peek () with '0' -> incr i; Bool false | '1' -> incr i; Bool true | _ -> fail ())
    | 'f' ->
      let j = !i in
      while !i < n && text.[!i] <> ' ' && text.[!i] <> ']' && text.[!i] <> ';' do incr i done;
      (match float_of_string_opt (String.sub text j (!i - j)) with Some f -> Float f | None -> fail ())
    | 't' -> Text (literal ())
    | _ -> fail ()
  in
  let term () =
    skip ();
    match peek () with
    | '?' -> incr i; Query.Var (int ())
    | '#' -> incr i; Thing (int ())
    | _ -> Val (value ())
  in
  let pattern () =
    word "[";
    let e = term () in
    skip ();
    let p =
      if peek () = '?' then (incr i; prop_var (int ()))
      else if peek () = '*' then (incr i; let q = int () in if q < 0 || q >= Schema.first_thing then fail (); every q)
      else int ()
    in
    let v = term () in
    word "]";
    { Query.e; p; v }
  in
  try
    word "vars";
    skip ();
    let vars = int () in
    word ";";
    word "where";
    let where = ref [] in
    skip ();
    while peek () = '[' do where := pattern () :: !where; skip () done;
    let ranges = ref [] and head = ref None and nots = ref 0 in
    let at w = !i + String.length w <= n && String.sub text !i (String.length w) = w in
    while !head = None do
      word ";";
      skip ();
      if at "range" then begin
        word "range";
        word "?";
        let x = int () in
        skip ();
        let lo = value () in
        skip ();
        let hi = value () in
        ranges := (x, lo, hi) :: !ranges
      end
      else if at "optional " then begin
        word "optional";
        let q = pattern () in
        if q.p < 0 || q.p >= Schema.first_thing then fail ();
        where := { q with p = optional_base + q.p } :: !where
      end
      else if at "bind " || at "test " then begin
        let is_b = at "bind " in
        word (if is_b then "bind" else "test");
        let var () = word "?"; let x = int () in if x < 0 || x >= 0xffff then fail (); x in
        let x = if is_b then var () else 0 in
        skip ();
        let k = if is_b && peek () = '?' then var () else -1 in
        skip ();
        let s = literal () in
        (* the expression's canonical text, no other *)
        (match Expr.of_text s with Ok e when Expr.text e = s -> () | _ -> fail ());
        where := (if is_b then { Query.e = Var x; p = bind_p + k + 1; v = Val (Text s) } else { Query.e = Thing 0; p = test_p; v = Val (Text s) }) :: !where
      end
      else if at "errors " then begin
        word "errors";
        skip ();
        let p = int () in
        if p < 0 || p >= Schema.first_thing then fail ();
        where := errors_into p :: !where
      end
      else if at "not " then begin
        (* a Not's patterns: constant properties *)
        word "not";
        let k = !nots in
        if k >= max_nots then fail ();
        incr nots;
        skip ();
        if peek () <> '[' then fail ();
        while peek () = '[' do
          let q = pattern () in
          if q.p < 0 || q.p >= Schema.first_thing then fail ();
          where := { q with p = absent k q.p } :: !where;
          skip ()
        done
      end
      else begin
        word "give";
        skip ();
        if at "never" then (word "never"; head := Some Never)
        else if at "over " then begin
          word "over";
          let q = pattern () in
          let x = match q.v with Query.Var x when x >= 0 && x < 64 -> x | _ -> fail () in
          if q.p < 0 || q.p >= Schema.first_thing then fail ();
          skip ();
          let f = literal () in
          (match Expr.of_text f with Ok e when Expr.text e = f -> () | _ -> fail ());
          head := Some (Give { q with p = over_base + (x lsl 16) + q.p; v = Val (Text f) })
        end
        else
          let f = List.find_opt (fun f -> at (agg_name f ^ " ")) [ `Sum; `Count; `Min; `Max ] in
          match f with
          | Some f ->
            word (agg_name f);
            let q = pattern () in
            if q.p < 0 || q.p >= Schema.first_thing then fail ();
            head := Some (Give { q with p = aggregate f q.p })
          | None -> head := Some (Give (pattern ()))
      end
    done;
    skip ();
    if !i <> n then fail ();
    let r = { name; vars; where = List.rev !where; ranges = List.rev !ranges; head = Option.get !head } in
    (* one text for one rule: what is read is what is written *)
    if to_text r <> text then raise (Parse (Printf.sprintf "rule %s: its definition is not in canonical form" name));
    Ok r
  with Parse m -> Error m

(* ---- the reasoner's rule ---- *)

(* [dl/el]: no body, the head [#t dl/Reasoner "el"]. A rule with no body was refused before the reasoner (its body
   has no pattern outside Not), so no database holds another meaning of it *)
let is_reasoner (v : Store.view) r =
  r.where = [] && r.ranges = [] && r.vars = 0
  &&
  match r.head with
  | Give { e = Query.Thing _; p; v = Query.Val (Value.Text "el") } -> (
    match Schema.find v.schema p with Some d -> d.name = "dl/Reasoner" && d.typ = Value.Ttext | None -> false)
  | _ -> false

(* ---- checks, when a rule is written ---- *)

let pattern_vars (q : Query.pattern) =
  List.filter_map (function Query.Var k -> Some k | _ -> None) [ q.e; q.v ] @ (if q.p < 0 then [ pvar q.p ] else [])

let has_var_prop r =
  List.exists (fun (q : Query.pattern) -> q.p < 0) r.where || match r.head with Give h -> h.p < 0 | Never -> false

exception Bad of string

(* the variables' types, by the questions' rule (a variable has one type, from the patterns it appears in), a
   property variable a link; None for a variable that appears only as the value of patterns with a variable property
   (its type is the property's, at each instance) *)
let static_types (v : Store.view) r =
  let ty = Array.make (max 1 r.vars) None in
  let set x t =
    if x < 0 || x >= r.vars then raise (Bad (Printf.sprintf "variable %d out of range" x));
    match ty.(x) with
    | None -> ty.(x) <- Some t
    | Some t' -> if t' <> t then raise (Bad (Printf.sprintf "variable %d is both a %s and a %s" x (Value.typ_name t') (Value.typ_name t)))
  in
  List.iter
    (fun (q : Query.pattern) ->
      (* a Bind's and an error's variables have the type of each value they hold, none of their own *)
      if q.p >= 0 && is_expr q.p && not (is_optional q.p) then ()
      else begin
        (match q.e with Query.Var x -> set x Value.Tlink | _ -> ());
        if q.p < 0 then set (pvar q.p) Value.Tlink
        else
          let p = base_prop q.p in
          match q.v, Schema.find v.schema p with
          | Query.Var x, Some d -> set x d.typ
          | Query.Var _, None -> raise (Bad (Printf.sprintf "no property %d" p))
          | _ -> ()
      end)
    r.where;
  ty

let[@inline never] check (v : Store.view) r =
  let bad fmt = Printf.ksprintf (fun s -> raise (Parse (Printf.sprintf "rule %s: %s" r.name s))) fmt in
  try
    if r.vars < 0 || r.vars > 64 then bad "%d variables (at most 64)" r.vars;
    List.iter
      (fun (q : Query.pattern) ->
        if is_absent q.p then (if fst (absent_of q.p) >= max_nots then bad "at most %d Nots" max_nots)
        else if is_agg q.p then bad "an aggregate is for its head, not for a pattern of its body")
      r.where;
    let sh = split r in
    let pos = sh.pos in
    if pos.where = [] && not (is_reasoner v r) then bad "its body has no pattern outside Not";
    let all = pos.where @ List.concat_map Array.to_list (Array.to_list sh.nots) in
    let seen = Array.make r.vars false in
    List.iter
      (fun (q : Query.pattern) ->
        List.iter (fun k -> if k < 0 || k >= r.vars then bad "variable ?%d out of range" k else seen.(k) <- true) (pattern_vars q);
        (match q.e with Query.Val _ -> bad "the thing of a pattern is a variable or a thing" | _ -> ());
        if q.p >= 0 && Schema.find v.schema (base_prop q.p) = None then bad "no property %d" (base_prop q.p))
      all;
    (* a template: one list pattern, its value the member variable, which other patterns name and the head does not *)
    (match List.filter (fun (q : Query.pattern) -> is_every q.p) pos.where with
     | [] -> ()
     | [ t ] -> (
       if sh.nots <> [||] || sh.agg <> None then bad "a template (every) takes no Not, no aggregate and no Over";
       match t.v with
       | Query.Var m ->
         let names (q : Query.pattern) = q.e = Query.Var m || q.v = Query.Var m || q.p = prop_var m in
         if not (List.exists (fun (q : Query.pattern) -> q != t && names q) pos.where) then
           bad "the member ?%d of every [..] is in no other pattern" m;
         (match pos.head with
          | Give h -> if names h then bad "the member ?%d of every [..] is in its head: each member is a copy of the patterns" m
          | Never -> ());
         if t.e = Query.Var m then bad "every [..] lists the values of a thing, not of itself"
       | _ -> bad "the value of every [..] is a variable: the member")
     | _ -> bad "one every [..] a rule");
    (* Bind, Test, Optional and Errors: the variables an Optional, a Bind and its error give are their own (in no
       other pattern and no Not), an expression reads only variables given before it (the patterns', the Optionals',
       the Binds' before it), and the rule reads and gives constant properties, with no template, aggregate or
       equality *)
    let optv = Array.make (max 1 r.vars) false and comp = Array.make (max 1 r.vars) false in
    if has_exprs r then begin
      let posv = Array.make r.vars false in
      List.iter (fun (q : Query.pattern) -> List.iter (fun k -> if k >= 0 && k < r.vars then posv.(k) <- true) (pattern_vars q)) pos.where;
      let nots_v = Array.make r.vars false in
      Array.iter (Array.iter (fun (q : Query.pattern) -> List.iter (fun k -> if k >= 0 && k < r.vars then nots_v.(k) <- true) (pattern_vars q))) sh.nots;
      if has_var_prop r then bad "a rule with Bind, Test, Optional or Errors reads and gives constant properties only";
      (match sh.agg with Some (#agg) -> bad "an aggregate (sum, count, min, max) takes no Bind, Test, Optional or Errors: Over does" | _ -> ());
      if List.exists (fun (q : Query.pattern) -> is_every q.p) pos.where then bad "a template (every) takes no Bind, Test, Optional or Errors";
      (match pos.head with Give h when h.p = Schema.p_same -> bad "a rule that makes things the same takes no Bind, Test, Optional or Errors" | _ -> ());
      if List.exists (fun (q : Query.pattern) -> is_twin q.p || is_over_mark q.p || is_env_mark q.p) r.where then bad "a pattern of the engine's own (a variant's mark)";
      let opts = List.filter (fun (q : Query.pattern) -> is_optional q.p) r.where in
      if List.length opts > max_optionals then bad "at most %d Optionals" max_optionals;
      let own x what = if x < 0 || x >= r.vars then bad "variable ?%d out of range" x else if posv.(x) || nots_v.(x) || optv.(x) || comp.(x) then bad "?%d of %s is its own: in no other pattern, Bind or Not" x what in
      List.iter
        (fun (q : Query.pattern) ->
          let p = optional_of q.p in
          (match Schema.find v.schema p with None -> bad "no property %d" p | Some _ -> ());
          if Schema.is_system p then bad "an Optional reads no cepheus/ property";
          (* its thing: a pattern's variable, or an earlier Optional's (Blank when that one is: so is this one) *)
          (match q.e with
           | Query.Var x -> if x < 0 || x >= r.vars || not (posv.(x) || optv.(x)) then bad "the thing ?%d of an Optional is in no pattern outside Not, nor an earlier Optional's value" x
           | Thing _ -> ()
           | Val _ -> bad "the thing of a pattern is a variable or a thing");
          match q.v with
          | Query.Var y -> own y "an Optional"; optv.(y) <- true; seen.(y) <- true
          | _ -> bad "the value of an Optional is a variable")
        opts;
      let avail x = x >= 0 && x < r.vars && (posv.(x) || optv.(x) || comp.(x)) in
      List.iter
        (fun (q : Query.pattern) ->
          if is_bind q.p || is_test q.p then begin
            let e = match q.v with Query.Val (Value.Text s) -> (match Expr.of_text s with Ok e -> e | Error m -> bad "its expression: %s" m) | _ -> bad "an expression is a text" in
            List.iter (fun x -> if not (avail x) then bad "?%d is read by an expression before anything gives it" x) (Expr.vars e);
            if is_bind q.p then begin
              (match q.e with Query.Var x -> own x "a Bind"; comp.(x) <- true; seen.(x) <- true | _ -> bad "a Bind gives a variable");
              let k = bind_error q.p in
              if k >= 0 then (own k "a Bind's error"; comp.(k) <- true; seen.(k) <- true)
            end
          end)
        r.where;
      Array.iteri (fun x n -> if n && (comp.(x) || optv.(x)) then bad "a Not reads no variable of a Bind or an Optional (?%d)" x) nots_v;
      match List.filter (fun (q : Query.pattern) -> is_errors q.p) r.where with
      | [] -> ()
      | [ q ] -> (
        let ep = errors_of q.p in
        (match Schema.find v.schema ep with
         | Some d when d.typ = Value.Ttext && d.many && not (Schema.is_system ep) -> ()
         | Some d -> bad "Errors goes to a property of many Texts (the errors' codes), not %s" d.name
         | None -> bad "no property %d for Errors" ep);
        match pos.head with
        | Never -> bad "a constraint (give never) has no Errors: an error is no instance of it"
        | Give h -> if h.p = ep then bad "Errors goes to another property than its head's")
      | _ -> bad "one Errors a rule"
    end;
    Array.iteri (fun k s -> if not s then bad "variable ?%d appears in no pattern of the body" k) seen;
    if List.exists (fun (q : Query.pattern) -> base_prop q.p = Schema.p_same) all then
      bad "cepheus/same is read through the classes of equal things, not by a rule's pattern";
    (* a Not: 1 to 4 patterns; a variable in no positive pattern is the own of one Not *)
    Array.iter (fun ps -> if Array.length ps > 4 then bad "a Not takes 1 to 4 patterns, not %d" (Array.length ps)) sh.nots;
    let owner = Array.make r.vars (-1) in
    Array.iteri
      (fun k own ->
        List.iter (fun x -> if owner.(x) >= 0 && owner.(x) <> k then bad "?%d is in no pattern outside Not: it may be the own of one Not only" x else owner.(x) <- k) own)
      sh.own;
    let outer x = x >= 0 && x < r.vars && owner.(x) < 0 in
    (* a variable property is bound by a positive pattern whose property is a constant: no pattern scans every fact *)
    let bound_by_const k =
      List.exists (fun (q : Query.pattern) -> q.p >= 0 && (q.e = Query.Var k || q.v = Query.Var k)) pos.where
    in
    List.iter
      (fun (q : Query.pattern) ->
        if q.p < 0 && not (bound_by_const (pvar q.p)) then
          bad "the property ?%d is bound by no pattern whose property is a constant" (pvar q.p))
      pos.where;
    let sty = match static_types v r with t -> t | exception Bad m -> bad "%s" m in
    List.iter
      (fun (x, lo, hi) ->
        if x >= 0 && x < r.vars && (optv.(x) || comp.(x)) then bad "a range is on a variable of a pattern, not of an Optional or a Bind (?%d)" x;
        match if x < 0 || x >= r.vars then None else sty.(x) with
        | Some t when Value.inline t ->
          if not (Value.has_type t lo && Value.has_type t hi) then bad "the bounds of ?%d are not of its type" x
        | _ -> bad "a range needs an int, date or money variable")
      r.ranges;
    List.iter
      (fun (q : Query.pattern) ->
        match q.v, (if q.p >= 0 then Schema.find v.schema q.p else None) with
        | Val x, Some d when not (Value.has_type d.typ x) -> bad "%s is not a %s" (Value.to_string x) (Value.typ_name d.typ)
        | _ -> ())
      all;
    (match pos.head with
     | Never -> ()
     | Give q ->
       (* a variable head property: its type, and that it is no cepheus/ property, are checked at each fact derived *)
       let d =
         if q.p < 0 then begin
           if not (bound_by_const (pvar q.p)) then
             bad "the property ?%d of its head is bound by no pattern whose property is a constant" (pvar q.p);
           None
         end
         else match Schema.find v.schema q.p with Some d -> Some d | None -> bad "no property %d in its head" q.p
       in
       if q.p >= 0 && Schema.is_system q.p && q.p <> Schema.p_same then bad "its head gives a cepheus/ property";
       (* an equality: [x cepheus/same y] makes x and y one thing (the engine's classes of equal things, Reason) *)
       if q.p = Schema.p_same && (sh.nots <> [||] || sh.agg <> None) then bad "a rule that makes things the same takes no Not and no aggregate";
       (* the head's variables are bound by the body's positive patterns (range restriction); Over's value is a
          variable of the body, an Optional's or a Bind's too *)
       let hq = if sh.agg = Some `Over then { q with v = Query.Val (Value.Int 0) } else q in
       List.iter (fun k -> if k >= 0 && k < r.vars && not (outer k) then bad "?%d of its head is in no pattern outside Not" k) (pattern_vars hq);
       (match q.e with
        | Query.Var k ->
          (* a variable without a type of its own is checked a thing at each fact derived *)
          if k < 0 || k >= r.vars then bad "variable ?%d out of range" k
          else if optv.(k) || comp.(k) then bad "the thing of its head is a variable of a pattern, not of an Optional or a Bind (?%d)" k
          else (match sty.(k) with Some Value.Tlink | None -> () | Some _ -> bad "?%d is not a thing" k)
        | Thing t -> if t < Schema.first_thing then bad "its head's thing #%d is not an ordinary thing" t
        | Val _ -> bad "the thing of its head is a variable or a thing");
       match sh.agg, d with
       | Some `Over, Some d -> (
         (* Over: one value a thing, a LAMBDA of one parameter over the group's values of ?x *)
         if d.many then bad "%s takes many values: Over gives a property that takes one" d.name;
         (match q.v with Query.Var k when k >= 0 && k < r.vars -> () | _ -> bad "Over takes a variable of the body");
         match r.head with
         | Give h -> (
           match h.v with
           | Query.Val (Value.Text f) -> (
             match Expr.of_text f with
             | Ok (Expr.Lambda ([ _ ], _) as e) -> if Expr.vars e <> [] then bad "Over's function reads no variable of the rule: its parameter is the group's values"
             | Ok _ -> bad "Over takes a LAMBDA of one parameter, the group's values"
             | Error m -> bad "its function: %s" m)
           | _ -> bad "Over takes a LAMBDA of one parameter, the group's values")
         | Never -> ())
       | Some (#agg as f), Some d -> (
         (* an aggregate: one value a thing, of the aggregated variable's type (count: an int) *)
         if d.many then bad "%s takes many values: an aggregate gives a property that takes one" d.name;
         match f, q.v with
         | `Count, Query.Val (Value.Int 0) -> if d.typ <> Value.Tint then bad "count gives an int, and %s takes a %s" d.name (Value.typ_name d.typ)
         | `Count, _ -> bad "count counts the answers: its value is i0"
         | (`Sum | `Min | `Max), Query.Var k when k >= 0 && k < r.vars -> (
           match sty.(k), f with
           | Some ((Value.Tint | Value.Tmoney _) as t), `Sum | Some ((Value.Tint | Value.Tdate | Value.Tmoney _) as t), (`Min | `Max) ->
             if t <> d.typ then bad "?%d is a %s, %s takes a %s" k (Value.typ_name t) d.name (Value.typ_name d.typ)
           | Some t, _ -> bad "%s of a %s: sum is for ints and money, min and max for ints, dates and money" (agg_name f) (Value.typ_name t)
           | None, _ -> bad "%s of ?%d, which has no type of its own" (agg_name f) k)
         | _, _ -> bad "%s takes a variable of the body" (agg_name f))
       | Some _, None -> bad "an aggregate gives a constant property"
       | None, None -> (match q.v with Query.Var k when k < 0 || k >= r.vars -> bad "variable ?%d out of range" k | _ -> ())
       | None, Some d -> (
         match q.v with
         | Query.Var k ->
           if k < 0 || k >= r.vars then bad "variable ?%d out of range" k
           else (
             match sty.(k) with
             | Some t when t <> d.typ -> bad "?%d is a %s, %s takes a %s" k (Value.typ_name t) d.name (Value.typ_name d.typ)
             | _ -> ())
         | Thing t -> if d.typ <> Value.Tlink then bad "%s takes a %s, not a thing" d.name (Value.typ_name d.typ) else ignore t
         | Val x -> if not (Value.has_type d.typ x) then bad "%s is not a %s" (Value.to_string x) (Value.typ_name d.typ)));
    Ok ()
  with Parse m -> Error m

(* ---- the rules above the EL reasoner ----
   The reasoner (dl/el) is a stratum of its own: the rules that read its facts run after it. A rule is above it when a
   pattern names one of its outputs ([out p]), or a property a rule above it gives (a pattern whose property is a
   variable counts for neither: it reads every property, as the rules of OWL 2 RL do, and stays below). [upper]
   gives, for each rule, the output it reads (directly, or the first one reached through other rules), or [None]: a
   walk from the rules that read an output, through the rules that read what each gives (indexed by property), so in
   time linear in the rules' patterns. *)
let upper ~(out : int -> bool) (rules : t array) =
  let n = Array.length rules in
  let reads = Array.make n None in
  let props (r : t) = List.filter_map (fun (a : Query.pattern) -> let p = base_prop a.p in if p >= 0 then Some p else None) r.where in
  let readers = Hashtbl.create 16 and next = Queue.create () in
  Array.iteri
    (fun i r ->
      let ps = List.sort_uniq compare (props r) in
      List.iter (fun p -> Hashtbl.add readers p i) ps;
      match List.find_opt out (props r) with Some o -> reads.(i) <- Some o; Queue.add i next | None -> ())
    rules;
  while not (Queue.is_empty next) do
    let j = Queue.pop next in
    match reads.(j), rules.(j).head with
    | Some o, Give h when h.p >= 0 -> List.iter (fun i -> if reads.(i) = None then (reads.(i) <- Some o; Queue.add i next)) (List.rev (Hashtbl.find_all readers h.p))
    | _ -> ()
  done;
  reads

(* ---- strata (Apt, Blair, Walker 1988), at the level of a property refined by a constant value ----
   A node is (property, value word), -1 for any: a pattern [x, Type, Invoice] is the node (Type, Invoice), so that a
   Not over one class may depend on another class without a false cycle. Rule j depends on rule i when i's head
   matches a pattern of j: positively, or negatively when the pattern is in a Not of j or j is an aggregate (its value
   needs its body complete). Rules whose heads match each other give one property: they are one predicate, in one
   stratum. Constraints read the state after every stratum and are in none. The rule set is stratified when no cycle
   of these dependencies holds a negative one (Tarjan's strong components, 1972); a rule's stratum is the largest
   number of negative dependencies on a path to it, so that rules without Not and aggregates are all in stratum 0. *)

let node_word (t : Query.term) =
  match t with
  | Query.Val (Value.Int n | Date n | Money n | Link n) -> n
  | Val (Bool b) -> if b then 1 else 0
  | Thing c -> c
  | Val (Text _ | Float _) | Var _ -> -1

let node (q : Query.pattern) = (if q.p < 0 then -1 else q.p), node_word q.v

let node_match (p, w) (p', w') = (p < 0 || p' < 0 || p = p') && (w < 0 || w' < 0 || w = w')

let[@inline never] strata (v : Store.view) (rules : t array) =
  let n = Array.length rules in
  let sh = Array.map split rules in
  (* a head whose property is a variable may give any fact: it matches every head, and they are one stratum *)
  let head_node i = match sh.(i).pos.head with Give h -> Some (if sh.(i).agg <> None || h.p < 0 then (h.p, -1) else node h) | Never -> None in
  let heads = Array.init n head_node in
  (* edges i -> j, negative or not *)
  let adj = Array.make n [] in
  let edge i j neg = adj.(i) <- (j, neg) :: adj.(i) in
  for i = 0 to n - 1 do
    match heads.(i) with
    | None -> ()
    | Some hi ->
      for j = 0 to n - 1 do
        match heads.(j) with
        | None -> ()
        | Some hj ->
          let agg = sh.(j).agg <> None in
          let pos = List.exists (fun q -> node_match hi (node q)) sh.(j).pos.where in
          let neg = Array.exists (Array.exists (fun q -> node_match hi (node q))) sh.(j).nots in
          if neg || (pos && agg) then edge i j true else if pos then edge i j false;
          if i <> j && node_match hi hj then edge i j false
      done
  done;
  (* Tarjan's strong components *)
  let index = Array.make n (-1) and low = Array.make n 0 and on = Array.make n false and comp = Array.make n (-1) in
  let stack = ref [] and next = ref 0 and ncomp = ref 0 in
  let rec visit i =
    index.(i) <- !next;
    low.(i) <- !next;
    incr next;
    stack := i :: !stack;
    on.(i) <- true;
    List.iter
      (fun (j, _) ->
        if index.(j) < 0 then (visit j; low.(i) <- min low.(i) low.(j)) else if on.(j) then low.(i) <- min low.(i) index.(j))
      adj.(i);
    if low.(i) = index.(i) then begin
      let rec pop () =
        match !stack with
        | j :: rest -> stack := rest; on.(j) <- false; comp.(j) <- !ncomp; if j <> i then pop ()
        | [] -> ()
      in
      pop ();
      incr ncomp
    end
  in
  for i = 0 to n - 1 do if heads.(i) <> None && index.(i) < 0 then visit i done;
  (* a negative edge inside a component: the cycle named, from the rule that reads under Not back to it *)
  let cycle = ref None in
  (* a rule that reads its own head under Not first: the shortest cycle *)
  for i = 0 to n - 1 do
    List.iter (fun (j, neg) -> if neg && !cycle = None && i = j then cycle := Some (i, j)) adj.(i)
  done;
  for i = 0 to n - 1 do
    List.iter (fun (j, neg) -> if neg && !cycle = None && comp.(i) = comp.(j) then cycle := Some (i, j)) adj.(i)
  done;
  match !cycle with
  | Some (i, j) ->
    (* a path j ->* i inside the component, by breadth *)
    let from = Array.make n (-1) in
    let q = Queue.create () in
    Queue.add j q;
    from.(j) <- j;
    while from.(i) < 0 && not (Queue.is_empty q) do
      let x = Queue.pop q in
      List.iter (fun (y, _) -> if comp.(y) = comp.(i) && from.(y) < 0 then (from.(y) <- x; Queue.add y q)) adj.(x)
    done;
    let rec path x acc = if x = j then j :: acc else path from.(x) (x :: acc) in
    let names = List.map (fun k -> rules.(k).name) (if i = j then [ j ] else path i []) in
    let pname = match heads.(i) with Some (p, _) when p >= 0 -> (match Schema.find v.schema p with Some d -> d.name | None -> string_of_int p) | _ -> "a property" in
    let what, word = if sh.(j).agg <> None && not (Array.exists (Array.exists (fun q -> node_match (Option.get heads.(i)) (node q))) sh.(j).nots) then "aggregate", kind_name (Option.get sh.(j).agg) else "absence", "not" in
    Error
      (Printf.sprintf "rule %s: %s depends on its own %s (%s -> %s %s)" rules.(j).name pname what (String.concat " -> " names) word
         rules.(j).name)
  | None ->
    (* the components in topological order: Tarjan numbers a component after every component it reaches *)
    let cs = Array.make !ncomp 0 in
    let members = Array.make !ncomp [] in
    Array.iteri (fun i c -> if c >= 0 then members.(c) <- i :: members.(c)) comp;
    for c = !ncomp - 1 downto 0 do
      List.iter
        (fun i -> List.iter (fun (j, neg) -> if comp.(j) <> c then cs.(comp.(j)) <- max cs.(comp.(j)) (cs.(c) + if neg then 1 else 0)) adj.(i))
        members.(c)
    done;
    Ok (Array.init n (fun i -> if comp.(i) < 0 then 0 else cs.(comp.(i))))

(* ---- rules with expressions, as the engine runs them ----
   The error link (errors propagate through the error link of the property read): a property P that a rule gives
   with Errors E has E as its link, and a pattern that reads P of a thing whose E holds a code reads that error. The
   links are the rule set's: a property thing takes only cepheus/ properties, every number below 16 is one already,
   and first_prop stays 16. A rule's Errors property is its own (Resolve), so that the code read is that rule's. *)
let error_links (rules : t list) =
  let h = Hashtbl.create 8 in
  List.iter
    (fun r ->
      match r.head, List.find_opt (fun (q : Query.pattern) -> is_errors q.p) r.where with
      | Give g, Some q when g.p >= 0 && not (is_agg g.p) ->
        let e = errors_of q.p and p = head_prop g.p in
        let l = Option.value (Hashtbl.find_opt h p) ~default:[] in
        if not (List.mem e l) then Hashtbl.replace h p (l @ [ e ])
      | _ -> ())
    rules;
  fun p -> Option.value (Hashtbl.find_opt h p) ~default:[]

(* An Optional's chain: the earlier Optionals whose values lead to its thing, the first first (an Optional's thing may be
   an earlier one's value: [o lines l] then [l amount a]) *)
let chain (opts : Query.pattern list) (o : Query.pattern) =
  let rec up (q : Query.pattern) acc =
    match List.find_opt (fun (o' : Query.pattern) -> o' != q && Query.Var (match o'.v with Query.Var y -> y | _ -> -1) = q.e) opts with
    | Some parent when not (List.memq parent acc) -> up parent (parent :: acc)
    | _ -> acc
  in
  up o []

(* An Over rule as the plain rules the engine runs, under its name, each with its mark (Reason's [over]): the rule
   itself (its patterns and Nots give its groups' answers; its Optionals, Binds and Tests are read from it, row by
   row, as its group is computed whole); for each Optional, a watcher reading it (and its chain) as a pattern, and
   one for each of its property's error links, so that a change of them reaches the group; for each pattern whose
   property has an error link, that pattern read on the link, the code a row error; with Errors, one giving them
   that reads all the others read (so that the strata see who gives them, at the stratum of the highest of the
   others). All at the stratum of the highest of them (Reason). *)
let over_variants ~(links : int -> int list) ~env ~steps r =
  match r.head with
  | Never -> [ r ]
  | Give h ->
    let mark role = { Query.e = Thing 0; p = over_mark; v = Val (Value.Int role) } in
    let plain (q : Query.pattern) = not (is_absent q.p || is_expr q.p) in
    let pos = List.filter plain r.where in
    let nots = List.filter (fun (q : Query.pattern) -> is_absent q.p) r.where in
    let opts = List.filter_map (fun (q : Query.pattern) -> if is_optional q.p then Some { q with p = optional_of q.p } else None) r.where in
    let errs = List.find_map (fun (q : Query.pattern) -> if is_errors q.p then Some (errors_of q.p) else None) r.where in
    let x, _ = over_of h.p and c = r.vars in
    let bound_in where y = List.exists (fun (q : Query.pattern) -> q.e = Query.Var y || q.v = Query.Var y) where in
    let in_nots y = List.exists (fun (q : Query.pattern) -> List.mem y (pattern_vars q)) nots in
    let ranges where = List.filter (fun (y, _, _) -> bound_in where y || in_nots y) r.ranges in
    let main = { r with where = r.where @ [ env_mark_of r env steps; mark (-1) ] } in
    let err =
      match errs with
      | None -> []
      | Some ep ->
        let n = ref c in
        let fresh (q : Query.pattern) le = let y = !n in incr n; { q with p = le; v = Var y } in
        let reads = opts @ List.concat_map (fun (q : Query.pattern) -> List.map (fresh q) (links q.p)) (pos @ opts) in
        let where = pos @ reads @ nots in
        [ { r with vars = !n; where = where @ [ mark (-2) ]; ranges = ranges where; head = Give { h with p = over_base + (x lsl 16) + ep } } ]
    in
    let watch =
      List.concat_map
        (fun (o : Query.pattern) ->
          let w = pos @ chain opts o in
          { r with where = w @ [ o; mark (-3) ]; ranges = ranges (w @ [ o ]) }
          :: List.map (fun le -> let w = w @ [ { o with p = le; v = Var c } ] in { r with vars = c + 1; where = w @ [ mark (-3) ]; ranges = ranges w }) (links o.p))
        opts
    in
    let link =
      List.concat
        (List.mapi
           (fun i (q : Query.pattern) ->
             List.map
               (fun le ->
                 let w = List.mapi (fun j (a : Query.pattern) -> if j = i then { a with p = le; v = Var c } else a) pos in
                 { r with vars = c + 1; where = w @ nots @ [ mark c ]; ranges = ranges w })
               (links q.p))
           pos)
    in
    (main :: err) @ watch @ link

(* A rule with expressions as the plain rules the engine runs, all under the rule's name (and its rule thing):
   - one a subset of its Optionals present (bit i the i-th; an Optional present only with its chain): its patterns,
     the present Optionals as patterns, each absent one whose thing is bound a Not of its own (its value the Not's
     own, so Blank in the expressions) and a Not for each error link of its property (an error read is no absence),
     then its Binds and Tests. This main variant gives the head, unless its value is an absent Optional's (a Blank
     gives no fact). With Errors and a Bind or a Test, the error twin beside it gives [subject, E, code] for each row
     whose computation fails, the main head as its mark;
   - with Errors, one a pattern (an Optional's too, with its chain) whose property has an error link: that pattern
     read on the link, the code into the rule's Errors; the other Optionals, the Binds and the Tests left out (a row
     of an error computes nothing). Skipped where the pattern's value variable is the only one to bind the head's
     thing or a Not's outer variable.
   Each variant that computes carries the environment of its formulas ([env_mark_of]: the clock's zone and language,
   its day where the rule calls TODAY, and the steps they may take). An Over rule runs as [over_variants]. The variants are a function of the
   rule, the links and the clock: the same give the same variants (Reason compares the rules of two views by them, so
   that a new day is a change of the rules that call TODAY, a new locale of every rule that computes). A rule without
   expressions is itself. *)
let variants ~(links : int -> int list) ?(env = default_env) ?(steps = Formula_hook.default_steps) r =
  if not (has_exprs r) then [ r ]
  else if is_over_rule r then over_variants ~links ~env ~steps r
  else begin
    let plain (q : Query.pattern) = not (is_absent q.p || is_expr q.p) in
    let pos = List.filter plain r.where in
    let nots = List.filter (fun (q : Query.pattern) -> is_absent q.p) r.where in
    let opts = List.filter_map (fun (q : Query.pattern) -> if is_optional q.p then Some { q with p = optional_of q.p } else None) r.where in
    let comp = List.filter (fun (q : Query.pattern) -> is_bind q.p || is_test q.p) r.where in
    (* the formulas' environment beside them *)
    let comp = if comp = [] then [] else comp @ [ env_mark_of r env steps ] in
    let errs = List.find_map (fun (q : Query.pattern) -> if is_errors q.p then Some (errors_of q.p) else None) r.where in
    let k0 = 1 + List.fold_left (fun m (q : Query.pattern) -> if is_absent q.p then max m (fst (absent_of q.p)) else m) (-1) r.where in
    let hv = match r.head with Give h -> Some h.v | Never -> None in
    let out = ref [] in
    let idx o = let rec f i = function [] -> -1 | o' :: rest -> if o' == o then i else f (i + 1) rest in f 0 opts in
    for mask = 0 to (1 lsl List.length opts) - 1 do
      let on (o : Query.pattern) = mask land (1 lsl idx o) <> 0 in
      (* an Optional present without its chain: no such row *)
      if List.for_all (fun o -> (not (on o)) || List.for_all on (chain opts o)) opts then begin
        let vars = ref r.vars and k = ref k0 and blank = ref false in
        let present = ref [] and gone = ref [] in
        List.iter
          (fun (o : Query.pattern) ->
            if on o then present := o :: !present
            else begin
              (* its thing bound (a pattern's, or a present Optional's): Blank where none, or an error read *)
              if List.for_all on (chain opts o) then begin
                gone := { o with p = absent !k o.p } :: !gone;
                incr k;
                List.iter
                  (fun ep ->
                    gone := { Query.e = o.e; p = absent !k ep; v = Var !vars } :: !gone;
                    incr vars;
                    incr k)
                  (links o.p)
              end;
              if Some o.v = hv then blank := true
            end)
          opts;
        let where = pos @ List.rev !present @ nots @ List.rev !gone @ comp in
        if not !blank then out := { r with vars = !vars; where } :: !out;
        match errs, r.head with
        | Some ep, Give h when comp <> [] ->
          let c = !vars in
          out := { r with vars = c + 1; where = where @ [ { h with p = twin_base + h.p } ]; head = Give { e = h.e; p = ep; v = Var c } } :: !out
        | _ -> ()
      end
    done;
    (match errs, r.head with
     | Some ep, Give h ->
       let c = r.vars in
       let bound_in where x = List.exists (fun (q : Query.pattern) -> q.e = Query.Var x || q.v = Query.Var x) where in
       let in_nots x = List.exists (fun (q : Query.pattern) -> List.mem x (pattern_vars q)) nots in
       let needed = (match h.e with Query.Var x -> [ x ] | _ -> []) @ List.filter (bound_in pos) (List.concat_map pattern_vars nots) in
       let add where =
         if List.for_all (bound_in where) needed then
           out :=
             { r with vars = c + 1; where = where @ nots; ranges = List.filter (fun (x, _, _) -> bound_in where x || in_nots x) r.ranges;
                      head = Give { e = h.e; p = ep; v = Var c } }
             :: !out
       in
       List.iteri
         (fun i (q : Query.pattern) ->
           List.iter (fun le -> add (List.mapi (fun j (a : Query.pattern) -> if j = i then { a with p = le; v = Var c } else a) pos)) (links q.p))
         pos;
       List.iter (fun (o : Query.pattern) -> List.iter (fun le -> add (pos @ chain opts o @ [ { o with p = le; v = Var c } ])) (links o.p)) opts
     | _ -> ());
    List.rev !out
  end

(* the rules as the engine runs them: each one's variants under the rule set's error links *)
let expand (rules : t list) =
  let links = error_links rules in
  List.concat_map (fun r -> variants ~links r) rules

(* the checks of a rule set's variants at Define: Nots enough for each, and no recursion through a Bind (a cycle of
   rules, one of which computes a value: its values could grow without end, as n + 1 does; a spreadsheet refuses a
   circular reference so). The cycle is named, its rules and the properties between them. *)
let[@inline never] check_expanded (v : Store.view) (rules : t array) =
  let n = Array.length rules in
  let sh = Array.map split rules in
  match List.find_opt (fun i -> Array.length sh.(i).nots > max_nots) (List.init n Fun.id) with
  | Some i -> Error (Printf.sprintf "rule %s: its Nots and its absent Optionals' (one more an error link) are more than %d" rules.(i).name max_nots)
  | None ->
    let heads = Array.map (fun (s : shape) -> match s.pos.head with Give h -> Some (if s.agg <> None then (h.p, -1) else node h) | Never -> None) sh in
    let reads j = sh.(j).pos.where @ List.concat_map Array.to_list (Array.to_list sh.(j).nots) in
    let adj =
      Array.init n (fun i ->
          match heads.(i) with
          | None -> []
          | Some hi -> List.filter (fun j -> List.exists (fun q -> node_match hi (node q)) (reads j)) (List.init n Fun.id))
    in
    let binds i = List.exists (fun (q : Query.pattern) -> is_bind q.p) rules.(i).where in
    let pname p = match Schema.find v.schema p with Some d -> d.name | None -> string_of_int p in
    let rec find i =
      if i >= n then Ok ()
      else if not (binds i) then find (i + 1)
      else begin
        (* breadth first from i's successors, back to i *)
        let from = Array.make n (-1) in
        let q = Queue.create () in
        List.iter (fun j -> if from.(j) < 0 then (from.(j) <- i; Queue.add j q)) adj.(i);
        while from.(i) < 0 && not (Queue.is_empty q) do
          let x = Queue.pop q in
          List.iter (fun y -> if from.(y) < 0 then (from.(y) <- x; Queue.add y q)) adj.(x)
        done;
        if from.(i) < 0 then find (i + 1)
        else begin
          let p = ref [ i ] and x = ref from.(i) in
          while !x <> i do p := !x :: !p; x := from.(!x) done;
          let rec text = function
            | a :: (_ :: _ as rest) -> (rules.(a).name :: (match heads.(a) with Some (p, _) when p >= 0 -> [ pname p ] | _ -> [])) @ text rest
            | [ a ] -> [ rules.(a).name ]
            | [] -> []
          in
          Error (Printf.sprintf "cycle through a function: %s" (String.concat " \xe2\x86\x92 " (text (i :: !p))))
        end
      end
    in
    find 0
