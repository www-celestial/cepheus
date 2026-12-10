# Testing

How to test an application with forks: a database for each test, made in no time, and nothing left on disk.

## Testing your application with forks

A fork is a temporary database: the same reads, the same writes, the same checks as a real one, and nothing on disk.

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result

Client = cepheus.Kind("client", {Name: cepheus.Text()})
(* a fixture made once: a schema and one client *)
fixture = result.Unwrap(cepheus.Fork(cepheus.Empty, [Client]))
ada = result.Unwrap(cepheus.Insert(Client, {Name: "Ada"}, fixture))
(* each test forks the fixture: its writes stay in its fork *)
t1 = result.Unwrap(cepheus.Fork(fixture))
t2 = result.Unwrap(cepheus.Fork(fixture))
result.Unwrap(cepheus.Update(Client, ada, {Name: "Ada Durand"}, t1))
io.Print("test 1 sees", result.Unwrap(cepheus.Get(Client, ada, t1)).Name, "and test 2 sees", result.Unwrap(cepheus.Get(Client, ada, t2)).Name)
```

```text
test 1 sees Ada Durand and test 2 sees Ada
```

In a test file of `cesia test` (`shop.test.ce` beside `shop.ce`), the fixture is a function, and each test forks what
it gives:

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/result

Client = cepheus.Kind("client", {Name: cepheus.Text(unique = true)})

defn fixture()
  (** A database of one client, Ada. *)
  t = cepheus.Fork(cepheus.Empty, [Client])?
  cepheus.Insert(Client, {Name: "Ada"}, t)?
  result.Ok(t)
end

defn isRenamed()
  t = cepheus.Fork(fixture()?)?
  ada = cepheus.Find(1, (c) -> {Where: [[c, Client.Name, "Ada"]], Give: {C: c}}, t)?[1].C
  cepheus.Update(Client, ada, {Name: "Ada Durand"}, t)?
  cepheus.Get(Client, ada, t)?.Name == "Ada Durand"
end

defn isANameTakenOnce()
  t = cepheus.Fork(fixture()?)?
  cepheus.Insert(Client, {Name: "Ada"}, t).Error.Code == "unique"
end
```

```text
cesia test --allow native=cepheus
```

Forks are free to make, so make one per test. A fork of a fork works, so a fixture can be prepared once and forked by
each test. A what-if question is the same thing: fork, write the hypothesis, ask, drop the fork.
