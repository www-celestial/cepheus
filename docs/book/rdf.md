# RDF and ontologies

Cepheus reads and writes the files the world publishes its data and ontologies in: **RDF** (the W3C's Resource
Description Framework: a dataset of triples `subject predicate object`, each name an IRI, a web address) in its six
syntaxes, N-Triples, N-Quads, Turtle, TriG, RDF/XML and JSON-LD, and OWL's own two, the functional syntax and OWL/XML
(with RDF/XML, the three forms Protégé saves). A file is loaded into a database as facts, streaming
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
brings new predicates, once; the 1,281,238 triples of LUBM(10) load in about 5 s.

The same with an ontology and data of your own, two Turtle files, then two questions in SPARQL and the dump with the
derived facts:

```turtle
# onto.ttl
@prefix : <http://example.org/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
:Professor rdfs:subClassOf :Person .
:advisor rdfs:range :Professor ; owl:inverseOf :advises .
:name rdfs:domain :Person .
```

```turtle
# data.ttl
@prefix : <http://example.org/> .
:ada :name "Ada Lovelace"@en ; :advisor :babbage .
:babbage :name "Charles Babbage" .
```

```sh
cepheus load people onto.ttl --reason --quiet
cepheus load people data.ttl --quiet
cepheus sparql people 'SELECT ?type WHERE { <http://example.org/babbage> a ?type } ORDER BY ?type' --format csv
cepheus sparql people 'SELECT ?who WHERE { <http://example.org/babbage> <http://example.org/advises> ?who }' --format csv
cepheus dump people --derived --format ttl
```

```text
type
http://example.org/Person
http://example.org/Professor
who
http://example.org/ada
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
  of `name`.
- `advises` was never written: `owl:inverseOf` gives it.
- `name` is two properties: one for texts in English, one for texts with no language. A predicate is one property a
  kind of object (below).
- The dump with `--derived` holds the closure; without it, exactly the two documents again.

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
sparse properties cost their sections at every run. A language tag must be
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
`owl:hasSelf` and `owl:ReflexiveProperty` (unless the [EL reasoner](reasoner.md)'s vocabulary is declared: then they
are its inputs `owl/HasSelf` and `owl/Reflexive`), data ranges (`owl:onDatatype`,
`owl:withRestrictions`, a `oneOf` of literals),
a `hasValue` of a literal (no rule of the library takes one), a key whose property has values of several kinds or
none yet (run the last step again after the data: each `cepheus load` runs it after its files). Their triples are in
the database; only the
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

## OWL's own syntaxes: the functional syntax and OWL/XML

Axioms are often not written in RDF: Protégé saves `.owl` files in three syntaxes, RDF/XML, **OWL 2's functional syntax**
(`SubClassOf(:Laptop :Computer)`, the W3C's own notation of OWL [W3C OWL 2 FS 2012]) and **OWL/XML** (the same axioms as XML
elements [W3C OWL 2 XML 2012]); ELK's and HermiT's tests are in the functional syntax. Cepheus reads both, and writes both:

```sh
cepheus load db park.ofn            # the functional syntax (.ofn), OWL/XML (.owx)
cepheus load db park.owl            # the syntax its first 4 KiB show: OWL/XML, functional, else RDF/XML
cepheus dump db --format ofn > park.ofn
cepheus dump db --format owx > park.owx
```

- **Read as their triples.** A document in either syntax becomes the triples OWL's mapping to RDF graphs gives each
  axiom (OWL 2 Mapping to RDF Graphs, Table 1 [W3C OWL 2 RDF 2012]), then loads as RDF does: the same facts as the RDF/XML
  file Protégé would have saved, the same rules and reasoner on them, the same resumable groups. A class expression
  nests at most 256 deep; a syntax error names its line and column. An `.owl` file (or `--format owl`) is read in the
  syntax its first 4 KiB show.
- **Written from the triples.** A dump in these syntaxes reads the database's triples back as OWL's axioms (the
  mapping's reverse, its Tables 3 to 18: a restriction's blank node, a list, an annotated axiom), then writes each. A
  class or property no axiom declares is declared by its use; the header (the document's IRI, its version, its
  imports) is the loaded document's when the triples hold none. A triple that makes no axiom (plain RDF data, a
  broken list) cannot be written in these syntaxes: the dump says which, and Turtle keeps it. A blank node's label
  that is no XML name is renamed in OWL/XML.
- **From Cesia**, the same with `Load(source, "functional", db)`, `"owlxml"` or `"owl"`, and `Dump("functional", db)`
  or `"owlxml"` ([Load, Loads and Dump](cesia.md#rdf-documents-load-loads-and-dump)).

**Tested** against the documents of others (`tools/owl-suites.sh DIR` fetches them, `test/owl_syntax_suite.exe DIR`
runs them):

| suite | what is checked | passed |
|---|---|---|
| ELK's test inputs (functional syntax, with their expected taxonomies) | loaded through the database and classified by the [EL reasoner](reasoner.md): the expected taxonomy | **69 / 71** (2 name `owl:topObjectProperty` and `owl:bottomObjectProperty`, which the vocabulary has not) |
| the same, dumped | the functional dump, then the OWL/XML dump, read again: the same axioms | **71 / 71** and **71 / 71** |
| the W3C OWL 2 tests (approved), their documents in the functional syntax | dumped in the functional syntax and in OWL/XML, read again: the same axioms | **78 / 78** and **78 / 78** |
| the same, premises in both the functional syntax and RDF/XML | the functional premise's triples are the RDF/XML premise's | **36 / 40** (the 4 others: a defect of the test's data, checked by its exact fix) |
| the W3C OWL 2 Primer, its examples in each syntax | the OWL/XML examples give the functional ones' triples | **54 / 57** (3 typos of the page itself) |
| the same | the functional examples written in OWL/XML and read again | **57 / 57** |
| ELK's inputs, 20 random signatures each | each ⊥-module classified alone gives what the whole gives between the signature's classes; every axiom left out is local | **1360 / 1360** |

## Loads: records, versions and imports

Each document loaded keeps a **record**, a thing of the database: its name, the digest of its bytes, the groups that
wrote it, how far each reached, and its header: the `owl:Ontology` IRI, its `owl:versionIRI`, its `owl:imports`. So:

- **A load is resumable**: cut (a lost connection, a server stopped), the same document loaded again goes on from its
  last group; loaded whole, it is not loaded again (its digest names it).
- **A new version** of a document (`replaces`: the record of its old version) writes only the difference, as
  retractions and additions in groups; a blank node whose triples stay the same (a restriction, a list) is kept as
  it is, so the facts that name it do not change. In a Suppose view at a server, the old version is a load made
  before the view: one made in the view has no history to read it from (a view keeps none), and its new version is
  refused (`"invalid"`): load it without `replaces`.
- **Imports are kept, never followed**: a program loads what a document imports, from where it chooses; a load never
  reaches the network.
- **A load is undone** by reverting its groups ([the history](cesia.md#the-history-groups-history-at-suppose-revert-and-restore)).
- **A fact several documents state** stays while one of them still states it: the declaration of a class two
  documents share, say. A record notes the facts its document found held when it came (`rdf/also`), and those its
  groups wrote that it no longer states while another document does (`rdf/gave`); a new version without the fact, or
  the revert of a load's groups, takes it away only when no loaded document states it any more. A fact a program wrote
  before a document stated it stays when that document stops stating it, and so does a fact written again by another
  after a version of the document dropped it.

A database's axioms, read back from its triples, also give its **modules**: the piece of the axioms and the rules that a
set of classes needs ([Module](cesia.md#module-the-piece-a-template-needs)), for a template.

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
- A dump in the functional syntax or OWL/XML, and a module, read the whole graph's triples into memory to find the
  axioms (the other syntaxes stream).
- `owl:topObjectProperty`, `owl:bottomObjectProperty` and their data twins have no property in the OWL library's
  vocabulary: an axiom that names them loads as triples, and no rule or reasoner reads it.

## SPARQL

SPARQL 1.1, Query and Update, its results formats and its protocol over HTTP: [SPARQL](sparql.md). A basic graph
pattern is Cepheus questions over the properties of this page's mapping, an update one group.

## References

- RDF 1.1 Concepts and Abstract Syntax; RDF 1.1 N-Triples; N-Quads; Turtle; TriG; RDF 1.1 XML Syntax (W3C
  Recommendations, 2014). JSON-LD 1.1 and JSON-LD 1.1 Processing Algorithms and API (W3C Recommendations, 2020). OWL 2
  Web Ontology Language: Mapping to RDF Graphs, and Profiles (W3C Recommendations, 2012). XML 1.0 (Fifth Edition,
  2008) and Namespaces in XML 1.0 (Third Edition, 2009). RFC 3986 (URIs: section 5.2, resolving a reference), RFC
  3629 (UTF-8), RFC 8259 (JSON), RFC 8785 (JSON canonicalization, for `rdf:JSON`), RFC 7693 (BLAKE2).
- OWL 2 Web Ontology Language: Structural Specification and Functional-Style Syntax [W3C OWL 2 FS 2012], XML Serialization
  [W3C OWL 2 XML 2012], Mapping to RDF Graphs [W3C OWL 2 RDF 2012], Primer (W3C Recommendations, Second Edition, 2012): the two
  syntaxes and the mapping both ways ([references](references.md#formulas-the-history-and-owls-syntaxes)).
- The W3C's test suites: github.com/w3c/rdf-tests (rdf/rdf11), github.com/w3c/json-ld-api (tests/toRdf); the W3C
  OWL 2 test cases (approved) and ELK's test inputs (github.com/liveontologies/elk-reasoner).
- Neumann, Weikum, "RDF-3X: a RISC-style engine for RDF" (PVLDB 2008) and Weiss, Karras, Bernstein, "Hexastore:
  sextuple indexing for Semantic Web data management" (PVLDB 2008): a triple kept in every order a join needs, ids for
  IRIs (Cepheus: three orders of each fact, a thing an IRI).
- Motik, Nenov, Piro, Horrocks, Olteanu, "Parallel materialisation of Datalog programs in centralised, main-memory
  RDF systems" (AAAI 2014): RDFox's materialisation, the model of Cepheus' rules.
- Oxigraph (oxigraph.org, 0.5.13), Apache Jena TDB2 (jena.apache.org, 6.3.0): the giants measured.
- Guo, Pan, Heflin, "LUBM: a benchmark for OWL knowledge base systems" (Journal of Web Semantics, 2005).
- The Gene Ontology Consortium, "The Gene Ontology knowledgebase in 2023" (Genetics, 2023); go.owl under CC BY 4.0.
  Wikidata's dumps (dumps.wikimedia.org) under CC0.
