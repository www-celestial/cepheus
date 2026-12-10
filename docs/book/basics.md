# Basics

The simplest things first, one at a time, in Cesia: a kind and its fields, `Insert`, `Get`, `Update`, `Delete`, `Find`
with a `Where`, a link between two kinds, `Write` for several at once, and the one line that changes for a server. The
examples run on a **fork**, a database in the program's memory that writes nothing to the disk, so they need no server.
Put the blocks one after the other in a file `basics.ce`, and run it:

```sh
cesia run --allow native=cepheus basics.ce
```

What follows each block is what it printed. `native=cepheus` lets the program run the package's engine, the part of
Cepheus compiled to machine code ([the quick start](quickstart.md) installs it).

## A kind and its fields

A **kind** is a sort of thing, with its fields, each of a type: here a client, with a name and a city. A **thing** is a
number, its id. `cepheus.Fork(cepheus.Empty, kinds)` makes an empty database in memory where these kinds are declared:

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result

Client = cepheus.Kind("client", {Name: cepheus.Text(), City: cepheus.Text()})
db = result.Unwrap(cepheus.Fork(cepheus.Empty, [Client]))
io.Print(cepheus.Get(Client, 1, db))
```

```text
Ok(missing)
```

No client 1 yet. Each call gives an `Ok` or an `Err`, and `result.Unwrap` takes the value of an `Ok` (an `Err` stops
the program with its message). The other types are `Int`, `Float`, `Bool`, `Date`, `Money` and `Link`
([kinds](cesia.md#kinds-and-the-values-they-hold)).

## Insert

`cepheus.Insert` writes a new thing with its fields and gives its id:

```cesia norun
ada = result.Unwrap(cepheus.Insert(Client, {Name: "Ada Martin", City: "Lyon"}, db))
bo = result.Unwrap(cepheus.Insert(Client, {Name: "Bo Lind", City: "Paris"}, db))
io.Print(ada, bo)
```

```text
65536 65537
```

## Get

`cepheus.Get` reads a thing's fields:

```cesia norun
io.Print(cepheus.Get(Client, ada, db))
```

```text
Ok({Name: "Ada Martin", City: "Lyon"})
```

## Update

`cepheus.Update` gives new values to some fields; the others stay:

```cesia norun
result.Unwrap(cepheus.Update(Client, bo, {City: "Lyon"}, db))
io.Print(cepheus.Get(Client, bo, db))
```

```text
Ok({Name: "Bo Lind", City: "Lyon"})
```

## Delete

`cepheus.Delete` takes a thing away; reading it then gives `missing`:

```cesia norun
cy = result.Unwrap(cepheus.Insert(Client, {Name: "Cy Moreau", City: "Nice"}, db))
result.Unwrap(cepheus.Delete(Client, cy, db))
io.Print(cepheus.Get(Client, cy, db))
```

```text
Ok(missing)
```

## Find with a Where

A question is a function: its parameters are the unknowns, and it gives `{Where, Give}`. `Where` lists the facts that
must hold, each `[thing, field, value]`; `Give` says what to give for each answer. `cepheus.Find(n, question, db)` gives
the answers, `n` being the number of the function's parameters. The clients of Lyon, by name:

```cesia norun
inLyon = cepheus.Find(2, (c, name) -> {
  Where: [[c, Client.City, "Lyon"], [c, Client.Name, name]],
  Give: {Id: c, Name: name},
  Sort: [name],
}, db)
io.Print(inLyon)
```

```text
Ok([{Id: 65536, Name: "Ada Martin"}, {Id: 65537, Name: "Bo Lind"}])
```

## A link between two kinds

A field `cepheus.Link(to = "client")` holds the id of a client: an invoice belongs to its client. The new kind is
declared as the first one was, in a fork of the database so far, which keeps its clients:

```cesia norun
Invoice = cepheus.Kind("invoice", {Client: cepheus.Link(to = "client"), Total: cepheus.Money(2)})
db = result.Unwrap(cepheus.Fork(db, [Invoice]))
result.Unwrap(cepheus.Insert(Invoice, {Client: ada, Total: 120}, db))
result.Unwrap(cepheus.Insert(Invoice, {Client: ada, Total: 80.5}, db))
io.Print(cepheus.Insert(Invoice, {Client: 12345, Total: 10}, db))
```

```text
Err({Kind: "cepheus", Code: "invalid", Message: "invoice/Client links to client things only, and #12345 is not one"})
```

The third invoice is refused: 12345 is no client. A question follows the link as it follows any field, here from each
invoice to its client's name:

```cesia norun
rows = cepheus.Find(3, (i, c, name) -> {
  Where: [[i, Invoice.Client, c], [c, Client.Name, name]],
  Give: {Client: name, Invoices: cepheus.Count()},
}, db)
io.Print(rows)
```

```text
Ok([{Client: "Ada Martin", Invoices: 2}])
```

`cepheus.Count()` counts the answers that share the other fields of `Give`.

## Write for several at once

`cepheus.Write` writes a **group**, several facts at once, all or nothing. `cepheus.Add(thing, field, value)` adds a
fact, and `cepheus.New(k)` is the k-th new thing of the group: here a client and its invoice, which links to it.

```cesia norun
done = cepheus.Write([
  cepheus.Add(cepheus.New(1), Client.Name, "Di Weber"),
  cepheus.Add(cepheus.New(1), Client.City, "Brest"),
  cepheus.Add(cepheus.New(2), Invoice.Client, cepheus.New(1)),
  cepheus.Add(cepheus.New(2), Invoice.Total, 42),
], db)
io.Print(done)
io.Print(cepheus.Get(Invoice, result.Unwrap(done).Things[2], db))
```

```text
Ok({Group: 11, Things: [65541, 65542]})
Ok({Client: 65541, Total: 42.0})
```

`Things` holds the ids of the new things, in their order. A group that one of its facts makes wrong writes nothing.

## On a server

A database that stays is kept by a server, `cepheus serve` ([the quick start](quickstart.md) starts one). The program
is the same; only the line that makes `db` changes, `cepheus.Connect` with the database's address and a token in place
of `cepheus.Fork`:

```cesia norun
use std/sys

db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Client, Invoice], token = sys.Env("CEPHEUS_TOKEN")))
ana = result.Unwrap(cepheus.Insert(Client, {Name: "Ana Roux", City: "Lille"}, db))
io.Print(cepheus.Get(Client, ana, db))
```

```text
Ok({Name: "Ana Roux", City: "Lille"})
```

The address and the token come from the environment, as `cepheus://localhost:7400/shop` and the secret that
`cepheus token add` gave; reading it needs the permission `env`:

```sh
CEPHEUS_URL=cepheus://localhost:7400/shop CEPHEUS_TOKEN=... cesia run --allow native=cepheus,env basics.ce
```

[Cepheus from Cesia](cesia.md) says the rest of each call, and [Testing](testing.md) how a test forks a database of
its own.
