(* RDF/XML (RDF 1.1 XML Syntax, W3C Recommendation 2014) over a small XML 1.0 reader of its own.

   The XML: UTF-8, namespaces (Namespaces in XML 1.0), comments, processing instructions, CDATA, character
   references, the five predefined entities. A DOCTYPE's internal subset may declare general entities whose text holds
   no reference and no markup (OWL files write their namespaces so: <!ENTITY owl "http://www.w3.org/2002/07/owl#">), at
   most 1,000 of them, their expansions at most 16 MiB in all: an entity defined by others (the "billion laughs"),
   a parameter entity, an external entity (SYSTEM, PUBLIC: a file or URL read, XXE) are refused. Elements nest at most
   [max_depth] deep.

   The RDF: each child of rdf:RDF (a top-level node element) is read whole as a tree, then its triples are given
   (section 7's grammar) and [boundary] called: a group of a load ends between them. *)

module S = Rdf_src
open Rdf_term

let fail = S.fail

(* ---- the XML reader ---- *)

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
}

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
  while is_name_char (peek x) do Buffer.add_char b (Char.chr (peek x)); skip x done;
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
let rec element x scope depth =
  if depth > x.max_depth then fail x.s "XML: elements nested deeper than %d" x.max_depth;
  let line = x.s.line and col = S.col x.s in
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
  if looking x "/>" then (expect x "/>"; Element { ns; local; qname = qn; attrs; children = []; scope; line; col })
  else begin
    expect x ">";
    let kids = ref [] in
    let rec content () =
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
      while not (looking x "?>") do if peek x < 0 then fail x.s "XML: the declaration not closed"; Buffer.add_char b (Char.chr (peek x land 0xFF)); skip x done;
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

(* ---- RDF/XML ---- *)

let rdf_ns = rdf
let core = [ "RDF"; "ID"; "about"; "parseType"; "resource"; "nodeID"; "datatype" ]
let old = [ "aboutEach"; "aboutEachPrefix"; "bagID" ]

type ctx = {
  x : xml;
  quad : quad -> unit;
  mutable anon : int;
  ids : (string, unit) Hashtbl.t;  (* rdf:ID's IRIs given (each once) *)
}

let fresh c = c.anon <- c.anon + 1; Blank ("#" ^ string_of_int c.anon)

let emit c s p o = c.quad { s; p; o; g = None }

let err _c line col fmt = Printf.ksprintf (fun msg -> raise (S.Error { line; col; msg })) fmt

(* an XML NCName: a NameStartChar but ':' first (the class of Turtle's PN_CHARS_U), then NameChars (PN_CHARS, '.') *)
let is_ncname s =
  let n = String.length s in
  let rec go i first =
    if i >= n then not first
    else
      match Rdf_term.utf8_at s i with
      | -1, _ -> false
      | c, k -> (if first then Rdf_lex.pn_chars_u c else Rdf_lex.pn_chars c || c = 46) && go (i + k) false
  in
  go 0 true

(* an attribute XML reserves (xml:..., or unqualified and starting with "xml"): ignored *)
let reserved a = a.ans = xml_ns || (a.ans = "" && String.length a.alocal >= 3 && String.lowercase_ascii (String.sub a.alocal 0 3) = "xml")

let attr_find attrs ns l = List.find_map (fun a -> if a.ans = ns && a.alocal = l then Some a.avalue else None) attrs

(* the base and the language an element gives its content *)
let base_lang attrs base lang =
  let base = match attr_find attrs xml_ns "base" with Some b -> (let b = match String.index_opt b '#' with Some k -> String.sub b 0 k | None -> b in Rdf_term.resolve ~base b) | None -> base in
  let lang = match attr_find attrs xml_ns "lang" with Some l -> l | None -> lang in
  base, lang

let iri_of c line col base r =
  let r' = Rdf_term.resolve ~base r in
  if not (is_absolute r') then err c line col "the IRI %s is relative and no base resolves it" r else r'

let id_iri c line col base id =
  if not (is_ncname id) then err c line col "rdf:ID %S is not an XML name" id;
  let i = iri_of c line col base ("#" ^ id) in
  if Hashtbl.mem c.ids i then err c line col "rdf:ID %S given twice" id;
  Hashtbl.replace c.ids i ();
  i

(* exclusive canonical XML of a parseType="Literal" element's content (for rdf:XMLLiteral) *)
let xml_literal (children : node list) =
  let b = Buffer.create 256 in
  let esc_text s = String.iter (function '&' -> Buffer.add_string b "&amp;" | '<' -> Buffer.add_string b "&lt;" | '>' -> Buffer.add_string b "&gt;" | '\r' -> Buffer.add_string b "&#xD;" | c -> Buffer.add_char b c) s in
  let esc_attr s = String.iter (function '&' -> Buffer.add_string b "&amp;" | '<' -> Buffer.add_string b "&lt;" | '"' -> Buffer.add_string b "&quot;" | '\t' -> Buffer.add_string b "&#x9;" | '\n' -> Buffer.add_string b "&#xA;" | '\r' -> Buffer.add_string b "&#xD;" | c -> Buffer.add_char b c) s in
  let rec go rendered = function
    | Text t -> esc_text t
    | Element e ->
      let prefix q = match String.index_opt q ':' with Some k -> String.sub q 0 k | None -> "" in
      let used = List.sort_uniq compare (prefix e.qname :: List.filter_map (fun a -> let p = prefix a.aqname in if p = "" || p = "xml" then None else Some p) e.attrs) in
      let decls = List.filter_map (fun p -> match List.assoc_opt p e.scope with Some ns when List.assoc_opt p rendered <> Some ns -> Some (p, ns) | None when p = "" && List.mem_assoc "" rendered -> Some ("", "") | _ -> None) used in
      Buffer.add_char b '<'; Buffer.add_string b e.qname;
      List.iter (fun (p, ns) -> Buffer.add_string b (if p = "" then " xmlns=\"" else " xmlns:" ^ p ^ "=\""); esc_attr ns; Buffer.add_char b '"') (List.sort compare decls);
      let attrs = List.sort (fun a1 a2 -> compare (a1.ans, a1.alocal) (a2.ans, a2.alocal)) e.attrs in
      List.iter (fun a -> Buffer.add_char b ' '; Buffer.add_string b a.aqname; Buffer.add_string b "=\""; esc_attr a.avalue; Buffer.add_char b '"') attrs;
      Buffer.add_char b '>';
      List.iter (go (decls @ rendered)) e.children;
      Buffer.add_string b "</"; Buffer.add_string b e.qname; Buffer.add_char b '>'
  in
  List.iter (go []) children;
  Buffer.contents b

let only_space s = String.for_all (function ' ' | '\t' | '\n' | '\r' -> true | _ -> false) s

let elements c line col children =
  List.filter_map (function Element _ as e -> Some e | Text t -> if only_space t then None else err c line col "text beside elements, where RDF/XML takes elements only") children

let rec node_element c base lang (n : node) : t =
  match n with
  | Text _ -> assert false
  | Element e ->
    let line = e.line and col = e.col in
    if e.ns = rdf_ns && (List.mem e.local core || List.mem e.local old || e.local = "li") then err c line col "rdf:%s may not name a node" e.local;
    let base, lang = base_lang e.attrs base lang in
    let about = attr_find e.attrs rdf_ns "about" and id = attr_find e.attrs rdf_ns "ID" and nid = attr_find e.attrs rdf_ns "nodeID" in
    if List.length (List.filter Option.is_some [ about; id; nid ]) > 1 then err c line col "a node has one of rdf:about, rdf:ID and rdf:nodeID";
    let subject =
      match about, id, nid with
      | Some a, _, _ -> Iri (iri_of c line col base a)
      | _, Some i, _ -> Iri (id_iri c line col base i)
      | _, _, Some n -> if is_ncname n then Blank n else err c line col "rdf:nodeID %S is not an XML name" n
      | None, None, None -> fresh c
    in
    if not (e.ns = rdf_ns && e.local = "Description") then emit c subject rdf_type (Iri (e.ns ^ e.local));
    List.iter
      (fun a ->
        if reserved a then ()
        else if a.ans = rdf_ns && List.mem a.alocal [ "about"; "ID"; "nodeID" ] then ()
        else if a.ans = rdf_ns && (List.mem a.alocal core || List.mem a.alocal old || a.alocal = "li") then err c line col "rdf:%s may not be a node's attribute" a.alocal
        else if a.ans = "" then err c line col "the attribute %s has no namespace" a.aqname
        else if a.ans = rdf_ns && a.alocal = "type" then emit c subject rdf_type (Iri (iri_of c line col base a.avalue))
        else emit c subject (a.ans ^ a.alocal) (Literal { lex = a.avalue; dt = (if lang = "" then xsd_string else lang_string); lang }))
      e.attrs;
    let li = ref 0 in
    List.iter (fun p -> property_element c base lang subject li p) (elements c line col e.children);
    subject

and property_element c base lang subject li (n : node) =
  match n with
  | Text _ -> assert false
  | Element e ->
    let line = e.line and col = e.col in
    let pred =
      if e.ns = rdf_ns && e.local = "li" then (incr li; rdf ^ "_" ^ string_of_int !li)
      else if e.ns = rdf_ns && (List.mem e.local core || List.mem e.local old || e.local = "Description") then err c line col "rdf:%s may not be a property" e.local
      else if e.ns = "" then err c line col "the element %s has no namespace" e.qname
      else e.ns ^ e.local
    in
    let base, lang = base_lang e.attrs base lang in
    let attr l = attr_find e.attrs rdf_ns l in
    let reify o =
      match attr "ID" with
      | Some i ->
        let r = Iri (id_iri c line col base i) in
        emit c r rdf_type (Iri (rdf ^ "Statement")); emit c r (rdf ^ "subject") subject; emit c r (rdf ^ "predicate") (Iri pred); emit c r (rdf ^ "object") o
      | None -> ()
    in
    let triple o = emit c subject pred o; reify o in
    let others =
      List.filter
        (fun a -> not (reserved a || (a.ans = rdf_ns && List.mem a.alocal [ "ID"; "parseType"; "resource"; "nodeID"; "datatype" ])))
        e.attrs
    in
    List.iter (fun a -> if a.ans = rdf_ns && (List.mem a.alocal [ "about"; "RDF"; "li" ] || List.mem a.alocal old) then err c line col "rdf:%s may not be a property's attribute" a.alocal) e.attrs;
    if attr "parseType" <> None && (attr "resource" <> None || attr "nodeID" <> None || attr "datatype" <> None || others <> []) then
      err c line col "rdf:parseType takes no rdf:resource, rdf:nodeID, rdf:datatype or property attribute beside it";
    match attr "parseType" with
    | Some "Resource" ->
      let o = fresh c in
      triple o;
      let li = ref 0 in
      List.iter (fun p -> property_element c base lang o li p) (elements c line col e.children)
    | Some "Collection" ->
      let items = List.map (node_element c base lang) (elements c line col e.children) in
      let rec build = function
        | [] -> Iri rdf_nil
        | x :: r -> let n = fresh c in emit c n rdf_first x; let rest = build r in emit c n rdf_rest rest; n
      in
      triple (build items)
    | Some _ -> triple (Literal { lex = xml_literal e.children; dt = rdf ^ "XMLLiteral"; lang = "" })
    | None ->
      let elems = List.filter (function Element _ -> true | Text _ -> false) e.children in
      if elems <> [] then begin
        match elements c line col e.children with
        | [ one ] ->
          if attr "resource" <> None || attr "nodeID" <> None || attr "datatype" <> None || others <> [] then err c line col "a property with a node inside takes no rdf:resource, rdf:nodeID, rdf:datatype or property attribute";
          triple (node_element c base lang one)
        | _ -> err c line col "a property holds one node"
      end
      else begin
        let text = String.concat "" (List.filter_map (function Text t -> Some t | _ -> None) e.children) in
        let res = attr "resource" and nid = attr "nodeID" in
        if text <> "" || (res = None && nid = None && others = []) then begin
          if res <> None || nid <> None || others <> [] then err c line col "a property with text takes no rdf:resource, rdf:nodeID or property attribute";
          match attr "datatype" with
          | Some d -> triple (Literal { lex = text; dt = iri_of c line col base d; lang = "" })
          | None -> triple (Literal { lex = text; dt = (if lang = "" then xsd_string else lang_string); lang })
        end
        else begin
          if attr "datatype" <> None then err c line col "rdf:datatype on an empty property";
          let o =
            match res, nid with
            | Some _, Some _ -> err c line col "rdf:resource and rdf:nodeID together"
            | Some r, None -> Iri (iri_of c line col base r)
            | None, Some n -> if is_ncname n then Blank n else err c line col "rdf:nodeID %S is not an XML name" n
            | None, None -> fresh c
          in
          List.iter
            (fun a ->
              if a.ans = rdf_ns && a.alocal = "type" then emit c o rdf_type (Iri (iri_of c line col base a.avalue))
              else if a.ans = "" then err c line col "the attribute %s has no namespace" a.aqname
              else emit c o (a.ans ^ a.alocal) (Literal { lex = a.avalue; dt = (if lang = "" then xsd_string else lang_string); lang }))
            others;
          triple o
        end
      end

let parse ?(base = "") ?(max_depth = 256) (s : S.t) ~(quad : quad -> unit) ~(boundary : unit -> unit) =
  let x = { s; b = Buffer.create 64; entities = Hashtbl.create 16; expanded = 0; max_depth } in
  let c = { x; quad; anon = 0; ids = Hashtbl.create 64 } in
  let base = match String.index_opt base '#' with Some k -> String.sub base 0 k | None -> base in
  prolog x;
  if peek x <> 60 then fail s "XML: an element was expected";
  (* the root: rdf:RDF read element by element, any other element whole as one node *)
  let line = s.line and col = S.col s in
  let save = s.pos in
  ignore save;
  (* read the root's start tag by hand, so that rdf:RDF's children come one at a time *)
  expect x "<";
  let qn = name x in
  let raw = ref [] in
  let rec attrs () =
    skip_ws x;
    match peek x with
    | 47 | 62 -> ()
    | _ -> let an = name x in skip_ws x; expect x "="; skip_ws x; let v = attr_value x in raw := (an, v) :: !raw; attrs ()
  in
  attrs ();
  let raw = List.rev !raw in
  let scope = List.fold_left (fun sc (an, v) -> if an = "xmlns" then ("", v) :: sc else if String.length an > 6 && String.sub an 0 6 = "xmlns:" then (String.sub an 6 (String.length an - 6), v) :: sc else sc) [] raw in
  let ns, local = resolve_name x scope ~elem:true qn in
  let attrs =
    List.filter_map (fun (an, v) -> if an = "xmlns" || (String.length an > 6 && String.sub an 0 6 = "xmlns:") then None else let ans, alocal = resolve_name x scope ~elem:false an in Some { ans; alocal; aqname = an; avalue = v }) raw
  in
  let empty = looking x "/>" in
  if empty then expect x "/>" else expect x ">";
  if ns = rdf_ns && local = "RDF" then begin
    let base, lang = base_lang attrs base "" in
    if not empty then begin
      let rec children () =
        if looking x "</" then begin
          expect x "</"; let en = name x in if en <> qn then fail s "XML: </%s> closes <%s>" en qn; skip_ws x; expect x ">"
        end
        else if looking x "<!--" then (skip_comment x; children ())
        else if looking x "<?" then (skip_pi x; children ())
        else if peek x = 60 then begin
          let n = element x scope 1 in
          ignore (node_element c base lang n);
          boundary ();
          children ()
        end
        else if peek x < 0 then fail s "XML: <%s> not closed" qn
        else (let t = char_data x in if not (only_space t) then fail s "RDF/XML: text inside rdf:RDF"; children ())
      in
      children ()
    end
  end
  else begin
    (* one node element as the root: read its content as element would *)
    let kids = ref [] in
    if not empty then begin
      let rec content () =
        if looking x "</" then (expect x "</"; let en = name x in if en <> qn then fail s "XML: </%s> closes <%s>" en qn; skip_ws x; expect x ">")
        else if looking x "<!--" then (skip_comment x; content ())
        else if looking x "<?" then (skip_pi x; content ())
        else if peek x = 60 then (kids := element x scope 1 :: !kids; content ())
        else if peek x < 0 then fail s "XML: <%s> not closed" qn
        else (kids := Text (char_data x) :: !kids; content ())
      in
      content ()
    end;
    ignore (node_element c base "" (Element { ns; local; qname = qn; attrs; children = List.rev !kids; scope; line; col }));
    boundary ()
  end;
  (* only comments, PIs and space after the root *)
  let rec tail () =
    skip_ws x;
    if looking x "<!--" then (skip_comment x; tail ())
    else if looking x "<?" then (skip_pi x; tail ())
    else if peek x >= 0 then fail s "XML: something after the root element"
  in
  tail ()
