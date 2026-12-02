# RDF and ontologies

Cepheus reads and writes the files the world publishes its data and ontologies in: **RDF** (the W3C's Resource
Description Framework: a dataset of triples `subject predicate object`, each name an IRI, a web address) in its six
syntaxes, N-Triples, N-Quads, Turtle, TriG, RDF/XML and JSON-LD. A file is loaded into a database as facts, streaming
and resumable; an ontology written in OWL's RDF form (schema.org, FOAF, Dublin Core, SKOS, PROV-O, the Gene Ontology,
LUBM's univ-bench...) is reasoned on by the rules of OWL 2 RL ([rules](rules.md#owl-2-rl-a-library-of-rules)); a
database is written back as RDF, the facts written or the derived ones too. Library `cepheus_rdf` (module
`Cepheus_rdf`), commands `cepheus load` and `cepheus dump`.

An RDF triple is already a fact: `(thing, property, value)` is RDF's `(subject, predicate, object)`
([concepts](concepts.md#facts-the-entityattributevalue-model)). What this page adds is the exact correspondence:
which thing an IRI is, which property a predicate is (a Cepheus property has one type, an RDF predicate takes any
object), which value a literal is, and how OWL's RDF form becomes the vocabulary of the OWL library.

## A tutorial: an ontology, data, a derived fact, an export

From the command line, with no server: `cepheus load` opens a database's directory in its own process (as
`cepheus restore` does; a database a server holds is busy, and `cepheus load DB FILE... --config FILE` loads into it
through the server, as any program writes). Here schema.org's vocabulary, then a JSON-LD document of two books that
names schema.org's context, which `--context` reads from a file (a document's remote context is never fetched unless
allowed):

```json
{
  "@context": "https://schema.org/",
  "@graph": [
    { "@id": "https://example.org/book/1", "@type": "Book", "name": "Notes on the Analytical Engine",
      "author": { "@id": "https://example.org/ada" }, "datePublished": "1843", "numberOfPages": 66 },
    { "@id": "https://example.org/ada", "@type": "Person", "name": "Ada Lovelace", "birthDate": "1815-12-10" },
    { "@id": "https://example.org/book/2", "@type": "Book", "name": "Frankenstein",
      "author": { "@id": "https://example.org/mary" }, "datePublished": "1818" },
    { "@id": "https://example.org/mary", "@type": "Person", "name": "Mary Shelley" }
  ]
}
```

```sh
cepheus load db schemaorg-current-http.ttl --reason        # OWL 2 RL from now on, then schema.org itself
cepheus load db books.jsonld --context https://schema.org/=jsonldcontext.jsonld
cepheus dump db --derived --format ttl > closure.ttl      # with what the rules derived
cepheus dump db --format nq > db.nq                       # what was loaded, exactly
```

```text
cepheus: schemaorg-current-http.ttl: 17,515 triples in 1 group, 3,989 things and 475 properties made, in 2.01 s (8,694 triples/s; the groups' writes 1.19 s)
cepheus: books.jsonld: 14 triples in 1 group, 13 things and 8 properties made, in 2.85 s (4 triples/s; the groups' writes 0.21 s)
```

In `closure.ttl`, Ada as the rules leave her (`schema:` is `http://schema.org/`, `ns54:` `https://example.org/`): a
Person by the document, a `foaf:Person` by schema.org's `owl:equivalentClass`, a Thing by `rdfs:subClassOf`, and her
name under every property schema.org says `schema:name` is under or the same as:

```text
ns54:ada a foaf:Person, schema:Person, schema:Thing ;
  rdfs:label "Ada Lovelace" ;
  schema:name "Ada Lovelace" ;
  schema:birthDate "1815-12-10" ;
  ns18:hasName "Ada Lovelace" ;
  ns11:title "Ada Lovelace" ;
  dcterms:title "Ada Lovelace" .
```

The second load took 2.85 s for 14 triples: its 8 new properties (one a predicate and a kind of object) and their
members are a group of their own, and a write of the ontology is a change of the rules, which unfolds them again over
schema.org's 17,515 triples ([rules](rules.md#changes-of-the-rules-in-the-background)). It is paid by a load that
brings new predicates, once; the 1,281,238 triples of LUBM(10) load in about 5 s ([below](#against-the-giants)).

From OCaml, the same in a fork (an ontology and data as Turtle text), a derived type, its proof, an inverse property,
the properties of one predicate, and the dump with the derived facts:

```ocaml
open Cepheus
module R = Cepheus_rdf

let onto = {|@prefix : <http://example.org/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
:Professor rdfs:subClassOf :Person .
:advisor rdfs:range :Professor ; owl:inverseOf :advises .
:name rdfs:domain :Person .|}

let data = {|@prefix : <http://example.org/> .
:ada :name "Ada Lovelace"@en ; :advisor :babbage .
:babbage :name "Charles Babbage" .|}

let () =
  let db = fork empty in
  let vo = Result.get_ok (R.setup db) in
  Result.get_ok (R.reason db vo);
  let load s = ignore (Result.get_ok (R.load_string db vo (R.options R.Turtle) s)) in
  load onto;
  load data;
  ignore (Result.get_ok (R.map_owl db vo));
  let v = view db in
  let thing iri = Option.get (R.thing v vo ("http://example.org/" ^ iri)) in
  let name t = match R.iri v vo t with R.Iri s -> s | R.Blank b -> "_:" ^ b | R.Literal _ -> "?" in
  let types t = List.filter_map (function Link c -> Some (name c) | _ -> None) (values v t vo.o.type_) in
  Printf.printf "babbage: %s\n" (String.concat ", " (List.sort compare (types (thing "babbage"))));
  (match why v (thing "babbage") vo.o.type_ (Link (thing "Person")) with
   | Some (By b) -> Printf.printf "a Person by %s, from %d facts\n" b.rule (List.length b.from)
   | _ -> ());
  let advises = Option.get (R.property v vo ~pred:"http://example.org/advises" ~suffix:"") in
  Printf.printf "babbage advises %s\n" (String.concat ", " (List.map (function Link t -> name t | _ -> "") (values v (thing "babbage") advises)));
  List.iter (fun (sfx, p) -> Printf.printf "<name>%s is property %s\n" sfx (Option.get (describe v p)).name) (R.properties v vo "http://example.org/name");
  let w = R.writer R.Turtle print_string in
  ignore (R.dump ~derived:true v vo w)
```

```output
babbage: http://example.org/Person, http://example.org/Professor
a Person by owl/prp-dom, from 3 facts
babbage advises http://example.org/ada
<name> @en is property rdf/http://example.org/name @en
<name> ^^http://www.w3.org/2001/XMLSchema#string is property rdf/http://example.org/name ^^http://www.w3.org/2001/XMLSchema#string
@prefix ns1: <http://example.org/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
ns1:advisor rdfs:range ns1:Professor, ns1:Person ;
  owl:inverseOf ns1:advises .
ns1:name rdfs:domain ns1:Person .
ns1:Professor rdfs:subClassOf ns1:Person .
ns1:babbage a ns1:Professor, ns1:Person ;
  ns1:advises ns1:ada ;
  ns1:name "Charles Babbage" .
ns1:ada a ns1:Person ;
  ns1:advisor ns1:babbage ;
  ns1:name "Ada Lovelace"@en .
```

- Babbage is a Professor by the range of `advisor`, and a Person twice over: by `Professor ⊑ Person` and by the domain
  of `name`; `why` gives one proof (`prp-dom`, from the domain, the member's property and the name).
- `advises` was never written: `owl:inverseOf` gives it.
- `name` is two properties: one for texts in English, one for texts with no language. A predicate is one property a
  kind of object (below).
- The dump with `~derived:true` holds the closure; without it, exactly the two documents again.

![A Turtle document on the left, on the right the facts a load makes of it (drawn from a real load): the thing of :ada with its rdf/iri, its owl/Type, its names in two properties (in English, with no language), its age an Int, its advisor a link; below, the mapping's own records: the member of :advisor and the load](images/rdf-mapping.svg)

## The mapping

| RDF | in Cepheus |
|---|---|
| an IRI, subject or object | a thing, with the fact `[t rdf/iri "IRI"]`: the table IRI ↔ thing, kept in the database, the same thing at every load |
| a blank node the document names (`_:b1`) | a thing named `"_:" ^ scope ^ ":" ^ label`, the scope the first 16 hexadecimal digits of the file's digest (BLAKE2b): stable within a load and across loads of the same file |
| an anonymous blank node (`[ ]`, a collection's nodes, a JSON-LD node with no `@id`) | a thing with no name |
| a predicate with IRIs or blank nodes as objects | the property `rdf/P` (a link, many values) |
| a predicate with literals | one property a datatype: `rdf/P ^^D`, `rdf/P ^^D SHAPE`, or `rdf/P @tag` for a language (the tag in lower case) |
| a triple of a named graph G | the same, with ` graph G` after the name |
| `rdf:type`, `rdfs:subClassOf`, `owl:equivalentClass`, ... with links | the OWL library's own properties (`owl/Type`, `owl/SubClassOf`, ...) |
| a predicate's property of the default graph | a **member** thing, its description for OWL: `[m rdf/predicate t_P] [m rdf/kind "suffix"] [m owl/Property p]` |
| a load | a thing `[L rdf/source scope]`, and `[L rdf/loaded N]` for each group: the offset of the file it reached |

A space appears in no IRI, so a property's name parses back into its predicate and its kind. Properties and rules
share the ids 16 to 65,535: a dataset of more predicates times kinds than that is refused when the ids run out, with
a message, before the group that needs the next one is written.

**Literals.** A literal is a value of its datatype exactly, or its text: no literal is lost.

| datatype | value | the property's shape |
|---|---|---|
| `xsd:string` | `Text` | none |
| `rdf:langString` (a text in a language) | `Text` (`"Hello"@en` is `Text "Hello"` in the property `rdf/P @en`) | none (the language is in the name) |
| `xsd:integer`, `int`, `long`, `short`, `byte`, `nonNegativeInteger` and the other integers | `Int` (63 bits, in the type's range) | none |
| `xsd:decimal` | `Money` of 6 digits after the point (from -4.6 x 10^12 to 4.6 x 10^12, to the millionth): `12.50` is `Money 12500000` | none |
| `xsd:double`, `xsd:float` | `Float` (a float rounded to 32 bits) | none |
| `xsd:boolean` | `Bool` | none |
| `xsd:dateTime`, `xsd:date` | `Date`: a dateTime with a zone its instant, a date its day | its zone as written: `Z`, `local` (none), `+02:00` |
| any other (`xsd:time`, `gYear`, `duration`, `anyURI`, `rdf:HTML`, `rdf:JSON`, a datatype of one's own) | `Text`, its lexical form | none |
| a literal its datatype's value cannot hold (an integer past 63 bits, a decimal of 7 digits after its point or past 4.6 x 10^12, a time finer than a millisecond, an ill-typed literal) | `Text`, its lexical form | `lex` |

What changes on the way back is only a lexical form that is not canonical: `"01"^^xsd:integer` comes back as `"1"`,
`"1e10"^^xsd:double` as `"1.0E10"`, `"12.50"^^xsd:decimal` as `"12.5"` and `"+3"` as `"3.0"` (XSD's canonical
decimal: a digit each side of the point), `"true"` stays `"true"` and `"1"^^xsd:boolean` comes back `"true"`: the
same value, as Oxigraph gives them back. Every other literal comes back as it was written (a date keeps its zone); a
language tag comes back in lower case (`"Hi"@EN` as `"Hi"@en`: RDF 1.1 compares tags without case, its value space
holds them in lower case), so that `"Hi"@EN` and `"Hi"@en` are one term.

Why one property a language, and one for the decimals. A thing's text in one language is one lookup, as any value
of a property: one rank, two offsets, the text (a thing's French label of Wikidata, 0.5 µs). All of a predicate's
languages in one property were tried: Wikidata's labels in hundreds of languages make fewer properties that way, and
its first 3 million triples loaded faster, in less memory and disk (6,846 properties instead of 10,634, 32 s instead of 43, 717 MB of memory instead of 989, 409 MB on the disk instead of 676); but a thing holds 57 labels on
average there, and its label in one language read them all, 5 µs instead of 0.5: a read slower than this one, so not
kept. A property is a section of each run, with a rank table over the things from its first to its last: hundreds of
sparse properties cost their sections at every run ([the Wikidata slice](#against-the-giants) below). A language tag must be
BCP 47's letters, digits and `-` (RDF 1.1's grammar; a tag of RDF/XML's `xml:lang` or JSON-LD's `@language` holding
another character is refused, with its line), so that it can stand in a property's name. The 6 digits of the
decimals: the most of a 3-million-triple slice of Wikidata that one scale holds exactly (98.3 %: 6 holds 20,969 of its
21,342 decimals, 9 holds 20,795, 2 holds 19,802); the others are their text, exact too.

**Duplicates and resuming.** The same IRI is the same thing, a named blank node of the same file the same skolem
name, and an `Add` of a fact that holds changes nothing: a file loaded twice changes nothing; the second
`cepheus load` sees that the database holds it whole and says so (`--again` loads it again, and the facts are the
same). Each group of a load is atomic and records the offset it reached: a load stopped by a crash, a power loss or
an error goes on, when run again, after its last group (N-Triples and N-Quads by a seek; the other syntaxes are parsed
again up to there without writing, to keep their prefixes and base). An error names its line and column; nothing of
the group it is in is written.

**Named graphs.** By default (`--graph keep`) a named graph's triples go to properties of their own (`rdf/P graph
G`), apart from the default graph's, and OWL 2 RL reasons on the default graph. `--graph merge` loads every triple into
the default graph; `--graph IRI` loads a file's default graph into the graph IRI.

**`rdf/iri` is many-valued and not unique**: OWL's equality (`owl:sameAs`, a functional or an inverse functional
property) makes two things one, and the engine's rewriting gives the representative the IRIs of its members
([equality](rules.md#equality-classes-of-equal-things)); a unique or one-valued property would refuse that merge. A
load keeps the table one thing an IRI; two loads into one database at the same time could each make a thing of an
IRI new to both (one load at a time a database).

## OWL's RDF form and the OWL library

The library's vocabulary differs from OWL's RDF form in four ways ([the vocabulary](rules.md#the-vocabulary)):
axioms about a property are on a description thing, lists are the values of a many-valued property, a chain is a
thing of two links, and the n-ary axioms are their pairs. A load bridges them in two ways: **rules** where Datalog can
say it (kept up to date by every later write, retractions included), and the load's **last step** where it cannot
(a list's property may not be a rule's head; a pair needs x ≠ y; a chain of three needs a property of its own).

| OWL's RDF form | what gives the library's vocabulary |
|---|---|
| `rdf:type`, `rdfs:subClassOf`, `owl:equivalentClass`, `owl:disjointWith`, `owl:complementOf`, `owl:sameAs`, `owl:differentFrom`, `owl:someValuesFrom`, `owl:allValuesFrom`, `owl:onClass`, `owl:hasValue` (a thing) | the same facts: these predicates are the library's properties |
| `rdfs:domain`, `rdfs:range` on P | a rule gives them to P's members (a range to its members of links only) |
| `P a owl:FunctionalProperty` (and InverseFunctional, Transitive, Symmetric, Asymmetric, Irreflexive) | a rule: `[m owl/Functional true]` on P's members (the last four on its members of links) |
| `rdfs:subPropertyOf`, `owl:equivalentProperty`, `owl:propertyDisjointWith`, `owl:inverseOf` between P and Q | a rule, kind by kind: P's member of a kind gets Q's member of the same kind (`name ⊑ rdfs:label`: names in English under labels in English); inverses between links only; the last step makes the members Q lacks |
| `owl:onProperty P` of a restriction | a rule: the restriction's `owl/OnProperty` is each member of P (of links only for `allValuesFrom` and `hasValue`) |
| `owl:maxCardinality`, `owl:maxQualifiedCardinality` 0 or 1 | a rule copies the integer |
| `owl:intersectionOf`, `owl:unionOf`, `owl:oneOf`, `owl:disjointUnionOf` (a list) | the last step: a fact a member |
| `owl:hasKey` (a list) | the last step: P's one member a key property |
| `owl:propertyChainAxiom` (p1 ... pn) | the last step: chains of two on the list's nodes, a property `rdf/chain NODE i` for each middle step |
| `owl:AllDisjointClasses`, `owl:AllDifferent`, `owl:AllDisjointProperties` (`owl:members`, `owl:distinctMembers`) | the last step: their pairs in `rdf/disjointPair`, `rdf/differentPair`, `rdf/disjointPropertyPair`, which rules turn into the library's |
| `owl:NegativePropertyAssertion` | `owl:sourceIndividual`, `owl:targetIndividual` as they are; `owl:assertionProperty` by a rule |

Everything is also kept as loaded (the lists' `rdf:first` and `rdf:rest`, the raw axioms), so that `cepheus dump`
gives the files back, and a [SPARQL](sparql.md) query sees RDF as it was written.

**What no rule reasons on is said, never dropped.** The last step lists it, with a count and the first subjects:
`owl:minCardinality`, `owl:cardinality`, `owl:qualifiedCardinality` and a `maxCardinality` above 1 (outside OWL 2 RL),
`owl:hasSelf` and `owl:ReflexiveProperty` (unless the [EL reasoner](reasoner.md)'s vocabulary is declared,
`Cepheus.Dl.setup`: then they are its inputs `owl/HasSelf` and `owl/Reflexive`), data ranges (`owl:onDatatype`,
`owl:withRestrictions`, a `oneOf` of literals),
a `hasValue` of a literal (no rule of the library takes one), a key whose property has values of several kinds or
none yet (run the last step again after the data: `Cepheus_rdf.map_owl`). Their triples are in the database; only the
reasoning leaves them.

## The syntaxes, and the W3C's test suites

| syntax | reader | its W3C suite (rdf-tests, rdf11; json-ld-api, toRdf) |
|---|---|---|
| N-Triples | one statement a line, absolute IRIs | **70 / 70** |
| N-Quads | the same, a graph after the object | **87 / 87** |
| Turtle | recursive descent over Turtle's grammar, `[ ]` and `( )` nested at most 256 deep | **313 / 313** (145 evaluation tests) |
| TriG | the same, graphs' blocks | **357 / 357** (143 evaluation tests) |
| RDF/XML | an XML 1.0 reader of its own, then RDF 1.1 XML Syntax's grammar, a top-level node at a time | **166 / 166** (132 evaluation tests) |
| JSON-LD | JSON (RFC 8259), then JSON-LD 1.1's algorithms (context processing, expansion, the node map, to RDF) | **449 / 457** of JSON-LD 1.1 (the 11 tests for 1.0 processors only not run) |

Every evaluation test's dataset is also written by each of the six writers and read back (**2,083 / 2,083** round
trips, and 17 a syntax cannot carry: a named graph in Turtle, a control character in XML), and loaded into a fork
and dumped (**414 / 414** give the expected dataset, literals canonical). `test/rdf_suite.exe DIR` runs them.

The eight JSON-LD tests that fail: `tc037` and `tc038` (a property-scoped context that is an alias of `@nest`),
`te075` (its expected output has blank nodes as predicates, generalized RDF, which N-Quads cannot read), `te111` and
`te112` (an `@vocab` relative to another relative `@vocab`), `te122` and `tpr39` (some IRIs of the form of a keyword),
`tpr32` (a protected `@type` redefined).

**Writers.** N-Triples and N-Quads in their canonical form; Turtle and TriG with a subject's predicates and objects
grouped, prefixes declared as their namespaces first appear (a block of a TriG graph closed and opened again around
one), numbers and booleans in their short forms; RDF/XML an `rdf:Description` a subject (a predicate whose IRI ends in
no XML name cannot be written: the writer says so); JSON-LD in the flattened expanded form. All stream: a dump's
memory does not grow with the database.

## Real ontologies and data

Loaded on this laptop (Intel i7-4720HQ, 4 cores, SATA SSD, 11 GB of memory; other jobs running beside).

Each loaded into a new database, alone (with `--reason`: OWL 2 RL defined first), as the loads below, n = 7
(the Gene Ontology: n = 3; with OWL 2 RL, n = 1); "derived" counts the facts the rules added; "not reasoned" is the
last step's report.

| ontology | syntax | triples | Cepheus | with OWL 2 RL | derived | Oxigraph | Jena TDB2 | not reasoned |
|---|---|---|---|---|---|---|---|---|
| schema.org (current, https) | Turtle | 17,515 | 0.603 s [0.187, 2.442] | 1.376 s [0.793, 2.044] | 14,226 | **0.466 s** [0.277, 0.905] | 5.526 s | nothing |
| FOAF | RDF/XML | 631 (635 written) | **0.172 s** [0.076, 2.240] | 0.385 s | 196 | 0.329 s [0.138, 0.554] | 3.727 s | nothing |
| Dublin Core terms | Turtle | 700 | **0.250 s** [0.083, 0.628] | 0.520 s | 254 | 0.319 s [0.167, 0.634] | 4.277 s | nothing |
| SKOS | RDF/XML | 252 (254 written) | 0.235 s [0.083, 0.600] | **0.195 s** | 55 | 0.244 s [0.139, 0.714] | 4.425 s | nothing |
| PROV-O | Turtle | 1,146 | **0.157 s** [0.135, 0.243] | 0.187 s | 733 | 0.177 s [0.137, 0.883] | 2.715 s | nothing |
| LUBM's univ-bench | RDF/XML | 293 (306 written) | **0.092 s** [0.077, 0.168] | 0.185 s | 105 | 0.167 s [0.131, 0.248] | 2.232 s | nothing |
| Gene Ontology (2026-07-26) | RDF/XML, 130 MB | 1,445,043 | **10.053 s** [6.469, 15.027] | 629.72 s (n = 1) | 2,196,023 | 11.633 s [10.343, 16.527] | 22.682 s [18.847, 24.263] | nothing |

(Distinct triples: FOAF's, SKOS's and univ-bench's files write some twice, and a triple is a fact once.) Memory and
disk follow the loads below: the Gene Ontology in 211 MB and 81 MB on the disk, against Oxigraph's 1,041 MB and 134
MB and Jena's 2,222 MB and 424 MB. The small ontologies load in a tenth to a fifth of a second in each store but
Jena, whose JVM starts in 2 to 4 s.

**The Gene Ontology with OWL 2 RL: 630 s.** Its 1.4 M triples hold about 30,000 restrictions
(`owl:someValuesFrom` over `part_of` and the other relations), and OWL 2 RL's schema rules compare restrictions on one
property pairwise (scm-svf1: ∃p.C ⊑ ∃p.D when C ⊑ D), over a subclass hierarchy that the rules close too: the closure
holds 3,641,066 facts, of which 2,196,023 derived, computed in 10.5 minutes. The [EL reasoner](reasoner.md) (the
Gene Ontology is in OWL 2 EL) classifies it in seconds through this loader, beside these rules or without them: the
same 355,356 subsumptions as ELK ([its numbers](reasoner.md#what-it-costs-and-against-the-giants)). (Before a
restriction's property was
made as soon as named, the load took 7.8 s, its restrictions left without a property until the last step, which the
work budget then refused: the 630 s are the price of reasoning on them.)

## Against the giants

Each side loads one N-Triples file into a new directory, durably, as a user of it would, pinned with `taskset` to two
physical cores (CPUs 0, 1, 4, 5), the sides in turn, `bench/rdf.sh`: Cepheus by `cepheus load` (no rules), and with
OWL 2 RL (univ-bench loaded first with `--reason`, the data reasoned on as it loads: 76,000 derived facts at
LUBM(1)); Oxigraph 0.5.13 by its bulk loader (`Store.bulk_load`, RocksDB's files written directly); Apache Jena TDB2
6.3.0 by `tdb2.tdbloader` (its default loader, `-Xmx3G`). The data: LUBM-shaped universities from the published ranges
of LUBM's generator, with its IRIs (`bench/lubm_nt.exe`: the official generator, a Java program downloaded, was not run
here); Wikidata 3 M, the first 3 million triples of its dump `latest-truthy.nt.bz2` (of 2 December 2026, its three sides measured again after the mapping's change, Jena with `-Xmx1800m` in a bound of 2.5 GB, Oxigraph in 2 GB, Cepheus in 1.5 GB). Median, and in brackets the interval of order statistics that covers it at 95 % (98.4 % at n = 7, 75 % at
n = 3: three rounds cover little); the peak resident memory of the side's processes, and the bytes on the disk after.
Other jobs ran beside on the machine (a load average of 3 to 26): the intervals are wide, Cepheus' most at LUBM(100).

| data | triples | Cepheus | Cepheus + OWL 2 RL | Oxigraph 0.5.13 | Jena TDB2 6.3.0 |
|---|---|---|---|---|---|
| LUBM(1), n = 21 | 142,009 | **0.780 s** [0.676, 1.007] | 0.840 s [0.740, 0.981] | 0.925 s [0.630, 1.281] | 6.006 s [5.096, 6.700] |
| LUBM(10), n = 7 | 1,281,238 | **5.388 s** [4.855, 13.397] | 6.014 s [4.363, 7.474] | 6.966 s [5.920, 13.241] | 19.249 s [15.611, 20.456] |
| LUBM(100), n = 3 | 12,619,077 | 124.011 s [56.614, 335.230] | 111.827 s [97.917, 250.360] | **98.012 s** [94.255, 111.853] | 337.953 s [334.927, 408.478] |
| Wikidata 3 M, n = 3 (Cepheus), 1 | 3,000,000 | 43.1 s [41.7, 43.4] | | **21.595 s** | 58.977 s |

| data | Cepheus: memory, disk | + OWL 2 RL | Oxigraph | Jena TDB2 |
|---|---|---|---|---|
| LUBM(1) | 81 MB, 7.2 MB | 135 MB, 8.1 MB | 140 MB, 12.0 MB | 523 MB, 203.7 MB |
| LUBM(10) | 216 MB, 61.6 MB | 401 MB, 68.6 MB | 1,107 MB, 105.3 MB | 2,002 MB, 390.2 MB |
| LUBM(100) | 1,357 MB, 574.6 MB | 1,537 MB, 625.6 MB | 2,987 MB, 1,035.5 MB | 4,337 MB, 2,206.7 MB |
| Wikidata, 3 M | 989 MB, 676 MB | | 1,845 MB, 267.5 MB | 2,263 MB, 664.4 MB |

![Bars on a log scale of the median time of each side for LUBM(1), LUBM(10), LUBM(100) and the Wikidata slice: Cepheus, Cepheus with OWL 2 RL, Oxigraph and Jena TDB2; Cepheus the shortest up to LUBM(10), Oxigraph at LUBM(100) and on Wikidata, Jena the longest everywhere](images/bench-rdf.svg)

- **Where Cepheus wins.** Up to LUBM(10), the shortest median, reasoning included (OWL 2 RL costs it 0.06 s at LUBM(1)
  and 0.63 s at LUBM(10)), though the intervals overlap Oxigraph's; everywhere, 1.7 to 5.1 times less memory than
  Oxigraph and 3.2 to 9.3 times less than Jena, and 55 to 60 % of Oxigraph's disk, 4 to 26 % of Jena's: a fact is kept
  three times, compressed in frames of reference ([formats](formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun)),
  an IRI once, in the text dictionary. Its memory at LUBM(100) is mostly the page cache (1 GiB at most by default,
  [operations](operations.md#memory)): the loader itself holds two groups and two generations of IRIs.
- **Where Oxigraph wins.** At LUBM(100), its median: its bulk loader sorts and writes its RocksDB files once, at the
  end, with no fsync on the way, where Cepheus makes each of its 51 groups durable (each a frame of the journal,
  forced, and a run merged into the levels) and so can resume after a crash at any group: its best round, 56.6 s,
  beat every round of Oxigraph's, and its worst (335 s) is the price of that disk work beside the machine's other jobs.
  Jena loses everywhere, slowed by its JVM and its index building.
- **Where Oxigraph wins: many predicates.** Wikidata's first 3 million triples name 6,813 predicates, with labels in
  hundreds of languages: one property a language of a predicate (its decimals in one) makes them 10,634
  properties, and Cepheus loads them in 43 s, 989 MB of memory, 676 MB on the disk (Oxigraph 22 s,
  1,845 MB, 268 MB; Jena 59 s, 2,263 MB, 664 MB). Oxigraph stays ahead in time and disk: Cepheus' runs are laid out by
  property (each its sections, and a rank table over the things from its first to its last), so that a language's
  labels, held by a few things spread over the whole slice, cost a table as long as the slice's things in every run;
  its journal keeps every text once more, and each of its 13 groups is durable. Every language of a predicate
  in one property made 6,846 properties, loaded in 32 s, 717 MB, 409 MB, but read a thing's label in one language in
  5 µs instead of 0.5 ([the mapping](#the-mapping)): a property whose table costs only its things would give both, the
  next step, with the memory below. The whole slice (15,564,651 triples, the first 100 MB of the compressed dump: 9,370
  predicates, 668 languages), in a bound of 2.7 GB of memory (the machine never had the 4.5 GB free that a bound of 3
  GB asks beside its other jobs): the bound stopped Cepheus after 123 s, 1.49 GB written (every language in one property: after 104 s, 31 groups, 7.75 million triples, half the slice). Its memory grows with what it has loaded: its peak 353 MB at 1 million
  triples, 989 MB at 3 million, and at 7 million it passed the bound of 3 GB after 139 s (every language in one
  property, measured the same way: 289, 725 and 1,869 MB), almost all of it OCaml's heap (897 MB of the 989): the load's cache of pages (1 GiB by
  default, as a server's, which `cepheus load` has no option to lower) fills as the runs are written, its cache of
  IRIs holds up to 2 million, and the merges add their work on top; the bound counts the pages of the files it writes
  too. Bounding a load by the memory it is given is the next step.
- **Neither giant reasons.** Oxigraph has no reasoner; Jena's (an in-memory inference model) does not materialise into
  TDB2 at load time; RDFox, the system whose materialisation Cepheus follows, has no free licence to measure here, and
  GraphDB Free asks for a registration to be downloaded: neither is measured (their published numbers:
  [rules](rules.md#what-it-costs-and-against-the-giants)).

## Threats, each with its test

| threat | what Cepheus does | test |
|---|---|---|
| a file larger than memory | streaming readers (a buffer of 1 MiB), groups of 250,000 triples, two at once, the IRI cache two generations of 1 M names; not yet bounded for thousands of properties times hundreds of thousands of things (the whole Wikidata slice above) | `test/rdf_unit.ml`; LUBM(100) in 1.36 GB, most of it the page cache |
| nesting without end | Turtle's `[ ]` and `( )`, RDF/XML's elements, JSON nested at most 256 deep | a file nested 10,000 deep (Turtle), 1,000 (RDF/XML, JSON) refused |
| billion laughs (entities made of entities) | an internal entity whose text holds a reference or markup is refused; flat ones (OWL files' namespaces) read, at most 1,000, 16 MiB expanded | refused; a flat entity read |
| XXE (an external entity, an external DTD) | refused: nothing is read from a file or a URL | both refused |
| a JSON-LD context from the network | no loader by default; the command reads a context from a file (`--context URL=FILE`) or over HTTPS from an allow-list of hosts (`--fetch-contexts HOST`: curl, 1 MiB, 10 s, no redirect) | a remote context refused without a loader |
| malformed IRIs and literals | an error with its line and column; the group it is in not written, those before it whole | an IRI with a space at 1:17; a string not closed at line 60,001, 60,000 triples written before |
| a flood of IRIs or predicates | things up to 2^31 (the engine's); predicates times kinds up to the 65,520 property ids: refused with a message before the group | 70,000 predicates refused, nothing written |
| a JSON-LD document of gigabytes | read whole (its algorithms need the tree): at most 256 MiB, else refused before reading | the bound in the code |

## Limits

- JSON-LD documents are read whole (256 MiB at most); the other syntaxes stream.
- RDF 1.2 (triple terms, `rdf:dirLangString`) is not read; a JSON-LD `@direction` is dropped unless `rdfDirection` is
  set (the library's option).
- A blank node as a predicate (JSON-LD's generalized RDF) has no place: such a triple is not loaded.
- Literals of a predicate in several datatypes are several properties: a question about all of them asks each.
- OWL 2 RL's schema rules over an ontology of many restrictions are slow (the Gene Ontology: see above).
- Thousands of predicates load more slowly than Oxigraph loads them (a property a predicate, each a section of every
  run: Wikidata, above).
- One load at a time a database.

## SPARQL

SPARQL 1.1, Query and Update, its results formats and its protocol over HTTP: [SPARQL](sparql.md). A basic graph
pattern is Cepheus questions over the properties of this page's mapping, an update one group.

## References

- RDF 1.1 Concepts and Abstract Syntax; RDF 1.1 N-Triples; N-Quads; Turtle; TriG; RDF 1.1 XML Syntax (W3C
  Recommendations, 2014). JSON-LD 1.1 and JSON-LD 1.1 Processing Algorithms and API (W3C Recommendations, 2020). OWL 2
  Web Ontology Language: Mapping to RDF Graphs, and Profiles (W3C Recommendations, 2012). XML 1.0 (Fifth Edition,
  2008) and Namespaces in XML 1.0 (Third Edition, 2009). RFC 3986 (URIs: section 5.2, resolving a reference), RFC
  3629 (UTF-8), RFC 8259 (JSON), RFC 8785 (JSON canonicalization, for `rdf:JSON`), RFC 7693 (BLAKE2).
- The W3C's test suites: github.com/w3c/rdf-tests (rdf/rdf11), github.com/w3c/json-ld-api (tests/toRdf).
- Neumann, Weikum, "RDF-3X: a RISC-style engine for RDF" (PVLDB 2008) and Weiss, Karras, Bernstein, "Hexastore:
  sextuple indexing for Semantic Web data management" (PVLDB 2008): a triple kept in every order a join needs, ids for
  IRIs (Cepheus: three orders of each fact, a thing an IRI).
- Motik, Nenov, Piro, Horrocks, Olteanu, "Parallel materialisation of Datalog programs in centralised, main-memory
  RDF systems" (AAAI 2014): RDFox's materialisation, the model of Cepheus' rules.
- Oxigraph (oxigraph.org, 0.5.13), Apache Jena TDB2 (jena.apache.org, 6.3.0): the giants measured.
- Guo, Pan, Heflin, "LUBM: a benchmark for OWL knowledge base systems" (Journal of Web Semantics, 2005).
- The Gene Ontology Consortium, "The Gene Ontology knowledgebase in 2023" (Genetics, 2023); go.owl under CC BY 4.0.
  Wikidata's dumps (dumps.wikimedia.org) under CC0.
