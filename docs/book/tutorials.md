# Tutorials: business problems solved step by step

Each tutorial takes one problem that business software meets every day, and solves it with Cepheus step by step: the
problem, the Cepheus solution, and why it holds. The words are explained where they first appear, and in the [glossary](glossary.md); every call is described exactly
in [Cepheus from Cesia](cesia.md).

**How to read the code.** The Cesia blocks run as written, against a real server, each time the tests run
(`test/cesia.sh`): each block runs with every block before it, as one program, and what follows it is what it printed.
So the tutorials share one database, as the parts of one application do.

## The tutorials' database

Clients and their invoices, the data every tutorial uses. A **kind** groups the properties of a sort of thing; a
**thing** is a number, its id; a property of `many` values holds a list (a client's phones); `Closed` is a flag that a
closed account has; `Link(to = "client")` links an invoice to a thing that must be a client, SQL's foreign key
([tutorial 10](#10-a-client-with-invoices-cannot-be-deleted-an-invoices-lines-go-with-it)).

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/date
use std/fiber
use std/io
use std/list
use std/math
use std/result
use std/sys
use std/text
use std/value

Client = cepheus.Kind("client", {Name: cepheus.Text(), City: cepheus.Text(), Phone: cepheus.Text(many = true), Closed: cepheus.Bool()})
Invoice = cepheus.Kind("invoice", {
  Client: cepheus.Link(to = "client"), Number: cepheus.Int(unique = true), Total: cepheus.Money(2), Status: cepheus.Text(),
  Date: cepheus.Date(), Due: cepheus.Date(), PaidAt: cepheus.Date(),
})

defn connect(kinds)
  (** The tutorials' database, with these kinds declared in it: its address and its token from the environment. *)
  result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), kinds, token = sys.Env("CEPHEUS_TOKEN")))
end

db = connect([Client, Invoice])
ada = result.Unwrap(cepheus.Insert(Client, {Name: "Ada Martin", City: "Lyon", Phone: ["04 00 00 00 01", "06 00 00 00 01"]}, db))
bo = result.Unwrap(cepheus.Insert(Client, {Name: "Bo Lind", City: "Paris", Phone: ["01 00 00 00 02"]}, db))
cy = result.Unwrap(cepheus.Insert(Client, {Name: "Cy Moreau", City: "Nice"}, db))
di = result.Unwrap(cepheus.Insert(Client, {Name: "Di Weber", City: "Lyon", Closed: true}, db))
io.Print(ada, bo, cy, di)
```

```text
65536 65537 65538 65539
```

## 1. Invoice numbers with no gap

**The problem.** An invoice carries "a sequential number, based on one or more series, which uniquely identifies the
invoice" (the European VAT directive, 2006/112/EC, article 226), and the tax offices of several countries, France
among them, read it as a sequence with no gap: a missing number must be explained. Many clerks and programs bill at
the same time, and some invoices are refused on the way (a closed account, a check that fails): a refused invoice must
take no number.

**The Cepheus solution.** A **counter**, a thing with an `Int` property, that the group making the invoice increments
with `cepheus.Incr`: the database reads the counter when it applies the group, and `into` writes the new value as the
invoice's number, in the same group. A **group** is a write of several facts, all or nothing: refused, it writes
nothing, so it takes no number.

```cesia norun
Counter = cepheus.Kind("counter", {Last: cepheus.Int()})
db = connect([Client, Invoice, Counter])
numbers = result.Unwrap(cepheus.Insert(Counter, {Last: 0}, db))

defn bill(client, total, at, db)
  (** An invoice of this client, numbered in the group that makes it: refused whole, taking no number, when the
      client's account is closed. *)
  cepheus.Write([
    cepheus.Expect(client, Client.Closed),
    cepheus.Incr(numbers, Counter.Last, into = [cepheus.New(1), Invoice.Number]),
    cepheus.Add(cepheus.New(1), Invoice.Client, client),
    cepheus.Add(cepheus.New(1), Invoice.Total, total),
    cepheus.Add(cepheus.New(1), Invoice.Date, at),
    cepheus.Add(cepheus.New(1), Invoice.Status, "unpaid")
  ], db)
end
```

Step by step: `Expect(client, Client.Closed)` holds only if the client has no `Closed` fact (Di has one); `Incr`
counts one more; `New(1)` is the thing the group makes, the invoice, which gets the number. Now 30 invoices at the
same time, one **fiber** each (one of Cesia's light threads), a third of them for Di:

```cesia norun
who = [ada, bo, di]
when = [1772409600, 1748822400, 1772409600]
tasks = [fiber.Spawn(() -> bill(who[1 + math.Mod(k, 3)], 10 * k, when[1 + math.Mod(k, 3)], db)) for k in 1..30]
outcomes = [result.Unwrap(fiber.Wait(t)) for t in tasks]
io.Print("written:", list.Count(result.IsOk, outcomes), "refused:", list.Count(result.IsErr, outcomes))
got = result.Unwrap(cepheus.Find(2, (i, n) -> {Where: [[i, Invoice.Number, n]], Give: {Number: n}, Sort: [n]}, db))
io.Print([r.Number for r in got])
io.Print(cepheus.Get(Counter, numbers, db))
```

```text
written: 20 refused: 10
[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
Ok({Last: 20})
```

(Ada's invoices are dated 2 March 2026, Bo's 2 June 2025: `when` gives seconds since 1970, as `sys.Now()` does.) The
20 invoices written hold the numbers 1 to 20, whatever order the fibers ran in, and the 10 refused took none.

**Why it holds.** Cepheus takes no lock: its one writer applies the groups in order, reading the counter at each,
and the groups that arrive while the disk works share the next fsync (group commit), so 30 clerks wait for about one
fsync together, not 30 one after the other.

## 2. A job queue where each job is taken once

**The problem.** Work to do later is put in a queue: send a reminder, make a PDF, call a bank. Several workers take the
jobs, at the same time; each job must be done once, never by two workers, and a worker that stops in the middle of a
job (a crash, a deployment) must not lose it.

**The Cepheus solution.** A job is a thing with a `State`. A worker takes a job by a group that holds only if the job
is still queued (`Expect`), and marks it taken in the same group: of two workers that try the same job, the second's
group is refused with Code `"conflict"`, and that worker takes another. Nothing is locked: the refusal is the answer
of the same round trip.

```cesia norun
Job = cepheus.Kind("job", {Task: cepheus.Text(), State: cepheus.Text(), Worker: cepheus.Int(), Since: cepheus.Date()})
db = connect([Client, Invoice, Counter, Job])
for k in 1..40
  result.Unwrap(cepheus.Insert(Job, {Task: "send reminder $k", State: "queued"}, db))
end

defn take(w, db)
  (** Worker w takes one of the four oldest queued jobs (each worker aims at another one): an Ok of its id, an Ok of
      missing when none is queued, or the write's Err; a job another worker took first is a conflict, and w looks
      again. *)
  while true
    next = cepheus.Find(1, (j) -> {Where: [[j, Job.State, "queued"]], Give: {Job: j}, Sort: [j], Limit: 4}, db)?
    return result.Ok(missing) if value.Len(next) == 0
    j = next[1 + math.Mod(w, value.Len(next))].Job
    taken = cepheus.Write([
      cepheus.Expect(j, Job.State, "queued"),
      cepheus.Add(j, Job.State, "taken"), cepheus.Add(j, Job.Worker, w), cepheus.Add(j, Job.Since, sys.Now())
    ], db)
    return result.Ok(j) if result.IsOk(taken)
    return taken if taken.Error.Code != "conflict"
  end
end

defn worker(w, db)
  (** Takes jobs until none is queued, does each, and marks it done: an Ok of the number of jobs it did. *)
  did = 0
  while true
    j = take(w, db)?
    break if value.IsMissing(j)
    (* the work itself: here, send the reminder *)
    cepheus.Update(Job, j, {State: "done"}, db)?
    did += 1
  end
  result.Ok(did)
end
```

Four workers, at the same time:

```cesia norun
crew = [fiber.Spawn(() -> worker(w, db)) for w in 1..4]
did = [result.Unwrap(result.Unwrap(fiber.Wait(c))) for c in crew]
done = result.Unwrap(cepheus.Find(1, (j) -> {Where: [[j, Job.State, "done"]], Give: {Done: cepheus.Count()}}, db))
io.Print("jobs done by the workers:", list.Reduce((a, b) -> a + b, 0, did), "jobs done in the database:", done[1].Done)
```

```text
jobs done by the workers: 40 jobs done in the database: 40
```

The workers did 40 jobs between them and the database holds 40 jobs done: had two workers taken one job, they would
have counted 41. **A worker that stops** leaves its job taken; a sweep puts back the jobs taken more than 5 minutes
ago, each only if nobody took it again since (the same state and the same time, two `Expect`s):

```cesia norun
lost = result.Unwrap(cepheus.Insert(Job, {Task: "send reminder 41", State: "taken", Worker: 9, Since: sys.Now() - 3600}, db))
stale = result.Unwrap(cepheus.Find(2, (j, s) -> {
  Where: [[j, Job.State, "taken"], [j, Job.Since, s], cepheus.Below(s, sys.Now() - 300)],
  Give: {Job: j, Since: s},
}, db))
for r in stale
  back = [cepheus.Expect(r.Job, Job.State, "taken"), cepheus.Expect(r.Job, Job.Since, r.Since), cepheus.Add(r.Job, Job.State, "queued")]
  io.Print(result.IsOk(cepheus.Write(back, db)))
end
io.Print(result.Unwrap(cepheus.Get(Job, lost, db)).State)
```

```text
true
queued
```

**Why it holds.** Each job is taken once, by `Expect`, in a strictly serializable order
([G4](guarantees.md#g4-strict-serializability)). Nothing is held during the work: a job's state is a fact, its history
kept (who took it, when, why it went back). A worker that stops in the middle of a job leaves it taken: the sweep above
brings it back.

## 3. Test data that leaves nothing

**The problem.** A test, or a "what if" (the totals if prices rose by 5 %), writes real data through the real code,
checks the result, and must leave nothing behind: not in the database, not in its counters, not in its history.

**The Cepheus solution.** A **fork**: a database in the program's memory that starts as another one, with every
check (types, `unique`, `Expect`, rules), and whose writes go nowhere. Making one copies nothing (the fork shares the
state it starts from) ([forks](cesia.md#forks)).

```cesia norun
what = result.Unwrap(cepheus.Fork(db))
for k in 1..3
  result.Unwrap(bill(bo, 1000 * k, 1772409600, what))
end
io.Print(cepheus.Get(Counter, numbers, what), cepheus.Get(Counter, numbers, db))
io.Print(bill(di, 50, 1772409600, what).Error.Code)
```

```text
Ok({Last: 23}) Ok({Last: 20})
conflict
```

The fork numbered three invoices, 21 to 23, with the code of [tutorial 1](#1-invoice-numbers-with-no-gap); the
database's counter is still at 20, and Di's invoice is refused in the fork as it would be in the database. A test of
`cesia test` needs no server at all: it forks `cepheus.Empty`, an empty database, with the kinds it uses.

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/list
use std/result

Counter = cepheus.Kind("counter", {Last: cepheus.Int()})
Invoice = cepheus.Kind("invoice", {Number: cepheus.Int(unique = true), Total: cepheus.Money(2)})

defn isNumberedWithoutGap()
  t = cepheus.Fork(cepheus.Empty, [Counter, Invoice])?
  c = cepheus.Insert(Counter, {Last: 0}, t)?
  bill = [cepheus.Incr(c, Counter.Last, into = [cepheus.New(1), Invoice.Number]), cepheus.Add(cepheus.New(1), Invoice.Total, 10)]
  first = cepheus.Write(bill, t)?.Things[1]
  refused = cepheus.Write(list.Prepend(cepheus.Expect(c, Counter.Last, 99), bill), t)
  second = cepheus.Write(bill, t)?.Things[1]
  refused.Error.Code == "conflict" and cepheus.Get(Invoice, first, t)?.Number == 1 and cepheus.Get(Invoice, second, t)?.Number == 2
end
```

```text
cesia test --allow native=cepheus
```

**Why it holds.** A fork leaves nothing anywhere, guaranteed: the database it starts from and its history do not
change ([G8](guarantees.md#g8-forks)), no lock is taken, and any number of forks of one database live at once, each its
own. A fork's writes stay in the program's memory, so a test that writes gigabytes needs that memory; and a fork of a
database read at the server (a program on another machine) is not built yet
([cesia](cesia.md#what-is-not-built-yet)).

## 4. Pages that never skip a row

**The problem.** A list of invoices is read a page at a time, the largest first. Between two pages, others write:
a new invoice must not make the next page show a row twice or hide one, and page 400 must cost what page 1 costs.

**The Cepheus solution.** `Sort`, `Limit` and `After`: the next page is the rows that come after the last row shown,
in the order ([pages](cesia.md#sort-limit-and-after-pages)).

```cesia norun
page = (after) -> ((i, t, c, n) -> {
  Where: [[i, Invoice.Total, t], [i, Invoice.Client, c], [c, Client.Name, n]],
  Give: {Total: t, Client: n},
  Sort: [cepheus.Desc(t)],
  Limit: 3,
  After: after,
})
first = result.Unwrap(cepheus.Find(4, page(missing), db))
io.Print(first)
(* meanwhile, another clerk writes an invoice larger than all of them *)
result.Unwrap(bill(ada, 1000, 1772409600, db))
io.Print(cepheus.Find(4, page(first[3]), db))
```

```text
[{Total: 300.0, Client: "Ada Martin"}, {Total: 280.0, Client: "Bo Lind"}, {Total: 270.0, Client: "Ada Martin"}]
Ok([{Total: 250.0, Client: "Bo Lind"}, {Total: 240.0, Client: "Ada Martin"}, {Total: 220.0, Client: "Bo Lind"}])
```

The second page goes on after 270, whatever came before it meanwhile; the new invoice is on the first page, for whoever
reads it next.

**Why it holds.** `After` breaks ties by the other fields of the row itself, so two rows are equal in the order only
when they are the same row, and it needs no index chosen for it; the page after a row costs the same at any depth
([how it is answered](cesia.md#sort-limit-and-after-pages)).

**A list of the clients by their ids**, as an admin page shows a kind: the same question, sorted by the thing; `Above`
on a thing keeps the ones made after it.

```cesia norun
clients = (after) -> ((c, n) -> {
  Where: [[c, Client.Name, n]],
  Give: {Id: c, Name: n},
  Sort: [c],
  Limit: 2,
  After: after,
})
one = result.Unwrap(cepheus.Find(2, clients(missing), db))
io.Print(one)
io.Print(cepheus.Find(2, clients(one[2]), db))
io.Print(cepheus.Find(2, (c, n) -> {Where: [[c, Client.City, "Lyon"], [c, Client.Name, n], cepheus.Above(c, ada)], Give: {Id: c, Name: n}, Sort: [c]}, db))
```

```text
[{Id: 65536, Name: "Ada Martin"}, {Id: 65537, Name: "Bo Lind"}]
Ok([{Id: 65538, Name: "Cy Moreau"}, {Id: 65539, Name: "Di Weber"}])
Ok([{Id: 65539, Name: "Di Weber"}])
```

It reads a page from its cursor on: the column of `Client.Name` keeps the things in the order of their ids, so a
page of 51 of a million things costs what a page of 51 of ten thousand costs.

## 5. Clients with no invoice this year

**The problem.** Marketing wants the clients who bought nothing this year, to call them. The answer is about what is
*not* in the database.

**The Cepheus solution.** `cepheus.Not`: the client is kept when no invoice of theirs is dated this year. The
variables `i` and `d` are the `Not`'s own (they appear nowhere else in the question): "there is no `i` and `d` such
that...".

```cesia norun
y2026 = 1767225600
y2027 = 1798761600
idle = (c, n, i, d) -> {
  Where: [[c, Client.Name, n], cepheus.Not([i, Invoice.Client, c], [i, Invoice.Date, d], cepheus.Between(d, y2026, y2027 - 0.001))],
  Give: {Name: n},
  Sort: [n],
}
io.Print(cepheus.Find(4, idle, db))
```

```text
Ok([{Name: "Bo Lind"}, {Name: "Cy Moreau"}, {Name: "Di Weber"}])
```

Bo's invoices are of 2025, Cy has none, and Di's were refused. The list can stay live on the marketing screen: a
`Watch` of the same question sends the rows it loses and gains. Bo buys:

```cesia norun
w = result.Unwrap(cepheus.Watch(4, idle, db))
fiber.Receive(w.Changes)
result.Unwrap(bill(bo, 75, 1772409600, db))
io.Print(result.Unwrap(fiber.Receive(w.Changes)).Removed)
cepheus.Close(w)
```

```text
[{Name: "Bo Lind"}]
```

**Why it holds.** For each client, `Not` is one lookup that must find nothing (an **anti-join**). Cepheus has no
`NULL`, so `Not` has one meaning: a missing value never empties the answer. And a `Watch` keeps the answer live, each
change computed from the facts that changed ([Not, Or and In](cesia.md#not-or-and-in)).

## 6. Invoices of Lyon or Paris, unpaid or disputed

**The problem.** The collections desk wants the invoices of two cities that are unpaid or disputed, counted by city
and state; then a list of what is urgent: the unpaid invoices of Paris over 200, and every disputed one, wherever.

**The Cepheus solution.** `cepheus.In` for "one of these values", `cepheus.Or` for "one of these conditions". First,
some invoices are paid and some disputed (`byTotal` finds an invoice by its total, which is unique here):

```cesia norun
defn byTotal(t)
  (** The invoice of this total. *)
  result.Unwrap(cepheus.Find(1, (i) -> {Where: [[i, Invoice.Total, t]], Give: {Invoice: i}}, db))[1].Invoice
end
for t in [30, 60, 10]
  result.Unwrap(cepheus.Update(Invoice, byTotal(t), {Status: "paid"}, db))
end
result.Unwrap(bill(cy, 55, 1772409600, db))
for t in [90, 40, 55]
  result.Unwrap(cepheus.Update(Invoice, byTotal(t), {Status: "disputed"}, db))
end
open = cepheus.Find(4, (i, c, city, s) -> {
  Where: [[i, Invoice.Client, c], [c, Client.City, city], cepheus.In(city, ["Lyon", "Paris"]),
    [i, Invoice.Status, s], cepheus.In(s, ["unpaid", "disputed"])],
  Give: {City: city, Status: s, Invoices: cepheus.Count()},
  Sort: [city, s],
}, db)
io.Print(open)
urgent = cepheus.Find(5, (i, c, n, t, s) -> {
  Where: [[i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t], [i, Invoice.Status, s],
    cepheus.Or(cepheus.And([c, Client.City, "Paris"], [i, Invoice.Status, "unpaid"], cepheus.Above(t, 200)), [i, Invoice.Status, "disputed"])],
  Give: {Name: n, Total: t, Status: s},
  Sort: [n, t],
}, db)
io.Print(urgent)
```

```text
Ok([{City: "Lyon", Status: "disputed", Invoices: 1}, {City: "Lyon", Status: "unpaid", Invoices: 8}, {City: "Paris", Status: "disputed", Invoices: 1}, {City: "Paris", Status: "unpaid", Invoices: 9}])
Ok([{Name: "Ada Martin", Total: 90.0, Status: "disputed"}, {Name: "Bo Lind", Total: 40.0, Status: "disputed"}, {Name: "Bo Lind", Total: 220.0, Status: "unpaid"}, {Name: "Bo Lind", Total: 250.0, Status: "unpaid"}, {Name: "Bo Lind", Total: 280.0, Status: "unpaid"}, {Name: "Cy Moreau", Total: 55.0, Status: "disputed"}])
```

Cy's disputed invoice is in Nice: out of the first question, in the second.

**Why it holds.** Each alternative of `Or` is asked as a question of its own, from the index that gives it the
fewest candidates (here the disputed invoices, read from the index of `Status`), with the alternatives before it as
`Not`s, so their answers never overlap and none is kept to remove copies; each answer comes once, guaranteed
([G11](guarantees.md#g11-exact-answers)).

## 7. A stock that never goes below zero

**The problem.** A shop sells its last lamps to many buyers at once. The stock must never go below zero: no lamp sold
that is not there, whatever the number of buyers clicking at the same moment.

**The Cepheus solution.** The stock is a counter that each order counts down with `Incr`, in the order's group, and a
**constraint**, a rule whose head is `cepheus.Never`, refuses every group after which a stock would be negative
([rules](cesia.md#rules), [G18](guarantees.md#g18-constraints-hold)). The rule is defined once, at the program's start:

```cesia norun
Item = cepheus.Kind("item", {Name: cepheus.Text(), Stock: cepheus.Int()})
db = connect([Client, Invoice, Counter, Job, Item])
never = cepheus.Rule("stock-never-negative", 2, (x, q) -> {Where: [[x, Item.Stock, q], cepheus.Below(q, 0)], Then: cepheus.Never})
io.Print(cepheus.Define([never], db))
lamp = result.Unwrap(cepheus.Insert(Item, {Name: "desk lamp", Stock: 10}, db))
orders = [fiber.Spawn(() -> cepheus.Write([cepheus.Incr(lamp, Item.Stock, by = -1)], db)) for k in 1..12]
outcomes = [result.Unwrap(fiber.Wait(o)) for o in orders]
io.Print("sold:", list.Count(result.IsOk, outcomes), "refused:", [r.Error.Code for r in list.Filter(result.IsErr, outcomes)])
io.Print(cepheus.Get(Item, lamp, db))
```

```text
Ok(missing)
sold: 10 refused: ["invalid", "invalid"]
Ok({Name: "desk lamp", Stock: 0})
```

Twelve buyers, ten lamps: ten orders written, two refused, the stock at 0. An order's other facts (its lines, its
client) go in the same group as the `Incr`, so a refused order leaves none of them.

**Why it holds.** The stock stays at zero or more, guaranteed. A constraint of Cepheus is a question over any facts
("the lamps reserved never exceed the lamps in stock", over the order lines), and its one writer checks each group
against the database the groups before it made, so two orders at once never both take the last lamp.

## 8. Invoices paid late, loans between 2.5 and 3 %

**The problem.** Finance wants the invoices paid after their due date (two dates of one invoice compared with each
other), and the loans whose rate is between 2.5 and 3 % (a range of floats).

**The Cepheus solution.** `cepheus.Less(x, y)` keeps $x < y$, two variables of one type; `Between` takes a `Float`
variable ([Less, LessOrEqual and Optional](cesia.md#less-lessorequal-and-optional)). First, three of Ada's invoices are
paid, with their due dates:

```cesia norun
for x in [[120, 1774915200, 1776211200], [150, 1774915200, 1774915200], [180, 1777507200, 1779235200]]
  result.Unwrap(cepheus.Update(Invoice, byTotal(x[1]), {Due: x[2], PaidAt: x[3], Status: "paid"}, db))
end
late = result.Unwrap(cepheus.Find(6, (i, c, n, t, d, p) -> {
  Where: [[i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t], [i, Invoice.Due, d], [i, Invoice.PaidAt, p], cepheus.Less(d, p)],
  Give: {Client: n, Total: t, Due: d, Paid: p},
  Sort: [t],
}, db))
io.Print([{Client: r.Client, Total: r.Total, DaysLate: (r.Paid - r.Due) / 86400} for r in late])

Loan = cepheus.Kind("loan", {Client: cepheus.Link(), Rate: cepheus.Float()})
db = connect([Client, Invoice, Counter, Job, Item, Loan])
for x in [[ada, 2.4], [bo, 2.5], [cy, 2.75], [ada, 3.0], [bo, 3.1]]
  result.Unwrap(cepheus.Insert(Loan, {Client: x[1], Rate: x[2]}, db))
end
io.Print(cepheus.Find(4, (l, c, n, r) -> {
  Where: [[l, Loan.Rate, r], cepheus.Between(r, 2.5, 3.0), [l, Loan.Client, c], [c, Client.Name, n]],
  Give: {Client: n, Rate: r},
  Sort: [r],
}, db))
```

```text
[{Client: "Ada Martin", Total: 120.0, DaysLate: 15.0}, {Client: "Ada Martin", Total: 180.0, DaysLate: 20.0}]
Ok([{Client: "Bo Lind", Rate: 2.5}, {Client: "Cy Moreau", Rate: 2.75}, {Client: "Ada Martin", Rate: 3.0}])
```

The invoice of 150 was paid on its due date: `Less` is strict, so it is not late (`LessOrEqual` would keep it).

**Why it holds.** Two dates of one invoice are compared row by row. Between two things (the invoices dated after a
client's last payment, say), Cepheus reads the second side as a range of its sorted index once the first is bound, the
inequality join of [Khayyat 2015](references.md#joins). On floats, Cepheus orders as its `Sort` does, IEEE 754's
totalOrder: $-0$ comes before $0$, so `Below(r, 0)` keeps a $-0$, and NaN comes after every number.

## 9. Clients with their phone, if they have one

**The problem.** The list of clients for the call center: every client, with each of their phones, and the clients
without a phone too, last, so that they get one.

**The Cepheus solution.** `cepheus.Optional([c, Client.Phone, p])`: for each client, a row for each phone, or one row
where `p` is `missing` when the client has none. This is SQL's `LEFT JOIN`.

```cesia norun
calls = (c, n, p) -> {Where: [[c, Client.Name, n], cepheus.Optional([c, Client.Phone, p])], Give: {Name: n, Phone: p}, Sort: [n]}
io.Print(cepheus.Find(3, calls, db))
byPhone = (c, n, p) -> {Where: [[c, Client.Name, n], cepheus.Optional([c, Client.Phone, p])], Give: {Name: n, Phone: p}, Sort: [cepheus.Desc(p)]}
io.Print(cepheus.Find(3, byPhone, db))
```

```text
Ok([{Name: "Ada Martin", Phone: "04 00 00 00 01"}, {Name: "Ada Martin", Phone: "06 00 00 00 01"}, {Name: "Bo Lind", Phone: "01 00 00 00 02"}, {Name: "Cy Moreau", Phone: missing}, {Name: "Di Weber", Phone: missing}])
Ok([{Name: "Ada Martin", Phone: "06 00 00 00 01"}, {Name: "Ada Martin", Phone: "04 00 00 00 01"}, {Name: "Bo Lind", Phone: "01 00 00 00 02"}, {Name: "Cy Moreau", Phone: missing}, {Name: "Di Weber", Phone: missing}])
```

Ada has two phones, so two rows; the clients without one come last, in both orders. On the call center's screen the
list is live: Cy gives a phone, and the change takes away Cy's row without one and gives the row with it.

```cesia norun
w = result.Unwrap(cepheus.Watch(3, calls, db))
fiber.Receive(w.Changes)
result.Unwrap(cepheus.Write([cepheus.Add(cy, Client.Phone, "04 00 00 00 03")], db))
change = result.Unwrap(fiber.Receive(w.Changes))
io.Print(change.Added, change.Removed)
cepheus.Close(w)
```

```text
[{Name: "Cy Moreau", Phone: "04 00 00 00 03"}] [{Name: "Cy Moreau", Phone: missing}]
```

**Why it holds.** A missing value comes last in both directions, so the list by phone, largest first, ends with the
clients who have none. The meaning is SPARQL's `OPTIONAL` for one pattern
([Pérez, Arenas and Gutierrez 2009](references.md#joins)), with one rule: the optional variable is in no other part of
the question, so the question has one meaning whatever the order of its parts.

## 10. A client with invoices cannot be deleted; an invoice's lines go with it

**The problem.** A client leaves, or was entered twice, and someone deletes it. Its invoices must stay, and keep their
client: an invoice is an accounting record, kept for ten years in France (Code de commerce, article L123-22), and an
invoice whose client is gone points to nothing. A draft invoice that is thrown away, on the other hand, takes its lines
with it: a line means nothing without its invoice. And a clerk's note about that draft stays: it only loses its link.

**The Cepheus solution.** A link that names a kind, `cepheus.Link(to = "client")`, which the tutorials' database
declares for `Invoice.Client` from the start: at each write, the thing linked must be a client, that is, have a fact
of the kind client (a field of a client); this is SQL's **foreign key**, `REFERENCES client`. `onDelete` says what a
link does when its thing stops being of the kind: `"refuse"`, the default, refuses the deletion; `"cascade"` deletes
the linking thing with it; `"clear"` retracts the link. `cepheus.Delete(kind, id, db)` deletes a thing of a kind, SQL's
`DELETE`: its facts of that kind are retracted, and the links to it follow their `onDelete`, in one group.

```cesia norun
Line = cepheus.Kind("line", {Invoice: cepheus.Link(to = "invoice", onDelete = "cascade"), Label: cepheus.Text(), Amount: cepheus.Money(2)})
Note = cepheus.Kind("note", {About: cepheus.Link(to = "invoice", onDelete = "clear"), Text: cepheus.Text()})
db = connect([Client, Invoice, Counter, Line, Note])
io.Print(cepheus.Insert(Invoice, {Client: numbers, Total: 5, Status: "draft"}, db))
```

```text
Err({Kind: "cepheus", Code: "invalid", Message: "invoice/Client links to client things only, and #65540 is not one"})
```

Step by step: `Connect` declares the two new kinds and their links; an invoice whose client is tutorial 1's counter
is refused, since that thing is no client. Now Ada, who has invoices:

```cesia norun
io.Print(cepheus.Delete(Client, ada, db))
io.Print(cepheus.Get(Client, ada, db))
```

```text
Err({Kind: "cepheus", Code: "invalid", Message: "the client #65536 cannot be deleted while the invoice #65542 links to it (invoice/Client: refuse)"})
Ok({Name: "Ada Martin", City: "Lyon", Phone: ["04 00 00 00 01", "06 00 00 00 01"], Closed: missing})
```

Her deletion is refused, naming one of her invoices, and nothing was written. A new client, Eve, and a draft for her
with two lines and a note, then thrown away, while a screen watches the draft's lines:

```cesia norun
eve = result.Unwrap(cepheus.Insert(Client, {Name: "Eve Roux", City: "Lille"}, db))
draft = result.Unwrap(cepheus.Insert(Invoice, {Client: eve, Total: 120, Status: "draft"}, db))
paper = result.Unwrap(cepheus.Insert(Line, {Invoice: draft, Label: "paper", Amount: 20}, db))
ink = result.Unwrap(cepheus.Insert(Line, {Invoice: draft, Label: "ink", Amount: 100}, db))
memo = result.Unwrap(cepheus.Insert(Note, {About: draft, Text: "Eve asked for a discount"}, db))
w = result.Unwrap(cepheus.Watch(2, (l, a) -> {Where: [[l, Line.Invoice, draft], [l, Line.Amount, a]], Give: {Line: l, Amount: a}}, db))
fiber.Receive(w.Changes)
io.Print(cepheus.Delete(Invoice, draft, db, why = "draft thrown away"))
io.Print(result.Unwrap(fiber.Receive(w.Changes)).Removed)
cepheus.Close(w)
io.Print(cepheus.Get(Invoice, draft, db), cepheus.Get(Line, paper, db), cepheus.Get(Line, ink, db), cepheus.Get(Note, memo, db))
io.Print(cepheus.Delete(Client, eve, db), cepheus.Get(Client, eve, db))
```

```text
Ok(190)
[{Line: 65614, Amount: 100.0}, {Line: 65613, Amount: 20.0}]
Ok(missing) Ok(missing) Ok(missing) Ok({About: missing, Text: "Eve asked for a discount"})
Ok(191) Ok(missing)
```

One group deleted the draft and its two lines (`cascade`) and retracted the note's link (`clear`), and the screen got
it as one change that takes both lines away. Eve then had no invoice left, and is deleted. A deleted thing stays in the
history: the journal keeps every group, this one too, with who and why ([Cepheus from Cesia](cesia.md#deleting-a-thing));
`cepheus.Erase(eve, db, kind = Client)` would take her out of the history too ([erasing](cesia.md#erasing-a-thing-the-right-to-be-forgotten)).

**Why it holds.** Cepheus indexes every fact both ways, by its value too, so the things that link to a thing, an
invoice's lines, are always one lookup away. A token deletes only if it may write every kind its deletion can reach,
and is refused whole otherwise. A cascade is bounded: past the group's work budget (a million facts for one `Delete`)
it is refused whole, nothing done. A deleted client stays in the history; erasing a thing from the history is another
operation, `Erase`, whose facts leave the disk at the next compaction
([erasing](cesia.md#erasing-a-thing-the-right-to-be-forgotten)). A thing also stops being a client when its last client
fact is retracted, by `Retract` as by `Delete`, and the links to it follow their `onDelete` all the same.

## 11. A monthly report of sales, by client, in the company's time zone

**The problem.** The accountant wants the sales of each month: the total, the mean invoice, how many clients bought
and how many invoices, then the same by client. The company is in Paris, so a month is a month of Paris: an invoice
written at 00:30 on 1 February in Paris is February's, though it is still 31 January at 23:30 in UTC, the time a date
is kept in. And the report stays on a screen, live.

**The Cepheus solution.** Four aggregates of `Give` ([Reports](cesia.md#reports-avg-countx-values-quantile-variance-stddev-trunc)):
`cepheus.Sum(t)`, `cepheus.Avg(t)` (the mean, exact: money stays money, rounded to the cent), `cepheus.Count(c)` (the
number of *different* clients, SQL's `COUNT(DISTINCT client)`) and `cepheus.Count()` (the number of answers); and
`cepheus.Trunc(d, "month", zone = "Europe/Paris")`, the instant a date's month starts in Paris (with its summer time),
a field of `Give` that is a key of the rows, as SQL's `GROUP BY date_trunc(...)`. Seven invoices of January to April
2027, kept in `sales`:

```cesia norun
written = [[ada, 100, 1800007200], [bo, 250, 1801438200], [ada, 80, 1802250000], [cy, 40, 1803135600],
           [bo, 120, 1806273000], [ada, 60, 1806532200], [cy, 200, 1807516800]]
sales = [result.Unwrap(cepheus.Insert(Invoice, {Client: x[1], Total: x[2], Status: "unpaid", Date: x[3]}, db)) for x in written]
paris(d) = cepheus.Trunc(d, "month", zone = "Europe/Paris")
months = (i, c, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1798758000, 1809122399), [i, Invoice.Client, c], [i, Invoice.Total, t]],
  Give: {Month: paris(d), Total: cepheus.Sum(t), Mean: cepheus.Avg(t), Clients: cepheus.Count(c), Invoices: cepheus.Count()},
}
report = (i, c, d, t) -> {Where: months(i, c, d, t).Where, Give: months(i, c, d, t).Give, Sort: [paris(d)]}
for r in result.Unwrap(cepheus.Find(4, report, db))
  io.Print(date.Format(date.FromUnix(r.Month)), r.Total, r.Mean, r.Clients, r.Invoices)
end
```

```text
2026-12-31T23:00:00Z 100.0 100.0 1 1
2027-01-31T23:00:00Z 370.0 123.33 3 3
2027-02-28T23:00:00Z 120.0 120.0 1 1
2027-03-31T22:00:00Z 260.0 130.0 2 2
```

Step by step: `Between` keeps the dates from 1 January 2027 at midnight in Paris (31 December 2026, 23:00 UTC) to the
end of April in Paris; `Trunc` gives each invoice the start of its month in Paris, so February starts at 23:00 UTC on
31 January, and April at 22:00 UTC on 31 March, Paris being then in summer time (UTC+2). Bo's invoice of 23:30 UTC on 31
January is February's, and Ada's of 22:30 UTC on 31 March April's. The same report in UTC, `Trunc(d, "month")`, puts
both a month earlier:

```cesia norun
utc = (i, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1798758000, 1809122399), [i, Invoice.Total, t]],
  Give: {Month: cepheus.Trunc(d, "month"), Total: cepheus.Sum(t)},
  Sort: [cepheus.Trunc(d, "month")],
}
io.Print([{Month: date.FormatDate(date.FromUnix(r.Month)), Total: r.Total} for r in result.Unwrap(cepheus.Find(3, utc, db))])
```

```text
[{Month: "2027-01-01", Total: 350.0}, {Month: "2027-02-01", Total: 120.0}, {Month: "2027-03-01", Total: 180.0}, {Month: "2027-04-01", Total: 200.0}]
```

By client: the month is a key with the client's name.

```cesia norun
byClient = (i, c, n, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1798758000, 1809122399), [i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t]],
  Give: {Month: paris(d), Client: n, Total: cepheus.Sum(t), Invoices: cepheus.Count()},
  Sort: [paris(d), n],
}
for r in result.Unwrap(cepheus.Find(5, byClient, db))
  io.Print(date.Format(date.FromUnix(r.Month)), r.Client, r.Total, r.Invoices)
end
```

```text
2026-12-31T23:00:00Z Ada Martin 100.0 1
2027-01-31T23:00:00Z Ada Martin 80.0 1
2027-01-31T23:00:00Z Bo Lind 250.0 1
2027-01-31T23:00:00Z Cy Moreau 40.0 1
2027-02-28T23:00:00Z Bo Lind 120.0 1
2027-03-31T22:00:00Z Ada Martin 60.0 1
2027-03-31T22:00:00Z Cy Moreau 200.0 1
```

On the accountant's screen the report is live: a `Watch` of the same question (a watch of aggregates keeps every group:
no `Sort`) gets, when Bo is invoiced 90 on 25 April, the change of April's row only.

```cesia norun
w = result.Unwrap(cepheus.Watch(4, months, db))
fiber.Receive(w.Changes)
result.Unwrap(cepheus.Insert(Invoice, {Client: bo, Total: 90, Status: "unpaid", Date: 1808643600}, db))
change = result.Unwrap(fiber.Receive(w.Changes))
row(r) = {Month: date.Format(date.FromUnix(r.Month)), Total: r.Total, Mean: r.Mean, Clients: r.Clients}
io.Print([row(r) for r in change.Added], [row(r) for r in change.Removed])
cepheus.Close(w)
```

```text
[{Month: "2027-03-31T22:00:00Z", Total: 350.0, Mean: 116.67, Clients: 3}] [{Month: "2027-03-31T22:00:00Z", Total: 260.0, Mean: 130.0, Clients: 2}]
```

**Why it holds.** Cepheus reads the system's zone database (`/usr/share/zoneinfo`), so a month starts when the zone
says, summer time days included. A
mean of money is money, rounded half away from zero to the cent (123.33), from the exact sum; of ints and floats it is a
float. Cepheus gives the instant (seconds since 1970, UTC), and the program prints it as it wants. In a zone that moves
by half an hour (Lord Howe Island, in Australia), the hour that a half-hour fall-back repeats starts at the change, so
that the hours, like the days, are one after the other on the time line
([Trunc](cesia.md#reports-avg-countx-values-quantile-variance-stddev-trunc)). The watch's change is computed by
difference: the sums, the mean's exact sum and the bag of clients of April subtract and add; nothing else is asked
again.

## 12. The median and spread of payment delays, the list of products of each invoice

**The problem.** The credit manager wants to know how late each client pays: the median delay (half of the payments
come sooner, half later), the delay that 90 % of the payments meet, the mean and the spread (the standard deviation);
and the order desk wants each invoice with the list of its products.

**The Cepheus solution.** `cepheus.Median(x)`, which is `cepheus.Quantile(x, 0.5)`, the value between the two middle
ones (Hyndman and Fan's definition 7); `cepheus.Quantile(x, 0.9)`;
`cepheus.Stddev(x)`, the standard deviation of the sample; and `cepheus.Values(n)`, the different values of a group as
a list, in order, SQL's `array_agg(DISTINCT ...)`, joined in Cesia with `text.Join` (SQL's `string_agg`). A payment
keeps its delay in days, which the program computes when the payment comes: a question has no arithmetic yet (batch
B13 of the plan), so the delay is a fact, as a column would be.

```cesia norun
Payment = cepheus.Kind("payment", {Invoice: cepheus.Link(to = "invoice"), Days: cepheus.Int()})
db = connect([Client, Invoice, Line, Payment])
days = [0, 30, 12, 5, 45, 3, 60]
for k in 1..7
  result.Unwrap(cepheus.Insert(Payment, {Invoice: sales[k], Days: days[k]}, db))
end
delays = (p, i, c, n, x) -> {
  Where: [[p, Payment.Invoice, i], [p, Payment.Days, x], [i, Invoice.Client, c], [c, Client.Name, n]],
  Give: {Client: n, Median: cepheus.Median(x), Late90: cepheus.Quantile(x, 0.9), Mean: cepheus.Avg(x), Spread: cepheus.Stddev(x), Payments: cepheus.Count()},
  Sort: [n],
}
for r in result.Unwrap(cepheus.Find(5, delays, db))
  io.Print(r)
end
all = (p, x) -> {Where: [[p, Payment.Days, x]], Give: {Median: cepheus.Median(x), Late90: cepheus.Quantile(x, 0.9), Spread: cepheus.Stddev(x), Middle: cepheus.Quantile(x, 0.5, discrete = true)}}
io.Print(cepheus.Find(2, all, db))
```

```text
{Client: "Ada Martin", Median: 3.0, Late90: 10.2, Mean: 5.0, Spread: 6.244997998398398, Payments: 3}
{Client: "Bo Lind", Median: 37.5, Late90: 43.5, Mean: 37.5, Spread: 10.606601717798213, Payments: 2}
{Client: "Cy Moreau", Median: 32.5, Late90: 54.5, Mean: 32.5, Spread: 38.890872965260115, Payments: 2}
Ok([{Median: 12.0, Late90: 51.00000000000001, Spread: 23.348294523216403, Middle: 12}])
```

Step by step: Ada paid after 0, 12 and 3 days, so her median is 3; Bo after 30 and 45, so his median is between them,
37.5, as the 90 % one is 43.5 (30 + 0.9 × 15); Cy's spread is the largest. Over all seven payments, the median is the
fourth delay in order, 12, and the 90 % one is 51.00000000000001: 0.9 × 6 is a little more than 5.4 in floats, and
the quantile interpolates as Hyndman and Fan say, between the sixth and seventh delays. With `discrete = true` the
quantile is one of the delays. A mean and a spread of ints are floats; `Stddev` of one payment is `missing`. The
products of each invoice:

```cesia norun
for x in [[1, "paper", 30], [1, "ink", 70], [2, "toner", 150], [2, "paper", 60], [2, "ink", 40], [4, "paper", 40]]
  result.Unwrap(cepheus.Insert(Line, {Invoice: sales[x[1]], Label: x[2], Amount: x[3]}, db))
end
products = (l, i, n, a) -> {
  Where: [[l, Line.Invoice, i], [l, Line.Label, n], [l, Line.Amount, a]],
  Give: {Invoice: i, Products: cepheus.Values(n), Lines: cepheus.Count(), Amount: cepheus.Sum(a)},
  Sort: [i],
}
for r in result.Unwrap(cepheus.Find(4, products, db))
  io.Print(r.Invoice, r.Products, text.Join(", ", r.Products), r.Lines, r.Amount)
end
```

```text
65616 ["ink", "paper"] ink, paper 2 100.0
65617 ["ink", "paper", "toner"] ink, paper, toner 3 250.0
65619 ["paper"] paper 1 40.0
```

Each invoice is one row: `Values` gives its products as a list, sorted, each once (`Sort`'s order: texts by their
bytes), and `text.Join` makes the text of a printed invoice.

**Why it holds.** Means and spreads are floats computed from exact sums (the sum of the delays and of their squares,
kept as integers), so they are the same whatever the order of the rows and the number of cores that read them, and a
watch's mean is exactly Find's. Each group keeps its different values with their counts and selects the k-th (Hoare's
selection, about linear), so a group of a million payments with a hundred different delays holds a hundred entries.
The delay is a fact the program writes, until a question has arithmetic.

## 13. A monthly balance with a running total, the change from last month and a 3-month moving average

**The problem.** The finance team follows what is billed each month of 2028: the month's total, the total since
January, the change from the month before, and the mean of the last three months, which smooths a month that is high
or low by chance. And each client's statement lists its invoices one page at a time, with the balance after each
invoice: on page 2 the balance must go on from page 1, not start again at zero.

**The Cepheus solution.** Three **windows**, fields of `Give` whose value comes from the rows around the row, in
`Sort`'s order ([Windows](cesia.md#windows-running-rank-prev-each)): `cepheus.Running(f)`, the aggregate f over the rows
from the first one to this one (a running total, SQL's `sum(...) OVER (ORDER BY ...)`), and over the last n rows with
`last = n` (a moving average, `ROWS BETWEEN n - 1 PRECEDING AND CURRENT ROW`); `cepheus.Prev(x)`, the field x of the
row before (SQL's `lag`). In a report a row is a month: the running total of the months' totals is
`Running(Sum(Sum(t)))`, the sum of the field `Sum(t)`, as SQL writes `sum(sum(total)) OVER (...)`. Eleven invoices of
January to June 2028:

```cesia norun
half = [[ada, 700, 1830675600], [bo, 500, 1831971600], [cy, 300, 1833181200], [ada, 500, 1834390800],
        [bo, 900, 1835600400], [ada, 600, 1836723600], [cy, 400, 1838793600], [bo, 500, 1840003200],
        [ada, 1100, 1841731200], [bo, 1000, 1843459200], [cy, 500, 1845014400]]
for x in half
  result.Unwrap(cepheus.Insert(Invoice, {Client: x[1], Total: x[2], Status: "unpaid", Date: x[3]}, db))
end
month(d) = cepheus.Trunc(d, "month")
balance = (i, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Invoice.Total, t]],
  Give: {Month: month(d), Billed: cepheus.Sum(t), SoFar: cepheus.Running(cepheus.Sum(cepheus.Sum(t))),
         Before: cepheus.Prev(cepheus.Sum(t)), Mean3: cepheus.Running(cepheus.Avg(cepheus.Sum(t)), last = 3)},
  Sort: [month(d)],
}
defn fromLast(r)
  (** The change from the month before: none for the first month. *)
  if r.Before == missing
    return missing
  end
  r.Billed - r.Before
end
for r in result.Unwrap(cepheus.Find(3, balance, db))
  io.Print(date.FormatDate(date.FromUnix(r.Month)), r.Billed, r.SoFar, r.Before, fromLast(r), r.Mean3)
end
```

```text
2028-01-01 1200.0 1200.0 missing missing 1200.0
2028-02-01 800.0 2000.0 1200.0 -400.0 1000.0
2028-03-01 1500.0 3500.0 800.0 700.0 1166.67
2028-04-01 900.0 4400.0 1500.0 -600.0 1066.67
2028-05-01 1100.0 5500.0 900.0 200.0 1166.67
2028-06-01 1500.0 7000.0 1100.0 400.0 1166.67
```

![Six months in Sort's order, each with its total. The running total of a month is the sum from January to it: 1,200, 2,000, 3,500... For April, the frame of last = 3 covers February, March and April, whose mean is 1,066.67, and Prev gives March's 1,500.](images/windows-running.svg)

Step by step: `Sort` puts the months in order, and each window reads them in that order. `SoFar` is the sum of
`Billed` from January to the month; `Before` is the month before's `Billed`, missing for January, which has none (as
SQL's `lag` gives `NULL`); the change is computed in the program from the two. `Mean3` is the mean of the month and the
two before it: January's is its own total and February's the mean of two months, as SQL's frame holds the rows it can.
The mean of money is money, rounded half away from zero to the cent, from the exact sum.

**The statement, a page at a time.** Ada's invoices of 2028 with the balance after each, two a page:

```cesia norun
statement = (after) -> ((i, d, t) -> {
  Where: [[i, Invoice.Client, ada], [i, Invoice.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Invoice.Total, t]],
  Give: {Invoice: i, Date: d, Total: t, Balance: cepheus.Running(cepheus.Sum(t))},
  Sort: [d],
  Limit: 2,
  After: after,
})
one = result.Unwrap(cepheus.Find(3, statement(missing), db))
two = result.Unwrap(cepheus.Find(3, statement(one[2]), db))
for r in list.Concat(one, two)
  io.Print(date.FormatDate(date.FromUnix(r.Date)), r.Total, r.Balance)
end
```

```text
2028-01-05 700.0 700.0
2028-02-17 500.0 1200.0
2028-03-15 600.0 1800.0
2028-05-12 1100.0 2900.0
```

The second page starts after the first page's last row and its balance goes on from 1,200: a window is computed over
every row before the page, then `After` and `Limit` cut the page. Cepheus does not sort those rows to do it: one pass
over them gives their sum, and the page itself is read from the index of the dates, as a page without windows is
([how it is answered](cesia.md#windows-running-rank-prev-each)).

**Why it holds.** A mean of money is money, to the cent, from the exact sum, the same whatever the order of the
rows. `Running` counts the rows one by one, and since `Sort` breaks ties by every other field, its order and its totals
are the same at each run. And with `After` the window always reads the rows before the page, so a page's balance goes
on from the page before.

## 14. The 3 latest invoices of each client, the last one of each, a leaderboard of clients by revenue

**The problem.** The account managers' screen shows, for each client, the three latest invoices of the year; the
collections desk wants only the last invoice of each client; and the sales director ranks the clients by revenue,
two clients of the same revenue sharing a place.

**The Cepheus solution.** `Each`, a list of fields of `Give` that cut the rows into groups: `Limit` is then each
group's, the first k rows of each in `Sort`'s order (SQL's `LATERAL (... LIMIT 3)`, or `row_number() OVER (PARTITION
BY ...)` kept at 3 or below); `Limit: 1` is the first row of each group, SQL's `DISTINCT ON`. And `cepheus.Rank()`,
the place of the row in `Sort`'s order, rows equal in `Sort`'s keys sharing it (SQL's `rank()`), `Rank(dense = true)`
with no place skipped (`dense_rank()`), `Running(Count())` the row's number (`row_number()`).

```cesia norun
latest = (i, c, n, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t]],
  Give: {Client: n, Date: d, Total: t},
  Sort: [n, cepheus.Desc(d)],
  Limit: 3,
  Each: [n],
}
for r in result.Unwrap(cepheus.Find(5, latest, db))
  io.Print(r.Client, date.FormatDate(date.FromUnix(r.Date)), r.Total)
end
last = (i, c, n, d, t) -> {Where: latest(i, c, n, d, t).Where, Give: latest(i, c, n, d, t).Give, Sort: [cepheus.Desc(d)], Limit: 1, Each: [n]}
io.Print([{Client: r.Client, Date: date.FormatDate(date.FromUnix(r.Date))} for r in result.Unwrap(cepheus.Find(5, last, db))])
```

```text
Ada Martin 2028-05-12 1100.0
Ada Martin 2028-03-15 600.0
Ada Martin 2028-02-17 500.0
Bo Lind 2028-06-01 1000.0
Bo Lind 2028-04-22 500.0
Bo Lind 2028-03-02 900.0
Cy Moreau 2028-06-19 500.0
Cy Moreau 2028-04-08 400.0
Cy Moreau 2028-02-03 300.0
[{Client: "Cy Moreau", Date: "2028-06-19"}, {Client: "Bo Lind", Date: "2028-06-01"}, {Client: "Ada Martin", Date: "2028-05-12"}]
```

![The invoices of 2028 sorted by client, then by date from the latest: with Each by client and Limit 3, the first three rows of each client are kept and the others left out; with Limit 1, the first of each.](images/windows-each.svg)

The rows still come in `Sort`'s order: sorted by the client first, each client's rows are together; the last invoices,
sorted by date alone, come from the latest, whoever the client. The leaderboard is a report with its places:

```cesia norun
board = (i, c, n, t, d) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t]],
  Give: {Client: n, Revenue: cepheus.Sum(t), Place: cepheus.Rank(), Dense: cepheus.Rank(dense = true), Row: cepheus.Running(cepheus.Count())},
  Sort: [cepheus.Desc(cepheus.Sum(t))],
}
for r in result.Unwrap(cepheus.Find(5, board, db))
  io.Print(r.Place, r.Dense, r.Row, r.Client, r.Revenue)
end
```

```text
1 1 1 Ada Martin 2900.0
1 1 2 Bo Lind 2900.0
3 2 3 Cy Moreau 1200.0
```

![Three clients sorted by revenue, the largest first: Ada and Bo both 2,900, Cy 1,200. Rank gives 1, 1, 3; Rank(dense = true) 1, 1, 2; Running(Count()), the row's number, 1, 2, 3.](images/windows-rank.svg)

**Why it holds.** `Each` keeps `Sort`'s order, here the latest first. `Rank` and `Running(Count())` follow `Sort`,
then every other field of the row, so Ada comes before Bo, of the same revenue, at each run. `Each` needs no table of
clients to start from and no index: it keeps each client's 3 latest in their order while it reads the invoices once, an
invoice past a client's third latest set aside after one comparison, before it is made a row.

## 15. The latest invoices of each client, read off an index of two fields

**The problem.** Tutorial 14's screen of the account managers, at the size of a real company: tens of thousands of
clients, hundreds of thousands of invoices. `Each` keeps each client's 3 latest while it reads every invoice once, and
a client's own page, its invoices the latest first, reads every invoice of the client to give the first two. Both
should read what they show and little more.

**The Cepheus solution.** `within`, an **index of two fields**: `cepheus.Date(within = "Client")` keeps, for each
client, its invoices in the order of their date, as one list a client. The kind is declared again with it, the same
fields (`Connect` adds what the database lacks: here, the index), and the questions do not change: `Each` by the
client sorted by the date reads, for each client, its first 3 invoices off the index (and those tied with the third),
then asks the question on them alone; a page of one client sorted by the date reads its page from the cursor on.

```cesia norun
Dated = cepheus.Kind("invoice", {
  Client: cepheus.Link(to = "client"), Number: cepheus.Int(unique = true), Total: cepheus.Money(2), Status: cepheus.Text(),
  Date: cepheus.Date(within = "Client"), Due: cepheus.Date(), PaidAt: cepheus.Date(),
})
indexed = connect([Client, Dated])
latest = (i, c, n, d, t) -> {
  Where: [[i, Dated.Client, c], [i, Dated.Date, d], cepheus.Between(d, 1830297600, 1861919999), [c, Client.Name, n], [i, Dated.Total, t]],
  Give: {Client: c, Name: n, Date: d, Total: t},
  Sort: [cepheus.Desc(d)],
  Limit: 3,
  Each: [c],
}
for r in result.Unwrap(cepheus.Find(5, latest, indexed))
  io.Print(r.Name, date.FormatDate(date.FromUnix(r.Date)), r.Total)
end
mine = (i, d, t) -> {
  Where: [[i, Dated.Client, ada], [i, Dated.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Dated.Total, t]],
  Give: {Date: d, Total: t},
  Sort: [cepheus.Desc(d)],
  Limit: 2,
}
first = result.Unwrap(cepheus.Find(3, mine, indexed))
more = (i, d, t) -> {Where: mine(i, d, t).Where, Give: mine(i, d, t).Give, Sort: mine(i, d, t).Sort, Limit: 2, After: first[2]}
second = result.Unwrap(cepheus.Find(3, more, indexed))
io.Print([date.FormatDate(date.FromUnix(r.Date)) for r in first], [date.FormatDate(date.FromUnix(r.Date)) for r in second])
```

```text
Cy Moreau 2028-06-19 500.0
Bo Lind 2028-06-01 1000.0
Ada Martin 2028-05-12 1100.0
Bo Lind 2028-04-22 500.0
Cy Moreau 2028-04-08 400.0
Ada Martin 2028-03-15 600.0
Bo Lind 2028-03-02 900.0
Ada Martin 2028-02-17 500.0
Cy Moreau 2028-02-03 300.0
["2028-05-12", "2028-03-15"] ["2028-02-17", "2028-01-05"]
```

The same rows as tutorial 14's, in `Sort`'s order (the latest first, whoever the client): the index changes what is
read, never the answer. It is kept in each run of the database and in its recent changes, as every index of Cepheus:

![The invoices of 2028 in the order of their ids, each with its client and its date; beside them, the index of invoice/Date within invoice/Client as a run holds it: one group a client (Ada Martin, Bo Lind, Cy Moreau), its first row and its rows (date, invoice) sorted by the date. Each, Limit: 3, the latest first, reads the last 3 rows of each group, 9 rows in all; a page of Ada's from a cursor reads its rows from the cursor's date down.](images/pair-layout.svg)

A question reads the index once every run holds it: a run written before the declaration holds none until the next
merge rewrites it (the server merges as the writes come, and `cepheus snapshot` rewrites them all), and until then the
question is answered without it, with the same rows. Each write of an invoice's client or date keeps the index of the
recent changes, 0.5 to 0.9 µs a fact (a new invoice 5.5 to 6.5 µs, a date changed 2.9 to 4.6 µs); a write of its
other fields pays nothing.

**Why it holds.** The index is a key of two fields, kept sorted (Graefe 2011). The question is tutorial 14's, and
its page's `After` is the last row. A field is ordered within one other field at most, so a second order of the dates
(within the zone, say) reads every invoice, as tutorial 14 does.

## 16. Search the invoices' notes and the clients' names, ranked, with highlights and facets

**The problem.** The account managers type a few words, as in a search engine: "late payment", the start of a
client's name ("mor" for Moreau), a word misspelt ("delivry"). They want the invoices whose notes say so, the best
first, the words shown in bold, and how many there are of each status. `Prefix` finds a text by its first bytes,
exactly as written: "Payment" is not "payment", and a word in the middle of a note is not found.

**The Cepheus solution.** A text field declared **searchable** in a language: `cepheus.Text(search = "en")`. Each
value is cut into words (Unicode's word boundaries), each word folded (lower case, accents removed) and reduced to its
**stem** by the language's stemmer ("delayed" and "delays" both give "delay"), and the database keeps, for each stem,
the things whose values hold it and where: an **inverted index**, in every run and in the recent changes, as each of
Cepheus's indexes. `Match(i, fields, query, score)` in `Where` binds `i` to each thing whose fields match the query
and `score` to its rank, BM25 (a word weighs more when it is rare in the field and frequent in the thing, less in a
long text); the rest of the question joins `i` as any pattern does, so `Sort: [cepheus.Desc(score)]` and `Limit` give
the best page, and a `Count` by status gives the **facets**, the counts beside a search's results. `Snippet` cuts
the text around the matched words and says where they are, for the screen to show them in bold.

```cesia norun
Noted = cepheus.Kind("invoice", {
  Client: cepheus.Link(to = "client"), Number: cepheus.Int(unique = true), Total: cepheus.Money(2), Status: cepheus.Text(),
  Date: cepheus.Date(within = "Client"), Due: cepheus.Date(), PaidAt: cepheus.Date(), Notes: cepheus.Text(search = "en"),
})
Named = cepheus.Kind("client", {Name: cepheus.Text(search = "simple"), City: cepheus.Text(), Phone: cepheus.Text(many = true), Closed: cepheus.Bool()})
found = connect([Named, Noted])
noted = [
  [ada, 9001, "paid", "Paid late: the bank transfer arrived two weeks after the due date."],
  [bo, 9002, "disputed", "Delivery delayed by the carrier; the client asks for a discount on the next order."],
  [cy, 9003, "unpaid", "Late payment again. Third reminder sent, and a late fee of 40 euros added to the next invoice."],
  [ada, 9004, "paid", "Paid on time by bank transfer."],
  [bo, 9005, "disputed", "The client disputes the delivery date: the parcel was left with a neighbour."],
  [cy, 9006, "unpaid", "Payment promised for next week, after a late validation by the bank."],
]
for n in noted
  result.Unwrap(cepheus.Insert(Noted, {Client: n[1], Number: n[2], Total: 100, Status: n[3], Date: 1846454400, Notes: n[4]}, found))
end
defn bold(t, marks)
  (** The text with its marked bytes between ** and **. *)
  parts = []
  at = 0
  for m in marks
    parts = list.Concat(parts, [text.ByteSlice(at + 1, m[1], t), "**", text.ByteSlice(m[1] + 1, m[2], t), "**"])
    at = m[2]
  end
  text.Join("", list.Concat(parts, [text.ByteSlice(at + 1, text.ByteLength(t), t)]))
end
defn search(query)
  (** The invoices whose notes match the query, the best first, with their client and their notes in bold. *)
  rows = result.Unwrap(cepheus.Find(5, (i, c, n, o, s) -> {
    Where: [cepheus.Match(i, Noted.Notes, query, s), [i, Noted.Client, c], [c, Named.Name, n], [i, Noted.Notes, o]],
    Give: {Name: n, Notes: o, Score: s},
    Sort: [cepheus.Desc(s)],
    Limit: 3,
  }, found))
  for r in rows
    sn = result.Unwrap(cepheus.Snippet(r.Notes, query, "en"))
    io.Print(r.Name, math.Round(r.Score * 1000) / 1000, bold(sn.Text, sn.Marks))
  end
end
search("late payment")
search("delivry~")
search("\"bank transfer\" -late")
```

```text
Cy Moreau 1.801 **Payment** promised for next week, after a **late** validation by the bank.
Cy Moreau 1.675 **Late** **payment** again. Third reminder sent, and a **late** fee of 40 euros added to the next invoice.
Bo Lind 0.942 The client disputes the **delivery** date: the parcel was left with a neighbour.
Bo Lind 0.893 **Delivery** delayed by the carrier; the client asks for a discount on the next order.
Ada Martin 2.154 Paid on time by **bank** **transfer**.
```

"late payment" finds the two notes that hold both words, whatever their case ("Payment" is "payment"). The one that
says "late" twice comes second: a word's second time in a text counts less than its first (BM25 saturates), and its
note is longer, which weighs each of its words less. "delivry~" is a word within one or two edits (a letter added,
removed or changed) of a word of the index: "delivery". A phrase in quotes needs its words side by side and in order,
and `-late` leaves out the notes that hold "late": Ada's first note, paid late, is not there.

A client's name is searchable in `simple`, no stemmer (a name is not a word of English): typed `mor*`, its prefix finds
the words of the index that start with it. The facets are a `Count` by the status over the same `Match`:

```cesia norun
typed = result.Unwrap(cepheus.Find(2, (c, n) -> {Where: [cepheus.Match(c, Named.Name, "mor*"), [c, Named.Name, n]], Give: {Name: n}}, found))
io.Print([r.Name for r in typed])
facets = result.Unwrap(cepheus.Find(3, (i, st, s) -> {
  Where: [cepheus.Match(i, Noted.Notes, "late OR delayed", s), [i, Noted.Status, st]],
  Give: {Status: st, Invoices: cepheus.Count()},
  Sort: [st],
}, found))
for r in facets
  io.Print(r.Status, r.Invoices)
end
```

```text
["Cy Moreau"]
disputed 1
paid 1
unpaid 2
```

**Why it holds.** An inverted index of stems is kept with the rows. Cepheus ranks by BM25, which weighs how rare a
word is in the kind and how long the text is; it finds a misspelt word and a word's prefix from the index; a search's
counts and scores are those of the question's view, exact at every group. It has French, English and `simple`, and no
synonyms; it searches the fields a `Match` names, each with its weight, and nothing computed.

## Each tutorial in one line

| Problem | Cepheus | Why it holds |
|---|---|---|
| [invoice numbers with no gap](#1-invoice-numbers-with-no-gap) | `Incr` into the number, in the invoice's group | no gap and no lock: groups share the fsync |
| [a job taken once](#2-a-job-queue-where-each-job-is-taken-once) | `Expect` the job queued | nothing locked during the work; a sweep for stopped workers |
| [test data that leaves nothing](#3-test-data-that-leaves-nothing) | `Fork` | nothing left behind; no lock |
| [pages that never skip a row](#4-pages-that-never-skip-a-row) | `Sort`, `Limit`, `After` | the page after its last row, ties broken by the row |
| [clients with no invoice this year](#5-clients-with-no-invoice-this-year) | `Not` | one meaning (no `NULL`), live with `Watch` |
| [Lyon or Paris, unpaid or disputed](#6-invoices-of-lyon-or-paris-unpaid-or-disputed) | `In`, `Or` | each alternative from its own index, no copies to remove |
| [a stock never below zero](#7-a-stock-that-never-goes-below-zero) | `Incr` and a `Never` rule | a constraint over any facts |
| [paid late, loans in a range](#8-invoices-paid-late-loans-between-25-and-3-) | `Less`, `Between` on a float | totalOrder on floats |
| [clients with their phone](#9-clients-with-their-phone-if-they-have-one) | `Optional` | missing last in both directions, live with `Watch` |
| [a client with invoices kept](#10-a-client-with-invoices-cannot-be-deleted-an-invoices-lines-go-with-it) | `Link(to, onDelete)`, `Delete` | links always indexed both ways; a cascade needs the token's rights, and is bounded |
| [a monthly report in Paris time](#11-a-monthly-report-of-sales-by-client-in-the-companys-time-zone) | `Trunc(d, "month", zone =)`, `Sum`, `Avg`, `Count(c)` | months in the company's zone; a mean of money is money; live by difference |
| [the median of delays, the list of products](#12-the-median-and-spread-of-payment-delays-the-list-of-products-of-each-invoice) | `Median`, `Quantile`, `Stddev`, `Values` | exact sums: the same bits in any order; a bag of values a group |
| [a running total, a moving mean, a paged statement](#13-a-monthly-balance-with-a-running-total-the-change-from-last-month-and-a-3-month-moving-average) | `Running(Sum(...))`, `Running(Avg(...), last = 3)`, `Prev` | rows counted one by one in a total order; a page's balance goes on from the page before |
| [the 3 latest of each client, a leaderboard](#14-the-3-latest-invoices-of-each-client-the-last-one-of-each-a-leaderboard-of-clients-by-revenue) | `Each` with `Limit`, `Rank`, `Running(Count())` | no index or outer table needed; ties ordered the same at each run |
| [the latest of each client, off an index](#15-the-latest-invoices-of-each-client-read-off-an-index-of-two-fields) | `Date(within = "Client")`, the same `Each` and pages | the same question, k rows a client read; the index kept in every run, read once every run has it |
| [search the notes, ranked](#16-search-the-invoices-notes-and-the-clients-names-ranked-with-highlights-and-facets) | `Text(search = "en")`, `Match`, `Snippet`, a `Count` by status | BM25; a prefix and a misspelt word found in the index; counts exact at every group |
