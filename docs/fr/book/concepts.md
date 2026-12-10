# Concepts

Ce que Cepheus stocke, comment un programme l'écrit et le lit, et ce qu'un lecteur peut voir et ne peut pas voir. Les
exemples sont des programmes Cesia, écrits avec le package de [Cepheus depuis Cesia](cesia.md), chacun sur un **fork**
(une base dans la mémoire du programme, [plus bas](#les-forks)) : ils n'ont pas besoin de serveur. Chacun tourne avec
les blocs d'avant lui comme un seul programme, et `test/cesia.sh` vérifie qu'il affiche ce qui est montré en dessous.
Comment le moteur s'y prend (le journal, la recovery, c'est-à-dire la remise en état à l'ouverture,
le merge des fichiers triés, le cache) est dans [architecture](architecture.md) ; les promesses exactes sont dans
[garanties](guarantees.md) ; chaque terme est aussi dans le [glossaire](glossary.md).

## Les faits : le modèle entity–attribute–value

Tout ce que Cepheus stocke est un **fait**, un triplet `(thing, property, value)` (chose, propriété, valeur) : « la
facture 65537 a le total 1 200,00 ». C'est le **modèle entity–attribute–value** (EAV, entité–attribut–valeur) : au lieu
de tables aux colonnes fixes, une base de données est un ensemble de petits énoncés, qui nomment chacun une chose, une
de ses propriétés et une valeur. Le même modèle est le **triplet** de RDF (sujet, prédicat, objet) et le **datom** de
Datomic (entité, attribut, valeur, transaction, ajouté) ; dans Cepheus, la transaction et l'indicateur « ajouté ou
retiré » d'un datom vivent dans les groupes du journal (plus bas), et une vue contient les faits qui sont vrais à son
groupe.

- Une **chose** (l'entité ; *thing* dans le code) est un numéro et rien d'autre : elle n'a ni table ni colonnes,
  seulement les faits qui la concernent. La base donne les numéros de chose de façon dense, à partir de 65 536, dans
  l'ordre où les choses sont créées. Des numéros denses font de « chaque fait d'une chose » un accès à un tableau, pas
  une recherche ([architecture](architecture.md#les-index--les-runs-et-le-delta)).
- Une **propriété** (l'attribut) est elle-même une chose, numérotée de 16 à 65 535, avec un nom comme `client/city`, un
  type et deux indicateurs (plus bas). Les numéros 1 à 5 sont les propriétés système, qui décrivent les propriétés et
  les règles, et le 6, `cepheus/same`, tient les classes de choses que les règles ont rendues identiques
  ([règles](rules.md#légalité--des-classes-de-choses-égales)).
- Une **valeur** est atomique et typée : `Int` (un entier signé de 63 bits), `Float`, `Bool`, `Text` (des octets ; de
  l'UTF-8 par convention, Cepheus ne regarde pas dedans), `Date` (des millisecondes depuis le 1970-01-01 UTC), `Money`
  (un décimal exact gardé comme un entier d'unités mineures, les centimes par exemple, le nombre de chiffres décimaux
  étant celui de la propriété, de 0 à 18) et `Link` (une autre chose : une référence). Il n'y a ni liste ni structure
  dans une valeur : une liste, ce sont plusieurs faits d'une propriété à plusieurs valeurs ; une structure, c'est une
  chose avec ses propres faits.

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

Un groupe a écrit trois faits : `(65536, client/Name, "Ada Martin")`, `(65537, invoice/Client, 65536)` et
`(65537, invoice/Total, 1200.00)`. La facture pointe vers Ada par son numéro ; son total est gardé comme 120000 unités
mineures à deux chiffres, soit 1 200,00, que Cesia relit comme un Float. Un champ sans fait vaut `missing` : aucun NULL
n'est stocké. Les groupes 1 et 2 du fork ont déclaré les propriétés du système, puis celles des kinds (`client/Name` est
la propriété 16, une chose elle aussi : son nom, son type et ses deux drapeaux sont des faits sur elle).

## Les propriétés et le schéma

Une propriété est décrite par quatre faits sur sa chose : `cepheus/name` (1, un texte, unique), `cepheus/type` (2, le
code du type), `cepheus/many` (3) et `cepheus/unique` (4). Le **schéma** (la liste des propriétés et de leurs types)
est donc une donnée comme une autre : déclarer une propriété, c'est écrire ces quatre faits ; un changement de schéma
est un groupe gardé dans le journal comme toute écriture ; et le schéma se lit et s'interroge comme le reste.
`cepheus.Connect` (et `cepheus.Fork`) déclare en un seul groupe les propriétés des kinds qu'on lui donne qui n'existent
pas encore ([les kinds](cesia.md#les-kinds-et-les-valeurs-quils-tiennent)).

- **à une valeur** (le défaut ; la **cardinalité** est un) : ajouter une valeur retire l'ancienne dans le même groupe ;
- **à plusieurs valeurs** (`many = true`, comme `cepheus.Link(many = true)`) : la propriété contient un ensemble de
  valeurs, une liste en Cesia ;
- **unique** (`unique = true`) : deux choses n'ont jamais la même valeur, ce qui est vérifié sur l'état après chaque
  groupe.

Le writer (le seul thread qui applique les écritures d'une base, un groupe à la fois) impose ces règles aux choses qui
sont des propriétés : une propriété a besoin d'un nom et d'un type ; son type et sa cardinalité ne changent jamais
(déclarez plutôt une autre propriété) ; elle ne peut devenir unique que si aucune valeur n'est partagée par deux
choses ; elle ne peut être supprimée (son nom et son type retirés) qu'une fois que plus rien n'a de valeur pour elle.
Pour renommer une propriété, lui donner un autre type, ou l'abandonner pendant que la base sert, voir
[changer ses données](changes.md) : un changement de type remplit une nouvelle propriété, puis lui donne le nom.

## Les groupes : une écriture est une transaction

Une **transaction** est une unité de travail qu'une base de données applique tout entière ou pas du tout. Dans Cepheus,
une écriture est un **groupe** : une liste d'opérations appliquées **atomiquement** (tout ou rien), avec qui l'a écrite
(`by`, un nombre que l'application choisit, 0 par défaut) et pourquoi (`why`, un texte, vide par défaut) :
`cepheus.Write(ops, db, by = 0, why = "")`, et `Insert`, `Update` et `Delete`, chacun un groupe. Le writer
donne à chaque groupe le numéro suivant (1, 2, 3, ... sans trou) et l'heure de l'horloge de la base, et le résout en
**changements** : des ajouts et des retraits de faits exacts. Le **journal**, un fichier auquel la base ne fait jamais
qu'ajouter, garde ces changements ; rejouer le journal les applique de nouveau et ne recalcule jamais rien.

- `cepheus.Add(thing, property, value)` : sur une propriété à une valeur, retire aussi la valeur qu'avait la chose ;
- `cepheus.Retract(thing, property, value)` ;
- `cepheus.Expect(thing, property, value)` : le groupe échoue avec le Code `"conflict"` sauf si le fait est vrai avant
  le groupe ; `cepheus.Expect(thing, property)` : sauf si la chose n'a aucune valeur pour la propriété. Chaque `Expect`
  d'un groupe est vérifié sur l'état juste avant le groupe, où qu'il se trouve dans la liste.
- `cepheus.Incr(thing, property, by = 1, into = missing)` : un compteur que le groupe incrémente. La valeur de la chose
  pour une propriété `Int` à une valeur (aucune valeur compte pour 0) grandit de `by`, lue par le writer à ce point du
  groupe, et `into = [thing2, property2]` ajoute aussi la nouvelle valeur à cet endroit ; il se résout dans les changements que ferait un `Add` de
  la nouvelle valeur. Des groupes qui incrémentent un même compteur au même moment ne sont jamais en conflit : chacun
  lit ce qu'a laissé le groupe d'avant lui.

`cepheus.New(k)` à la place d'une chose ou comme valeur d'un lien est une **nouvelle chose** de ce groupe : les nouvelles
choses reçoivent les numéros de chose suivants dans l'ordre de leur première apparition, et le reçu dit lesquels
(`Things[k]`, comme plus haut). Un `Add` d'un fait déjà vrai, ou un `Retract` d'un fait qui ne l'est pas, ne change rien ; un
groupe dont les opérations ne changent rien prend quand même un numéro.

Un retrait n'efface rien : c'est un changement d'un groupe ultérieur, et le journal garde tous les groupes. (Sortir
aussi un fait de l'historique est une autre opération, `cepheus.Erase`, pour le droit à l'oubli :
[effacer](cesia.md#effacer-une-chose--le-droit-à-loubli).) Un renommage, un `Add` d'un nouveau nom sur une propriété à
une valeur, est résolu par le writer en deux changements de son groupe, l'ancien nom retiré et le nouveau ajouté, et
le journal garde les deux. Qui, quand et pourquoi sont gardés avec chaque groupe dans le journal ; ce ne sont pas des faits des vues (une question
ne peut pas encore demander « qu'a changé 7 hier »).

## Les vues

Une **vue** est l'état exact après un groupe : chaque fait que les groupes 1 à n ont laissé vrai, et rien des groupes
après n. Elle ne change jamais une fois prise, en prendre une ne coûte rien (une lecture atomique), et la lire ne
demande aucun lock (ce qui réserve une donnée à un seul utilisateur et fait attendre les autres), depuis n'importe quel
thread (un fil d'exécution d'un programme) ou domain (dans OCaml 5, un fil d'exécution qui tourne en parallèle des
autres, sur son propre cœur). Une lecture (`Get`, `Find`) lit la vue **durable** la plus récente : elle ne contient que
des groupes dont la
frame du journal (le bloc d'octets qui porte le groupe) est sur le disque. Une vue reste valable tant qu'on la garde,
quel que soit le nombre de groupes qui viennent après elle ; la mémoire qu'elle retient n'est que ce qui diffère des
vues plus récentes (une persistent data structure, une structure dont les anciennes versions restent lisibles après un
changement, [architecture](architecture.md#les-index--les-runs-et-le-delta)).

![Trois groupes d'un client, #65536, côte à côte : le groupe 3 ajoute son nom Ada Martin et sa ville Lyon ; le groupe 4 retire Ada Martin et ajoute Ada Durand ; le groupe 5 retire Lyon et ajoute Paris. Sous chaque groupe, la vue après lui : Ada Martin à Lyon, puis Ada Durand à Lyon, puis Ada Durand à Paris. Un lecteur qui tient la vue au groupe 4 lit toujours Lyon pendant que le groupe 5 s'écrit.](images/groups-views.svg)

## L'isolation : exactement ce que voient un lecteur et un writer

L'**isolation** dit ce qu'une transaction peut voir des autres qui tournent en même temps. Les niveaux standard, du plus
faible au plus fort : read committed (chaque lecture voit les données validées, committed, au moment où elle
s'exécute), **snapshot isolation** (chaque lecture d'une transaction voit le snapshot, l'état figé pris à son début, et
une transaction échoue si une autre a écrit la même donnée après ce début : « first committer wins », le premier qui
valide gagne), **serializable** (le résultat est celui d'une exécution des transactions une par une, dans un certain
ordre), et **strict serializability** (serializable dans un ordre qui respecte aussi le temps réel : une transaction
finie avant qu'une autre commence passe en premier). Cepheus donne exactement ceci :

1. **Les groupes sont strictly serializable** (G4). Un seul writer par base applique les groupes un par un, chacun sur
   l'état laissé par le précédent, dans l'ordre de leurs numéros, et un numéro est donné quand le writer prend le
   groupe, après que le client l'a soumis. Les seules lectures d'un groupe sont ses `Expect`, vérifiés sur l'état le
   plus récent au moment où il est appliqué.
2. **Une vue est un snapshot d'un préfixe validé** (G5). Chaque lecture d'une vue voit l'état après le groupe n, tout
   entier : aucune lecture ne voit la moitié d'un groupe, deux lectures de la même vue ne se contredisent jamais (pas
   de non-repeatable read, une lecture répétée qui donne un autre résultat ; pas de phantom, une ligne qui apparaît
   entre deux lectures, dans une vue), et une lecture n'attend jamais une écriture ni ne la fait attendre. Les lectures
   successives d'une fiber ne reculent jamais ; après que `cepheus.Write` a renvoyé `Ok` pour le groupe n, chaque
   lecture faite ensuite voit n (read your writes : on lit ses propres écritures).
3. **Un read-then-write (lire une vue, puis écrire un groupe) n'est validé que par ses `Expect`.** C'est
   l'optimistic concurrency control (le contrôle optimiste de la concurrence) : lire sans locks, et laisser le writer
   vérifier à la fin que ce qui a été lu est toujours vrai. Si le groupe énonce avec `Expect` chaque fait sur lequel il
   s'est appuyé (`Expect(thing, property, value)`) et chaque absence sur laquelle il s'est appuyé
   (`Expect(thing, property)`), tout le read-then-write est serializable. Ce qui n'est pas énoncé n'est pas vérifié :
   - un **lost update** (une mise à jour perdue) : deux clients lisent un solde de 100 et chacun écrit 100 + x sans
     `Expect` ; les deux groupes réussissent et l'une des additions est perdue. La snapshot isolation refuserait le
     second (first committer wins) ; Cepheus ne le refuse pas, parce qu'un `Add` sur une propriété à une valeur
     remplace la valeur qui est là, quelle qu'elle soit ;
   - un **phantom** : la réponse d'une question est un ensemble (les factures d'un client), et un `Expect` nomme un
     seul fait, donc un nouveau fait qui correspond, écrit entre-temps, n'est pas vu. Pour protéger un ensemble, gardez
     un fait que chaque programme qui écrit dans l'ensemble attend et change, comme un numéro de version sur le client
     (la technique « materialize the conflict », matérialiser le conflit, de Fekete et al. 2005).

Le cas classique que la snapshot isolation laisse passer, le **write skew** (deux transactions lisent les mêmes données
et écrivent chacune une donnée différente) : deux médecins sont de garde, et chacun quitte la garde si l'autre reste.
Sous snapshot isolation (le SERIALIZABLE d'Oracle, le REPEATABLE READ de PostgreSQL), les deux transactions voient deux
médecins de garde, écrivent des lignes différentes, et valident toutes les deux : plus personne n'est de garde. Dans
Cepheus, chacun écrit son changement avec un `Expect` sur le fait de l'autre ; le writer en applique un, et l'`Expect`
de l'autre n'est plus vrai :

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

## Les questions

Une **question** est une **conjunctive query** (une requête faite de conditions qui doivent être vraies toutes à la
fois) : une liste de **patterns** `[thing, property, value]` où la chose et la valeur sont soit des constantes, soit
des **variables** (en Cesia, les paramètres de la fonction de la question). La réponse est chaque **binding** (une
valeur pour chaque variable) qui fait de chaque pattern un fait de la vue, chaque binding une seule fois (G11). Une
variable à la place d'une chose est un lien ; le type d'une variable vient des propriétés avec lesquelles elle apparaît.
`Above`, `Below` et `Between` restreignent à un intervalle une variable dont les valeurs sont des nombres (un entier,
une date, un montant, un lien vu comme son numéro de chose, un float dans le totalOrder de IEEE 754). À côté de ses patterns, une
question peut tenir des conditions (`Not`, `Or`, `In`, `Prefix`, `Less` entre deux variables) et des patterns
`Optional`, dont la variable est **missing** (absente) dans une ligne où la chose n'a pas de valeur de la propriété,
comme le `LEFT JOIN` de SQL donne un NULL ([Cepheus depuis Cesia](cesia.md#less-lessorequal-et-optional)).

Répondre à une telle question, c'est faire le **join** des patterns (la jointure) : faire correspondre leurs variables
communes. Cepheus utilise un seul algorithme de join, **Generic Join**, qui lie une variable à la fois et, pour
chacune, n'énumère que le plus petit ensemble de candidats qu'offre un pattern, puis vérifie chacun d'eux contre les
autres patterns. Il est **worst-case optimal** (optimal dans le pire cas) : son travail est borné par la plus grande
réponse que la question pourrait avoir sur des données de cette taille (l'AGM bound), même pour des patterns cycliques
comme les triangles, où un plan de joins deux à deux peut construire bien plus de lignes intermédiaires que la réponse
([sous le capot](architecture.md#questions)).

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

![À gauche, les 14 faits de la vue, un par ligne (chose, propriété, valeur) ; à droite, les 4 motifs de la question avec le nombre de faits que chacun touche seul, et ses 2 réponses. Un numéro à côté d'un fait nomme les réponses qui l'utilisent : la ville de Lyon sert les deux, les 3 faits de la facture 65538 la réponse 1, ceux de la facture 65541 la réponse 2 ; la facture payée et celles de Paris touchent des motifs, pas tous.](images/facts-question.svg)

## Les forks

Un **fork** est un état temporaire qui part d'une vue : on y écrit avec les mêmes appels (`Insert`, `Update`, `Write`),
sous les mêmes vérifications
(la même fonction résout ses groupes), et rien de ce qu'il fait n'atteint le journal ni aucun fichier (G8). En faire un
ne copie rien, sauf, pour un fork d'un fork, un bit par chose que le parent a touchée : une vue est une valeur
persistante, et les écritures du fork font de nouvelles versions à côté d'elle (structural sharing, le partage de
structure : la nouvelle version partage avec l'ancienne chaque partie qu'elle n'a pas changée).
`cepheus.Fork(cepheus.Empty, kinds)` est une base vide pour un test unitaire ; `cepheus.Fork(db)` fait un fork d'un
fork, ou d'une base que le programme lit sur la machine du serveur ; un fork n'est jamais fusionné en retour (pour garder ce qui
a été essayé, écrivez les mêmes opérations dans la base : une seule façon d'écrire).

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

## Les bases de données

Une base de données est un répertoire : son journal, ses runs (des copies triées de l'état, en niveaux, qui épargnent à
un redémarrage la plus grande partie du journal), et un lock. Un seul processus à la fois l'ouvre (G9) : le serveur qui
la tient ; une commande qui ouvre elle-même le répertoire (`cepheus load DIR`, `cepheus compact DIR`) pendant qu'un
serveur la tient reçoit `busy`. Un serveur peut tenir beaucoup de bases ; ce à quoi sert une base (une application, un
client, un jeu de données) est le choix de l'application. Une connexion atteint une seule base, celle que son adresse
nomme (`cepheus://srv1:7400/shop`), et une question lit une seule base.

## Pour aller plus loin

- Le modèle : Weiss, Karras, Bernstein, Hexastore (PVLDB 2008) et Neumann, Weikum, RDF-3X (PVLDB 2008) pour les
  triplets et leurs index ; la documentation de Datomic pour les datoms et les valeurs de base de données (database
  values).
- L'isolation : Berenson et al., "A Critique of ANSI SQL Isolation Levels" (SIGMOD 1995) ; la thèse d'Adya (MIT
  1999) ; Fekete et al., "Making Snapshot Isolation Serializable" (TODS 2005) ; Kung et Robinson, "On Optimistic
  Methods for Concurrency Control" (TODS 1981) ; Herlihy et Wing, "Linearizability" (TOPLAS 1990).
- Les joins : Ngo, Ré, Rudra, "Skew Strikes Back" (SIGMOD Record 2013) ; Atserias, Grohe, Marx (FOCS 2008).
- Les forks : Driscoll et al., "Making Data Structures Persistent" (JCSS 1989) ; Okasaki, "Purely Functional Data
  Structures" (1998).

Les entrées complètes, avec leurs liens : [références](references.md).
