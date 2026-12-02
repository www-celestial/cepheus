(* SPARQL 1.1's results formats: Query Results JSON Format, Query Results XML Format (Second Edition), Query Results
   CSV and TSV Formats (W3C Recommendations, 2013): writers for a query's answer, and readers (for the W3C test
   suites, and a client of a remote SERVICE). A row's terms are named already (no Thing): IRIs, blank nodes, literals. *)

module S = Sparql_term
module T = Cepheus_rdf_base.Rdf_term
module X = Cepheus_rdf_base.Rdf_xml
module J = Cepheus_rdf_base.Rdf_json

type rows = { vars : string list; rows : S.t option list list }

(* ---- writers: each takes a [string -> unit] that gets the text in pieces ---- *)

let json_string b s =
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c when Char.code c < 0x20 -> Printf.bprintf b "\\u%04x" (Char.code c)
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"'

let json_term b (t : S.t) =
  match t with
  | S.Iri s -> Buffer.add_string b "{\"type\":\"uri\",\"value\":"; json_string b s; Buffer.add_char b '}'
  | S.Bnode l -> Buffer.add_string b "{\"type\":\"bnode\",\"value\":"; json_string b l; Buffer.add_char b '}'
  | S.Lit { lex; dt; lang } ->
    Buffer.add_string b "{\"type\":\"literal\",\"value\":";
    json_string b lex;
    if lang <> "" then (Buffer.add_string b ",\"xml:lang\":"; json_string b lang)
    else if dt <> S.xsd_string then (Buffer.add_string b ",\"datatype\":"; json_string b dt);
    Buffer.add_char b '}'
  | S.Thing x -> Buffer.add_string b (Printf.sprintf "{\"type\":\"bnode\",\"value\":\"b%d\"}" x)

let flush_every = 65536

let write_json (out : string -> unit) (r : rows) =
  let b = Buffer.create 65536 in
  Buffer.add_string b "{\"head\":{\"vars\":[";
  List.iteri (fun i v -> if i > 0 then Buffer.add_char b ','; json_string b v) r.vars;
  Buffer.add_string b "]},\"results\":{\"bindings\":[";
  List.iteri
    (fun i row ->
      if i > 0 then Buffer.add_char b ',';
      Buffer.add_char b '{';
      let first = ref true in
      List.iter2
        (fun v t -> match t with Some t -> (if not !first then Buffer.add_char b ','); first := false; json_string b v; Buffer.add_char b ':'; json_term b t | None -> ())
        r.vars row;
      Buffer.add_char b '}';
      if Buffer.length b > flush_every then (out (Buffer.contents b); Buffer.clear b))
    r.rows;
  Buffer.add_string b "]}}\n";
  out (Buffer.contents b)

let write_json_bool out v = out (Printf.sprintf "{\"head\":{},\"boolean\":%b}\n" v)

let xml_escape b s =
  String.iter
    (function
      | '<' -> Buffer.add_string b "&lt;" | '>' -> Buffer.add_string b "&gt;" | '&' -> Buffer.add_string b "&amp;" | '"' -> Buffer.add_string b "&quot;"
      | '\r' -> Buffer.add_string b "&#13;"
      | c -> Buffer.add_char b c)
    s

let xml_head = "<?xml version=\"1.0\"?>\n<sparql xmlns=\"http://www.w3.org/2005/sparql-results#\">\n"

let write_xml (out : string -> unit) (r : rows) =
  let b = Buffer.create 65536 in
  Buffer.add_string b xml_head;
  Buffer.add_string b "  <head>\n";
  List.iter (fun v -> Buffer.add_string b "    <variable name=\""; xml_escape b v; Buffer.add_string b "\"/>\n") r.vars;
  Buffer.add_string b "  </head>\n  <results>\n";
  List.iter
    (fun row ->
      Buffer.add_string b "    <result>\n";
      List.iter2
        (fun v t ->
          match t with
          | None -> ()
          | Some t ->
            Buffer.add_string b "      <binding name=\"";
            xml_escape b v;
            Buffer.add_string b "\">";
            (match t with
             | S.Iri s -> Buffer.add_string b "<uri>"; xml_escape b s; Buffer.add_string b "</uri>"
             | S.Bnode l -> Buffer.add_string b "<bnode>"; xml_escape b l; Buffer.add_string b "</bnode>"
             | S.Thing x -> Printf.bprintf b "<bnode>b%d</bnode>" x
             | S.Lit { lex; dt; lang } ->
               Buffer.add_string b "<literal";
               if lang <> "" then (Buffer.add_string b " xml:lang=\""; xml_escape b lang; Buffer.add_char b '"')
               else if dt <> S.xsd_string then (Buffer.add_string b " datatype=\""; xml_escape b dt; Buffer.add_char b '"');
               Buffer.add_char b '>';
               xml_escape b lex;
               Buffer.add_string b "</literal>");
            Buffer.add_string b "</binding>\n")
        r.vars row;
      Buffer.add_string b "    </result>\n";
      if Buffer.length b > flush_every then (out (Buffer.contents b); Buffer.clear b))
    r.rows;
  Buffer.add_string b "  </results>\n</sparql>\n";
  out (Buffer.contents b)

let write_xml_bool out v = out (Printf.sprintf "%s  <head/>\n  <boolean>%b</boolean>\n</sparql>\n" xml_head v)

(* CSV: values only (the lexical form of a literal, an IRI as it is, a blank node _:label), RFC 4180's quoting *)
let write_csv (out : string -> unit) (r : rows) =
  let b = Buffer.create 65536 in
  let field s =
    if String.exists (fun c -> c = '"' || c = ',' || c = '\n' || c = '\r') s then begin
      Buffer.add_char b '"';
      String.iter (fun c -> if c = '"' then Buffer.add_string b "\"\"" else Buffer.add_char b c) s;
      Buffer.add_char b '"'
    end
    else Buffer.add_string b s
  in
  List.iteri (fun i v -> if i > 0 then Buffer.add_char b ','; field v) r.vars;
  Buffer.add_string b "\r\n";
  List.iter
    (fun row ->
      List.iteri
        (fun i t ->
          if i > 0 then Buffer.add_char b ',';
          match t with
          | None -> ()
          | Some (S.Iri s) -> field s
          | Some (S.Bnode l) -> field ("_:" ^ l)
          | Some (S.Thing x) -> field (Printf.sprintf "_:b%d" x)
          | Some (S.Lit l) -> field l.lex)
        row;
      Buffer.add_string b "\r\n";
      if Buffer.length b > flush_every then (out (Buffer.contents b); Buffer.clear b))
    r.rows;
  out (Buffer.contents b)

let write_csv_bool out v = out (Printf.sprintf "_askResult\r\n%b\r\n" v)

(* TSV: terms as Turtle writes them; tabs, line breaks escaped *)
let term_text (t : S.t) =
  match t with
  | S.Iri s -> T.to_string (T.Iri s)
  | S.Bnode l -> "_:" ^ l
  | S.Thing x -> Printf.sprintf "_:b%d" x
  | S.Lit l ->
    let b = Buffer.create 32 in
    T.add_term b (T.Literal { lex = l.lex; dt = l.dt; lang = l.lang });
    let s = Buffer.contents b in
    String.concat "\\t" (String.split_on_char '\t' s)

let write_tsv (out : string -> unit) (r : rows) =
  let b = Buffer.create 65536 in
  Buffer.add_string b (String.concat "\t" (List.map (fun v -> "?" ^ v) r.vars));
  Buffer.add_char b '\n';
  List.iter
    (fun row ->
      Buffer.add_string b (String.concat "\t" (List.map (function Some t -> term_text t | None -> "") row));
      Buffer.add_char b '\n';
      if Buffer.length b > flush_every then (out (Buffer.contents b); Buffer.clear b))
    r.rows;
  out (Buffer.contents b)

let write_tsv_bool out v = out (Printf.sprintf "?_askResult\n%b\n" v)

(* ---- readers ---- *)

type answer = Rows_of of rows | Bool_of of bool

exception Unreadable of string

let unreadable fmt = Printf.ksprintf (fun s -> raise (Unreadable s)) fmt

let sr_ns = "http://www.w3.org/2005/sparql-results#"

let read_xml (text : string) : answer =
  let src = Cepheus_rdf_base.Rdf_src.of_string text in
  let x = { X.s = src; b = Buffer.create 64; entities = Hashtbl.create 4; expanded = 0; max_depth = 64 } in
  X.prolog x;
  let root = X.element x [ "xml", X.xml_ns ] 0 in
  let children = function X.Element e -> List.filter_map (function X.Element c -> Some (X.Element c) | X.Text _ -> None) e.children | X.Text _ -> [] in
  let local = function X.Element e -> e.local | X.Text _ -> "" in
  let text_of = function X.Element e -> String.concat "" (List.map (function X.Text s -> s | X.Element _ -> "") e.children) | X.Text s -> s in
  let attr n k = match n with X.Element e -> List.find_map (fun (a : X.attr) -> if a.alocal = k then Some a.avalue else None) e.attrs | X.Text _ -> None in
  let kids = children root in
  match List.find_opt (fun n -> local n = "boolean") kids with
  | Some n -> Bool_of (String.trim (text_of n) = "true")
  | None ->
    let head = List.find_opt (fun n -> local n = "head") kids in
    let vars = match head with Some h -> List.filter_map (fun n -> if local n = "variable" then attr n "name" else None) (children h) | None -> [] in
    let results = match List.find_opt (fun n -> local n = "results") kids with Some r -> children r | None -> [] in
    let rows =
      List.map
        (fun res ->
          let bs =
            List.filter_map
              (fun bnd ->
                match attr bnd "name" with
                | None -> None
                | Some name -> (
                  match children bnd with
                  | v :: _ ->
                    let t =
                      match local v with
                      | "uri" -> S.Iri (text_of v)
                      | "bnode" -> S.Bnode (text_of v)
                      | "literal" -> (
                        let lang = match v with X.Element e -> List.find_map (fun (a : X.attr) -> if a.alocal = "lang" then Some a.avalue else None) e.attrs | _ -> None in
                        match lang, attr v "datatype" with
                        | Some l, _ -> S.lit ~lang:l (text_of v)
                        | None, Some dt -> S.Lit { lex = text_of v; dt; lang = "" }
                        | None, None -> S.str (text_of v))
                      | k -> unreadable "a binding <%s>" k
                    in
                    Some (name, t)
                  | [] -> None))
              (children res)
          in
          List.map (fun v -> List.assoc_opt v bs) vars)
        (List.filter (fun n -> local n = "result") results)
    in
    Rows_of { vars; rows }

let read_json (text : string) : answer =
  let j = J.parse_json (Cepheus_rdf_base.Rdf_src.of_string text) in
  let get k = function J.Obj m -> List.assoc_opt k m | _ -> None in
  let str = function Some (J.Str s) -> Some s | _ -> None in
  match get "boolean" j with
  | Some (J.Bool b) -> Bool_of b
  | _ ->
    let vars = match Option.bind (get "head" j) (get "vars") with Some (J.Arr l) -> List.filter_map (function J.Str s -> Some s | _ -> None) l | _ -> [] in
    let bindings = match Option.bind (get "results" j) (get "bindings") with Some (J.Arr l) -> l | _ -> [] in
    let term o =
      match str (get "type" o) with
      | Some "uri" -> S.Iri (Option.value (str (get "value" o)) ~default:"")
      | Some "bnode" -> S.Bnode (Option.value (str (get "value" o)) ~default:"")
      | Some ("literal" | "typed-literal") -> (
        let v = Option.value (str (get "value" o)) ~default:"" in
        match str (get "xml:lang" o), str (get "datatype" o) with
        | Some l, _ -> S.lit ~lang:l v
        | None, Some dt -> S.Lit { lex = v; dt; lang = "" }
        | None, None -> S.str v)
      | _ -> unreadable "a JSON binding of no known type"
    in
    Rows_of { vars; rows = List.map (fun b -> List.map (fun v -> Option.map term (get v b)) vars) bindings }

(* a TSV result: terms in Turtle's syntax, read back with the Turtle reader *)
let read_tsv (text : string) : answer =
  let lines = List.filter (fun l -> l <> "") (String.split_on_char '\n' text) in
  match lines with
  | [] -> Rows_of { vars = []; rows = [] }
  | head :: rest ->
    let vars = List.map (fun v -> let v = String.trim v in if String.length v > 0 && (v.[0] = '?' || v.[0] = '$') then String.sub v 1 (String.length v - 1) else v) (String.split_on_char '\t' head) in
    let term s =
      let s = String.trim s in
      if s = "" then None
      else
        let doc = "<urn:s> <urn:p> " ^ s ^ " ." in
        match Cepheus_rdf_base.Rdf.parse_string Cepheus_rdf_base.Rdf.Turtle doc with
        | [ q ] -> Some (match q.o with T.Iri i -> S.Iri i | T.Blank l -> S.Bnode l | T.Literal { lex; dt; lang } -> S.Lit { lex; dt; lang })
        | _ -> unreadable "a TSV term %s" s
    in
    Rows_of { vars; rows = List.map (fun l -> List.map term (String.split_on_char '\t' l)) rest }

(* a CSV result: values only, every one a simple literal (or an IRI where it looks like one: the format keeps no
   type), RFC 4180 *)
let read_csv (text : string) : answer =
  let n = String.length text in
  let rows = ref [] and row = ref [] and field = Buffer.create 32 and i = ref 0 and quoted = ref false in
  let end_field () = row := Buffer.contents field :: !row; Buffer.clear field in
  let end_row () = end_field (); rows := List.rev !row :: !rows; row := [] in
  while !i < n do
    let c = text.[!i] in
    if !quoted then begin
      if c = '"' then (if !i + 1 < n && text.[!i + 1] = '"' then (Buffer.add_char field '"'; incr i) else quoted := false) else Buffer.add_char field c
    end
    else if c = '"' then quoted := true
    else if c = ',' then end_field ()
    else if c = '\r' then ()
    else if c = '\n' then end_row ()
    else Buffer.add_char field c;
    incr i
  done;
  if Buffer.length field > 0 || !row <> [] then end_row ();
  match List.rev !rows with
  | [] -> Rows_of { vars = []; rows = [] }
  | head :: rest -> Rows_of { vars = head; rows = List.map (List.map (fun s -> if s = "" then None else Some (S.str s))) rest }
