(* SPARQL 1.1's grammar (Query Language, section 19.8; Update, section 19), by recursive descent over the tokens of
   section 19.8's terminals. Prefixed names and relative IRIs are resolved here (BASE, PREFIX; RFC 3986's
   resolution); a blank node of a WHERE becomes a variable no query can name ("_:" ^ label, "_:a" ^ n for [ ]). What
   the grammar's notes forbid and the algebra's translation finds (a variable bound twice, a projection of an ungrouped
   variable) is Sparql_alg's. Errors: [Syntax (line, column, message)]. *)

open Sparql_ast
module S = Sparql_term
module T = Cepheus_rdf_base.Rdf_term

exception Syntax of int * int * string

(* ---- limits: a query is text from anyone ---- *)
let max_depth = ref 256  (* nested groups, expressions, paths, collections *)
let max_path_steps = ref 1000  (* the steps of a sequence path, the alternatives of a path *)
let max_triples = ref 10_000  (* the triple patterns of a query *)

type tok =
  | IRI of string
  | PNAME of string * string
  | BNODE of string
  | VAR of string
  | LANGTAG of string
  | INT of string
  | DEC of string
  | DBL of string
  | STR of string
  | NIL
  | ANON
  | KW of string  (* a bare word, in capitals: SELECT, A (the keyword 'a' is "a") ... *)
  | P of string
  | EOF

type st = {
  src : string;
  mutable pos : int;
  mutable tok : tok;
  mutable tstart : int;  (* where the current token starts *)
  mutable tend : int;
  mutable base : string;
  mutable prefixes : (string * string) list;
  mutable anon : int;
  mutable depth : int;
  (* blank node labels: the basic graph pattern each was used in (a label in two is an error), and whether blank
     nodes may be used here (not in DELETE) *)
  mutable bgp : int;
  mutable next_bgp : int;
  labels : (string, int) Hashtbl.t;
  mutable no_bnodes : string option;
  mutable no_vars : string option;
  mutable in_template : bool;  (* blank nodes stay blank nodes (CONSTRUCT, INSERT, DELETE templates) *)
  mutable ntriples : int;  (* the triple patterns read so far *)
}

let line_col s pos =
  let l = ref 1 and c = ref 1 in
  for i = 0 to min (String.length s - 1) (pos - 1) do
    if s.[i] = '\n' then (incr l; c := 1) else if Char.code s.[i] land 0xC0 <> 0x80 then incr c
  done;
  !l, !c

let fail_at st pos fmt = Printf.ksprintf (fun m -> let l, c = line_col st.src pos in raise (Syntax (l, c, m))) fmt
let fail st fmt = fail_at st st.tstart fmt

(* ---- the lexer ---- *)

let is_name_start c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || Char.code c >= 0x80
let is_name_char c = is_name_start c || c = '_' || c = '-' || (c >= '0' && c <= '9')
let is_digit c = c >= '0' && c <= '9'
let is_hex c = is_digit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

let rec skip_ws st =
  let n = String.length st.src in
  while st.pos < n && (match st.src.[st.pos] with ' ' | '\t' | '\n' | '\r' -> true | _ -> false) do st.pos <- st.pos + 1 done;
  if st.pos < n && st.src.[st.pos] = '#' then begin
    while st.pos < n && st.src.[st.pos] <> '\n' && st.src.[st.pos] <> '\r' do st.pos <- st.pos + 1 done;
    skip_ws st
  end

(* \uXXXX and \UXXXXXXXX at i: (code point, length) *)
let uchar st i =
  let n = String.length st.src in
  let k = if st.src.[i + 1] = 'u' then 4 else 8 in
  if i + 2 + k > n then fail_at st i "a \\u escape cut short";
  let h = String.sub st.src (i + 2) k in
  if not (String.for_all is_hex h) then fail_at st i "a \\u escape of other than hexadecimal digits";
  let c = int_of_string ("0x" ^ h) in
  if (c >= 0xD800 && c <= 0xDFFF) || c > 0x10FFFF then fail_at st i "a \\u escape of no character";
  c, 2 + k

let lex_iri st =
  (* '<' at st.pos: an IRIREF, or None (then it is '<' or '<=') *)
  let n = String.length st.src in
  let b = Buffer.create 32 in
  let rec go i =
    if i >= n then None
    else
      match st.src.[i] with
      | '>' -> Some (Buffer.contents b, i + 1)
      | '<' | '"' | '{' | '}' | '|' | '^' | '`' | '\000' .. ' ' -> None
      | '\\' ->
        if i + 1 < n && (st.src.[i + 1] = 'u' || st.src.[i + 1] = 'U') then (let c, k = uchar st i in T.add_utf8 b c; go (i + k)) else None
      | c -> Buffer.add_char b c; go (i + 1)
  in
  go (st.pos + 1)

let lex_string st q =
  let n = String.length st.src in
  let long = st.pos + 2 < n && st.src.[st.pos + 1] = q && st.src.[st.pos + 2] = q in
  let b = Buffer.create 32 in
  let rec go i =
    if i >= n then fail_at st st.pos "a string not closed"
    else
      let c = st.src.[i] in
      if c = q && ((not long) || (i + 2 < n && st.src.[i + 1] = q && st.src.[i + 2] = q)) then i + if long then 3 else 1
      else if c = '\\' then begin
        if i + 1 >= n then fail_at st i "a string not closed";
        match st.src.[i + 1] with
        | 't' -> Buffer.add_char b '\t'; go (i + 2)
        | 'b' -> Buffer.add_char b '\b'; go (i + 2)
        | 'n' -> Buffer.add_char b '\n'; go (i + 2)
        | 'r' -> Buffer.add_char b '\r'; go (i + 2)
        | 'f' -> Buffer.add_char b '\012'; go (i + 2)
        | '"' -> Buffer.add_char b '"'; go (i + 2)
        | '\'' -> Buffer.add_char b '\''; go (i + 2)
        | '\\' -> Buffer.add_char b '\\'; go (i + 2)
        | 'u' | 'U' -> let cp, k = uchar st i in T.add_utf8 b cp; go (i + k)
        | _ -> fail_at st i "an escape \\%c a string may not hold" st.src.[i + 1]
      end
      else if (not long) && (c = '\n' || c = '\r') then fail_at st i "a line break in a short string"
      else (Buffer.add_char b c; go (i + 1))
  in
  let e = go (st.pos + if long then 3 else 1) in
  let s = Buffer.contents b in
  if T.bad_utf8 s >= 0 then fail_at st st.pos "a string that is not UTF-8";
  st.pos <- e;
  STR s

(* PN_LOCAL from i (after the ':'): its text with the escapes of PLX's '\' undone, and where it ends (after its last
   character that may end it: not '.') *)
let lex_local st i =
  let n = String.length st.src in
  let b = Buffer.create 16 in
  let last_len = ref 0 and last_pos = ref i in
  let keep j = last_len := Buffer.length b; last_pos := j in
  let rec go i first =
    if i < n then begin
      let c = st.src.[i] in
      if (is_name_char c || c = ':') && not (first && c = '-') then (Buffer.add_char b c; keep (i + 1); go (i + 1) false)
      else if c = '.' && not first then (Buffer.add_char b c; go (i + 1) false)
      else if c = '%' && i + 2 < n && is_hex st.src.[i + 1] && is_hex st.src.[i + 2] then (Buffer.add_string b (String.sub st.src i 3); keep (i + 3); go (i + 3) false)
      else if c = '\\' && i + 1 < n && String.contains "_~.-!$&'()*+,;=/?#@%" st.src.[i + 1] then (Buffer.add_char b st.src.[i + 1]; keep (i + 2); go (i + 2) false)
    end
  in
  go i true;
  String.sub (Buffer.contents b) 0 !last_len, !last_pos

let next st =
  skip_ws st;
  let n = String.length st.src in
  st.tstart <- st.pos;
  let s = st.src in
  let c i = if i < n then s.[i] else '\000' in
  let p = st.pos in
  let t =
    if p >= n then EOF
    else
      match s.[p] with
      | '<' -> (
        match lex_iri st with
        | Some (iri, e) -> st.pos <- e; IRI iri
        | None -> if c (p + 1) = '=' then (st.pos <- p + 2; P "<=") else (st.pos <- p + 1; P "<"))
      | '>' -> if c (p + 1) = '=' then (st.pos <- p + 2; P ">=") else (st.pos <- p + 1; P ">")
      | '"' | '\'' -> lex_string st s.[p]
      | '?' | '$' when is_name_char (c (p + 1)) && c (p + 1) <> '-' ->
        let i = ref (p + 1) in
        while !i < n && (let ch = s.[!i] in is_name_char ch && ch <> '-') do incr i done;
        st.pos <- !i;
        VAR (String.sub s (p + 1) (!i - p - 1))
      | '@' when is_name_start (c (p + 1)) ->
        let i = ref (p + 1) in
        while !i < n && ((s.[!i] >= 'a' && s.[!i] <= 'z') || (s.[!i] >= 'A' && s.[!i] <= 'Z')) do incr i done;
        while !i < n && s.[!i] = '-' && !i + 1 < n && (is_digit s.[!i + 1] || (s.[!i + 1] >= 'a' && s.[!i + 1] <= 'z') || (s.[!i + 1] >= 'A' && s.[!i + 1] <= 'Z')) do
          incr i;
          while !i < n && (is_digit s.[!i] || (s.[!i] >= 'a' && s.[!i] <= 'z') || (s.[!i] >= 'A' && s.[!i] <= 'Z')) do incr i done
        done;
        st.pos <- !i;
        LANGTAG (String.sub s (p + 1) (!i - p - 1))
      | '_' when c (p + 1) = ':' ->
        let i = ref (p + 2) in
        if not (is_name_char (c !i) || c !i = '_' || is_digit (c !i)) then fail st "a blank node with no label";
        while !i < n && (is_name_char s.[!i] || s.[!i] = '_' || s.[!i] = '.') do incr i done;
        while s.[!i - 1] = '.' do decr i done;
        st.pos <- !i;
        BNODE (String.sub s (p + 2) (!i - p - 2))
      | '0' .. '9' | '.' when is_digit (c p) || is_digit (c (p + 1)) ->
        let i = ref p in
        while is_digit (c !i) do incr i done;
        let dot = c !i = '.' && is_digit (c (!i + 1)) || (c !i = '.' && (c (!i + 1) = 'e' || c (!i + 1) = 'E') && !i > p) in
        if dot then (incr i; while is_digit (c !i) do incr i done);
        let exp = (c !i = 'e' || c !i = 'E') && (is_digit (c (!i + 1)) || ((c (!i + 1) = '+' || c (!i + 1) = '-') && is_digit (c (!i + 2)))) in
        if exp then (i := !i + 2; while is_digit (c !i) do incr i done);
        st.pos <- !i;
        let text = String.sub s p (!i - p) in
        if exp then DBL text else if dot then DEC text else INT text
      | '(' ->
        let i = ref (p + 1) in
        while !i < n && (match s.[!i] with ' ' | '\t' | '\n' | '\r' -> true | _ -> false) do incr i done;
        if c !i = ')' then (st.pos <- !i + 1; NIL) else (st.pos <- p + 1; P "(")
      | '[' ->
        let i = ref (p + 1) in
        while !i < n && (match s.[!i] with ' ' | '\t' | '\n' | '\r' -> true | _ -> false) do incr i done;
        if c !i = ']' then (st.pos <- !i + 1; ANON) else (st.pos <- p + 1; P "[")
      | '^' -> if c (p + 1) = '^' then (st.pos <- p + 2; P "^^") else (st.pos <- p + 1; P "^")
      | '|' -> if c (p + 1) = '|' then (st.pos <- p + 2; P "||") else (st.pos <- p + 1; P "|")
      | '&' -> if c (p + 1) = '&' then (st.pos <- p + 2; P "&&") else fail st "a lone '&'"
      | '!' -> if c (p + 1) = '=' then (st.pos <- p + 2; P "!=") else (st.pos <- p + 1; P "!")
      | ('{' | '}' | ')' | ']' | '.' | ',' | ';' | '*' | '+' | '-' | '/' | '?' | '=') as ch -> st.pos <- p + 1; P (String.make 1 ch)
      | ':' ->
        let local, e = lex_local st (p + 1) in
        st.pos <- e;
        PNAME ("", local)
      | ch when is_name_start ch || ch = '_' ->
        (* a keyword, or a prefixed name: PN_PREFIX ':' PN_LOCAL? *)
        let i = ref (p + 1) in
        while !i < n && (is_name_char s.[!i] || s.[!i] = '_' || s.[!i] = '.') do incr i done;
        (* PN_PREFIX may not end in '.' *)
        let j = ref !i in
        while !j > p && s.[!j - 1] = '.' do decr j done;
        if !j < n && s.[!j] = ':' && !j = !i then begin
          let local, e = lex_local st (!j + 1) in
          st.pos <- e;
          PNAME (String.sub s p (!j - p), local)
        end
        else begin
          (* a bare word: letters, digits and '_' *)
          let k = ref (p + 1) in
          while !k < n && ((s.[!k] >= 'a' && s.[!k] <= 'z') || (s.[!k] >= 'A' && s.[!k] <= 'Z') || is_digit s.[!k] || s.[!k] = '_') do incr k done;
          st.pos <- !k;
          let w = String.sub s p (!k - p) in
          if w = "a" then KW "a" else KW (String.uppercase_ascii w)
        end
      | ch -> fail st "a character no token starts with: %C" ch
  in
  st.tend <- st.pos;
  st.tok <- t

let make src = let st = { src; pos = 0; tok = EOF; tstart = 0; tend = 0; base = ""; prefixes = []; anon = 0; depth = 0; bgp = 0; next_bgp = 1;
                          labels = Hashtbl.create 8; no_bnodes = None; no_vars = None; in_template = false; ntriples = 0 } in next st; st

let tok_text = function
  | IRI s -> "<" ^ s ^ ">" | PNAME (p, l) -> p ^ ":" ^ l | BNODE l -> "_:" ^ l | VAR v -> "?" ^ v | LANGTAG l -> "@" ^ l
  | INT s | DEC s | DBL s -> s | STR s -> Printf.sprintf "%S" s | NIL -> "()" | ANON -> "[]" | KW k -> k | P p -> p | EOF -> "the end"

let expect st p = if st.tok = P p then next st else fail st "%s expected, not %s" p (tok_text st.tok)
let kw st k = st.tok = KW k
let accept_kw st k = if kw st k then (next st; true) else false
let expect_kw st k = if not (accept_kw st k) then fail st "%s expected, not %s" k (tok_text st.tok)
let accept st p = if st.tok = P p then (next st; true) else false

let deeper st f =
  st.depth <- st.depth + 1;
  if st.depth > !max_depth then fail st "nested deeper than %d" !max_depth;
  let r = f () in
  st.depth <- st.depth - 1;
  r

(* ---- terms ---- *)

let resolve st iri =
  if T.bad_utf8 iri >= 0 then fail st "an IRI that is not UTF-8";
  if String.contains iri ' ' then fail st "an IRI with a space";
  T.resolve ~base:st.base iri

let iri_of_pname st (p, l) =
  match List.assoc_opt p st.prefixes with
  | Some ns -> ns ^ l
  | None -> fail st "the prefix %s: is not declared" p

(* an iri: IRIREF or a prefixed name *)
let iri st =
  match st.tok with
  | IRI s -> next st; resolve st s
  | PNAME (p, l) -> next st; iri_of_pname st (p, l)
  | t -> fail st "an IRI expected, not %s" (tok_text t)

let is_iri st = match st.tok with IRI _ | PNAME _ -> true | _ -> false

let rdf = T.rdf
let rdf_type = rdf ^ "type"
let rdf_first = rdf ^ "first"
let rdf_rest = rdf ^ "rest"
let rdf_nil = rdf ^ "nil"

(* a literal: a string with its tag or datatype, a number, a boolean *)
let rec literal st =
  match st.tok with
  | STR s -> (
    next st;
    match st.tok with
    | LANGTAG l -> next st; S.lit ~lang:l s
    | P "^^" -> next st; let dt = iri st in S.Lit { lex = s; dt; lang = "" }
    | _ -> S.str s)
  | INT s -> next st; S.Lit { lex = s; dt = S.xsd_integer; lang = "" }
  | DEC s -> next st; S.Lit { lex = s; dt = S.xsd_decimal; lang = "" }
  | DBL s -> next st; S.Lit { lex = s; dt = S.xsd_double; lang = "" }
  | KW "TRUE" -> next st; S.true_
  | KW "FALSE" -> next st; S.false_
  | P ("+" | "-" as sign) -> (
    let e = st.tend in
    next st;
    if st.tstart <> e then fail st "a sign apart from its number";
    match st.tok with
    | INT _ | DEC _ | DBL _ -> (
      match literal st with
      | S.Lit l -> S.Lit { l with lex = (if sign = "-" then "-" else "+") ^ l.lex }
      | t -> t)
    | t -> fail st "a number expected after %s, not %s" sign (tok_text t))
  | t -> fail st "a literal expected, not %s" (tok_text t)

let is_literal st = match st.tok with STR _ | INT _ | DEC _ | DBL _ | KW ("TRUE" | "FALSE") -> true | _ -> false

let var_name st v =
  (match st.no_vars with Some what -> fail st "a variable in %s" what | None -> ());
  v

let blank_label st l =
  (match st.no_bnodes with Some what -> fail st "a blank node in %s" what | None -> ());
  (match Hashtbl.find_opt st.labels l with
   | Some b when b <> st.bgp -> fail st "the blank node _:%s is in two basic graph patterns" l
   | _ -> Hashtbl.replace st.labels l st.bgp);
  if st.in_template then Blank l else Var ("_:" ^ l)

let fresh_blank st =
  (match st.no_bnodes with Some what -> fail st "a blank node in %s" what | None -> ());
  st.anon <- st.anon + 1;
  if st.in_template then Blank ("_anon" ^ string_of_int st.anon) else Var ("_:_anon" ^ string_of_int st.anon)

(* VarOrTerm / GraphTerm *)
let var_or_term st =
  match st.tok with
  | VAR v -> next st; Var (var_name st v)
  | IRI _ | PNAME _ -> Const (S.Iri (iri st))
  | BNODE l -> next st; blank_label st l
  | ANON -> next st; fresh_blank st
  | NIL -> next st; Const (S.Iri rdf_nil)
  | _ when is_literal st || st.tok = P "+" || st.tok = P "-" -> Const (literal st)
  | t -> fail st "a variable or a term expected, not %s" (tok_text t)

let var_or_iri st = match st.tok with VAR v -> next st; Var (var_name st v) | _ -> Const (S.Iri (iri st))

let var st = match st.tok with VAR v -> next st; v | t -> fail st "a variable expected, not %s" (tok_text t)

(* ---- property paths ---- *)

let rec path st = deeper st (fun () -> path_alt st)

and path_alt st =
  let alts = ref [ path_seq st ] and n = ref 1 in
  while st.tok = P "|" do
    next st;
    incr n;
    if !n > !max_path_steps then fail st "a path of more than %d alternatives" !max_path_steps;
    alts := path_seq st :: !alts
  done;
  List.fold_left (fun acc p -> Alt (p, acc)) (List.hd !alts) (List.tl !alts)

(* a sequence of at most [max_path_steps] steps: read in a loop, never a recursion as long as the text *)
and path_seq st =
  let steps = ref [ path_elt_or_inv st ] and n = ref 1 in
  while st.tok = P "/" do
    next st;
    incr n;
    if !n > !max_path_steps then fail st "a path of more than %d steps" !max_path_steps;
    steps := path_elt_or_inv st :: !steps
  done;
  List.fold_left (fun acc p -> Seq (p, acc)) (List.hd !steps) (List.tl !steps)

and path_elt_or_inv st = if accept st "^" then Inv (path_elt st) else path_elt st

and path_elt st =
  let p = path_primary st in
  match st.tok with
  | P "?" -> next st; Opt p
  | P "*" -> next st; Star p
  | P "+" -> next st; Plus p
  | _ -> p

and path_primary st =
  match st.tok with
  | KW "a" -> next st; Link rdf_type
  | IRI _ | PNAME _ -> Link (iri st)
  | P "!" -> next st; Neg (negated st)
  | P "(" -> next st; let p = path st in expect st ")"; p
  | t -> fail st "a path expected, not %s" (tok_text t)

and negated st =
  let one () =
    let inv = accept st "^" in
    match st.tok with
    | KW "a" -> next st; inv, rdf_type
    | _ -> inv, iri st
  in
  match st.tok with
  | NIL -> next st; []
  | P "(" ->
    next st;
    let rec more acc = if accept st "|" then more (one () :: acc) else List.rev acc in
    let l = more [ one () ] in
    expect st ")";
    l
  | _ -> [ one () ]

(* a path that is one IRI (or 'a') is a plain predicate *)
let simple_path = function Link i -> Some i | _ -> None

(* ---- triples: subjects, property lists, objects, collections, [ ] ---- *)

(* the triples of a triples block (paths allowed when [paths]) are pushed to [out] *)
let rec triples_same_subject st ~paths (out : tp list ref) =
  match st.tok with
  | P "[" | P "(" ->
    let s = triples_node st ~paths out in
    property_list st ~paths ~optional:true s out
  | _ ->
    let s = var_or_term st in
    property_list st ~paths ~optional:false s out

and property_list st ~paths ~optional s out =
  let is_verb () = match st.tok with VAR _ | IRI _ | PNAME _ | KW "a" -> true | P ("^" | "!" | "(") when paths -> true | _ -> false in
  if not (is_verb ()) then (if not optional then fail st "a predicate expected, not %s" (tok_text st.tok))
  else begin
    let rec loop () =
      let verb =
        match st.tok with
        | VAR v -> next st; `Node (Var (var_name st v))
        | KW "a" when not paths -> next st; `Node (Const (S.Iri rdf_type))
        | _ when paths -> (match path st with Link i -> `Node (Const (S.Iri i)) | p -> `Path p)
        | _ -> `Node (Const (S.Iri (iri st)))
      in
      object_list st ~paths s verb out;
      if accept st ";" then begin
        while accept st ";" do () done;
        if is_verb () then loop ()
      end
    in
    loop ()
  end

and object_list st ~paths s verb out =
  let one () =
    let o = graph_node st ~paths out in
    match verb with `Node p -> out := Tp { s; p; o } :: !out | `Path p -> out := Tpath (s, p, o) :: !out
  in
  one ();
  while accept st "," do one () done

and graph_node st ~paths out = match st.tok with P "[" | P "(" -> triples_node st ~paths out | _ -> var_or_term st

and triples_node st ~paths out =
  deeper st (fun () ->
      match st.tok with
      | P "[" ->
        next st;
        let b = fresh_blank st in
        property_list st ~paths ~optional:false b out;
        expect st "]";
        b
      | P "(" ->
        next st;
        let items = ref [] in
        while st.tok <> P ")" do
          if st.tok = EOF then fail st "a collection not closed";
          items := graph_node st ~paths out :: !items
        done;
        next st;
        let items = List.rev !items in
        if items = [] then Const (S.Iri rdf_nil)
        else begin
          let nodes = List.map (fun _ -> fresh_blank st) items in
          let rec link = function
            | (n, x) :: ((n', _) :: _ as rest) ->
              out := Tp { s = n; p = Const (S.Iri rdf_first); o = x } :: !out;
              out := Tp { s = n; p = Const (S.Iri rdf_rest); o = n' } :: !out;
              link rest
            | [ (n, x) ] ->
              out := Tp { s = n; p = Const (S.Iri rdf_first); o = x } :: !out;
              out := Tp { s = n; p = Const (S.Iri rdf_rest); o = Const (S.Iri rdf_nil) } :: !out
            | [] -> ()
          in
          link (List.combine nodes items);
          List.hd nodes
        end
      | t -> fail st "a [ or a ( expected, not %s" (tok_text t))

(* a triples block: TriplesSameSubject ('.' TriplesSameSubject?)* *)
let triples_block st ~paths =
  let out = ref [] in
  let starts () = match st.tok with VAR _ | IRI _ | PNAME _ | BNODE _ | ANON | NIL | STR _ | INT _ | DEC _ | DBL _ | KW ("TRUE" | "FALSE") | P ("[" | "(" | "+" | "-") -> true | _ -> false in
  let rec loop () =
    triples_same_subject st ~paths out;
    if accept st "." && starts () then loop ()
  in
  if starts () then loop ();
  st.ntriples <- st.ntriples + List.length !out;
  if st.ntriples > !max_triples then fail st "more than %d triple patterns" !max_triples;
  List.rev !out

let triples_starts st =
  match st.tok with VAR _ | IRI _ | PNAME _ | BNODE _ | ANON | NIL | STR _ | INT _ | DEC _ | DBL _ | KW ("TRUE" | "FALSE") | P ("[" | "(" | "+" | "-") -> true | _ -> false

(* ---- expressions ---- *)

let builtins1 =
  [ "STR"; "LANG"; "DATATYPE"; "IRI"; "URI"; "ABS"; "CEIL"; "FLOOR"; "ROUND"; "STRLEN"; "UCASE"; "LCASE"; "ENCODE_FOR_URI"; "YEAR";
    "MONTH"; "DAY"; "HOURS"; "MINUTES"; "SECONDS"; "TIMEZONE"; "TZ"; "MD5"; "SHA1"; "SHA256"; "SHA384"; "SHA512"; "ISIRI"; "ISURI";
    "ISBLANK"; "ISLITERAL"; "ISNUMERIC" ]

let builtins2 = [ "LANGMATCHES"; "CONTAINS"; "STRSTARTS"; "STRENDS"; "STRBEFORE"; "STRAFTER"; "STRLANG"; "STRDT"; "SAMETERM" ]
let builtins0 = [ "RAND"; "NOW"; "UUID"; "STRUUID" ]

let aggregates = [ "COUNT", Count; "SUM", Sum; "MIN", Min; "MAX", Max; "AVG", Avg; "SAMPLE", Sample; "GROUP_CONCAT", Group_concat ]

let rec expression st = deeper st (fun () -> or_expr st)

and or_expr st =
  let a = and_expr st in
  if accept st "||" then Eor (a, or_expr st) else a

and and_expr st =
  let a = relational st in
  if accept st "&&" then Eand (a, and_expr st) else a

and relational st =
  let a = additive st in
  let cmp op = next st; Ecmp (op, a, additive st) in
  match st.tok with
  | P "=" -> cmp `Eq
  | P "!=" -> cmp `Ne
  | P "<" -> cmp `Lt
  | P ">" -> cmp `Gt
  | P "<=" -> cmp `Le
  | P ">=" -> cmp `Ge
  | KW "IN" -> next st; Ein (a, expression_list st, false)
  | KW "NOT" -> next st; expect_kw st "IN"; Ein (a, expression_list st, true)
  | _ -> a

and additive st =
  let rec loop a =
    match st.tok with
    | P "+" -> next st; loop (Earith (`Add, a, multiplicative st))
    | P "-" -> next st; loop (Earith (`Sub, a, multiplicative st))
    | _ -> a
  in
  loop (multiplicative st)

and multiplicative st =
  let rec loop a =
    match st.tok with
    | P "*" -> next st; loop (Earith (`Mul, a, unary st))
    | P "/" -> next st; loop (Earith (`Div, a, unary st))
    | _ -> a
  in
  loop (unary st)

and unary st =
  match st.tok with
  | P "!" -> next st; Enot (deeper st (fun () -> unary st))
  | P "+" -> next st; Eplus (primary st)
  | P "-" -> next st; Eneg (primary st)
  | _ -> primary st

and primary st =
  match st.tok with
  | P "(" -> next st; let e = expression st in expect st ")"; e
  | VAR v -> next st; Evar v
  | IRI _ | PNAME _ -> (
    let i = iri st in
    match st.tok with
    | NIL -> next st; Efunc (i, [])
    | P "(" -> next st; ignore (accept_kw st "DISTINCT"); let args = args_rest st in Efunc (i, args)
    | _ -> Econst (S.Iri i))
  | STR _ | INT _ | DEC _ | DBL _ | KW ("TRUE" | "FALSE") -> Econst (literal st)
  | KW k -> builtin st k
  | t -> fail st "an expression expected, not %s" (tok_text t)

and args_rest st =
  (* after '(' : expressions separated by ',' then ')' *)
  let a = expression st in
  let rec more acc = if accept st "," then more (expression st :: acc) else (expect st ")"; List.rev acc) in
  more [ a ]

and expression_list st =
  match st.tok with
  | NIL -> next st; []
  | P "(" -> next st; args_rest st
  | t -> fail st "a list of expressions expected, not %s" (tok_text t)

and args st n name =
  let l = expression_list st in
  if List.length l <> n then fail st "%s takes %d argument%s" name n (if n = 1 then "" else "s");
  l

and builtin st k =
  next st;
  if List.mem k builtins1 then Ecall (k, args st 1 k)
  else if List.mem k builtins2 then Ecall (k, args st 2 k)
  else if List.mem k builtins0 then (if st.tok <> NIL then fail st "%s takes no argument" k; next st; Ecall (k, []))
  else
    match k with
    | "BOUND" -> expect st "("; let v = var st in expect st ")"; Ecall ("BOUND", [ Evar v ])
    | "BNODE" -> (match st.tok with NIL -> next st; Ecall ("BNODE", []) | _ -> Ecall ("BNODE", args st 1 k))
    | "CONCAT" -> Ecall ("CONCAT", expression_list st)
    | "COALESCE" -> Ecall ("COALESCE", expression_list st)
    | "IF" -> Ecall ("IF", args st 3 k)
    | "SUBSTR" -> let l = expression_list st in if List.length l < 2 || List.length l > 3 then fail st "SUBSTR takes 2 or 3 arguments"; Ecall ("SUBSTR", l)
    | "REGEX" -> let l = expression_list st in if List.length l < 2 || List.length l > 3 then fail st "REGEX takes 2 or 3 arguments"; Ecall ("REGEX", l)
    | "REPLACE" -> let l = expression_list st in if List.length l < 3 || List.length l > 4 then fail st "REPLACE takes 3 or 4 arguments"; Ecall ("REPLACE", l)
    | "EXISTS" -> Eexists (true, group_graph_pattern st)
    | "NOT" -> expect_kw st "EXISTS"; Eexists (false, group_graph_pattern st)
    | _ -> (
      match List.assoc_opt k aggregates with
      | Some f ->
        expect st "(";
        let distinct = accept_kw st "DISTINCT" in
        if f = Count && accept st "*" then (expect st ")"; Eagg (Count, distinct, None, " "))
        else begin
          let e = expression st in
          let sep =
            if f = Group_concat && accept st ";" then begin
              expect_kw st "SEPARATOR"; expect st "=";
              match st.tok with STR s -> next st; s | t -> fail st "a string expected, not %s" (tok_text t)
            end
            else " "
          in
          expect st ")";
          Eagg (f, distinct, Some e, sep)
        end
      | None -> fail st "%s is no function" k)

(* Constraint: BrackettedExpression | BuiltInCall | FunctionCall *)
and constraint_ st =
  match st.tok with
  | P "(" -> next st; let e = expression st in expect st ")"; e
  | KW k -> builtin st k
  | IRI _ | PNAME _ -> (
    let i = iri st in
    match st.tok with
    | NIL -> next st; Efunc (i, [])
    | P "(" -> next st; ignore (accept_kw st "DISTINCT"); Efunc (i, args_rest st)
    | t -> fail st "a function's arguments expected, not %s" (tok_text t))
  | t -> fail st "a constraint expected, not %s" (tok_text t)

(* ---- group graph patterns ---- *)

and group_graph_pattern st : group =
  deeper st (fun () ->
      expect st "{";
      let g = if kw st "SELECT" then [ Subselect (subselect st) ] else group_sub st in
      expect st "}";
      g)

and new_bgp st = st.bgp <- st.next_bgp; st.next_bgp <- st.next_bgp + 1

and group_sub st : group =
  let out = ref [] in
  let push e = out := e :: !out in
  new_bgp st;
  let block () = let ts = triples_block st ~paths:true in if ts <> [] then push (Triples ts) in
  block ();
  let rec loop () =
    let not_triples =
      match st.tok with
      | P "{" ->
        let g = group_graph_pattern st in
        if kw st "UNION" then begin
          let alts = ref [ g ] in
          while accept_kw st "UNION" do alts := group_graph_pattern st :: !alts done;
          push (Union (List.rev !alts))
        end
        else push (Group g);
        true
      | KW "OPTIONAL" -> next st; push (Optional (group_graph_pattern st)); true
      | KW "MINUS" -> next st; push (Minus (group_graph_pattern st)); true
      | KW "GRAPH" -> next st; let g = var_or_iri st in push (Graph (g, group_graph_pattern st)); true
      | KW "SERVICE" ->
        next st;
        let silent = accept_kw st "SILENT" in
        let g = var_or_iri st in
        let start = st.tstart in
        let body = group_graph_pattern st in
        let text = String.sub st.src start (st.tstart - start) in
        let prologue =
          (if st.base <> "" then "BASE <" ^ st.base ^ ">\n" else "")
          ^ String.concat "" (List.map (fun (p, ns) -> Printf.sprintf "PREFIX %s: <%s>\n" p ns) st.prefixes)
        in
        push (Service (silent, g, body, prologue ^ "SELECT * WHERE " ^ text));
        true
      | KW "FILTER" -> next st; push (Filter (constraint_ st)); true
      | KW "BIND" ->
        next st; expect st "(";
        let e = expression st in
        expect_kw st "AS";
        let v = var st in
        expect st ")";
        push (Bind (e, v));
        true
      | KW "VALUES" -> next st; let vs, rows = data_block st in push (Values (vs, rows)); true
      | _ -> false
    in
    if not_triples then begin
      (match List.hd !out with Filter _ -> () | _ -> new_bgp st);
      ignore (accept st ".");
      block ();
      loop ()
    end
  in
  loop ();
  List.rev !out

(* DataBlock: one variable, or a row of several *)
and data_block st =
  let value () =
    match st.tok with
    | KW "UNDEF" -> next st; None
    | IRI _ | PNAME _ -> Some (S.Iri (iri st))
    | _ when is_literal st || st.tok = P "+" || st.tok = P "-" -> Some (literal st)
    | t -> fail st "a value of VALUES expected, not %s" (tok_text t)
  in
  match st.tok with
  | VAR v ->
    next st; expect st "{";
    let rows = ref [] in
    while st.tok <> P "}" do if st.tok = EOF then fail st "VALUES not closed"; rows := [ value () ] :: !rows done;
    next st;
    [ v ], List.rev !rows
  | NIL | P "(" ->
    let vs = if st.tok = NIL then (next st; []) else begin
        next st;
        let l = ref [] in
        while st.tok <> P ")" do l := var st :: !l done;
        next st;
        List.rev !l
      end
    in
    expect st "{";
    let rows = ref [] in
    while st.tok <> P "}" do
      (match st.tok with
       | NIL -> next st; if vs <> [] then fail st "a row of VALUES of %d values, not 0" (List.length vs); rows := [] :: !rows
       | P "(" ->
         next st;
         let r = ref [] in
         while st.tok <> P ")" do if st.tok = EOF then fail st "a row not closed"; r := value () :: !r done;
         next st;
         if List.length !r <> List.length vs then fail st "a row of VALUES of %d values, not %d" (List.length vs) (List.length !r);
         rows := List.rev !r :: !rows
       | t -> fail st "a row of VALUES expected, not %s" (tok_text t))
    done;
    next st;
    vs, List.rev !rows
  | t -> fail st "VALUES' variables expected, not %s" (tok_text t)

(* ---- queries ---- *)

and select_clause st =
  expect_kw st "SELECT";
  let modifier = if accept_kw st "DISTINCT" then `Distinct else if accept_kw st "REDUCED" then `Reduced else `None in
  let proj =
    if accept st "*" then Star
    else begin
      let l = ref [] in
      let rec loop () =
        match st.tok with
        | VAR v -> next st; l := (v, None) :: !l; loop ()
        | P "(" ->
          next st;
          let e = expression st in
          expect_kw st "AS";
          let v = var st in
          expect st ")";
          l := (v, Some e) :: !l;
          loop ()
        | _ -> ()
      in
      loop ();
      if !l = [] then fail st "SELECT's variables expected, not %s" (tok_text st.tok);
      Vars (List.rev !l)
    end
  in
  modifier, proj

and solution_modifier st =
  let group_by =
    if accept_kw st "GROUP" then begin
      expect_kw st "BY";
      let l = ref [] in
      let rec loop () =
        match st.tok with
        | VAR v -> next st; l := (Evar v, None) :: !l; loop ()
        | P "(" ->
          next st;
          let e = expression st in
          let v = if accept_kw st "AS" then Some (var st) else None in
          expect st ")";
          l := (e, v) :: !l;
          loop ()
        | KW ("HAVING" | "ORDER" | "LIMIT" | "OFFSET" | "VALUES") -> ()
        | KW _ | IRI _ | PNAME _ -> l := (constraint_ st, None) :: !l; loop ()
        | _ -> ()
      in
      loop ();
      if !l = [] then fail st "GROUP BY's conditions expected";
      List.rev !l
    end
    else []
  in
  let having =
    if accept_kw st "HAVING" then begin
      let l = ref [ constraint_ st ] in
      while (match st.tok with P "(" | KW _ | IRI _ | PNAME _ -> not (kw st "ORDER" || kw st "LIMIT" || kw st "OFFSET" || kw st "VALUES") | _ -> false) do
        l := constraint_ st :: !l
      done;
      List.rev !l
    end
    else []
  in
  let order_by =
    if accept_kw st "ORDER" then begin
      expect_kw st "BY";
      let l = ref [] in
      let rec loop () =
        match st.tok with
        | KW "ASC" -> next st; l := (false, bracketted st) :: !l; loop ()
        | KW "DESC" -> next st; l := (true, bracketted st) :: !l; loop ()
        | VAR v -> next st; l := (false, Evar v) :: !l; loop ()
        | KW ("LIMIT" | "OFFSET" | "VALUES") -> ()
        | P "(" | KW _ | IRI _ | PNAME _ -> l := (false, constraint_ st) :: !l; loop ()
        | _ -> ()
      in
      loop ();
      if !l = [] then fail st "ORDER BY's conditions expected";
      List.rev !l
    end
    else []
  in
  let int_arg what = match st.tok with INT s -> next st; (match int_of_string_opt s with Some n -> n | None -> fail st "%s too large" what) | t -> fail st "an integer expected after %s, not %s" what (tok_text t) in
  let limit = ref None and offset = ref 0 in
  let rec lo () =
    if accept_kw st "LIMIT" then (if !limit <> None then fail st "LIMIT twice"; limit := Some (int_arg "LIMIT"); lo ())
    else if accept_kw st "OFFSET" then (offset := int_arg "OFFSET"; lo ())
  in
  lo ();
  group_by, having, order_by, !limit, !offset

and bracketted st = expect st "("; let e = expression st in expect st ")"; e

and where_clause st = ignore (accept_kw st "WHERE"); group_graph_pattern st

and subselect st =
  let modifier, proj = select_clause st in
  let where = where_clause st in
  let group_by, having, order_by, limit, offset = solution_modifier st in
  let values = if accept_kw st "VALUES" then Some (data_block st) else None in
  { form = Select { modifier; proj }; from = []; from_named = []; where; group_by; having; order_by; limit; offset; values; qbase = st.base }

(* ---- the prologue ---- *)

let prologue st =
  let rec loop () =
    if accept_kw st "BASE" then begin
      (match st.tok with IRI s -> next st; st.base <- resolve st s | t -> fail st "an IRI expected after BASE, not %s" (tok_text t));
      loop ()
    end
    else if accept_kw st "PREFIX" then begin
      let p = match st.tok with PNAME (p, "") -> next st; p | t -> fail st "a prefix expected after PREFIX, not %s" (tok_text t) in
      (match st.tok with IRI s -> next st; st.prefixes <- (p, resolve st s) :: List.remove_assoc p st.prefixes | t -> fail st "an IRI expected, not %s" (tok_text t));
      loop ()
    end
  in
  loop ()

let dataset st =
  let from = ref [] and named = ref [] in
  while accept_kw st "FROM" do
    if accept_kw st "NAMED" then named := iri st :: !named else from := iri st :: !from
  done;
  List.rev !from, List.rev !named

(* a template: triples whose blank nodes stay blank nodes *)
let template st =
  st.in_template <- true;
  new_bgp st;
  expect st "{";
  let ts = triples_block st ~paths:false in
  expect st "}";
  st.in_template <- false;
  List.map (function Tp t -> t | Tpath _ -> fail st "a path in a template") ts

let query_body st =
  match st.tok with
  | KW "SELECT" ->
    let modifier, proj = select_clause st in
    let from, from_named = dataset st in
    let where = where_clause st in
    let group_by, having, order_by, limit, offset = solution_modifier st in
    { form = Select { modifier; proj }; from; from_named; where; group_by; having; order_by; limit; offset; values = None; qbase = st.base }
  | KW "CONSTRUCT" ->
    next st;
    if st.tok = P "{" then begin
      let t = template st in
      let from, from_named = dataset st in
      let where = where_clause st in
      let group_by, having, order_by, limit, offset = solution_modifier st in
      { form = Construct t; from; from_named; where; group_by; having; order_by; limit; offset; values = None; qbase = st.base }
    end
    else begin
      (* CONSTRUCT WHERE { triples }: the template is the pattern *)
      let from, from_named = dataset st in
      expect_kw st "WHERE";
      expect st "{";
      new_bgp st;
      let ts = triples_block st ~paths:false in
      expect st "}";
      let triples = List.map (function Tp t -> t | Tpath _ -> fail st "a path in CONSTRUCT WHERE") ts in
      let to_template = function Var v when String.length v > 2 && String.sub v 0 2 = "_:" -> Blank (String.sub v 2 (String.length v - 2)) | n -> n in
      let tmpl = List.map (fun t -> { s = to_template t.s; p = to_template t.p; o = to_template t.o }) triples in
      let group_by, having, order_by, limit, offset = solution_modifier st in
      { form = Construct tmpl; from; from_named; where = [ Triples ts ]; group_by; having; order_by; limit; offset; values = None; qbase = st.base }
    end
  | KW "DESCRIBE" ->
    next st;
    let what =
      if accept st "*" then None
      else begin
        let l = ref [] in
        while (match st.tok with VAR _ | IRI _ | PNAME _ -> true | _ -> false) do l := var_or_iri st :: !l done;
        if !l = [] then fail st "DESCRIBE's resources expected";
        Some (List.rev !l)
      end
    in
    let from, from_named = dataset st in
    let where = if kw st "WHERE" || st.tok = P "{" then where_clause st else [] in
    let group_by, having, order_by, limit, offset = solution_modifier st in
    { form = Describe what; from; from_named; where; group_by; having; order_by; limit; offset; values = None; qbase = st.base }
  | KW "ASK" ->
    next st;
    let from, from_named = dataset st in
    let where = where_clause st in
    let group_by, having, order_by, limit, offset = solution_modifier st in
    { form = Ask; from; from_named; where; group_by; having; order_by; limit; offset; values = None; qbase = st.base }
  | t -> fail st "SELECT, CONSTRUCT, DESCRIBE or ASK expected, not %s" (tok_text t)

let max_length = ref (1 lsl 20)

(* a query: the text, the base IRI to resolve its relative IRIs against, prefixes given beside (a program's) *)
let query ?(base = "") ?(prefixes = []) src =
  if String.length src > !max_length then raise (Syntax (1, 1, Printf.sprintf "a query of more than %d bytes" !max_length));
  if T.bad_utf8 src >= 0 then raise (Syntax (1, 1, "a query that is not UTF-8"));
  let st = make src in
  st.base <- base;
  st.prefixes <- prefixes;
  prologue st;
  let q = query_body st in
  let q = if accept_kw st "VALUES" then { q with values = Some (data_block st) } else q in
  if st.tok <> EOF then fail st "the end expected, not %s" (tok_text st.tok);
  q

(* ---- Update ---- *)

(* quads: triples, and GRAPH blocks *)
let quads st ~what =
  expect st "{";
  let out = ref [] in
  let block g =
    let ts = triples_block st ~paths:false in
    List.iter (function Tp t -> out := { qt = t; qg = g } :: !out | Tpath _ -> fail st "a path in %s" what) ts
  in
  block None;
  let rec loop () =
    if accept_kw st "GRAPH" then begin
      let g = var_or_iri st in
      expect st "{";
      block (Some g);
      expect st "}";
      ignore (accept st ".");
      block None;
      loop ()
    end
  in
  loop ();
  expect st "}";
  List.rev !out

let graph_ref_all st =
  if accept_kw st "DEFAULT" then Default
  else if accept_kw st "NAMED" then All_named
  else if accept_kw st "ALL" then All
  else (expect_kw st "GRAPH"; Named (iri st))

let graph_or_default st = if accept_kw st "DEFAULT" then Default else (ignore (accept_kw st "GRAPH"); Named (iri st))

(* DELETE (already read) { quads }: a template without blank nodes *)
let delete_template st =
  st.no_bnodes <- Some "DELETE";
  st.in_template <- true;
  let q = quads st ~what:"DELETE" in
  st.no_bnodes <- None;
  st.in_template <- false;
  q

let insert_template st =
  st.in_template <- true;
  let q = quads st ~what:"INSERT" in
  st.in_template <- false;
  q

(* the rest of a Modify, its first keyword read: `Delete (DELETE read), `Insert (INSERT read), `With (WITH read) *)
let modify st first =
  let with_, first =
    match first with
    | `With ->
      let g = iri st in
      if accept_kw st "DELETE" then Some g, `Delete
      else if accept_kw st "INSERT" then Some g, `Insert
      else fail st "DELETE or INSERT expected after WITH, not %s" (tok_text st.tok)
    | (`Delete | `Insert) as f -> None, f
  in
  let delete, insert =
    match first with
    | `Delete ->
      let d = delete_template st in
      let i = if accept_kw st "INSERT" then insert_template st else [] in
      d, i
    | `Insert -> [], insert_template st
  in
  let using = ref [] and using_named = ref [] in
  while accept_kw st "USING" do
    if accept_kw st "NAMED" then using_named := iri st :: !using_named else using := iri st :: !using
  done;
  expect_kw st "WHERE";
  Hashtbl.reset st.labels;
  let where = group_graph_pattern st in
  Modify { with_; delete; insert; using = List.rev !using; using_named = List.rev !using_named; where }

let update ?(base = "") ?(prefixes = []) src : update =
  if String.length src > !max_length then raise (Syntax (1, 1, Printf.sprintf "an update of more than %d bytes" !max_length));
  if T.bad_utf8 src >= 0 then raise (Syntax (1, 1, "an update that is not UTF-8"));
  let st = make src in
  st.base <- base;
  st.prefixes <- prefixes;
  let ops = ref [] in
  (* blank node labels of the DATA operations: one label, one operation (a request's are its own) *)
  let data_labels = Hashtbl.create 8 in
  let nth = ref 0 in
  let rec loop () =
    prologue st;
    if st.tok <> EOF then begin
      incr nth;
      Hashtbl.reset st.labels;
      let op =
        match st.tok with
        | KW "LOAD" ->
          next st;
          let silent = accept_kw st "SILENT" in
          let src = iri st in
          let into = if accept_kw st "INTO" then (expect_kw st "GRAPH"; Some (iri st)) else None in
          Load { silent; src; into }
        | KW "CLEAR" -> next st; let silent = accept_kw st "SILENT" in Clear (silent, graph_ref_all st)
        | KW "DROP" -> next st; let silent = accept_kw st "SILENT" in Drop (silent, graph_ref_all st)
        | KW "CREATE" -> next st; let silent = accept_kw st "SILENT" in expect_kw st "GRAPH"; Create (silent, iri st)
        | KW ("ADD" | "MOVE" | "COPY" as k) ->
          next st;
          let silent = accept_kw st "SILENT" in
          let a = graph_or_default st in
          expect_kw st "TO";
          let b = graph_or_default st in
          (match k with "ADD" -> Add_ (silent, a, b) | "MOVE" -> Move (silent, a, b) | _ -> Copy (silent, a, b))
        | KW "INSERT" ->
          next st;
          if accept_kw st "DATA" then begin
            st.no_vars <- Some "INSERT DATA";
            st.in_template <- true;
            let q = quads st ~what:"INSERT DATA" in
            st.no_vars <- None;
            st.in_template <- false;
            List.iter
              (fun qp ->
                List.iter
                  (function
                    | Blank l -> (
                      match Hashtbl.find_opt data_labels l with
                      | Some k when k <> !nth -> fail st "the blank node _:%s in two operations" l
                      | _ -> Hashtbl.replace data_labels l !nth)
                    | _ -> ())
                  [ qp.qt.s; qp.qt.o ])
              q;
            Insert_data q
          end
          else modify st `Insert
        | KW "DELETE" ->
          next st;
          if accept_kw st "DATA" then begin
            st.no_vars <- Some "DELETE DATA";
            st.no_bnodes <- Some "DELETE DATA";
            let q = quads st ~what:"DELETE DATA" in
            st.no_vars <- None;
            st.no_bnodes <- None;
            Delete_data q
          end
          else if accept_kw st "WHERE" then begin
            st.no_bnodes <- Some "DELETE WHERE";
            let q = quads st ~what:"DELETE WHERE" in
            st.no_bnodes <- None;
            Delete_where q
          end
          else modify st `Delete
        | KW "WITH" -> next st; modify st `With
        | t -> fail st "an update operation expected, not %s" (tok_text t)
      in
      ops := op :: !ops;
      if accept st ";" then loop () else if st.tok <> EOF then fail st "';' or the end expected, not %s" (tok_text st.tok)
    end
  in
  loop ();
  List.rev !ops
