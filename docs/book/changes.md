# Changing your data

An application lives longer than its first schema: a field gets a better name, a number kept as text becomes a
number, a field nobody reads goes away, a link learns which kind it points to. Cepheus makes these changes while the
database serves, from Cesia and from the command line, and a program that still runs with the old schema
gets a clear error rather than wrong data.

There are four changes:

| Change | What it does | How long it takes |
|---|---|---|
| `cepheus.Rename(from, to)` | the property takes the new name; its id and its facts stay | one group |
| `cepheus.Migrate(field, fn)` | the property gets another type (or cardinality, or unique flag), each value converted by `fn` | a fill in groups, while the writes go on, then one group |
| `cepheus.Drop(kind, name)` | the property is retired at once; its facts are retracted afterwards | one group, then a sweep in groups |
| `cepheus.Alter(field)` | unique or not, the kind a link names and its `onDelete`, `within`, `search` | one group |

Each change is **idempotent**: it does what the state it finds needs, and nothing once it is done. So a program gives
its changes at every start, before it declares its kinds, and the first program to start makes them: the others wait,
or find them done.

The design is built on proven work: the states of
[F1's online schema change](https://research.google/pubs/online-asynchronous-schema-change-in-f1/) (Rae et al., VLDB
2013), in which the old and the new schema coexist and every write is checked against the state it is written in;
[pgroll](https://github.com/xataio/pgroll)'s expand and contract (Apache-2.0); [gh-ost](https://github.com/github/gh-ost)'s
copy in batches while the writes go on, the rows written meanwhile copied again, then a cut-over (MIT); Django's
`RenameField`, `AlterField` and `RemoveField` (BSD), each operation idempotent by the state it finds; Datomic's schema
alteration, where a renamed attribute keeps its facts; and the reserved names of Protocol Buffers, where a name once
used is never given to another field. The code is Cepheus's own.

## From Cesia

The changes go in `migrations` of `Connect` (or `Fork`): they are made before the kinds are declared, so that a field
renamed is not declared again, empty. Here a first version of a program writes two clients; the next version, at its
start, renames a field, turns a text into an int, drops a field and makes a link name its kind:

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result
use std/sys
use std/text

Town = cepheus.Kind("town", {Name: cepheus.Text()})
(* the first version of the program *)
Old = cepheus.Kind("client", {Name: cepheus.Text(), Age: cepheus.Text(), Fax: cepheus.Text(), Home: cepheus.Link()})
first = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Town, Old], token = sys.Env("CEPHEUS_TOKEN")))
lyon = result.Unwrap(cepheus.Insert(Town, {Name: "Lyon"}, first))
ada = result.Unwrap(cepheus.Insert(Old, {Name: "Ada", Age: "36", Fax: "04 78 00 00 00", Home: lyon}, first))
bo = result.Unwrap(cepheus.Insert(Old, {Name: "Bo", Age: "unknown"}, first))
cepheus.Close(first)

(* the next version: its kinds, and the changes that lead to them, given at every start *)
Client = cepheus.Kind("client", {FullName: cepheus.Text(), Age: cepheus.Int(), Home: cepheus.Link(to = "town", onDelete = "clear")})
Changes = [
  cepheus.Rename("Name", Client.FullName),          (* the field was Name *)
  cepheus.Migrate(Client.Age, (x) -> text.Number(x)), (* a Text, now an Int; missing: no value *)
  cepheus.Drop(Client, "Fax"),
  cepheus.Alter(Client.Home),                       (* a link to towns now *)
]
db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Town, Client], token = sys.Env("CEPHEUS_TOKEN"), migrations = Changes))
io.Print(cepheus.Get(Client, ada, db))
io.Print(cepheus.Get(Client, bo, db))
(* the next start: every change done, nothing to do *)
io.Print(result.IsOk(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Town, Client], token = sys.Env("CEPHEUS_TOKEN"), migrations = Changes)))
(* a program still at the first version *)
io.Print(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Town, Old], token = sys.Env("CEPHEUS_TOKEN")))
```

```text
Ok({FullName: "Ada", Age: 36, Home: 65536})
Ok({FullName: "Bo", Age: missing, Home: missing})
true
Err({Kind: "cepheus", Code: "invalid", Message: "client/Name was renamed client/FullName (a change of the schema): this program's schema is older than the database's: start it with the new one"})
```

`Name` became `FullName` in place: Ada's thing and its other facts did not move. Her age is an int now; Bo's
`"unknown"`, which `text.Number` does not read, became no value. The fax is gone from the kind, and its facts are
retracted by the sweep. A program that still declares `Name` is refused at `Connect`, told what became of the name.

`Rename(from, to)`: `to` is the field as the kind declares it now, `from` its former name in the kind (or a whole
property name, `"person/Name"`). `Migrate(field, fn)`: the field becomes what the kind declares (type, `many`,
`unique`); `fn` gives each new value, `missing` for none, or an `Err` that stops the change (it goes on from where it
stopped at the next start). `Drop(kind, name)`: a field the kind no longer declares. `Alter(field)`: the rest of what
the kind declares (unique, `to`, `onDelete`, `within`, `search`). `cepheus.Change(changes, db)` makes them on a
database already connected; the kinds it connected with are not declared again, so prefer `migrations`. Tests do the
same on forks: `cepheus.Fork(old, [Town, Client], migrations = Changes)` (`cesia/tests/migrate.test.ce`).

### New kinds while the database serves: `Declare`

A program that adds a kind to a database already open (a template, a plugin, a page that brings its own fields)
declares it with `cepheus.Declare(kinds, db)`, without a new `Connect`: what the database lacks is added in one group,
what it holds already as declared is left as it is, so a program declares at each start. A field declared already as
another type is refused, naming the property: its type changes by a `Migrate`, never by a declaration.
`cepheus.Schema(db)` gives the properties and rules with their numbers, and `Free`, how many numbers are left of the
65,520 a database has ([Declare](cesia.md#declare-kinds-on-a-running-database)).

### An RDF attribute that changes its type: `Migrate(..., from = ...)`

A predicate's property is named by its datatype (`https://shop.example/price` as an Int is not the same property as
the same predicate as a Float: [RDF from a program](cesia.md#rdf-from-a-program-predicate-thing-and-iriof)), so a
change of its type is a change from one property to another: `cepheus.Migrate(priceF, (x) -> x * 1.0, from = price)`
fills `priceF` from `price`'s values, in groups while the writes go on, switches in one small group, then retracts `price`'s
facts (kept in the history) in groups of a batch each (500 things), so that no group is too large for a server's frame,
and ends the change in a last small group; `price` stays declared, so a change back fills it again. It runs as every
change of type does (below), with this difference after the switch: a value that a program still writes to `price`
before the end is converted and moved to `priceF`, beside the values the thing has there; a value it retracts from
`price` once its thing was emptied is no longer there, so `priceF` keeps it. If `priceF` holds values when the change
starts (the change ran before, and an old program wrote `price` since), they are kept, and `price`'s are moved beside
them, a batch a group. Write to `priceF` directly only once the change has ended: until a thing's `price` is emptied, a
write to its `price` converts the thing again whole, and a value written straight to its `priceF` is lost with the
converted ones (the history keeps it). The change needs a server of protocol 16: at an older one it is refused before
anything of it is sent.

## From the command line

On a database no server holds:

```text
cepheus migrate shop rename client/name client/full_name
cepheus migrate shop retype client/age int
cepheus migrate shop drop client/fax
cepheus migrate shop alter client/home --link town:clear
```

`retype` converts with built-in conversions (text to int, float, bool, date in ISO 8601, money; int to float, money,
date, text; float to int when whole, money, text; any type to text) and says how many values did not convert: those
things have no value of the new type. `cepheus migrate --help` lists them.

## How a change of type runs

A change of type cannot happen in place: a property has one type, and the old values must stay readable until the new
ones are there. So `Migrate` goes through states, each kept as a fact of the property things (`cepheus/migration`):

1. **Expand.** One group declares a new property, `client/age~new` of the new type, and a **stamp**,
   `client/age~stamp`, an int that belongs to no kind. From this group on, the writer applies one rule to every group:
   a group that changes a thing's `client/age` sets the thing's stamp to its number and retracts its `client/age~new`.
2. **Fill.** The program walks the things that hold `client/age` by id, a batch at a time (500 things), converts their
   values with the function, and writes one group per batch that expects each thing's stamp as it read it, retracts the
   stamp, adds the new values, and moves a cursor kept in the record. A write that came between the read and the group
   changes the stamp: the group is refused, and the batch is read again. Then it converts the things that have a stamp
   (written meanwhile), as gh-ost copies the rows again from its binlog.
3. **Switch.** One group, which the writer refuses while some thing still has a stamp: the old property is renamed
   `client/age~P` and retired, the new one takes the name `client/age`, the stamp is undeclared. Old and new are both
   readable until it: the old one by its name, the new one as `client/age~new`.
4. **Contract.** The retired property's facts are retracted by the sweep, in groups of 1,000 (why: `cepheus: sweep
   client/age`): they stay in the history.

The record holds a **lease**: the program that fills it, and until when (30 s, renewed at every batch). A second
program that starts the same change waits while the lease holds, and takes the fill over once it has lapsed: the first
one was killed. A fill killed (kill -9, a power loss) is resumed from its cursor at the next start, its groups being
whole or absent as any group's (`test/migrate.ml` kills a filling process and checks that the next start resumes and
converts every value). A fill whose function failed stays where it stopped: the next start, with a mended function,
goes on from there. There is no abort: a change of type is finished, by the same program or the next.

Only the unique flag changes, and nothing else: no fill, one group, which the writer refuses if two things share a
value. A change from many values to one is refused when a thing would have two values.

## Programs with the old schema

The old name of a renamed property, of a dropped one, or of one whose type changed, stays reserved: it is kept as
`cepheus/was` of the property, and no property ever takes it again, so no program can read another property under a
name it knew. A program that starts with the old schema gets an `Err` of Code `"invalid"` at `Connect`, saying what
became of the name: `client/Name was renamed client/FullName`, `client/Fax was dropped`, `client/Age is an int since a
change of the schema (it was a text)`. A program that was already running and still holds the old property's id:

- reads and writes a **renamed** property as before (its id did not change);
- is refused at a write of a **retired** property (dropped, or the old one of a change of type), with the same message;
- is refused at a question that names it;
- sees `Get` leave it out.

So a program never reads half-converted data, and never writes a value that a change would lose.

## Dropping: retracted, kept in the history

A dropped property is hidden at once; its facts are then retracted by the sweep (a server sweeps every ten seconds,
`cepheus migrate` at its end). They stay in the history, as every retraction's: a view of a group before the drop
still reads them, and a backup still holds them. To take facts out of the history too, erase them first
([erasing](cesia.md#erasing-a-thing-the-right-to-be-forgotten)). A fact that a link with `onDelete = "refuse"` keeps
(the dropped property was the thing's last fact of its kind) stays, and the sweep leaves it.

## Limits

- A name once used stays its property's: swapping two names, or giving a dropped name to a new property, is refused.
- A property that a rule names, or that another is ordered `within`, cannot be changed in type or dropped: change the
  rule or the `within` first. A rename keeps the kind (the part before `/`) unless no link names it and the property
  is in no pair.
- One change of type of a property at a time.
- A server older than this version refuses the changes (it knows neither `cepheus/was` nor `cepheus/migration`); the
  files of an older database open, and change, as any.
