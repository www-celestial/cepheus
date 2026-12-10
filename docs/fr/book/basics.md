# Les bases

Les choses les plus simples d'abord, une à une, en Cesia : un kind et ses champs, `Insert`, `Get`, `Update`, `Delete`,
`Find` avec un `Where`, un lien entre deux kinds, `Write` pour plusieurs à la fois, et la seule ligne qui change pour un
serveur. Les exemples tournent sur un **fork**, une base de données dans la mémoire du programme qui n'écrit rien sur
le disque : ils n'ont pas besoin de serveur. Mettez les blocs l'un après l'autre dans un fichier `basics.ce`, et
lancez-le :

```sh
cesia run --allow native=cepheus basics.ce
```

Ce qui suit chaque bloc est ce qu'il a affiché. `native=cepheus` permet au programme de lancer le moteur du package, la
partie de Cepheus compilée en code machine ([le démarrage rapide](quickstart.md) l'installe).

## Un kind et ses champs

Un **kind** est une sorte de chose, avec ses champs, chacun d'un type : ici un client, avec un nom et une ville. Une
**chose** est un nombre, son id. `cepheus.Fork(cepheus.Empty, kinds)` fait une base vide en mémoire où ces kinds sont
déclarés :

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

Pas encore de client 1. Chaque appel donne un `Ok` ou un `Err`, et `result.Unwrap` prend la valeur d'un `Ok` (un `Err`
arrête le programme avec son message). Les autres types sont `Int`, `Float`, `Bool`, `Date`, `Money` et `Link`
([les kinds](cesia.md#les-kinds-et-les-valeurs-quils-tiennent)).

## Insert

`cepheus.Insert` écrit une nouvelle chose avec ses champs et donne son id :

```cesia norun
ada = result.Unwrap(cepheus.Insert(Client, {Name: "Ada Martin", City: "Lyon"}, db))
bo = result.Unwrap(cepheus.Insert(Client, {Name: "Bo Lind", City: "Paris"}, db))
io.Print(ada, bo)
```

```text
65536 65537
```

## Get

`cepheus.Get` lit les champs d'une chose :

```cesia norun
io.Print(cepheus.Get(Client, ada, db))
```

```text
Ok({Name: "Ada Martin", City: "Lyon"})
```

## Update

`cepheus.Update` donne de nouvelles valeurs à certains champs ; les autres restent :

```cesia norun
result.Unwrap(cepheus.Update(Client, bo, {City: "Lyon"}, db))
io.Print(cepheus.Get(Client, bo, db))
```

```text
Ok({Name: "Bo Lind", City: "Lyon"})
```

## Delete

`cepheus.Delete` enlève une chose ; la lire donne ensuite `missing` :

```cesia norun
cy = result.Unwrap(cepheus.Insert(Client, {Name: "Cy Moreau", City: "Nice"}, db))
result.Unwrap(cepheus.Delete(Client, cy, db))
io.Print(cepheus.Get(Client, cy, db))
```

```text
Ok(missing)
```

## Find avec un Where

Une question est une fonction : ses paramètres sont les inconnues, et elle donne `{Where, Give}`. `Where` liste les
faits qui doivent être vrais, chacun `[chose, champ, valeur]` ; `Give` dit quoi donner pour chaque réponse.
`cepheus.Find(n, question, db)` donne les réponses, `n` étant le nombre de paramètres de la fonction. Les clients de
Lyon, par nom :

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

## Un lien entre deux kinds

Un champ `cepheus.Link(to = "client")` tient l'id d'un client : une facture appartient à son client. Le nouveau kind est
déclaré comme le premier, dans un fork de la base telle qu'elle est, qui garde ses clients :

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

La troisième facture est refusée : 12345 n'est pas un client. Une question suit le lien comme elle suit n'importe quel
champ, ici de chaque facture au nom de son client :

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

`cepheus.Count()` compte les réponses qui ont en commun les autres champs de `Give`.

## Write pour plusieurs à la fois

`cepheus.Write` écrit un **groupe**, plusieurs faits à la fois, tout ou rien. `cepheus.Add(chose, champ, valeur)` ajoute
un fait, et `cepheus.New(k)` est la k-ième nouvelle chose du groupe : ici un client et sa facture, qui pointe vers lui.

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

`Things` tient les ids des nouvelles choses, dans leur ordre. Un groupe dont un des faits est faux n'écrit rien.

## Sur un serveur

Une base qui reste est tenue par un serveur, `cepheus serve` ([le démarrage rapide](quickstart.md) en lance un). Le
programme est le même ; seule change la ligne qui fait `db`, `cepheus.Connect` avec l'adresse de la base et un token à
la place de `cepheus.Fork` :

```cesia norun
use std/sys

db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Client, Invoice], token = sys.Env("CEPHEUS_TOKEN")))
ana = result.Unwrap(cepheus.Insert(Client, {Name: "Ana Roux", City: "Lille"}, db))
io.Print(cepheus.Get(Client, ana, db))
```

```text
Ok({Name: "Ana Roux", City: "Lille"})
```

L'adresse et le token viennent de l'environnement, comme `cepheus://localhost:7400/shop` et le secret qu'a donné
`cepheus token add` ; les lire demande la permission `env` :

```sh
CEPHEUS_URL=cepheus://localhost:7400/shop CEPHEUS_TOKEN=... cesia run --allow native=cepheus,env basics.ce
```

[Cepheus depuis Cesia](cesia.md) dit le reste de chaque appel, et [les tests](testing.md) comment un test forke une
base à lui.
