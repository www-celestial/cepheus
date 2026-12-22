(* A small XML 1.0 reader, the one of RDF/XML and OWL/XML: UTF-8, namespaces (Namespaces in XML 1.0), comments,
   processing instructions, CDATA, character references, the five predefined entities. A DOCTYPE's internal subset may
   declare general entities whose text holds no reference and no markup (OWL files write their namespaces so:
   <!ENTITY owl "http://www.w3.org/2002/07/owl#">), at most 1,000 of them, their expansions at most 16 MiB in all: an
   entity defined by others (the "billion laughs"), a parameter entity, an external entity (SYSTEM, PUBLIC: a file or
   URL read, XXE) are refused. Elements nest at most [max_depth] deep. A reader reads its root's start tag, then its
   children one at a time, each read whole as a tree: of max_node bytes at most, and each text, name or attribute's
   value of Rdf_lex.max_term bytes. *)

module S = Rdf_src

let fail = S.fail

type attr = { ans : string; alocal : string; aqname : string; avalue : string }

type node =
  | Element of { ns : string; local : string; qname : string; attrs : attr list; children : node list; scope : (string * string) list; line : int; col : int }
  | Text of string

type xml = {
  s : S.t;
  b : Buffer.t;
  entities : (string, string) Hashtbl.t;
  mutable expanded : int;
  max_depth : int;
  mutable start : int;  (* the offset where the root's child being read starts *)
}

(* the bytes of one child of the root, all it holds: 16 MiB, so that the tree a reader holds stays bounded *)
let max_node = 16 lsl 20

let room x b = Rdf_lex.room x.s b

let xml_ns = "http://www.w3.org/XML/1998/namespace"

let is_name_start c = (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c = 95 || c = 58 || c >= 0x80
let is_name_char c = is_name_start c || (c >= 48 && c <= 57) || c = 45 || c = 46

let peek x = S.peek x.s
let at x k = S.peek_at x.s k
let skip x = S.skip x.s

let skip_ws x = while (match peek x with 32 | 9 | 10 | 13 -> true | _ -> false) do skip x done

let looking x w = let n = String.length w in let rec ok i = i >= n || (at x i = Char.code w.[i] && ok (i + 1)) in ok 0

let expect x w = if looking x w then for _ = 1 to String.length w do skip x done else fail x.s "XML: %s was expected" w

let name x =
  let b = Buffer.create 16 in
  if not (is_name_start (peek x)) then fail x.s "XML: a name was expected";
  while is_name_char (peek x) do room x b; Buffer.add_char b (Char.chr (peek x)); skip x done;
  Buffer.contents b

(* a reference after '&': a character's UTF-8, or an entity's text *)
let reference x b =
  skip x;
  if peek x = 35 then begin
    skip x;
    let hex = peek x = 120 in
    if hex then skip x;
    let v = ref 0 and n = ref 0 in
    while (let c = peek x in c <> 59 && c >= 0) do
      let c = peek x in
      let d = if hex then Rdf_lex.hexval c else if c >= 48 && c <= 57 then c - 48 else -1 in
      if d < 0 then fail x.s "XML: a character reference holds a wrong digit";
      v := (!v * if hex then 16 else 10) + d;
      if !v > 0x10FFFF then fail x.s "XML: a character reference past U+10FFFF";
      incr n; skip x
    done;
    expect x ";";
    let c = !v in
    if !n = 0 || c = 0 || (c >= 0xD800 && c <= 0xDFFF) || c = 0xFFFE || c = 0xFFFF || (c < 0x20 && c <> 9 && c <> 10 && c <> 13) then fail x.s "XML: a character reference to no character of XML";
    Rdf_term.add_utf8 b c
  end
  else begin
    let n = name x in
    expect x ";";
    match n with
    | "lt" -> Buffer.add_char b '<'
    | "gt" -> Buffer.add_char b '>'
    | "amp" -> Buffer.add_char b '&'
    | "apos" -> Buffer.add_char b '\''
    | "quot" -> Buffer.add_char b '"'
    | _ -> (
      match Hashtbl.find_opt x.entities n with
      | Some t ->
        x.expanded <- x.expanded + String.length t;
        if x.expanded > 16 lsl 20 then fail x.s "XML: entities expanded past 16 MiB: refused";
        Buffer.add_string b t
      | None -> fail x.s "XML: the entity &%s; is not declared" n)
  end

(* text up to '<' *)
let char_data x =
  let b = Buffer.create 64 in
  let rec go () =
    room x b;
    match peek x with
    | -1 | 60 -> ()
    | 38 -> reference x b; go ()
    | 93 when looking x "]]>" -> fail x.s "XML: ]]> in text"
    | c when c < 0x80 ->
      if c < 0x20 && c <> 9 && c <> 10 && c <> 13 then fail x.s "XML: a control character in text";
      if c = 13 then (skip x; if peek x <> 10 then Buffer.add_char b '\n') else (Buffer.add_char b (Char.chr c); skip x);
      go ()
    | c -> skip x; Rdf_term.add_utf8 b (Rdf_lex.utf8_rest x.s c); go ()
  in
  go ();
  Buffer.contents b

let attr_value x =
  let q = peek x in
  if q <> 34 && q <> 39 then fail x.s "XML: an attribute's value is in quotes";
  skip x;
  let b = Buffer.create 32 in
  let rec go () =
    room x b;
    match peek x with
    | -1 -> fail x.s "XML: an attribute's value not closed"
    | c when c = q -> skip x
    | 60 -> fail x.s "XML: '<' in an attribute's value"
    | 38 -> reference x b; go ()
    | 9 | 10 | 13 -> Buffer.add_char b ' '; skip x; go ()
    | c when c < 0x80 -> Buffer.add_char b (Char.chr c); skip x; go ()
    | c -> skip x; Rdf_term.add_utf8 b (Rdf_lex.utf8_rest x.s c); go ()
  in
  go ();
  Buffer.contents b

let skip_comment x = expect x "<!--"; while not (looking x "-->") do if peek x < 0 then fail x.s "XML: a comment not closed"; skip x done; expect x "-->"
let skip_pi x = expect x "<?"; while not (looking x "?>") do if peek x < 0 then fail x.s "XML: a processing instruction not closed"; skip x done; expect x "?>"

(* <!DOCTYPE name [ ... ]>: general entities kept, the other declarations skipped *)
let doctype x =
  expect x "<!DOCTYPE";
  skip_ws x;
  ignore (name x);
  skip_ws x;
  if looking x "SYSTEM" || looking x "PUBLIC" then fail x.s "XML: an external DTD is refused (it would read a file or a URL)";
  if peek x = 91 then begin
    skip x;
    let rec decls () =
      skip_ws x;
      if peek x = 93 then skip x
      else if looking x "<!--" then (skip_comment x; decls ())
      else if looking x "<?" then (skip_pi x; decls ())
      else if looking x "<!ENTITY" then begin
        expect x "<!ENTITY";
        skip_ws x;
        if peek x = 37 then fail x.s "XML: a parameter entity is refused";
        let n = name x in
        skip_ws x;
        if looking x "SYSTEM" || looking x "PUBLIC" then fail x.s "XML: the external entity %s is refused (it would read a file or a URL)" n;
        let q = peek x in
        if q <> 34 && q <> 39 then fail x.s "XML: an entity's value is in quotes";
        skip x;
        let b = Buffer.create 64 in
        while peek x <> q do
          room x b;
          let c = peek x in
          if c < 0 then fail x.s "XML: an entity's value not closed";
          if c = 38 && at x 1 = 35 then reference x b
          else if c = 38 || c = 37 || c = 60 then
            fail x.s "XML: the entity %s holds a reference or markup: refused (entities made of entities can grow without bound)" n
          else (if c < 0x80 then Buffer.add_char b (Char.chr c) else Rdf_term.add_utf8 b (skip x; Rdf_lex.utf8_rest x.s c); if c < 0x80 then skip x)
        done;
        skip x;
        skip_ws x;
        expect x ">";
        if Hashtbl.length x.entities >= 1000 then fail x.s "XML: more than 1,000 entities";
        if not (Hashtbl.mem x.entities n) then Hashtbl.replace x.entities n (Buffer.contents b);
        decls ()
      end
      else if looking x "<!" then begin
        (* ELEMENT, ATTLIST, NOTATION: skipped, quotes respected *)
        while peek x <> 62 do
          let c = peek x in
          if c < 0 then fail x.s "XML: a declaration not closed";
          if c = 34 || c = 39 then (skip x; while peek x <> c && peek x >= 0 do skip x done);
          skip x
        done;
        skip x;
        decls ()
      end
      else if peek x = 37 then fail x.s "XML: a parameter entity is refused"
      else fail x.s "XML: a declaration was expected in the DOCTYPE"
    in
    decls ();
    skip_ws x
  end;
  expect x ">"

let resolve_name x scope ~elem qn =
  match String.index_opt qn ':' with
  | Some k ->
    let p = String.sub qn 0 k and l = String.sub qn (k + 1) (String.length qn - k - 1) in
    if p = "xml" then xml_ns, l
    else (match List.assoc_opt p scope with Some ns when ns <> "" -> ns, l | _ -> fail x.s "XML: the prefix %s is not declared" p)
  | None -> if elem then (match List.assoc_opt "" scope with Some ns -> ns, qn | None -> "", qn) else "", qn

(* an element, its '<' next: the tree *)
(** A start tag, its '<' next, read to its '>' or '/>': its qualified name, namespace and local name, its attributes
    (the namespace declarations taken out, into the scope), the scope inside it, and whether it was empty ('/>') *)
type tag = { tqname : string; tns : string; tlocal : string; tattrs : attr list; tscope : (string * string) list; empty : bool }

let start_tag x scope =
  expect x "<";
  let qn = name x in
  let raw = ref [] in
  let rec attrs () =
    skip_ws x;
    match peek x with
    | 47 | 62 -> ()
    | _ ->
      let an = name x in
      skip_ws x; expect x "="; skip_ws x;
      let v = attr_value x in
      if List.mem_assoc an !raw then fail x.s "XML: the attribute %s twice" an;
      raw := (an, v) :: !raw;
      attrs ()
  in
  attrs ();
  let raw = List.rev !raw in
  let scope =
    List.fold_left
      (fun sc (an, v) ->
        if an = "xmlns" then ("", v) :: sc
        else if String.length an > 6 && String.sub an 0 6 = "xmlns:" then (String.sub an 6 (String.length an - 6), v) :: sc
        else sc)
      scope raw
  in
  let ns, local = resolve_name x scope ~elem:true qn in
  let attrs =
    List.filter_map
      (fun (an, v) ->
        if an = "xmlns" || (String.length an > 6 && String.sub an 0 6 = "xmlns:") then None
        else let ans, alocal = resolve_name x scope ~elem:false an in Some { ans; alocal; aqname = an; avalue = v })
      raw
  in
  let empty = looking x "/>" in
  if empty then expect x "/>" else expect x ">";
  { tqname = qn; tns = ns; tlocal = local; tattrs = attrs; tscope = scope; empty }

(** An element, its '<' next, read whole as a tree *)
let rec element x scope depth =
  if depth > x.max_depth then fail x.s "XML: elements nested deeper than %d" x.max_depth;
  let line = x.s.line and col = S.col x.s in
  let { tqname = qn; tns = ns; tlocal = local; tattrs = attrs; tscope = scope; empty } = start_tag x scope in
  if empty then Element { ns; local; qname = qn; attrs; children = []; scope; line; col }
  else begin
    let kids = ref [] in
    let rec content () =
      if x.s.base + x.s.pos - x.start > max_node then
        fail x.s "XML: a child of the root of more than %d bytes (a limit): write its content in several" max_node;
      if looking x "</" then begin
        expect x "</";
        let en = name x in
        if en <> qn then fail x.s "XML: </%s> closes <%s>" en qn;
        skip_ws x; expect x ">"
      end
      else if looking x "<!--" then (skip_comment x; content ())
      else if looking x "<?" then (skip_pi x; content ())
      else if looking x "<![CDATA[" then begin
        expect x "<![CDATA[";
        let b = Buffer.create 64 in
        while not (looking x "]]>") do
          room x b;
          let c = peek x in
          if c < 0 then fail x.s "XML: a CDATA section not closed";
          if c < 0x80 then (Buffer.add_char b (Char.chr c); skip x) else (skip x; Rdf_term.add_utf8 b (Rdf_lex.utf8_rest x.s c))
        done;
        expect x "]]>";
        kids := Text (Buffer.contents b) :: !kids;
        content ()
      end
      else if peek x = 60 then (kids := element x scope (depth + 1) :: !kids; content ())
      else if peek x < 0 then fail x.s "XML: <%s> not closed" qn
      else (let t = char_data x in kids := Text t :: !kids; content ())
    in
    content ();
    (* adjacent texts joined *)
    let rec join acc = function Text a :: Text b :: r -> join acc (Text (b ^ a) :: r) | n :: r -> join (n :: acc) r | [] -> acc in
    Element { ns; local; qname = qn; attrs; children = join [] !kids; scope; line; col }
  end

(* the prolog: the XML declaration, comments, PIs, the DOCTYPE; the root's '<' next *)
let prolog x =
  if at x 0 = 0xEF && at x 1 = 0xBB && at x 2 = 0xBF then (skip x; skip x; skip x);
  if at x 0 = 0xFE || at x 0 = 0xFF then fail x.s "XML: UTF-16 is not read: write the file in UTF-8";
  let rec go () =
    skip_ws x;
    if looking x "<?xml " || looking x "<?xml?" then begin
      (* the encoding, if named, must be UTF-8 (or its subset ASCII) *)
      let b = Buffer.create 64 in
      while not (looking x "?>") do if peek x < 0 then fail x.s "XML: the declaration not closed"; room x b; Buffer.add_char b (Char.chr (peek x land 0xFF)); skip x done;
      expect x "?>";
      let d = String.lowercase_ascii (Buffer.contents b) in
      (match Rdf_util.find_sub d "encoding" with
       | Some k ->
         let rest = String.sub d k (String.length d - k) in
         if not (Rdf_util.find_sub rest "utf-8" <> None || Rdf_util.find_sub rest "utf8" <> None || Rdf_util.find_sub rest "ascii" <> None) then
           fail x.s "XML: only UTF-8 is read"
       | None -> ());
      go ()
    end
    else if looking x "<!--" then (skip_comment x; go ())
    else if looking x "<?" then (skip_pi x; go ())
    else if looking x "<!DOCTYPE" then (doctype x; go ())
  in
  go ()

(** The content of the root element of start tag [t] (not empty), one child at a time: each child element read whole
    and given to [f] (a reader gives its triples there, then ends a group), each text to [text], comments and
    processing instructions skipped; its end tag read *)
let root_children x t ~text f =
  let rec go () =
    if looking x "</" then begin
      expect x "</"; let en = name x in if en <> t.tqname then fail x.s "XML: </%s> closes <%s>" en t.tqname; skip_ws x; expect x ">"
    end
    else if looking x "<!--" then (skip_comment x; go ())
    else if looking x "<?" then (skip_pi x; go ())
    else if peek x = 60 then (x.start <- x.s.base + x.s.pos; f (element x t.tscope 1); go ())
    else if peek x < 0 then fail x.s "XML: <%s> not closed" t.tqname
    else (text (char_data x); go ())
  in
  go ()

(** After the root element: only comments, processing instructions and space *)
let after_root x =
  let rec go () =
    skip_ws x;
    if looking x "<!--" then (skip_comment x; go ())
    else if looking x "<?" then (skip_pi x; go ())
    else if peek x >= 0 then fail x.s "XML: something after the root element"
  in
  go ()

(** The reader of a source, elements nested at most [max_depth] deep *)
let make ~max_depth s = { s; b = Buffer.create 64; entities = Hashtbl.create 16; expanded = 0; max_depth; start = 0 }

let only_space s = String.for_all (function ' ' | '\t' | '\n' | '\r' -> true | _ -> false) s

(** An attribute XML reserves (xml:..., or unqualified and starting with "xml") *)
let reserved a = a.ans = xml_ns || (a.ans = "" && String.length a.alocal >= 3 && String.lowercase_ascii (String.sub a.alocal 0 3) = "xml")

(** The value of the attribute of namespace [ns] and local name [l] *)
let attr_find attrs ns l = List.find_map (fun a -> if a.ans = ns && a.alocal = l then Some a.avalue else None) attrs

(** The base and the language an element gives its content (xml:base resolved against the base outside, without its
    fragment; xml:lang) *)
let base_lang attrs base lang =
  let base = match attr_find attrs xml_ns "base" with Some b -> (let b = match String.index_opt b '#' with Some k -> String.sub b 0 k | None -> b in Rdf_term.resolve ~base b) | None -> base in
  let lang = match attr_find attrs xml_ns "lang" with Some l -> l | None -> lang in
  base, lang
