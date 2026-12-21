(* OWL 2's own syntaxes read as triples: each row of the W3C mapping (OWL 2 Mapping to RDF Graphs, Second Edition,
   Table 1, the annotations of Table 2 and the annotated axioms of 2.3), a document in the functional syntax against
   the triples the table gives, written in Turtle (the two graphs isomorphic); each element of the OWL/XML schema
   against the same axioms in the functional syntax; a .owl file in each of Protégé's three formats read by its head;
   accents in labels and IRIs byte-exact through a database; errors with their line and column. And the way back
   (the mapping's section 3): every row and 2,000 random axioms from their triples to the same axioms, each with the
   triples it came from; the functional syntax written, read again; a database's axioms. *)

open Cepheus
open Cepheus_rdf
module T = Rdf_term

let checks = ref 0
let failures = ref 0
let check name ok = incr checks; if not ok then (incr failures; Printf.printf "FAIL %s\n%!" name)

let quads syntax text = Rdf.parse_string syntax text

let nt l = List.sort compare (List.map (fun (q : T.quad) -> let b = Buffer.create 64 in let w = Rdf_out.writer Rdf.Nquads (Buffer.add_string b) in w.quad q; w.finish (); Buffer.contents b) l)

let header = "Prefix(:=<http://ex.org/>)\n"

(* every row's axioms in the functional syntax, for the way back from triples *)
let cases : (string * string) list ref = ref []
let ttl_header = "@prefix : <http://ex.org/> .\n@prefix owl: <http://www.w3.org/2002/07/owl#> .\n@prefix rdf: <http://www.w3.org/1999/02/22-rdf-syntax-ns#> .\n@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .\n@prefix xsd: <http://www.w3.org/2001/XMLSchema#> .\n"

(* a row: the axioms in a document <http://ex.org/o>, against the triples the mapping gives, in Turtle *)
let row name axioms triples =
  cases := ("ofn: " ^ name, axioms) :: !cases;
  let ofn = header ^ "Ontology(<http://ex.org/o>\n" ^ axioms ^ "\n)\n" in
  let ttl = ttl_header ^ "<http://ex.org/o> a owl:Ontology .\n" ^ triples in
  match quads Rdf.Functional ofn, quads Rdf.Turtle ttl with
  | got, want ->
    let ok = Rdf_iso.iso got want in
    check ("ofn: " ^ name) ok;
    if not ok then begin
      print_endline "  read:"; List.iter (fun l -> print_string ("    " ^ l)) (nt got);
      print_endline "  the table's:"; List.iter (fun l -> print_string ("    " ^ l)) (nt want)
    end
  | exception Rdf.Error { line; col; msg } -> check (Printf.sprintf "ofn: %s: %d:%d %s" name line col msg) false

let () =
  print_endline "- ofn: each axiom kind to its triples (W3C mapping tables)";
  (* Table 1: the document, its header *)
  (match
     quads Rdf.Functional
       (header ^ "Ontology(<http://ex.org/o> <http://ex.org/o/2> Import(<http://ex.org/i>) Annotation(rdfs:label \"O\") SubClassOf(:A :B))")
   with
   | got ->
     check "ofn: Ontology( ontologyIRI versionIRI Import annotation axiom )"
       (Rdf_iso.iso got
          (quads Rdf.Turtle
             (ttl_header ^ "<http://ex.org/o> a owl:Ontology ; owl:versionIRI <http://ex.org/o/2> ; owl:imports <http://ex.org/i> ; rdfs:label \"O\" .\n:A rdfs:subClassOf :B .")))
   | exception Rdf.Error { msg; _ } -> check ("ofn: the header: " ^ msg) false);
  check "ofn: Ontology( Import ) without an IRI: a blank node"
    (Rdf_iso.iso (quads Rdf.Functional "Ontology(Import(<http://ex.org/i>))") (quads Rdf.Turtle (ttl_header ^ "[] a owl:Ontology ; owl:imports <http://ex.org/i> .")));
  check "ofn: Ontology() empty" (Rdf_iso.iso (quads Rdf.Functional "Ontology()") (quads Rdf.Turtle (ttl_header ^ "[] a owl:Ontology .")));
  (* Table 1: names and literals *)
  row "C, OP, a: an IRI each, abbreviated or full" "ClassAssertion(<http://ex.org/C> :a) ObjectPropertyAssertion(:op :a <http://ex.org/b>)" ":a a :C ; :op :b .";
  row "a plain literal is xsd:string" "DataPropertyAssertion(:dp :a \"abc\")" ":a :dp \"abc\"^^xsd:string .";
  row "a literal with a language tag" "DataPropertyAssertion(:dp :a \"abc\"@en-GB)" ":a :dp \"abc\"@en-GB .";
  row "\"abc@\"^^rdf:PlainLiteral is \"abc\"" "DataPropertyAssertion(:dp :a \"abc@\"^^rdf:PlainLiteral)" ":a :dp \"abc\" .";
  row "\"abc@fr\"^^rdf:PlainLiteral is \"abc\"@fr" "DataPropertyAssertion(:dp :a \"abc@fr\"^^rdf:PlainLiteral)" ":a :dp \"abc\"@fr .";
  row "a typed literal as it is" "DataPropertyAssertion(:dp :a \"007\"^^xsd:integer)" ":a :dp \"007\"^^xsd:integer .";
  row "escapes and line breaks in a string" "DataPropertyAssertion(:dp :a \"say \\\"hi\\\" \\\\ there\nnext\")" ":a :dp \"say \\\"hi\\\" \\\\ there\\nnext\" .";
  row "an anonymous individual: one blank node by its node ID" "ClassAssertion(:C _:x) ObjectPropertyAssertion(:op _:x :b)" "_:y a :C ; :op :b .";
  (* Table 1: declarations *)
  row "Declaration( Datatype )" "Declaration(Datatype(:D))" ":D a rdfs:Datatype .";
  row "Declaration( Class )" "Declaration(Class(:C))" ":C a owl:Class .";
  row "Declaration( ObjectProperty )" "Declaration(ObjectProperty(:p))" ":p a owl:ObjectProperty .";
  row "Declaration( DataProperty )" "Declaration(DataProperty(:p))" ":p a owl:DatatypeProperty .";
  row "Declaration( AnnotationProperty )" "Declaration(AnnotationProperty(:p))" ":p a owl:AnnotationProperty .";
  row "Declaration( NamedIndividual )" "Declaration(NamedIndividual(:a))" ":a a owl:NamedIndividual .";
  (* Table 1: property expressions and data ranges *)
  row "ObjectInverseOf" "SubObjectPropertyOf(ObjectInverseOf(:p) :q)" "[ owl:inverseOf :p ] rdfs:subPropertyOf :q .";
  row "DataIntersectionOf" "DataPropertyRange(:dp DataIntersectionOf(xsd:integer xsd:decimal))"
    ":dp rdfs:range [ a rdfs:Datatype ; owl:intersectionOf ( xsd:integer xsd:decimal ) ] .";
  row "DataUnionOf" "DataPropertyRange(:dp DataUnionOf(xsd:integer xsd:string))" ":dp rdfs:range [ a rdfs:Datatype ; owl:unionOf ( xsd:integer xsd:string ) ] .";
  row "DataComplementOf" "DataPropertyRange(:dp DataComplementOf(xsd:integer))" ":dp rdfs:range [ a rdfs:Datatype ; owl:datatypeComplementOf xsd:integer ] .";
  row "DataOneOf" "DataPropertyRange(:dp DataOneOf(\"a\" \"1\"^^xsd:integer))" ":dp rdfs:range [ a rdfs:Datatype ; owl:oneOf ( \"a\" 1 ) ] .";
  row "DatatypeRestriction" "DataPropertyRange(:dp DatatypeRestriction(xsd:integer xsd:minInclusive \"5\"^^xsd:integer xsd:maxExclusive \"10\"^^xsd:integer))"
    ":dp rdfs:range [ a rdfs:Datatype ; owl:onDatatype xsd:integer ; owl:withRestrictions ( [ xsd:minInclusive 5 ] [ xsd:maxExclusive 10 ] ) ] .";
  (* Table 1: class expressions *)
  let ce name expr triples = row name ("SubClassOf(:A " ^ expr ^ ")") (":A rdfs:subClassOf " ^ triples ^ " .") in
  ce "ObjectIntersectionOf" "ObjectIntersectionOf(:B :C)" "[ a owl:Class ; owl:intersectionOf ( :B :C ) ]";
  ce "ObjectUnionOf" "ObjectUnionOf(:B :C)" "[ a owl:Class ; owl:unionOf ( :B :C ) ]";
  ce "ObjectComplementOf" "ObjectComplementOf(:B)" "[ a owl:Class ; owl:complementOf :B ]";
  ce "ObjectOneOf" "ObjectOneOf(:a :b)" "[ a owl:Class ; owl:oneOf ( :a :b ) ]";
  ce "ObjectSomeValuesFrom" "ObjectSomeValuesFrom(:p :B)" "[ a owl:Restriction ; owl:onProperty :p ; owl:someValuesFrom :B ]";
  ce "ObjectAllValuesFrom" "ObjectAllValuesFrom(:p :B)" "[ a owl:Restriction ; owl:onProperty :p ; owl:allValuesFrom :B ]";
  ce "ObjectHasValue" "ObjectHasValue(:p :a)" "[ a owl:Restriction ; owl:onProperty :p ; owl:hasValue :a ]";
  ce "ObjectHasSelf" "ObjectHasSelf(:p)" "[ a owl:Restriction ; owl:onProperty :p ; owl:hasSelf true ]";
  let card = "\"2\"^^xsd:nonNegativeInteger" in
  ce "ObjectMinCardinality( n OPE )" "ObjectMinCardinality(2 :p)" ("[ a owl:Restriction ; owl:onProperty :p ; owl:minCardinality " ^ card ^ " ]");
  ce "ObjectMinCardinality( n OPE CE )" "ObjectMinCardinality(2 :p :B)" ("[ a owl:Restriction ; owl:onProperty :p ; owl:minQualifiedCardinality " ^ card ^ " ; owl:onClass :B ]");
  ce "ObjectMaxCardinality( n OPE )" "ObjectMaxCardinality(2 :p)" ("[ a owl:Restriction ; owl:onProperty :p ; owl:maxCardinality " ^ card ^ " ]");
  ce "ObjectMaxCardinality( n OPE CE )" "ObjectMaxCardinality(2 :p :B)" ("[ a owl:Restriction ; owl:onProperty :p ; owl:maxQualifiedCardinality " ^ card ^ " ; owl:onClass :B ]");
  ce "ObjectExactCardinality( n OPE )" "ObjectExactCardinality(2 :p)" ("[ a owl:Restriction ; owl:onProperty :p ; owl:cardinality " ^ card ^ " ]");
  ce "ObjectExactCardinality( n OPE CE )" "ObjectExactCardinality(2 :p :B)" ("[ a owl:Restriction ; owl:onProperty :p ; owl:qualifiedCardinality " ^ card ^ " ; owl:onClass :B ]");
  ce "DataSomeValuesFrom( DPE DR )" "DataSomeValuesFrom(:d xsd:integer)" "[ a owl:Restriction ; owl:onProperty :d ; owl:someValuesFrom xsd:integer ]";
  ce "DataSomeValuesFrom( DPE1 DPE2 DR )" "DataSomeValuesFrom(:d :e xsd:integer)" "[ a owl:Restriction ; owl:onProperties ( :d :e ) ; owl:someValuesFrom xsd:integer ]";
  ce "DataAllValuesFrom( DPE DR )" "DataAllValuesFrom(:d xsd:integer)" "[ a owl:Restriction ; owl:onProperty :d ; owl:allValuesFrom xsd:integer ]";
  ce "DataAllValuesFrom( DPE1 DPE2 DR )" "DataAllValuesFrom(:d :e DataComplementOf(xsd:integer))"
    "[ a owl:Restriction ; owl:onProperties ( :d :e ) ; owl:allValuesFrom [ a rdfs:Datatype ; owl:datatypeComplementOf xsd:integer ] ]";
  ce "DataHasValue" "DataHasValue(:d \"x\")" "[ a owl:Restriction ; owl:onProperty :d ; owl:hasValue \"x\" ]";
  ce "DataMinCardinality( n DPE )" "DataMinCardinality(2 :d)" ("[ a owl:Restriction ; owl:onProperty :d ; owl:minCardinality " ^ card ^ " ]");
  ce "DataMinCardinality( n DPE DR )" "DataMinCardinality(2 :d xsd:string)" ("[ a owl:Restriction ; owl:onProperty :d ; owl:minQualifiedCardinality " ^ card ^ " ; owl:onDataRange xsd:string ]");
  ce "DataMaxCardinality( n DPE )" "DataMaxCardinality(2 :d)" ("[ a owl:Restriction ; owl:onProperty :d ; owl:maxCardinality " ^ card ^ " ]");
  ce "DataMaxCardinality( n DPE DR )" "DataMaxCardinality(2 :d xsd:string)" ("[ a owl:Restriction ; owl:onProperty :d ; owl:maxQualifiedCardinality " ^ card ^ " ; owl:onDataRange xsd:string ]");
  ce "DataExactCardinality( n DPE )" "DataExactCardinality(2 :d)" ("[ a owl:Restriction ; owl:onProperty :d ; owl:cardinality " ^ card ^ " ]");
  ce "DataExactCardinality( n DPE DR )" "DataExactCardinality(2 :d xsd:string)" ("[ a owl:Restriction ; owl:onProperty :d ; owl:qualifiedCardinality " ^ card ^ " ; owl:onDataRange xsd:string ]");
  (* Table 1: axioms *)
  row "SubClassOf" "SubClassOf(:A :B)" ":A rdfs:subClassOf :B .";
  row "EquivalentClasses" "EquivalentClasses(:A :B ObjectComplementOf(:C))" ":A owl:equivalentClass :B . :B owl:equivalentClass [ a owl:Class ; owl:complementOf :C ] .";
  row "DisjointClasses( CE1 CE2 )" "DisjointClasses(:A :B)" ":A owl:disjointWith :B .";
  row "DisjointClasses( CE1 CE2 CE3 )" "DisjointClasses(:A :B :C)" "[ a owl:AllDisjointClasses ; owl:members ( :A :B :C ) ] .";
  row "DisjointUnion" "DisjointUnion(:A :B :C)" ":A owl:disjointUnionOf ( :B :C ) .";
  row "SubObjectPropertyOf" "SubObjectPropertyOf(:p :q)" ":p rdfs:subPropertyOf :q .";
  row "SubObjectPropertyOf( ObjectPropertyChain )" "SubObjectPropertyOf(ObjectPropertyChain(:p ObjectInverseOf(:q)) :r)"
    ":r owl:propertyChainAxiom ( :p [ owl:inverseOf :q ] ) .";
  row "EquivalentObjectProperties" "EquivalentObjectProperties(:p :q)" ":p owl:equivalentProperty :q .";
  row "DisjointObjectProperties( OPE1 OPE2 )" "DisjointObjectProperties(:p :q)" ":p owl:propertyDisjointWith :q .";
  row "DisjointObjectProperties( OPE1 OPE2 OPE3 )" "DisjointObjectProperties(:p :q :r)" "[ a owl:AllDisjointProperties ; owl:members ( :p :q :r ) ] .";
  row "ObjectPropertyDomain" "ObjectPropertyDomain(:p :A)" ":p rdfs:domain :A .";
  row "ObjectPropertyRange" "ObjectPropertyRange(:p :A)" ":p rdfs:range :A .";
  row "InverseObjectProperties" "InverseObjectProperties(:p :q)" ":p owl:inverseOf :q .";
  List.iter
    (fun c -> row (c ^ "ObjectProperty") (c ^ "ObjectProperty(:p)") (":p a owl:" ^ c ^ "Property ."))
    [ "Functional"; "InverseFunctional"; "Reflexive"; "Irreflexive"; "Symmetric"; "Asymmetric"; "Transitive" ];
  row "SubDataPropertyOf" "SubDataPropertyOf(:d :e)" ":d rdfs:subPropertyOf :e .";
  row "EquivalentDataProperties" "EquivalentDataProperties(:d :e)" ":d owl:equivalentProperty :e .";
  row "DisjointDataProperties( DPE1 DPE2 )" "DisjointDataProperties(:d :e)" ":d owl:propertyDisjointWith :e .";
  row "DisjointDataProperties( DPE1 DPE2 DPE3 )" "DisjointDataProperties(:d :e :f)" "[ a owl:AllDisjointProperties ; owl:members ( :d :e :f ) ] .";
  row "DataPropertyDomain" "DataPropertyDomain(:d :A)" ":d rdfs:domain :A .";
  row "DataPropertyRange" "DataPropertyRange(:d xsd:integer)" ":d rdfs:range xsd:integer .";
  row "FunctionalDataProperty" "FunctionalDataProperty(:d)" ":d a owl:FunctionalProperty .";
  row "DatatypeDefinition" "DatatypeDefinition(:D DataUnionOf(xsd:integer xsd:string))" ":D owl:equivalentClass [ a rdfs:Datatype ; owl:unionOf ( xsd:integer xsd:string ) ] .";
  row "HasKey" "HasKey(:A (:p ObjectInverseOf(:q)) (:d))" ":A owl:hasKey ( :p [ owl:inverseOf :q ] :d ) .";
  row "HasKey with no property: SEQ is rdf:nil" "HasKey(:A () ())" ":A owl:hasKey () .";
  row "SameIndividual" "SameIndividual(:a :b :c)" ":a owl:sameAs :b . :b owl:sameAs :c .";
  row "DifferentIndividuals( a1 a2 )" "DifferentIndividuals(:a :b)" ":a owl:differentFrom :b .";
  row "DifferentIndividuals( a1 a2 a3 )" "DifferentIndividuals(:a :b :c)" "[ a owl:AllDifferent ; owl:members ( :a :b :c ) ] .";
  row "ClassAssertion" "ClassAssertion(ObjectSomeValuesFrom(:p :B) :a)" ":a a [ a owl:Restriction ; owl:onProperty :p ; owl:someValuesFrom :B ] .";
  row "ObjectPropertyAssertion" "ObjectPropertyAssertion(:p :a :b)" ":a :p :b .";
  row "ObjectPropertyAssertion( ObjectInverseOf( OP ) a1 a2 )" "ObjectPropertyAssertion(ObjectInverseOf(:p) :a :b)" ":b :p :a .";
  row "NegativeObjectPropertyAssertion" "NegativeObjectPropertyAssertion(:p :a :b)"
    "[ a owl:NegativePropertyAssertion ; owl:sourceIndividual :a ; owl:assertionProperty :p ; owl:targetIndividual :b ] .";
  row "DataPropertyAssertion" "DataPropertyAssertion(:d :a \"5\"^^xsd:integer)" ":a :d 5 .";
  row "NegativeDataPropertyAssertion" "NegativeDataPropertyAssertion(:d :a \"5\"^^xsd:integer)"
    "[ a owl:NegativePropertyAssertion ; owl:sourceIndividual :a ; owl:assertionProperty :d ; owl:targetValue 5 ] .";
  row "AnnotationAssertion" "AnnotationAssertion(rdfs:comment :a \"x\"@en) AnnotationAssertion(:ap _:n :a)" ":a rdfs:comment \"x\"@en . [] :ap :a .";
  row "SubAnnotationPropertyOf" "SubAnnotationPropertyOf(:ap :aq)" ":ap rdfs:subPropertyOf :aq .";
  row "AnnotationPropertyDomain" "AnnotationPropertyDomain(:ap :A)" ":ap rdfs:domain :A .";
  row "AnnotationPropertyRange" "AnnotationPropertyRange(:ap :A)" ":ap rdfs:range :A .";
  (* Table 2: annotations, and 2.3: axioms with annotations *)
  check "ofn: Annotation( AP av ) of the document, and an annotation's annotation (Table 2)"
    (Rdf_iso.iso
       (quads Rdf.Functional (header ^ "Ontology(<http://ex.org/o> Annotation(Annotation(:by :ann) rdfs:label \"O\"))"))
       (quads Rdf.Turtle
          (ttl_header
         ^ "<http://ex.org/o> a owl:Ontology ; rdfs:label \"O\" . [ a owl:Annotation ; owl:annotatedSource <http://ex.org/o> ; owl:annotatedProperty rdfs:label ; owl:annotatedTarget \"O\" ; :by :ann ] .")));
  row "an axiom with a main triple, annotated (2.3.1)" "SubClassOf(Annotation(rdfs:comment \"c\") :A :B)"
    ":A rdfs:subClassOf :B . [ a owl:Axiom ; owl:annotatedSource :A ; owl:annotatedProperty rdfs:subClassOf ; owl:annotatedTarget :B ; rdfs:comment \"c\" ] .";
  row "a declaration, annotated (2.3.1)" "Declaration(Annotation(rdfs:comment \"c\") Class(:A))"
    ":A a owl:Class . [ a owl:Axiom ; owl:annotatedSource :A ; owl:annotatedProperty rdf:type ; owl:annotatedTarget owl:Class ; rdfs:comment \"c\" ] .";
  row "HasKey annotated: its first triple is main, the list's are side triples (2.3.1)" "HasKey(Annotation(rdfs:comment \"k\") :A () (:d))"
    ":A owl:hasKey _:l . _:l rdf:first :d ; rdf:rest rdf:nil . [ a owl:Axiom ; owl:annotatedSource :A ; owl:annotatedProperty owl:hasKey ; owl:annotatedTarget _:l ; rdfs:comment \"k\" ] .";
  row "a chain annotated (2.3.1)" "SubObjectPropertyOf(Annotation(rdfs:comment \"c\") ObjectPropertyChain(:p :q) :r)"
    ":r owl:propertyChainAxiom _:l . _:l rdf:first :p ; rdf:rest ( :q ) . [ a owl:Axiom ; owl:annotatedSource :r ; owl:annotatedProperty owl:propertyChainAxiom ; owl:annotatedTarget _:l ; rdfs:comment \"c\" ] .";
  row "SameIndividual of three, annotated: each pair's triple (2.3.2)" "SameIndividual(Annotation(:source :fox) :a :b :c)"
    ":a owl:sameAs :b . :b owl:sameAs :c . [ a owl:Axiom ; owl:annotatedSource :a ; owl:annotatedProperty owl:sameAs ; owl:annotatedTarget :b ; :source :fox ] . [ a owl:Axiom ; owl:annotatedSource :b ; owl:annotatedProperty owl:sameAs ; owl:annotatedTarget :c ; :source :fox ] .";
  row "DisjointClasses of three, annotated on its node (2.3.3)" "DisjointClasses(Annotation(rdfs:comment \"d\") :A :B :C)"
    "[ a owl:AllDisjointClasses ; owl:members ( :A :B :C ) ; rdfs:comment \"d\" ] .";
  row "NegativeObjectPropertyAssertion annotated on its node (2.3.3)" "NegativeObjectPropertyAssertion(Annotation(rdfs:comment \"n\") :p :a :b)"
    "[ a owl:NegativePropertyAssertion ; owl:sourceIndividual :a ; owl:assertionProperty :p ; owl:targetIndividual :b ; rdfs:comment \"n\" ] .";
  row "an annotated axiom whose annotation is annotated (2.3.1, Table 2)" "SubClassOf(Annotation(Annotation(:by :x) rdfs:comment \"c\") :A :B)"
    ":A rdfs:subClassOf :B . _:ax a owl:Axiom ; owl:annotatedSource :A ; owl:annotatedProperty rdfs:subClassOf ; owl:annotatedTarget :B ; rdfs:comment \"c\" . [ a owl:Annotation ; owl:annotatedSource _:ax ; owl:annotatedProperty rdfs:comment ; owl:annotatedTarget \"c\" ; :by :x ] ."

(* ---- accents, through a database ---- *)
let () =
  print_endline "- ofn: accents in labels and IRIs";
  let doc =
    "Prefix(:=<http://ex.org/>)\nOntology(<http://ex.org/o>\nDeclaration(Class(<http://ex.org/écran>))\nAnnotationAssertion(rdfs:label <http://ex.org/écran> \"Écran 27 pouces\"@fr)\nSubClassOf(:écranPlat <http://ex.org/écran>)\n)\n"
  in
  let qs = quads Rdf.Functional doc in
  check "ofn: an IRI with é, full and abbreviated, as written"
    (List.exists (fun (q : T.quad) -> q.s = T.Iri "http://ex.org/\xc3\xa9cran") qs && List.exists (fun (q : T.quad) -> q.s = T.Iri "http://ex.org/\xc3\xa9cranPlat") qs);
  check "ofn: a label with É, as written" (List.exists (fun (q : T.quad) -> q.o = T.Literal { lex = "\xc3\x89cran 27 pouces"; dt = T.lang_string; lang = "fr" }) qs);
  let db = fork empty in
  let vo = match setup db with Ok v -> v | Error e -> failwith (message e) in
  (match Rdf_load.load_string db vo (Rdf_load.default Rdf.Functional) doc with Ok _ -> () | Error (e, _) -> check ("load: " ^ Rdf_load.error_message e) false);
  let b = Buffer.create 1024 in
  ignore (Rdf_dump.dump (view db) vo (Rdf_out.writer Rdf.Ntriples (Buffer.add_string b)));
  let out = Buffer.contents b in
  let has s = Check.contains out s in
  check "ofn: through a database and N-Triples, byte for byte"
    (has "<http://ex.org/\xc3\xa9cran> <http://www.w3.org/2000/01/rdf-schema#label> \"\xc3\x89cran 27 pouces\"@fr ."
    && has "<http://ex.org/\xc3\xa9cranPlat> <http://www.w3.org/2000/01/rdf-schema#subClassOf> <http://ex.org/\xc3\xa9cran> .")

(* ---- OWL/XML: each element of the schema, against the functional syntax ---- *)
let owx_header = "<?xml version=\"1.0\"?>\n<Ontology xmlns=\"http://www.w3.org/2002/07/owl#\" xml:base=\"http://ex.org/\" ontologyIRI=\"http://ex.org/o\">\n<Prefix name=\"\" IRI=\"http://ex.org/\"/>\n"

(* the shorthands of the OWL/XML side: an element of children, and the entities (a name: relative to xml:base;
   with ':' an abbreviated IRI, with "://" a full one) *)
let el name kids = "<" ^ name ^ ">" ^ String.concat "" kids ^ "</" ^ name ^ ">"
let ent kind n = if String.contains n ':' && not (Check.contains n "://") then Printf.sprintf "<%s abbreviatedIRI=\"%s\"/>" kind n else Printf.sprintf "<%s IRI=\"%s\"/>" kind n
let c = ent "Class" and op = ent "ObjectProperty" and dp = ent "DataProperty" and ap = ent "AnnotationProperty"
let ind = ent "NamedIndividual" and dt = ent "Datatype"
let anon id = Printf.sprintf "<AnonymousIndividual nodeID=\"%s\"/>" id
let lit ?dt ?lang s =
  Printf.sprintf "<Literal%s%s>%s</Literal>" (match dt with Some d -> " datatypeIRI=\"" ^ d ^ "\"" | None -> "") (match lang with Some l -> " xml:lang=\"" ^ l ^ "\"" | None -> "") s
let xsd_ s = "http://www.w3.org/2001/XMLSchema#" ^ s
let ann p v = el "Annotation" [ ap p; v ]

(* a row: the functional axioms and the OWL/XML elements, in a document <http://ex.org/o> each: the same triples *)
let owx_row name axioms elements =
  cases := ("owx: " ^ name, axioms) :: !cases;
  let ofn = header ^ "Ontology(<http://ex.org/o>\n" ^ axioms ^ "\n)\n" in
  let owx = owx_header ^ String.concat "\n" elements ^ "\n</Ontology>\n" in
  match quads Rdf.Functional ofn, quads Rdf.Owlxml owx with
  | want, got ->
    let ok = Rdf_iso.iso got want in
    check ("owx: " ^ name) ok;
    if not ok then begin
      print_endline "  read:"; List.iter (fun l -> print_string ("    " ^ l)) (nt got);
      print_endline "  the functional syntax's:"; List.iter (fun l -> print_string ("    " ^ l)) (nt want)
    end
  | exception Rdf.Error { line; col; msg } -> check (Printf.sprintf "owx: %s: %d:%d %s" name line col msg) false

let () =
  print_endline "- owx: each element of the schema to its axiom";
  let sub x = el "SubClassOf" [ c "X"; x ] in
  let sub_f x = "SubClassOf(:X " ^ x ^ ")" in
  (* the document's header *)
  check "owx: Ontology ontologyIRI versionIRI, Import, Annotation"
    (Rdf_iso.iso
       (quads Rdf.Owlxml
          "<Ontology xmlns=\"http://www.w3.org/2002/07/owl#\" xml:base=\"http://ex.org/\" ontologyIRI=\"o\" versionIRI=\"o/2\"><Import> i </Import><Annotation><AnnotationProperty abbreviatedIRI=\"rdfs:label\"/><Literal>O</Literal></Annotation><SubClassOf><Class IRI=\"A\"/><Class IRI=\"B\"/></SubClassOf></Ontology>")
       (quads Rdf.Functional
          (header ^ "Ontology(<http://ex.org/o> <http://ex.org/o/2> Import(<http://ex.org/i>) Annotation(rdfs:label \"O\") SubClassOf(:A :B))")));
  check "owx: an Ontology with no ontologyIRI: a blank node"
    (Rdf_iso.iso (quads Rdf.Owlxml "<Ontology xmlns=\"http://www.w3.org/2002/07/owl#\"/>") (quads Rdf.Functional "Ontology()"));
  (* entities, declarations, IRIs *)
  owx_row "Declaration of each entity"
    "Declaration(Class(:A)) Declaration(Datatype(:D)) Declaration(ObjectProperty(:p)) Declaration(DataProperty(:d)) Declaration(AnnotationProperty(:ap)) Declaration(NamedIndividual(:a))"
    [ el "Declaration" [ c "A" ]; el "Declaration" [ dt "D" ]; el "Declaration" [ op "p" ]; el "Declaration" [ dp "d" ];
      el "Declaration" [ ap "ap" ]; el "Declaration" [ ind "a" ] ];
  owx_row "an IRI relative to xml:base, abbreviated, full; xml:base on an axiom"
    "SubClassOf(:A <http://ex.org/B>) SubClassOf(:A xsd:integer) SubClassOf(<http://other.org/C> <http://other.org/D>)"
    [ el "SubClassOf" [ c "A"; c "http://ex.org/B" ]; el "SubClassOf" [ c ":A"; c "xsd:integer" ];
      "<SubClassOf xml:base=\"http://other.org/\">" ^ c "C" ^ c "D" ^ "</SubClassOf>" ];
  (* class axioms *)
  owx_row "SubClassOf" "SubClassOf(:A :B)" [ el "SubClassOf" [ c "A"; c "B" ] ];
  owx_row "EquivalentClasses" "EquivalentClasses(:A :B :C)" [ el "EquivalentClasses" [ c "A"; c "B"; c "C" ] ];
  owx_row "DisjointClasses" "DisjointClasses(:A :B :C)" [ el "DisjointClasses" [ c "A"; c "B"; c "C" ] ];
  owx_row "DisjointUnion" "DisjointUnion(:A :B :C)" [ el "DisjointUnion" [ c "A"; c "B"; c "C" ] ];
  (* object property axioms *)
  owx_row "SubObjectPropertyOf" "SubObjectPropertyOf(:p :q)" [ el "SubObjectPropertyOf" [ op "p"; op "q" ] ];
  owx_row "SubObjectPropertyOf of an ObjectPropertyChain with an ObjectInverseOf"
    "SubObjectPropertyOf(ObjectPropertyChain(:p ObjectInverseOf(:q)) :r)"
    [ el "SubObjectPropertyOf" [ el "ObjectPropertyChain" [ op "p"; el "ObjectInverseOf" [ op "q" ] ]; op "r" ] ];
  owx_row "EquivalentObjectProperties, DisjointObjectProperties, InverseObjectProperties"
    "EquivalentObjectProperties(:p :q) DisjointObjectProperties(:p :q) InverseObjectProperties(:p :q)"
    [ el "EquivalentObjectProperties" [ op "p"; op "q" ]; el "DisjointObjectProperties" [ op "p"; op "q" ]; el "InverseObjectProperties" [ op "p"; op "q" ] ];
  owx_row "ObjectPropertyDomain, ObjectPropertyRange" "ObjectPropertyDomain(:p :A) ObjectPropertyRange(:p :A)"
    [ el "ObjectPropertyDomain" [ op "p"; c "A" ]; el "ObjectPropertyRange" [ op "p"; c "A" ] ];
  let chars = [ "Functional"; "InverseFunctional"; "Reflexive"; "Irreflexive"; "Symmetric"; "Asymmetric"; "Transitive" ] in
  owx_row "the seven characteristics of object properties"
    (String.concat " " (List.map (fun k -> k ^ "ObjectProperty(:p)") chars))
    (List.map (fun k -> el (k ^ "ObjectProperty") [ op "p" ]) chars);
  (* data property axioms *)
  owx_row "SubDataPropertyOf, EquivalentDataProperties, DisjointDataProperties, FunctionalDataProperty"
    "SubDataPropertyOf(:d :e) EquivalentDataProperties(:d :e) DisjointDataProperties(:d :e) FunctionalDataProperty(:d)"
    [ el "SubDataPropertyOf" [ dp "d"; dp "e" ]; el "EquivalentDataProperties" [ dp "d"; dp "e" ]; el "DisjointDataProperties" [ dp "d"; dp "e" ];
      el "FunctionalDataProperty" [ dp "d" ] ];
  owx_row "DataPropertyDomain, DataPropertyRange" "DataPropertyDomain(:d :A) DataPropertyRange(:d xsd:integer)"
    [ el "DataPropertyDomain" [ dp "d"; c "A" ]; el "DataPropertyRange" [ dp "d"; dt "xsd:integer" ] ];
  owx_row "DatatypeDefinition of a DatatypeRestriction (FacetRestriction)"
    "DatatypeDefinition(:D DatatypeRestriction(xsd:integer xsd:minInclusive \"1\"^^xsd:integer xsd:maxExclusive \"9\"^^xsd:integer))"
    [ el "DatatypeDefinition"
        [ dt "D";
          el "DatatypeRestriction"
            [ dt "xsd:integer";
              "<FacetRestriction facet=\"" ^ xsd_ "minInclusive" ^ "\">" ^ lit ~dt:(xsd_ "integer") "1" ^ "</FacetRestriction>";
              "<FacetRestriction facet=\"" ^ xsd_ "maxExclusive" ^ "\">" ^ lit ~dt:(xsd_ "integer") "9" ^ "</FacetRestriction>" ] ] ];
  owx_row "DataIntersectionOf, DataUnionOf, DataComplementOf, DataOneOf"
    "DataPropertyRange(:d DataIntersectionOf(xsd:integer DataComplementOf(DataOneOf(\"0\"^^xsd:integer)))) DataPropertyRange(:e DataUnionOf(xsd:string xsd:integer))"
    [ el "DataPropertyRange" [ dp "d"; el "DataIntersectionOf" [ dt "xsd:integer"; el "DataComplementOf" [ el "DataOneOf" [ lit ~dt:(xsd_ "integer") "0" ] ] ] ];
      el "DataPropertyRange" [ dp "e"; el "DataUnionOf" [ dt "xsd:string"; dt "xsd:integer" ] ] ];
  (* keys and assertions *)
  owx_row "HasKey: a class, its object properties, its data properties" "HasKey(:A (:p ObjectInverseOf(:q)) (:d))"
    [ el "HasKey" [ c "A"; op "p"; el "ObjectInverseOf" [ op "q" ]; dp "d" ] ];
  owx_row "HasKey of data properties only" "HasKey(:A () (:d :e))" [ el "HasKey" [ c "A"; dp "d"; dp "e" ] ];
  owx_row "SameIndividual, DifferentIndividuals" "SameIndividual(:a :b) DifferentIndividuals(:a :b :c)"
    [ el "SameIndividual" [ ind "a"; ind "b" ]; el "DifferentIndividuals" [ ind "a"; ind "b"; ind "c" ] ];
  owx_row "ClassAssertion, ObjectPropertyAssertion, NegativeObjectPropertyAssertion with an anonymous individual"
    "ClassAssertion(:A :a) ObjectPropertyAssertion(:p :a :b) NegativeObjectPropertyAssertion(:p :a _:x) ClassAssertion(:B _:x)"
    [ el "ClassAssertion" [ c "A"; ind "a" ]; el "ObjectPropertyAssertion" [ op "p"; ind "a"; ind "b" ];
      el "NegativeObjectPropertyAssertion" [ op "p"; ind "a"; anon "x" ]; el "ClassAssertion" [ c "B"; anon "x" ] ];
  owx_row "DataPropertyAssertion, NegativeDataPropertyAssertion" "DataPropertyAssertion(:d :a \"5\"^^xsd:integer) NegativeDataPropertyAssertion(:d :a \"x\")"
    [ el "DataPropertyAssertion" [ dp "d"; ind "a"; lit ~dt:(xsd_ "integer") "5" ]; el "NegativeDataPropertyAssertion" [ dp "d"; ind "a"; lit "x" ] ];
  (* annotation axioms *)
  owx_row "AnnotationAssertion of an IRI, an AbbreviatedIRI, an anonymous individual; values IRI, anonymous, literal"
    "AnnotationAssertion(rdfs:label :a \"l\"@en) AnnotationAssertion(:ap :a :b) AnnotationAssertion(:ap _:x _:y) AnnotationAssertion(:ap :c \"5\"^^xsd:integer)"
    [ el "AnnotationAssertion" [ ap "rdfs:label"; "<IRI>a</IRI>"; lit ~lang:"en" "l" ];
      el "AnnotationAssertion" [ ap "ap"; "<AbbreviatedIRI>:a</AbbreviatedIRI>"; "<IRI>http://ex.org/b</IRI>" ];
      el "AnnotationAssertion" [ ap "ap"; anon "x"; anon "y" ];
      el "AnnotationAssertion" [ ap "ap"; "<IRI> c </IRI>"; lit ~dt:(xsd_ "integer") "5" ] ];
  owx_row "SubAnnotationPropertyOf, AnnotationPropertyDomain, AnnotationPropertyRange"
    "SubAnnotationPropertyOf(:ap :aq) AnnotationPropertyDomain(:ap :A) AnnotationPropertyRange(:ap :B)"
    [ el "SubAnnotationPropertyOf" [ ap "ap"; ap "aq" ]; el "AnnotationPropertyDomain" [ ap "ap"; "<IRI>A</IRI>" ];
      el "AnnotationPropertyRange" [ ap "ap"; "<AbbreviatedIRI>:B</AbbreviatedIRI>" ] ];
  (* class expressions *)
  owx_row "ObjectIntersectionOf, ObjectUnionOf, ObjectComplementOf, ObjectOneOf"
    (String.concat " " (List.map sub_f [ "ObjectIntersectionOf(:A :B)"; "ObjectUnionOf(:A :B)"; "ObjectComplementOf(:A)"; "ObjectOneOf(:a :b)" ]))
    [ sub (el "ObjectIntersectionOf" [ c "A"; c "B" ]); sub (el "ObjectUnionOf" [ c "A"; c "B" ]); sub (el "ObjectComplementOf" [ c "A" ]);
      sub (el "ObjectOneOf" [ ind "a"; ind "b" ]) ];
  owx_row "ObjectSomeValuesFrom, ObjectAllValuesFrom of an inverse, ObjectHasValue, ObjectHasSelf"
    (String.concat " " (List.map sub_f [ "ObjectSomeValuesFrom(:p :A)"; "ObjectAllValuesFrom(ObjectInverseOf(:p) :A)"; "ObjectHasValue(:p :a)"; "ObjectHasSelf(:p)" ]))
    [ sub (el "ObjectSomeValuesFrom" [ op "p"; c "A" ]); sub (el "ObjectAllValuesFrom" [ el "ObjectInverseOf" [ op "p" ]; c "A" ]);
      sub (el "ObjectHasValue" [ op "p"; ind "a" ]); sub (el "ObjectHasSelf" [ op "p" ]) ];
  owx_row "ObjectMinCardinality, ObjectMaxCardinality qualified, ObjectExactCardinality qualified"
    (String.concat " " (List.map sub_f [ "ObjectMinCardinality(2 :p)"; "ObjectMaxCardinality(3 :p :A)"; "ObjectExactCardinality(1 :p :A)" ]))
    [ sub ("<ObjectMinCardinality cardinality=\"2\">" ^ op "p" ^ "</ObjectMinCardinality>");
      sub ("<ObjectMaxCardinality cardinality=\"3\">" ^ op "p" ^ c "A" ^ "</ObjectMaxCardinality>");
      sub ("<ObjectExactCardinality cardinality=\"1\">" ^ op "p" ^ c "A" ^ "</ObjectExactCardinality>") ];
  owx_row "DataSomeValuesFrom of one and of two properties, DataAllValuesFrom, DataHasValue"
    (String.concat " "
       (List.map sub_f [ "DataSomeValuesFrom(:d xsd:integer)"; "DataSomeValuesFrom(:d :e xsd:integer)"; "DataAllValuesFrom(:d DataOneOf(\"a\" \"b\"))"; "DataHasValue(:d \"5\"^^xsd:integer)" ]))
    [ sub (el "DataSomeValuesFrom" [ dp "d"; dt "xsd:integer" ]); sub (el "DataSomeValuesFrom" [ dp "d"; dp "e"; dt "xsd:integer" ]);
      sub (el "DataAllValuesFrom" [ dp "d"; el "DataOneOf" [ lit "a"; lit "b" ] ]); sub (el "DataHasValue" [ dp "d"; lit ~dt:(xsd_ "integer") "5" ]) ];
  owx_row "DataMinCardinality, DataMaxCardinality qualified, DataExactCardinality qualified"
    (String.concat " " (List.map sub_f [ "DataMinCardinality(1 :d)"; "DataMaxCardinality(2 :d xsd:string)"; "DataExactCardinality(1 :d DataComplementOf(xsd:string))" ]))
    [ sub ("<DataMinCardinality cardinality=\"1\">" ^ dp "d" ^ "</DataMinCardinality>");
      sub ("<DataMaxCardinality cardinality=\"2\">" ^ dp "d" ^ dt "xsd:string" ^ "</DataMaxCardinality>");
      sub ("<DataExactCardinality cardinality=\"1\">" ^ dp "d" ^ el "DataComplementOf" [ dt "xsd:string" ] ^ "</DataExactCardinality>") ];
  (* literals *)
  owx_row "literals: plain, with a language, typed, rdf:PlainLiteral both ways"
    "DataPropertyAssertion(:d :a \"abc\") DataPropertyAssertion(:d :a \"abc\"@en-GB) DataPropertyAssertion(:d :a \"007\"^^xsd:integer) DataPropertyAssertion(:d :b \"abc@fr\"^^rdf:PlainLiteral) DataPropertyAssertion(:d :c \"xyz\"@de) DataPropertyAssertion(:d :c \"lmn\"@it)"
    [ el "DataPropertyAssertion" [ dp "d"; ind "a"; lit "abc" ]; el "DataPropertyAssertion" [ dp "d"; ind "a"; lit ~lang:"en-GB" "abc" ];
      el "DataPropertyAssertion" [ dp "d"; ind "a"; lit ~dt:(xsd_ "integer") "007" ];
      el "DataPropertyAssertion" [ dp "d"; ind "b"; lit ~dt:(T.rdf ^ "PlainLiteral") "abc@fr" ];
      el "DataPropertyAssertion" [ dp "d"; ind "c"; lit ~dt:(T.rdf ^ "PlainLiteral") ~lang:"de" "xyz" ];
      el "DataPropertyAssertion" [ dp "d"; ind "c"; lit ~dt:(T.rdf ^ "langString") ~lang:"it" "lmn" ] ];
  owx_row "a literal's text as written: spaces, entities, CDATA"
    "DataPropertyAssertion(:d :a \" a < b & c \") DataPropertyAssertion(:d :a \"<x/>\")"
    [ el "DataPropertyAssertion" [ dp "d"; ind "a"; lit " a &lt; b &amp; c " ]; el "DataPropertyAssertion" [ dp "d"; ind "a"; lit "<![CDATA[<x/>]]>" ] ];
  (* annotations of axioms *)
  owx_row "an axiom annotated, its annotation annotated"
    "SubClassOf(Annotation(Annotation(:by :x) rdfs:comment \"c\") Annotation(:ap \"d\") :A :B)"
    [ el "SubClassOf" [ el "Annotation" [ ann "by" "<IRI>x</IRI>"; ap "rdfs:comment"; lit "c" ]; ann "ap" (lit "d"); c "A"; c "B" ] ];
  owx_row "DisjointClasses of three annotated, on its node" "DisjointClasses(Annotation(rdfs:comment \"d\") :A :B :C)"
    [ el "DisjointClasses" [ ann "rdfs:comment" (lit "d"); c "A"; c "B"; c "C" ] ];
  owx_row "a Prefix's name over a standard one" "SubClassOf(:A <http://e/B>)"
    [ "<Prefix name=\"owl\" IRI=\"http://e/\"/>"; "<SubClassOf>" ^ c "A" ^ c "owl:B" ^ "</SubClassOf>" ]

(* ---- OWL/XML: accents, through a database ---- *)
let () =
  print_endline "- owx: accents in labels and IRIs";
  let doc =
    owx_header
    ^ "<Declaration><Class IRI=\"http://ex.org/écran\"/></Declaration>\n<AnnotationAssertion><AnnotationProperty abbreviatedIRI=\"rdfs:label\"/><IRI>écran</IRI><Literal xml:lang=\"fr\">Écran 27 pouces</Literal></AnnotationAssertion>\n<SubClassOf><Class abbreviatedIRI=\":écranPlat\"/><Class IRI=\"&#xe9;cran\"/></SubClassOf>\n</Ontology>\n"
  in
  let qs = quads Rdf.Owlxml doc in
  check "owx: an IRI with é, full, relative, abbreviated and by a character reference, as written"
    (List.exists (fun (q : T.quad) -> q.s = T.Iri "http://ex.org/\xc3\xa9cran") qs
    && List.exists (fun (q : T.quad) -> q.s = T.Iri "http://ex.org/\xc3\xa9cranPlat" && q.o = T.Iri "http://ex.org/\xc3\xa9cran") qs);
  check "owx: a label with É, as written" (List.exists (fun (q : T.quad) -> q.o = T.Literal { lex = "\xc3\x89cran 27 pouces"; dt = T.lang_string; lang = "fr" }) qs);
  let db = fork empty in
  let vo = match setup db with Ok v -> v | Error e -> failwith (message e) in
  (match Rdf_load.load_string db vo (Rdf_load.default Rdf.Owlxml) doc with Ok _ -> () | Error (e, _) -> check ("load: " ^ Rdf_load.error_message e) false);
  let b = Buffer.create 1024 in
  ignore (Rdf_dump.dump (view db) vo (Rdf_out.writer Rdf.Ntriples (Buffer.add_string b)));
  let out = Buffer.contents b in
  let has s = Check.contains out s in
  check "owx: through a database and N-Triples, byte for byte"
    (has "<http://ex.org/\xc3\xa9cran> <http://www.w3.org/2000/01/rdf-schema#label> \"\xc3\x89cran 27 pouces\"@fr ."
    && has "<http://ex.org/\xc3\xa9cranPlat> <http://www.w3.org/2000/01/rdf-schema#subClassOf> <http://ex.org/\xc3\xa9cran> .")

(* ---- a .owl file in each of Protégé's three formats ---- *)
let () =
  print_endline "- owx: a .owl file in each of Protégé's three formats loads by sniffing";
  let rdfxml =
    "<?xml version=\"1.0\"?>\n<!DOCTYPE rdf:RDF [ <!ENTITY owl \"http://www.w3.org/2002/07/owl#\"> ]>\n<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns:rdfs=\"http://www.w3.org/2000/01/rdf-schema#\" xmlns:owl=\"&owl;\">\n<owl:Ontology rdf:about=\"http://ex.org/o\"/>\n<owl:Class rdf:about=\"http://ex.org/A\"><rdfs:subClassOf rdf:resource=\"http://ex.org/B\"/><rdfs:label xml:lang=\"fr\">Écran</rdfs:label></owl:Class>\n</rdf:RDF>\n"
  in
  let owlxml =
    "<?xml version=\"1.0\"?>\n<!-- saved by Protégé -->\n<!DOCTYPE Ontology [ <!ENTITY owl \"http://www.w3.org/2002/07/owl#\"> ]>\n<Ontology xmlns=\"&owl;\" xml:base=\"http://ex.org/\" ontologyIRI=\"http://ex.org/o\">\n<Declaration><Class IRI=\"A\"/></Declaration>\n<SubClassOf><Class IRI=\"A\"/><Class IRI=\"B\"/></SubClassOf>\n<AnnotationAssertion><AnnotationProperty abbreviatedIRI=\"rdfs:label\"/><IRI>A</IRI><Literal xml:lang=\"fr\">Écran</Literal></AnnotationAssertion>\n</Ontology>\n"
  in
  let functional =
    "\xef\xbb\xbf# saved by Protégé\n\nPrefix(:=<http://ex.org/>)\nOntology(<http://ex.org/o>\nDeclaration(Class(:A))\nSubClassOf(:A :B)\nAnnotationAssertion(rdfs:label :A \"Écran\"@fr)\n)\n"
  in
  check "owx: sniff: RDF/XML is none of the two (read as RDF/XML)" (Rdf.sniff rdfxml = None);
  check "owx: sniff: OWL/XML by its root <Ontology> in the OWL namespace, through an entity" (Rdf.sniff owlxml = Some Rdf.Owlxml);
  check "owx: sniff: the functional syntax by Prefix( after a comment" (Rdf.sniff functional = Some Rdf.Functional);
  check "owx: sniff: Ontology( first" (Rdf.sniff "Ontology (<http://e/o>)" = Some Rdf.Functional);
  check "owx: sniff: Turtle, JSON and an empty head are none" (Rdf.sniff "@prefix : <http://e/> ." = None && Rdf.sniff "{}" = None && Rdf.sniff "" = None);
  check "owx: sniff: another root in the OWL namespace is none" (Rdf.sniff "<owl:Class xmlns:owl=\"http://www.w3.org/2002/07/owl#\"/>" = None);
  check "owx: sniff: an Ontology root outside the OWL namespace is none" (Rdf.sniff "<Ontology xmlns=\"http://e/\"/>" = None);
  let of_owl s = Rdf.syntax_of_document "owl" (lazy s) in
  check "owx: the name owl sniffs: RDF/XML, OWL/XML, functional"
    (of_owl rdfxml = Some Rdf.Rdfxml && of_owl owlxml = Some Rdf.Owlxml && of_owl functional = Some Rdf.Functional
    && Rdf.syntax_of_document "OWL" (lazy owlxml) = Some Rdf.Owlxml);
  check "owx: the other names do not read the head" (Rdf.syntax_of_document "ttl" (lazy (failwith "read")) = Some Rdf.Turtle);
  check "owx: names" (Rdf.syntax_of_name "owx" = Some Rdf.Owlxml && Rdf.syntax_of_name "owlxml" = Some Rdf.Owlxml && Rdf.syntax_of_file "x.owx" = Some Rdf.Owlxml);
  check "owx: an RDF/XML .owl gives the same quads as before" (quads (Option.get (of_owl rdfxml)) rdfxml = quads Rdf.Rdfxml rdfxml);
  let dump doc =
    let db = fork empty in
    let vo = match setup db with Ok v -> v | Error e -> failwith (message e) in
    (match Rdf_load.load_string db vo (Rdf_load.default (Option.get (of_owl doc))) doc with Ok _ -> () | Error (e, _) -> check ("load: " ^ Rdf_load.error_message e) false);
    let b = Buffer.create 1024 in
    ignore (Rdf_dump.dump (view db) vo (Rdf_out.writer Rdf.Ntriples (Buffer.add_string b)));
    List.sort compare (String.split_on_char '\n' (Buffer.contents b))
  in
  let a = dump rdfxml in
  if dump owlxml <> a || dump functional <> a then List.iter (fun d -> print_endline "  dump:"; List.iter (fun l -> print_endline ("    " ^ l)) d) [ a; dump owlxml; dump functional ];
  check (Printf.sprintf "owx: the three load the same facts (%d lines)" (List.length a)) (List.length a = 5 && dump owlxml = a && dump functional = a)

(* ---- OWL/XML errors ---- *)
let () =
  print_endline "- owx: errors give the line and column of the element at fault";
  let bad name doc line col part =
    match quads Rdf.Owlxml doc with
    | _ -> check (Printf.sprintf "owx: %s: refused" name) false
    | exception Rdf.Error e ->
      let ok = e.line = line && e.col = col && Check.contains e.msg part in
      check (Printf.sprintf "owx: %s: line %d, column %d, %S (got %d:%d %S)" name line col part e.line e.col e.msg) ok
  in
  let doc body = owx_header ^ body ^ "\n</Ontology>\n" in
  bad "the root not Ontology" "<?xml version=\"1.0\"?>\n<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"/>" 2 1 "not <Ontology>";
  bad "no such axiom" (doc "<SubClassOff><Class IRI=\"A\"/></SubClassOff>") 4 1 "no axiom is named SubClassOff";
  bad "an entity without its IRI" (doc "<SubClassOf>\n  <Class/><Class IRI=\"B\"/></SubClassOf>") 5 3 "needs an IRI or an abbreviatedIRI";
  bad "an entity with both IRIs" (doc "<SubClassOf><Class IRI=\"A\" abbreviatedIRI=\":A\"/><Class IRI=\"B\"/></SubClassOf>") 4 13 "both";
  bad "a prefix not declared" (doc "<SubClassOf><Class abbreviatedIRI=\"ex:A\"/><Class IRI=\"B\"/></SubClassOf>") 4 13 "prefix ex: of ex:A is not declared";
  bad "a prefix declared twice" (doc "<Prefix name=\"\" IRI=\"http://e/\"/>") 4 1 "declared by two <Prefix> elements";
  bad "a Prefix after an axiom" (doc "<Declaration><Class IRI=\"A\"/></Declaration>\n<Prefix name=\"e\" IRI=\"http://e/\"/>") 5 1 "the order is";
  bad "text where elements go" (doc "<SubClassOf>A <Class IRI=\"A\"/><Class IRI=\"B\"/></SubClassOf>") 4 1 "text inside <SubClassOf>";
  bad "an element outside the OWL namespace" (doc "<SubClassOf><x:Class xmlns:x=\"http://e/\" IRI=\"A\"/><Class IRI=\"B\"/></SubClassOf>") 4 13 "not an element of OWL/XML";
  bad "a cardinality not a number" (doc "<SubClassOf><Class IRI=\"A\"/><ObjectMinCardinality cardinality=\"-1\"><ObjectProperty IRI=\"p\"/></ObjectMinCardinality></SubClassOf>") 4 29 "not a nonnegative integer";
  bad "one operand to an intersection" (doc "<SubClassOf><Class IRI=\"A\"/><ObjectIntersectionOf><Class IRI=\"B\"/></ObjectIntersectionOf></SubClassOf>") 4 29 "at least 2";
  bad "a typed literal with a language" (doc "<DataPropertyAssertion><DataProperty IRI=\"d\"/><NamedIndividual IRI=\"a\"/><Literal datatypeIRI=\"http://www.w3.org/2001/XMLSchema#string\" xml:lang=\"en\">x</Literal></DataPropertyAssertion>") 4 73 "rdf:langString only";
  bad "a relative IRI and no base" "<Ontology xmlns=\"http://www.w3.org/2002/07/owl#\">\n<Declaration><Class IRI=\"A\"/></Declaration></Ontology>" 2 14 "relative"

(* ---- from triples back to axioms (W3C mapping, section 3) ---- *)

open Owl_canon

(* a document's triples by the mapping, each axiom's apart *)
let doc_triples (o : O.ontology) =
  let all = ref [] and n = ref 0 in
  let blank () = incr n; T.Blank ("#" ^ string_of_int !n) in
  O.header_triples ~quad:(fun q -> all := q :: !all) ~blank o;
  let per = List.map (fun ax -> let l = ref [] in O.to_triples ~quad:(fun q -> l := q :: !l; all := q :: !all) ~blank ax; ax, List.rev !l) o.axioms in
  List.rev !all, per

let show_axioms title l = print_endline ("  " ^ title ^ ":"); List.iter (fun a -> print_endline ("    " ^ O.print_axiom [ "", "http://ex.org/"; "owl", T.owl; "xsd", T.xsd; "rdfs", T.rdfs; "rdf", T.rdf ] a)) l

(* the axioms of a document, declared as OWL 2 DL asks (the triples of a data property's axiom are an object
   property's but for its declaration), to triples and back: the same, and nothing left *)
let identity name (o : O.ontology) =
  (* the header's annotations name properties too: on an axiom of owl:Thing's (built in, never declared) *)
  let o = { o with axioms = List.tl (declare_all ({ O.annotations = o.annotations; kind = Declaration (Class_entity (T.owl ^ "Thing")) } :: o.axioms)) } in
  let qs, _ = doc_triples o in
  let back, rest = O.of_triples (List.to_seq qs) in
  let want = canon_set o.axioms and got = canon_set back.axioms in
  let ok = rest = [] && got = want && back.iri = o.iri && back.version = o.version && back.imports = o.imports && c_anns back.annotations = c_anns o.annotations in
  check name ok;
  if not ok then begin
    if rest <> [] then (print_endline "  left:"; List.iter (fun l -> print_string ("    " ^ l)) (nt rest));
    show_axioms "only given" (List.filter (fun a -> not (List.mem a got)) want);
    show_axioms "only read back" (List.filter (fun a -> not (List.mem a want)) got)
  end;
  ok

let () =
  print_endline "- axioms: from triples back to axioms (W3C mapping, section 3)";
  let failed = ref 0 in
  (* but a row that uses xsd:integer as a class, to test how IRIs are written: OWL 2 DL has no such axiom *)
  let cases = List.filter (fun (_, axioms) -> not (Check.contains axioms "SubClassOf(:A xsd:integer)")) !cases in
  List.iter
    (fun (name, axioms) ->
      let doc = header ^ "Ontology(<http://ex.org/o>\n" ^ axioms ^ "\n)\n" in
      match Rdf_ofn.document (Rdf_src.of_string doc) with
      | o -> if not (identity ("axioms: to_triples then of_triples is the identity: " ^ name) o) then incr failed
      | exception Rdf.Error { msg; _ } -> check ("axioms: " ^ name ^ ": " ^ msg) false)
    (List.rev cases);
  check (Printf.sprintf "axioms: to_triples then of_triples is the identity on the %d rows" (List.length cases)) (!failed = 0);
  List.iter
    (fun (name, doc) -> ignore (identity ("axioms: to_triples then of_triples is the identity: " ^ name) (Rdf_ofn.document (Rdf_src.of_string doc))))
    [ "the header", header ^ "Ontology(<http://ex.org/o> <http://ex.org/o/2> Import(<http://ex.org/i>) Annotation(Annotation(:by :x) rdfs:label \"O\") SubClassOf(:A :B))";
      "no header IRI", "Ontology(Import(<http://ex.org/i>))";
      "an annotated annotation assertion", header ^ "Ontology(Declaration(AnnotationProperty(:by)) AnnotationAssertion(Annotation(:by :x) rdfs:label :a \"A\"))";
      "one triple, two annotated axioms", header ^ "Ontology(SubClassOf(Annotation(rdfs:comment \"1\") :A :B) SubClassOf(Annotation(rdfs:comment \"2\") :A :B))";
      "more of Table 16's rows",
      header
      ^ "Ontology(Declaration(DataProperty(:d)) Declaration(Datatype(:t)) SubClassOf(:A ObjectHasSelf(:p)) DatatypeDefinition(:t DatatypeRestriction(xsd:integer xsd:minInclusive \"1\"^^xsd:integer)) DataPropertyRange(:d :t) HasKey(:A (ObjectInverseOf(:p)) (:d)) InverseObjectProperties(:p ObjectInverseOf(:q)) DisjointObjectProperties(:p :q :r) NegativeDataPropertyAssertion(:d :a \"x\"))" ]

(* ---- random axioms ---- *)

(* [count] axioms of every kind, drawn from small pools so that they share names, nested 2 deep *)
let random_axioms seed count =
  let st = Random.State.make [| seed |] in
  let int n = Random.State.int st n in
  let pick l = List.nth l (int (List.length l)) in
  let ex s = "http://ex.org/" ^ s in
  let cls () = ex ("C" ^ string_of_int (int 6)) and opn () = ex ("op" ^ string_of_int (int 4)) and dpn () = ex ("dp" ^ string_of_int (int 4)) in
  let apn () = ex ("ap" ^ string_of_int (int 3)) and named () = ex ("i" ^ string_of_int (int 5)) in
  let ind () = if int 5 = 0 then O.Anonymous ("a" ^ string_of_int (int 3)) else O.Named (named ()) in
  let lit () =
    pick
      [ { O.lex = "x"; dt = T.xsd_string; lang = "" }; { lex = "say \"hi\" \\ there\nnext"; dt = T.xsd_string; lang = "" };
        { lex = "\xc3\x89cran"; dt = T.lang_string; lang = "fr" }; { lex = string_of_int (int 100); dt = T.xsd_integer; lang = "" };
        { lex = "2024-01-01"; dt = T.xsd ^ "date"; lang = "" } ]
  in
  let dtn () = pick [ T.xsd_integer; T.xsd_string; ex "dt0"; T.rdfs ^ "Literal" ] in
  let ope () = if int 4 = 0 then O.Inverse (opn ()) else O.Prop (opn ()) in
  let some k f = List.init k (fun _ -> f ()) in
  let rec dr d =
    if d = 0 then O.Datatype (dtn ())
    else
      match int 6 with
      | 0 -> O.DataIntersectionOf (some (2 + int 2) (fun () -> dr (d - 1)))
      | 1 -> DataUnionOf (some (2 + int 2) (fun () -> dr (d - 1)))
      | 2 -> DataComplementOf (dr (d - 1))
      | 3 -> DataOneOf (some (1 + int 3) lit)
      | 4 -> DatatypeRestriction (T.xsd_integer, some (1 + int 2) (fun () -> pick [ T.xsd ^ "minInclusive"; T.xsd ^ "maxExclusive" ], { O.lex = string_of_int (int 50); dt = T.xsd_integer; lang = "" }))
      | _ -> Datatype (dtn ())
  in
  let maybe f = if int 2 = 0 then None else Some (f ()) in
  let rec ce d =
    if d = 0 then O.Class (cls ())
    else
      let sub () = ce (d - 1) in
      match int 19 with
      | 0 -> O.ObjectIntersectionOf (some (2 + int 2) sub)
      | 1 -> ObjectUnionOf (some (2 + int 2) sub)
      | 2 -> ObjectComplementOf (sub ())
      | 3 -> ObjectOneOf (some (1 + int 3) ind)
      | 4 -> ObjectSomeValuesFrom (ope (), sub ())
      | 5 -> ObjectAllValuesFrom (ope (), sub ())
      | 6 -> ObjectHasValue (ope (), ind ())
      | 7 -> ObjectHasSelf (ope ())
      | 8 -> ObjectMinCardinality (int 4, ope (), maybe sub)
      | 9 -> ObjectMaxCardinality (int 4, ope (), maybe sub)
      | 10 -> ObjectExactCardinality (int 4, ope (), maybe sub)
      | 11 -> DataSomeValuesFrom ((if int 3 = 0 then [ dpn (); dpn () ] else [ dpn () ]), dr (d - 1))
      | 12 -> DataAllValuesFrom ([ dpn () ], dr (d - 1))
      | 13 -> DataHasValue (dpn (), lit ())
      | 14 -> DataMinCardinality (int 4, dpn (), maybe (fun () -> dr (d - 1)))
      | 15 -> DataMaxCardinality (int 4, dpn (), maybe (fun () -> dr (d - 1)))
      | 16 -> DataExactCardinality (int 4, dpn (), maybe (fun () -> dr (d - 1)))
      | _ -> Class (cls ())
  in
  let value () = match int 3 with 0 -> O.Iri_value (named ()) | 1 -> Anonymous_value ("a" ^ string_of_int (int 3)) | _ -> Literal_value (lit ()) in
  (* annotations, one value of a property once: a triple stands for one *)
  let rec anns d =
    if int 3 > 0 then []
    else
      let l = some (1 + int 2) (fun () -> { O.property = apn (); value = value (); nested = (if d > 0 then anns (d - 1) else []) }) in
      let seen = Hashtbl.create 4 in
      List.filter (fun (a : O.annotation) -> if Hashtbl.mem seen (a.property, a.value) then false else (Hashtbl.add seen (a.property, a.value) (); true)) l
  in
  let n2 f = some (2 + int 2) f in
  let axiom () =
    let kind : O.axiom_kind =
      match int 37 with
      | 0 ->
        Declaration
          (pick
             [ O.Class_entity (cls ()); Datatype_entity (ex "dt0"); Object_property_entity (opn ()); Data_property_entity (dpn ());
               Annotation_property_entity (apn ()); Named_individual_entity (named ()) ])
      | 1 -> SubClassOf (ce 2, ce 2)
      | 2 -> EquivalentClasses (n2 (fun () -> ce 2))
      | 3 -> DisjointClasses (n2 (fun () -> ce 2))
      | 4 -> DisjointUnion (cls (), n2 (fun () -> ce 1))
      | 5 -> SubObjectPropertyOf (Sub (ope ()), ope ())
      | 6 -> SubObjectPropertyOf (Chain (n2 ope), ope ())
      | 7 -> EquivalentObjectProperties (n2 ope)
      | 8 -> DisjointObjectProperties (n2 ope)
      | 9 -> InverseObjectProperties (Prop (opn ()), ope ())
      | 10 -> ObjectPropertyDomain (ope (), ce 2)
      | 11 -> ObjectPropertyRange (ope (), ce 2)
      | 12 -> FunctionalObjectProperty (ope ())
      | 13 -> InverseFunctionalObjectProperty (ope ())
      | 14 -> ReflexiveObjectProperty (ope ())
      | 15 -> IrreflexiveObjectProperty (ope ())
      | 16 -> SymmetricObjectProperty (ope ())
      | 17 -> AsymmetricObjectProperty (ope ())
      | 18 -> TransitiveObjectProperty (ope ())
      | 19 -> SubDataPropertyOf (dpn (), dpn ())
      | 20 -> EquivalentDataProperties (n2 dpn)
      | 21 -> DisjointDataProperties (n2 dpn)
      | 22 -> DataPropertyDomain (dpn (), ce 2)
      | 23 -> DataPropertyRange (dpn (), dr 2)
      | 24 -> FunctionalDataProperty (dpn ())
      | 25 -> DatatypeDefinition (ex "dt1", dr 2)
      | 26 -> HasKey (ce 1, some (int 3) ope, some (1 + int 2) dpn)
      | 27 -> SameIndividual (n2 ind)
      | 28 -> DifferentIndividuals (n2 ind)
      | 29 -> ClassAssertion (ce 2, ind ())
      | 30 -> ObjectPropertyAssertion (ope (), ind (), ind ())
      | 31 -> NegativeObjectPropertyAssertion (ope (), ind (), ind ())
      | 32 -> DataPropertyAssertion (dpn (), ind (), lit ())
      | 33 -> NegativeDataPropertyAssertion (dpn (), ind (), lit ())
      | 34 -> AnnotationAssertion (apn (), (if int 4 = 0 then Anonymous "a1" else Named (named ())), value ())
      | 35 -> SubAnnotationPropertyOf (apn (), apn ())
      | _ -> if int 2 = 0 then AnnotationPropertyDomain (apn (), cls ()) else AnnotationPropertyRange (apn (), cls ())
    in
    { O.annotations = anns 1; kind }
  in
  List.init count (fun _ -> axiom ())

(* the axioms as the mapping gives them back, one axiom a main triple (the first kept), all declared *)
let random_set seed count =
  let seen = Hashtbl.create 1024 in
  List.concat_map canon (random_axioms seed count)
  |> List.filter (fun (a : O.axiom) -> if Hashtbl.mem seen a.kind then false else (Hashtbl.add seen a.kind (); true))
  |> declare_all

let ontology axioms = { O.iri = Some "http://ex.org/o"; version = None; imports = []; annotations = []; axioms }

let () =
  print_endline "- axioms: 2,000 random axioms";
  let axs = random_set 21 2000 in
  let alone = ref 0 in
  List.iter (fun ax -> if identity "axioms: one random axiom" (ontology (declare_all [ ax ])) then incr alone) (random_axioms 7 2000);
  check (Printf.sprintf "axioms: to_triples then of_triples is the identity on 2,000 random axioms, each alone (%d)" !alone) (!alone = 2000);
  check (Printf.sprintf "axioms: to_triples then of_triples is the identity on 2,000 random axioms in one document (%d kept)" (List.length axs))
    (identity "axioms: the random document" (ontology axs));
  (* each axiom with the triples the mapping wrote for it *)
  let qs, per = doc_triples (ontology axs) in
  let r = O.read_triples (List.to_seq qs) in
  let traced = Hashtbl.create 4096 in
  List.iter (fun ((a : O.axiom), tr) -> List.iter (fun c -> Hashtbl.replace traced c (List.sort_uniq compare tr)) (canon a)) r.sources;
  let wrong =
    List.filter (fun (ax, tr) -> match canon ax with [ c ] -> Hashtbl.find_opt traced c <> Some (List.sort_uniq compare tr) | _ -> true) per
  in
  List.iteri
    (fun k ((ax : O.axiom), tr) ->
      if k < 3 then begin
        show_axioms "traced wrong" [ ax ];
        print_endline "    wrote:"; List.iter (fun l -> print_string ("      " ^ l)) (nt tr);
        print_endline "    read:"; List.iter (fun l -> print_string ("      " ^ l)) (nt (Option.value (Hashtbl.find_opt traced (List.hd (canon ax))) ~default:[]))
      end)
    wrong;
  check (Printf.sprintf "axioms: each axiom's triples are exactly those to_triples wrote (%d axioms)" (List.length per)) (wrong = [])

(* ---- the way back: what a graph does not say ---- *)
let () =
  print_endline "- axioms: undeclared names typed by their use, declared";
  let read ttl = O.read_triples (List.to_seq (quads Rdf.Turtle (ttl_header ^ ttl))) in
  let kinds ttl = List.map (fun ((a : O.axiom), tr) -> O.print_axiom [ "", "http://ex.org/" ] a, List.length tr) (read ttl).sources in
  let has ttl l = let k = kinds ttl in let ok = List.for_all (fun x -> List.mem x k) l in if not ok then List.iter (fun (a, n) -> Printf.printf "    %s (%d)\n" a n) k; ok in
  check "axioms: an IRI object: an object property; a literal: a data property; both: an annotation property"
    (has ":a :knows :b ; :age 30 ; :note \"x\", :c ."
       [ "Declaration(ObjectProperty(:knows))", 0; "ObjectPropertyAssertion(:knows :a :b)", 1; "Declaration(DataProperty(:age))", 0;
         "DataPropertyAssertion(:age :a \"30\"^^<http://www.w3.org/2001/XMLSchema#integer>)", 1; "Declaration(AnnotationProperty(:note))", 0;
         "AnnotationAssertion(:note :a \"x\")", 1; "AnnotationAssertion(:note :a :c)", 1 ]);
  check "axioms: rdf:type's object a class, rdfs:label an annotation, never declared"
    (has ":a a :Computer ; rdfs:label \"A\" ." [ "Declaration(Class(:Computer))", 0; "ClassAssertion(:Computer :a)", 1; "AnnotationAssertion(<http://www.w3.org/2000/01/rdf-schema#label> :a \"A\")", 1 ]
    && not (List.mem_assoc "Declaration(AnnotationProperty(<http://www.w3.org/2000/01/rdf-schema#label>))" (kinds ":a rdfs:label \"A\" .")));
  check "axioms: a restriction's property by its filler, the filler a class"
    (has ":A rdfs:subClassOf [ a owl:Restriction ; owl:onProperty :p ; owl:someValuesFrom :B ] ."
       [ "Declaration(ObjectProperty(:p))", 0; "Declaration(Class(:B))", 0; "SubClassOf(:A ObjectSomeValuesFrom(:p :B))", 4 ]);
  check "axioms: a range by a datatype: a data property"
    (has ":d rdfs:range xsd:integer ." [ "Declaration(DataProperty(:d))", 0; "DataPropertyRange(:d <http://www.w3.org/2001/XMLSchema#integer>)", 1 ]);
  check "axioms: a predicate on an owl:Axiom node: an annotation property"
    (has ":A rdfs:subClassOf :B . [ a owl:Axiom ; owl:annotatedSource :A ; owl:annotatedProperty rdfs:subClassOf ; owl:annotatedTarget :B ; :by :x ] ."
       [ "Declaration(AnnotationProperty(:by))", 0; "SubClassOf(Annotation(:by :x) :A :B)", 6 ]);
  check "axioms: OWL 1's rdfs:Class beside owl:Class read and dropped (Table 5)" (has ":A a owl:Class, rdfs:Class ." [ "Declaration(Class(:A))", 1 ] && (read ":A a owl:Class, rdfs:Class .").unread = []);
  check "axioms: Table 18: owl:unionOf on a named class"
    (has ":A a owl:Class ; owl:unionOf ( :B :C ) ." [ "EquivalentClasses(:A ObjectUnionOf(:B :C))", 5 ]);
  let left ttl = List.length (read ttl).unread in
  check "axioms: a broken list makes no axiom" (left ":A owl:disjointUnionOf _:l . _:l rdf:first :B ; rdf:rest :C ." = 3);
  check "axioms: a list sharing its tail makes no axiom"
    (left ":A owl:disjointUnionOf _:l . :D owl:disjointUnionOf _:m . _:l rdf:first :B ; rdf:rest _:t . _:m rdf:first :C ; rdf:rest _:t . _:t rdf:first :E ; rdf:rest rdf:nil ." = 8);
  check "axioms: a reserved word misused makes no axiom" (left ":a rdf:type rdf:Property . :a owl:foo :b ." = 2);
  check "axioms: a restriction no axiom uses is no axiom" (left "[ a owl:Restriction ; owl:onProperty :p ; owl:someValuesFrom :B ] ." = 3);
  check "axioms: a named graph's quads are left" (List.length (O.read_triples (List.to_seq (quads Rdf.Trig "GRAPH <http://g> { <http://a> <http://p> <http://b> }"))).unread = 1);
  check "axioms: two owl:Ontology nodes, the one asked for is the header"
    (let r = O.read_triples ~ontology:"http://ex.org/o2" (List.to_seq (quads Rdf.Turtle (ttl_header ^ ":o1 a owl:Ontology . :o2 a owl:Ontology ; owl:imports :i ."))) in
     r.document.iri = Some "http://ex.org/o2" && r.document.imports = [ "http://ex.org/i" ] && r.unread = [])

(* ---- the functional syntax, written ---- *)
let () =
  print_endline "- ofn: the functional syntax written";
  let px = [ "", "http://ex.org/"; "owl", T.owl; "xsd", T.xsd; "rdfs", T.rdfs ] in
  let printed doc = List.map (O.print_axiom px) (Rdf_ofn.document (Rdf_src.of_string (header ^ "Ontology(" ^ doc ^ ")"))).axioms in
  let same doc = let p = printed doc in let ok = p = [ doc ] in if not ok then List.iter print_endline p; check ("ofn: print_axiom " ^ doc) ok in
  List.iter same
    [ "SubClassOf(Annotation(Annotation(:by :x) rdfs:comment \"c\") :A ObjectSomeValuesFrom(ObjectInverseOf(:p) owl:Thing))";
      "HasKey(:A (:p ObjectInverseOf(:q)) ())";
      "SubObjectPropertyOf(ObjectPropertyChain(:p :q) :r)";
      "DataPropertyAssertion(:d :a \"say \\\"hi\\\" \\\\ ok\"@fr)";
      "DataPropertyRange(:d DatatypeRestriction(xsd:integer xsd:minInclusive \"1\"^^xsd:integer))";
      "ObjectPropertyAssertion(:p _:x <http://other.org/b>)";
      "ClassAssertion(ObjectMaxCardinality(2 :p ObjectOneOf(:a _:b)) :c)";
      "DataPropertyAssertion(:d :a \"2\"^^<http://other.org/t>)" ];
  check "ofn: a local name with '#' or a space in full" (printed "ClassAssertion(<http://ex.org/a#b> <http://ex.org/c%20d>)" = [ "ClassAssertion(<http://ex.org/a#b> <http://ex.org/c%20d>)" ]);
  check "ofn: a node ID not a name: its other bytes in hexadecimal"
    (O.print_axiom px { annotations = []; kind = ClassAssertion (Class "http://ex.org/A", Anonymous "#1_b") } = "ClassAssertion(:A _:_231_5Fb)");
  check "ofn: an IRI with a space is Unprintable"
    (match O.print_axiom px { annotations = []; kind = Declaration (Class_entity "http://ex.org/a b") } with _ -> false | exception O.Unprintable _ -> true);
  (* the writer: quads in, a document out, read again *)
  let write ?header qs =
    let b = Buffer.create 4096 in
    let w = Rdf_out.writer ?header Rdf.Functional (Buffer.add_string b) in
    List.iter w.quad qs;
    w.finish ();
    Buffer.contents b
  in
  let doc = header ^ "Ontology(<http://ex.org/o> <http://ex.org/o/2> Import(<http://ex.org/i>) Annotation(rdfs:label \"O\")\nSubClassOf(:B :A) Declaration(Class(:A)) ObjectPropertyAssertion(:p :a :b))" in
  let text = write (quads Rdf.Functional doc) in
  let lines = String.split_on_char '\n' text in
  check "ofn: the writer: prefixes, the header, the declarations first, the axioms sorted"
    (let ok =
       lines
       = [ "Prefix(:=<http://ex.org/>)"; "Prefix(owl:=<http://www.w3.org/2002/07/owl#>)"; "Prefix(rdf:=<http://www.w3.org/1999/02/22-rdf-syntax-ns#>)";
           "Prefix(xsd:=<http://www.w3.org/2001/XMLSchema#>)"; "Prefix(rdfs:=<http://www.w3.org/2000/01/rdf-schema#>)"; ""; ""; "Ontology(<http://ex.org/o>";
           "<http://ex.org/o/2>"; "Import(<http://ex.org/i>)"; "Annotation(rdfs:label \"O\")"; ""; "Declaration(Class(:A))"; "Declaration(Class(:B))";
           "Declaration(ObjectProperty(:p))"; "ObjectPropertyAssertion(:p :a :b)"; "SubClassOf(:B :A)"; ")"; "" ]
     in
     if not ok then print_string text;
     ok);
  check "ofn: the writer's text reads to the same triples, declarations added"
    (Rdf_iso.iso (quads Rdf.Functional text)
       (quads Rdf.Functional (header ^ "Ontology(<http://ex.org/o> <http://ex.org/o/2> Import(<http://ex.org/i>) Annotation(rdfs:label \"O\") SubClassOf(:B :A) Declaration(Class(:A)) Declaration(Class(:B)) Declaration(ObjectProperty(:p)) ObjectPropertyAssertion(:p :a :b))")));
  let axs = random_set 5 500 in
  let qs, _ = doc_triples (ontology axs) in
  let back = Rdf_ofn.document (Rdf_src.of_string (write qs)) in
  check "ofn: 500 random axioms written and read again: the same axioms" (canon_set back.axioms = canon_set axs);
  let refused qs part = match write qs with _ -> false | exception Rdf_out.Unwritable m -> let ok = Check.contains m part in if not ok then print_endline m; ok in
  check "ofn: triples that make no axiom: Unwritable, their count, the first, Turtle"
    (refused (quads Rdf.Turtle (ttl_header ^ ":a rdf:type rdf:Property . :a owl:foo :b .")) "2 triples make no OWL axiom, the first: <http://ex.org/a> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/1999/02/22-rdf-syntax-ns#Property> .; Turtle keeps them");
  check "ofn: a named graph: Unwritable" (refused (quads Rdf.Trig "GRAPH <http://g> { <http://a> <http://p> <http://b> }") "no named graph");
  check "ofn: an IRI the syntax cannot hold: Unwritable" (refused [ { T.s = T.Iri "http://ex.org/a b"; p = T.rdf_type; o = T.Iri (T.owl ^ "Class"); g = None } ] "cannot write");
  check "ofn: no owl:Ontology: the header given, else Ontology( alone"
    (let qs = quads Rdf.Turtle (ttl_header ^ ":A rdfs:subClassOf :B .") in
     let h = { O.iri = Some "http://ex.org/o"; version = Some "http://ex.org/o/3"; imports = [ "http://ex.org/i" ]; annotations = []; axioms = [] } in
     Check.contains (write ~header:h qs) "Ontology(<http://ex.org/o>\n<http://ex.org/o/3>\nImport(<http://ex.org/i>)\n" && Check.contains (write qs) "Ontology(\n")

(* ---- a database's axioms, and its functional dump ---- *)
let () =
  print_endline "- axioms: a database's axioms and its functional dump";
  let doc = header ^ "Ontology(<http://ex.org/o> <http://ex.org/o/2>\nDeclaration(Class(:A))\nSubClassOf(:A ObjectSomeValuesFrom(:p :B))\nAnnotationAssertion(rdfs:label :A \"\xc3\x89cran\"@fr)\nClassAssertion(:A :a)\n)\n" in
  let db = fork empty in
  let vo = match setup db with Ok v -> v | Error e -> failwith (message e) in
  (* loaded whole, as the server and Cesia load: the load keeps its record, the document's header *)
  (match Rdf_load.load_document_via (Rdf_map.backend db) vo (Rdf_load.default Rdf.Functional) ~digest:"0123456789abcdef" ~size:(String.length doc) (Rdf_src.of_string doc) with
   | Ok _ -> ()
   | Error (e, _) -> check ("load: " ^ Rdf_load.error_message e) false);
  let v = view db in
  let got = axioms v vo in
  let printed = List.map (fun ((a : O.axiom), tr) -> O.print_axiom [ "", "http://ex.org/" ] a, List.length tr) got in
  let want =
    [ "Declaration(Class(:A))", 1; "SubClassOf(:A ObjectSomeValuesFrom(:p :B))", 4; "AnnotationAssertion(<http://www.w3.org/2000/01/rdf-schema#label> :A \"\xc3\x89cran\"@fr)", 1;
      "ClassAssertion(:A :a)", 1; "Declaration(Class(:B))", 0; "Declaration(ObjectProperty(:p))", 0 ]
  in
  let ok = List.sort compare printed = List.sort compare want in
  if not ok then List.iter (fun (a, n) -> Printf.printf "    %s (%d)\n" a n) printed;
  check "axioms: a database's axioms, each with its triples (a declaration made from use with none)" ok;
  let dump ?things () =
    let b = Buffer.create 1024 in
    ignore (Rdf_dump.dump ?things v vo (Rdf_out.writer ?header:(Rdf_load.document_header v vo) Rdf.Functional (Buffer.add_string b)));
    Buffer.contents b
  in
  let text = dump () in
  check "ofn: a database dumped in the functional syntax reads to its axioms"
    (canon_set (Rdf_ofn.document (Rdf_src.of_string text)).axioms = canon_set (Rdf_ofn.document (Rdf_src.of_string doc)).axioms);
  let a = Option.get (thing v vo "http://ex.org/a") in
  check "ofn: a dump of some things has the loaded document's header"
    (let t = dump ~things:[ a ] () in
     let ok = Check.contains t "Ontology(<http://ex.org/o>\n<http://ex.org/o/2>\n" && Check.contains t "ClassAssertion(:A :a)" in
     if not ok then print_string t;
     ok)


(* ---- OWL/XML written ---- *)

(* a document written in OWL/XML and read again: the same header, the same axioms, nothing lost or changed *)
let owx_round name (o : O.ontology) =
  match Rdf_owx.document (Rdf_src.of_string (owx_text o)) with
  | back ->
    let ok = same_owx o back in
    check name ok;
    if not ok then begin
      show_axioms "given" (List.filter (fun a -> not (List.mem a back.axioms)) o.axioms);
      show_axioms "read back" (List.filter (fun a -> not (List.mem a o.axioms)) back.axioms)
    end;
    ok
  | exception Rdf.Error { line; col; msg } -> check (Printf.sprintf "%s: %d:%d %s" name line col msg) false; print_string (owx_text o); false
  | exception O.Unprintable m -> check (name ^ ": " ^ m) false; false

let () =
  print_endline "- owx-out: OWL/XML written and read again";
  let rows = List.filter (fun (_, axioms) -> not (Check.contains axioms "SubClassOf(:A xsd:integer)")) (List.rev !cases) in
  let ok = ref 0 in
  List.iter
    (fun (name, axioms) ->
      let o = Rdf_ofn.document (Rdf_src.of_string (header ^ "Ontology(<http://ex.org/o>\n" ^ axioms ^ "\n)\n")) in
      if owx_round ("owx-out: read, write, read gives the same axioms: " ^ name) o then incr ok)
    rows;
  check (Printf.sprintf "owx-out: read, write, read gives the same axioms on the %d rows" (List.length rows)) (!ok = List.length rows);
  ignore
    (owx_round "owx-out: the header"
       (Rdf_ofn.document
          (Rdf_src.of_string (header ^ "Ontology(<http://ex.org/o> <http://ex.org/o/2> Import(<http://ex.org/i>) Annotation(Annotation(:by :x) rdfs:label \"O\") SubClassOf(:A :B))"))));
  ignore (owx_round "owx-out: no header IRI" (Rdf_ofn.document (Rdf_src.of_string "Ontology(Import(<http://ex.org/i>))")));
  let alone = ref 0 in
  List.iter (fun ax -> if owx_round "owx-out: one random axiom" (ontology [ ax ]) then incr alone) (random_axioms 9 2000);
  check (Printf.sprintf "owx-out: read, write, read gives the same axioms on 2,000 random axioms, each alone (%d)" !alone) (!alone = 2000);
  check "owx-out: read, write, read gives the same axioms on 2,000 random axioms in one document" (owx_round "owx-out: the random document" (ontology (random_axioms 11 2000)))

let () =
  print_endline "- owx-out: what the text holds";
  let doc =
    "Prefix(:=<http://ex.org/>)\nOntology(<http://ex.org/o>\nAnnotationAssertion(rdfs:label <http://ex.org/écran> \"Écran 27\\\" & <b>\"@fr)\nDeclaration(Class(<http://ex.org/écran>))\nDataPropertyAssertion(:d :a \"one\r\ntwo\tthree\")\nClassAssertion(:A _:x1)\n)"
  in
  let o = Rdf_ofn.document (Rdf_src.of_string doc) in
  let text = owx_text o in
  let has s = let ok = Check.contains text s in if not ok then (print_endline ("  wanted: " ^ s); print_string text); ok in
  check "owx-out: accents in labels and IRIs, byte-exact"
    (has "<Class IRI=\"http://ex.org/écran\"/>" && has "<Literal xml:lang=\"fr\">Écran 27&quot; &amp; &lt;b&gt;</Literal>" && owx_round "owx-out: accents read back" o);
  check "owx-out: a carriage return as a character reference, a tab and a line feed as they are" (has "<Literal>one&#13;\ntwo\tthree</Literal>");
  check "owx-out: a node ID as an NCName, two stay two"
    (has "nodeID=\"x1\""
    && Check.contains (owx_text (Rdf_ofn.document (Rdf_src.of_string (header ^ "Ontology(ClassAssertion(:A _:1-b) ClassAssertion(:A _:_31_2Db))")))) "nodeID=\"_31_2Db\"/>\n    </ClassAssertion>\n    <ClassAssertion>\n        <Class abbreviatedIRI=\":A\"/>\n        <AnonymousIndividual nodeID=\"_5F31_5F2Db\"");
  check "owx-out: the root, the prefixes, an entity abbreviated when a prefix fits"
    (has "<?xml version=\"1.0\"?>\n<Ontology xmlns=\"http://www.w3.org/2002/07/owl#\" xml:base=\"http://ex.org/o\" ontologyIRI=\"http://ex.org/o\">\n    <Prefix name=\"\" IRI=\"http://ex.org/\"/>\n"
    && has "    <Declaration>\n        <Class IRI=\"http://ex.org/écran\"/>\n    </Declaration>\n" && has "<Class abbreviatedIRI=\":A\"/>"
    && has "<AnnotationProperty abbreviatedIRI=\"rdfs:label\"/>");
  check "owx-out: the declarations first"
    (match Rdf_util.find_sub text "<Declaration>", Rdf_util.find_sub text "<AnnotationAssertion>" with Some a, Some b -> a < b | _ -> false);
  (* the writer of a dump: quads in, OWL/XML out, its triples the same, a declaration added for each name used undeclared *)
  let write ?header qs =
    let b = Buffer.create 4096 in
    let w = Rdf_out.writer ?header Rdf.Owlxml (Buffer.add_string b) in
    List.iter w.quad qs;
    w.finish ();
    Buffer.contents b
  in
  let fss = header ^ "Ontology(<http://ex.org/o> SubClassOf(:B ObjectSomeValuesFrom(:p :A)) Declaration(Class(:A)))" in
  check "owx-out: a dump's triples written in OWL/XML read to the same triples, declarations added"
    (Rdf_iso.iso (quads Rdf.Owlxml (write (quads Rdf.Functional fss)))
       (quads Rdf.Functional (header ^ "Ontology(<http://ex.org/o> SubClassOf(:B ObjectSomeValuesFrom(:p :A)) Declaration(Class(:A)) Declaration(Class(:B)) Declaration(ObjectProperty(:p)))")));
  let refused qs part = match write qs with _ -> false | exception Rdf_out.Unwritable m -> let ok = Check.contains m part in if not ok then print_endline m; ok in
  let lit s = [ { T.s = T.Iri "http://ex.org/a"; p = "http://ex.org/d"; o = T.Literal { lex = s; dt = T.xsd_string; lang = "" }; g = None } ] in
  check "owx-out: a control character in a literal is Unwritable with its position"
    (refused (lit "ab\001c") "a literal of <http://ex.org/a>: XML 1.0 cannot hold its character 3, U+0001"
    && refused (lit "\xc3\xa9t\xc3\xa9 \xef\xbf\xbe") "its character 5, U+FFFE");
  check "owx-out: triples that make no axiom: Unwritable, as the functional syntax"
    (refused (quads Rdf.Turtle (ttl_header ^ ":a rdf:type rdf:Property .")) "1 triple makes no OWL axiom, the first: <http://ex.org/a> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/1999/02/22-rdf-syntax-ns#Property> .; Turtle keeps them");
  check "owx-out: a named graph: Unwritable" (refused (quads Rdf.Trig "GRAPH <http://g> { <http://a> <http://p> <http://b> }") "OWL/XML holds no named graph");
  check "owx-out: an IRI that would not read back the same: Unwritable"
    (refused [ { T.s = T.Iri "http://other.org/a/../b"; p = T.rdf_type; o = T.Iri (T.owl ^ "Class"); g = None } ] "<http://other.org/a/../b> cannot be written in OWL/XML"
    && refused [ { T.s = T.Iri "a"; p = T.rdf_type; o = T.Iri (T.owl ^ "Class"); g = None } ] "<a> cannot be written in OWL/XML");
  check "owx-out: no owl:Ontology: the header given"
    (let h = { O.iri = Some "http://ex.org/o"; version = Some "http://ex.org/o/3"; imports = [ "http://ex.org/i" ]; annotations = []; axioms = [] } in
     let t = write ~header:h (quads Rdf.Turtle (ttl_header ^ ":A rdfs:subClassOf :B .")) in
     Check.contains t "ontologyIRI=\"http://ex.org/o\" versionIRI=\"http://ex.org/o/3\">" && Check.contains t "<Import>http://ex.org/i</Import>")

(* ---- errors ---- *)
let () =
  print_endline "- ofn: syntax errors give line and column";
  let bad name doc line col part =
    match quads Rdf.Functional doc with
    | _ -> check (Printf.sprintf "ofn: %s: refused" name) false
    | exception Rdf.Error e ->
      let ok = e.line = line && e.col = col && Check.contains e.msg part in
      check (Printf.sprintf "ofn: %s: line %d, column %d, %S (got %d:%d %S)" name line col part e.line e.col e.msg) ok
  in
  bad "a prefix not declared" "Ontology(\n  SubClassOf(ex:A :B))" 2 14 "prefix ex: is not declared";
  bad "an axiom not closed" "Prefix(:=<http://e/>)\nOntology(\nSubClassOf(:A :B\n" 4 1 "')' closing SubClassOf";
  bad "no such axiom" "Prefix(:=<http://e/>)\nOntology(\n  SubClassOff(:A :B))" 3 3 "no axiom is named SubClassOff";
  bad "a string's escape" "Prefix(:=<http://e/>)\nOntology(\nAnnotationAssertion(rdfs:label :a \"x\\n\"))" 3 38 "escapes";
  bad "10abc: a number runs into a name" "Prefix(:=<http://e/>)\nOntology(SubClassOf(:A ObjectMinCardinality(10abc :p)))" 2 45 "a nonnegative integer";
  bad "a language tag after a space" "Prefix(:=<http://e/>)\nOntology(\nAnnotationAssertion(rdfs:label :a \"x\"@ en))" 3 39 "language tag";
  check "ofn: a prefix declared again takes its new IRI, owl: too"
    (Rdf_iso.iso
       (quads Rdf.Functional "Prefix(owl:=<http://e/>)\nPrefix(:=<http://a/>)\nPrefix(:=<http://b/>)\nOntology(SubClassOf(:A owl:B))")
       (quads Rdf.Turtle "[] a <http://www.w3.org/2002/07/owl#Ontology> . <http://b/A> <http://www.w3.org/2000/01/rdf-schema#subClassOf> <http://e/B> ."));
  bad "one operand to an intersection" "Prefix(:=<http://e/>)\nOntology(SubClassOf(:A ObjectIntersectionOf(:B)))" 2 47 "at least 2";
  bad "something after Ontology( )" "Ontology()\nOntology()" 2 1 "nothing may follow";
  check "ofn: names" (Rdf.syntax_of_name "ofn" = Some Rdf.Functional && Rdf.syntax_of_name "functional" = Some Rdf.Functional && Rdf.syntax_of_file "x.ofn" = Some Rdf.Functional);
  Printf.printf "owl syntax: %d checks, %d failures\n%!" !checks !failures;
  exit (if !failures = 0 then 0 else 1)
