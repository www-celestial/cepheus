(* A reader of OWL 2 functional syntax (W3C, OWL 2 Structural Specification and Functional-Style Syntax, 2012), for
   the reasoner's benches and test suites only: it builds the reasoner's input (Cepheus_dl.El_ast) straight from a file,
   streaming one axiom at a time (a file of hundreds of megabytes needs no tree of the whole ontology). The names are
   full IRIs (prefixed names expanded), numbered in two tables: classes and individuals, properties. *)

open Cepheus
open Cepheus_dl

type term = Atom of string | Lit of string | App of string * term list

type names = {
  ent : (string, int) Hashtbl.t;  (* class and individual IRIs *)
  ent_names : (int, string) Hashtbl.t;
  prop : (string, int) Hashtbl.t;
  prop_names : (int, string) Hashtbl.t;
}

let names () = { ent = Hashtbl.create 65536; ent_names = Hashtbl.create 65536; prop = Hashtbl.create 256; prop_names = Hashtbl.create 256 }

let intern tbl back s =
  match Hashtbl.find_opt tbl s with
  | Some i -> i
  | None -> let i = Hashtbl.length tbl + 16 in Hashtbl.replace tbl s i; Hashtbl.replace back i s; i

(* ---- the lexer: a buffered channel ---- *)

type lex = { ic : in_channel; buf : Bytes.t; mutable pos : int; mutable len : int; mutable line : int }

let lex ic = { ic; buf = Bytes.create 65536; pos = 0; len = 0; line = 1 }

let peek l =
  if l.pos < l.len then Some (Bytes.unsafe_get l.buf l.pos)
  else begin
    l.len <- input l.ic l.buf 0 (Bytes.length l.buf);
    l.pos <- 0;
    if l.len = 0 then None else Some (Bytes.unsafe_get l.buf 0)
  end

let advance l = (match peek l with Some '\n' -> l.line <- l.line + 1 | _ -> ()); l.pos <- l.pos + 1

let rec skip_space l =
  match peek l with
  | Some (' ' | '\t' | '\r' | '\n') -> advance l; skip_space l
  | Some '#' -> let rec eol () = match peek l with Some '\n' | None -> () | _ -> advance l; eol () in eol (); skip_space l
  | _ -> ()

type tok = Open | Close | Word of string | Iri of string | Str of string | Eof

let err l m = failwith (Printf.sprintf "line %d: %s" l.line m)

let rec next l =
  skip_space l;
  match peek l with
  | None -> Eof
  | Some '(' -> advance l; Open
  | Some ')' -> advance l; Close
  | Some '<' ->
    advance l;
    let b = Buffer.create 64 in
    let rec go () = match peek l with Some '>' -> advance l | Some c -> Buffer.add_char b c; advance l; go () | None -> err l "an IRI not closed" in
    go ();
    Iri (Buffer.contents b)
  | Some '"' ->
    advance l;
    let b = Buffer.create 64 in
    let rec go () =
      match peek l with
      | Some '"' -> advance l
      | Some '\\' -> advance l; (match peek l with Some c -> Buffer.add_char b c; advance l; go () | None -> err l "a string not closed")
      | Some c -> Buffer.add_char b c; advance l; go ()
      | None -> err l "a string not closed"
    in
    go ();
    (* ^^datatype or @lang: kept in the literal's text *)
    (match peek l with
     | Some '^' ->
       advance l; advance l;
       (match next l with Iri d -> Buffer.add_string b ("^^" ^ d) | Word d -> Buffer.add_string b ("^^" ^ d) | _ -> err l "a datatype")
     | Some '@' ->
       Buffer.add_char b '@'; advance l;
       let rec go () = match peek l with Some (('a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-') as c) -> Buffer.add_char b c; advance l; go () | _ -> () in
       go ()
     | _ -> ());
    Str (Buffer.contents b)
  | Some _ ->
    let b = Buffer.create 32 in
    let rec go () =
      match peek l with
      | Some (' ' | '\t' | '\r' | '\n' | '(' | ')' | '<' | '"' | '#') | None -> ()
      | Some c -> Buffer.add_char b c; advance l; go ()
    in
    go ();
    Word (Buffer.contents b)

(* a term: a word followed by '(' is an application *)
type reader = { l : lex; mutable back : tok option; prefixes : (string, string) Hashtbl.t }

let tok r = match r.back with Some t -> r.back <- None; t | None -> next r.l
let unread r t = r.back <- Some t

let expand r w =
  match String.index_opt w ':' with
  | Some i when not (String.length w > 1 && w.[0] = '_' && w.[1] = ':') ->
    let p = String.sub w 0 i and rest = String.sub w (i + 1) (String.length w - i - 1) in
    (match Hashtbl.find_opt r.prefixes p with Some ns -> ns ^ rest | None -> w)
  | _ -> w

let rec term r =
  match tok r with
  | Word w -> (
    match tok r with
    | Open ->
      let rec args acc = match tok r with Close -> List.rev acc | t -> unread r t; args (term r :: acc) in
      App (w, args [])
    | t -> unread r t; Atom (expand r w))
  | Iri s -> Atom s
  | Str s -> Lit s
  | Open -> err r.l "a '(' with no name"
  | Close -> err r.l "an unexpected ')'"
  | Eof -> err r.l "the end of the file inside a term"

(* ---- terms to axioms ---- *)

let owl = "http://www.w3.org/2002/07/owl#"

let is_annotation = function App ("Annotation", _) -> true | _ -> false

let strip args = List.filter (fun a -> not (is_annotation a)) args

let rec text = function
  | Atom s -> s
  | Lit s -> "\"" ^ s ^ "\""
  | App (f, a) -> f ^ "(" ^ String.concat " " (List.map text a) ^ ")"

let rec cls nm (t : term) : El_ast.cls =
  match t with
  | Atom s when s = owl ^ "Thing" -> Thing
  | Atom s when s = owl ^ "Nothing" -> Nothing
  | Atom s -> Named (intern nm.ent nm.ent_names s)
  | App ("ObjectIntersectionOf", l) -> And (List.map (cls nm) l)
  | App ("ObjectUnionOf", l) -> Or (List.map (cls nm) l)
  | App ("ObjectComplementOf", [ x ]) -> Not (cls nm x)
  | App ("ObjectOneOf", l) -> One (List.map (ind nm) l)
  | App ("ObjectSomeValuesFrom", [ p; x ]) -> (match prop nm p with Some p -> Some_ (p, cls nm x) | None -> Other (text t))
  | App ("ObjectHasValue", [ p; a ]) -> (match prop nm p with Some p -> Value (p, ind nm a) | None -> Other (text t))
  | App ("ObjectHasSelf", [ p ]) -> (match prop nm p with Some p -> Self p | None -> Other (text t))
  | App (("DataSomeValuesFrom" | "DataHasValue"), _) -> Data (text t)
  | App (_, _) -> Other (text t)
  | Lit _ -> Other (text t)

and ind nm = function Atom s -> intern nm.ent nm.ent_names s | t -> intern nm.ent nm.ent_names (text t)

and prop nm = function
  | Atom s when s = owl ^ "topObjectProperty" -> Some El_ast.top_property
  | Atom s when s = owl ^ "bottomObjectProperty" -> Some El_ast.bottom_property
  | Atom s -> Some (intern nm.prop nm.prop_names s)
  | _ -> None

let axiom nm (t : term) : El_ast.axiom option =
  let unsupported f = Some (El_ast.Unsupported f) in
  match t with
  | App (f, args) -> (
    let args = strip args in
    let props l = List.filter_map (prop nm) l in
    match f, args with
    | ("Declaration" | "AnnotationAssertion" | "SubAnnotationPropertyOf" | "AnnotationPropertyDomain" | "AnnotationPropertyRange"
      | "Import" | "Annotation" | "DatatypeDefinition"), _ ->
      None
    | "SubClassOf", [ x; y ] -> Some (Sub (cls nm x, cls nm y))
    | "EquivalentClasses", l -> Some (Equiv (List.map (cls nm) l))
    | "DisjointClasses", l -> Some (Disjoint (List.map (cls nm) l))
    | "DisjointUnion", Atom c :: l -> Some (Disjoint_union (intern nm.ent nm.ent_names c, List.map (cls nm) l))
    | "SubObjectPropertyOf", [ App ("ObjectPropertyChain", l); s ] -> (
      match prop nm s with
      | Some s when List.length (props l) = List.length l -> Some (Chain (props l, s))
      | _ -> unsupported "ObjectInverseOf")
    | "SubObjectPropertyOf", [ r; s ] -> (match prop nm r, prop nm s with Some r, Some s -> Some (Role_sub (r, s)) | _ -> unsupported "SubObjectPropertyOf of an inverse or the top property")
    | "EquivalentObjectProperties", l -> if List.length (props l) = List.length l then Some (Role_equiv (props l)) else unsupported "ObjectInverseOf"
    | "TransitiveObjectProperty", [ r ] -> (match prop nm r with Some r -> Some (Transitive r) | None -> unsupported "ObjectInverseOf")
    | "ReflexiveObjectProperty", [ r ] -> (match prop nm r with Some r -> Some (Reflexive r) | None -> unsupported "ObjectInverseOf")
    | "ObjectPropertyDomain", [ r; c ] -> (match prop nm r with Some r -> Some (Domain (r, cls nm c)) | None -> unsupported "ObjectInverseOf")
    | "ObjectPropertyRange", [ r; c ] -> (match prop nm r with Some r -> Some (Range (r, cls nm c)) | None -> unsupported "ObjectInverseOf")
    | "ClassAssertion", [ c; a ] -> Some (Inst (ind nm a, cls nm c))
    | "ObjectPropertyAssertion", [ r; a; b ] -> (match prop nm r with Some r -> Some (Rel (ind nm a, r, ind nm b)) | None -> unsupported "ObjectInverseOf")
    | "SameIndividual", l -> Some (Same (List.map (ind nm) l))
    | "DifferentIndividuals", l -> Some (Different (List.map (ind nm) l))
    | ("DataPropertyAssertion" | "NegativeDataPropertyAssertion" | "SubDataPropertyOf" | "EquivalentDataProperties"
      | "DataPropertyDomain" | "DataPropertyRange" | "FunctionalDataProperty" | "DisjointDataProperties"), _ ->
      unsupported f
    | f, _ -> unsupported f)
  | _ -> None

type result = { onto : El_ast.t; nm : names; axioms_text : string array option }

(* the whole file: Prefix(...)* Ontology(iri? version? Import(...)* Annotation(...)* axiom* ) *)
let read ?(keep_text = false) path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
      let r = { l = lex ic; back = None; prefixes = Hashtbl.create 16 } in
      List.iter (fun (p, ns) -> Hashtbl.replace r.prefixes p ns)
        [ "owl", owl; "rdf", "http://www.w3.org/1999/02/22-rdf-syntax-ns#"; "rdfs", "http://www.w3.org/2000/01/rdf-schema#";
          "xsd", "http://www.w3.org/2001/XMLSchema#" ];
      let nm = names () in
      let items = ref [] and texts = ref [] and classes = ref [] and individuals = ref [] and n = ref 0 in
      let one t =
        (match t with
         | App ("Declaration", [ App ("Class", [ Atom c ]) ]) when c <> owl ^ "Thing" && c <> owl ^ "Nothing" ->
           classes := intern nm.ent nm.ent_names c :: !classes
         | App ("Declaration", [ App ("NamedIndividual", [ Atom a ]) ]) -> individuals := intern nm.ent nm.ent_names a :: !individuals
         | _ -> ());
        match axiom nm t with
        | Some ax ->
          items := { El_ast.ax; src = !n } :: !items;
          if keep_text then texts := text t :: !texts;
          incr n
        | None -> ()
      in
      let rec top () =
        match tok r with
        | Word "Prefix" ->
          (match tok r with Open -> () | _ -> err r.l "Prefix(");
          let p = match tok r with Word w -> w | _ -> err r.l "a prefix name" in
          let p = if String.length p > 0 && p.[String.length p - 1] = ':' then String.sub p 0 (String.length p - 1) else p in
          let p, ns =
            (* "Prefix(:=<...>)" lexes as the word ":=" then the IRI *)
            match String.index_opt p '=' with
            | Some i -> String.sub p 0 i |> (fun x -> if String.length x > 0 && x.[String.length x - 1] = ':' then String.sub x 0 (String.length x - 1) else x), (match tok r with Iri s -> s | _ -> err r.l "a prefix IRI")
            | None -> (match tok r with Word "=" -> () | t -> unread r t); p, (match tok r with Iri s -> s | _ -> err r.l "a prefix IRI")
          in
          Hashtbl.replace r.prefixes p ns;
          (match tok r with Close -> () | _ -> err r.l "Prefix(...)");
          top ()
        | Word "Ontology" ->
          (match tok r with Open -> () | _ -> err r.l "Ontology(");
          let rec body () =
            match tok r with
            | Close -> ()
            | Iri _ -> body ()
            | t -> unread r t; one (term r); body ()
          in
          body ();
          top ()
        | Eof -> ()
        | _ -> err r.l "Prefix or Ontology expected"
      in
      top ();
      let items = Array.of_list (List.rev !items) in
      let onto = El_ast.make ~classes:(Array.of_list !classes) ~individuals:(Array.of_list !individuals) items in
      { onto; nm; axioms_text = (if keep_text then Some (Array.of_list (List.rev !texts)) else None) })
