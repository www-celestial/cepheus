(* RDF terms (RDF 1.1 Concepts, section 3), the IRIs' resolution against a base (RFC 3986, section 5.2) and the bytes
   the syntaxes share: UTF-8 (RFC 3629) and the escapes of N-Triples. *)

type t =
  | Iri of string
  | Blank of string  (* a label as the document wrote it; one a parser made starts with '#' (no document can write it) *)
  | Literal of { lex : string; dt : string; lang : string }  (* lang "" but for rdf:langString *)

(* a quad: subject, predicate (an IRI), object, graph (None: the default graph) *)
type quad = { s : t; p : string; o : t; g : t option }

let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
let rdfs = "http://www.w3.org/2000/01/rdf-schema#"
let xsd = "http://www.w3.org/2001/XMLSchema#"
let owl = "http://www.w3.org/2002/07/owl#"
let rdf_type = rdf ^ "type"
let rdf_first = rdf ^ "first"
let rdf_rest = rdf ^ "rest"
let rdf_nil = rdf ^ "nil"
let lang_string = rdf ^ "langString"
let xsd_string = xsd ^ "string"
let xsd_integer = xsd ^ "integer"
let xsd_decimal = xsd ^ "decimal"
let xsd_double = xsd ^ "double"
let xsd_boolean = xsd ^ "boolean"

let literal ?(lang = "") ?dt lex =
  let dt = match dt with Some d -> d | None -> if lang = "" then xsd_string else lang_string in
  Literal { lex; dt; lang }

(* ---- UTF-8 ---- *)

let add_utf8 b c =
  if c < 0x80 then Buffer.add_char b (Char.unsafe_chr c)
  else if c < 0x800 then begin
    Buffer.add_char b (Char.unsafe_chr (0xC0 lor (c lsr 6)));
    Buffer.add_char b (Char.unsafe_chr (0x80 lor (c land 0x3F)))
  end
  else if c < 0x10000 then begin
    Buffer.add_char b (Char.unsafe_chr (0xE0 lor (c lsr 12)));
    Buffer.add_char b (Char.unsafe_chr (0x80 lor ((c lsr 6) land 0x3F)));
    Buffer.add_char b (Char.unsafe_chr (0x80 lor (c land 0x3F)))
  end
  else begin
    Buffer.add_char b (Char.unsafe_chr (0xF0 lor (c lsr 18)));
    Buffer.add_char b (Char.unsafe_chr (0x80 lor ((c lsr 12) land 0x3F)));
    Buffer.add_char b (Char.unsafe_chr (0x80 lor ((c lsr 6) land 0x3F)));
    Buffer.add_char b (Char.unsafe_chr (0x80 lor (c land 0x3F)))
  end

(* the code point at byte i of s and its length in bytes, or (-1, 1) for bytes that are not UTF-8 (overlong forms,
   surrogates and code points past U+10FFFF refused, as RFC 3629 says) *)
let utf8_at s i =
  let n = String.length s in
  let c0 = Char.code (String.unsafe_get s i) in
  let cont k = if i + k < n then let c = Char.code (String.unsafe_get s (i + k)) in if c land 0xC0 = 0x80 then c land 0x3F else -1 else -1 in
  if c0 < 0x80 then c0, 1
  else if c0 < 0xC2 then -1, 1
  else if c0 < 0xE0 then (let c1 = cont 1 in if c1 < 0 then -1, 1 else ((c0 land 0x1F) lsl 6) lor c1, 2)
  else if c0 < 0xF0 then begin
    let c1 = cont 1 and c2 = cont 2 in
    if c1 < 0 || c2 < 0 then -1, 1
    else
      let c = ((c0 land 0x0F) lsl 12) lor (c1 lsl 6) lor c2 in
      if c < 0x800 || (c >= 0xD800 && c <= 0xDFFF) then -1, 1 else c, 3
  end
  else if c0 < 0xF5 then begin
    let c1 = cont 1 and c2 = cont 2 and c3 = cont 3 in
    if c1 < 0 || c2 < 0 || c3 < 0 then -1, 1
    else
      let c = ((c0 land 0x07) lsl 18) lor (c1 lsl 12) lor (c2 lsl 6) lor c3 in
      if c < 0x10000 || c > 0x10FFFF then -1, 1 else c, 4
  end
  else -1, 1

(* the first byte of s that does not start a UTF-8 character, or -1 *)
let bad_utf8 s =
  let n = String.length s in
  let rec go i =
    if i >= n then -1
    else if Char.code (String.unsafe_get s i) < 0x80 then go (i + 1)
    else match utf8_at s i with -1, _ -> i | _, k -> go (i + k)
  in
  go 0

(* ---- IRIs: RFC 3986 ---- *)

(* the scheme of an IRI ([A-Za-z][A-Za-z0-9+.-]* ':'), or None: a relative reference *)
let scheme_end s =
  let n = String.length s in
  let alpha c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') in
  if n = 0 || not (alpha s.[0]) then None
  else
    let rec go i =
      if i >= n then None
      else
        match s.[i] with
        | ':' -> Some i
        | c when alpha c || (c >= '0' && c <= '9') || c = '+' || c = '-' || c = '.' -> go (i + 1)
        | _ -> None
    in
    go 1

let is_absolute s = scheme_end s <> None

(* the five parts of a reference (RFC 3986, appendix B): scheme, authority, path, query, fragment *)
type parts = { scheme : string option; authority : string option; path : string; query : string option; fragment : string option }

let split s =
  let n = String.length s in
  let scheme, i = match scheme_end s with Some k -> Some (String.sub s 0 k), k + 1 | None -> None, 0 in
  let upto i stops = let rec go j = if j >= n || String.contains stops s.[j] then j else go (j + 1) in go i in
  let authority, i =
    if i + 1 < n && s.[i] = '/' && s.[i + 1] = '/' then let j = upto (i + 2) "/?#" in Some (String.sub s (i + 2) (j - i - 2)), j
    else None, i
  in
  let j = upto i "?#" in
  let path = String.sub s i (j - i) in
  let query, j = if j < n && s.[j] = '?' then let k = upto (j + 1) "#" in Some (String.sub s (j + 1) (k - j - 1)), k else None, j in
  let fragment = if j < n && s.[j] = '#' then Some (String.sub s (j + 1) (n - j - 1)) else None in
  { scheme; authority; path; query; fragment }

(* RFC 3986, 5.2.4 *)
let remove_dot_segments path =
  let n = String.length path in
  let out = ref [] in  (* segments, each with its leading '/' or not, newest first *)
  let i = ref 0 in
  let starts s = let k = String.length s in !i + k <= n && String.sub path !i k = s in
  while !i < n do
    if starts "../" then i := !i + 3
    else if starts "./" then i := !i + 2
    else if starts "/./" then i := !i + 2
    else if !i + 2 = n && starts "/." then begin out := "/" :: !out; i := n end
    else if starts "/../" then begin i := !i + 3; (match !out with _ :: r -> out := r | [] -> ()) end
    else if !i + 3 = n && starts "/.." then begin i := n; (match !out with _ :: r -> out := r | [] -> ()); out := "/" :: !out end
    else if (!i + 1 = n && starts ".") || (!i + 2 = n && starts "..") then i := n
    else begin
      let j = if path.[!i] = '/' then !i + 1 else !i in
      let k = match String.index_from_opt path j '/' with Some k -> k | None -> n in
      out := String.sub path !i (k - !i) :: !out;
      i := k
    end
  done;
  String.concat "" (List.rev !out)

let recompose p =
  let b = Buffer.create 64 in
  Option.iter (fun s -> Buffer.add_string b s; Buffer.add_char b ':') p.scheme;
  Option.iter (fun a -> Buffer.add_string b "//"; Buffer.add_string b a) p.authority;
  Buffer.add_string b p.path;
  Option.iter (fun q -> Buffer.add_char b '?'; Buffer.add_string b q) p.query;
  Option.iter (fun f -> Buffer.add_char b '#'; Buffer.add_string b f) p.fragment;
  Buffer.contents b

(* RFC 3986, 5.2.2: the target of reference r against base (an absolute IRI; "" when none: r is returned as is) *)
let resolve ~base r =
  if base = "" || is_absolute r then (if is_absolute r then recompose { (split r) with path = remove_dot_segments (split r).path } else r)
  else
    let b = split base and r' = split r in
    let t =
      if r'.authority <> None then { r' with scheme = b.scheme; path = remove_dot_segments r'.path }
      else if r'.path = "" then { b with query = (if r'.query <> None then r'.query else b.query); fragment = r'.fragment }
      else if r'.path.[0] = '/' then { b with path = remove_dot_segments r'.path; query = r'.query; fragment = r'.fragment }
      else
        let merged =
          if b.authority <> None && b.path = "" then "/" ^ r'.path
          else match String.rindex_opt b.path '/' with Some k -> String.sub b.path 0 (k + 1) ^ r'.path | None -> r'.path
        in
        { b with path = remove_dot_segments merged; query = r'.query; fragment = r'.fragment }
    in
    recompose t

(* ---- the bytes of N-Triples (and of Turtle's strings and IRIs) ---- *)

(* an IRI as N-Triples writes it, between < >: the characters IRIREF refuses written as \u escapes *)
let add_iri b s =
  Buffer.add_char b '<';
  String.iter
    (fun c ->
      match c with
      | '\000' .. ' ' | '<' | '>' | '"' | '{' | '}' | '|' | '^' | '`' | '\\' -> Printf.bprintf b "\\u%04X" (Char.code c)
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '>'

(* a literal's lexical form between double quotes: the quote, the backslash, LF and CR escaped (the only ones
   N-Triples' canonical form escapes), and the other control characters as \u escapes, so that a line holds one
   triple *)
let add_string b s =
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\000' .. '\031' | '\127' -> Printf.bprintf b "\\u%04X" (Char.code c)
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"'

(* a blank node's label as N-Triples writes it: as it is when PN_CHARS takes it (ASCII letters, digits, '_', inner
   '-' and '.', and characters past ASCII), else "x_" and its bytes in hexadecimal (as is a label that starts with
   "x_"), so that two labels never write the same *)
let add_blank b l =
  Buffer.add_string b "_:";
  let n = String.length l in
  let ok =
    n > 0
    && not (n >= 2 && l.[0] = 'x' && l.[1] = '_')
    && (match l.[0] with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | c -> Char.code c >= 0x80)
    && l.[n - 1] <> '.'
    && String.for_all (fun c -> match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' | '.' -> true | c -> Char.code c >= 0x80) l
  in
  if ok then Buffer.add_string b l
  else begin
    Buffer.add_string b "x_";
    String.iter (fun c -> Printf.bprintf b "%02x" (Char.code c)) l
  end

let add_term b = function
  | Iri s -> add_iri b s
  | Blank l -> add_blank b l
  | Literal { lex; dt; lang } ->
    add_string b lex;
    if lang <> "" then (Buffer.add_char b '@'; Buffer.add_string b lang)
    else if dt <> xsd_string then (Buffer.add_string b "^^"; add_iri b dt)

let to_string t = let b = Buffer.create 64 in add_term b t; Buffer.contents b

let compare_term (a : t) (b : t) = compare a b
