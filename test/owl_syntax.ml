(* OWL 2's own syntaxes read as triples: each row of the W3C mapping (OWL 2 Mapping to RDF Graphs, Second Edition,
   Table 1, the annotations of Table 2 and the annotated axioms of 2.3), a document in the functional syntax against
   the triples the table gives, written in Turtle (the two graphs isomorphic); each element of the OWL/XML schema
   against the same axioms in the functional syntax; a .owl file in each of Protégé's three formats read by its head;
   accents in labels and IRIs byte-exact through a database; errors with their line and column. *)

open Cepheus
open Cepheus_rdf
module T = Rdf_term

let checks = ref 0
let failures = ref 0
let check name ok = incr checks; if not ok then (incr failures; Printf.printf "FAIL %s\n%!" name)

let quads syntax text = Rdf.parse_string syntax text

let nt l = List.sort compare (List.map (fun (q : T.quad) -> let b = Buffer.create 64 in let w = Rdf_out.writer Rdf.Nquads (Buffer.add_string b) in w.quad q; w.finish (); Buffer.contents b) l)

let header = "Prefix(:=<http://ex.org/>)\n"
let ttl_header = "@prefix : <http://ex.org/> .\n@prefix owl: <http://www.w3.org/2002/07/owl#> .\n@prefix rdf: <http://www.w3.org/1999/02/22-rdf-syntax-ns#> .\n@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .\n@prefix xsd: <http://www.w3.org/2001/XMLSchema#> .\n"

(* a row: the axioms in a document <http://ex.org/o>, against the triples the mapping gives, in Turtle *)
let row name axioms triples =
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
