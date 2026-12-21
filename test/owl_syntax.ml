(* OWL 2's own syntaxes read as triples: each row of the W3C mapping (OWL 2 Mapping to RDF Graphs, Second Edition,
   Table 1, the annotations of Table 2 and the annotated axioms of 2.3), a document in the functional syntax against
   the triples the table gives, written in Turtle (the two graphs isomorphic); accents in labels and IRIs byte-exact
   through a database; syntax errors with their line and column. *)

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
