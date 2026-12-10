# Tests

Comment tester une application avec des forks : une base de données pour chaque test, faite en un instant, et rien
qui reste sur le disque.

## Tester votre application avec des forks

Un fork est une base de données temporaire : les mêmes lectures, les mêmes écritures, les mêmes vérifications qu'une
vraie, et rien sur le disque.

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

Dans un fichier de test de `cesia test` (`shop.test.ce` à côté de `shop.ce`), la fixture est une fonction, et chaque
test fait un fork de ce qu'elle donne :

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

Les forks ne coûtent rien à créer : faites-en un par test. Un fork d'un fork marche ; une fixture (l'état de départ
commun des tests) peut donc être préparée une fois et forkée par chaque test. Une question « et si ? » est la même
chose : un fork, on écrit l'hypothèse, on pose la question, on jette le fork.
