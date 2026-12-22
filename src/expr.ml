(* An expression of the formula language (OASIS OpenFormula, ODF 1.3 Part 4, with Excel's LET and LAMBDA), as the
   rules and questions of a database hold it: one canonical S-expression text inside a pattern's Val (Text _), so that
   Rules.t and Query.pattern keep their shapes and an expression is data, journaled with the rule.

   The canonical text, one form a value:
     (NAME arg ...)   a call of a function or an operator: + - * / ^ & = <> < <= > >= NEG % or an OpenFormula name
     ((LAMBDA ...) arg ...)  a call of an expression (its name is "")
     (LAMBDA (x y) body)     a function of its parameters
     ?3               the variable 3 of the rule or question
     "text"           a text in double quotes (a double quote or a backslash in it escaped by a backslash, every
                      other byte as it is)
     i12  f1.5  m2:1050  d1766275200000  #t  #f  @42
                      an Int, a Float (the shortest decimal that reads back the same), a Money (scale:minor units), a
                      Date (milliseconds since 1970, UTC), the Bools, a Link (a thing)
     _                blank (an empty argument, an empty cell)
     x  |odd name|    a name bound by LET or LAMBDA; |..| when it would read as something else (\| and \\ escaped)

   Function names are kept as written; the library's are OpenFormula's English upper case (Formula_hook). *)

type t =
  | Lit of Value.t * Value.typ
  | Blank
  | Var of int
  | Name of string
  | Call of string * t list
  | Lambda of string list * t

(* ---- text ---- *)

let is_sym_char c = not (c = '(' || c = ')' || c = '"' || c = '|' || c = '\\' || c = ' ' || c = '\t' || c = '\n' || c = '\r')

(* the shortest decimal that reads back as the same float *)
let float_text f =
  let rec go p = let s = Printf.sprintf "%.*g" p f in if p >= 17 || float_of_string s = f then s else go (p + 1) in
  go 15

let digits s = s <> "" && String.for_all (fun c -> c >= '0' && c <= '9') s

(* an integer as text writes it: no +, no leading zero, no -0, no 0x/0o/0b, no _ *)
let canon_int s =
  let body = if String.length s > 1 && s.[0] = '-' then String.sub s 1 (String.length s - 1) else s in
  if digits body && (body = "0" && s = "0" || body.[0] <> '0') then int_of_string_opt s else None


(* a bare token that is a literal: its value *)
let literal tok =
  let n = String.length tok in
  if tok = "_" then Some Blank
  else if tok = "#t" then Some (Lit (Bool true, Tbool))
  else if tok = "#f" then Some (Lit (Bool false, Tbool))
  else if n < 2 then None
  else
    let rest = String.sub tok 1 (n - 1) in
    match tok.[0] with
    | '?' -> (match canon_int rest with Some i when i >= 0 -> Some (Var i) | _ -> None)
    | '@' -> Option.map (fun i -> Lit (Link i, Tlink)) (canon_int rest)
    | 'i' -> Option.map (fun i -> Lit (Int i, Tint)) (canon_int rest)
    | 'd' -> Option.map (fun i -> Lit (Date i, Tdate)) (canon_int rest)
    | 'f' -> (
      match float_of_string_opt rest with
      | Some f when float_text f = rest -> Some (Lit (Float f, Tfloat))
      | _ -> None)
    | 'm' -> (
      match String.index_opt rest ':' with
      | Some k -> (
        match canon_int (String.sub rest 0 k), canon_int (String.sub rest (k + 1) (String.length rest - k - 1)) with
        | Some s, Some u when s >= 0 && s <= 18 -> Some (Lit (Money u, Tmoney s))
        | _ -> None)
      | None -> None)
    | _ -> None

(* a name written bare: it reads back as itself *)
let bare s =
  s <> "" && String.for_all is_sym_char s && literal s = None
  && (match s.[0] with '?' | '@' | '#' | '0' .. '9' -> false | _ -> true)

let quote_name b s =
  if bare s then Buffer.add_string b s
  else (
    Buffer.add_char b '|';
    String.iter (fun c -> if c = '|' || c = '\\' then Buffer.add_char b '\\'; Buffer.add_char b c) s;
    Buffer.add_char b '|')

let rec put b = function
  | Blank -> Buffer.add_char b '_'
  | Var i -> Buffer.add_char b '?'; Buffer.add_string b (string_of_int i)
  | Name s -> quote_name b s
  | Lit (v, typ) -> (
    match v, typ with
    | Int i, _ -> Buffer.add_char b 'i'; Buffer.add_string b (string_of_int i)
    | Float f, _ -> Buffer.add_char b 'f'; Buffer.add_string b (float_text f)
    | Bool x, _ -> Buffer.add_string b (if x then "#t" else "#f")
    | Text s, _ ->
      Buffer.add_char b '"';
      String.iter (fun c -> if c = '"' || c = '\\' then Buffer.add_char b '\\'; Buffer.add_char b c) s;
      Buffer.add_char b '"'
    | Date ms, _ -> Buffer.add_char b 'd'; Buffer.add_string b (string_of_int ms)
    | Money u, Tmoney s -> Buffer.add_string b (Printf.sprintf "m%d:%d" s u)
    | Money u, _ -> Buffer.add_string b (Printf.sprintf "m0:%d" u)
    | Link e, _ -> Buffer.add_char b '@'; Buffer.add_string b (string_of_int e))
  | Lambda (params, body) ->
    Buffer.add_string b "(LAMBDA (";
    List.iteri (fun i p -> if i > 0 then Buffer.add_char b ' '; quote_name b p) params;
    Buffer.add_string b ") ";
    put b body;
    Buffer.add_char b ')'
  | Call ("", (Call _ | Lambda _ as f) :: args) ->
    (* a call of an expression in parentheses; any other head is written (|| f ...) *)
    Buffer.add_char b '(';
    put b f;
    List.iter (fun a -> Buffer.add_char b ' '; put b a) args;
    Buffer.add_char b ')'
  | Call (name, args) ->
    Buffer.add_char b '(';
    (* a function named LAMBDA is not LAMBDA's form *)
    if name = "LAMBDA" then Buffer.add_string b "|LAMBDA|" else quote_name b name;
    List.iter (fun a -> Buffer.add_char b ' '; put b a) args;
    Buffer.add_char b ')'

(** The canonical text of an expression. *)
let text e = let b = Buffer.create 64 in put b e; Buffer.contents b

(* ---- reading ---- *)

exception Bad of int * string

(* nesting past this is refused when reading (the evaluator stops at 256) *)
let max_depth = 10_000

(** The expression of a canonical text; an Error names the byte offset where reading stopped. *)
let of_text s =
  let n = String.length s in
  let bad i fmt = Printf.ksprintf (fun m -> raise (Bad (i, m))) fmt in
  let rec skip i = if i < n && (s.[i] = ' ' || s.[i] = '\t' || s.[i] = '\n' || s.[i] = '\r') then skip (i + 1) else i in
  (* a quoted text or name from its opening quote q: its contents, and the offset after it *)
  let quoted i q =
    let b = Buffer.create 16 in
    let rec go j =
      if j >= n then bad j "a %c not closed (it opens at offset %d)" q i
      else if s.[j] = '\\' then (if j + 1 >= n then bad (j + 1) "an escape at the end" else (Buffer.add_char b s.[j + 1]; go (j + 2)))
      else if s.[j] = q then Buffer.contents b, j + 1
      else (Buffer.add_char b s.[j]; go (j + 1))
    in
    go (i + 1)
  in
  let symbol i = let j = ref i in while !j < n && is_sym_char s.[!j] do incr j done; String.sub s i (!j - i), !j in
  let name_at i =
    if i < n && s.[i] = '|' then quoted i '|'
    else
      let tok, j = symbol i in
      if tok = "" then bad i "a name expected" else if bare tok then tok, j else bad i "%S is not a name" tok
  in
  let rec expr d i =
    if d > max_depth then bad i "nested deeper than %d" max_depth;
    let i = skip i in
    if i >= n then bad i "an expression expected at the end"
    else
      match s.[i] with
      | '(' -> call d (i + 1)
      | ')' -> bad i "a ) with no ("
      | '"' -> let t, j = quoted i '"' in Lit (Text t, Ttext), j
      | '|' -> let t, j = quoted i '|' in Name t, j
      | '\\' -> bad i "a \\ outside a text"
      | _ ->
        let tok, j = symbol i in
        match literal tok with
        | Some e -> e, j
        | None -> if bare tok then Name tok, j else bad i "%S reads as nothing" tok
  and args d i acc =
    let i = skip i in
    if i >= n then bad i "a ( not closed"
    else if s.[i] = ')' then List.rev acc, i + 1
    else let a, j = expr (d + 1) i in args d j (a :: acc)
  and call d i =
    let i = skip i in
    if i >= n then bad i "a ( not closed"
    else if s.[i] = '(' then (
      let f, j = expr (d + 1) i in
      let l, k = args d j [] in
      Call ("", f :: l), k)
    else if s.[i] = ')' then bad i "an empty call"
    else
      let name, j = name_at i in
      if name = "LAMBDA" && s.[i] <> '|' then (
        let j = skip j in
        if j >= n || s.[j] <> '(' then bad j "LAMBDA's parameters in parentheses expected";
        let rec params k acc =
          let k = skip k in
          if k >= n then bad k "a ( not closed"
          else if s.[k] = ')' then List.rev acc, k + 1
          else let p, k' = name_at k in params k' (p :: acc)
        in
        let ps, k = params (j + 1) [] in
        let body, k = expr (d + 1) k in
        let k = skip k in
        if k >= n then bad k "a ( not closed" else if s.[k] <> ')' then bad k "LAMBDA takes its parameters and one body";
        Lambda (ps, body), k + 1)
      else
        let l, k = args d j [] in
        Call (name, l), k
  in
  match expr 0 0 with
  | e, i -> let i = skip i in if i < n then Error (Printf.sprintf "offset %d: more after the expression" i) else Ok e
  | exception Bad (i, m) -> Error (Printf.sprintf "offset %d: %s" i m)

(** The variables an expression reads, ascending, each once. *)
let vars e =
  let rec go acc = function
    | Var i -> if List.mem i acc then acc else i :: acc
    | Lit _ | Blank | Name _ -> acc
    | Call (_, l) -> List.fold_left go acc l
    | Lambda (_, b) -> go acc b
  in
  List.sort compare (go [] e)

(* the first function, by its name in upper case, that [is] takes among those a formula calls: a call's name, or a
   name not bound by an enclosing LET or LAMBDA (a function passed by its name); in a LET, each value sees the names
   bound before it, and its result all of them *)
let first_call is (e : t) =
  let take bound g = let u = String.uppercase_ascii g in if g <> "" && (not (List.mem g bound)) && is u then Some u else None in
  let rec go bound = function
    | Call (g, args) -> (
      match take bound g with
      | Some _ as r -> r
      | None -> if String.uppercase_ascii g = "LET" then let_ bound args else List.find_map (go bound) args)
    | Lambda (ps, b) -> go (ps @ bound) b
    | Name n -> take bound n
    | Lit _ | Blank | Var _ -> None
  and let_ bound = function
    | Name x :: v :: (_ :: _ as rest) -> (match go bound v with Some _ as r -> r | None -> let_ (x :: bound) rest)
    | l -> List.find_map (go bound) l
  in
  go [] e
