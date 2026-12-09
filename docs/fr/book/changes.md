# Changer ses données

Une application vit plus longtemps que son premier schéma : un champ prend un meilleur nom, un nombre gardé en texte
devient un nombre, un champ que personne ne lit s'en va, un lien apprend vers quel kind il pointe. Cepheus fait ces
changements pendant que la base sert, depuis OCaml, depuis Cesia et en ligne de commande, et un programme qui tourne
encore avec l'ancien schéma reçoit une erreur claire plutôt que des données fausses.

Il y a quatre changements :

| Changement | Ce qu'il fait | Combien de temps |
|---|---|---|
| `Rename (old, new)` | la propriété prend le nouveau nom ; son id et ses faits restent | un groupe |
| `Migrate (prop, f)` | la propriété prend un autre type (ou cardinalité, ou drapeau unique), chaque valeur convertie par `f` | un remplissage par groupes, pendant que les écritures continuent, puis un groupe |
| `Drop name` | la propriété est retirée tout de suite ; ses faits sont retirés ensuite | un groupe, puis un balayage par groupes |
| `Alter {...}` | unique ou non, le kind que nomme un lien et son `on_delete`, `within`, `search` | un groupe |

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

## Depuis OCaml

Une base `shop` dont `client/name` devient `client/full_name`, dont `client/age`, un texte, devient un entier, dont
`client/fax` part, et dont `client/home` devient un lien vers les villes :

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
  (* les changements de cette version du programme : donnés à chaque démarrage *)
  let to_int = function Text s -> Option.map (fun n -> Int n) (int_of_string_opt s) | _ -> None in
  let changes =
    [ Rename ("client/name", "client/full_name");
      Migrate (prop "client/age" Tint, to_int);
      Drop "client/fax";
      Alter { name = "client/home"; unique = false; link = Some ("town", Clear); within = None; search = None } ]
  in
  Result.get_ok (migrate db changes);
  Result.get_ok (migrate db changes) (* le démarrage suivant : tout est fait, rien à faire *);
  let v = view db in
  let age' = Option.get (property v "client/age") in
  Printf.printf "renamed in place: %b\n" (property v "client/full_name" = Some name);
  Printf.printf "Ada's age: %s, Bo's: %s\n"
    (String.concat ", " (List.map Value.to_string (values v ada age')))
    (match values v bo age' with [] -> "none" | l -> String.concat ", " (List.map Value.to_string l));
  Printf.printf "the fax: %s\n" (match property v "client/fax" with None -> "gone" | Some _ -> "still there");
  (* un programme avec l'ancien schéma *)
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

val migrate : db -> change list -> (unit, error) result   (* chaque changement jusqu'au bout, dans l'ordre, puis le balayage *)
val sweep : db -> (int, error) result                     (* les faits des propriétés retirées, retirés : leur nombre *)
```

Un programme connecté à un serveur fait les mêmes changements avec `Client.migrate c "shop" changes` (les changements
en `Migrate.change`, chacun avec sa fonction) : il lit par des questions et écrit comme tout programme ; le serveur
balaie de lui-même.

## Depuis Cesia

Les changements vont dans `migrations` de `Connect` (ou `Fork`) : ils sont faits avant que les kinds soient déclarés,
pour qu'un champ renommé ne soit pas déclaré de nouveau, vide.

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/text

Town = cepheus.Kind("town", {Name: cepheus.Text()})
Client = cepheus.Kind("client", {FullName: cepheus.Text(), Age: cepheus.Int(), Home: cepheus.Link(to = "town", onDelete = "clear")})

Changes = [
  cepheus.Rename("Name", Client.FullName),          (* le champ s'appelait Name *)
  cepheus.Migrate(Client.Age, (x) -> text.Number(x)), (* un Text, désormais un Int ; missing : pas de valeur *)
  cepheus.Drop(Client, "Fax"),
  cepheus.Alter(Client.Home),                       (* un lien vers les villes désormais *)
]

db = cepheus.Connect("cepheus://localhost:7400/shop", [Town, Client], token = "...", migrations = Changes)?
```

`Rename(from, to)` : `to` est le champ tel que le kind le déclare maintenant, `from` son ancien nom dans le kind (ou
le nom entier d'une propriété, `"person/Name"`). `Migrate(field, fn)` : le champ devient ce que le kind déclare (type,
`many`, `unique`) ; `fn` donne chaque nouvelle valeur, `missing` pour aucune, ou un `Err` qui arrête le changement (il
reprend où il s'est arrêté au démarrage suivant). `Drop(kind, name)` : un champ que le kind ne déclare plus.
`Alter(field)` : le reste de ce que déclare le kind (unique, `to`, `onDelete`, `within`, `search`).
`cepheus.Change(changes, db)` les fait sur une base déjà connectée ; les kinds avec lesquels elle s'est connectée ne
sont pas déclarés de nouveau, donc préférez `migrations`. Les tests font de même sur des forks :
`cepheus.Fork(old, [Town, Client], migrations = Changes)` (`cesia/tests/migrate.test.ce`).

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
échoué reste où il s'est arrêté : le `migrate` suivant, avec une fonction réparée, reprend de là. Il n'y a pas
d'abandon : un changement de type se termine, par le même programme ou le suivant.

Seul le drapeau unique change, et rien d'autre : pas de remplissage, un groupe, que l'écrivain refuse si deux choses
partagent une valeur. Un passage de plusieurs valeurs à une seule est refusé quand une chose aurait deux valeurs.

## Les programmes à l'ancien schéma

L'ancien nom d'une propriété renommée, d'une propriété abandonnée, ou d'une dont le type a changé, reste réservé : il
est gardé en `cepheus/was` de la propriété, et aucune propriété ne le prend jamais, pour qu'aucun programme ne puisse
lire une autre propriété sous un nom qu'il connaissait. Un programme qui démarre avec l'ancien schéma reçoit `Invalid`
à sa déclaration, qui dit ce qu'est devenu le nom : `client/name was renamed client/full_name`, `client/fax was
dropped`, `client/age is an int since a change of the schema (it was a text)`. Un programme qui tournait déjà et tient
encore l'id de l'ancienne propriété :

- lit et écrit une propriété **renommée** comme avant (son id n'a pas changé) ;
- est refusé à l'écriture d'une propriété **retirée** (abandonnée, ou l'ancienne d'un changement de type), avec le même
  message ;
- est refusé à une question qui la nomme ;
- voit `get` la laisser de côté.

Un programme ne lit donc jamais de données à moitié converties, et n'écrit jamais une valeur qu'un changement perdrait.

## Abandonner : retiré, gardé dans l'historique

Une propriété abandonnée est cachée tout de suite ; ses faits sont ensuite retirés par le balayage (un serveur balaie
toutes les dix secondes, un programme qui ouvre la base à la fin de `migrate`). Ils restent dans l'historique, comme
ceux de tout retrait : une vue d'un groupe d'avant l'abandon les lit encore, et une sauvegarde les tient encore. Pour
sortir aussi des faits de l'historique, effacez-les d'abord ([effacer](api.md#effacer--le-droit-à-loubli)). Un fait
qu'un lien en `on_delete = Refuse` garde (la propriété abandonnée était le dernier fait de la chose dans son kind)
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
