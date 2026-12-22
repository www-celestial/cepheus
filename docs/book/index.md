# Cepheus documentation

Read in this order to learn Cepheus; jump to the reference pages when you need an exact answer.

**Start**
- [Quick start](quickstart.md): build Cepheus, start a server, and run a first Cesia program that writes and asks, in
  about ten minutes.
- [Basics](basics.md): the simplest things one at a time, in Cesia on a fork with no server: a kind and its fields,
  `Insert`, `Get`, `Update`, `Delete`, `Find` with a `Where`, a link between two kinds, `Write` for several at once,
  then the one line that changes for a server.
- [Production](production.md): a systemd service, nightly backups and a restore drill, what to watch in the status
  and the log (the times of questions and writes, the slow ones, Prometheus), upgrades, and what to do after a crash or a power loss.
- [A real app](app.md): invoices and clients in Cesia, step by step from `cesia new` to production: lists in pages,
  search as one types, a live dashboard, users with an accountant's token that reads invoices only, a rule and a
  constraint, CSV export and tests in Firefox.
- [Changing your data](changes.md): rename a field, change its type, drop it, or alter a link, while the database
  serves, from Cesia and the command line; what a program that still has the old schema sees.
- [Tutorials](tutorials.md): business problems solved step by step: invoice numbers with no
  gap, a job queue where each job is taken once, test data that leaves nothing, pages that never skip a row, clients
  with no invoice this year, `In` and `Or`, a stock that never goes below zero, invoices paid late and ranges of
  floats, clients with their phone if they have one, a client with invoices kept, a monthly report in the company's
  time zone, the median of payment delays and the products of each invoice.

**Learn**
1. [Concepts](concepts.md): facts and the entity–attribute–value model, the schema, groups (transactions), views,
   isolation exactly, questions, forks, databases.
2. [The server](server.md): `cepheus serve`, cluster.toml, tokens and rights, the wire protocol, sessions (writes
   applied once, G14), local reads in a program's own memory (linearizable, G15), rights (G16), a replica, a cluster
   of three with Raft.
3. [Cepheus from Cesia](cesia.md): the API, a Cesia native package: `Connect`, kinds and their values, `Insert`,
   `Get`, `Update`, `Write` with `Expect` and `Incr`, questions with `Find`, rules, files, deleting and erasing,
   changes of the schema, forks for tests, local reads, many fibers on one connection, kinds declared on a running
   database, a fact's proof (`Why`), the history (past views, `Revert`, `Restore`), RDF documents and modules, its
   errors.
4. [Testing](testing.md): forks for an application's tests.
5. [Rules](rules.md): Datalog rules kept by the writer — derived facts, semi-naive evaluation, Backward/Forward for
   retractions, constraints, the budget, OWL 2 RL, rules with formulas (`Bind`, `Test`, `Over`).
6. [The EL reasoner](reasoner.md): OWL 2 EL, the profile of the medical ontologies, by ELK's consequence-based
   calculus on several domains — classification, consistency, realisation, a justification for every answer,
   kept up to date at every group as derived facts; from Cesia, and rules that read its facts.
7. [The file vault](vault.md): files kept in the database: chunks cut by their content (FastCDC), named by a keyed
   BLAKE2b and stored once, compressed (LZ4 warm, Zstandard cold), sealed (AEGIS-256) under their owner's key, read by
   ranges and checked at every read; erasing an owner; what a copy lacks, by Merkle trees.
8. [RDF and ontologies](rdf.md): the files the world publishes (N-Triples, N-Quads, Turtle, TriG, RDF/XML, JSON-LD)
   loaded streaming and resumable, an ontology reasoned on by OWL 2 RL, a database written back as RDF; the exact
   mapping and the W3C's test suites; Protégé's functional syntax and OWL/XML, read and written; modules.
9. [SPARQL](sparql.md): SPARQL 1.1 Query and Update over a database's RDF, one engine and one store (a basic graph
   pattern is Cepheus questions, an update one group), from Cesia, the command line and HTTP; the W3C's suites
   feature by feature, rights and limits.
10. [Formulas](formulas.md): the spreadsheet's language in questions and rules, OpenFormula's and Excel's 387
   functions: a total that follows its lines, an error kept beside its line, a regular expression that never
   backtracks; the catalog.

**Reference**
- [Errors](errors.md): every message, where it comes from, what it means, what to do.
- [Limits and defaults](limits.md): every bound and default value, and where it is set.
- [Guarantees](guarantees.md): G1 to G25 (G14 to G16 the server's, G17 to G20 the rules', G21 live questions', G22 to
  G24 the vault's, G25 the erasure of facts), under which faults, and their exact conditions.
- [Operations](operations.md): files, opening and recovery, damage and disk errors, backup, verification, memory, disk
  space, tools.
- [Under the hood](architecture.md): how the engine is built: the journal and group commit, recovery, the runs and
  their merges, the cache, one writer, how a question is answered.
- [References](references.md): every work cited, with what Cepheus took from it.
- [Glossary](glossary.md): every term, in plain words, with its page.

Every Cesia program shown in these pages, the quick start's excepted, is run by `test/cesia.sh`, against a test server
or on a fork, and its output checked against the one shown under it.
