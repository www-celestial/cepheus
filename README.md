# Cepheus

Cepheus is a database of facts for [Cesia](https://github.com/www-celestial/cesia-lang) programs, written in OCaml. A
write is a group of facts, applied all or nothing and kept for ever with who made it and why, and a reader always sees
one exact state, never half a write.

**Documentation: https://www-celestial.github.io/cepheus/** (in French: https://www-celestial.github.io/cepheus/fr/)

## Install

In a Cesia project, made with `cesia new`:

```bash
cesia pkg add github.com/www-celestial/cepheus@v0.1.0 cesia/cepheus
```

It needs Cesia 1.3 or later, and brings the package's engine from the release, with full-text search's plugin beside
it (`native/cepheus_search-TAG.cmxs`), both checked and locked in `cesia.lock`. The server, `cepheus`, is built from a
clone with OCaml 5 and dune: the [quick start](docs/book/quickstart.md) shows it step by step, from the build to a
first program on a running server, in about ten minutes. Versions below 1.0 are young: the API and the files may still
change with what real apps teach.

## A first program

A fork is a database in the program's memory, with every check of a real one, and it needs no server: a good place to
try Cepheus, and what tests use. Write `tasks.ce`:

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result

Task = cepheus.Kind("task", {Title: cepheus.Text(), Done: cepheus.Bool()})
db = result.Unwrap(cepheus.Fork(cepheus.Empty, [Task]))

milk = result.Unwrap(cepheus.Insert(Task, {Title: "Buy milk", Done: false}, db, by = 1, why = "first list"))
result.Unwrap(cepheus.Insert(Task, {Title: "Read the guide", Done: false}, db, by = 1, why = "first list"))
result.Unwrap(cepheus.Update(Task, milk, {Done: true}, db, by = 1, why = "bought"))

io.Print(cepheus.Find(2, (t, title) -> {Where: [[t, Task.Done, false], [t, Task.Title, title]], Give: {Title: title}}, db))
```

Run it, letting it load the package's engine:

```bash
cesia run --allow native=cepheus tasks.ce
```

```text
Ok([{Title: "Read the guide"}])
```

`Kind` names a sort of thing and its fields; each `Insert` and `Update` is a group; `Find` asks for the tasks not done,
with their title. On a server, the same program connects with `cepheus.Connect` instead of `cepheus.Fork`, and every
group is on the disk before it is confirmed.

## Knowledge, formulas and history

The same database holds what a knowledge tool needs: pages of typed fields, the axioms they follow, computed columns,
and their past.

- `cepheus.Declare([Remark], db)` adds a kind to a database already open, in one group; `cepheus.Schema(db)` lists
  what it holds and how many property numbers are free.
- `cepheus.Predicate("http://www.w3.org/2000/01/rdf-schema#label", cepheus.Text(), lang = "fr")` is an RDF predicate
  a program writes as a field, `cepheus.Thing(iri, db)` the thing of an IRI, `cepheus.IriOf(thing, db)` its IRI back.
- `cepheus.Define(dl.El(), db)` classifies the database's OWL 2 EL axioms at every group, and a rule may read what it
  finds (`dl.Type`) to give facts of its own.
- `cepheus.Why([ada, Books.Clear, true], db)` gives the proof of a fact: the rule, the facts it read, down to what a
  program wrote.
- `formula.Bind(u, formula.Call("/", [a, q]))` in a rule makes a computed column, and `formula.Over(a, f)` in its
  head a rollup (`f` a `LAMBDA` of all the rows' values: a `SUM`, a `MEDIAN`), in the spreadsheet's language
  (OpenFormula's and Excel's 387 functions); a `#DIV/0!` is kept beside its line, never a refused write.
- `cepheus.At(group, db)` reads the database as it was after a group, `cepheus.Suppose(db, ops)` as it would be,
  `cepheus.Revert(groups, db)` and `cepheus.Restore(things, group, db)` undo, the history kept.
- `cepheus.Load({Path: "park.owl"}, "owl", db)` loads Turtle, RDF/XML, JSON-LD and Protégé's functional syntax and
  OWL/XML, resumable; `cepheus.Dump("functional", db)` writes them back.
- `cepheus.Module(["https://example.org/park#Laptop"], db)` gives the piece of the axioms and rules a set of classes
  needs, for a template.

[Formulas](docs/book/formulas.md) and [Cepheus from Cesia](docs/book/cesia.md#declare-kinds-on-a-running-database)
show each one at work.

## How it fits

Cepheus is one piece of a small family that works together. [Cesia](https://www-celestial.github.io/cesia-lang/) is the
language its programs are written in. [Centauri](https://www-celestial.github.io/centauri/), the web framework, keeps
its apps' data in Cepheus, and [Ceres](https://www-celestial.github.io/ceres/) shows it in pages that follow each
change live. [Cemacs](https://www-celestial.github.io/cemacs/) edits the code, and
[Ceti](https://www-celestial.github.io/ceti/) tests the web apps in Firefox.

## Learn more

- [Quick start](docs/book/quickstart.md): build Cepheus, start a server and run a first program on it.
- [Basics](docs/book/basics.md): a kind, `Insert`, `Get`, `Update`, `Delete`, `Find`, a link, `Write`, one at a time,
  with no server.
- [Concepts](docs/book/concepts.md): facts, groups, views, questions and forks, in plain words.
- [Cepheus from Cesia](docs/book/cesia.md): every call of the package, and [a real app](docs/book/app.md) of invoices
  and clients, from `cesia new` to production.
- [The server](docs/book/server.md) and [production](docs/book/production.md): tokens and rights, backups, a replica,
  a cluster of three.
- [Rules](docs/book/rules.md), [formulas](docs/book/formulas.md), [the EL reasoner](docs/book/reasoner.md),
  [the file vault](docs/book/vault.md), [RDF](docs/book/rdf.md) and [SPARQL](docs/book/sparql.md).
- [Guarantees](docs/book/guarantees.md): what it promises, exactly, and under which faults.

## Licence

Cepheus is under the [Functional Source License](https://github.com/www-celestial/cepheus/blob/main/LICENSE), FSL-1.1-ALv2. You may use it, change it and build your apps
on it, paid or free. What it doesn't allow is a commercial product or service that does what Cepheus does, such as
Cepheus hosted for others. Two years after each version comes out, that version is also under the Apache License 2.0,
with no such limit. The libraries in `vendor/`, lz4 and Zstandard, keep their own licences.
