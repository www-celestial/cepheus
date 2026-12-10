# Cepheus

Cepheus est une base de données de faits pour les programmes [Cesia](https://github.com/www-celestial/cesia-lang),
écrite en OCaml. Une écriture est un groupe de faits, appliqué tout entier ou pas du tout et gardé pour toujours avec
qui l'a faite et pourquoi, et un lecteur voit toujours un seul état exact, jamais une moitié d'écriture.

**Documentation : https://www-celestial.github.io/cepheus/fr/** (en anglais : https://www-celestial.github.io/cepheus/)

## Installation

Dans un projet Cesia, fait avec `cesia new` :

```bash
cesia pkg add github.com/www-celestial/cepheus@v0.1.0 cesia/cepheus
```

Il faut Cesia 1.3 ou plus, et la commande apporte le moteur du package depuis la release, avec à côté le plugin de la
recherche plein texte (`native/cepheus_search-TAG.cmxs`), tous deux vérifiés et verrouillés dans `cesia.lock`. Le
serveur, `cepheus`, se construit à partir d'un clone avec OCaml 5 et dune :
le [démarrage rapide](docs/fr/book/quickstart.md) le montre pas à pas, de la construction jusqu'à un premier programme
sur un serveur qui tourne, en une dizaine de minutes. Les versions avant 1.0 sont jeunes : l'API et les fichiers
peuvent encore changer selon ce qu'apprennent de vraies applications.

## Un premier programme

Un fork est une base de données dans la mémoire du programme, avec toutes les vérifications d'une vraie, et il n'a
besoin d'aucun serveur : un bon endroit pour essayer Cepheus, et ce que les tests utilisent. Écrivez `tasks.ce` :

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result

Task = cepheus.Kind("task", {Title: cepheus.Text(), Done: cepheus.Bool()})
db = result.Unwrap(cepheus.Fork(cepheus.Empty, [Task]))

milk = result.Unwrap(cepheus.Insert(Task, {Title: "Buy milk", Done: false}, db, by = 1, why = "first list"))
result.Unwrap(cepheus.Insert(Task, {Title: "Read the guide", Done: false}, db, by = 1, why = "first list"))
result.Unwrap(cepheus.Update(Task, milk, {Done: true}, db, by = 1, why = "bought"))

io.Print(cepheus.Find(2, (t, title) -> {Where: [[t, Task.Done, false], [t, Task.Title, title]], Give: {Title: title}}, db))
```

Lancez-le, en lui permettant de charger le moteur du package :

```bash
cesia run --allow native=cepheus tasks.ce
```

```text
Ok([{Title: "Read the guide"}])
```

`Kind` nomme une sorte de chose et ses champs ; chaque `Insert` et chaque `Update` est un groupe ; `Find` demande les
tâches pas faites, avec leur titre. Sur un serveur, le même programme se connecte avec `cepheus.Connect` au lieu de
`cepheus.Fork`, et chaque groupe est sur le disque avant d'être confirmé.

## Comment elle s'insère

Cepheus est une pièce d'une petite famille qui travaille ensemble. [Cesia](https://www-celestial.github.io/cesia-lang/)
est le langage dans lequel ses programmes sont écrits. [Centauri](https://www-celestial.github.io/centauri/), le
framework web, garde les données de ses apps dans Cepheus, et [Ceres](https://www-celestial.github.io/ceres/) les
montre dans des pages qui suivent chaque changement en direct. [Cemacs](https://www-celestial.github.io/cemacs/) édite
le code, et [Ceti](https://www-celestial.github.io/ceti/) teste les apps web dans Firefox.

## Pour aller plus loin

- [Démarrage rapide](docs/fr/book/quickstart.md) : construire Cepheus, lancer un serveur et y faire tourner un premier
  programme.
- [Les bases](docs/fr/book/basics.md) : un kind, `Insert`, `Get`, `Update`, `Delete`, `Find`, un lien, `Write`, un à un,
  sans serveur.
- [Concepts](docs/fr/book/concepts.md) : les faits, les groupes, les vues, les questions et les forks, en mots simples.
- [Cepheus depuis Cesia](docs/fr/book/cesia.md) : chaque appel du package, et [une vraie application](docs/fr/book/app.md)
  de factures et de clients, de `cesia new` jusqu'à la production.
- [Le serveur](docs/fr/book/server.md) et [la production](docs/fr/book/production.md) : les tokens et les droits, les
  sauvegardes, une replica, un cluster de trois.
- [Les règles](docs/fr/book/rules.md), [le vault de fichiers](docs/fr/book/vault.md), [RDF](docs/fr/book/rdf.md) et
  [SPARQL](docs/fr/book/sparql.md).
- [Les garanties](docs/fr/book/guarantees.md) : ce qu'elle promet, exactement, et sous quelles pannes.

## Licence

Cepheus est sous [Functional Source License](https://github.com/www-celestial/cepheus/blob/main/LICENSE), FSL-1.1-ALv2. Vous pouvez l'utiliser, la modifier et bâtir vos
applications dessus, payantes ou gratuites. Ce qu'elle ne permet pas, c'est un produit ou un service commercial qui
fait ce que fait Cepheus, comme Cepheus hébergée pour d'autres. Deux ans après la sortie de chaque version, cette
version est aussi sous Apache License 2.0, sans cette limite. Les bibliothèques de `vendor/`, lz4 et Zstandard, gardent
leurs propres licences.
