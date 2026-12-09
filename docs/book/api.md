# API

The library is `cepheus` (dune); its interface is `src/cepheus.mli`, and every name below is there. The modules it
also exports (`Cepheus.Journal`, `Cepheus.Store`, ...) are internals for the tests, the tools and the benchmarks; they
may change: [internals](internals.md). Every error message, where it comes from and what to do:
[errors](errors.md). Every limit and default: [limits](limits.md). The examples are whole programs; `dune test` runs
each one and checks the output shown under it.

## Values and errors

```ocaml signature
type value = Int of int | Float of float | Bool of bool | Text of string | Date of int | Money of int | Link of int
type typ = Tint | Tfloat | Tbool | Ttext | Tdate | Tmoney of int | Tlink
type error =
  | Conflict of string     (* an Expect did not hold *)
  | Invalid of string      (* a wrong type, an unknown thing or property, a schema rule, a malformed question *)
  | Not_unique of string   (* a value of a unique property is taken *)
  | Damaged of string      (* the files lost or changed durable data, or a page of a run does not check *)
  | Io of string           (* the disk failed: the database stopped; close it and open it again *)
  | Busy of string         (* the database is open in another process *)
  | Closed                 (* the database was closed *)
  | Timeout of string      (* a question passed the time it was given (~timeout) *)
val message : error -> string
```

| value | meaning | its index word (see `fold`) |
|---|---|---|
| `Int n` | a 63-bit signed integer (OCaml's `int`) | n |
| `Float f` | an IEEE 754 double; equal means the same 64 bits (so `nan` equals itself, `0.0` differs from `-0.0`) | a dictionary number |
| `Bool b` | | 0 or 1 |
| `Text s` | any bytes (UTF-8 by convention; never looked inside) | a dictionary number |
| `Date ms` | an instant, milliseconds since 1970-01-01 UTC | ms |
| `Money m` | an exact decimal: m minor units, the number of digits being the property's (`Tmoney 2`: `Money 120000` is 1,200.00) | m |
| `Link e` | another thing of the same database (a negative e is a new thing of the same group) | e |

A property's type is a `typ`; `Tmoney d` takes 0 to 18 digits. `message e` is the text of an error, its kind first:
`"conflict: "`, `"invalid: "`, `"not unique: "`, `"damaged: "`, `"input/output error: "`, `"busy: "`, `"timeout: "`,
and `"the database is closed"`.

## Databases and views

| function | what it does |
|---|---|
| `open_ : string -> (db, error) result` | opens the database in a directory, creating the directory (and its parents) and the database if missing; after a crash, recovers: the newest chain of runs that checks, then the journal after it ([operations](operations.md#opening-and-recovery)). Errors: `Busy` (another process holds it, or this process under any path that names the same directory: a symbolic link, `DIR/.`, `x/../DIR`), `Damaged` (durable data lost or changed: it does not open), `Io` |
| `close : db -> unit` | waits for the writes in flight and for a merge under way (it is installed), closes the journal, leaves the clean-close marker if no fsync failed, takes the runs' pages out of the cache, releases the lock. Views taken before stay readable (their pages are read again from the files). A second `close` does nothing (it neither leaves the marker nor releases the lock again: another engine may have the database open by then). A fork has nothing to close |
| `view : db -> view` | the newest durable state (for a fork, its newest state). Free: one atomic read |
| `group : view -> int` | the number of the last group in a view |
| `fork : view -> db` | a temporary state starting at a view: the same reads and writes, the same checks, nothing on any file (G8). Free; a fork of a fork works |
| `empty : view` | the state of a new database: group 1, the five system properties. `fork empty` is a database for a unit test |
| `open_on : Disk.t -> string -> (db, error) result` | `open_` on another implementation of the disk, such as the simulated one (`Sim_disk.disk`) |

```ocaml
open Cepheus

let () =
  let db = Result.get_ok (open_ "data/shop") in
  let[@warning "-8"] (Ok [ name ]) = declare db [ prop "client/name" Ttext ] in
  let r = Result.get_ok (write db ~by:7 ~why:"signup" [ Add (-1, name, Text "Ada") ]) in
  Printf.printf "receipt: group %d, new things %s\n" r.group
    (String.concat ", " (List.map (fun (k, id) -> Printf.sprintf "%d -> %d" k id) r.things));
  Printf.printf "view at group %d\n" (group (view db));
  (match snapshot db with Ok () -> print_endline "merged into a snapshot" | Error e -> print_endline (message e));
  Printf.printf "notes: %d\n" (List.length (notes db));
  close db;
  (match write db [ Add (thing r (-1), name, Text "Ada M.") ] with
   | Ok _ -> ()
   | Error e -> Printf.printf "after close: %s\n" (message e));
  (match verify "data/shop" with Ok n -> Printf.printf "verify: %d groups\n" n | Error e -> print_endline (message e));
  let db = Result.get_ok (open_ "data/shop") in
  Printf.printf "reopened at group %d\n" (group (view db));
  close db
```

```output
receipt: group 3, new things -1 -> 65536
view at group 3
merged into a snapshot
notes: 0
after close: the database is closed
verify: 3 groups
reopened at group 3
```

## Writing

```ocaml signature
type op =
  | Add of int * int * value               (* thing, property, value; on a one-valued property, retracts the old value *)
  | Retract of int * int * value
  | Expect of int * int * value option     (* Some v: the fact holds before the group; None: the thing has no value *)
  | Incr of int * int * int * (int * int) option   (* thing, property, by, into: a counter the group increments *)
  | Delete of int * string                 (* thing, kind: its facts of the kind retracted, the links followed *)
  | Erase of int * string                  (* thing, kind: a Delete whose things leave the history on the disk too *)
type receipt = { group : int; things : (int * int) list }   (* the group's number; its new things, (-k, id) *)
val write : db -> ?by:int -> ?why:string -> op list -> (receipt, error) result
val thing : receipt -> int -> int
```

`write db ~by ~why ops` applies the operations as one group, all or nothing (G2). `by` (0 by default) and `why` (`""`
by default) are kept with the group in the journal. On a database, `write` blocks the calling thread until the group
is durable: `Ok` means the group survives any crash (G1), and every view taken afterwards holds it. On a fork, it
returns at once. The group's number is given when the writer takes it; groups are applied one at a time in that order
(G4).

- **New things**: a negative number in a thing position, or inside a `Link`, is a new thing of this group; each
  distinct negative number gets the next thing number, in the order of first appearance. `thing r (-k)` is the number
  `-k` was given (`Not_found` if `-k` was not in the group); it walks the receipt's list `r.things`, so for a large
  group read the list once into a table.
- **One-valued properties**: an `Add` retracts the thing's other values for the property in the same group (the
  journal records the retraction).
- **No-ops**: an `Add` of a fact that holds, or a `Retract` of one that does not, records nothing; a group of no-ops
  still takes a number.
- **`Expect`** is checked against the state before the group (wherever it sits in the list), by the writer, on the
  newest state: it is how a read-then-write states what it read ([concepts](concepts.md#isolation-exactly-what-a-reader-and-a-writer-see)).
- **Unique** values are checked on the state after the whole group, so a group may move a unique value from one thing
  to another.
- **`Incr (thing, property, by, into)`** is a counter that the group increments: the thing's value of a one-valued
  `Int` property (none counts 0) grows by `by` (negative counts down), read by the writer at that point of the group,
  so a second `Incr` of the same counter in the group reads the first one's value. `into = Some (thing', property')`
  also adds the new value as `(thing', property')`, an `Int` property, one-valued or not; `thing'` may be a new thing
  of the group. Groups that increment one counter at the same time never conflict and never skip a value: each reads
  the value the group before it left, and a refused group leaves the counter as it was. In the journal it is what it
  did: the old value retracted and the new one added, as an `Add` would.
- **`Delete (thing, kind)`** deletes a thing of a kind: every fact of the thing of a property of that kind (the
  kind of `client/name` is `client`, its name before the first `/`) that a write asserted is retracted, by the writer,
  at that point of the group; then, as for any group that leaves a thing with no such fact, the links that name the
  kind and link to it follow their `on_delete` ([links that name a kind](#links-that-name-a-kind-foreign-keys)). A
  thing with no fact of the kind: nothing to retract. In the journal it is what it did: the retractions.
- **`Erase (thing, kind)`** is a `Delete (thing, kind)` whose things are erased: the thing, and every thing a
  `cascade` deletes with it, loses its facts of the kind in the state at once, and in the history on the disk at the
  next compaction ([erasing](#erasing-the-right-to-be-forgotten)). A link with `refuse` refuses it as it refuses a
  `Delete`.

An invoice takes the next number in the group that makes it, and a refused group takes none:

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ last; number; status ]) =
    declare db [ prop "counter/last" Tint; prop ~unique:true "invoice/number" Tint; prop "invoice/status" Ttext ] in
  let counter = thing (Result.get_ok (write db [ Add (-1, last, Int 0) ])) (-1) in
  let invoice ops = write db (Incr (counter, last, 1, Some (-1, number)) :: Add (-1, status, Text "unpaid") :: ops) in
  let a = thing (Result.get_ok (invoice [])) (-1) in
  (match invoice [ Expect (counter, status, Some (Text "closed")) ] with Error e -> print_endline (message e) | Ok _ -> ());
  let b = thing (Result.get_ok (invoice [])) (-1) in
  let v = view db in
  Printf.printf "numbers %s and %s, the counter at %s\n" (Value.to_string (List.hd (values v a number)))
    (Value.to_string (List.hd (values v b number))) (Value.to_string (List.hd (values v counter last)));
  match write db [ Incr (counter, status, 1, None) ] with Error e -> print_endline (message e) | Ok _ -> ()
```

```output
conflict: #65536 does not have "closed" for invoice/status (property 18)
numbers 1 and 2, the counter at 2
invalid: Incr counts on a one-valued int property of the program's: invoice/status is a text
```

Errors: `Conflict` (an `Expect`); `Invalid` (a value of the wrong type, a thing that was never made, a link to
nothing, a link that names a kind to a thing that is not of it, a deletion a link refuses, a `Delete` and its links
past the group's work budget, a `Delete` of a new thing or of a kind with no property, an `Expect` on a new thing, an `Incr` of a property that is not an `Int` of the program's (one-valued for the
counter) or whose sum passes the 63 bits of an int, a property that does not exist, a system property on an ordinary thing, an
ordinary property on a property thing, a schema rule, a group whose journal frame would pass 256 MiB); `Not_unique`;
`Damaged` (a page of a run that the group needed could not be read or does not check: the group is not written, the
writer goes on); for a database also `Io` (the disk failed: this group and every later one fail, until the database
is closed and opened again; for a large group, a disk error while its run file is written fails that group only, and
the writer goes on) and `Closed`. On a fork, a page that cannot be read raises `Unreadable` instead of returning
`Damaged`. The messages: [errors](errors.md).

**Loading.** A load is the same `write`, of large groups. A group of 20,000 operations and more, all of them `Add`,
none of a system property, takes a faster path inside the writer: its facts are sorted in arrays (a counting sort and a
stable radix sort) and merged at once with the delta and the newest runs into a run file, without a persistent map per
fact ([architecture](architecture.md#large-groups)). The result and the errors are those of any group: on any doubt
(an error, an `Add` of a one-valued property to a thing that exists, two values of a one-valued property for one new
thing, a unique value taken or given twice) the group goes the ordinary way, which decides as always. Write a load as a
few large groups (each confirmed once, with one fsync), not as millions of small ones: 10 million facts in two groups
load in 4.1 to 5.6 s (the median of a series, depending on the disk), in 113,636 groups of one client each in 112 s
([benchmarks](benchmarks.md#the-load-in-parallel-and-without-copies-2026-11-08-at-10-million-facts)). A large group
holds the writer while it is merged (about a second at 10 million facts, most of it the disk), and needs its
operations and 26 bytes a fact of compact arrays in memory at once (1.46 GB at the peak for 9.4 million additions, 0.88
of it the caller's list, which `write` lets go once the group is mapped); its frame is written by pieces.
To bound the memory, write a load as groups of a few hundred thousand facts, from two threads so that one builds its
next group while the writer takes the other's: each group is atomic (G2 holds a group, not the load), the runs of the
groups stay side by side until 16 of them merge in one pass ([architecture](architecture.md#merges-a-leveled-log-structured-merge-tree)),
and `snapshot` at the end leaves one run. At 10 million facts in groups of 5,000 clients (about 415,000 facts) by two
threads: 9.8 s to confirm every group, 3.2 s for the snapshot, a peak of 292 MB with a 64 MB cache ([benchmarks](benchmarks.md#chunked-loads-2026-11-12-at-10-million-facts));
until the snapshot a read visits each run (at 1 million facts, a client by e-mail on 8 runs 1.40 µs, on 2 runs 0.73).

## Erasing: the right to be forgotten

A retraction hides a fact from the state; the journal keeps it, and every group, for the history and for recovery.
`Erase (thing, kind)` takes the fact out of the history too, as the GDPR's right to erasure (article 17) asks of a
person's data: it does what `Delete (thing, kind)` does, and the group carries a **marker** (thing, kind) for the thing
and for each thing a `cascade` deletes with it. Once the group is durable the erasure is recorded (`DIR/erasures`), and
at the next **compaction** every fact of an erased thing of a property of its kind, in every group up to the erasure's,
leaves:

- the **journal**: the journal starts a new segment, then each older segment that holds such a change is written again
  without it, beside the old one, forced and renamed over it (a crash leaves the old segment or the new one, whole).
  Every group stays, with its number, its time, who and why, and the marker; a group that lost changes holds a trace
  of it, so that a view of the history replayed from the journal knows that facts went;
- the **runs**: one full merge writes every run and the delta into one run, whose dictionary holds no text (nor float)
  that only erased facts held; the old run files are removed. The full-text index loses their words in the same merge;
- a **replica's copy**: the replica applies the erase group as any, records the erasure and compacts its own files;
- a **Raft cluster**: each member compacts its journal; the Raft log starts a new segment, and the older ones, which
  hold the frames, are cut once every member holds what follows; the server's commit buffer
  (`DATA/server.wal.1`, `.2`) leaves the rounds written before at its next switch;
- the **vault**: each erased thing whose key the vault holds (a file's owner) has the key destroyed, on every server
  that applies the group: its files are unreadable wherever their bytes went (G24).

The compaction runs at `compact db` (or `snapshot db`), after the first merge that follows the erasure, at the next
open, and on a server within `erase_within` seconds at the latest ([server](server.md#erasure-and-retention): an hour
by default), in the spirit of Lethe's delete-persistence threshold (SIGMOD 2020). As Datomic's excision and XTDB's
evict, it is a separate operation from the ordinary retraction; as PostgreSQL's `DELETE` and `VACUUM`, and RocksDB's
compaction filter, the bytes leave when the files are written again, not when the delete is confirmed.

```ocaml
open Cepheus

(* does a file under [dir] hold [s]? *)
let rec holds dir s =
  Array.exists
    (fun n ->
      let p = Filename.concat dir n in
      if Sys.is_directory p then holds p s
      else
        let b = In_channel.with_open_bin p In_channel.input_all and k = String.length s in
        let rec at i = i + k <= String.length b && (String.sub b i k = s || at (i + 1)) in
        at 0)
    (Sys.readdir dir)

let () =
  let db = Result.get_ok (open_ "people") in
  let[@warning "-8"] (Ok [ name; mail; of_; note ]) =
    declare db [ prop "person/name" Ttext; prop "person/mail" Ttext; prop "order/of" Tlink; prop "order/note" Ttext ] in
  Result.get_ok (link_to db [ (of_, "person", Cascade) ]);
  let r =
    Result.get_ok
      (write db [ Add (-1, name, Text "Ada Byron"); Add (-1, mail, Text "ada@old.example"); Add (-2, name, Text "Alan Turing");
                  Add (-3, of_, Link (-1)); Add (-3, note, Text "a gift for Ada") ]) in
  let ada = thing r (-1) and order = thing r (-3) in
  ignore (write db [ Add (ada, mail, Text "ada@new.example") ]);
  let e = Result.get_ok (write db ~why:"a request to be forgotten" [ Erase (ada, "person") ]) in
  let v = view db in
  Printf.printf "group %d: Ada has %d facts, her order %d; %d erasures wait\n" e.group (List.length (get v ada))
    (List.length (get v order)) (erasures db);
  Printf.printf "on the disk before the compaction: her old mail %b\n" (holds "people" "ada@old.example");
  Result.get_ok (compact db);
  Printf.printf "after: %d wait; her name %b, her mails %b %b, her order %b; Alan %b\n" (erasures db)
    (holds "people" "Ada Byron") (holds "people" "ada@old.example") (holds "people" "ada@new.example")
    (holds "people" "a gift for Ada") (holds "people" "Alan Turing");
  close db
```

```output
group 6: Ada has 0 facts, her order 0; 2 erasures wait
on the disk before the compaction: her old mail true
after: 0 wait; her name false, her mails false false, her order false; Alan true
```

**What is not erased**, said plainly:

- **A backup taken before the compaction** holds the facts, whole: Cepheus cannot reach a copy outside its data
  directory. A backup taken between the erasure and its compaction holds the facts and the erasure: restored to its
  end, its first open compacts them; restored to a group before the erasure, they are back. Keep backups no longer
  than the delay you promise, or erase again after a restore. A copy made otherwise (an export, a log, a program's
  cache) is the program's to erase.
- **The file system's free blocks**: the old segments and runs are removed, not overwritten; their bytes stay on the
  device until it reuses the blocks (an encrypted disk makes them unreadable once its key is gone).
- **The group**: its number, its time, `by` and `why` stay (write no personal data in `why`), and so does the thing's
  number, which other facts may still name.
- **Other kinds and links**: the thing's facts of another kind stay (erase each kind). A link to it from another
  thing follows its `on_delete`: `refuse` refuses the erasure, `cascade` erases the linking thing too, `clear` retracts
  the link, whose old value (a number) stays in the history.
- **Facts derived from erased ones on other things**: they leave the state at the erasure (the rules no longer give
  them); their old entries in the history stay. A view of the history replayed from the journal holds them without
  their sources, and `why` there answers `By { rule = "cepheus/erased"; from = []; _ }` instead of failing.
- **Views held in memory** by a running program, until it drops them.

### Retention: a kind kept so many days

| function | what it does |
|---|---|
| `keep : db -> (string * int) list -> (unit, error) result` | each kind kept that many days (1 or more; 0 takes the retention away): the fact `[p cepheus/keep days]` on each property of the kind, in one group. `Invalid` for a kind with no property |
| `retention : view -> (string * int) list` | the kinds kept, with their days |
| `expire : db -> (int, error) result` | erases (`Erase`, by 0, why `"cepheus: keep KIND"`) every thing of a kept kind made more than its days ago (its id given by a group older than that, from the journal's group times): the number erased. A thing a `refuse` link names is left |

A server runs `expire` every hour; `compact` runs it first. The facts then leave the disk at the compaction, as an
erasure's: retention on the disk, not a filter at read time (as RocksDB's TTL compaction filter).

```ocaml
open Cepheus

let () =
  let db = Result.get_ok (open_ "site") in
  let[@warning "-8"] (Ok [ page; _ ]) = declare db [ prop "visit/page" Ttext; prop "visit/at" Tdate ] in
  Result.get_ok (keep db [ ("visit", 30) ]);
  ignore (write db [ Add (-1, page, Text "/home") ]);
  List.iter (fun (k, d) -> Printf.printf "%s kept %d days\n" k d) (retention (view db));
  Printf.printf "erased now: %d\n" (Result.get_ok (expire db));
  close db
```

```output
visit kept 30 days
erased now: 0
```

## Changing the schema: rename, migrate, drop, alter

```ocaml signature
type change =
  | Rename of string * string                 (* old name, new name: one group, the id and the facts kept *)
  | Migrate of prop * (value -> value option) (* the property becomes this declaration, each value by the function *)
  | Drop of string                            (* retired at once, its facts retracted by the sweep *)
  | Alter of { name : string; unique : bool; link : (string * on_delete) option; within : string option; search : string option }
val migrate : db -> change list -> (unit, error) result
val sweep : db -> (int, error) result
val source : db -> Migrate.source
```

`migrate db changes` makes each change to its end, in order, then sweeps: each does what the state it finds needs and
nothing once done, so a program gives its changes at every start, before `declare`. A change of type fills a new
property in groups while the writes go on (a thing written meanwhile is converted again), then gives it the name in
one group; a second program that starts it waits while the first holds its lease (`Migrate.lease`, 30 s), and takes
it over once it lapsed. A former name is never given to another property, and a program with the old schema gets
`Invalid` saying what became of the name. `Client.migrate c "shop" changes` makes them from a program connected to a
server. Errors: `Invalid` (a refused change, a function that raised or gave a value of another type),
`Not_unique` (a unique flag two things' values refuse); the change stays where it stopped and goes on at the next
`migrate`. The whole story, with an example: [changing your data](changes.md).

## The schema

```ocaml signature
type prop = { name : string; typ : typ; many : bool; unique : bool }
val prop : ?many:bool -> ?unique:bool -> string -> typ -> prop      (* many and unique: false by default *)
val declare : db -> prop list -> (int list, error) result
val property : view -> string -> int option
val describe : view -> int -> prop option
```

`declare db props` returns the property numbers of the names, in the order given, and declares the missing ones in
one group (`~why:"cepheus: declare"`), each at the lowest free number from 16 up. A name that exists with the same
description returns its number and writes nothing; with another type, cardinality or unique flag, the result is
`Invalid` and nothing is written. If another writer took a number meanwhile, `declare` reads the schema again and
tries again. `property v name` is the number of a name in a view; `describe v p`, the description of a property.

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ email; tag ]) = declare db [ prop ~unique:true "client/email" Ttext; prop ~many:true "client/tag" Ttext ] in
  let v = view db in
  Printf.printf "client/email is %d, client/tag is %d\n" email tag;
  (match describe v tag with
   | Some d -> Printf.printf "%s: %s, many %b, unique %b\n" d.name (Value.typ_name d.typ) d.many d.unique
   | None -> ());
  Printf.printf "client/phone: %s\n" (match property v "client/phone" with Some p -> string_of_int p | None -> "none");
  (match declare db [ prop ~unique:true "client/email" Ttext ] with Ok [ p ] -> Printf.printf "again: %d\n" p | _ -> ());
  match declare db [ prop "client/email" Tint ] with Ok _ -> () | Error e -> print_endline (message e)
```

```output
client/email is 16, client/tag is 17
client/tag: text, many true, unique false
client/phone: none
again: 16
invalid: client/email is declared already as another kind of property
```

### Links that name a kind: foreign keys

```ocaml signature
type on_delete = Refuse | Cascade | Clear
val link : view -> int -> (string * on_delete) option
val link_to : db -> (int * string * on_delete) list -> (unit, error) result
```

`link_to db [ (p, kind, on_delete) ]` makes the link properties `p` name these kinds, in one group (`~why:"cepheus:
links"`), as the facts `[p cepheus/to kind]` and `[p cepheus/delete "refuse" | "cascade" | "clear"]` of the property
thing (properties 7 and 8, which every database knows). A property that names the same kind with the same `on_delete`
writes nothing; one that names another, or the same with another `on_delete`, is `Invalid`; the writer checks every
value the property holds already, and that the kind has a property. `link v p` is what `p` names in a view, `None` for
a link to any thing.

A thing is **of a kind** while it has a fact of one of the kind's properties that a write asserted (a fact only
derived makes no thing of a kind). Then, at each group, on the state after it: every link that names a kind and that
the group adds goes to a thing of that kind (a thing made in the same group counts), or the group is `Invalid`; and
for each thing the group leaves with no fact of a kind, each fact that links to it by a property that names the kind
does what the property says. `Refuse` refuses the group, naming the kind, the thing, one thing that links to it and
the property. `Cascade` deletes the linking thing in the kind of its property, as a `Delete` (and the links to it
follow in turn; a thing reached twice is followed once, so cycles end). `Clear` retracts the link. The writer finds
the things that link to a thing in the index by value, one lookup a property that names the kind. What a group's
`Delete`s and links read and retract is at most `!work_budget` x (`!(fst rule_budget)` + `!(snd rule_budget)` x its
operations), 1,001,000 for one `Delete` by default: past it, the group is `Invalid` and nothing is done. No rule gives a
link that names a kind (`define` refuses it, and a rule over a variable property that would give one refuses its group),
so every such link is written, and checked, by a write. A faster path of a load (below) checks its links too, and leaves
the group to the ordinary path on any doubt.

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ name; client; total; invoice; price ]) =
    declare db [ prop "client/name" Ttext; prop "invoice/client" Tlink; prop "invoice/total" Tint; prop "line/invoice" Tlink; prop "line/price" Tint ] in
  ignore (link_to db [ (client, "client", Refuse); (invoice, "invoice", Cascade) ]);
  let r = Result.get_ok (write db [ Add (-1, name, Text "Ada"); Add (-2, client, Link (-1)); Add (-2, total, Int 30);
                                    Add (-3, invoice, Link (-2)); Add (-3, price, Int 10); Add (-4, invoice, Link (-2)); Add (-4, price, Int 20) ]) in
  let ada = thing r (-1) and inv = thing r (-2) in
  let say = function Ok (r : receipt) -> Printf.printf "group %d\n" r.group | Error e -> print_endline (message e) in
  say (write db [ Add (-1, total, Int 5); Add (-1, client, Link inv) ]);
  say (write db [ Delete (ada, "client") ]);
  say (write db [ Delete (inv, "invoice") ]);
  let v = view db in
  Printf.printf "lines left: %d; invoice/client links to %s\n" (List.length (things v invoice (Link inv)))
    (match link v client with Some (k, _) -> k | None -> "any thing")
```

```output
invalid: invoice/client links to client things only, and #65537 is not one
invalid: the client #65536 cannot be deleted while the invoice #65537 links to it (invoice/client: refuse)
group 5
lines left: 0; invoice/client links to client
```

### An index of two properties: within

```ocaml signature
val within : db -> (int * int) list -> (unit, error) result
```

`within db [ (p2, p1) ]` orders each property p2 within the property p1, in one group (`~why:"cepheus: within"`), as
the fact `[p2 cepheus/within p1]` of p2's property thing, a link to p1's (property 9, which every database knows): the
runs then keep, for each value of p1, its things in the order of their values of p2 (run format 10, [the
pairs](formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun)), an index of two properties as PostgreSQL's index on
`(client, date)`. A p2 within its p1 already writes nothing. `Invalid`: p1 or p2 is no property or a system one, takes
many values, they are not of one kind (the name before `'/'`), p2 is a text or a float (its words do not keep the order
of its values), p2 is named within two properties, or p2 is within another p1 already (a change is a migration: retract
the fact first); a declaration that lost a race for p2 is read again. `Schema.within v.schema p2` is the p1 of p2 in a
view.

Two questions read the pair once every run of the view holds it: Each with `Limit k` sorted by p2 (Each a variable c,
Sort's first key a variable d, the patterns `[i, p1, c]` and `[i, p2, d]`: each group's first k things and those tied
with the k-th, the question then asked with i one of them, a group whose filters left it short of k rows reading
further), and a page of one value of p1 sorted by p2 (`[i, p1, constant]` and `[i, p2, d]`, d Sort's first key, with
or without After: its things from the cursor on, the question asked on them). Each answers the same rows as without the
pair; the runs written before the declaration hold none until a merge rewrites them (`snapshot` rewrites them all), and
until then the questions read the plain join. A write of p1 or p2 keeps the delta's pairs (0.5 to 0.9 µs a fact, [the benchmarks](benchmarks.md#an-index-of-two-properties-2026-11-26-at-1-million-facts)); a write
of any other property pays nothing. Undeclared by `Retract (p2, Schema.p_within, Link p1)`: nothing to write but the
fact, the runs' pairs unused from then on, and gone from each run at its next merge.

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ name; client; date; total ]) =
    declare db [ prop "client/name" Ttext; prop "invoice/client" Tlink; prop "invoice/date" Tdate; prop "invoice/total" Tint ] in
  ignore (within db [ (date, client) ]);
  let r = Result.get_ok (write db [ Add (-1, name, Text "Ada"); Add (-2, name, Text "Bo") ]) in
  let ada = thing r (-1) and bo = thing r (-2) in
  List.iter
    (fun (c, d, t) -> ignore (write db [ Add (-1, client, Link c); Add (-1, date, Date (d * 86_400_000)); Add (-1, total, Int t) ]))
    [ (ada, 3, 30); (ada, 1, 10); (bo, 2, 20); (ada, 2, 20); (bo, 1, 5) ];
  let v = view db in
  Printf.printf "invoice/date within %s\n" (match Schema.within v.schema date with Some p -> (Option.get (describe v p)).name | None -> "none");
  (* a page of Ada's invoices, the latest first: read off the pair from its start *)
  let q = { Question.vars = 3; items = [ Pattern { e = Var 0; p = client; v = Thing ada }; Pattern { e = Var 0; p = date; v = Var 1 };
                                         Pattern { e = Var 0; p = total; v = Var 2 } ];
            give = [| 1; 2 |]; sort = [ { col = 0; desc = true } ]; limit = 2; after = None } in
  List.iter (fun row -> Printf.printf "%s %s\n" (Value.to_string row.(0)) (Value.to_string row.(1))) (Result.get_ok (ask v q));
  (match within db [ (date, name) ] with Ok () -> () | Error e -> print_endline (message e));
  (* undeclared: the fact retracted *)
  ignore (write db [ Retract (date, Schema.p_within, Link client) ]);
  Printf.printf "after the retraction: %s\n" (match Schema.within (view db).schema date with Some _ -> "within" | None -> "within none")
```

```output
invoice/date within invoice/client
date 259200000 30
date 172800000 20
invalid: invoice/date is ordered within invoice/client in this database, not within client/name: retract its cepheus/within first
after the retraction: within none
```

### Search: an index of words

```ocaml signature
val search : db -> (int * string) list -> (unit, error) result
val snippet : ?width:int -> Lang.lang -> string -> string -> string * (int * int) list
```

`search db [ (notes, "en") ]` makes each text property searchable in its language, in one group (`~why:"cepheus:
search"`), as the fact `[notes cepheus/search "en"]` of its property thing (property 10, which every database knows):
`"fr"` and `"en"` (Unicode's word boundaries, folding, the Snowball stop words and stemmer of the language, accents
removed) or `"simple"` (no stop word, no stemmer: names, codes). Each run then keeps, for each word of its values (its
stem), the things that hold it, how often and where (run format 11, [the search
entries](formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun)), and the delta keeps the same for its changes. A
property searchable in its language already writes nothing. `Invalid`: a property that is none, a system one or not a
text, an unknown language, or a property searchable in another language (a change is a migration: retract the fact,
then declare it again). `Schema.search v.schema p` is p's language in a view.

`Question.Match (s, x, fields, query)` binds the thing variable x to each thing whose values of the fields match the
query, and s, a variable computed as a `Trunc`'s (numbered after the question's, with the Truncs, in their order), to
its score, BM25F over the fields with their weights (`[ (title, 2.); (notes, 1.) ]`), a `Money` of 6 digits; `-1`
for no score. The query: words, all of which must match; `"a phrase"`; `a OR b`; `-word` (the things that hold it left out); `word*` (a
prefix); `word~`, `word~1`, `word~2` (a word within 1 or 2 edits; `~` alone: 0 for 1 or 2 letters, 1 for 3 to 5, 2
from 6). A Match is at the top of `items`; the rest of the question joins x as any pattern does, so `sort` by s
descending with `limit` gives the best page (the things walked in their scores' order, no sort of the rest), and
`after` the next one. A view's Match reads the property's entries once every run holds them; runs written before the
declaration hold none until a merge rewrites them (`snapshot` rewrites them all), and until then the Match analyses
the property's facts, with the same rows and the same scores. `snippet lang query text` gives the window of at most
`width` bytes (200) that holds the most matched words, and their byte spans in it; `Lang.of_name "en"` is a language.

The analyzer, the index's build and the queries are a plugin, `cepheus_search`, loaded by their first use (the first
group that writes a searchable property, the first merge of one, the first Match, the first `snippet`), so that a
program that never searches holds none of its code. The `cepheus` command carries it; an OCaml program links the
library `cepheus_plugins` to carry it as the command does, or `cepheus_search` and calls
`Cepheus_search.Search.install ()` to have it from its start. In a program that has it neither way, a group that leaves
a searchable property is refused (`Invalid`, saying why), as are a Match, a snapshot and an open whose journal needs
it; its client (`Cepheus_server.Client`) sends its Matches to the server, which answers them, and stops following a
database at the first group that writes a searchable property (the server answers its reads from then on).

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ notes ]) = declare db [ prop "invoice/notes" Ttext ] in
  ignore (search db [ (notes, "en") ]);
  ignore (write db [ Add (-1, notes, Text "Late payment again: a late fee added to the next invoice.");
                     Add (-2, notes, Text "Payment promised after a late validation.");
                     Add (-3, notes, Text "Paid on time.") ]);
  (* the things that hold both words, the best first: x is variable 0, its score variable 1 *)
  let q = { Question.vars = 1; items = [ Question.Match (1, 0, [ (notes, 1.) ], "late payment") ];
            give = [| 0; 1 |]; sort = [ { col = 1; desc = true } ]; limit = 10; after = None } in
  List.iter
    (fun row -> match row with [| x; Money m |] -> Printf.printf "%s %.3f\n" (Value.to_string x) (float m /. 1e6) | _ -> ())
    (Result.get_ok (ask (view db) q));
  let text, marks = snippet (Option.get (Lang.of_name "en")) "late payment" "Late payment again: a late fee." in
  Printf.printf "%s: %s\n" text (String.concat ", " (List.map (fun (a, z) -> String.sub text a (z - a)) marks));
  match search db [ (notes, "fr") ] with Ok () -> () | Error e -> print_endline (message e)
```

```output
#65537 0.971
#65536 0.926
Late payment again: a late fee.: Late, payment, late
invalid: invoice/notes is searchable in en in this database, not in fr: retract its cepheus/search first
```

## Rules

```ocaml signature
type term = Var of int | Thing of int | Val of value          (* as in questions *)
type pattern = { e : term; p : int; v : term }
type head = Give of pattern | Never
val prop_var : int -> int                                     (* a pattern's property as the variable ?k *)
val every : int -> int                                        (* a template's list: [c, every l, m] *)
type rule = { name : string; vars : int; where : pattern list; ranges : (int * value * value) list; head : head }
val define : db -> rule list -> (int list, error) result
val undefine : db -> string list -> (unit, error) result
type proof =
  | Given of { e : int; p : int; v : value }
  | By of { rule : string; e : int; p : int; v : value; from : proof list }
val why : view -> int -> int -> value -> proof option
val sources : view -> int -> int list option
val rule_budget : int ref * int ref
val change_budget : int ref
val work_budget : int ref
```

A rule is a question's patterns and ranges (`where`, `ranges`, variables 0 to `vars - 1`) and a head: `Give pattern`,
the fact it gives for each answer, or `Never`, a constraint ([rules](rules.md)). `define db rules` returns the rule
things (in 16 to 65,535, as properties) of the rules, in the order given, and writes in one group
(`~why:"cepheus: rules"`) the new ones (at the lowest free number) and those whose definition changed (found by
name); a rule defined already with the same definition writes nothing. The writer checks each rule (range
restriction, types, the head's property; errors `Invalid "rule NAME: …"`, [errors](errors.md#invalid-the-request-is-wrong))
and derives in that group what it gives over the whole database, under a change's budget; a constraint is checked over
the whole database. A name that is a property's is `Invalid`. If another writer took a number meanwhile, or a group
written meanwhile interfered with the change, `define` reads the schema again and tries again (`Conflict`). In a
database on the disk the change is computed beside the writer and returns once installed
([rules](rules.md#changes-of-the-rules-in-the-background)): a `write` sent meanwhile may be ordered before it.

A pattern's property `p` is a property id, or `prop_var k` (a negative number) for the variable `?k`: another pattern of
the body whose property is a constant has `?k` as its thing or its value. A value read under a variable property has
that property's type; a head that gives a fact its property cannot take refuses the group (errors `Invalid "rule R
gives …"`). Such rules run unfolded on the facts of their small relations ([rules](rules.md#specialisation-by-small-relations));
questions keep constant properties.

A pattern `[c, every l, m]` is a **template**'s list: "for every value m of c's l", the patterns that name m written once
for each member, the variables only they hold fresh in each copy (OWL 2 RL's cls-int1 and prp-key); the writer
unfolds it on l's facts, so a write of l is a change of the rules, and no rule may give l
([templates](rules.md#templates-rules-over-lists)). A head `[x, cepheus/same, y]` (`Schema.p_same`, system property
6) makes x and y one thing ([equality](rules.md#equality-classes-of-equal-things)).

`undefine db names` removes the rules of these names in one group: their definitions retracted, and the facts only
they derived with them (a name that is no rule is ignored).

`why v e p x` is a proof of the fact `(e, p, x)` of view v: `Given` for an asserted fact, `By` for a derived one, with
the rule's name and the proofs of the facts of its body, in the order of the rule's patterns; `None` when the triple
is not a fact of v. Computed when called, on the view: nothing is stored at write time (G20).

`sources v p` lists the properties whose facts the derived facts of property `p` can come from through the rules,
transitively (`Some []` for a property no rule gives), or `None` when a rule on the way reads a variable property:
what a reader allowed some kinds only must read to read `p`'s derived facts without learning facts it may not read.

`rule_budget` is (base, per): a group whose derived changes pass $\mathit{base} + \mathit{per} \times \text{its asserted changes}$ is refused,
`Invalid "rule NAME derived more than N facts from a group of K facts"`; (100,000, 100) by default, for every database
of the process. A change of the rules or the ontology may also derive `change_budget` (4) times the facts of the
database before it: `Invalid "rule NAME derived more than N facts from a change of the rules or the ontology"`. The
candidates the rules read (each fact a pattern of a body, of a Not or of a constraint enumerates) may be
`work_budget` (10) times that budget: `Invalid "rule NAME read more than N candidates of its patterns for a group of
K facts"` (or `for a change of the rules or the ontology`), NAME the rule whose pattern read the last one.

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ member; member_of ]) =
    declare db [ prop ~many:true "org/member" Tlink; prop ~many:true "person/memberOf" Tlink ]
  in
  (* each of two properties the inverse of the other *)
  let inverse name a b =
    { name; vars = 2; where = [ { e = Var 0; p = a; v = Var 1 } ]; ranges = []; head = Give { e = Var 1; p = b; v = Var 0 } }
  in
  let ids = Result.get_ok (define db [ inverse "member-inverse" member member_of; inverse "memberOf-inverse" member_of member ]) in
  Printf.printf "rules %s\n" (String.concat ", " (List.map string_of_int ids));
  let r = Result.get_ok (write db [ Add (-1, member, Link (-2)) ]) in
  let club = thing r (-1) and ada = thing r (-2) in
  Printf.printf "ada is a member of %s\n" (String.concat ", " (List.map Value.to_string (values (view db) ada member_of)));
  (match why (view db) ada member_of (Link club) with
   | Some (By { rule; from = [ Given g ]; _ }) -> Printf.printf "by %s, from [#%d %d %s]\n" rule g.e g.p (Value.to_string g.v)
   | _ -> ());
  (* the two facts derive each other; with the asserted one gone, both go *)
  ignore (Result.get_ok (write db [ Retract (club, member, Link ada) ]));
  Printf.printf "after: %d and %d\n" (List.length (values (view db) club member)) (List.length (values (view db) ada member_of));
  ignore (Result.get_ok (undefine db [ "member-inverse"; "memberOf-inverse" ]))
```

```output
rules 18, 19
ada is a member of #65536
by member-inverse, from [#65536 16 #65537]
after: 0 and 0
```

## OWL 2 RL

```ocaml signature
module Owl : sig
  type t = { type_ : int; same_as : int; sub_class_of : int; (* ... a field a property of the vocabulary *) thing : int; nothing : int }
  val vocabulary : (string * typ * bool * bool) list           (* name, type, many, unique *)
  val setup : db -> (t, error) result
  val rl : t -> rule list
  val description : t -> view -> int -> int option
  val all_different : t -> int list -> op list
  val disjoint_classes : t -> int list -> op list
  val disjoint_properties : t -> (int * int) list -> op list
end
val same : view -> int -> int list
```

`Owl.setup db` declares the vocabulary (`owl/Type`, `owl/SubClassOf`, …, in one group) and makes owl:Thing and
owl:Nothing (`[t, owl/Builtin, "Thing"]`), once: a database that has them keeps them, and the ids are in the record.
`Owl.rl o` is the rules (`owl/cax-sco`, …): define them with `define`. `Owl.description o v p` is the thing that
describes property p (`[d, owl/Property, Link p]`), if one. `all_different`, `disjoint_classes` and
`disjoint_properties` give the operations that write those n-ary axioms as their pairs. `same v x` is x's class of
equal things, by id, itself included ([x] when it has none); `get`, `values`, `things` and the questions read a thing
they name as its class's representative. The whole: [OWL 2 RL](rules.md#owl-2-rl-a-library-of-rules).

## The EL reasoner

```ocaml signature
module Dl : sig
  type t = { owl : Owl.t; reasoner : int; sub_class_of : int; direct_sub_class_of : int; equivalent_class : int;
             type_ : int; direct_type : int; reflexive : int; has_self : int }
  val vocabulary : (string * typ * bool * bool) list           (* the properties Dl.setup declares beside Owl's *)
  val setup : db -> (t, error) result
  val el : t -> rule
end
```

`Dl.setup db` is `Owl.setup db`, then the reasoner's properties declared in one group (`owl/Reflexive`,
`owl/HasSelf`, `dl/Reasoner`, `dl/SubClassOf`, `dl/DirectSubClassOf`, `dl/EquivalentClass`, `dl/Type`,
`dl/DirectType`), once. `Dl.el d` is the reasoner's rule, `dl/el`: `define db [ Dl.el d ]` turns the reasoner on
(the ontology is classified and its individuals realised in that group, in the background on a database on disk),
`undefine db [ "dl/el" ]` turns it off (its facts go). From then on every group keeps the `dl/` facts exact, as the
rules' derived facts; `why` of one gives `By { rule = "dl/el"; from }`, `from` a minimal set of the ontology's facts
that entails it. A write of a `dl/` fact is refused, and so is a rule that reads one. The reasoner's code is a plugin,
loaded by the first group that needs it: a program that never classifies holds none of it
([its code, a plugin](reasoner.md#its-code-a-plugin)). The whole: [the EL reasoner](reasoner.md).

## Reading

```ocaml signature
val get : view -> int -> (int * value) list       (* every fact of a thing: (property, value), sorted *)
val values : view -> int -> int -> value list      (* values v thing property *)
val things : view -> int -> value -> int list      (* things v property value: the things with this value, sorted *)
exception Unreadable of string
```

`get v e` is every fact of thing e, sorted by property then value; `[]` for a number that is no thing. `values v e p`
is the values of e for p (the order is not specified); `[]` if p is no property. `things v p x` is the things that
have the value x for p, in increasing order; for a link property, `things v p (Link t)` is the things that link to t
by p. All three read the runs through the cache: when a page cannot be read from the disk or does not check against
its CRC, it is never served, and they raise `Unreadable` with the file and the page.

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ name; tag; follows ]) =
    declare db [ prop "client/name" Ttext; prop ~many:true "client/tag" Ttext; prop ~many:true "client/follows" Tlink ]
  in
  let r =
    Result.get_ok
      (write db [ Add (-1, name, Text "Ada"); Add (-1, tag, Text "vip"); Add (-1, tag, Text "lyon"); Add (-2, name, Text "Bob");
                  Add (-2, follows, Link (-1)); Add (-2, tag, Text "vip") ])
  in
  let ada = thing r (-1) and bob = thing r (-2) in
  let v = view db in
  let ints l = String.concat " " (List.map string_of_int l) in
  Printf.printf "tags of Ada: %s\n" (String.concat " " (List.map Value.to_string (List.sort compare (values v ada tag))));
  Printf.printf "things tagged vip: %s\n" (ints (things v tag (Text "vip")));
  Printf.printf "who follows Ada: %s\n" (ints (things v follows (Link ada)));
  Printf.printf "facts of Bob: %d\n" (List.length (get v bob))
```

```output
tags of Ada: "lyon" "vip"
things tagged vip: 65536 65537
who follows Ada: 65537
facts of Bob: 3
```

## Questions

```ocaml signature
type term = Var of int | Thing of int | Val of value
type pattern = { e : term; p : int; v : term }      (* thing, property, value *)
type query = { vars : int; where : pattern list; ranges : (int * value * value) list }
val find : ?timeout:float -> view -> query -> (value array list, error) result
val fold : ?timeout:float -> view -> query -> init:(unit -> 'a) -> step:('a -> int array -> 'a) -> merge:('a -> 'a -> 'a) -> ('a, error) result
val decode : view -> query -> int -> int -> value
```

A question has `vars` variables, numbered 0 to `vars - 1`, and patterns whose thing (`e`) and value (`v`) are a
variable, a thing (`Thing n`) or a value (`Val x`); the property is always a constant. A variable in a thing position
is a link; a variable's type is the type of the properties it appears with, and must be one type. `ranges` keep
`lo <= x <= hi` for a variable of a type whose index word is the value (int, date, money, bool, link), read from the
sorted index, or of a float, its bounds floats and each candidate checked in IEEE 754's totalOrder (the order of
`sort`: `-0.` before `0.`, NaN after infinity); several ranges on one variable intersect.

`find v q` returns every binding that makes every pattern a fact of the view, each once (G11), as arrays indexed by
variable; their order is not specified. A constant the view has never seen (a text never written), or a pattern with
no variable that is not a fact, makes the answer empty. With `vars = 0`, a question is a yes-or-no test: `[ [||] ]` if
its patterns are facts, `[]` if not.

`fold v q ~init ~step ~merge` folds the bindings without building values: `step acc w` gets the index words of a
binding in `w` (thing numbers for links, the value for ints, dates and money, 0 or 1 for booleans, dictionary numbers
for texts and floats), in a buffer it reuses, so `step` must not keep `w`. When the first variable has 20,000
candidates or more (`Query.parallel_min`), the question runs on up to `Query.domains` domains (the machine's
recommended count, at most 8): the candidates are cut into slices, each slice folded from its own `init ()`, and the
slices' results joined by `merge` in slice order, so the result does not depend on the number of domains; `step` may
run on several domains at once and must touch only its accumulator. Below the threshold, `init` is called once and
`merge` never. The domains beside the caller's come from the process's helpers (`Pool`: the cores less one, parked
between questions): a question that finds none free runs on fewer, its own at least.

`~timeout:s` gives the question `s` seconds (none by default): past them, `find`, `fold` and `ask` return
`Error (Timeout m)`, `m` naming the time, within milliseconds (the clock is read every 1,024 candidates of each
domain); a timeout of 0 or less raises `Invalid_argument`. Through the server, the server's `question_timeout`
bounds every question besides ([the server](server.md#clustertoml)).

`decode v q x w` is the value of variable `x` of `q` whose index word is `w`: the value `find` would give, a `Text`
for the dictionary number of a text variable, a `Float` for a float's, a `Link` for a thing, `Int`, `Date`, `Money`
or `Bool` for the others; the type comes from the question, as for `find`. A fold keyed by words gives its keys their
texts once each, at the end (or in `step`, at a cost per binding: a dictionary read and a string). It reads the view
the fold read; it raises `Invalid_argument` for a variable out of the question or a question `fold` refuses, and
`Unreadable` when the text's page cannot be read.

Errors of both: `Invalid` (an unknown property, a variable out of range or in no pattern or of two types, a constant
of the wrong type, a range on a text variable, a float's range with bounds of another type) and `Damaged` (a page that cannot be read or does not check).

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ score ]) = declare db [ prop "player/score" Tint ] in
  ignore (write db (List.mapi (fun i s -> Add (-(i + 1), score, Int s)) [ 12; 40; 7; 33; 40 ]));
  let v = view db in
  (* the players with a score between 10 and 35 *)
  let q = { vars = 2; where = [ { e = Var 0; p = score; v = Var 1 } ]; ranges = [ (1, Int 10, Int 35) ] } in
  (match find v q with
   | Ok rows -> List.iter (fun r -> Printf.printf "%s %s\n" (Value.to_string r.(0)) (Value.to_string r.(1))) (List.sort compare rows)
   | Error e -> print_endline (message e));
  let yes = { vars = 0; where = [ { e = Thing 65537; p = score; v = Val (Int 40) } ]; ranges = [] } in
  Printf.printf "65537 has 40: %b\n" (find v yes = Ok [ [||] ]);
  match find v { vars = 1; where = []; ranges = [] } with Ok _ -> () | Error e -> print_endline (message e)
```

```output
#65536 12
#65539 33
65537 has 40: true
invalid: variable 0 appears in no pattern
```

A sum per city with `fold`, keyed by the city's index word, and the cities' texts given by `decode` once each:

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ city; total ]) = declare db [ prop "invoice/city" Ttext; prop "invoice/total" (Tmoney 2) ] in
  ignore
    (write db
       (List.concat
          (List.mapi (fun i (c, m) -> [ Add (-(i + 1), city, Text c); Add (-(i + 1), total, Money m) ])
             [ "Lyon", 1200; "Nice", 500; "Lyon", 300; "Brest", 250; "Nice", 50 ])));
  let v = view db in
  let q = { vars = 3; ranges = []; where = [ { e = Var 0; p = city; v = Var 1 }; { e = Var 0; p = total; v = Var 2 } ] } in
  let add t k x = Hashtbl.replace t k (x + Option.value (Hashtbl.find_opt t k) ~default:0) in
  match
    fold v q ~init:(fun () -> Hashtbl.create 8)
      ~step:(fun t w -> add t w.(1) w.(2); t)
      ~merge:(fun a b -> Hashtbl.iter (add a) b; a)
  with
  | Ok sums ->
    Hashtbl.fold (fun w m acc -> (Value.to_string (decode v q 1 w), m) :: acc) sums []
    |> List.sort compare
    |> List.iter (fun (c, m) -> Printf.printf "%s %d.%02d\n" c (m / 100) (m mod 100))
  | Error e -> print_endline (message e)
```

```output
"Brest" 2.50
"Lyon" 15.00
"Nice" 5.50
```

How a question is answered, and what it costs: [architecture](architecture.md#questions), [theory](theory.md#4-generic-join).

## Questions with operators, an order and pages

```ocaml signature
module Question : sig
  type item = Pattern of pattern | Range of int * value * value | In of int * value list | Prefix of int * string
            | Not of item list | Or of item list list
            | Less of int * int | Less_or_equal of int * int | Optional of pattern
            | Trunc of int * int * string * string | Match of int * int * (int * float) list * string
  type key = { col : int; desc : bool }
  type t = { vars : int; items : item list; give : int array; sort : key list; limit : int; after : value array option }
end
val ask : ?timeout:float -> view -> Question.t -> (value array list, error) result
```

Its names are in the module `Question`, so that `open Cepheus` brings only `Question` and `ask` beside the names it
always brought (a program's own `Not` or `Pattern` stays its own); `Question.[ ... ]` opens it for a list of items.
`ask v q` answers a question with `Not`, `Or`, `In`, `Prefix`, `Less`, `Less_or_equal` and `Optional` beside its
patterns and ranges, and gives its rows sorted, cut and paged: the same meaning and the same bounds as from Cesia
([Not, Or and In](cesia.md#not-or-and-in), [Prefix](cesia.md#prefix-the-start-of-a-text),
[pages](cesia.md#sort-limit-and-after-pages), [Less and Optional](cesia.md#less-lessorequal-and-optional)).
`Less (x, y)` keeps $x < y$ and `Less_or_equal (x, y)` $x \le y$, two variables of one type (not bools), in the
order of `sort`. `Optional p` gives, for each row of the other items, a row for each value of `p` (its thing a
variable that a pattern binds, or a `Thing`; its value a variable in no other item), or one row whose cell is
`Value.missing` (`Link min_int`, an id no thing has: a value of rows only, never of a fact; `Value.is_missing` tells
it); a missing cell sorts after every value, in both directions, and an `after` row may hold it. `give` names the
variables of each row (empty: every variable of the question); a key's `col` is a column of `give`; `limit` 0 gives
every row; `after` is a row of `give`'s columns. `find` and `query` are unchanged: a question of patterns and ranges,
given every variable, has the rows `find` gives.

`Trunc (y, x, unit, zone)` makes variable `y` the instant the unit of the date `x` starts in the zone's local time
(`"second"` to `"millennium"`; an IANA zone, as `"Europe/Paris"`, or `"UTC"`): a variable computed from `x` as each
row is given, as SPARQL's `BIND`, numbered after the question's (the i-th `Trunc` gives `vars + i`), at the top of
`items` only, for `give` and `sort` ([reports](cesia.md#reports-avg-countx-values-quantile-variance-stddev-trunc)).
Through the server, the same item, and the aggregates of reports in a `Group` select (`Avg`, `Distinct` for
`Count(x)`, `Values`, `Quantile`, `Variance`, `Stddev`: [the protocol](server.md#the-protocol)). Windows and `Each`
are a select's too, over a `Give` or a `Group`: `Wire.Over (Give [| ... |], each, [| Running (Sum 2, 0); Rank (1,
false); Prev (1, 1) |])`, their columns the answer's, as `Sort`'s keys are, answered by `Answer.answer` at the server
and in a program that reads locally ([windows](cesia.md#windows-running-rank-prev-each)); `ask` gives a question's rows
alone, as it has no aggregates.

```ocaml
open Cepheus

let () =
  let db = Result.get_ok (open_ "asks") in
  let[@warning "-8"] (Ok [ name; city ]) = declare db [ prop "client/name" Ttext; prop "client/city" Ttext ] in
  List.iter (fun (n, c) -> ignore (write db [ Add (-1, name, Text n); Add (-1, city, Text c) ]))
    [ "Ada", "Lyon"; "Bo", "Paris"; "Abel", "Lyon"; "Ali", "Paris"; "Cy", "Nice" ];
  (* the names that start with A, of clients not in Paris, the largest first *)
  let q =
    { Question.vars = 2;
      items = Question.[ Pattern { e = Var 0; p = name; v = Var 1 }; Prefix (1, "A"); Not [ Pattern { e = Var 0; p = city; v = Val (Text "Paris") } ] ];
      give = [| 1 |]; sort = [ { Question.col = 0; desc = true } ]; limit = 10; after = None }
  in
  (match ask (view db) q with
   | Ok rows -> List.iter (fun r -> print_endline (Value.to_string r.(0))) rows
   | Error e -> print_endline (message e));
  close db
```

```output
"Ada"
"Abel"
```

`Less` and `Optional`: the invoices paid after their due date, and every client with its phone or without:

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ name; phone; due; paid ]) =
    declare db [ prop "client/name" Ttext; prop "client/phone" Ttext; prop "invoice/due" Tdate; prop "invoice/paid" Tdate ]
  in
  ignore (write db [ Add (-1, name, Text "Ada"); Add (-1, phone, Text "0601"); Add (-2, name, Text "Bo") ]);
  ignore (write db [ Add (-1, due, Date 1000); Add (-1, paid, Date 2000); Add (-2, due, Date 3000); Add (-2, paid, Date 3000) ]);
  let v = view db in
  let show = function
    | Ok rows -> List.iter (fun r -> print_endline (String.concat " " (Array.to_list (Array.map Value.to_string r)))) rows
    | Error e -> print_endline (message e)
  in
  show
    (ask v
       { Question.vars = 3;
         items = Question.[ Pattern { e = Var 0; p = due; v = Var 1 }; Pattern { e = Var 0; p = paid; v = Var 2 }; Less (1, 2) ];
         give = [| 0 |]; sort = []; limit = 0; after = None });
  show
    (ask v
       { Question.vars = 3;
         items = Question.[ Pattern { e = Var 0; p = name; v = Var 1 }; Optional { e = Var 0; p = phone; v = Var 2 } ];
         give = [| 1; 2 |]; sort = [ { Question.col = 1; desc = false } ]; limit = 0; after = None })
```

```output
#65538
"Ada" "0601"
"Bo" missing
```

`Trunc`: each sale's month in Paris (a date is printed in milliseconds since 1970: February in Paris starts at
1801436400000, 23:00 UTC on 31 January), the sales sorted by their dates:

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ day ]) = declare db [ prop "sale/day" Tdate ] in
  (* 23:30 UTC on 31 January 2027 and 09:00 UTC on 10 February: both February in Paris *)
  ignore (write db [ Add (-1, day, Date 1801438200000); Add (-2, day, Date 1802250000000) ]);
  let q =
    { Question.vars = 2;
      items = Question.[ Pattern { e = Var 0; p = day; v = Var 1 }; Trunc (2, 1, "month", "Europe/Paris") ];
      give = [| 1; 2 |]; sort = [ { Question.col = 0; desc = false } ]; limit = 0; after = None }
  in
  match ask (view db) q with
  | Ok rows -> List.iter (fun r -> print_endline (String.concat " " (Array.to_list (Array.map Value.to_string r)))) rows
  | Error e -> print_endline (message e)
```

```output
date 1801438200000 date 1801436400000
date 1802250000000 date 1801436400000
```

## The cache

`set_cache bytes` sets how many bytes of run pages the process keeps in memory, for all its databases at once (at
least 16 pages of 16 KiB). By default: 1 GiB, or an eighth of the memory the process may use when that is less (the
smallest `memory.max` of its control groups, as in a container or a systemd scope, and the machine's memory),
decided when the first page needs room, never at start-up: 384 MiB in a 3 GB container. It takes effect as pages come in (a smaller cache evicts as the next pages
are read) and at the next open (a run that fits in the cache is read and checked whole at open; a larger one, its
tables at open and its other pages as questions need them). [operations](operations.md#memory).

## RDF (library `cepheus_rdf`)

```ocaml signature
module Cepheus_rdf : sig
  type term = Iri of string | Blank of string | Literal of { lex : string; dt : string; lang : string }
  type quad = { s : term; p : string; o : term; g : term option }
  type syntax = Ntriples | Nquads | Turtle | Trig | Rdfxml | Jsonld
  exception Syntax_error of { line : int; col : int; msg : string }
  val read : ?base:string -> ?jsonld:Rdf_json.options -> syntax -> string -> (quad -> unit) -> unit
  val read_string : ?base:string -> ?jsonld:Rdf_json.options -> syntax -> string -> (quad -> unit) -> unit
  type writer = { quad : quad -> unit; finish : unit -> unit }
  val writer : syntax -> (string -> unit) -> writer
  type vocab                                              (* the mapping's properties, and Cepheus.Owl's (vo.o) *)
  val setup : db -> (vocab, error) result
  val reason : db -> vocab -> (unit, error) result        (* OWL 2 RL defined: Owl.rl and the mapping's rules *)
  val options : syntax -> options                         (* a load's options: base, graphs, group, scope, ... *)
  val load : db -> vocab -> options -> string -> (report, load_error * report) result
  val load_string : db -> vocab -> options -> string -> (report, load_error * report) result
  val map_owl : db -> vocab -> (Rdf_owl.report, error) result   (* the last step: lists, chains, keys, pairs *)
  val dump : ?derived:bool -> view -> vocab -> writer -> Rdf_dump.stats
  val thing : view -> vocab -> string -> int option       (* the thing of an IRI *)
  val iri : view -> vocab -> int -> term                  (* a thing as a term *)
  val properties : view -> vocab -> string -> (string * int) list   (* a predicate's properties, by suffix *)
  val property : view -> vocab -> pred:string -> suffix:string -> int option
  type backend = { view : unit -> view; write : why:string -> op list -> (receipt, error) result;
                   declare : prop list -> (int list, error) result; define : rule list -> (unit, error) result }
  val backend : db -> backend                              (* a database of this process *)
  val setup_via : backend -> (vocab, error) result         (* and reason_via, load_via, load_string_via, map_owl_via *)
end
```

`read` gives a file's quads one at a time, in bounded memory (JSON-LD read whole); `load` writes them into a database
in groups, resumable, a file loaded twice changing nothing; `dump` writes a view back. The `_via` functions do the same
over a backend: a database of this process (`backend db`), or a server's (writes through a connection, reads in the
process's followed copy: `cepheus load DB FILE --config`). The example and every rule of the mapping:
[RDF and ontologies](rdf.md).

## Operations

| function | what it does |
|---|---|
| `snapshot : db -> (unit, error) result` | merges now: the delta (the changes since the last merge) and every run into one run, one base, the fastest to read, so that the next open replays nothing; it first waits for a merge under way. Nothing to do if there is one run and no group came since the last merge. Errors: `Io`, `Damaged` (a page of a run), the error that stopped the database, `Closed`; on a fork, `Invalid "a fork has no files"` |
| `compact : db -> (unit, error) result` | `expire`, then the compaction of the erasures recorded ([erasing](#erasing-the-right-to-be-forgotten)): a new segment, a full merge whose dictionary drops the texts only erased facts held, the older segments written again without their changes. A `snapshot` with erasures recorded does the same. Errors: those of `snapshot`, and `Damaged` for a segment that does not check |
| `erasures : db -> int` | the erasures recorded and not yet compacted |
| `verify : string -> (int, error) result` | reads the whole journal of a closed database from its first segment and checks every frame, trailer and group number: the number of groups, or `Damaged` naming the first fault, or `Io`. It does not take the lock: never run it on an open database. Run files are not read (they are checked at each open, and are caches of the journal) |
| `notes : db -> string list` | what the last open set aside: `"snapshot <name> set aside: <reason>"` for each run file that did not check, or that has an earlier format (`<name>.snap`: the journal is replayed); `[]` for a fork |

## Threads and domains

A view can be read from any thread and any domain at the same time, with no lock. `write` can be called from any
thread of any domain: the writer and the syncer are two threads of a writers' domain, where no caller's work runs
(the databases of the process share as many of them as the cores, `Writers.writers`), the caller waits on its own
condition variable. A fork's `write` takes the fork's mutex, so one fork can be written to from several threads. `fold`'s `step`
and `init` may run on other domains.
