# Concepts

What Cepheus stores, how a program writes and reads it, and what a reader can and cannot see. The examples are Cesia
programs, written with the package of [Cepheus from Cesia](cesia.md), each on a **fork** (a database in the program's
memory, [below](#forks)), so they need no server: each one runs with the blocks before it as one program, and
`test/cesia.sh` checks that it prints what is shown under it. How the engine
does it (the journal, the recovery, the merge, the cache) is in [architecture](architecture.md); the exact promises
are in [guarantees](guarantees.md); every term is also in the [glossary](glossary.md).

## Facts: the entity–attribute–value model

Everything Cepheus stores is a **fact**, a triple `(thing, property, value)`: "invoice 65537 has the total 1,200.00".
This is the **entity–attribute–value model** (EAV): instead of tables with fixed columns, a database is a set of
small statements, each naming one thing, one property of it and one value. The same model is the **triple** of RDF
(subject, predicate, object) and the **datom** of Datomic (entity, attribute, value, transaction, added); in Cepheus
the transaction and the added-or-retracted flag of a datom live in the journal's groups (below), and a view holds the
facts that are true at its group.

- A **thing** (the entity) is a number and nothing else: it has no table and no columns, only the facts about it.
  The database gives thing numbers densely, from 65,536 up, in the order things are made. Dense numbers make "every
  fact of a thing" an array access, not a search ([architecture](architecture.md#indexes-the-runs-and-the-delta)).
- A **property** (the attribute) is itself a thing, numbered from 16 to 65,535, with a name such as `client/city`, a
  type, and two flags (below). Numbers 1 to 5 are the system properties that describe properties and rules, and 6,
  `cepheus/same`, holds the classes of things the rules made the same ([rules](rules.md#equality-classes-of-equal-things)).
- A **value** is atomic and typed: `Int` (a 63-bit signed integer), `Float`, `Bool`, `Text` (bytes; UTF-8 by
  convention, Cepheus does not look inside), `Date` (milliseconds since 1970-01-01 UTC), `Money` (an exact decimal
  kept as an integer of minor units, the number of decimal digits being the property's, 0 to 18) and `Link` (another
  thing: a reference). There is no list and no structure inside a value: a list is several facts of a many-valued
  property, a structure is a thing with its own facts.

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result

Client = cepheus.Kind("client", {Name: cepheus.Text(), City: cepheus.Text()})
Invoice = cepheus.Kind("invoice", {Client: cepheus.Link(), Status: cepheus.Text(), Total: cepheus.Money(2)})
shop = result.Unwrap(cepheus.Fork(cepheus.Empty, [Client, Invoice]))
made = result.Unwrap(cepheus.Write([
  cepheus.Add(cepheus.New(1), Client.Name, "Ada Martin"),
  cepheus.Add(cepheus.New(2), Invoice.Client, cepheus.New(1)),
  cepheus.Add(cepheus.New(2), Invoice.Total, 1200),
], shop))
io.Print(made)
io.Print(cepheus.Get(Invoice, made.Things[2], shop))
io.Print(cepheus.Get(Client, made.Things[1], shop))
```

```text
{Group: 3, Things: [65536, 65537]}
Ok({Client: 65536, Status: missing, Total: 1200.0})
Ok({Name: "Ada Martin", City: missing})
```

One group wrote three facts: `(65536, client/Name, "Ada Martin")`, `(65537, invoice/Client, 65536)` and
`(65537, invoice/Total, 1200.00)`. The invoice links to Ada by her number; its total is kept as 120000 minor units of
two digits, 1,200.00, which Cesia reads back as a Float. A field with no fact is `missing`: there is no NULL stored.
The fork's groups 1 and 2 declared the system's properties, then the kinds' (`client/Name` is property 16, a thing
too: its name, its type and its two flags are facts of it).

## Properties and the schema

A property is described by four facts about its thing: `cepheus/name` (1, a text, unique), `cepheus/type` (2, the
type's code), `cepheus/many` (3) and `cepheus/unique` (4). So the **schema** (the list of properties and their types)
is data like any other: declaring a property is writing these four facts, a change of schema is a group kept in the
journal like every write, and the schema can be read and queried like the rest. `cepheus.Connect` (and
`cepheus.Fork`) declares the properties of the kinds it is given that do not exist yet, in one group
([kinds](cesia.md#kinds-and-the-values-they-hold)).

- **one-valued** (the default; the **cardinality** is one): adding a value retracts the old one in the same group;
- **many-valued** (`many = true`, as `cepheus.Link(many = true)`): the property holds a set of values, a list in Cesia;
- **unique** (`unique = true`): no two things have the same value, checked on the state after each group.

The writer enforces these rules on property things: a property needs both a name and a type; its type and its
cardinality never change (declare another property instead); it can become unique only if no two things share a
value; it can be removed (its name and type retracted) only once nothing has a value for it. To rename a property,
give it another type, or drop it while the database serves, see [changing your data](changes.md): a change of type
fills a new property, then gives it the name.

## Groups: a write is a transaction

A **transaction** is a unit of work that a database applies entirely or not at all. In Cepheus a write is a **group**:
a list of operations applied **atomically** (all or nothing), with who wrote it (`by`, a number the application
chooses, 0 by default) and why (`why`, a text, empty by default): `cepheus.Write(ops, db, by = 0, why = "")`, and
`Insert`, `Update` and `Delete`, each one group. The writer gives each group the next number (1, 2,
3, ... with no gap) and the database's clock, and resolves it into **changes**: additions and retractions of exact
facts. The **journal**, a file the database only ever appends to, keeps those changes; replaying the journal applies
them again and never recomputes anything.

- `cepheus.Add(thing, property, value)`: on a one-valued property, it also retracts the value the thing had;
- `cepheus.Retract(thing, property, value)`;
- `cepheus.Expect(thing, property, value)`: the group fails with Code `"conflict"` unless the fact holds before the
  group; `cepheus.Expect(thing, property)`: unless the thing has no value for the property. Every `Expect` of a group
  is checked against the state just before the group, wherever it sits in the list.
- `cepheus.Incr(thing, property, by = 1, into = missing)`: a counter that the group increments. The thing's value of a
  one-valued `Int` property (none counts 0) grows by `by`, read by the writer at that point of the group, and
  `into = [thing2, property2]` adds the new value there too; it resolves into the changes an `Add` of the new value
  makes. Groups that increment one counter at the same time never conflict: each reads what the group before it left.

`cepheus.New(k)` in a thing position or as a link's value is a **new thing** of this group: the new things are given
the next thing numbers in the order they first appear, and the receipt says which (`Things[k]`, as above). An `Add`
of a fact that already holds, or a `Retract` of one that does not, changes nothing; a group whose operations change
nothing still takes a number.

A retraction erases nothing: it is a change of a later group, and the journal keeps every group. (Taking a fact out of
the history too is another operation, `cepheus.Erase`, for the right to be forgotten:
[erasing](cesia.md#erasing-a-thing-the-right-to-be-forgotten).) A rename, an `Add` of a new name on a one-valued
property, is resolved by the writer into two changes of its group, the old name retracted and the new one added, and
the journal keeps both. Who, when and why are kept with each group in the journal; they are not facts of the views (a
question cannot ask "what did 7 change yesterday" yet).

## Views

A **view** is the exact state after one group: every fact that the groups 1 to n left true, and nothing of the groups
after n. It never changes once taken, taking one is free (one atomic read), and reading it needs no lock, from any
thread or domain (an OCaml 5 domain is a thread of execution that runs in parallel with the others on its own core).
A read (`Get`, `Find`) reads the newest **durable** view: it holds only groups whose journal frame is on the disk. A view stays valid
as long as it is held, however many groups come after it; the memory it keeps is only what differs from the newer
views (a persistent data structure, [architecture](architecture.md#indexes-the-runs-and-the-delta)).

![Three groups of one client, #65536, side by side: group 3 adds its name Ada Martin and its city Lyon; group 4 retracts Ada Martin and adds Ada Durand; group 5 retracts Lyon and adds Paris. Under each group, the view after it: Ada Martin in Lyon, then Ada Durand in Lyon, then Ada Durand in Paris. A reader holding the view at group 4 keeps reading Lyon while group 5 is written.](images/groups-views.svg)

## Isolation: exactly what a reader and a writer see

**Isolation** says what one transaction can see of the others running at the same time. The standard levels, from
weak to strong: read committed (each read sees the data committed when it runs), **snapshot isolation** (every read
of a transaction sees the snapshot taken at its start, and a transaction fails if another one wrote the same item
after that start: "first committer wins"), **serializable** (the result equals some execution of the transactions one
at a time), and **strict serializability** (serializable in an order that also respects real time: a transaction
that finished before another started comes first). Cepheus gives these, exactly:

1. **Groups are strictly serializable** (G4). One writer per database applies the groups one at a time, each on the
   state the previous one left, in the order of their numbers, and a number is given when the writer takes the group,
   after the client submitted it. A group's only reads are its `Expect`s, checked against the newest state at the
   moment it is applied.
2. **A view is a snapshot of a committed prefix** (G5). Every read of one view sees the state after group n, all of
   it: no read sees half a group, two reads of the same view never disagree (no non-repeatable read, no phantom inside
   a view), and a read never waits for a write nor makes one wait. A fiber's successive reads never go back; after
   `cepheus.Write` returned `Ok` for group n, every read made afterwards sees n (read your writes).
3. **A read-then-write (read a view, then write a group) is validated only by its `Expect`s.** This is optimistic
   concurrency control: read without locks, and let the writer check at the end that what was read still holds. If
   the group states with `Expect` every fact it relied on (`Expect(thing, property, value)`) and every absence it
   relied on (`Expect(thing, property)`), the whole read-then-write is serializable. What is not stated is not checked:
   - a **lost update**: two clients read a balance of 100 and each writes 100 + x with no `Expect`; both groups
     succeed and one addition is lost. Snapshot isolation would refuse the second (first committer wins); Cepheus does
     not, because a one-valued `Add` replaces whatever value is there;
   - a **phantom**: a question's answer is a set (the invoices of a client), and an `Expect` names one fact, so a new
     matching fact written meanwhile is not seen. To protect a set, keep a fact that every writer of the set expects
     and changes, such as a version number on the client (the "materialize the conflict" technique of Fekete et al.
     2005).

The classic case that snapshot isolation lets through, **write skew**: two doctors are on call, and each goes off call
if the other stays. Under snapshot isolation (Oracle's SERIALIZABLE, PostgreSQL's REPEATABLE READ) both transactions
see two doctors on call, write different rows, and both commit: nobody is on call. In Cepheus each writes its change
with an `Expect` on the other's fact; the writer applies one, and the other's `Expect` no longer holds:

```cesia norun
Doctor = cepheus.Kind("doctor", {OnCall: cepheus.Bool()})
ward = result.Unwrap(cepheus.Fork(cepheus.Empty, [Doctor]))
both = result.Unwrap(cepheus.Write([cepheus.Add(cepheus.New(1), Doctor.OnCall, true), cepheus.Add(cepheus.New(2), Doctor.OnCall, true)], ward)).Things
alice = both[1]
bob = both[2]
off = (me, other) -> cepheus.Write([cepheus.Expect(other, Doctor.OnCall, true), cepheus.Add(me, Doctor.OnCall, false)], ward, by = me)
io.Print(off(alice, bob))
io.Print(off(bob, alice))
```

```text
Ok({Group: 4, Things: []})
Err({Kind: "cepheus", Code: "conflict", Message: "#65536 does not have true for doctor/OnCall (property 16)"})
```

## Questions

A **question** is a **conjunctive query**: a list of **patterns** `[thing, property, value]` in which the thing and
the value are either constants or **variables** (in Cesia, the parameters of the question's function). The answer is
every **binding** (a value for each variable) that makes every pattern a fact of the view, each binding once (G11). A
variable in a thing position is a link; a variable's type comes from the properties it appears with. `Above`, `Below`
and `Between` keep a range of a variable whose values are numbers (an int, a date, money, a link as its thing number,
a float in IEEE 754's totalOrder). Beside its patterns, a question may hold conditions (`Not`, `Or`, `In`, `Prefix`, `Less` between two
variables) and `Optional` patterns, whose variable is **missing** in a row where the thing has no value of the
property, as SQL's `LEFT JOIN` gives a NULL ([Cepheus from Cesia](cesia.md#less-lessorequal-and-optional)).

Answering such a question means **joining** the patterns: matching their shared variables. Cepheus uses one join
algorithm, **Generic Join**, which binds one variable at a time and, for each, enumerates only the smallest set of
candidates a pattern offers and checks each against the other patterns. It is **worst-case optimal**: its work is
bounded by the largest answer the question could have on data of that size (the AGM bound), even for cyclic patterns
such as triangles, where a plan of joins two at a time can build far more intermediate rows than the answer
([under the hood](architecture.md#questions)).

```cesia norun
books = result.Unwrap(cepheus.Fork(cepheus.Empty, [Client, Invoice]))
cities = result.Unwrap(cepheus.Write([cepheus.Add(cepheus.New(1), Client.City, "Lyon"), cepheus.Add(cepheus.New(2), Client.City, "Paris")], books)).Things
for x in [[cities[1], "unpaid", 120], [cities[1], "paid", 50], [cities[2], "unpaid", 70], [cities[1], "unpaid", 30]]
  result.Unwrap(cepheus.Insert(Invoice, {Client: x[1], Status: x[2], Total: x[3]}, books))
end
(* the unpaid invoices of the clients of Lyon, and their totals *)
unpaid = (c, i, total) -> {
  Where: [[c, Client.City, "Lyon"], [i, Invoice.Client, c], [i, Invoice.Status, "unpaid"], [i, Invoice.Total, total]],
  Give: {Invoice: i, Total: total},
}
io.Print(cepheus.Find(3, unpaid, books))
(* the same patterns, their totals summed where the question runs: one row *)
io.Print(cepheus.Find(3, (c, i, total) -> {Where: unpaid(c, i, total).Where, Give: {Sum: cepheus.Sum(total)}}, books))
```

```text
Ok([{Invoice: 65538, Total: 120.0}, {Invoice: 65541, Total: 30.0}])
Ok([{Sum: 150.0}])
```

![On the left, the 14 facts of the view, one a row (thing, property, value); on the right, the question's 4 patterns with the number of facts each matches alone, and its 2 answers. A number beside a fact names the answers that use it: the city of Lyon serves both, the 3 facts of invoice 65538 answer 1, those of invoice 65541 answer 2; the paid invoice and those of Paris match some patterns, not all.](images/facts-question.svg)

## Forks

A **fork** is a temporary state that starts at a view: it is written with the same calls (`Insert`, `Update`,
`Write`), under the same checks (the same function resolves its groups), and nothing it does reaches the journal or
any file (G8). Making one copies nothing but, for a fork of a fork, one bit a thing the parent touched: a view is a
persistent value, and the fork's writes make new versions beside it (structural sharing: the new version shares every
part it did not change with the old one). `cepheus.Fork(cepheus.Empty, kinds)` is an empty database for a unit test;
`cepheus.Fork(db)` forks a fork, or a database the program reads on the server's machine; a fork is never merged
back (to keep what was tried, write the same operations to the database: one way to write).

```cesia norun
start = result.Unwrap(cepheus.Fork(cepheus.Empty, [Client, Invoice]))
inv = result.Unwrap(cepheus.Insert(Invoice, {Status: "unpaid"}, start))
what = result.Unwrap(cepheus.Fork(start))
result.Unwrap(cepheus.Update(Invoice, inv, {Status: "paid"}, what))
io.Print("fork:", result.Unwrap(cepheus.Get(Invoice, inv, what)).Status, "database:", result.Unwrap(cepheus.Get(Invoice, inv, start)).Status)
```

```text
fork: paid database: unpaid
```

## Databases

A database is a directory: its journal, its runs (sorted copies of the state, in levels, that spare a restart most of
the journal), and a lock. One process at a time opens it (G9): the server that holds it; a command that opens the
directory itself (`cepheus load DIR`, `cepheus compact DIR`) while a server holds it gets `busy`. A server may hold
many databases; what a database is for (an application, a customer, a data set) is the application's choice. A
connection reaches one database, the one its address names (`cepheus://srv1:7400/shop`), and a question reads one
database.

## Further reading

- The model: Weiss, Karras, Bernstein, Hexastore (PVLDB 2008) and Neumann, Weikum, RDF-3X (PVLDB 2008) for triples
  and their indexes; Datomic's documentation for datoms and database values.
- Isolation: Berenson et al., "A Critique of ANSI SQL Isolation Levels" (SIGMOD 1995); Adya's thesis (MIT 1999);
  Fekete et al., "Making Snapshot Isolation Serializable" (TODS 2005); Kung and Robinson, "On Optimistic Methods for
  Concurrency Control" (TODS 1981); Herlihy and Wing, "Linearizability" (TOPLAS 1990).
- Joins: Ngo, Ré, Rudra, "Skew Strikes Back" (SIGMOD Record 2013); Atserias, Grohe, Marx (FOCS 2008).
- Forks: Driscoll et al., "Making Data Structures Persistent" (JCSS 1989); Okasaki, "Purely Functional Data
  Structures" (1998).

Full entries, with links: [references](references.md).
