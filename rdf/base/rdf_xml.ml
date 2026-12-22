(* RDF/XML (RDF 1.1 XML Syntax, W3C Recommendation 2014) over the small XML 1.0 reader of Rdf_xmllex (UTF-8,
   namespaces, entities of the internal subset only: its header says what it refuses).

   The RDF: each child of rdf:RDF (a top-level node element) is read whole as a tree, then its triples are given
   (section 7's grammar) and [boundary] called: a group of a load ends between them. *)

module S = Rdf_src
open Rdf_term
open Rdf_xmllex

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
  let x = make ~max_depth s in
  let c = { x; quad; anon = 0; ids = Hashtbl.create 64 } in
  let base = match String.index_opt base '#' with Some k -> String.sub base 0 k | None -> base in
  prolog x;
  if peek x <> 60 then fail s "XML: an element was expected";
  (* the root: rdf:RDF read element by element, any other element whole as one node *)
  let line = s.line and col = S.col s in
  (* the root's start tag read alone, so that rdf:RDF's children come one at a time *)
  let t = start_tag x [] in
  if t.tns = rdf_ns && t.tlocal = "RDF" then begin
    let base, lang = base_lang t.tattrs base "" in
    if not t.empty then
      root_children x t
        ~text:(fun t -> if not (only_space t) then fail s "RDF/XML: text inside rdf:RDF")
        (fun n -> ignore (node_element c base lang n); boundary ())
  end
  else begin
    (* one node element as the root: read its content as element would, the source's limit in all *)
    let kids = ref [] and start = s.base + s.pos in
    let within () = if s.base + s.pos - start > s.limit then fail s "RDF/XML: a root node element of more than %d bytes (a limit): put its nodes in rdf:RDF" s.limit in
    if not t.empty then root_children x t ~text:(fun t -> within (); kids := Text t :: !kids) (fun n -> within (); kids := n :: !kids);
    ignore
      (node_element c base ""
         (Element { ns = t.tns; local = t.tlocal; qname = t.tqname; attrs = t.tattrs; children = List.rev !kids; scope = t.tscope; line; col }));
    boundary ()
  end;
  after_root x
