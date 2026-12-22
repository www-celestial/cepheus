(* Writers of the six syntaxes, streaming: quads go in one at a time (those of one subject and graph one after the
   other make one block: a dump gives them so), text goes out through [out] in pieces of at most 64 KiB. N-Triples and
   N-Quads: one statement a line, as their canonical forms (RDF 1.1 N-Triples, section 4). Turtle and TriG: a
   subject's predicates and objects grouped, the namespaces declared as they first appear (@prefix may come anywhere),
   numbers and booleans in their short forms. RDF/XML: an rdf:Description a subject, the namespaces of a block declared
   on its element. JSON-LD: the flattened expanded form (JSON-LD 1.1, section 9), one node object a subject. OWL 2's
   functional syntax and OWL/XML too: the axioms the quads make, read back when the last quad is in (the W3C mapping
   from RDF graphs needs the whole graph). *)

open Rdf_term

exception Unwritable of string

(* a dump or a module whose triples, which OWL's two syntaxes read whole, pass the bound their caller gives *)
exception Too_large of string

(* the triples OWL's syntaxes and a module read whole at a server or from Cesia: 1,000,000 *)
let max_owl_triples = 1_000_000

let too_large what n = raise (Too_large (Printf.sprintf "%s reads the graph whole: past %d triples, dump Turtle or N-Quads, which stream" what n))

type t = { quad : quad -> unit; finish : unit -> unit }

let known_prefixes =
  [ "rdf", rdf; "rdfs", rdfs; "xsd", xsd; "owl", owl; "foaf", "http://xmlns.com/foaf/0.1/"; "dc", "http://purl.org/dc/elements/1.1/";
    "dcterms", "http://purl.org/dc/terms/"; "skos", "http://www.w3.org/2004/02/skos/core#"; "schema", "https://schema.org/"; "schema", "http://schema.org/";
    "prov", "http://www.w3.org/ns/prov#"; "wd", "http://www.wikidata.org/entity/"; "wdt", "http://www.wikidata.org/prop/direct/";
    "ub", "http://swat.cse.lehigh.edu/onto/univ-bench.owl#"; "obo", "http://purl.obolibrary.org/obo/" ]

(* a buffer flushed to [out] past 64 KiB *)
let sink out =
  let b = Buffer.create 65536 in
  let flush () = if Buffer.length b > 0 then (out (Buffer.contents b); Buffer.clear b) in
  b, (fun () -> if Buffer.length b >= 65536 then flush ()), flush

let ntriples ~quads out =
  let b, maybe, flush = sink out in
  let quad q =
    add_term b q.s; Buffer.add_char b ' '; add_iri b q.p; Buffer.add_char b ' '; add_term b q.o;
    (match q.g with Some g when quads -> Buffer.add_char b ' '; add_term b g | Some _ -> raise (Unwritable "N-Triples holds no named graph: write N-Quads or TriG") | None -> ());
    Buffer.add_string b " .\n";
    maybe ()
  in
  { quad; finish = flush }

(* ---- names: a namespace and a local name ---- *)

(* the split of an IRI after its last '#' or '/' *)
let split_iri iri =
  match String.rindex_opt iri '#', String.rindex_opt iri '/' with
  | None, None -> None
  | a, b -> let k = max (Option.value a ~default:(-1)) (Option.value b ~default:(-1)) in Some (String.sub iri 0 (k + 1), String.sub iri (k + 1) (String.length iri - k - 1))

(* is a local name written as Turtle's PN_LOCAL without escapes (ASCII letters, digits, '_', '-', inner '.') *)
let plain_local l =
  let n = String.length l in
  n > 0
  && (match l.[0] with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false)
  && l.[n - 1] <> '.'
  && String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' | '.' -> true | _ -> false) l

(* is a local name an XML NCName (ASCII part of it: a letter or '_' first) *)
let nc_local l =
  String.length l > 0
  && (match l.[0] with 'a' .. 'z' | 'A' .. 'Z' | '_' -> true | _ -> false)
  && String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' | '.' -> true | _ -> false) l

(* the prefixes a writer has declared: namespace -> name *)
type names = { ns : (string, string) Hashtbl.t; mutable next : int; used : (string, unit) Hashtbl.t }

let names () = { ns = Hashtbl.create 16; next = 1; used = Hashtbl.create 16 }

(* the prefix of a namespace, declared now if new ([declare] writes it) *)
let prefix_of n declare ns =
  match Hashtbl.find_opt n.ns ns with
  | Some p -> p
  | None ->
    let p =
      match List.find_opt (fun (p, u) -> u = ns && not (Hashtbl.mem n.used p)) known_prefixes with
      | Some (p, _) -> p
      | None ->
        let rec fresh () = let p = "ns" ^ string_of_int n.next in n.next <- n.next + 1; if Hashtbl.mem n.used p then fresh () else p in
        fresh ()
    in
    Hashtbl.replace n.ns ns p; Hashtbl.replace n.used p ();
    declare p ns;
    p

(* ---- Turtle and TriG ---- *)

let integer_lex s = let n = String.length s in n > 0 && (let i = if s.[0] = '+' || s.[0] = '-' then 1 else 0 in i < n && String.for_all (fun c -> c >= '0' && c <= '9') (String.sub s i (n - i)))
let decimal_lex s =
  match String.index_opt s '.' with
  | None -> false
  | Some k ->
    let a = String.sub s 0 k and f = String.sub s (k + 1) (String.length s - k - 1) in
    (a = "" || a = "+" || a = "-" || integer_lex a) && f <> "" && String.for_all (fun c -> c >= '0' && c <= '9') f
let double_lex s =
  match String.index_from_opt (String.lowercase_ascii s) 0 'e' with
  | None -> false
  | Some k ->
    let m = String.sub s 0 k and e = String.sub s (k + 1) (String.length s - k - 1) in
    (integer_lex m || decimal_lex m || (String.length m > 1 && m.[String.length m - 1] = '.' && integer_lex (String.sub m 0 (String.length m - 1)))) && integer_lex e

let turtle ~trig out =
  let b, maybe, flush = sink out in
  let n = names () in
  let pending = Buffer.create 256 in  (* the prefixes a block needs, written before it *)
  let declare p ns = Buffer.add_string pending "@prefix "; Buffer.add_string pending p; Buffer.add_string pending ": "; add_iri pending ns; Buffer.add_string pending " .\n" in
  let blk = Buffer.create 4096 in
  let iri x =
    match split_iri x with
    | Some (ns, l) when plain_local l || l = "" ->
      let p = prefix_of n declare ns in
      Buffer.add_string blk p; Buffer.add_char blk ':'; Buffer.add_string blk l
    | _ -> add_iri blk x
  in
  let term = function
    | Iri x -> iri x
    | Blank l -> add_blank blk l
    | Literal { lex; dt; lang } ->
      if dt = xsd_integer && integer_lex lex then Buffer.add_string blk lex
      else if dt = xsd_decimal && decimal_lex lex then Buffer.add_string blk lex
      else if dt = xsd_double && double_lex lex then Buffer.add_string blk lex
      else if dt = xsd_boolean && (lex = "true" || lex = "false") then Buffer.add_string blk lex
      else begin
        add_string blk lex;
        if lang <> "" then (Buffer.add_char blk '@'; Buffer.add_string blk lang)
        else if dt <> xsd_string then (Buffer.add_string blk "^^"; iri dt)
      end
  in
  let cur_s = ref None and cur_p = ref "" and cur_g = ref None and in_graph = ref false and gname = ref "" in
  let close_block () =
    if !cur_s <> None then begin
      Buffer.add_string blk " .\n";
      (* TriG declares no prefix inside a graph's block: the block is closed, and opened again after *)
      if Buffer.length pending > 0 && !in_graph then begin
        Buffer.add_string b "}\n"; Buffer.add_buffer b pending; Buffer.add_string b "GRAPH "; Buffer.add_string b !gname; Buffer.add_string b " {\n"
      end
      else Buffer.add_buffer b pending;
      Buffer.clear pending;
      Buffer.add_buffer b blk; Buffer.clear blk;
      cur_s := None;
      maybe ()
    end
  in
  let quad q =
    if q.g <> None && not trig then raise (Unwritable "Turtle holds no named graph: write TriG or N-Quads");
    if Some q.s <> !cur_s || q.g <> !cur_g then begin
      close_block ();
      if q.g <> !cur_g then begin
        if !in_graph then (Buffer.add_string b "}\n"; in_graph := false);
        (match q.g with
         | Some g ->
           Buffer.clear blk; term g;
           let name = Buffer.contents blk in
           gname := name;
           Buffer.clear blk;
           Buffer.add_buffer b pending; Buffer.clear pending;
           Buffer.add_string b "GRAPH "; Buffer.add_string b name; Buffer.add_string b " {\n";
           in_graph := true
         | None -> ());
        cur_g := q.g
      end;
      if !in_graph then Buffer.add_string blk "  ";
      term q.s;
      Buffer.add_char blk ' ';
      if q.p = rdf_type then Buffer.add_char blk 'a' else iri q.p;
      Buffer.add_char blk ' ';
      term q.o;
      cur_s := Some q.s; cur_p := q.p
    end
    else if q.p = !cur_p then (Buffer.add_string blk ", "; term q.o)
    else begin
      Buffer.add_string blk (if !in_graph then " ;\n    " else " ;\n  ");
      if q.p = rdf_type then Buffer.add_char blk 'a' else iri q.p;
      Buffer.add_char blk ' ';
      term q.o;
      cur_p := q.p
    end
  in
  let finish () = close_block (); if !in_graph then Buffer.add_string b "}\n"; flush () in
  { quad; finish }

(* ---- RDF/XML ---- *)

let add_xml b s =
  String.iter (function '<' -> Buffer.add_string b "&lt;" | '>' -> Buffer.add_string b "&gt;" | '&' -> Buffer.add_string b "&amp;"
                      | '"' -> Buffer.add_string b "&quot;" | '\r' -> Buffer.add_string b "&#13;"
                      | '\000' .. '\008' | '\011' | '\012' | '\014' .. '\031' -> raise (Unwritable "XML 1.0 holds no control character but tab and line breaks")
                      | c -> Buffer.add_char b c) s

let rdfxml out =
  let b, maybe, flush = sink out in
  Buffer.add_string b "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n";
  let blk = Buffer.create 4096 and decl = Buffer.create 256 in
  let local_ns = Hashtbl.create 8 in
  let cur = ref None in
  let qname p =
    match split_iri p with
    | Some (ns, l) when nc_local l ->
      if ns = rdf then "rdf:" ^ l
      else begin
        let pre = match Hashtbl.find_opt local_ns ns with
          | Some x -> x
          | None ->
            let x = "ns" ^ string_of_int (Hashtbl.length local_ns) in
            Hashtbl.replace local_ns ns x;
            Buffer.add_string decl " xmlns:"; Buffer.add_string decl x; Buffer.add_string decl "=\""; add_xml decl ns; Buffer.add_char decl '"';
            x
        in
        pre ^ ":" ^ l
      end
    | _ -> raise (Unwritable ("RDF/XML cannot write the property <" ^ p ^ ">: its IRI does not end in an XML name"))
  in
  let close () =
    match !cur with
    | None -> ()
    | Some s ->
      Buffer.add_string b "  <rdf:Description";
      (match s with
       | Iri x -> Buffer.add_string b " rdf:about=\""; add_xml b x; Buffer.add_char b '"'
       | Blank l -> let t = Buffer.create 16 in add_blank t l; Buffer.add_string b " rdf:nodeID=\""; Buffer.add_char b 'b'; Buffer.add_string b (String.sub (Buffer.contents t) 2 (Buffer.length t - 2)); Buffer.add_char b '"'
       | Literal _ -> ());
      Buffer.add_buffer b decl; Buffer.add_string b ">\n"; Buffer.add_buffer b blk; Buffer.add_string b "  </rdf:Description>\n";
      Buffer.clear blk; Buffer.clear decl; Hashtbl.reset local_ns; cur := None; maybe ()
  in
  let quad q =
    if q.g <> None then raise (Unwritable "RDF/XML holds no named graph: write TriG or N-Quads");
    (match q.s with Literal _ -> raise (Unwritable "a literal subject") | _ -> ());
    if Some q.s <> !cur then (close (); cur := Some q.s);
    let name = qname q.p in
    Buffer.add_string blk "    <"; Buffer.add_string blk name;
    (match q.o with
     | Iri x -> Buffer.add_string blk " rdf:resource=\""; add_xml blk x; Buffer.add_string blk "\"/>\n"
     | Blank l -> let t = Buffer.create 16 in add_blank t l; Buffer.add_string blk " rdf:nodeID=\""; Buffer.add_char blk 'b'; Buffer.add_string blk (String.sub (Buffer.contents t) 2 (Buffer.length t - 2)); Buffer.add_string blk "\"/>\n"
     | Literal { lex; dt; lang } ->
       if lang <> "" then (Buffer.add_string blk " xml:lang=\""; add_xml blk lang; Buffer.add_char blk '"')
       else if dt <> xsd_string then (Buffer.add_string blk " rdf:datatype=\""; add_xml blk dt; Buffer.add_char blk '"');
       Buffer.add_char blk '>'; add_xml blk lex; Buffer.add_string blk "</"; Buffer.add_string blk name; Buffer.add_string blk ">\n")
  in
  let finish () = close (); Buffer.add_string b "</rdf:RDF>\n"; flush () in
  { quad; finish }

(* ---- JSON-LD ---- *)

let add_json b s =
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | '\000' .. '\031' -> Printf.bprintf b "\\u%04x" (Char.code c)
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"'

let jsonld out =
  let b, maybe, flush = sink out in
  Buffer.add_string b "[";
  let first_node = ref true in
  let cur = ref None and cur_g = ref None and in_graph = ref false and first_in_graph = ref true in
  let props : (string * Buffer.t) list ref = ref [] and types = Buffer.create 64 in
  let id = function Iri x -> x | Blank l -> let t = Buffer.create 16 in add_blank t l; Buffer.contents t | Literal _ -> "" in
  let close () =
    match !cur with
    | None -> ()
    | Some s ->
      let sep () = if !in_graph then (if not !first_in_graph then Buffer.add_char b ','; first_in_graph := false) else (if not !first_node then Buffer.add_char b ','; first_node := false) in
      sep ();
      Buffer.add_string b "\n  {\"@id\": "; add_json b (id s);
      if Buffer.length types > 0 then (Buffer.add_string b ", \"@type\": ["; Buffer.add_buffer b types; Buffer.add_char b ']');
      List.iter (fun (p, v) -> Buffer.add_string b ", "; add_json b p; Buffer.add_string b ": ["; Buffer.add_buffer b v; Buffer.add_char b ']') (List.rev !props);
      Buffer.add_char b '}';
      Buffer.clear types; props := []; cur := None; maybe ()
  in
  let quad q =
    if Some q.s <> !cur || q.g <> !cur_g then begin
      close ();
      if q.g <> !cur_g then begin
        if !in_graph then (Buffer.add_string b "]}"; in_graph := false);
        (match q.g with
         | Some g ->
           if not !first_node then Buffer.add_char b ',';
           first_node := false;
           Buffer.add_string b "\n  {\"@id\": "; add_json b (id g); Buffer.add_string b ", \"@graph\": [";
           in_graph := true; first_in_graph := true
         | None -> ());
        cur_g := q.g
      end;
      cur := Some q.s
    end;
    match q.p, q.o with
    | p, (Iri _ | Blank _) when p = rdf_type -> if Buffer.length types > 0 then Buffer.add_string types ", "; add_json types (id q.o)
    | p, o ->
      let v = match List.assoc_opt p !props with Some v -> Buffer.add_string v ", "; v | None -> let v = Buffer.create 64 in props := (p, v) :: !props; v in
      (match o with
       | Iri _ | Blank _ -> Buffer.add_string v "{\"@id\": "; add_json v (id o); Buffer.add_char v '}'
       | Literal { lex; dt; lang } ->
         Buffer.add_string v "{\"@value\": "; add_json v lex;
         if lang <> "" then (Buffer.add_string v ", \"@language\": "; add_json v lang)
         else if dt <> xsd_string then (Buffer.add_string v ", \"@type\": "; add_json v dt);
         Buffer.add_char v '}')
  in
  let finish () = close (); if !in_graph then Buffer.add_string b "]}"; Buffer.add_string b "\n]\n"; flush () in
  { quad; finish }

(* ---- OWL 2 Functional-Style Syntax ---- *)

(* a quad as N-Quads writes it, for a message *)
let statement q =
  let b = Buffer.create 128 in
  let w = ntriples ~quads:true (Buffer.add_string b) in
  w.quad q;
  w.finish ();
  String.trim (Buffer.contents b)

(** The prefixes a dump writes a document with: the standard four, the known ones its entities are named in, and ':'
    for the namespace most of its entities are named in when no other prefix names it *)
let owl_prefixes (o : Owl_struct.ontology) =
  let count = Hashtbl.create 64 in
  let see i = match split_iri i with Some (ns, l) when plain_local l -> Hashtbl.replace count ns (1 + Option.value (Hashtbl.find_opt count ns) ~default:0) | _ -> () in
  List.iter
    (Owl_struct.iter_entities (function
      | Owl_struct.Class_entity i | Datatype_entity i | Object_property_entity i | Data_property_entity i | Annotation_property_entity i
      | Named_individual_entity i ->
        see i))
    o.axioms;
  let known =
    List.fold_left
      (fun acc (p, ns) -> if Hashtbl.mem count ns && not (List.mem_assoc p acc) then acc @ [ p, ns ] else acc)
      [ "owl", owl; "rdf", rdf; "xsd", xsd; "rdfs", rdfs ]
      known_prefixes
  in
  let main =
    Hashtbl.fold
      (fun ns n acc ->
        if List.exists (fun (_, u) -> u = ns) known then acc
        else match acc with Some (ns', m) when m > n || (m = n && ns' < ns) -> acc | _ -> Some (ns, n))
      count None
  in
  (match main with Some (ns, _) -> [ "", ns ] | None -> []) @ known

(* A writer of the axioms the quads make (Owl_struct.read_triples), read whole at [finish] and given to [write] with
   their prefixes: the header the graph holds, or [header] (the database's one loaded document) when it holds none.
   Triples that make no axiom make it Unwritable, with their count and the first, before anything is written; so does
   a named graph, which neither OWL syntax holds. *)
let owl ?(max = max_int) ~syntax ?header write =
  let qs = ref [] and n = ref 0 in
  let quad (q : quad) =
    if q.g <> None then raise (Unwritable (Printf.sprintf "%s holds no named graph: write TriG or N-Quads" syntax));
    incr n;
    if !n > max then too_large syntax max;
    qs := q :: !qs
  in
  let finish () =
    let ontology = Option.bind header (fun (h : Owl_struct.ontology) -> h.iri) in
    let r = Owl_struct.read_triples ?ontology (List.to_seq (List.rev !qs)) in
    qs := [];
    (match r.unread with
     | [] -> ()
     | q :: _ as l ->
       let n = List.length l in
       raise
         (Unwritable
            (Printf.sprintf "%d triple%s make%s no OWL axiom, the first: %s; Turtle keeps them" n (if n = 1 then "" else "s") (if n = 1 then "s" else "")
               (statement q))));
    let doc =
      match header, r.node with
      | Some (h : Owl_struct.ontology), None -> { r.document with iri = h.iri; version = h.version; imports = h.imports }
      | _ -> r.document
    in
    try write (owl_prefixes doc) doc with Owl_struct.Unprintable m -> raise (Unwritable m)
  in
  { quad; finish }

(* the functional syntax: the declarations first, then the axioms, each group in the order of its text *)
let functional ?max ?header out =
  owl ?max ~syntax:"the functional syntax" ?header (fun px doc ->
      let lines =
        List.map (fun (a : Owl_struct.axiom) -> (match a.kind with Declaration _ -> 0 | _ -> 1), Owl_struct.print_axiom px a) doc.axioms
        |> List.sort compare
      in
      let b, maybe, flush = sink out in
      Buffer.add_string b (Owl_struct.print_header px doc);
      List.iter (fun (_, l) -> Buffer.add_string b l; Buffer.add_char b '\n'; maybe ()) lines;
      Buffer.add_string b ")\n";
      flush ())

(* OWL/XML (Rdf_owx_out): the declarations first, then the axioms in the order the mapping read them *)
let owlxml ?max ?header out = owl ?max ~syntax:"OWL/XML" ?header (fun px doc -> Rdf_owx_out.write ~out px doc)

(** A writer of [syntax] through [out]. [header]: the header of the document a dump covers (Rdf_load.document_header),
    which the functional syntax and OWL/XML write when the quads hold none; [max]: the triples those two read whole,
    Too_large past them (no bound by default) *)
let writer ?max ?header (syntax : Rdf.syntax) out =
  match syntax with
  | Ntriples -> ntriples ~quads:false out
  | Nquads -> ntriples ~quads:true out
  | Turtle -> turtle ~trig:false out
  | Trig -> turtle ~trig:true out
  | Rdfxml -> rdfxml out
  | Jsonld -> jsonld out
  | Functional -> functional ?max ?header out
  | Owlxml -> owlxml ?max ?header out
