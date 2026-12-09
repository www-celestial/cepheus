# Changing your data

An application lives longer than its first schema: a field gets a better name, a number kept as text becomes a
number, a field nobody reads goes away, a link learns which kind it points to. Cepheus makes these changes while the
database serves, from OCaml, from Cesia and from the command line, and a program that still runs with the old schema
gets a clear error rather than wrong data.

There are four changes:

| Change | What it does | How long it takes |
|---|---|---|
| `Rename (old, new)` | the property takes the new name; its id and its facts stay | one group |
| `Migrate (prop, f)` | the property gets another type (or cardinality, or unique flag), each value converted by `f` | a fill in groups, while the writes go on, then one group |
| `Drop name` | the property is retired at once; its facts are retracted afterwards | one group, then a sweep in groups |
| `Alter {...}` | unique or not, the kind a link names and its `on_delete`, `within`, `search` | one group |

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

## From OCaml

```ocaml
open Cepheus

let () =
  let db = Result.get_ok (open_ "shop") in
  let[@warning "-8"] (Ok [ name; age; fax; home; town ]) =
    declare db
      [ prop "client/name" Ttext; prop "client/age" Ttext; prop "client/fax" Ttext; prop "client/home" Tlink; prop "town/name" Ttext ]
  in
  let r =
    Result.get_ok
      (write db
         [ Add (-1, town, Text "Lyon");
           Add (-2, name, Text "Ada"); Add (-2, age, Text "36"); Add (-2, fax, Text "04 78 00 00 00"); Add (-2, home, Link (-1));
           Add (-3, name, Text "Bo"); Add (-3, age, Text "unknown") ])
  in
  let ada = thing r (-2) and bo = thing r (-3) in
  (* the changes of this version of the program: given at every start *)
  let to_int = function Text s -> Option.map (fun n -> Int n) (int_of_string_opt s) | _ -> None in
  let changes =
    [ Rename ("client/name", "client/full_name");
      Migrate (prop "client/age" Tint, to_int);
      Drop "client/fax";
      Alter { name = "client/home"; unique = false; link = Some ("town", Clear); within = None; search = None } ]
  in
  Result.get_ok (migrate db changes);
  Result.get_ok (migrate db changes) (* the next start: all done, nothing to do *);
  let v = view db in
  let age' = Option.get (property v "client/age") in
  Printf.printf "renamed in place: %b\n" (property v "client/full_name" = Some name);
  Printf.printf "Ada's age: %s, Bo's: %s\n"
    (String.concat ", " (List.map Value.to_string (values v ada age')))
    (match values v bo age' with [] -> "none" | l -> String.concat ", " (List.map Value.to_string l));
  Printf.printf "the fax: %s\n" (match property v "client/fax" with None -> "gone" | Some _ -> "still there");
  (* a program with the old schema *)
  (match declare db [ prop "client/name" Ttext ] with Error e -> print_endline (message e) | Ok _ -> ());
  (match declare db [ prop "client/age" Ttext ] with Error e -> print_endline (message e) | Ok _ -> ());
  (match write db [ Add (ada, age, Text "37") ] with Error e -> print_endline (message e) | Ok _ -> ());
  close db
```

```output
renamed in place: true
Ada's age: 36, Bo's: none
the fax: gone
invalid: client/name was renamed client/full_name (a change of the schema): this program's schema is older than the database's: start it with the new one
invalid: client/age is an int since a change of the schema (it was a text): this program's schema is older than the database's: start it with the new one
invalid: client/age is an int since a change of the schema (it was a text): this program's schema is older than the database's: start it with the new one
```

```ocaml signature
type change =
  | Rename of string * string
  | Migrate of prop * (value -> value option)
  | Drop of string
  | Alter of { name : string; unique : bool; link : (string * on_delete) option; within : string option; search : string option }

val migrate : db -> change list -> (unit, error) result   (* each change to its end, in order, then the sweep *)
val sweep : db -> (int, error) result                     (* the retired properties' facts retracted: their number *)
```

A program connected to a server makes the same changes with `Client.migrate c "shop" changes` (the changes as
`Migrate.change`, each with its function): it reads through questions and writes as any program; the server sweeps on
its own.

## From Cesia

The changes go in `migrations` of `Connect` (or `Fork`): they are made before the kinds are declared, so that a field
renamed is not declared again, empty.

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/text

Town = cepheus.Kind("town", {Name: cepheus.Text()})
Client = cepheus.Kind("client", {FullName: cepheus.Text(), Age: cepheus.Int(), Home: cepheus.Link(to = "town", onDelete = "clear")})

Changes = [
  cepheus.Rename("Name", Client.FullName),          (* the field was Name *)
  cepheus.Migrate(Client.Age, (x) -> text.Number(x)), (* a Text, now an Int; missing: no value *)
  cepheus.Drop(Client, "Fax"),
  cepheus.Alter(Client.Home),                       (* a link to towns now *)
]

db = cepheus.Connect("cepheus://localhost:7400/shop", [Town, Client], token = "...", migrations = Changes)?
```

`Rename(from, to)`: `to` is the field as the kind declares it now, `from` its former name in the kind (or a whole
property name, `"person/Name"`). `Migrate(field, fn)`: the field becomes what the kind declares (type, `many`,
`unique`); `fn` gives each new value, `missing` for none, or an `Err` that stops the change (it goes on from where it
stopped at the next start). `Drop(kind, name)`: a field the kind no longer declares. `Alter(field)`: the rest of what
the kind declares (unique, `to`, `onDelete`, `within`, `search`). `cepheus.Change(changes, db)` makes them on a
database already connected; the kinds it connected with are not declared again, so prefer `migrations`. Tests do the
same on forks: `cepheus.Fork(old, [Town, Client], migrations = Changes)` (`cesia/tests/migrate.test.ce`).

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
converts every value). A fill whose function failed stays where it stopped: the next `migrate`, with a mended
function, goes on from there. There is no abort: a change of type is finished, by the same program or the next.

Only the unique flag changes, and nothing else: no fill, one group, which the writer refuses if two things share a
value. A change from many values to one is refused when a thing would have two values.

## Programs with the old schema

The old name of a renamed property, of a dropped one, or of one whose type changed, stays reserved: it is kept as
`cepheus/was` of the property, and no property ever takes it again, so no program can read another property under a
name it knew. A program that starts with the old schema gets `Invalid` at its declaration, saying what became of the
name: `client/name was renamed client/full_name`, `client/fax was dropped`, `client/age is an int since a change of
the schema (it was a text)`. A program that was already running and still holds the old property's id:

- reads and writes a **renamed** property as before (its id did not change);
- is refused at a write of a **retired** property (dropped, or the old one of a change of type), with the same message;
- is refused at a question that names it;
- sees `get` leave it out.

So a program never reads half-converted data, and never writes a value that a change would lose.

## Dropping: retracted, kept in the history

A dropped property is hidden at once; its facts are then retracted by the sweep (a server sweeps every ten seconds, a
program that opens the database at the end of `migrate`). They stay in the history, as every retraction's: a view of a
group before the drop still reads them, and a backup still holds them. To take facts out of the history too, erase
them first ([erasing](api.md#erasing-the-right-to-be-forgotten)). A fact that a link with `on_delete = Refuse` keeps
(the dropped property was the thing's last fact of its kind) stays, and the sweep leaves it.

## Limits

- A name once used stays its property's: swapping two names, or giving a dropped name to a new property, is refused.
- A property that a rule names, or that another is ordered `within`, cannot be changed in type or dropped: change the
  rule or the `within` first. A rename keeps the kind (the part before `/`) unless no link names it and the property
  is in no pair.
- One change of type of a property at a time.
- A server older than this version refuses the changes (it knows neither `cepheus/was` nor `cepheus/migration`); the
  files of an older database open, and change, as any.
