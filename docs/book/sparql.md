# SPARQL

**SPARQL** (the W3C's SPARQL Protocol and RDF Query Language, version 1.1) asks questions of RDF data and changes it.
Cepheus answers it over the RDF a database holds ([RDF and ontologies](rdf.md): the files loaded, the facts OWL 2 RL
derived), with no second store and no second engine: a **basic graph pattern** (the triples of a query, `?p
schema:name ?n`) is Cepheus questions, answered by the engine's Generic Join over its indexes; an **update** (`INSERT
DATA`, `DELETE ... WHERE`) is one Cepheus group, all or nothing, with its who and why, in the journal for ever. Every
form, pattern, function, aggregate and path of SPARQL 1.1 Query and Update, its four results formats, and its protocol
over HTTP on the server; from Cesia, from OCaml, from the command line.

## A tutorial: ask, change, look back, share

From Cesia, a program on the server's machine (its reads served in its own memory, [Cepheus from Cesia](cesia.md)):
two people written with an update, then asked. An update gives the number of its group.

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result
use std/sys

db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [], token = sys.Env("CEPHEUS_TOKEN")))
people = "PREFIX s: <http://schema.org/> PREFIX : <http://example.org/> INSERT DATA { :ada a s:Person ; s:name \"Ada Lovelace\" ; s:birthDate \"1815-12-10\"^^<http://www.w3.org/2001/XMLSchema#date> ; s:knows :babbage . :babbage a s:Person ; s:name \"Charles Babbage\" ; s:birthDate \"1791-12-26\"^^<http://www.w3.org/2001/XMLSchema#date> . }"
r = result.Unwrap(cepheus.SparqlUpdate(people, db, why = "two people"))
io.Print(r.Added, r.Removed)
```

```text
7 0
```

A question with a **parameter**: `?before` gets its value before the query runs, a value and never text pasted into the
query, so that no value a user types can change what it asks (SPARQL's injection). A row is a map of the query's
variables; a string comes back a Text, a date a literal with its datatype.

```cesia norun
q = "PREFIX s: <http://schema.org/> SELECT ?name ?born WHERE { ?p a s:Person ; s:name ?name ; s:birthDate ?born FILTER(?born < ?before) } ORDER BY ?born"
before = cepheus.Literal("1800-01-01", datatype = "http://www.w3.org/2001/XMLSchema#date")
for row in result.Unwrap(cepheus.Sparql(q, db, params = {before: before})).Rows
  io.Print(row.name, row.born.Literal)
end
```

```text
Charles Babbage 1791-12-26
```

An update with a `WHERE`: every name in capitals, the old ones removed, in one group. Its `WHERE` reads the database as
it was when the update started.

```cesia norun
up = "PREFIX s: <http://schema.org/> DELETE { ?p s:name ?n } INSERT { ?p s:name ?u } WHERE { ?p s:name ?n BIND(UCASE(?n) AS ?u) }"
u = result.Unwrap(cepheus.SparqlUpdate(up, db, why = "names in capitals"))
io.Print(u.Added, u.Removed)
io.Print(result.Unwrap(cepheus.Sparql("ASK { ?p <http://schema.org/name> \"ADA LOVELACE\" }", db)))
```

```text
2 2
true
```

The other forms: `CONSTRUCT` gives triples (each `{S, P, O}`), aggregates count and group, a path follows `knows` any
number of steps.

```cesia norun
g = result.Unwrap(cepheus.Sparql("PREFIX s: <http://schema.org/> CONSTRUCT { ?b s:knownBy ?a } WHERE { ?a s:knows ?b }", db))
io.Print(g[1].S.Iri, g[1].P.Iri, g[1].O.Iri)
n = result.Unwrap(cepheus.Sparql("SELECT (COUNT(*) AS ?n) WHERE { ?p a <http://schema.org/Person> }", db))
io.Print(n.Rows[1].n)
k = result.Unwrap(cepheus.Sparql("PREFIX s: <http://schema.org/> SELECT ?x WHERE { <http://example.org/ada> s:knows+ ?x }", db))
io.Print(k.Rows[1].x.Iri)
```

```text
http://example.org/babbage http://schema.org/knownBy http://example.org/ada
2
http://example.org/babbage
```

Errors are values: a query that is not SPARQL gives an Err of Code `syntax`, its line and column in the message.

```cesia norun
bad = cepheus.Sparql("SELECT ?x WHERE { ?x ?p }", db)
io.Print(bad.Error.Code, bad.Error.Message)
```

```text
syntax 1:25: a variable or a term expected, not }
```

**Look back.** Each update is a group of the journal, with the why it was given; `cepheus sparql DIR QUERY --at-group N`
asks the database as it was right after group N (its journal replayed in memory: a time travel, the files unchanged).
With the database's directory (here a copy, or a database no server holds):

```sh
cepheus sparql db 'SELECT ?n WHERE { ?p <http://schema.org/name> ?n }' --format csv
cepheus sparql db 'SELECT ?n WHERE { ?p <http://schema.org/name> ?n }' --format csv --at-group 10
```

```text
n
ADA LOVELACE
CHARLES BABBAGE
n
Ada Lovelace
Charles Babbage
```

**See the plan.** `--explain` writes the query's algebra and each Cepheus question its patterns became, with its rows
and its time (LUBM's query 9: six patterns, one question):

```sh
cepheus sparql db --file q9.rq --format tsv --explain > /dev/null
```

```text
project ?X ?Y ?Z
  bgp
    ?X <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://swat.cse.lehigh.edu/onto/univ-bench.owl#Student>
    ?Y <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://swat.cse.lehigh.edu/onto/univ-bench.owl#Faculty>
    ?Z <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://swat.cse.lehigh.edu/onto/univ-bench.owl#Course>
    ?X <http://swat.cse.lehigh.edu/onto/univ-bench.owl#advisor> ?Y
    ?Y <http://swat.cse.lehigh.edu/onto/univ-bench.owl#teacherOf> ?Z
    ?X <http://swat.cse.lehigh.edu/onto/univ-bench.owl#takesCourse> ?Z
question [?0 owl/Type #65682] [?1 owl/Type #65665] [?2 owl/Type #65663] [?0 rdf/http://swat.cse.lehigh.edu/onto/univ-bench.owl#advisor ?1] [?1 rdf/http://swat.cse.lehigh.edu/onto/univ-bench.owl#teacherOf ?2] [?0 rdf/http://swat.cse.lehigh.edu/onto/univ-bench.owl#takesCourse ?2]: 283 rows in 3.021 ms
answered in 4.144 ms
```

**Share.** The server answers the SPARQL 1.1 Protocol over HTTP when cluster.toml has a `[sparql]` section: each
database at `/DB/sparql`, a token in `Authorization: Bearer`, the answer's format by `Accept`. A token whose right
names the graphs it may read sees no other: a graph it may not read is no graph to it, as one that does not exist.

```toml
[sparql]
listen = "127.0.0.1:7878"
```

```sh
curl -H "Authorization: Bearer $TOKEN" -H 'Accept: text/csv' --data-urlencode 'query=SELECT ?n WHERE { ?p <http://schema.org/name> ?n }' http://127.0.0.1:7878/kb/sparql
curl -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/sparql-update' --data-binary 'INSERT DATA { <urn:a> <urn:b> 1 }' http://127.0.0.1:7878/kb/sparql
cepheus token add analyst --database 'kb=read:rdf,owl;graphs:default,http://example.org/public' --config cluster.toml
```

From OCaml, in a fork (a test's database), an update and a query with a parameter:

```ocaml
open Cepheus
module S = Cepheus_sparql

let () =
  let db = fork empty in
  let up = "PREFIX : <http://example.org/> INSERT DATA { :ada :name \"Ada\" ; :born 1815 . :bob :name \"Bob\" ; :born 1950 }" in
  (match S.update (Cepheus_rdf.backend db) up with
   | Ok s -> Printf.printf "%d triples added in one group\n" s.added
   | Error e -> print_endline (S.Sparql_update.error_message e));
  let q = "SELECT ?n WHERE { ?p <http://example.org/name> ?n ; <http://example.org/born> ?y FILTER(?y < ?limit) }" in
  match S.query ~params:[ "limit", S.int 1900 ] (view db) q with
  | Ok (S.Rows r) -> List.iter (fun row -> match row with [ Some (S.Lit l) ] -> print_endline l.lex | _ -> ()) r.rows
  | _ -> ()
```

```output
4 triples added in one group
Ada
```

## How a query is answered

![A query's way: its text parsed, translated to SPARQL's algebra, its basic graph patterns asked of Cepheus as questions (one for each choice of the predicates' properties), the operators above them on solution sequences, the answer written in its format](images/sparql-pipeline.svg)

1. **Parsed** by a recursive descent over SPARQL 1.1's grammar (Query, and Update), the prefixes and the base
   resolved (RFC 3986), the query's blank nodes made variables no one can name.
2. **Translated** to SPARQL's algebra (section 18.2 of the Query recommendation): groups, `OPTIONAL` (left joins with
   their filters), `MINUS`, `UNION`, `BIND`, `VALUES`, `GRAPH`, `SERVICE`, subqueries (their variables apart),
   aggregates and the solution modifiers; the checks the grammar's notes ask (a variable bound twice, a projection of
   an ungrouped variable) refuse the query here.
3. **A basic graph pattern is Cepheus questions.** Each triple pattern's predicate is its properties in the active
   graph, one a kind of object ([the mapping](rdf.md#the-mapping): links, a datatype, texts in a language): each choice
   of a property for each pattern whose variables agree on their kinds is one Cepheus question, answered by Generic
   Join over the engine's indexes (`?x a ub:Student . ?x ub:takesCourse ?c` is one question of two patterns). A
   predicate that is a variable is read by index lookups from each solution. A `FILTER(lang(?x) = "en")` on the
   pattern chooses the predicate's property of that language, `rdf/P @en` ([the mapping](rdf.md#the-mapping)): one
   question, where the predicate's hundreds of languages are as many choices, and only the texts in English are read
   (the French labels of Wikidata's first 3 million triples: 10,098 read by one question in 70 ms, the command taking 1.6 s, 1.4 s of
   it opening the database; all 583,203 labels take 5.8 s).
4. **The operators above** work on solution sequences (bag semantics): joins by hash, or, when the left side is small
   and the right a pattern, the right asked once for each left solution with its values in place (a bind join: "the
   courses of this student" is an index lookup); `EXISTS` substitutes the row's values in its pattern; a path's
   closure is the ALP of section 18.5, each node once.
5. **Written** in the format asked: JSON, XML, CSV, TSV for rows; N-Triples, Turtle, N-Quads, TriG, RDF/XML, JSON-LD
   for graphs.

**What a query sees.** The view of the database at its start: one group's state from start to end, as every Cepheus
question; the facts written and those the rules derived (the closure of OWL 2 RL when it reasons: SPARQL's answers
are then entailed ones, materialised). The mapping's own records (a predicate's members, a load's offsets) are no
triples. **Literals** come back as the database holds them: by their values, their lexical forms canonical
(`"01"^^xsd:integer` as `"1"`, [the mapping](rdf.md#the-mapping)), as Oxigraph gives them; language tags in lower
case. **Graphs**: the default graph, the named graphs that hold a triple, and those made by `CREATE GRAPH`; `FROM` and
`FROM NAMED` choose among them.

**An update** is worked out on a fork of the newest view, its operations in order, each seeing the ones before it,
then written as one group. A predicate the database has no property for yet (or a new kind of object, or graph) has
its properties declared first, in a group of their own (with their members, as a load makes them); if the data's
group is then refused, those properties stay, empty. A deletion of a derived triple deletes nothing (its rule derives
it again). `LOAD` reads nothing unless the program gives it a reader (off on the server and the command line).

## SPARQL 1.1 in Cepheus, feature by feature

The W3C's test suites (github.com/w3c/rdf-tests, `sparql/sparql11` and `sparql/sparql10`), run by
`test/sparql_suite.exe` and by `tools/test.sh` when `RDF_SUITES` names their folder: each test's data loaded into a
fork, its query or update run, its answer compared with the expected one (solutions as multisets, in order when the
query orders them, blank nodes by a bijection, numbers by value within their datatype; graphs by isomorphism).

| feature (SPARQL 1.1 suite) | passed | | feature | passed |
|---|---|---|---|---|
| aggregates | **47 / 47** | | negation (MINUS, NOT EXISTS) | **12 / 12** |
| bind | **10 / 10** | | project-expression | **7 / 7** |
| bindings (VALUES) | **30 / 30** | | property-path | **33 / 33** |
| cast | 0 / 6 | | subquery | **16 / 16** |
| construct | **7 / 7** | | service (federation) | **7 / 7** |
| exists | **6 / 6** | | syntax-query | **97 / 97** |
| functions | **76 / 76** | | syntax-fed | **3 / 3** |
| grouping | **6 / 6** | | syntax-update-1, -2 | **55 / 55** |
| csv-tsv-res, json-res | **11 / 11** | | basic-update, delete-*, add, copy, move, clear, drop, update-silent | **96 / 96** |
| **SPARQL 1.1, all** | **525 / 531** | | **SPARQL 1.0 (data-r2), all** | **468 / 478** |

The 16 that fail are one case: a literal of the test's data whose lexical form is not its value's canonical one
(`"0"^^xsd:boolean`, `"01"^^xsd:integer`, `"1.0e0"^^xsd:double`), which Cepheus holds by its value and gives back
canonical (`"false"`, `"1"`, `"1.0E0"`): the six `cast` tests read a boolean written `"0"`, the ten of SPARQL 1.0 are
`sameTerm` and `DISTINCT` over such literals and `str` of them. Oxigraph holds literals the same way. The suites not
run: entailment regimes (Cepheus' entailment is OWL 2 RL materialised by its rules, [rules](rules.md)), the protocol's,
the graph store protocol and the service description, described in prose (the protocol is tested by
`test/sparql_http.sh` on a real server). SERVICE's tests run against endpoints in the same process.

## Against the giants

LUBM's 14 queries (Guo, Pan, Heflin 2005) on LUBM(1) and LUBM(10), with OWL 2 RL's closure (the queries need it:
`ub:Student` is every student of every subclass): Cepheus answers over the facts its rules derived; Oxigraph 0.5.13 and
Apache Jena TDB2 6.3.0, which do not reason at load, over the same closure dumped by Cepheus. Each store opened once,
each query 21 times after one not counted, its answer read whole (`bench/sparql.sh`: Cepheus by `bench/qbench.exe`,
Oxigraph by pyoxigraph, Jena by `tdb2.tdbquery --repeat`, which writes its rows as TSV and times by the millisecond),
every process pinned to two physical cores (CPUs 2, 3, 6, 7), the machine's load average 7 to 11 from other jobs.
The three give the same number of rows for every query. Median time, in milliseconds:

**LUBM(1)**, 218,007 triples with the closure, n = 21:

| query | rows | Cepheus | Oxigraph 0.5.13 | Jena TDB2 6.3.0 |
|---|---|---|---|---|
| q1 | 7 | **0.055 ms** | 0.235 ms | 12.0 ms |
| q2 | 0 | **0.091 ms** | 63.0 ms | 94.0 ms |
| q3 | 8 | **0.054 ms** | 0.157 ms | 4.00 ms |
| q4 | 29 | **0.124 ms** | 2.08 ms | 23.0 ms |
| q5 | 455 | **0.421 ms** | 9.72 ms | 19.0 ms |
| q6 | 11,610 | **12.2 ms** | 40.6 ms | 193 ms |
| q7 | 52 | **0.068 ms** | 3.32 ms | 10.0 ms |
| q8 | 11,610 | **26.9 ms** | 335 ms | 340 ms |
| q9 | 283 | **9.07 ms** | 210 ms | 145 ms |
| q10 | 7 | **0.147 ms** | 0.976 ms | 4.00 ms |
| q11 | 342 | **0.698 ms** | 20.9 ms | 56.0 ms |
| q12 | 23 | **0.243 ms** | 9.11 ms | 29.0 ms |
| q13 | 3 | **0.121 ms** | 0.178 ms | 6.00 ms |
| q14 | 8,732 | **18.8 ms** | 53.1 ms | 81.0 ms |

**LUBM(10)**, 1,948,147 triples with the closure, n = 21:

| query | rows | Cepheus | Oxigraph 0.5.13 | Jena TDB2 6.3.0 |
|---|---|---|---|---|
| q1 | 7 | **0.075 ms** | 0.280 ms | 2.00 ms |
| q2 | 26 | **9.06 ms** | 1,807 ms | 233 ms |
| q3 | 8 | **0.051 ms** | 0.191 ms | 3.00 ms |
| q4 | 29 | **0.159 ms** | 2.85 ms | 5.00 ms |
| q5 | 455 | **0.781 ms** | 7.58 ms | 15.0 ms |
| q6 | 105,082 | 295 ms | 519 ms | **140 ms** |
| q7 | 52 | **0.116 ms** | 1.12 ms | 5.00 ms |
| q8 | 11,610 | **54.2 ms** | 505 ms | 84.0 ms |
| q9 | 2,666 | **73.8 ms** | 3,762 ms | 964 ms |
| q10 | 7 | **0.049 ms** | 0.178 ms | 3.00 ms |
| q11 | 342 | **0.376 ms** | 5.64 ms | 13.0 ms |
| q12 | 23 | **0.527 ms** | 9.75 ms | 23.0 ms |
| q13 | 47 | **0.178 ms** | 0.685 ms | 22.0 ms |
| q14 | 79,292 | 272 ms | 302 ms | **93.0 ms** |

![Bars on a log scale of the median time of each LUBM query on LUBM(10), Cepheus, Oxigraph and Jena TDB2](images/bench-sparql.svg)

- **Where Cepheus wins.** Every query of LUBM(1), and 12 of 14 at LUBM(10), by 2 to 200 times: a query of joins
  (q2, q8, q9, q12: students, departments, universities, advisors and courses) is one Cepheus question of all its
  patterns, which Generic Join answers one variable at a time from the smallest index count, where the giants join
  pattern by pattern (q2 at LUBM(10): 9 ms, 233 ms for Jena, 1.8 s for Oxigraph; q9: 74 ms, 964 ms, 3.8 s); a
  selective query (q1, q3, q7, q10, q13) is a few index lookups, tens of microseconds.
- **Where Jena wins.** The two queries of a large answer at LUBM(10), q6 (105,082 students) and q14 (79,292): 140 and
  93 ms, Cepheus 295 and 272. The question itself takes Cepheus 25 to 60 ms (`--explain` says it); the rest is the
  naming of each thing of the answer, its IRI read from the IRI table one thing at a time, which Jena reads from its
  node table in bulk. Oxigraph, which names the same way, is slower than both there.
- **BSBM.** The Berlin SPARQL Benchmark (Bizer, Schultz 2009, version 3.1): products of a hierarchy of types, their
  features, producers, vendors' offers, reviews by people. Its official generator is a Java program; the data here is
  `bench/bsbm_nt.ml`'s, BSBM's schema, vocabulary and ratios (20 offers and 10 reviews a product, a product's features
  its type's), 1,000 products: 331,470 triples. Its explore mix's 11 queries (3.1 has no query 6), 5 instances each
  drawn from the data, each run 11 times after one not counted, as above; the three give the same rows for each of the
  55 instances. The median of the instances' medians:

| query | what it asks | Cepheus | Oxigraph 0.5.13 | Jena TDB2 6.3.0 |
|---|---|---|---|---|
| q1 | products of a type with two features | **0.178 ms** | 1.13 ms | 11.0 ms |
| q2 | a product's details (3 OPTIONAL) | **0.455 ms** | 1.26 ms | 13.0 ms |
| q3 | with a feature, without another (OPTIONAL, !bound) | **0.155 ms** | 0.788 ms | 13.0 ms |
| q4 | UNION of two feature sets, OFFSET | **0.404 ms** | 3.67 ms | 17.0 ms |
| q5 | similar products (FILTER arithmetic) | **0.720 ms** | 14.1 ms | 82.0 ms |
| q7 | a product's offers and reviews (nested OPTIONAL) | **0.460 ms** | 1.90 ms | 22.0 ms |
| q8 | its reviews in English (langMatches, ORDER BY) | **0.288 ms** | 1.01 ms | 12.0 ms |
| q9 | DESCRIBE a reviewer | **0.098 ms** | 0.208 ms | 4.00 ms |
| q10 | offers by US vendors (ORDER BY a cast) | **0.107 ms** | 1.24 ms | 9.00 ms |
| q11 | an offer's every triple (variable predicates, UNION) | **0.141 ms** | 0.319 ms | 3.00 ms |
| q12 | CONSTRUCT an offer's export | **0.173 ms** | 0.688 ms | 5.00 ms |

  Its update mix, 21 of each (each run once, on the same stores): a new offer (`INSERT DATA`, 10 triples) Cepheus
  7.6 ms (from 3.3 to 16.8), Oxigraph 81 ms; an offer deleted (`DELETE WHERE`, 10 triples) 6.0 ms and 41 ms. Cepheus
  makes each update a durable group (its frame forced to the disk before it answers); Oxigraph's figure is its
  update followed by a flush of its store (RocksDB forces no write-ahead log at a transaction's end: without the
  flush, an update is a fraction of a millisecond and not durable). Jena's updates are not timed: its command starts
  a JVM for each.
- **What is not measured here.** The giants over HTTP (Fuseki, Oxigraph's server): the protocol's own cost is the same
  for all three, a few hundred microseconds a request.

## The protocol, its rights and its limits

`[sparql]` in cluster.toml ([limits](limits.md)): `listen` (plain HTTP on the loopback, HTTPS with the server's
`[tls]` elsewhere), `public` (databases read without a token, their reads only), `max_rows` (the solutions any step
of a query may hold, 1,000,000), `max_body` (bytes of a request, 16 MiB), `rate` (requests a second a token, or an
address without one; 0: no bound), `service` (the endpoints `SERVICE` may ask; none: off), `max_connections` (256).
The server's `question_timeout` bounds each query and update.

| request | what it does |
|---|---|
| `GET /DB/sparql?query=...` | a query; `default-graph-uri`, `named-graph-uri` choose the dataset |
| `POST /DB/sparql`, `application/sparql-query` | the body is the query |
| `POST /DB/sparql`, `application/sparql-update` | the body is an update: one group; `using-graph-uri`, `using-named-graph-uri` |
| `POST /DB/sparql`, a form | `query=` or `update=` |
| `Accept` | `application/sparql-results+json` (the default for rows), `+xml`, `text/csv`, `text/tab-separated-values`; `text/turtle` (the default for graphs), `application/n-triples`, `application/rdf+xml`, `application/ld+json`, `application/n-quads`, `application/trig` |

The answers: 200 and the results; 400 a query that is not SPARQL (its line and column), 401 no token or an unknown one
(a database not `public`), 403 a right that does not allow it, 404 no such database, 413 a body past `max_body`, 415
a body of another type, 429 past the rate, 503 past `question_timeout` or `max_rows`, or a server that does not serve
(a replica's update, a Raft member that does not lead).

**Rights before any output.** A token reads over SPARQL what it reads over the wire ([the server](server.md)): a
right per kind (`read = ["rdf", "owl"]`) sees only the properties of its kinds, and a right that names graphs
(`graphs = ["default", "http://example.org/public"]`, in tokens.toml or `cepheus token add ...;graphs:...`) sees only
those: the properties of another graph are none to it, over SPARQL as over Find, so that `ASK { GRAPH <g> {...} }`,
`GRAPH ?g`, `FROM <g>` and `FROM NAMED <g>` tell it no more of a graph it may not read than of one that does not
exist. An update needs the right to write the whole database.

**What it costs the rest.** SPARQL's engine (the parser, the evaluator, the endpoint and `cepheus sparql`) is inside
the `cepheus` command, which stays one file, but it loads only for `cepheus sparql` and in a server whose cluster.toml
has `[sparql]`, as the server starts, before its databases open: a plugin the command carries, loaded as the EL
reasoner's is ([its code, a plugin](reasoner.md#its-code-a-plugin): on Linux from a sealed memfd, a file in memory).
OCaml's runtime works at every start for each piece of code a program links (its table of frame descriptors, one a
call site): linked into the command, SPARQL's 4,600 would have cost every command 0.3 ms (5 %) and 0.6 MB. Loaded so,
every other command, and a server without `[sparql]`, start and hold memory as the version before SPARQL did (measured
against the version before it, $n = 21$ alternated, pinned, under a load of 3 to 5.5: `cepheus load --help` 6.82 ms
against 6.82, 14.6 MB against 14.5; a server with LUBM(10) ready in 75.9 ms against 73.7, 83.7 MB against 82.7; the
loads of LUBM(1), LUBM(10) and schema.org, OWL 2 RL on LUBM(1), and the dumps the same, $n = 11$, no difference the
Mann-Whitney test finds at 5 %).

## Threats, each with its test

| threat | what Cepheus does | test |
|---|---|---|
| a query that explodes (a cross product, the closure of a path over a large graph) | each step holds at most `max_rows` solutions (counted in the engine's fold: the question stops at once), a path's closure at most 1,000,000 nodes from a start, every loop looks at the query's deadline | `test/sparql_unit.ml`: a cross product of closures ended by its time, one past `max_rows` refused, a path past its bound refused |
| nesting without end, a query of megabytes | groups, expressions and paths nested at most 256 deep, a path of at most 1,000 steps, at most 10,000 triple patterns, a query of at most 1 MiB | 100,000 nested groups, an expression nested 100,000 deep, a path of 100,000 steps, 20,000 triple patterns: refused |
| a huge VALUES | read in one pass, its rows a step's | 100,000 rows answered in less than 5 s |
| a regular expression that backtracks without end (ReDoS) | XPath's regular expressions run by a Pike VM: every thread advances together, so a match takes at most (text) x (pattern) steps; back-references refused | `(a+)+$` on 5,000 `a`s and a `!`: false, in milliseconds |
| an update of a whole graph past what a group may hold | at most 1,000,000 changes a request (`max_changes`), else refused whole, nothing written | a `DELETE` of 1,000 triples past a bound of 500 refused, nothing written |
| an update that fails half way | worked out on a fork, written as one group: all or nothing | a `CREATE GRAPH` that exists after an `INSERT DATA`: neither written |
| SPARQL injection | typed parameters: a `VALUES` at the head of the `WHERE`, never text pasted | a value that, pasted, makes the filter always true: as a parameter, no row |
| a graph or a property one may not read | not in the dataset the reader sees | `test/sparql_unit.ml` and `test/sparql_http.sh` (a token that reads the default graph only) |
| SERVICE reaching inside the network (SSRF), LOAD reading the server's files | both off; SERVICE only to the endpoints of `[sparql] service` (by curl: bounded time and size, no redirect) | SERVICE and LOAD refused by default |
| a flood of requests | `rate` a token, `max_connections`, `max_body`, a request's head within 30 s and 64 KiB | `test/sparql_http.sh`: 150 of a burst of 200 refused with 429, another token not slowed |
| SPARQL's engine changed between its writing and its load | its bytes are the command's own (its read-only data), written into a memfd sealed against any write, growth or shrink before it is loaded (Linux); elsewhere a file of mode 0600 that mkstemp made, removed once loaded | `test/sparql_http.sh`: the server with `[sparql]` maps the sealed memfd, a command that asks nothing of SPARQL never loads it |

## Limits

- **Lexical forms**: a literal is held by its value, so a non-canonical lexical form comes back canonical (above).
- **A basic graph pattern of more than 256 choices of properties** (a predicate's texts in hundreds of languages,
  each its property, with no `FILTER(lang(?x) = "...")` to choose one) is read a pattern at a time, by index lookups
  from each solution, not as Cepheus questions: the same rows, more slowly (Wikidata's 583,203 labels in every
  language: 5.8 s).
- **From a program off the server's machine**, Cesia's `Sparql` answers Code `remote`: SPARQL reads where the
  database is read in the program (a fork, the server's machine); elsewhere, the HTTP endpoint.
- **Time travel** (`--at-group`) replays the journal from its start: its time grows with the journal.
- **Each step's answer is held whole** in memory (bounded by `max_rows`); answers are not yet streamed from the
  engine to the network as they come. A query whose connection closes stops at its next check (its Cepheus questions
  look every 10 ms).
- **Entailment regimes** of SPARQL 1.1 (RDFS, OWL Direct Semantics) are not offered as such: the closure of OWL 2 RL,
  when the database reasons, is what every query sees.
- **Utilities**: the plan (`--explain`) and the time travel (`--at-group`) are the command's; no function of Cepheus'
  own inside queries yet (a file's metadata from the vault, the group that wrote a fact).

## References

- SPARQL 1.1 Query Language; SPARQL 1.1 Update; SPARQL 1.1 Protocol; SPARQL 1.1 Query Results JSON Format; SPARQL
  Query Results XML Format (Second Edition); SPARQL 1.1 Query Results CSV and TSV Formats; SPARQL 1.1 Federated Query
  (W3C Recommendations, 2013). XQuery and XPath Functions and Operators 3.1 (W3C Recommendation, 2017) for the
  functions, casts and regular expressions; XML Schema 1.1 Part 2: Datatypes (2012).
- Pérez, Arenas, Gutierrez, "Semantics and complexity of SPARQL" (ACM TODS 34(3), 2009): the semantics of the
  algebra, OPTIONAL's.
- Ngo, Porat, Ré, Rudra, "Worst-case optimal join algorithms" (PODS 2012) and Ngo, Ré, Rudra, "Skew strikes back"
  (SIGMOD Record 2013): Generic Join, which answers a basic graph pattern.
- R. Cox, "Regular Expression Matching: the Virtual Machine Approach" (2009), after R. Pike's: the Pike VM.
- Bizer, Schultz, "The Berlin SPARQL Benchmark" (International Journal on Semantic Web and Information Systems 5(2), 2009).
- Guo, Pan, Heflin, "LUBM: a benchmark for OWL knowledge base systems" (Journal of Web Semantics 3, 2005).
- The W3C's test suites: github.com/w3c/rdf-tests (sparql/sparql11, sparql/sparql10).
- Oxigraph (oxigraph.org, 0.5.13), Apache Jena TDB2 (jena.apache.org, 6.3.0): the giants measured.
