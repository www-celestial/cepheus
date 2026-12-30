# Changelog

## 0.2.0 (2026-12-30)

The files on the disk and the names of 0.1.0 stay. A server and a program of the two versions speak to each other, and what
needs the newer server says so.

- **Knowledge**: the EL reasoner from Cesia, OWL 2 read and written as Protégé saves it, rules that compute, and `Why`, which gives the
  proof of a fact.
- **Formulas**: the functions of a spreadsheet, in questions and in rules, with exact money and dates.
- **The history**: a database as it was, `Revert`, `Restore`, and `Suppose`, a view of what would be.
- **Many databases on one server**: rights on a prefix of names, idle ones closed by themselves, links from one to another.
- **Faster and safer**: large writes beside open watches, SPARQL whose memory is bounded, and the repair of faults on a full or failing disk
  that could lose a confirmed write or keep a database closed.

### Fixed and added

- A SPARQL query could take all the memory of the program that asked it, within its `timeout` and the 1,000,000
  solutions of a step: 745 MB for the pairs of 2,000 names. `cepheus.Sparql(..., memory = bytes)` bounds what a query
  takes, its rows and its texts counted as they are made; past it, an `Err` of Code `too_large`. Without it nothing
  changes but this: the rows of a step are counted as they are made, by every domain together, and a `timeout` holds
  in every function, join, sort and path, where a regular expression or a `MINUS` went past it.
- A program that declared a new property in a database of many rules waited one refused write and one reading of the
  schema for each rule: 14 s beside 862 rules. The numbers that the rules hold are now asked in one question, by the
  program's side alone: neither the server, the protocol nor the files change.
- A view without many things (`Suppose(without = ...)`), in a database with the reasoner on, asked one question of each
  thing again for each of its facts: without 5,000 things of 25 facts, it is made in 440 ms instead of 750, the same view.
- A SPARQL update that made many new things took a time that grew with their square: `INSERT DATA` of 5,000 things took
  300 ms. The things a group made are now found in a table.
- A write of many things was slow beside a `Watch` whose question has a `Not`, an `Or`, an `In` or an `Optional`: the
  question was compiled and asked again for each fact written. With 19 such watches, a write of 24,000 facts took
  3.5 s and more in the program that watches; the values are now asked together, 256 at a time, and it takes 0.2 s.
- A regular expression that repeats an empty group (`(?:(?:){100000}){100000}`) never ended, in SPARQL and in formulas.
- The first answer of a `Watch` could miss a write already answered, for about the time of an fsync: when another watch
  of the database was open at the server, or when the program already watched the same question. A program that read a
  person's rights from it could act on rights just taken away. It now holds every write answered before it was asked,
  whoever wrote it. Both the server and the plugin change; nothing changes in the files, the protocol or a program.
- The history asked again and again (`Groups`, `History`) took a server's memory up to four times what it holds: 1 GB
  after 500 questions on a database of 200 KB of journal. What a scan leaves is now freed past 64 MB, as a past view's.

For a server of many databases, one a tenant of an app (Centauri's `APP_TENANT_DATABASES=own`):

- A token's rights on every database of a name prefix: `cepheus token add app --database 't-*=write'`.
- `[storage] idle_close = N`: a database on the disk that no connection holds and that nobody used for N seconds is
  closed, and opens again at its next connection; `cepheus db list` says `closed`, and `cepheus backup` copies it too.
- Links that name a thing of another database: `Connect(..., outside = true)` and `Fork(..., outside = true)` let a
  link without `to` hold the number of a thing of another database, as a tenant's database holds those of its
  accounts (protocol 15).
- `cepheus.ListDatabases(db)` in Cesia: each database of the server, open and closed, with its state, last use, size
  and last backup, as `cepheus db list --details` gives them, for a token of an admin.

For Celestial's knowledge tool:

- `Declare(items, db)` declares kinds on a running database; `Schema(db)` tells how many of the 65,535 numbers are
  free.
- `Predicate(iri, field)`, `Thing(iri, db)` and `IriOf(thing, db)`: a program writes the facts a loaded RDF document
  would hold; `Migrate(field, fn, from = old)` changes an attribute's type into another property.
- `use cesia/cepheus/dl`: `Define(dl.El(), db)` turns on the EL reasoner from Cesia; its plugin loads at the first
  use. `dl.Inputs` holds `owl/Reflexive` and `owl/HasSelf`; `owl.Vocabulary` keeps its fields of 0.1.0.
- Rules may read the EL reasoner's facts (`dl/Type`, `dl/SubClassOf`…); a rule that would feed the reasoner back is
  refused with its cycle.
- `owl.Mapping()` gives a loaded document's restrictions, domains and characteristics to the rules and the reasoner;
  `Undefine(names, db)` removes rules.
- `Suppose(db, without = things)`: a view in which nothing is said of these things; `outside = [fields]` keeps the links
  that hold the numbers of another database's things.
- The EL reasoner reads an individual whose type is an intersection or `owl:Nothing`, which it refused or passed over. A
  database that already holds one of type `owl:Nothing` is found inconsistent once its facts are
  checked (below).
- The facts the rules give are, after every group, exactly what they give from what is told. Before, a group that
  removed a rule, took a class of same things apart (a retraction beside a key or a functional property) or removed the
  last rule that makes things the same could leave facts without a proof, or miss some; and a value written over one
  that a rule still gave left a property of one value with two. After such a removal the facts that depend on it are now
  derived again, instead of retracted one by one.
- A database whose derived facts an engine before this one wrote is checked by itself at its first open, beside the
  reads and the writes: they are derived again from what is told, and what was wrong is corrected in one group. It
  serves meanwhile, and `Cepheus.notes` and the server's log say what was corrected, once it is on the disk. On a disk
  without the room for it nothing is written, the database serves and takes writes as before, `cepheus status` says how
  many bytes are needed, and it is corrected once they are there. `cepheus derive DIR [--check]` does
  it by hand, `cepheus verify` says which engine's facts a database holds. An older engine opens such a database as
  before.
- A rule that names a thing the same as another, as a class of several, is refused where it is defined: it was taken,
  and a later write or view was refused for it.
- What is accepted no longer depends on the order of the writes where rules make things the same: a one-valued link that
  holds one of a class accepts another of it, and reads as the class's representative, once; things of a class hold a
  unique value as one. It was « a second value » or not according to which was the representative. A retraction that
  leaves two values where there was one is refused, naming the thing, the property and both.
- What names a class expression is a fact a program wrote about it, never one a rule gives: a rule that marked every
  class made the expressions named classes. `Unnamed(fields, db)`: the facts of these fields name nothing.
- A view of `Suppose` is no longer refused when, without some things, a rule gives a property of one value a second one:
  the written value stays, and the rules give none there.
- `Suppose` on a view of `Suppose` or `At`, at a server as on a fork. A fork refuses what a server refuses on a view,
  with the same error: `Declare`, `Unnamed`, `Locale`, `FormulaSteps`, `Groups`, `History`, `At`, `Revert`, `Restore`, `Fork`.
- Opening a view, and a write in one, take a question's time at most (`question_timeout`), and stop when their
  connection closes.
- A rule that makes things the same costs in proportion to the facts, where it cost the square of the things joined
  (10 s for 60,000 things, 1 s now); so does a view that takes a class of same things apart.
- The EL reasoner sees at once a triple of a cardinality written or removed alone, and the last individual of a class
  expression that goes; it reads an individual whose type is a cardinality used on the left of an axiom, which it
  refused. A class expression that contains itself is read as one class, where the write that made it never ended.
- `Why(fact, db)`: the proof of a fact, from a fork or a server (protocol 16); what a token may not read comes back
  hidden.
- Expressions: an OpenFormula evaluator with typed errors, exact money, dates, arrays, `LET` and `LAMBDA` (plugin
  `cepheus_formula`).
- Formula functions: maths, logic and information, as OpenFormula and Excel define them.
- Formula functions: text and dates, in the database's zone and in English or French.
- Formula functions `REGEXTEST`, `REGEXEXTRACT` and `REGEXREPLACE`, on SPARQL's regex engine, now one unit in the core
  (linear time whatever the pattern).
- Formula functions: statistics, lookups and Excel's dynamic arrays (`FILTER`, `SORT`, `UNIQUE`, `SEQUENCE`, `MAP`,
  `REDUCE`…).
- Formula functions: finance (`PMT`, `NPV`, `IRR`, `XIRR`, `RATE`…).
- The pairs of `owl:AllDifferent`, `owl:AllDisjointClasses` and `owl:AllDisjointProperties` are written in groups of
  100,000 and counted against 1,000,000 a load (from Cesia or at the server); an axiom past it is named, not reasoned. The members
  of a list that several axioms name count the same way when they are read again, in groups bounded alike.
- `Why` stops its proof at `limit` nodes and 8 MiB of facts (the premises left one `{More: n}`), proves a fact met
  twice once, hides equalities from a token that may not read `cepheus/same`, and is refused on a server below
  protocol 16 from Cesia too.
- `Revert` and `Restore` at a server refuse (`denied`) a token with rights per kind whose groups or things hold a
  fact it may not read, before anything is computed; the views of a server hold 4,000,000 changes in all and a
  `Suppose` view 1,000,000 (`too_large` past them).
- RDF loads are bounded: at a server a term at 16 MiB and a child of an XML root at 16 MiB (the command and the
  OCaml library read them whatever their size, as 0.1.0 did), a statement cut inside flushed at
  1,000,000 triples, two loads a connection at a server; a load's digest is checked against the bytes the server
  hashes (a document that does not give it is refused, what it wrote taken back); an error's column no longer reads
  a long line again at each element.
- At a server, a dump in the functional syntax or OWL/XML and a module read 1,000,000 triples at most
  (`too_large` past them), a module without `data` reads no individual's facts, and the replies of a load and of
  `Loads` come in parts of about a MiB.
- In a formula, what a `LAMBDA` computes from none of its parameters is computed once: `MAP(col, LAMBDA(x, x / SUM(col)))`
  costs one `SUM`. What holds a volatile function is still made again at each turn.
- `FormulaSteps(db, steps)`: the steps a formula may take in a database, 1 to 10,000,000 (1,000,000 without it); past
  them its value is `#CALC!`.
- A write, a question or a watch whose message passes 16 MiB is refused at once, `too_large` with its size and the limit,
  and the connection goes on: the clients sent it again without end, at full speed, and no answer came. The server
  answers it too, to a client of 0.1.0. A request whose connection breaks at each try ends `unreachable` after 30 s, tried
  after growing pauses.
- A group of 20,000 operations or more no longer waits for the merge that runs beside it, nor makes every other write
  wait: it is written into the delta as any other, in the order it came. Past 100,000 changes since that merge started,
  or its share of the memory, it waits as before: a load of large groups is still merged at once, each in turn.
- The server's memory stays bounded while long texts are edited: a merge starts once the texts written since the last
  one hold 64 MiB (a sixteenth of the memory limit when less), the writes wait for a merge that falls too far
  behind (a quarter of a small memory limit), the memory it frees goes back to the system, the recent changes a watch resumes from hold a long text by its
  hash, and a connection's requests in flight hold 16 MiB at most. An erasure is
  still compacted after 200,000 changes merged at most, or `erase_within`; the merges that a few long texts bring before
  that do not compact it, nor, as before, the loads of large groups merged at once.
- A text of several pages written again once it is in a run was compared from its start again for each of its pages that
  the cache did not hold: 15 s for 14 MB, and without end where the cache was smaller than the text. Each page is read
  once.
- `Migrate(..., from = ...)` is refused at a server below protocol 16, which would lose the converted values; every
  other change of the schema runs again at a server of 0.1.0 (its schema was read with a property it does not know).
- `LOG` is exact on the powers of its base (`LOG(1000)` and `LOG(125, 5)` are 3), no formula gives `-0`, and `DAYS360` counts
  two last days of February as the 30th.
- A rule or a watch that calls a volatile function in lower case, through LET or LAMBDA, or passes it by name is
  refused as the upper-case call is.
- `Predicate` refuses the links of `rdf:type`, `rdfs:subClassOf` and the other IRIs a load puts on `owl.Vocabulary`'s
  fields, and names the field to write with.
- `Predicate`, `Thing` and `IriOf` work at a database read at the server (a Raft cluster, another machine, a token of
  rights per kind); `Declare` sets up RDF's vocabulary before it declares, and a refused `Connect` closes its
  connection.
- `Migrate(..., from = ...)` retracts the old property's facts a batch a group after its switch, so that a large
  property no longer passes a server's frame; a value written to it meanwhile is moved to the new one, whose values stay.
- The rules above the EL reasoner are found in time linear in the rules and kept per rule set: two databases written
  in turn no longer find them again at each write.
- Texts in formulas compare in the order of the Unicode Collation Algorithm on CLDR's root collation, without case:
  `"écran"` before `"zoo"` (`<`, `SORT`, `MATCH`, `UNIQUE`, `COUNTIF`'s criteria).
- A fork keeps its groups for its history from its first history request or RDF load on: its plain writes keep
  nothing.
- In a Suppose view at a server, a new version of a load made in the view is refused, not read from the database's
  groups of the same numbers.
- A fact several loaded documents state stays while one still states it: a new version without it, or the revert of
  a load's groups, takes it away only with the last.
- A member named twice in `owl:AllDifferent` or `owl:AllDisjointClasses` is different from (disjoint with) itself, as
  OWL 2's Direct Semantics reads the list: `AllDisjointClasses(:A :B :A)` makes `:A` empty; a document that named one
  twice by mistake loads otherwise than before.
- Dates in formulas: `DATE`, `EDATE` and `EOMONTH` give `#NUM!` past the year 9999; `EUROCONVERT` knows `BGN`.
- A formula charges its real work to its budget before doing it (a loop's turns, an array's cells, 64 bytes of text a
  step, a regex's threads, the cells its functions read, a sort's comparisons, a collation's bytes): a hostile argument ends at `#CALC!`, `#NUM!` or `#VALUE!`, never an exception.
- Rules compute: `Bind`, `Test` and `Optional` in a rule's Where; errors go to the rule's `Errors` property and never
  refuse a write; recursion through a function is refused with its path.
- `Over(x, lambda)` in a rule's Then: any formula of a group's values (median, rollups).
- `Locale(db, zone, language)`; `TODAY()` in rules moves at the database's local midnight.
- `use cesia/cepheus/formula`: Bind, Test and Over in rules and questions, the function catalog, and Evaluate for a
  preview (protocol 16).
- The history: a database as it was at a past group, its groups read by author, reason, time and thing, and the
  operations that revert a group or restore a thing.
- `Groups`, `History`, `At`, `Revert`, `Restore` and `Suppose` from Cesia, on forks and servers (protocol 16).
- `Load` and `Dump` from Cesia, at the server too, resumable; `Loads(db)` keeps each document's name, version and
  `owl:imports`; `replaces` reloads a new version as a diff (protocol 16).
- OWL 2 Functional-Style Syntax is read (`cepheus load x.ofn`, `Load(…, "functional", db)`), through the W3C mapping
  to triples.
- OWL/XML is read too: a Protégé file loads as it is (`.owx`, and a `.owl` file or the format `"owl"` read in the
  syntax its first 4 KiB show: OWL/XML, functional, else RDF/XML).
- A database's OWL axioms are read back from its triples and written in Functional-Style Syntax (`cepheus dump
  --format ofn`, `Dump(…, "functional", db)`); a class or property no axiom declares is declared by its use.
- `Dump(…, "owlxml", db)` and `cepheus dump --format owx` write OWL/XML, as Protégé saves it.
- `Module(signature, db)`: the piece of a database's axioms and rules that a set of types needs (its ⊥-module), in
  Turtle for a template (protocol 16).
- The book: formulas, the history, Protégé's formats and modules, in English and in French.

Fixed:

- A rule with a Not kept giving its fact when two of the facts it read, which no rule gives, were retracted in one
  group.
- A rule with a Not missed its fact when a group asserted again a fact it read (retracted, or replaced, then put back)
  and added another it read.
- The EL reasoner took one restriction it does not read (a data `owl:hasValue`, a cardinality) written under two
  blank node labels in Turtle or N-Triples for two classes.
- A database with a searchable property could stop at a merge, a compaction or a question and then no longer open
  (`Fatal error: exception Cepheus__Codec.Short`), in 0.1.0 too: more than about 100 things evenly numbered that hold
  one same word make a list of the search index so short that its reading took it for damage. Nothing was lost. With
  such a database, install this version and start it: it opens as it is, and the erasures that waited are compacted at
  that start. Nothing to repair, restore or convert; 0.1.0 would stop on it again.
- `cepheus compact`, `Snapshot`, a write or a change of the rules waited for ever when the writer met a fault nobody
  expected: each is answered with the error, and what was confirmed stays. The run a failed merge was writing is closed
  and removed.
- On a server, a failed fsync at the start of a compaction or of a new journal segment could lose confirmed writes at a
  later power loss: the next checkpoint succeeded, and the commit buffer dropped its copy of them. The journal takes
  nothing more after it, until the database is opened again.
- A database opens on a full disk: a merge or a compaction of erasures that its open cannot write waits, and stderr
  says so, instead of keeping it closed. What a failed write left half made gives its room back.
- The same for a damaged list of erasures on a full disk or beside a torn journal, and for a fault nobody expected in a
  merge of the replay. An open that fails gives its lock back, so that the same process may try again.
- The vault key of an erased thing could stay in place when the server died just after the erasure was confirmed: the
  next start compacted the erasure and forgot the key. A start now destroys it first, and an erasure stays recorded
  (`DIR/erasures`) until its key is gone: also when the vault could not be opened, and after `cepheus erase` or
  `cepheus compact` on a database with a vault, which have no master key. A key that 0.1.0 left so is not found by
  this: if a server died at that moment, `cepheus.Erase(thing, db)`, without `kind`, destroys it.
- An erasure destroys only the keys that existed when it was applied. A thing erased in one kind, or erased and written
  again, may own its first file after: its key is newer than the erasure, and stays however often the erasure is told
  again (at its compaction, at a start, on a replica or a Raft member). Each key now carries the group its database was
  at when it was made, in its entry of `DIR/vault/keys`; 0.1.0 reads such a file as any other, and the other way round.
  The keys 0.1.0 made take a date at the first start. If an erasure was waiting at that moment, nothing says which came
  first: the key stays, and the log names the thing. A Raft member whose log ends with an erasure not applied yet, or a
  replica behind its primary, keeps that doubt on the disk until the erasure is applied.
- A start no longer opens the vault when no erasure waits: with 1,000,000 owners of files, it took 3 to 6 s to be ready.
  It reads the end of the vault's keys' file only. The first start on a vault that 0.1.0 wrote dates its keys, once
  (12 s with 1,000,000 owners).
- A disk full while the vault's keys' file was written again stopped the vault until a restart. The vault goes on, and
  writes the file once there is room.
- A replica copies a file put after its owner's erasure when both reach it in one frame; it left the file out.
- A file confirmed after a restart could be lost: a server killed while it wrote the vault's keys' file again, started
  again, took a file whose owner was new, and lost its key at a power loss. The start now forces the vault's folder.
- A file put takes a buffer of its size, from 16 KiB up to 4 MiB, instead of 4 MiB for each.
- A `vault.key` that the server may not read no longer stops its start when an erasure waits: the log says why, and the
  erasure stays recorded.
- A search that meets a list of the index that does not read answers from the texts instead of failing: right, slower,
  and said once in the log. The next full merge makes the index again from the texts; until then every search of that
  property reads the texts. A merge copies the lists without reading them, as before: a list that does not read is
  found by the first search that needs it, after a merge, a restart or on a replica alike, or by `cepheus compact DIR`,
  which reads them all.
- A list of a search index made to claim more entries or positions than it holds is refused before memory is taken for
  them.

## 0.1.0 (2026-12-10)

The first version. From it on, nothing that works may break: the names of the OCaml library above its internals and
of the Cesia packages `cepheus` and `owl`, the wire protocol, the files on the disk, the commands and `cluster.toml`
stay as they are, or a later version reads and speaks both the old and the new.

- **Facts kept for ever**: each write a group of facts, all or nothing, with who made it and why; a reader sees one
  exact state, never half a write.
- **Questions** from Cesia or OCaml, Datalog rules whose facts stay up to date, full-text search, RDF and SPARQL, and a
  vault for files.
- **A server** with tokens and rights, backups, a replica, and a Raft cluster whose members change while it runs.
- **From Cesia**: `cesia pkg add github.com/www-celestial/cepheus@v0.1.0 cesia/cepheus` brings the package and its
  engine, checked and locked.
- **Licence**: [FSL-1.1-ALv2](https://github.com/www-celestial/cepheus/blob/main/LICENSE). Free to use and to build
  your apps on; not to sell as Cepheus or as a service in its place. Each version is also under the Apache License 2.0
  two years after it comes out.

### Added last

- **The release**: `cesia pkg add github.com/www-celestial/cepheus@v0.1.0 cesia/cepheus` takes the Cesia package, with
  its engine, which the release holds for each release of Cesia (`[native] engines` in `cesia.toml`, the list
  `cepheus-engines.txt` with the fingerprint of each, built and tested on the tag by `.github/workflows/release.yml`).
  The package needs Cesia 1.3; the server, OCaml 5 and OpenSSL 3. Versions below v1.0.0 are experimental: an API may
  still change with what real apps teach, never a file on the disk or the wire protocol without a way to read the old.
- **A Raft cluster's members changed while it runs, and reads at any member.** `cepheus cluster add HOST:PORT
  [--wait S]`, `cepheus cluster remove NAME`, `cepheus cluster status` (an admin token; the Admin requests `cluster
  ...`; `Client.cluster_add`, `cluster_remove`, `cluster_status`, `cluster_init`; Cesia's `cepheus.ClusterAdd`,
  `ClusterRemove`, `ClusterStatus`): one server at a time (Ongaro's thesis, 4.1; joint consensus left out, as etcd's
  single-step changes), each change an entry of the log (kind 6) in force once in a server's log. A new server, made
  ready by `cepheus cluster join` (no database of its own), joins as a learner (etcd raft's learners): sent every
  entry, a copy of the databases first, counted in no majority, and promoted by the leader once a round of the log
  ends within an election timeout (thesis 4.2.1). A member removed serves nothing and says so (`raft.removed`); a
  leader removed steps down once the change is committed, handing its leadership over (thesis 4.2.2). `cluster.toml`
  stays the source at a cluster's first start; the committed members are kept in `DATA/raft/members` (forced, CRC),
  which wins over its `[[peer]]` from then on. `cepheus cluster init --config FILE` grows a running single server into
  a cluster of one (a clean stop, its databases kept with their ids, a start again as the leader; its programs
  answered `no_leader` meanwhile, so that they send again), and the others are added to it. Reads at any member:
  `Client.connect ~read:Client.Follower`, Cesia's `Connect(..., read = "follower")` or `?read=follower` (wire
  protocol 14, `Reads`, kind 18): each read waits until that member applied the leader's commit index, confirmed
  (ReadIndex, thesis 6.4), so it is linearizable. `[cluster] lease = false` confirms every read by a round of
  heartbeats instead of the leader's lease, whose safety rests on clocks within 10 % of each other (as CockroachDB's
  leases rest on a bounded offset). The peer protocol goes to 7: a member of 6 or older is taken, never sent the
  reads by index; a change of the members is refused (`version`) while a member it keeps speaks 6 or older (it would
  stop at the change's entry), and a read at a follower whose leader speaks 6 goes to the leader: upgrade every
  member first ([members changed while it runs](docs/book/server.md#members-changed-while-it-runs), [replace a
  machine without a stop](docs/book/production.md#replace-a-machine-without-a-stop)). A Raft leader's hold-back of a
  wide database from an older member is tested (`test/server_members.ml`, which also grows a server under writes,
  adds two, reads at a follower, kills the leader during an addition, and removes the leader and a follower).

- **Thing numbers past $2^{31} - 1$.** A database that makes a thing number past 2,147,483,647 becomes **wide**, once
  and for good, up to $2^{46} - 1$ (the reasoner keys a fact by thing `lsl 16` lor property in one 63-bit `int`); so
  does `cepheus widen DIR` on a database no server holds. Its meta file `DIR/cepheus` goes to format 2 (F1's two
  states, Rae et al. 2013: forced before the group's frame), its runs to format 12: each rank table in chunks of 512
  numbers that hold a thing (Roaring's containers, Chambi et al. 2016), a row block's least thing in 8 bytes, a merge
  stepping from a held thing to the next. A narrow database (every one until then) keeps its files as they were: the
  binary of main opens it, and refuses a wide one at its first read (`DIR/cepheus is not a Cepheus database file`),
  no file changed (`test/wide.sh`); this binary refuses a newer meta file or run, saying so, no file changed. The
  large groups' and the reasoner's thing arrays are 64-bit, as SQLite's rowid and Datomic's entity ids; `cepheus
  dump` and `export` step over the numbers no thing holds. Upgrade every server and the Cesia engines on its machine
  before a database passes $2^{31} - 1$ ([production](docs/book/production.md#wide-thing-numbers)). The client
  protocol is unchanged (thing ids were 64-bit integers already); the peer protocol goes to 6: a primary sends a wide
  database's frames only to a replica of 6 (an older one is refused with `version`, saying why), and a Raft leader
  sends an older member no entry while a database is wide (`test/wide.ml`, `test/wide.sh`, `test/server_wide.ml`).

- **Databases added and dropped while the server runs.** `cepheus db add NAME [--memory]`, `cepheus db drop NAME
  [--force]`, `cepheus db list` (an admin token; the Admin requests `db add|drop|list`; `Client.add_database`,
  `Client.drop_database`, `Client.databases`; Cesia's `cepheus.AddDatabase` and `cepheus.DropDatabase`), as
  PostgreSQL's `CREATE DATABASE` and `DROP DATABASE [WITH (FORCE)]`. `cluster.toml` stays the source at a start; the
  changes since are kept in the server's catalog `DATA/databases.toml` (0600, forced before the reply). A drop is
  refused (`busy`) while other connections have the database open, unless forced (they get `unknown_database`); its
  files are removed. A replica follows its primary's catalog (peer protocol 5, `Catalog`); in a Raft cluster a change
  is an entry of the log (kind 5) applied by every server in order, as etcd and CockroachDB change their ranges, and
  a copy of the databases carries the catalog; a follower sends the request on to the leader
  ([the server](docs/book/server.md#databases-added-and-dropped-while-the-server-runs)).
- **Memory databases and `Expire`.** `memory = true` in a `[[database]]`, or `cepheus db add NAME --memory`: the
  same engine on a disk held in memory, the same writes and questions, no file, no backup, no local reader, empty at
  each start (in a Raft cluster, the leader's alone, empty at a new leader). A thing's time to live (wire protocol 13,
  a Write's `expire` after its operations): `Client.expire`, `Client.write ~expire`, Cesia's `cepheus.Expire(id,
  seconds, db)` and `Insert(..., expire = seconds)`; a negative time takes it away. Gone from every answer at once
  (deleted before a request on the database: Redis's lazy expiry), swept ten times a second (Redis's active expiry);
  `invalid` on a database on the disk. `cepheus status`: `database.NAME.memory`, `.memory_bytes`, `.expiring`
  ([memory databases](docs/book/server.md#memory-databases-and-expire)). A program of protocol 13 speaks 12 to an
  older server and refuses a write with a time to live before it is sent.

- **Changing your data while the database serves**: `Rename` (one group: the property keeps its id and its facts),
  `Migrate` (another type, cardinality or unique flag: a new property filled in groups while the writes go on, a
  thing written meanwhile converted again, both readable until the switch, one group), `Drop` (retired at once, its
  facts retracted by a sweep, kept in the history) and `Alter` (unique, a link's kind and `on_delete`, `within`,
  `search`), from OCaml (`Cepheus.migrate`, `Client.migrate`), Cesia (`migrations` of `Connect` and `Fork`,
  `cepheus.Change`) and the command line (`cepheus migrate DIR rename|retype|drop|alter`). Each change does nothing
  once done, so a program gives its changes at every start; the first program makes them, the others wait for its
  lease, or take a fill over once a killed one's lapsed; a fill killed resumes from its cursor. A former name is never
  given to another property, and a program with the old schema gets `Invalid` saying what became of the name, at its
  declaration, its writes and its questions; `get` leaves a retired property out. A server sweeps retired properties
  every 10 s. Built on F1's online schema change (Rae et al., VLDB 2013), pgroll, gh-ost, Django's migrations and
  Datomic's schema alteration ([changing your data](docs/book/changes.md)). Two system properties, `cepheus/was` (13)
  and `cepheus/migration` (14): a version before them stops at the first group that uses them, and this one opens the
  database again ([formats](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/formats.md#a-group)). No protocol change: an older server refuses the changes.
- **A replica copies the vault's files.** Before it applies a frame, a replica pulls from its primary the records of
  every file the frame's groups add (`KIND/Content`, the root of the file's tree) that its vault lacks, on a
  connection of its own (peer protocol 4: `Files`, `Records`, `Key`), each record checked under its domain's key and
  its name recomputed from its bytes (`Vault.copy_file`), forced before the group: a replica never holds a fact that
  names a file it lacks (G22), `Load` gives the bytes there, its backups hold them, a promoted replica serves them. The
  primary's erasures reach it on the stream (`Erased`). `cepheus status`: `replica.files_copied`,
  `replica.files_skipped`, and `replica.files` while it waits for `vault.key`
  ([the server](docs/book/server.md#the-vaults-files-on-a-replica), [the vault](docs/book/vault.md#copies-what-a-replica-pulls-by-a-files-tree)).
  A Raft cluster's followers took the files through the log already.
- **Failover for programs.** `cepheus://srv1:7400,srv2:7400,srv3:7400/shop`: given every server's address (as
  libpq's multi-host strings), the Cesia client and the OCaml library (`Client.connect ~also`) connect to the server
  that takes writes (libpq's `target_session_attrs=read-write`) and follow it: to a Raft cluster's new leader, to a
  promoted replica. Requests not answered are sent again there, a write with its session and serial (applied once,
  G14), reads at the server that takes writes (G15), watches from their last group. The Cesia client now follows
  `not_leader` and `no_leader` as the OCaml library did. A server's `Welcome` says its place after its fields (whether
  it takes writes, where they go, the cluster's other servers), which older clients skip; a replica's `read_only`
  carries the primary's address for programs after its message, as `not_leader` does
  ([failover](docs/book/server.md#failover-what-a-program-sees), [Cesia](docs/book/cesia.md#several-servers-failover)).
  A replica is still promoted by hand: two servers cannot elect one safely; three (Raft) fail over by themselves.
- **Upgrading a primary and its replica**: copy the primary's `vault.key` beside the replica's `cluster.toml` (mode
  0600). Without it the replica waits before the first group that adds a file, and says why in `cepheus status`
  (`replica.files`) and its log. Upgrade the replica first or the primary first: a primary of peer protocol 3 sends no
  files (the replica says so once in its log), a replica of 3 is never sent them. A program that names a replica
  alone reads there and gets `read_only` for its writes, as before.
- **Erasure, for real**: `Erase (thing, kind)` (OCaml), `cepheus.Erase(thing, db, kind = K)` (Cesia),
  `cepheus erase DIR THING KIND` (the command): a `Delete` whose things (the thing, and every thing a `cascade` deletes
  with it) are erased. The group carries a marker for each (change kind 6, property 11 `cepheus/erase`); once it is
  durable the erasure is recorded (`DIR/erasures`), and at the next compaction (`Cepheus.compact`, `snapshot`, the
  first merge after it, the next open, or on a server within `[storage] erase_within` seconds, an hour by default) the
  erased facts, in every group up to the erasure's, leave the journal (sealed segments written again beside and
  renamed, every group kept with its number, time, who and why), the runs (a full merge whose dictionary drops the
  texts only they held), a replica's copy, a Raft member's journal and log, and the commit buffer. The server destroys
  the vault key of each erased thing that owns files. A view of the history replayed from a rewritten journal proves a
  fact derived from erased ones by `cepheus/erased` instead of failing. A backup taken before the compaction still
  holds them, as the docs say ([erasing](docs/book/cesia.md#erasing-a-thing-the-right-to-be-forgotten), G25).
- **Retention by kind**: `Cepheus.keep db [ ("visit", 30) ]`, Cesia's `Kind(name, fields, keep = 30)` (the fact
  `cepheus/keep`, property 12): every hour a server erases the things of the kind made more than that many days ago
  (`Cepheus.expire`), and their facts leave the disk at the compaction that follows. `cepheus compact DIR`.
- **Protocol 12**: the operation Erase (tag 6) and property 12; a program of 12 speaks 11 to an older server and
  refuses those before sending them. Databases written before open as they are (no erasure file, properties 11 and 12
  known to every version that reads them; an older version opens a database with an erasure's marker by replaying it
  as a fact of a system property it does not know: upgrade before erasing).

### The database

- **An index of two properties**: `cepheus/within` (property 9), `Cepheus.within db [ (date, client) ]`, Cesia's
  `Date(within = "Client")` (and `Int`, `Bool`, `Money`, `Link`): the things of each value of a one-valued property in
  the order of another's of their kind, kept in every run (run format 10, a section `pairs` a part; format 9 read as
  it is, the first merge writing 10) and in the recent changes, as PostgreSQL's index on `(client, date)`. "The 3
  latest invoices of each client" (`Each`, `Limit: 3`) reads 3 rows a client, a page of one client's invoices by date
  reads its page; the same rows as without it, which the questions read until every run holds the pair. `Each` takes
  each thing's client and date from the pair and asks the question only for the rest, its rows laid flat in one array
  a domain and sorted once (no buffer a group). At 245,000 invoices: the 3 latest of each client 14.0 ms (175 without
  the pair, PostgreSQL's `LATERAL` 61.3, in the same rounds), the last of each 4.87 ms (`DISTINCT ON` 141), a
  client's page 14.1 µs (an index scan 106); a write of either property 0.5 to 0.9 µs more a fact, of any other
  nothing; the run 1.9 MB larger (7.8 bytes a row), its open 7.3 to 8.6 ms, a merge about 30 ms longer (12 %). A
  database of format 9 opens and answers as before; a version before this one opens a database of format 10 by
  replaying its journal, and stops at a declared pair (it knows no property 9), nothing lost
  ([formats](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun), [tutorial
  15](docs/book/tutorials.md#15-the-latest-invoices-of-each-client-read-off-an-index-of-two-fields),
  [benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#each-over-an-index-of-two-properties-its-rows-laid-flat-2026-11-27-at-1-million-facts),
  [the pair's costs](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#an-index-of-two-properties-2026-11-26-at-1-million-facts)).
- A database of **facts**, `(thing, property, value)`: the entity–attribute–value model, Datomic's datoms. A
  property is declared once with its type (`Int`, `Float`, `Bool`, `Text`, `Date`, `Money` with 0 to 18 decimal
  digits, `Link`), and whether it takes many values or a unique one ([concepts](docs/book/concepts.md)).
- A write is a **group**: a transaction of `Add`, `Retract`, `Expect` (a value the group needs, checked against the
  state just before it: a read-then-write that another write changed meanwhile is refused) and `Incr` (a counter
  raised in the group itself, and with `into` its new value written into another fact: invoice numbers with no gap),
  applied all or nothing, with who wrote it and why. The journal keeps every group for ever
  ([groups](docs/book/concepts.md#groups-a-write-is-a-transaction)).
- One writer a database, many readers: the writes are strictly serializable, and a reader takes a **view**, the
  exact state after one group, which never changes and is read with no lock
  ([isolation](docs/book/concepts.md#isolation-exactly-what-a-reader-and-a-writer-see)).
- **Questions** of patterns joined by Generic Join, a worst-case optimal join (its time is bounded by the largest
  answer the data could give, the AGM bound, not by the sizes of the steps between); `Not`, `Or`, `In`, `Prefix` and
  ranges (of ints, dates, money, things by their ids, and floats in IEEE 754's totalOrder); `Less` and `LessOrEqual` between two variables
  (the later one sought in the sorted index from the other's value, the inequality join of Khayyat et al. 2015);
  `Optional`, SQL's `LEFT JOIN` of one property (SPARQL's `OPTIONAL`, Pérez et al. 2009: a missing cell sorts last
  both ways); `Sum`, `Count`, `Min` and `Max`; pages with `Sort`, `Limit` and `After`; **reports**: `Avg`, `Count(x)`
  (SQL's `COUNT(DISTINCT x)`), `Values` (the different values of a group, a list: `array_agg`), `Quantile` (Hyndman
  and Fan's definition 7, `percentile_cont`; definition 1 with `discrete = true`, `percentile_disc`) and its sugar
  `Median`, `Variance` and `Stddev` (of the sample, or of the population), the means and spreads from exact sums (the
  same bits whatever the order of the rows and the number of cores, a watch's too), and `Trunc` (a date's second to
  millennium in an IANA time zone, read from the system's TZif files with their POSIX rules: PostgreSQL's
  `date_trunc(unit, d, zone)`) as a key of the rows ([reports](docs/book/cesia.md#reports-avg-countx-values-quantile-variance-stddev-trunc),
  tutorials [11](docs/book/tutorials.md#11-a-monthly-report-of-sales-by-client-in-the-companys-time-zone) and
  [12](docs/book/tutorials.md#12-the-median-and-spread-of-payment-delays-the-list-of-products-of-each-invoice));
  **windows**: `Running` (a running total, a moving mean of the last n rows, a running `Min`, `Max` or `Count()`, the
  row's number), `Rank` (`rank()`, `dense_rank()`) and `Prev` (`lag`), fields of `Give` computed over the answer's rows
  in `Sort`'s order (a report's groups too: `Running(Sum(Sum(t)))`, SQL's `sum(sum(t)) OVER`), before `After` and
  `Limit` (a page's running total goes on from the page before, read by one pass over the rows before it, none
  sorted), from exact sums taken out as a frame slides and a monotone queue for `Min` and `Max` (Leis et al. 2015,
  Lemire 2006), and **`Each`** (`PARTITION BY`; `Limit` each group's: the 3 latest invoices of each client, SQL's
  `LATERAL ... LIMIT 3`, and `Limit: 1`, `DISTINCT ON`), protocol 10 (`Wire.Over`); a watch refuses them
  ([windows](docs/book/cesia.md#windows-running-rank-prev-each), tutorials
  [13](docs/book/tutorials.md#13-a-monthly-balance-with-a-running-total-the-change-from-last-month-and-a-3-month-moving-average)
  and [14](docs/book/tutorials.md#14-the-3-latest-invoices-of-each-client-the-last-one-of-each-a-leaderboard-of-clients-by-revenue))
  ([questions](docs/book/concepts.md#questions), [Less and Optional](docs/book/cesia.md#less-lessorequal-and-optional)). `find`, `ask` and `fold` take a `?timeout`, past which they give
  `Error (Timeout _)`, a constructor added to `Cepheus.error` before the first release.
- **Links that name a kind**, SQL's foreign keys: a link property names a kind (`Link(to = "client")` in Cesia,
  `link_to` in OCaml, the facts `cepheus/to` and `cepheus/delete` of its property thing), and each value it takes is a
  thing of that kind, checked by the writer on the state after each group. When a group leaves a thing with no fact of
  the kind, the links to it follow their `on_delete`: `refuse` (the default) refuses the group, naming the kind, the
  thing, one linking thing and the property; `cascade` deletes the linking thing too (cycles end); `clear` retracts the
  link. The operation **`Delete (thing, kind)`** deletes a thing of a kind, its facts of the kind retracted at the
  writer, SQL's `DELETE`; a deletion and its links stay within the group's work budget, or nothing is done
  ([deleting a thing](docs/book/cesia.md#deleting-a-thing), [tutorial 10](docs/book/tutorials.md#10-a-client-with-invoices-cannot-be-deleted-an-invoices-lines-go-with-it)).
- A **fork** is a database in the program's memory that starts as a view: written to with every check, never to the
  disk, made without a copy; the base of an application's tests and of what-if questions
  ([forks](docs/book/concepts.md#forks)).
- **Full-text search**: a text property declared searchable in a language (`cepheus/search`, property 10;
  `Cepheus.search db [ (notes, "en") ]`; Cesia's `Text(search = "fr")`; `fr`, `en` or `simple`), and the question's
  item `Match` (Cesia's `cepheus.Match(x, fields, "query", score)`), which binds the things whose fields match and
  their BM25 score (BM25F over several fields, each with its weight), so that `Sort` by the score, `Limit`, `After`, a
  filter, a facet (`Count` by any property), `Not`, `Or` join it as any pattern. The query: words (all of them), `"a
  phrase"`, `a OR b`, `-word`, `prefix*`, `word~` (a misspelt word, 1 or 2 edits by a Levenshtein automaton over the
  dictionary), with caps on clauses and expansions and the question's timeout. The analyzer: Unicode 16.0 word
  boundaries (UAX #29), case folded, NFKC, accents folded with the text kept as it was for the highlights, French
  elisions, stop words, the Snowball stemmers of French and English (Porter 2); `Snippet` marks the matched words in
  the best window of a text. The index lives in the runs (run format 11, a section `search` a part: each term's
  things, frequencies and positions, compressed in blocks of 128), merged as the facts are, so that a search at any
  view is exact (counts and scores of that view: time travel); a view whose runs lack it reads the facts instead, the
  same rows. Protocol 11 carries `Match`; a reader allowed some kinds only searches the fields of those. On 2 million
  Wikipedia passages: loaded in 538 s and merged in 178 s, 2.2 GB on disk (Tantivy and Lucene: 83 and 101 s). A
  searchable write (a title of 6 words and a text of 60) costs 429 µs of CPU against a plain one's 19.7 (a fork in
  memory, 11 rounds alternated: the analysis 67 µs of it, the rest the delta's entries of its terms); a durable write,
  forced to the disk, 6.3 ms against 5.1 (p 0.19). A load of the 2 million passages peaks at 1.65 GB in a 3 GB
  container. A database of format 10 opens as before; a version before this one opens a database of format 11 by
  replaying its journal and stops at the declaration (it knows no property 10), nothing lost ([tutorial
  16](docs/book/tutorials.md#16-search-the-invoices-notes-and-the-clients-names-ranked-with-highlights-and-facets),
  [Match](docs/book/cesia.md#match-search-ranked), [formats](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/formats.md),
  [benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#full-text-search-2026-12-02-on-2-million-passages)).
- **The cache's default room** is 1 GiB or an eighth of the memory the process may use when that is less (its control
  groups' `memory.max`, the machine's memory), decided when the first page needs room: a process in a small container
  keeps its cache and the collector's room on it under its limit. `set_cache` and `[storage] cache` set it as before.
  Its few files of `/proc` and `/sys` (7 in a systemd scope) are read 1 KiB at a time into a buffer of their size: a
  channel's 64 KiB buffers would have stayed resident, 272 KB, 1 % of a reader's memory.
- **Full-text search's code is a plugin**, `cepheus_search` (the analyzer with its Unicode tables and stemmers, the
  entries' coding, the index's reading and its build at a merge, the queries, the highlights), loaded at its first
  use: the first group that writes a searchable property, the first merge of one, the first Match or `snippet`. The
  `cepheus` command carries it inside its own file (no file to install beside it); a program that never searches maps
  none of it, and the command stays under the 65,536 frame descriptors past which every start of an OCaml program
  costs 0.7 ms more (53,898, with the reasoner and SPARQL carried as well, against 60,503 before: the core's share of
  search, a searchable property's declaration, the delta's entries, the Match of a question, the wire, the plugin's
  loader, and the cache's default room, adds 989; the server library's own inlining, below, takes 7,594 away). Each plugin's memfd stays open while the process lives, so that two plugins
  loaded one after the other are two files to the runtime's loader (it knows a library by its name: a memfd closed
  once loaded gave its /proc/self/fd/N to the next one, refused then as the one already loaded). An OCaml program
  links `cepheus_plugins` to carry it, or `cepheus_search` and calls `Cepheus_search.Search.install ()`; one that has
  it neither way refuses those with `Invalid`, saying why, and its client sends its Matches to the server. Its load:
  1.1 ms and 0.95 MB of resident memory, once a process (11 runs) ([the API](docs/book/cesia.md#match-search-ranked),
  [internals](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/internals.md#full-text-search-analyze-postings-sread-sbuild-search-the-plugin-cepheus_search)).
  Cesia's engine holds none of it on Linux (Cesia reads and fingerprints the whole engine at each program's first
  call): it carries the plugin's digest, and the plugin is the file `native/cepheus_search-TAG.cmxs` beside it, read
  at the first search, checked against that digest, loaded from memory. A program's first call takes 21.0 ms against
  22.7 before (7.5 % less, p 0.036, 21 runs each alternated, THP off, Cesia cf50cea2), its peak memory 14.6 MB against
  15.3: Cesia reads and fingerprints the engine's every byte at each program's first call, and the engine is 5.10 MB
  against 5.32 (search's share of the core, the declarations, Match, the delta's entries and the plugin's loader, adds
  0.15 MB; the server library's own inlining, below, takes 0.37 MB away). A release publishes the plugin beside each
  engine, built and tested with it (`cepheus_search-TAG.cmxs`, listed in `cepheus_search-engines.txt`), and `cesia pkg
  add` brings it with the engine and locks it, each install keeping it: `plugins = ["cepheus_search"]` in `[native]`,
  which asks for Cesia 1.3 (`cesia` of `[project]`). A program without it sends its Matches to the server
  ([Cesia](docs/book/cesia.md#match-search-ranked), [quickstart](docs/book/quickstart.md)).
- **The command's start** keeps 2.4 MB less resident (10.7 MB against 13.1, 19 % less) and takes 11.7 ms against
  12.7 (8 % less; 21 runs each alternated, THP off): the units' initialisations, which every start runs, sit side by
  side at the head of its code (`-function-sections`, `bin/order.ld` where the linker takes it: GNU ld 2.43 and
  later), where they were spread over its 6 MB of code, each bringing in the 64 KB around it; and the server library's
  code is smaller (below).
- **The server library with the compiler's own inlining**, not `-inline 200` (`server/dune`): Cesia's engine links
  its client side, and each copy that `-inline 200` made of it was bytes that Cesia fingerprints, maps and relocates at
  every program's first call (the engine 0.37 MB smaller, the command 7,594 frame descriptors fewer). The server's
  requests take the same time: through the Unix socket, a server on 1 M facts, 11 rounds alternated, a round trip
  9.55 µs against 9.27, a point read 10.2 against 10.3, Q3 418 µs against 430, Q4 6.36 ms against 6.31 (p 0.26 or
  more). The core keeps `-inline 200`: there its copies are the read path itself (Store, Snapshot, Query, Top; with
  the compiler's own inlining the core was 1.6 MB smaller and a question's steps 2 to 16 % slower: Closure, OCaml's
  inliner without flambda, inlines a module's small helpers where `-inline` says, which no `[@inline]` reaches).
- On the disk: a journal (a write-ahead log: every group is written and forced there before it is confirmed), and
  runs, the sorted files of a log-structured merge tree in levels, each page checked by its CRC-32C at every read
  ([how it works](docs/book/architecture.md), [file formats](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/formats.md)).

### What it promises

- 24 guarantees, each with its exact conditions, its proof and the test that checks it
  ([guarantees](docs/book/guarantees.md)): a confirmed group survives a crash of the process and a power loss (G1); a
  group is all or nothing (G2); after a recovery the groups are a prefix of the history (G3); damage to durable bytes
  is found and never dropped in silence (G6); a merge leaves the old runs or the new one, whole (G12); after a failed
  fsync no view shows a group a power loss could take back (G13); a write sent again after a lost reply is applied
  once (G14); a program's reads in its own memory are linearizable (G15); a token reads and writes only what its
  rights allow (G16); the rules' facts are exactly what the rules derive (G17), constraints hold (G18), a rule change
  takes effect at one group (G19), `why` gives a true proof (G20); after each message of a live question, the rows a
  program holds are exactly the question's answer at a durable group (G21); a file is durable before the facts that
  name it (G22), no wrong byte of a file is ever served (G23), and an erased owner's files are unreadable wherever
  their bytes went (G24).
- Checked by unit and property tests, a deterministic simulation of the disk's faults (power losses, torn and lost
  writes, failed fsyncs, crashes inside any disk call), an exhaustive enumeration of the crash states of small
  journals and merges, real `kill -9` rounds, and 13 TLA+ models whose 38 variants that each drop one part of a rule
  must all break ([testing](docs/book/testing.md)).

### Rules

- Datalog **rules** kept by the writer: their derived facts are facts of every view, kept up to date at each group
  by semi-naive evaluation, and taken back by Backward/Forward when their proofs go; `Never` makes a rule a
  constraint, which refuses the group that would give it an answer; `why` gives the proof of a derived fact
  ([rules](docs/book/rules.md)).
- **OWL 2 RL**, the W3C's ontology rules, as a library of rules (`Cepheus.Owl`; from Cesia, the package `owl`),
  `owl:sameAs` included, kept by classes of equal things.
- A change of the rules (but one that makes new things) is computed in the background while the writer goes on, and
  takes effect at one group.
- **An OWL 2 EL reasoner** (`Cepheus.Dl`), for the ontologies of medicine and biology that OWL 2 RL cannot classify
  (SNOMED CT, the Gene Ontology, GALEN, the anatomies): ELK's consequence-based calculus on several domains, turned on
  by its rule (`Dl.setup`, `define db [ Dl.el d ]`). It classifies (`dl/SubClassOf`, the taxonomy `dl/DirectSubClassOf`,
  `dl/EquivalentClass`), checks consistency and realises (`dl/Type`, `dl/DirectType`); these are derived facts kept up
  to date at each group: a change of the axioms computed in the background, the data realised in its own group (227 µs
  at the median for a new individual on the Gene Ontology); `why` gives a justification, a minimal set of the ontology's
  facts. Complete for OWL 2 EL but for the universal and empty properties and the merging of nominals (CR6), sound for
  any ontology, what is outside EL kept as atomic classes. An ontology file becomes its facts through `Cepheus_rdf`
  (blank nodes anonymous, declarations no types, `owl:ReflexiveProperty` and `owl:hasSelf` mapped when the reasoner's
  vocabulary is declared). Against ELK 0.6.0 and Konclude 0.7.0 on nine ontologies from 20,465 to 238,259 classes, each
  pinned to the same 4 logical CPUs, 5 rounds alternated: the fastest on all nine on 4 threads (2.3 to 11 times ELK, 1.6
  to 3.7 times Konclude where Konclude finishes: it crashed on two and ran out of memory on one; Konclude stays faster
  on one thread on ChEBI lite), 2 to 9 times less memory; ELK's classification on all nine and on the 248 of ORE 2015's
  EL corpus; ELK's 71 tests (68 through the database). The reasoner's code is a plugin that the `cepheus` command
  carries inside itself, as SPARQL's engine (the one way a plugin comes: `Plugin`, `plugins/`; nothing to install beside
  the binary), loaded once a process by the first group that needs it (0.68 ms and 508 KB of memory, once) from a file
  in memory sealed against any write, and checked before it runs (the CRCs of this build), its relocations done at the
  load and its table of addresses then read-only (full RELRO, `-z now` and `-z relro` on every toolchain, as the
  program's); a program that does not carry it refuses only that group. The paths that existed before, against the
  version before it: neither their time nor their memory differs beyond the noise. OWL 2 DL is not reasoned: its plan,
  about 14,500 lines in five steps, in [the reasoner](docs/book/reasoner.md#what-is-not-here-yet) ([the
  reasoner](docs/book/reasoner.md), [benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#the-el-reasoner-2026-12-02)).

### RDF and ontologies

- **RDF read and written** in its six syntaxes, N-Triples, N-Quads, Turtle, TriG, RDF/XML and JSON-LD (library
  `cepheus_rdf`, module `Cepheus_rdf`): streaming readers (JSON-LD read whole, 256 MiB at most) that pass the W3C's
  suites (N-Triples 70/70, N-Quads 87/87, Turtle 313/313, TriG 357/357, RDF/XML 166/166, JSON-LD 1.1 toRdf 449/457),
  and streaming writers whose texts read back the same ([RDF and ontologies](docs/book/rdf.md)).
- **`cepheus load DIR FILE...`**: RDF into a database, in groups of 250,000 triples, two at once (one parsed while the
  one before is written), each atomic and recording the offset it reached, so that a load stopped goes on after its
  last group and a file loaded twice changes nothing; `.gz`, `.bz2`, `.zst`, `.xz` through their decompressors;
  `--reason` defines OWL 2 RL once; `cepheus load DB FILE... --config FILE` loads into a running server's database, as
  any program writes. **`cepheus dump DIR`**: the database as RDF, with `--derived` its closure.
- **The mapping**: an IRI is a thing (`[t rdf/iri "IRI"]`, the table kept in the database), a named blank node a
  skolem name scoped by the file's digest, a predicate one property a kind of object (`rdf/P`, `rdf/P ^^D`, `rdf/P @tag`
  for a language, its tag in lower case, ` graph G` for a named graph), a literal the exact value of its datatype (a
  decimal Money of 6 digits after the point in one property, a date with its zone) or else its text: no literal
  lost.
- **SPARQL 1.1** ([docs/book/sparql.md](docs/book/sparql.md)), our own parser, algebra and evaluator: Query (every
  form, pattern, function, aggregate, path, subquery, `SERVICE`), Update (one Cepheus group a request, all or
  nothing), the JSON, XML, CSV and TSV results; a basic graph pattern is Cepheus questions (Generic Join). The W3C's
  suites: SPARQL 1.1 525 of 531, 1.0 468 of 478 (the others: literals of non-canonical lexical forms, held by their
  values). The protocol over HTTP on the server (`[sparql]` in cluster.toml: the same tokens, a right per kind that
  names RDF graphs, `max_rows`, `max_body`, `rate`, SERVICE to listed endpoints only); `cepheus sparql DIR QUERY`
  (`--update`, `--at-group N` the database as it was after a group, `--explain`); Cesia's `cepheus.Sparql` and
  `cepheus.SparqlUpdate` with typed parameters. LUBM's 14 queries: faster than Oxigraph 0.5.13 and Jena TDB2 6.3.0
  on 14 of 14 at LUBM(1) and 12 of 14 at LUBM(10) (Jena ahead on the two large answers). Its engine is inside the
  `cepheus` command and loads only for `cepheus sparql` and in a server with `[sparql]`: the other commands and
  servers start and hold memory as before (`cepheus load --help` 6.82 ms against 6.82, a server with LUBM(10)
  ready in 75.9 ms against 73.7, 83.7 MB against 82.7, $n = 21$ and 11, no difference at 5 %).
- **The Cesia client's engine links with only the symbols Cesia's loader asks for exported** (Linux): its other
  references bound inside the file, its load looks up no symbol (10,148 relocations to about 450): 4.4 ms less at a
  program's first call (28.1 ms against 32.5 for the engine before SPARQL). SPARQL in the engine costs 4.5 ms of it
  (0.72 MB that Cesia reads and fingerprints twice, 14 units), so that the first call is 2.1 % slower than before
  SPARQL (31.5 ms against 30.9, $n = 41$).
- **The library `cepheus_rdf_base`**: RDF without the engine (the syntaxes, the mapping, the reads of a view), which
  the Cesia package's engine links; `cepheus_rdf` keeps the loads and the dumps, its names the same.
- **The token's right per kind names graphs**: `{ read = ["rdf", "owl"], graphs = ["default", "http://..."] }` (or
  `--database 'kb=read:rdf,owl;graphs:default,http://...'`): the properties of another graph are none to it.
- **OWL's RDF form reasoned on**: rules give the members of a predicate its domains, ranges, characteristics and
  property axioms kind by kind, and restrictions their properties; a load's last step writes lists, keys, chains of
  any length and the n-ary axioms' pairs, and lists what no rule reasons on (minCardinality, hasSelf, data ranges...).
- Threats refused and tested: entities made of entities (billion laughs), external entities and DTDs, JSON-LD
  contexts from the network without an allow-list, nesting past 256, a flood of predicates past the property ids.
- Measured beside Oxigraph 0.5.13 and Apache Jena TDB2 6.3.0: LUBM(10) in 5.4 s (6.0 s with OWL 2 RL), 7.0 s and 19.2
  s, in 216 MB of memory against 1,107 and 2,002; the Gene Ontology in 10.1 s against 11.6 and 22.7; Oxigraph ahead
  at LUBM(100)'s median and on Wikidata's many predicates, which also bound what Cepheus loads in memory today
  ([RDF and ontologies](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/rdf.md#against-the-giants)).

### The server

- `cepheus serve --config cluster.toml` holds the databases, as PostgreSQL's server does: programs connect through a
  Unix socket or TCP with TLS 1.3, each with a **token** whose rights are given database by database, and down to
  kinds of things ([the server](docs/book/server.md)).
- Many databases share one fsync a round through the commit buffer; a program on the server's machine reads in its
  own memory, linearizably, with no round trip (0.22 µs a point read); live questions (`Watch`) send each change of an
  answer once its group is durable, and with `Sort` and `Limit` keep the first rows of an order as they change (the
  ten latest payments: ten rows held, a row that leaves them replaced by one page read after the last), the rule
  model-checked ([Sort and Limit in a watch](docs/book/cesia.md#sort-and-limit-in-a-watch)). The wire protocol is at
  version 10 (the windows and Each; 9: the aggregates of reports and Trunc; 8: the operation Delete and the links that
  name a kind); a program speaks 1 to 10 with a server of any of them. A token with rights per kind deletes a thing only if it may add to every kind the deletion can reach and read
  every kind whose links refuse it.
- A **replica** on another machine keeps a copy of every database over mutual TLS, promoted by hand with `cepheus
  promote`; three servers or more form a **Raft** cluster, which confirms a write once a majority holds it and elects
  a new leader by itself.
- In a Raft cluster ([the server](docs/book/server.md#a-cluster-of-three-raft)): a follower behind the leader's log
  start, or started on an empty data directory, takes a **copy of the databases** from the leader (runs, journal,
  session tables, vault), checked as `cepheus verify` checks one, then starts again on it (the role of
  InstallSnapshot); a server with no Raft state takes no part until a majority of the others said their terms and
  logs, so that a lost disk neither votes twice in a term nor elects a leader that lacks what it acknowledged; the log
  no longer grows without end for a dead server (five minutes, then a copy); groups past 8 MiB go through the log in
  pieces, applied whole or not at all, up to 256 MiB; the **vault's files** are replicated (`Put`, `Load`, `Erase`
  through the leader, one `vault.key` shared by the servers); `cepheus stop` on the leader **hands its leadership
  over** first (Timeout_now), the writes paused for one vote round; a damaged server takes the committed entries it
  lacks from any sound peer, so that a damaged majority elects a leader again. The peer protocol is at version 3; a
  peer of version 2 is still taken (a rolling upgrade).
- Commands: `cepheus serve`, `stop`, `status`, `token add|list|remove`, `cluster init|cert`, `replicate`, `promote`,
  `verify`, `backup`, `restore` ([commands](docs/book/server.md#commands)), and a systemd service with backups, a
  restore drill and what to watch ([production](docs/book/production.md)).
- **Operations as commands.** `cepheus verify DIR` checks a database's files and changes nothing: every frame of the
  journal, every page of the runs, the runs against the journal, the vault's records, each damage named (exit status
  1), a live database up to the frame being written (a frame that does not check while every byte of it is there is
  read again for a second, then damage: never cut in silence). `cepheus backup --config FILE DEST` copies every
  database of a running server, a replica's too, with no stop and no token, into `DEST/DATE`, named only once every
  copy is checked, cut after its last whole frame and forced; DEST is the user's own (one that others may write is
  refused), and a backup removes there only the `DATE.partial` folders a backup left, never through a link.
  `cepheus restore SRC DIR` restores one, opened and checked before it takes its name; `--to-group N` or `--to-time T`
  (exactly its digits and a day of the calendar) stops before a bad write, as PostgreSQL's point-in-time recovery,
  and the restored database writes in a new epoch, so that a replica holding the old history's later groups is
  refused rather than followed; `--replace` moves the database there aside under a name no folder has, never removes it, even one that crashed
  through a server's commit buffer (refused only while that buffer holds frames of it)
  ([backups](docs/book/production.md#backups), [verification](docs/book/operations.md#verification-scrubbing)). The
  backup script the production guide gave before still works, and its copies restore with `cepheus restore`.
- An answer the server holds while it builds it (a Find with Sort or aggregates, a watch's first answer) is bounded
  by its cells, rows times columns (8,388,608 a question, 33,554,432 for every connection's at once), past which it is
  `too_large`; a Find without Sort past them is asked again and sends its rows as the join finds them, holding none
  (the same rows in the same order), so that a cross product of patterns that share no variable can no longer exhaust the server's memory
  ([limits](docs/book/limits.md#questions)).
- A question's work at the server is counted in lookups (its candidates over the most patterns one variable has), and
  a question has at most 64 patterns, refused before they are decoded: repeating a pattern no longer multiplies the
  work a question may take.
- A connection keeps 1,024 watches at most and the server 65,536, and what their windows and groups keep counts
  against a connection's cells; past either, the Watch is `too_large`.
- Before Hello a frame is 4 KiB at most, and the reading buffers grown for long frames hold 64 MiB more at most,
  server-wide, a connection past it waiting for room: a peer that shows no token can no longer make the server hold
  16 MiB, nor many connections 16 MiB each.
- A connection has 10 s from its accept for its TLS handshake and its Hello, and the clock (that one, then
  `idle_timeout`) is checked inside the TLS handshake and inside a TLS record, so that a peer that sends a byte at a
  time is closed (Slowloris); on the peer port, 5 s the same way. At `max_connections` a new connection takes the slot
  of the oldest one that has shown no token, so that peers that connect and send nothing no longer keep programs out.
- No reply passes the frame limit, which every client refuses: a Get or an Open that would is sent in frames of the
  flag `more`, which the OCaml and Cesia clients join (one that fits is one frame, as before, and a reply of an
  earlier server is read as before); a name is 255 bytes at most and a text 16,773,120 through the server, and a group
  whose receipt would pass a frame is refused before it is applied, where before it was applied and its receipt
  could not be read. A token that may add to one kind can no longer make a database unopenable.
- A database's files are 0600 and its folders 0700, and a data directory that lets its group or others in is made the
  server's alone at its start (the log says so), so that its facts, in the clear on the disk, are no longer readable
  by every user of the machine.
- The Unix socket is 0660 once bound, so that the group of the socket's directory may connect, as the production page
  says (it got EACCES under the usual umask).
- A second Hello on a connection is `invalid`: a connection's token, rights and session stay those of its first.
- An error of the server's own files reaches a program as its code and a fixed message, its paths in the log only.
- A connection whose replies not yet sent pass 1 MiB has no more of its requests decoded until they are sent, so that
  many small requests for large replies, never read, no longer pile their replies up in the server's memory.
- **Import and export.** `cepheus import DB FILE --kind KIND` loads the things of a kind from CSV (RFC 4180, a header
  row; PostgreSQL's rule for an empty field and "") or JSON lines, through the server with a token that writes:
  each column a field (`--map` when the names differ), each value checked against its type (money read exactly from
  its digits, dates as RFC 3339, texts UTF-8 without NUL), links found by the key of the thing linked (`--link`),
  unique values checked against the database and the file. The file is checked whole first: a bad row stops the
  import with its line and nothing is written (`--skip-bad` writes the good rows and lists the bad ones;
  `--upsert` changes the thing a unique value finds); then it is written in large groups of up to a million
  operations, parsed by several domains while the server writes; a failure there, the connection lost included,
  names the groups written. A quote opens a quoted field only at a field's start, so that a stray one makes its line
  alone bad (PostgreSQL's COPY reads it as opening a quoted part, and loads the lines up to the next one as one row);
  blank lines are read through, never held; a record's fields are made up to the header's count, its JSON holds at
  most 100,000 values. `cepheus export DB --kind KIND [--format csv]` writes
  every thing of the kind at one group, named on stderr, its asserted facts and its links as their keys, read from one
  view on the server's machine. At 10 M facts (120,482 clients, 2.4 M invoices linked by e-mail), medians of seven rounds: 28.5 s, beside PostgreSQL's COPY and join 43.7 s and SQLite's .import 9.71 s; a file of 10 GiB checked whole in 244 MB ([import and export](docs/book/operations.md#import-and-export)).
- A question has a **time**: `[clients] question_timeout` in `cluster.toml` (seconds, 30 by default, 0 for none), and a
  program's shorter `timeout` (from Cesia `Find(..., timeout = 2)` and `Watch`; from OCaml `?timeout` on `Client.find`
  and `watch`, protocol 6), a longer one only from an admin token; past it the question ends with the code `timeout`,
  its message naming the time. It is looked at every 1,024 candidates of each domain (a read of the monotonic clock:
  under 1 % of a question, measured), as SQLite's progress handler and PostgreSQL's `statement_timeout`. Before it a
  question's only bound was a budget of 1,000,000,000 lookups. A question that took more than 30 s now ends `timeout`: give
  `question_timeout = 0`, or the program's own time from an admin token, to keep it. Writes have no time.
- A question whose program closed its connection **stops**, its domains given back at once (the socket looked at with
  `POLLRDHUP` at most every 10 ms, as PostgreSQL's `client_connection_check_interval`); before, it ran to its end.
- **What is slow shows.** `[log] slow_ms` in `cluster.toml` (200 ms by default, 0 for none): a question or a write
  that takes that long or more at the server gets a line in its log, with its database, its token's name, its time,
  its outcome, a question's candidates, rows and shape, a write's operations, properties and group, each constant
  written `?`: no value of the data and no token (a test searches the log for each of its values), 10 lines a second
  at most ([slow questions and writes](docs/book/production.md#slow-questions-and-writes)). The log of a server that
  had none of these lines gets them from 200 ms on: give `slow_ms = 0` to keep it as it was. `cepheus status` keeps
  each of its lines and their order, and adds among them each database's questions and writes (counts since the
  start, p50, p99 and maximum over the last minute, a write's to its group durable, within 3.1 %), merges (count,
  time, bytes), journal and runs bytes, the page cache's room, hits and misses, and the disk's free bytes;
  `cepheus status --format prometheus` prints them in Prometheus's text format, for node_exporter's textfile
  collector, rather than a port of the server. Timing every question and write: a point question answered before the
  next is asked costs the server 215 instructions more (+0.85 %), the clock read as often as before (the idle limit's
  read is its start, its end the idle limit's last request, now on the monotonic clock); with 32 in flight, +4.1 % of
  the server's cycles (a clock read at each question's end); a write's fsync hides it
  ([what timing costs](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/production.md#what-timing-costs)). `Cepheus.Histogram.create` takes `?bits`.
- **Domains**: the databases' writers and syncers share the writers' domains (as many as the cores), not a domain each,
  so a server of 200 databases holds 21 domains, where before about 120 databases took every domain OCaml allows (128
  a process) and the next failed; large questions take their helping domains from one pool of the process (the cores
  less one, parked between questions and gone after a second idle), where each spawned up to 7 domains of its own: 30
  large questions at once all answer (before, about 18 took every domain, and the next failed `internal`), and one
  takes 20 % less time at the server (10.5 ms against 13.4 ms, Q4 at 2 M facts), its domains no longer spawned. A merge,
  a change of the rules or a part of a snapshot's reads past the process's domains runs on a thread, or on fewer
  domains. The server's status says `domains`, `domains.cap`, `questions.helpers`, `questions.timed_out` and
  `questions.cancelled`.
- A Unix socket's path longer than Linux's 107 bytes is refused by the server at its start and by a program's
  connection, each naming the path and its length; before, the server's log said only `PATH: File name too long`.

### From Cesia

- The package `cesia/cepheus`: `Connect`, kinds with `Kind`, `Insert`, `Get`, `Update`, `Delete` (of a thing of any
  kind, its links followed), `Write` with `Expect` and `Incr`, `Find`, `Watch`, rules with `Rule` and `Define`, `Fork`
  for tests, files with `Put`, `Read`, `List`, `Delete` and `Erase` ([Cepheus from Cesia](docs/book/cesia.md)); a
  `Link(to = "client", onDelete = "cascade")` names the kind it links to. Nothing loads before the package's first
  call.
- A real app built step by step on it, invoices and clients, from `cesia new` to production, with its tests in
  Firefox and the time of every page ([a real app](docs/book/app.md)): its list a page of one sorted question, whose
  links keep working from one version of the app to the next, and a dashboard of live totals and of the ten latest
  payments.

### Files

- The **vault**: files kept in the database, cut into chunks by their content (FastCDC), each stored once,
  compressed (LZ4, or Zstandard for cold files), sealed with AEGIS-256 under its owner's key, read whole or by ranges
  and checked at every read; erasing an owner destroys the key ([the vault](docs/book/vault.md)).

### Speed, beside PostgreSQL 18.6

Measured on one laptop (Intel i7-4720HQ, 4 cores, 11 GB, a SATA SSD), every side under a lock that keeps the
machine's other heavy jobs away, the same data and the same answers on each side
([benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md)).

The invoices app's questions (2026-11-19), one client, µs, the median of 101 rounds alternated with its 95 % interval
(order statistics), the ratio paired by round ([a real app](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/app.md#14-what-it-costs)):

| question | Cepheus | PostgreSQL 18.6 | Cepheus / PostgreSQL |
|---|---:|---:|---:|
| a page of 20 invoices, sorted | 115 [114, 116] | **42 [42, 42]** | 2.71 [2.69, 2.76] |
| the same page, 50,000 deep | 115 [115, 116] | **45 [44, 45]** | 2.58 [2.55, 2.59] |
| invoices by a prefix of the bill-to name | 540 [537, 545] | **161 [160, 161]** | 3.35 [3.34, 3.38] |
| clients by name | 88 [87, 88] | **36 [36, 37]** | 2.41 [2.39, 2.44] |
| clients by a prefix of the name or of the e-mail (`Or`) | **485 [483, 488]** | 1,320 [1,312, 1,323] | 0.37 [0.36, 0.37] |
| the total not paid (`Not`, `Sum`, `Count`) | **8,363 [8,291, 8,517]** | 10,435 [10,410, 10,466] | 0.81 [0.80, 0.82] |
| an invoice and its lines | **23.1 [22.9, 23.1]** | 49 [49, 50] | 0.47 [0.46, 0.47] |
| a durable update of one invoice | **3,040 [2,989, 3,074]** | 3,088 [3,012, 3,219] | 0.95 [0.92, 0.99] |

- Since this table, a page of invoices is one question (2026-11-20): in the app's own memory 62 µs against the 113 of
  the page of keys then rows, 0.550 [0.535, 0.564] paired by round, and the prefix 1.053 [1.041, 1.063]; the table is
  measured again for the release ([a real app](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/app.md#14-what-it-costs)).
- Where PostgreSQL still wins: a sorted page 2.7 times, a page deep in the list 2.6 times, a prefix the order does not
  follow 3.4 times, a sort on a text 2.4 times. Its B-tree gives a row's fields in one read, where Cepheus keeps a fact
  a property and reads each field from its index ([why](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/app.md#14-what-it-costs)).
- Server against server, 1 M facts (2026-11-19, 101 rounds; PostgreSQL's time over Cepheus', paired by round): a point
  read through the Unix socket 9.68 µs against 24.91 (2.62 times), with TLS 1.3 41.3 against 52.3 (1.27), 16 reads in
  flight on one connection 1.30 µs a read against PostgreSQL's pipeline of 16 at 9.05 (6.95), 8 clients at once 3.71 µs
  a read against 6.27 (1.71) ([the server](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/server.md#speed-beside-postgresql)).
- 10 million facts in the process (2026-11-11, 21 runs): every fact of an invoice by its id 0.39 µs (PostgreSQL 4.73
  in its server, 26 through its socket), the triangles of a follow graph on 3 cores 100 ms against 602, the load of
  the 10 M facts 5.13 s against `COPY`'s 30.87; durable writes on par with PostgreSQL, both bound by the disk's fsync
  ([comparison](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/comparison.md)).

- **A question splits across the cores past a narrow first level, and reports keep their groups in flat tables**
  (2026-11-26, 1 M facts, 8 domains on 4 cores, 5 rounds alternated with main's binaries): a level of 20,000
  candidates or more is split wherever it comes in the order; the first level of two candidates or more past those of
  one, when the planner expects 80,000 candidates of work, runs until its candidates' measured work says the rest is
  worth splitting; the candidates of every domain count together against the question's budget, which never refuses
  what it took before. A Group's groups sit in one table of open addressing a domain (a row costs a hash and no
  allocation; a mean's exact sums in four ints a group; the bags of small groups in one table a column, of large ones
  a table a group). The invoices below
  one invoice's total 28.0 ms against 57.5 (PostgreSQL 19.0); a report by city 2 to 5 times faster (`Sum` 9.7 ms
  against 46.5, PostgreSQL 57.8), by client 3 to 4 times (the mean invoice 36.5 ms against 151, PostgreSQL 65.5), Cepheus
  now ahead of PostgreSQL at every number of groups; the questions of before as fast as they were (Q1 to Q5 0.97 to
  1.04, small questions in loops 0.96 to 1.03)
  ([benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#questions-split-past-a-narrow-first-level-and-lighter-groups-2026-11-26-at-1-million-facts)).
- **A page sorted by a thing reads its page** (2026-11-26, 5 rounds alternated with main's binaries): a list of a kind
  by its things' ids (`Sort` on the thing, `After` its last row), or the things of one value of a field (a tenant's),
  reads the next things of the pattern's property from the cursor, in the order of their ids that each run's column
  keeps, where the heap walked the whole kind at every page. A page of 51 of 10,000, 100,000 and 1,000,000 things
  24 to 27 µs against 2.1 to 2.8, 8.5 to 11 and 81 to 99 ms, PostgreSQL 18.6's keyset query on its primary key 36 to
  62 µs; in a program's own memory (every fact in the delta) 45 to 50 µs against 23 to 26 ms at 100,000; Centauri's
  admin lists its 100,005 clients, every page of 50 in turn, in 40.6 s where it took 94.4. A range of a thing reads its
  things from its first, and `Above`, `Below` and `Between` take a thing's id, where they refused a link
  ([pages](docs/book/cesia.md#sort-limit-and-after-pages),
  [benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#pages-of-a-kind-by-its-things-ids-2026-11-26-at-10000-to-1000000-things)).
- **The cases PostgreSQL still won, caught up** (2026-11-26, 1 M facts, 5 rounds alternated with main's binaries and
  PostgreSQL 18.6): a whole sort of 4,096 rows or more whose first keys are inline words is a radix sort of 11 bits a
  pass on one 62-bit key of those words (Knuth's 5.2.5, Herf 2001), ties sorted again by the comparisons when the key
  is cut; `Each` with `Limit` compares a binding with its group's k-th row before making it a row, and keeps each
  group's buffer in order up to `Limit: 32`; `Ask`'s bindings in one buffer a domain and `Cepheus.ask`'s rows made
  from them; a cascade's or a clear's retractions gathered and made by one `Store.set_sorted`, itself sorting 256
  changes or more by radix sorts. A rank of one group 213 to 96.1 ms (PostgreSQL 181: Cepheus now 1.9 times faster,
  where PostgreSQL was 1.2), of 100 and 10,000 groups 2 times faster; the last invoice of each client 102 to 88.8 ms
  (`DISTINCT ON` 113); the 3 latest of each 137 to 106 (`LATERAL` with its index 53.8: PostgreSQL still 2.0 times
  faster, its B-tree on `(client, date)` reading 3 rows a client, Cepheus every invoice); `Less` 10.8 to 8.50 and 31.4
  to 21.9 ms, `Optional` 16.8 to 15.1 with every value made (PostgreSQL 3.64, 20.0 and 12.1; as the server answers them
  3.70, 10.5 and 10.0); a cascade of 10,000 lines 30.0 to 21.8 ms (PostgreSQL still 4.2 times faster: it marks a row
  deleted and touches its indexes at `VACUUM`) ([benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#the-cases-postgresql-still-won-2026-11-26-at-1-million-facts)).
- **Rows with every value made, and cascades** (2026-11-26, 1 M facts, rounds alternated with main's binaries and
  PostgreSQL 18.6, each side in the same scope): `Optional`'s rows written into the fold's shared buffer,
  `Cepheus.ask`'s rows gathered in chunks and listed once (a row of up to 4 columns made in place), the server's
  `Optional` rows pushed as words, `Less`'s bounds with no closure and a counted slice read straight from its run, the
  values a property takes read from its value index's rank words; a cascade's maps of ints built in one pass
  (`Store.IM.of_sorted`, O(n), where unions of halves made some 65 words a binding) and its changes gathered in arrays.
  With every value made, beside a program that receives PostgreSQL's rows through libpq: the `Less` check 7.58 to
  4.47 ms (PostgreSQL 6.69), the `Less` range 21.9 to 18.2 (28.7), `Optional` over every client 15.7 to 8.82 (17.5); the
  engine alone, beside `EXPLAIN ANALYZE`: 3.62 to 2.24 (3.68), 10.1 to 8.19 (19.4), 9.52 to 5.67 (12.1); a cascade of
  10,000 lines 19.9 to 16.7 ms (PostgreSQL 4.92, still 3.4 times faster: it marks its rows and leaves its indexes to
  `VACUUM`), a `clear` of 10,000 notes 9.50 to 6.21 ms; Cepheus on 8 domains, PostgreSQL in one process (on one core
  PostgreSQL's sequential scan still answers the `Less` check 1.3 times faster). The same answers, of the same types, in
  the same order; the same bytes on the disk
  ([benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#rows-with-every-value-made-and-cascades-2026-11-26-at-1-million-facts)).

### Fixes

- Past views (`cepheus.At`) asked one after the other on a large database no longer take the server past its memory: what
  the closed ones left waited for the collector, more than 1 GB after 25 views; it is freed before the next is made.
- A `Sum` of ints or money past the 63 bits of an Int is refused, never given wrapped around. A report's sum (and a
  watch's, kept by difference) wrapped silently: four times the largest Int summed to -4, three times to the largest
  less 2, a total that looked right. Each group's Sum now keeps, beside its word, the times it wrapped (one test of
  signs an addition, a carry made at the first wrap), so a question is refused (`invalid`, `Sum of invoice/total
  passed the 63 bits of an Int in the group "Lyon": ...`) exactly when its exact total is no Int, whatever the order
  of the rows and the number of cores: a total that passes the largest Int and comes back is given; a watch of it ends
  with that error at the write that takes it past, the other watches go on. PostgreSQL gives such a total as a `numeric`;
  SQLite 3.54.1 refuses a sum as soon as a partial sum overflows, even when its total fits
  ([comparison](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/comparison.md#sums-past-63-bits), [limits](docs/book/limits.md#questions)). The cost,
  measured ([benchmarks](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/benchmarks.md#sums-checked-past-63-bits-2026-11-26-at-1-million-facts)): about 7
  instructions a row, no slowdown beyond the noise of the rounds (a `Sum` of 245,000 rows moved by 1 to 5 %, as the
  aggregates it does not touch did).
- `Trunc` of a date of the least ones (146 million years before 1970) to a year, a decade, a century or a millennium
  that starts before the least date is refused (`invalid`, naming its field): its start, 1000 times its seconds,
  wrapped to a date 146 million years after 1970. The least date's own second wrapped the same way (the floor of its
  milliseconds by 1000 negated the least int): now its floor is taken without it, and refused too.
- A running `Sum` past 63 bits names the field it sums (`Running's Sum of invoice/total passed ...`); a `Quantile`
  between two values of money or dates is kept between them when their difference passes the ints.

- `test/server_raft.ml` waits for the two damaged servers' line of the damage set aside, with a deadline of 30 s,
  where it read their logs once after their sockets answered: 1 run in 70 failed under load.
- `tools/test.sh` names the checks that failed: each step's output goes to a log of its own, and a step that fails
  shows its `FAIL` lines, the end of its log and the log's path, which stays, where only its count showed (`vault_unit`
  1 failure of 4,913, `rulechange` 6 of 192, under load, with no name). A step that passes shows its count, as before.
  `bench/transfer.sh` and `bench/ops.sh` serve on a port the system gives free, where one derived from the process id,
  or 7400, could be another server's.
- A local reader's runs that a merge replaced leave the program's page cache once its states on the new base are
  published, as the server's do, and the pages that reads begun before take back leave at the next merge. Their pages
  stayed until the cache, 256 MiB, was full, a base's worth at each merge, and the reads made while the states moved
  to the new base read the old one back for good: under TechEmpower's updates (20 local reads and a write of 20 facts
  a request, merges every few seconds), a Cesia program that only followed the database grew from 76 to 322 MB in 20
  minutes, one that read and wrote to 119 MB with the first half of the fix; now 51 and 64 MB, level from the 13th
  minute (measured side by side, 2026-11-25; [Cesia](https://github.com/www-celestial/cepheus/blob/d332cfbcee14/docs/book/cesia.md#what-it-costs)).
- `cepheus verify` (and the check of a backup) named as damage a run whose journal position is the end of a segment
  that the next one follows (the frame after the run's groups began a new segment): a whole database was taken for a
  damaged one. Such a position is now the start of the next segment's first frame, as the engine reads it.
- `cepheus restore --replace` twice over one folder within a second failed (`ENOTEMPTY`): the folder moved aside took
  the name of the one moved aside before. It now takes a name no entry has (`-2`, `-3`, ...), never renamed over
  another folder.
- A newest journal segment whose header does not check while it holds bytes past it, or where the newest run
  resumes, is refused at open as damage (G6). Recovery took it for a segment torn at its creation and removed it, so
  one flipped bit in its 40 bytes opened the database without that segment's groups, with no error.
- A run a merge replaced is closed, and its disk space freed, once no view reads it. The cache's queues kept an
  entry for each of its pages, which held the run and its open file until the cache was full: with the data inside
  the cache (1 GiB by default), every replaced run stayed open, its space held while `du` showed it gone.
- From Cesia, `Above`, `Below` and `Between` keep exactly the values inside their bounds. A bound between two cents
  or two milliseconds was rounded to the nearest before the strict step, so `Above(price, 10.005)` left out 10.01
  and `Between(price, 10.004, 10.016)` gave 10.00 and 10.02; now it is rounded toward the inside of the range. And
  `Above(n, v)` with the largest Int, or `Below` with the least, wrapped around and gave every row: now none.
- A database written through the server's commit buffer has the removal of its clean-close marker forced at open,
  before its journal is written. A power loss soon after could bring the marker back, and the database then opened
  alone, without the frames the buffer alone held: confirmed groups missing, instead of the refusal (`Busy`).
- The work of the rules is bounded, not only their derived facts: the candidates their patterns read may be 10 times
  the budget of derived facts (`work_budget`), else the group or the change is refused, naming the rule. A body of
  three things that share a tag read $n^3$ candidates for $n$ heads, under the budget: one write of 400 facts held the
  writer 13 s, 1,600 about 15 minutes; refused now in 0.06 s.
- From Cesia, a date of $4.6 \times 10^{15}$ s or more either way, whose milliseconds pass the Ints, and money of the
  least Int are refused (`invalid`): they were stored wrapped around (5e15 s read back as -4.2e15 s, the least Int's
  cents as 0).
