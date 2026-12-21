(* OWL/XML written (W3C, OWL 2 Web Ontology Language XML Serialization (Second Edition), 2012: section 3 and its
   schema), as Protégé saves .owx files: the root <Ontology> in the OWL namespace with xml:base, ontologyIRI and
   versionIRI, the <Prefix>es, the imports, the document's annotations, the declarations, then the other axioms in
   the order given, four spaces a level. Rdf_owx reads it back.

   An entity is named by abbreviatedIRI when a prefix fits (the functional syntax's rule: Owl_struct.abbreviation),
   else by IRI. An IRI written in full must read back the same: absolute (xml:base would resolve a relative one),
   with no dot segment (resolving removes them), and only the characters an IRI may hold. Text is UTF-8 as it is,
   with &, <, > and the double quote escaped; the carriage return too, which XML would read as a line feed, and in
   attributes the tab and the line feed, which XML would read as spaces. XML 1.0 cannot hold U+0000 to U+0008,
   U+000B, U+000C, U+000E to U+001F, U+FFFE or U+FFFF, even escaped: such a character in a literal raises
   Owl_struct.Unprintable naming what the literal is said of and the character's position. A node ID is written as
   the schema types it (an NCName): its letters, and its digits after the first, as they are, any other byte as '_'
   and two hexadecimal digits, so that two node IDs stay two. *)

open Rdf_term
module O = Owl_struct

let fail fmt = Printf.ksprintf (fun m -> raise (O.Unprintable m)) fmt

(* the first character of a UTF-8 text that XML 1.0 cannot hold: its code point (-1 for a byte that is not UTF-8)
   and its position, 1 for the first character *)
let bad_char s =
  let n = String.length s in
  let rec go i k =
    if i >= n then None
    else
      let d = String.get_utf_8_uchar s i in
      let u = Uchar.to_int (Uchar.utf_decode_uchar d) in
      if not (Uchar.utf_decode_is_valid d) then Some (-1, k)
      else if (u < 0x20 && u <> 0x09 && u <> 0x0A && u <> 0x0D) || u = 0xFFFE || u = 0xFFFF then Some (u, k)
      else go (i + Uchar.utf_decode_length d) (k + 1)
  in
  go 0 1

(** A node ID as OWL/XML's schema types it (an NCName), two node IDs staying two *)
let node_id l =
  let b = Buffer.create (String.length l + 4) in
  String.iteri
    (fun i c ->
      match c with
      | 'a' .. 'z' | 'A' .. 'Z' -> Buffer.add_char b c
      | '0' .. '9' when i > 0 -> Buffer.add_char b c
      | c -> Printf.bprintf b "_%02X" (Char.code c))
    l;
  Buffer.contents b

(* what an axiom is said of, for a message: its individual, its annotation subject, else the first entity it names *)
let subject_of (ax : O.axiom) =
  let ind = function O.Named i -> "<" ^ i ^ ">" | O.Anonymous a -> "_:" ^ a in
  match ax.kind with
  | ClassAssertion (_, a) | ObjectPropertyAssertion (_, a, _) | NegativeObjectPropertyAssertion (_, a, _) | DataPropertyAssertion (_, a, _)
  | NegativeDataPropertyAssertion (_, a, _) | AnnotationAssertion (_, a, _) ->
    ind a
  | _ -> (
    let first = ref None in
    O.iter_entities
      (fun e ->
        if !first = None then
          first :=
            Some
              (match e with
               | O.Class_entity i | Datatype_entity i | Object_property_entity i | Data_property_entity i | Annotation_property_entity i
               | Named_individual_entity i ->
                 i))
      ax;
    match !first with Some i -> "<" ^ i ^ ">" | None -> "an axiom")

(** Writes [o] in OWL/XML through [out], its entities abbreviated by [prefixes] (each written as a <Prefix>), in
    pieces of about 64 KiB. Raises [Owl_struct.Unprintable] on an IRI that would not read back the same or on a
    literal holding a character XML 1.0 cannot hold, before the piece that holds it is written. *)
let write ~(out : string -> unit) (px : O.prefixes) (o : O.ontology) =
  let b = Buffer.create 65536 in
  let spill () = if Buffer.length b >= 65536 then (out (Buffer.contents b); Buffer.clear b) in
  let esc ~attr s =
    String.iter
      (function
        | '&' -> Buffer.add_string b "&amp;"
        | '<' -> Buffer.add_string b "&lt;"
        | '>' -> Buffer.add_string b "&gt;"
        | '"' -> Buffer.add_string b "&quot;"
        | '\r' -> Buffer.add_string b "&#13;"
        | ('\t' | '\n') as c when attr -> Printf.bprintf b "&#%d;" (Char.code c)
        | c -> Buffer.add_char b c)
      s
  in
  let reads_back i = O.iri_ok i && is_absolute i && resolve ~base:"" i = i && bad_char i = None in
  let full i =
    if not (reads_back i) then
      fail "the IRI <%s> cannot be written in OWL/XML: it would not read back the same (it must be absolute, hold no dot segment and only the characters an IRI may hold)" i;
    i
  in
  (* a prefix whose IRI would not read back the same names nothing: its IRIs are written in full, or refused *)
  let px = List.filter (fun (_, ns) -> reads_back ns) px in
  (* what the literals of the axiom being written are said of *)
  let subject = ref "the document" in
  let indent d = for _ = 1 to d do Buffer.add_string b "    " done in
  let start d name attrs =
    indent d;
    Buffer.add_char b '<';
    Buffer.add_string b name;
    List.iter (fun (k, v) -> Buffer.add_char b ' '; Buffer.add_string b k; Buffer.add_string b "=\""; esc ~attr:true v; Buffer.add_char b '"') attrs
  in
  let leaf d name attrs = start d name attrs; Buffer.add_string b "/>\n" in
  let node d name attrs kids = start d name attrs; Buffer.add_string b ">\n"; kids (d + 1); indent d; Printf.bprintf b "</%s>\n" name in
  let textual d name attrs s = start d name attrs; Buffer.add_char b '>'; esc ~attr:false s; Printf.bprintf b "</%s>\n" name in
  let named i = match O.abbreviation px i with Some (p, l) -> [ "abbreviatedIRI", p ^ ":" ^ l ] | None -> [ "IRI", full i ] in
  let entity d kind i = leaf d kind (named i) in
  let iri_element d i = match O.abbreviation px i with Some (p, l) -> textual d "AbbreviatedIRI" [] (p ^ ":" ^ l) | None -> textual d "IRI" [] (full i) in
  let anonymous d a = leaf d "AnonymousIndividual" [ "nodeID", node_id a ] in
  let individual d = function O.Named i -> entity d "NamedIndividual" i | O.Anonymous a -> anonymous d a in
  let literal d (l : O.literal) =
    (match bad_char l.lex with
     | None -> ()
     | Some (-1, k) -> fail "OWL/XML cannot write a literal of %s: its character %d is not UTF-8" !subject k
     | Some (u, k) -> fail "OWL/XML cannot write a literal of %s: XML 1.0 cannot hold its character %d, U+%04X (Turtle and N-Triples keep it)" !subject k u);
    let attrs = if l.lang <> "" then [ "xml:lang", l.lang ] else if l.dt = xsd_string then [] else [ "datatypeIRI", full l.dt ] in
    textual d "Literal" attrs l.lex
  in
  let ope d = function O.Prop p -> entity d "ObjectProperty" p | O.Inverse p -> node d "ObjectInverseOf" [] (fun d -> entity d "ObjectProperty" p) in
  let dp d p = entity d "DataProperty" p in
  let rec data_range d = function
    | O.Datatype t -> entity d "Datatype" t
    | DataIntersectionOf l -> node d "DataIntersectionOf" [] (fun d -> List.iter (data_range d) l)
    | DataUnionOf l -> node d "DataUnionOf" [] (fun d -> List.iter (data_range d) l)
    | DataComplementOf r -> node d "DataComplementOf" [] (fun d -> data_range d r)
    | DataOneOf l -> node d "DataOneOf" [] (fun d -> List.iter (literal d) l)
    | DatatypeRestriction (t, fs) ->
      node d "DatatypeRestriction" [] (fun d ->
          entity d "Datatype" t;
          List.iter (fun (f, v) -> node d "FacetRestriction" [ "facet", full f ] (fun d -> literal d v)) fs)
  in
  let card n = [ "cardinality", string_of_int n ] in
  let rec ce d = function
    | O.Class c -> entity d "Class" c
    | ObjectIntersectionOf l -> node d "ObjectIntersectionOf" [] (fun d -> List.iter (ce d) l)
    | ObjectUnionOf l -> node d "ObjectUnionOf" [] (fun d -> List.iter (ce d) l)
    | ObjectComplementOf c -> node d "ObjectComplementOf" [] (fun d -> ce d c)
    | ObjectOneOf l -> node d "ObjectOneOf" [] (fun d -> List.iter (individual d) l)
    | ObjectSomeValuesFrom (p, c) -> node d "ObjectSomeValuesFrom" [] (fun d -> ope d p; ce d c)
    | ObjectAllValuesFrom (p, c) -> node d "ObjectAllValuesFrom" [] (fun d -> ope d p; ce d c)
    | ObjectHasValue (p, a) -> node d "ObjectHasValue" [] (fun d -> ope d p; individual d a)
    | ObjectHasSelf p -> node d "ObjectHasSelf" [] (fun d -> ope d p)
    | ObjectMinCardinality (n, p, c) -> node d "ObjectMinCardinality" (card n) (fun d -> ope d p; Option.iter (ce d) c)
    | ObjectMaxCardinality (n, p, c) -> node d "ObjectMaxCardinality" (card n) (fun d -> ope d p; Option.iter (ce d) c)
    | ObjectExactCardinality (n, p, c) -> node d "ObjectExactCardinality" (card n) (fun d -> ope d p; Option.iter (ce d) c)
    | DataSomeValuesFrom (ps, r) -> node d "DataSomeValuesFrom" [] (fun d -> List.iter (dp d) ps; data_range d r)
    | DataAllValuesFrom (ps, r) -> node d "DataAllValuesFrom" [] (fun d -> List.iter (dp d) ps; data_range d r)
    | DataHasValue (p, l) -> node d "DataHasValue" [] (fun d -> dp d p; literal d l)
    | DataMinCardinality (n, p, r) -> node d "DataMinCardinality" (card n) (fun d -> dp d p; Option.iter (data_range d) r)
    | DataMaxCardinality (n, p, r) -> node d "DataMaxCardinality" (card n) (fun d -> dp d p; Option.iter (data_range d) r)
    | DataExactCardinality (n, p, r) -> node d "DataExactCardinality" (card n) (fun d -> dp d p; Option.iter (data_range d) r)
  in
  let value d = function O.Iri_value i -> iri_element d i | Anonymous_value a -> anonymous d a | Literal_value l -> literal d l in
  let rec annotation d (a : O.annotation) =
    node d "Annotation" [] (fun d ->
        List.iter (annotation d) a.nested;
        entity d "AnnotationProperty" a.property;
        value d a.value)
  in
  let axiom d (ax : O.axiom) =
    subject := subject_of ax;
    let el name kids = node d name [] (fun d -> List.iter (annotation d) ax.annotations; kids d) in
    let one name p = el name (fun d -> ope d p) in
    (match ax.kind with
     | Declaration e ->
       el "Declaration" (fun d ->
           match e with
           | O.Class_entity i -> entity d "Class" i
           | Datatype_entity i -> entity d "Datatype" i
           | Object_property_entity i -> entity d "ObjectProperty" i
           | Data_property_entity i -> entity d "DataProperty" i
           | Annotation_property_entity i -> entity d "AnnotationProperty" i
           | Named_individual_entity i -> entity d "NamedIndividual" i)
     | SubClassOf (a, c) -> el "SubClassOf" (fun d -> ce d a; ce d c)
     | EquivalentClasses l -> el "EquivalentClasses" (fun d -> List.iter (ce d) l)
     | DisjointClasses l -> el "DisjointClasses" (fun d -> List.iter (ce d) l)
     | DisjointUnion (c, l) -> el "DisjointUnion" (fun d -> entity d "Class" c; List.iter (ce d) l)
     | SubObjectPropertyOf (Sub s, p) -> el "SubObjectPropertyOf" (fun d -> ope d s; ope d p)
     | SubObjectPropertyOf (Chain l, p) -> el "SubObjectPropertyOf" (fun d -> node d "ObjectPropertyChain" [] (fun d -> List.iter (ope d) l); ope d p)
     | EquivalentObjectProperties l -> el "EquivalentObjectProperties" (fun d -> List.iter (ope d) l)
     | DisjointObjectProperties l -> el "DisjointObjectProperties" (fun d -> List.iter (ope d) l)
     | InverseObjectProperties (p, q) -> el "InverseObjectProperties" (fun d -> ope d p; ope d q)
     | ObjectPropertyDomain (p, c) -> el "ObjectPropertyDomain" (fun d -> ope d p; ce d c)
     | ObjectPropertyRange (p, c) -> el "ObjectPropertyRange" (fun d -> ope d p; ce d c)
     | FunctionalObjectProperty p -> one "FunctionalObjectProperty" p
     | InverseFunctionalObjectProperty p -> one "InverseFunctionalObjectProperty" p
     | ReflexiveObjectProperty p -> one "ReflexiveObjectProperty" p
     | IrreflexiveObjectProperty p -> one "IrreflexiveObjectProperty" p
     | SymmetricObjectProperty p -> one "SymmetricObjectProperty" p
     | AsymmetricObjectProperty p -> one "AsymmetricObjectProperty" p
     | TransitiveObjectProperty p -> one "TransitiveObjectProperty" p
     | SubDataPropertyOf (p, q) -> el "SubDataPropertyOf" (fun d -> dp d p; dp d q)
     | EquivalentDataProperties l -> el "EquivalentDataProperties" (fun d -> List.iter (dp d) l)
     | DisjointDataProperties l -> el "DisjointDataProperties" (fun d -> List.iter (dp d) l)
     | DataPropertyDomain (p, c) -> el "DataPropertyDomain" (fun d -> dp d p; ce d c)
     | DataPropertyRange (p, r) -> el "DataPropertyRange" (fun d -> dp d p; data_range d r)
     | FunctionalDataProperty p -> el "FunctionalDataProperty" (fun d -> dp d p)
     | DatatypeDefinition (t, r) -> el "DatatypeDefinition" (fun d -> entity d "Datatype" t; data_range d r)
     | HasKey (c, os, ds) -> el "HasKey" (fun d -> ce d c; List.iter (ope d) os; List.iter (dp d) ds)
     | SameIndividual l -> el "SameIndividual" (fun d -> List.iter (individual d) l)
     | DifferentIndividuals l -> el "DifferentIndividuals" (fun d -> List.iter (individual d) l)
     | ClassAssertion (c, a) -> el "ClassAssertion" (fun d -> ce d c; individual d a)
     | ObjectPropertyAssertion (p, a, c) -> el "ObjectPropertyAssertion" (fun d -> ope d p; individual d a; individual d c)
     | NegativeObjectPropertyAssertion (p, a, c) -> el "NegativeObjectPropertyAssertion" (fun d -> ope d p; individual d a; individual d c)
     | DataPropertyAssertion (p, a, l) -> el "DataPropertyAssertion" (fun d -> dp d p; individual d a; literal d l)
     | NegativeDataPropertyAssertion (p, a, l) -> el "NegativeDataPropertyAssertion" (fun d -> dp d p; individual d a; literal d l)
     | AnnotationAssertion (p, s, v) ->
       el "AnnotationAssertion" (fun d ->
           entity d "AnnotationProperty" p;
           (match s with O.Named i -> iri_element d i | O.Anonymous a -> anonymous d a);
           value d v)
     | SubAnnotationPropertyOf (p, q) -> el "SubAnnotationPropertyOf" (fun d -> entity d "AnnotationProperty" p; entity d "AnnotationProperty" q)
     | AnnotationPropertyDomain (p, i) -> el "AnnotationPropertyDomain" (fun d -> entity d "AnnotationProperty" p; iri_element d i)
     | AnnotationPropertyRange (p, i) -> el "AnnotationPropertyRange" (fun d -> entity d "AnnotationProperty" p; iri_element d i));
    spill ()
  in
  Buffer.add_string b "<?xml version=\"1.0\"?>\n";
  start 0 "Ontology"
    ([ "xmlns", owl ]
    @ (match o.iri with Some i -> [ "xml:base", full i; "ontologyIRI", full i ] | None -> [])
    @ match o.version with Some v -> [ "versionIRI", full v ] | None -> []);
  Buffer.add_string b ">\n";
  List.iter
    (fun (p, ns) -> if String.contains p ':' then fail "the prefix name %S holds ':'" p; leaf 1 "Prefix" [ "name", p; "IRI", full ns ])
    px;
  List.iter (fun i -> textual 1 "Import" [] (full i)) o.imports;
  subject := (match o.iri with Some i -> "<" ^ i ^ ">" | None -> "the document");
  List.iter (annotation 1) o.annotations;
  let decls, rest = List.partition (fun (a : O.axiom) -> match a.kind with Declaration _ -> true | _ -> false) o.axioms in
  List.iter (axiom 1) decls;
  List.iter (axiom 1) rest;
  Buffer.add_string b "</Ontology>\n";
  out (Buffer.contents b)
