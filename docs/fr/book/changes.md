# Changer ses données

Une application vit plus longtemps que son premier schéma : un champ prend un meilleur nom, un nombre gardé en texte
devient un nombre, un champ que personne ne lit s'en va, un lien apprend vers quel kind il pointe. Cepheus fait ces
changements pendant que la base sert, depuis Cesia et en ligne de commande, et un programme qui tourne
encore avec l'ancien schéma reçoit une erreur claire plutôt que des données fausses.

Il y a quatre changements :

| Changement | Ce qu'il fait | Combien de temps |
|---|---|---|
| `cepheus.Rename(from, to)` | la propriété prend le nouveau nom ; son id et ses faits restent | un groupe |
| `cepheus.Migrate(field, fn)` | la propriété prend un autre type (ou cardinalité, ou drapeau unique), chaque valeur convertie par `fn` | un remplissage par groupes, pendant que les écritures continuent, puis un groupe |
| `cepheus.Drop(kind, name)` | la propriété est retirée tout de suite ; ses faits sont retirés ensuite | un groupe, puis un balayage par groupes |
| `cepheus.Alter(field)` | unique ou non, le kind que nomme un lien et son `onDelete`, `within`, `search` | un groupe |

Chaque changement est **idempotent** : il fait ce que demande l'état qu'il trouve, et rien une fois fait. Un programme
donne donc ses changements à chaque démarrage, avant de déclarer ses kinds, et le premier programme qui démarre les
fait : les autres attendent, ou les trouvent faits.

La conception s'appuie sur des travaux éprouvés : les états du
[changement de schéma en ligne de F1](https://research.google/pubs/online-asynchronous-schema-change-in-f1/) (Rae et
al., VLDB 2013), où l'ancien et le nouveau schéma coexistent et où chaque écriture est vérifiée contre l'état dans
lequel elle est écrite ; l'expansion puis la contraction de [pgroll](https://github.com/xataio/pgroll) (Apache-2.0) ;
la copie par lots de [gh-ost](https://github.com/github/gh-ost) pendant que les écritures continuent, les lignes
écrites entre-temps copiées de nouveau, puis une bascule (MIT) ; `RenameField`, `AlterField` et `RemoveField` de Django
(BSD), chaque opération idempotente par l'état qu'elle trouve ; la modification de schéma de Datomic, où un attribut
renommé garde ses faits ; et les noms réservés de Protocol Buffers, où un nom une fois utilisé n'est jamais donné à un
autre champ. Le code est celui de Cepheus.

## Depuis Cesia

Les changements vont dans `migrations` de `Connect` (ou `Fork`) : ils sont faits avant que les kinds soient déclarés,
pour qu'un champ renommé ne soit pas déclaré de nouveau, vide. Ici une première version d'un programme écrit deux
clients ; la version suivante, à son démarrage, renomme un champ, change un texte en entier, abandonne un champ et fait
nommer son kind à un lien :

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

`Name` est devenu `FullName` sur place : la chose d'Ada et ses autres faits n'ont pas bougé. Son âge est maintenant un
entier ; le `"unknown"` de Bo, que `text.Number` ne lit pas, est devenu aucune valeur. Le fax n'est plus dans le kind,
et ses faits sont retirés par le balayage. Un programme qui déclare encore `Name` est refusé à `Connect`, qui lui dit
ce qu'est devenu le nom.

`Rename(from, to)` : `to` est le champ tel que le kind le déclare maintenant, `from` son ancien nom dans le kind (ou
le nom entier d'une propriété, `"person/Name"`). `Migrate(field, fn)` : le champ devient ce que le kind déclare (type,
`many`, `unique`) ; `fn` donne chaque nouvelle valeur, `missing` pour aucune, ou un `Err` qui arrête le changement (il
reprend où il s'est arrêté au démarrage suivant). `Drop(kind, name)` : un champ que le kind ne déclare plus.
`Alter(field)` : le reste de ce que déclare le kind (unique, `to`, `onDelete`, `within`, `search`).
`cepheus.Change(changes, db)` les fait sur une base déjà connectée ; les kinds avec lesquels elle s'est connectée ne
sont pas déclarés de nouveau, donc préférez `migrations`. Les tests font de même sur des forks :
`cepheus.Fork(old, [Town, Client], migrations = Changes)` (`cesia/tests/migrate.test.ce`).

### De nouveaux kinds pendant que la base sert : `Declare`

Un programme qui ajoute un kind à une base déjà ouverte (un modèle, un plugin, une page qui apporte ses propres champs)
le déclare avec `cepheus.Declare(kinds, db)`, sans nouveau `Connect` : ce qui manque à la base est ajouté en un groupe,
ce qu'elle tient déjà tel que déclaré est laissé tel quel, si bien qu'un programme déclare à chaque démarrage. Un champ
déjà déclaré d'un autre type est refusé, en nommant la propriété : son type change par un `Migrate`, jamais par une
déclaration. `cepheus.Schema(db)` donne les propriétés et les règles avec leurs numéros, et `Free`, combien il reste de
numéros sur les 65 520 d'une base ([Declare](cesia.md#declare--des-kinds-sur-une-base-qui-tourne)).

### Un attribut RDF qui change de type : `Migrate(..., from = ...)`

La propriété d'un prédicat est nommée par son datatype (`https://shop.example/price` en Int n'est pas la même propriété
que le même prédicat en Float : [RDF depuis un programme](cesia.md#rdf-depuis-un-programme--predicate-thing-et-iriof)),
donc un changement de son type est le passage d'une propriété à une autre :
`cepheus.Migrate(priceF, (x) -> x * 1.0, from = price)` remplit `priceF` depuis les valeurs de `price`, en groupes
pendant que les écritures continuent, bascule en un petit groupe, puis retire les faits de `price` (gardés dans
l'historique) en groupes d'un lot chacun (500 choses), pour qu'aucun groupe ne soit trop grand pour une trame du
serveur, et finit le changement dans un dernier petit groupe ; `price` reste déclaré, si bien qu'un changement en retour
le remplit à nouveau. Il se déroule comme tout changement de type (plus bas), avec cette différence après la bascule :
une valeur qu'un programme écrit encore dans `price` avant la fin est convertie et déplacée dans `priceF`, à côté des
valeurs que la chose y a ; une valeur qu'il retire de `price` une fois sa chose vidée n'y est plus, donc `priceF` la
garde. Si `priceF` tient des valeurs quand le changement commence (il a déjà été fait, et un ancien programme a écrit
`price` depuis), elles sont gardées, et celles de `price` sont déplacées à côté, un lot par groupe. N'écrivez
directement dans `priceF` qu'une fois le changement fini : tant que le `price` d'une chose n'est pas vidé, une écriture
de son `price` la convertit de nouveau tout entière, et une valeur écrite directement dans son `priceF` est perdue avec
les valeurs converties (l'historique la garde). Il faut au changement un serveur de protocole 16 : sur un plus ancien,
il est refusé avant que rien de lui ne soit envoyé.

## En ligne de commande

Sur une base qu'aucun serveur ne tient :

```text
cepheus migrate shop rename client/name client/full_name
cepheus migrate shop retype client/age int
cepheus migrate shop drop client/fax
cepheus migrate shop alter client/home --link town:clear
```

`retype` convertit avec des conversions intégrées (texte vers entier, float, booléen, date en ISO 8601, money ; entier
vers float, money, date, texte ; float vers entier quand il est entier, money, texte ; tout type vers texte) et dit
combien de valeurs n'ont pas été converties : ces choses n'ont pas de valeur du nouveau type.
`cepheus migrate --help` les liste.

## Comment se déroule un changement de type

Un changement de type ne peut pas se faire sur place : une propriété a un seul type, et les anciennes valeurs doivent
rester lisibles jusqu'à ce que les nouvelles soient là. `Migrate` passe donc par des états, chacun gardé comme un fait
des choses de propriété (`cepheus/migration`) :

1. **Expansion.** Un groupe déclare une nouvelle propriété, `client/age~new` du nouveau type, et un **tampon**,
   `client/age~stamp`, un entier qui n'appartient à aucun kind. À partir de ce groupe, l'écrivain applique une règle à
   chaque groupe : un groupe qui change le `client/age` d'une chose met le tampon de la chose à son numéro et retire
   son `client/age~new`.
2. **Remplissage.** Le programme parcourt les choses qui ont `client/age` par id, un lot à la fois (500 choses),
   convertit leurs valeurs avec la fonction, et écrit un groupe par lot qui attend le tampon de chaque chose tel qu'il
   l'a lu, retire le tampon, ajoute les nouvelles valeurs, et avance un curseur gardé dans l'enregistrement. Une
   écriture venue entre la lecture et le groupe change le tampon : le groupe est refusé, et le lot est relu. Puis il
   convertit les choses qui ont un tampon (écrites entre-temps), comme gh-ost copie de nouveau les lignes depuis son
   binlog.
3. **Bascule.** Un groupe, que l'écrivain refuse tant qu'une chose a encore un tampon : l'ancienne propriété est
   renommée `client/age~P` et retirée, la nouvelle prend le nom `client/age`, le tampon n'est plus déclaré. L'ancienne
   et la nouvelle sont lisibles toutes deux jusque-là : l'ancienne par son nom, la nouvelle sous `client/age~new`.
4. **Contraction.** Les faits de la propriété retirée sont retirés par le balayage, par groupes de 1 000 (why :
   `cepheus: sweep client/age`) : ils restent dans l'historique.

L'enregistrement tient un **bail** : le programme qui remplit, et jusqu'à quand (30 s, renouvelé à chaque lot). Un
second programme qui démarre le même changement attend tant que le bail tient, et reprend le remplissage une fois le
bail échu : le premier a été tué. Un remplissage tué (kill -9, une coupure de courant) reprend à son curseur au
démarrage suivant, ses groupes étant entiers ou absents comme ceux de tout groupe (`test/migrate.ml` tue un processus
qui remplit et vérifie que le démarrage suivant reprend et convertit chaque valeur). Un remplissage dont la fonction a
échoué reste où il s'est arrêté : le démarrage suivant, avec une fonction réparée, reprend de là. Il n'y a pas
d'abandon : un changement de type se termine, par le même programme ou le suivant.

Seul le drapeau unique change, et rien d'autre : pas de remplissage, un groupe, que l'écrivain refuse si deux choses
partagent une valeur. Un passage de plusieurs valeurs à une seule est refusé quand une chose aurait deux valeurs.

## Les programmes à l'ancien schéma

L'ancien nom d'une propriété renommée, d'une propriété abandonnée, ou d'une dont le type a changé, reste réservé : il
est gardé en `cepheus/was` de la propriété, et aucune propriété ne le prend jamais, pour qu'aucun programme ne puisse
lire une autre propriété sous un nom qu'il connaissait. Un programme qui démarre avec l'ancien schéma reçoit un `Err`
de Code `"invalid"` à `Connect`, qui dit ce qu'est devenu le nom : `client/Name was renamed client/FullName`,
`client/Fax was dropped`, `client/Age is an int since a change of the schema (it was a text)`. Un programme qui tournait déjà et tient
encore l'id de l'ancienne propriété :

- lit et écrit une propriété **renommée** comme avant (son id n'a pas changé) ;
- est refusé à l'écriture d'une propriété **retirée** (abandonnée, ou l'ancienne d'un changement de type), avec le même
  message ;
- est refusé à une question qui la nomme ;
- voit `Get` la laisser de côté.

Un programme ne lit donc jamais de données à moitié converties, et n'écrit jamais une valeur qu'un changement perdrait.

## Abandonner : retiré, gardé dans l'historique

Une propriété abandonnée est cachée tout de suite ; ses faits sont ensuite retirés par le balayage (un serveur balaie
toutes les dix secondes, `cepheus migrate` à sa fin). Ils restent dans l'historique, comme
ceux de tout retrait : une vue d'un groupe d'avant l'abandon les lit encore, et une sauvegarde les tient encore. Pour
sortir aussi des faits de l'historique, effacez-les d'abord ([effacer](cesia.md#effacer-une-chose--le-droit-à-loubli)).
Un fait qu'un lien en `onDelete = "refuse"` garde (la propriété abandonnée était le dernier fait de la chose dans son kind)
reste, et le balayage le laisse.

## Limites

- Un nom une fois utilisé reste à sa propriété : échanger deux noms, ou donner un nom abandonné à une nouvelle
  propriété, est refusé.
- Une propriété qu'une règle nomme, ou dans laquelle une autre est ordonnée (`within`), ne peut ni changer de type ni
  être abandonnée : changez d'abord la règle ou le `within`. Un renommage garde le kind (la partie avant `/`) sauf si
  aucun lien ne le nomme et que la propriété n'est dans aucune paire.
- Un seul changement de type d'une propriété à la fois.
- Un serveur antérieur à cette version refuse les changements (il ne connaît ni `cepheus/was` ni
  `cepheus/migration`) ; les fichiers d'une base plus ancienne s'ouvrent, et changent, comme tous.
