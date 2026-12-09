# API

La bibliothèque est `cepheus` (dune) ; son interface est `src/cepheus.mli`, et chaque nom ci-dessous s'y trouve. Les
modules qu'elle exporte aussi (`Cepheus.Journal`, `Cepheus.Store`, ...) sont des internals pour les tests, les outils et
les benchmarks ; ils peuvent changer : [internals](internals.md). Chaque message d'erreur, d'où il vient et que faire :
[erreurs](errors.md). Chaque limite et chaque valeur par défaut : [limites](limits.md). Les exemples sont des programmes
entiers ; `dune test` lance chacun et vérifie la sortie montrée sous lui.

## Valeurs et erreurs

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

| valeur | sens | son mot d'index (voir `fold`) |
|---|---|---|
| `Int n` | un entier signé de 63 bits (le `int` d'OCaml) | n |
| `Float f` | un double IEEE 754 ; égal veut dire les mêmes 64 bits (donc `nan` est égal à lui-même, `0.0` diffère de `-0.0`) | un numéro du dictionnaire |
| `Bool b` | | 0 ou 1 |
| `Text s` | n'importe quels octets (UTF-8 par convention ; jamais regardés de l'intérieur) | un numéro du dictionnaire |
| `Date ms` | un instant, en millisecondes depuis le 1970-01-01 UTC | ms |
| `Money m` | un décimal exact : m unités mineures, le nombre de chiffres étant celui de la propriété (`Tmoney 2` : `Money 120000` vaut 1 200,00) | m |
| `Link e` | une autre chose de la même base (un e négatif est une nouvelle chose du même groupe) | e |

Le type d'une propriété est un `typ` ; `Tmoney d` prend 0 à 18 chiffres. `message e` est le texte d'une erreur, sa sorte
d'abord : `"conflict: "`, `"invalid: "`, `"not unique: "`, `"damaged: "`, `"input/output error: "`, `"busy: "`,
`"timeout: "`, et `"the database is closed"`.

## Bases et vues

| fonction | ce qu'elle fait |
|---|---|
| `open_ : string -> (db, error) result` | ouvre la base dans un répertoire, en créant le répertoire (et ses parents) et la base s'ils manquent ; après un crash, fait la recovery (la remise en état en relisant le journal) : la chaîne de runs la plus récente qui se vérifie, puis le journal après elle ([opérations](operations.md#louverture-et-la-recovery)). Erreurs : `Busy` (un autre processus la tient, ou ce processus sous n'importe quel chemin qui nomme le même répertoire : un lien symbolique, `DIR/.`, `x/../DIR`), `Damaged` (des données durables perdues ou changées : elle ne s'ouvre pas), `Io` |
| `close : db -> unit` | attend les écritures en vol et un merge en cours (il est installé), ferme le journal, laisse le marqueur de fermeture propre si aucun fsync n'a échoué, retire du cache les pages des runs, libère le lock. Les vues prises avant restent lisibles (leurs pages sont relues dans les fichiers). Un second `close` ne fait rien (il ne laisse pas le marqueur et ne libère pas le lock une seconde fois : un autre moteur peut avoir ouvert la base entre-temps). Un fork n'a rien à fermer |
| `view : db -> view` | l'état durable le plus récent (pour un fork, son état le plus récent). Gratuit : une seule lecture atomique |
| `group : view -> int` | le numéro du dernier groupe d'une vue |
| `fork : view -> db` | un état temporaire qui part d'une vue : les mêmes lectures et écritures, les mêmes vérifications, rien dans aucun fichier (G8). Gratuit ; un fork d'un fork marche |
| `empty : view` | l'état d'une nouvelle base : groupe 1, les cinq propriétés système. `fork empty` est une base pour un test unitaire |
| `open_on : Disk.t -> string -> (db, error) result` | `open_` sur une autre implémentation du disque, comme le disque simulé (`Sim_disk.disk`) |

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

## Écrire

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

`write db ~by ~why ops` applique les opérations comme un seul groupe, tout ou rien (G2). `by` (0 par défaut) et `why`
(`""` par défaut) sont gardés avec le groupe dans le journal. Sur une base, `write` bloque le thread appelant jusqu'à
ce que le groupe soit durable : `Ok` veut dire que le groupe survit à n'importe quel crash (G1), et chaque vue prise
ensuite le tient. Sur un fork, il revient aussitôt. Le numéro du groupe est donné quand le writer (le seul thread qui
applique les groupes, un à la fois) le prend ; les groupes sont appliqués un à la fois dans cet ordre (G4).

- **Nouvelles choses** : un nombre négatif à la place d'une chose, ou dans un `Link`, est une nouvelle chose de ce
  groupe ; chaque nombre négatif distinct reçoit le numéro de chose suivant, dans l'ordre de première apparition.
  `thing r (-k)` est le numéro qu'a reçu `-k` (`Not_found` si `-k` n'était pas dans le groupe) ; il parcourt la liste du
  reçu `r.things` ; pour un grand groupe, lisez donc la liste une fois dans une table.
- **Propriétés à une seule valeur** : un `Add` retire les autres valeurs de la chose pour la propriété dans le même
  groupe (le journal enregistre le retrait).
- **Opérations sans effet** : un `Add` d'un fait qui tient, ou un `Retract` d'un fait qui ne tient pas, n'enregistre
  rien ; un groupe d'opérations sans effet prend quand même un numéro.
- **`Expect`** est vérifié contre l'état d'avant le groupe (quelle que soit sa place dans la liste), par le writer, sur
  l'état le plus récent : c'est ainsi qu'un read-then-write (lire, puis écrire selon ce qu'on a lu) déclare ce qu'il a
  lu ([concepts](concepts.md#lisolation--exactement-ce-que-voient-un-lecteur-et-un-writer)).
- Les valeurs **unique** sont vérifiées sur l'état après tout le groupe ; un groupe peut donc déplacer une valeur unique
  d'une chose à une autre.
- **`Incr (thing, property, by, into)`** est un compteur que le groupe incrémente : la valeur de la chose pour une
  propriété `Int` à une seule valeur (pas de valeur compte pour 0) augmente de `by` (négatif, il compte à rebours),
  lue par le writer à ce point du groupe ; un second `Incr` du même compteur dans le groupe lit donc la valeur du
  premier. `into = Some (thing', property')` ajoute aussi la nouvelle valeur comme `(thing', property')`, une propriété
  `Int`, à une seule valeur ou non ; `thing'` peut être une nouvelle chose du groupe. Des groupes qui incrémentent un
  même compteur en même temps ne sont jamais en conflit et ne sautent jamais une valeur : chacun lit la valeur que le
  groupe d'avant a laissée, et un groupe refusé laisse le compteur tel qu'il était. Dans le journal, il est ce qu'il a
  fait : l'ancienne valeur retirée et la nouvelle ajoutée, comme le ferait un `Add`.
- **`Delete (thing, kind)`** supprime une chose d'un kind : chaque fait de la chose d'une propriété de ce kind (le kind
  de `client/name` est `client`, son nom avant le premier `/`) qu'une écriture a affirmé est retiré, par le writer, à
  ce point du groupe ; puis, comme pour tout groupe qui laisse une chose sans aucun tel fait, les liens qui nomment le
  kind et pointent vers elle suivent leur `on_delete` ([les liens qui nomment un
  kind](#les-liens-qui-nomment-un-kind--les-foreign-keys)). Une chose sans fait du kind : rien à retirer. Dans le
  journal, il est ce qu'il a fait : les retraits.
- **`Erase (thing, kind)`** est un `Delete (thing, kind)` dont les choses sont effacées : la chose, et chaque chose
  qu'un `cascade` supprime avec elle, perd ses faits du kind dans l'état tout de suite, et dans l'historique sur le
  disque au compactage suivant ([effacer](#effacer--le-droit-à-loubli)). Un lien en `refuse` le refuse comme il refuse
  un `Delete`.

Une facture prend le numéro suivant dans le groupe qui la crée, et un groupe refusé n'en prend aucun :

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

Erreurs : `Conflict` (un `Expect`) ; `Invalid` (une valeur du mauvais type, une chose qui n'a jamais été créée, un lien
vers rien, un lien qui nomme un kind vers une chose qui n'en est pas, une suppression qu'un lien refuse, un `Delete` et
ses liens au-delà du budget de travail du groupe, un `Delete` d'une nouvelle chose ou d'un kind sans propriété, un
`Expect` sur une nouvelle chose, un `Incr` d'une propriété qui n'est pas une propriété `Int` du programme
(à une seule valeur pour le compteur) ou dont la somme dépasse les 63 bits d'un int, une propriété qui n'existe pas, une propriété système sur une chose
ordinaire, une propriété ordinaire sur une chose propriété, une règle du schéma, un groupe dont la frame du journal
dépasserait 256 MiB) ; `Not_unique` ; `Damaged` (une page d'un run dont le groupe avait besoin n'a pas pu être lue ou ne
se vérifie pas : le groupe n'est pas écrit, le writer continue) ; pour une base, aussi `Io` (le disque a lâché : ce
groupe et chaque groupe suivant échouent, jusqu'à ce que la base soit fermée et ouverte à nouveau ; pour un grand
groupe, une erreur de disque pendant l'écriture de son fichier de run fait échouer ce seul groupe, et le writer
continue) et `Closed`. Sur un fork, une page qui ne peut pas être lue lève `Unreadable` au lieu de rendre `Damaged`. Les
messages : [erreurs](errors.md).

**Chargement.** Un chargement est le même `write`, de grands groupes. Un groupe de 20 000 opérations et plus, toutes des
`Add`, aucune sur une propriété système, prend un chemin plus rapide à l'intérieur du writer : ses faits sont triés dans
des tableaux (un counting sort, le tri par comptage, et un radix sort stable, le tri chiffre par chiffre) et fusionnés
d'un coup avec le delta et les runs les plus récents dans un fichier de run, sans persistent map par fait
([architecture](architecture.md#grands-groupes)). Le résultat et les erreurs sont ceux de n'importe quel groupe : au
moindre doute (une erreur, un `Add` d'une propriété à une seule valeur sur une chose qui existe, deux valeurs d'une
propriété à une seule valeur pour une même nouvelle chose, une valeur unique prise ou donnée deux fois), le groupe prend
le chemin ordinaire, qui décide comme toujours. Écrivez un chargement en quelques grands groupes (chacun confirmé une
fois, avec un seul fsync), pas en millions de petits : 10 millions de faits en deux groupes se chargent en 4,1 à 5,6 s
(la médiane d'une série, selon le disque), en 113 636 groupes d'un client chacun en 112 s
([benchmarks](benchmarks.md#le-chargement-en-parallèle-et-sans-copies-2026-11-08-à-10-millions-de-faits)). Un grand
groupe tient le writer pendant son merge (environ une seconde à 10 millions de faits, surtout le disque), et a besoin à
la fois de ses opérations et de 26 octets par fait de tableaux compacts en mémoire (1,46 GB au pic pour 9,4 millions
d'additions, dont 0,88 pour la liste de l'appelant, que `write` relâche une fois le groupe traité) ; sa frame est écrite
par morceaux.
Pour borner la mémoire, écrivez un chargement en groupes de quelques centaines de milliers de faits, depuis deux
threads, pour que l'un construise son groupe suivant pendant que le writer prend celui de l'autre : chaque groupe est
atomique (G2 tient pour un groupe, pas pour le chargement), les runs des groupes restent côte à côte jusqu'à ce que 16
d'entre eux fusionnent en une seule passe ([architecture](architecture.md#les-merges--un-log-structured-merge-tree-à-leveling)),
et `snapshot` à la fin laisse un seul run. À 10 millions de faits en groupes de 5 000 clients (environ 415 000 faits)
par deux threads : 9,8 s pour confirmer tous les groupes, 3,2 s pour le snapshot (le merge de toute la base en un seul
run), un pic de 292 MB avec un cache de 64 MB ([benchmarks](benchmarks.md#les-chargements-par-morceaux-2026-11-12-à-10-millions-de-faits)) ;
jusqu'au snapshot, une lecture visite chaque run (à 1 million de faits, un client par e-mail sur 8 runs 1,40 µs, sur
2 runs 0,73).

## Effacer : le droit à l'oubli

Un retrait cache un fait de l'état ; le journal le garde, avec chaque groupe, pour l'historique et pour la reprise.
`Erase (thing, kind)` sort aussi le fait de l'historique, comme le droit à l'effacement du RGPD (article 17) le demande
pour les données d'une personne : il fait ce que fait `Delete (thing, kind)`, et le groupe porte un **marqueur**
(chose, kind) pour la chose et pour chaque chose qu'un `cascade` supprime avec elle. Une fois le groupe durable,
l'effacement est noté (`DIR/erasures`), et au **compactage** suivant chaque fait d'une chose effacée d'une propriété de
son kind, dans chaque groupe jusqu'à celui de l'effacement, quitte :

- le **journal** : le journal commence un nouveau segment, puis chaque segment plus ancien qui tient un tel changement
  est réécrit sans lui, à côté de l'ancien, forcé et renommé par-dessus (un crash laisse l'ancien segment ou le
  nouveau, entier). Chaque groupe reste, avec son numéro, son heure, qui et pourquoi, et le marqueur ; un groupe qui a
  perdu des changements en garde une trace, pour qu'une vue de l'historique rejouée depuis le journal sache que des
  faits sont partis ;
- les **runs** : un merge complet écrit chaque run et le delta en un seul run, dont le dictionnaire ne tient aucun
  texte (ni float) que seuls des faits effacés tenaient ; les anciens fichiers de run sont supprimés. L'index plein
  texte perd leurs mots dans le même merge ;
- la **copie d'un replica** : le replica applique le groupe d'effacement comme tout groupe, note l'effacement et
  compacte ses propres fichiers ;
- un **cluster Raft** : chaque membre compacte son journal ; le log Raft commence un nouveau segment, et les plus
  anciens, qui tiennent les frames, sont coupés dès que chaque membre tient ce qui suit ; le commit buffer du serveur
  (`DATA/server.wal.1`, `.2`) quitte les rounds écrits avant à sa bascule suivante ;
- le **vault** : chaque chose effacée dont le vault tient la clé (le propriétaire d'un fichier) voit sa clé détruite,
  sur chaque serveur qui applique le groupe : ses fichiers sont illisibles partout où leurs octets sont allés (G24).

Le compactage a lieu à `compact db` (ou `snapshot db`), après le premier merge qui suit l'effacement, à l'ouverture
suivante, et sur un serveur au plus tard dans les `erase_within` secondes ([serveur](server.md#effacement-et-rétention) :
une heure par défaut), dans l'esprit du seuil de persistance des suppressions de Lethe (SIGMOD 2020). Comme l'excision
de Datomic et l'evict de XTDB, c'est une opération à part du retrait ordinaire ; comme le `DELETE` puis le `VACUUM` de
PostgreSQL, et le compaction filter de RocksDB, les octets partent quand les fichiers sont réécrits, pas quand la
suppression est confirmée.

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

**Ce qui n'est pas effacé**, dit simplement :

- **Une sauvegarde prise avant le compactage** tient les faits, entiers : Cepheus ne peut pas atteindre une copie hors
  de son répertoire de données. Une sauvegarde prise entre l'effacement et son compactage tient les faits et
  l'effacement : restaurée jusqu'à sa fin, sa première ouverture les compacte ; restaurée jusqu'à un groupe d'avant
  l'effacement, ils reviennent. Ne gardez pas les sauvegardes plus longtemps que le délai que vous promettez, ou
  effacez à nouveau après une restauration. Une copie faite autrement (un export, un log, le cache d'un programme) est
  au programme d'effacer.
- **Les blocs libres du système de fichiers** : les anciens segments et runs sont supprimés, pas écrasés ; leurs octets
  restent sur le support jusqu'à ce qu'il réutilise les blocs (un disque chiffré les rend illisibles une fois sa clé
  partie).
- **Le groupe** : son numéro, son heure, `by` et `why` restent (n'écrivez pas de donnée personnelle dans `why`), ainsi
  que le numéro de la chose, que d'autres faits peuvent encore nommer.
- **Les autres kinds et les liens** : les faits de la chose d'un autre kind restent (effacez chaque kind). Un lien vers
  elle depuis une autre chose suit son `on_delete` : `refuse` refuse l'effacement, `cascade` efface aussi la chose qui
  pointe, `clear` retire le lien, dont l'ancienne valeur (un numéro) reste dans l'historique.
- **Les faits dérivés de faits effacés sur d'autres choses** : ils quittent l'état à l'effacement (les règles ne les
  donnent plus) ; leurs anciennes entrées dans l'historique restent. Une vue de l'historique rejouée depuis le journal
  les tient sans leurs sources, et `why` y répond `By { rule = "cepheus/erased"; from = []; _ }` au lieu d'échouer.
- **Les vues tenues en mémoire** par un programme qui tourne, jusqu'à ce qu'il les lâche.

### La rétention : un kind gardé tant de jours

| fonction | ce qu'elle fait |
|---|---|
| `keep : db -> (string * int) list -> (unit, error) result` | chaque kind gardé tant de jours (1 ou plus ; 0 enlève la rétention) : le fait `[p cepheus/keep days]` sur chaque propriété du kind, en un seul groupe. `Invalid` pour un kind sans propriété |
| `retention : view -> (string * int) list` | les kinds gardés, avec leurs jours |
| `expire : db -> (int, error) result` | efface (`Erase`, by 0, why `"cepheus: keep KIND"`) chaque chose d'un kind gardé faite il y a plus de ses jours (son id donné par un groupe plus ancien que cela, d'après les heures des groupes du journal) : le nombre effacé. Une chose qu'un lien en `refuse` nomme est laissée |

Un serveur lance `expire` toutes les heures ; `compact` le lance d'abord. Les faits quittent alors le disque au
compactage, comme ceux d'un effacement : une rétention sur le disque, pas un filtre à la lecture (comme le compaction
filter TTL de RocksDB).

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

## Changer le schéma : renommer, migrer, abandonner, modifier

```ocaml signature
type change =
  | Rename of string * string                 (* ancien nom, nouveau nom : un groupe, l'id et les faits gardés *)
  | Migrate of prop * (value -> value option) (* la propriété devient cette déclaration, chaque valeur par la fonction *)
  | Drop of string                            (* retirée tout de suite, ses faits retirés par le balayage *)
  | Alter of { name : string; unique : bool; link : (string * on_delete) option; within : string option; search : string option }
val migrate : db -> change list -> (unit, error) result
val sweep : db -> (int, error) result
val source : db -> Migrate.source
```

`migrate db changes` fait chaque changement jusqu'au bout, dans l'ordre, puis balaie : chacun fait ce que demande
l'état qu'il trouve et rien une fois fait, donc un programme donne ses changements à chaque démarrage, avant `declare`.
Un changement de type remplit une nouvelle propriété par groupes pendant que les écritures continuent (une chose
écrite entre-temps est convertie de nouveau), puis lui donne le nom en un groupe ; un second programme qui le démarre
attend tant que le premier tient son bail (`Migrate.lease`, 30 s), et le reprend une fois le bail échu. Un ancien nom
n'est jamais donné à une autre propriété, et un programme à l'ancien schéma reçoit `Invalid`, qui dit ce qu'est devenu
le nom. `Client.migrate c "shop" changes` les fait depuis un programme connecté à un serveur. Erreurs : `Invalid` (un
changement refusé, une fonction qui a levé une exception ou donné une valeur d'un autre type), `Not_unique` (un
drapeau unique que refusent les valeurs de deux choses) ; le changement reste où il s'est arrêté et reprend au
`migrate` suivant. Toute l'histoire, avec un exemple : [changer ses données](changes.md).

## Le schéma

```ocaml signature
type prop = { name : string; typ : typ; many : bool; unique : bool }
val prop : ?many:bool -> ?unique:bool -> string -> typ -> prop      (* many and unique: false by default *)
val declare : db -> prop list -> (int list, error) result
val property : view -> string -> int option
val describe : view -> int -> prop option
```

`declare db props` rend les numéros de propriété des noms, dans l'ordre donné, et déclare ceux qui manquent en un seul
groupe (`~why:"cepheus: declare"`), chacun au plus petit numéro libre à partir de 16. Un nom qui existe avec la même
description rend son numéro et n'écrit rien ; avec un autre type, une autre cardinalité ou un autre drapeau unique, le
résultat est `Invalid` et rien n'est écrit. Si un autre writer a pris un numéro entre-temps, `declare` relit le schéma
et réessaie. `property v name` est le numéro d'un nom dans une vue ; `describe v p`, la description d'une propriété.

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

### Les liens qui nomment un kind : les foreign keys

```ocaml signature
type on_delete = Refuse | Cascade | Clear
val link : view -> int -> (string * on_delete) option
val link_to : db -> (int * string * on_delete) list -> (unit, error) result
```

`link_to db [ (p, kind, on_delete) ]` fait que les propriétés de lien `p` nomment ces kinds, en un seul groupe
(`~why:"cepheus: links"`), sous la forme des faits `[p cepheus/to kind]` et `[p cepheus/delete "refuse" | "cascade" |
"clear"]` de la chose propriété (les propriétés 7 et 8, que chaque base connaît). Une propriété qui nomme déjà le même
kind avec le même `on_delete` n'écrit rien ; une qui en nomme un autre, ou le même avec un autre `on_delete`, est
`Invalid` ; le writer vérifie chaque valeur que la propriété tient déjà, et que le kind a une propriété. `link v p` est
ce que `p` nomme dans une vue, `None` pour un lien vers n'importe quelle chose.

Une chose est **d'un kind** tant qu'elle a un fait d'une des propriétés du kind qu'une écriture a affirmé (un fait
seulement dérivé ne fait d'aucune chose une chose d'un kind). Alors, à chaque groupe, sur l'état d'après : chaque lien
qui nomme un kind et que le groupe ajoute va vers une chose de ce kind (une chose faite dans le même groupe compte), ou
le groupe est `Invalid` ; et pour chaque chose que le groupe laisse sans fait d'un kind, chaque fait qui pointe vers
elle par une propriété qui nomme le kind fait ce que dit la propriété. `Refuse` refuse le groupe, en nommant le kind, la
chose, une chose qui pointe vers elle et la propriété. `Cascade` supprime la chose qui pointe, dans le kind de sa
propriété, comme un `Delete` (et les liens vers elle suivent à leur tour ; une chose atteinte deux fois n'est suivie
qu'une fois, si bien que les cycles se terminent). `Clear` retire le lien. Le writer trouve les choses qui pointent vers
une chose dans l'index par valeur, une recherche par propriété qui nomme le kind. Ce que les `Delete` d'un groupe et
ses liens lisent et retirent est au plus `!work_budget` x (`!(fst rule_budget)` + `!(snd rule_budget)` x ses
opérations), 1 001 000 pour un seul `Delete` par défaut : au-delà, le groupe est `Invalid` et rien n'est fait. Aucune
règle ne donne un lien qui nomme un kind (`define` le refuse, et une règle sur une propriété variable qui en donnerait un
refuse son groupe), si bien que chaque tel lien est écrit, et vérifié, par une écriture. Le chemin plus rapide d'un
chargement (plus bas) vérifie aussi ses liens, et laisse le groupe au chemin ordinaire au moindre doute.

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

### Un index de deux propriétés : within

```ocaml signature
val within : db -> (int * int) list -> (unit, error) result
```

`within db [ (p2, p1) ]` range chaque propriété p2 dans la propriété p1, en un groupe (`~why:"cepheus: within"`),
comme le fait `[p2 cepheus/within p1]` de la chose propriété de p2, un lien vers celle de p1 (la propriété 9, que
toute base connaît) : les runs gardent alors, pour chaque valeur de p1, ses choses dans l'ordre de leurs valeurs de p2
(le format de run 10, [les pairs](formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun)), un index de deux
propriétés comme l'index de PostgreSQL sur `(client, date)`. Un p2 déjà dans son p1 n'écrit rien. `Invalid` : p1 ou p2
n'est pas une propriété ou en est une du système, prend plusieurs valeurs, ils ne sont pas d'une même kind (le nom
avant `'/'`), p2 est un texte ou un float (ses mots ne gardent pas l'ordre de ses valeurs), p2 est nommé dans deux
propriétés, ou p2 est déjà dans un autre p1 (un changement est une migration : retirer le fait d'abord) ; une
déclaration qui a perdu une course pour p2 est relue. `Schema.within v.schema p2` est le p1 de p2 dans une vue.

Deux questions lisent la paire dès que chaque run de la vue la tient : Each avec `Limit k` trié par p2 (Each une
variable c, la première clé de Sort une variable d, les patterns `[i, p1, c]` et `[i, p2, d]` : les k premières choses
de chaque groupe et celles à égalité avec la k-ième, la question ensuite posée avec i l'une d'elles, un groupe que ses
filtres ont laissé à moins de k lignes lisant plus loin), et une page d'une valeur de p1 triée par p2 (`[i, p1,
constante]` et `[i, p2, d]`, d la première clé de Sort, avec ou sans After : ses choses à partir du curseur, la question
posée sur elles). Chacune répond les mêmes lignes que sans la paire ; les runs écrits avant la déclaration n'en tiennent
aucune jusqu'à ce qu'un merge les réécrive (`snapshot` les réécrit tous), et jusque-là les questions lisent le join
ordinaire. Une écriture de p1 ou p2 tient à jour les paires du delta (0,5 à 0,9 µs par fait, [les benchmarks](benchmarks.md#un-index-de-deux-propriétés-2026-11-26-à-1-million-de-faits)) ; une écriture de toute
autre propriété ne paie rien. Défait par `Retract (p2, Schema.p_within, Link p1)` : rien à écrire que le fait, les
paires des runs inutilisées dès lors, et parties de chaque run à son merge suivant.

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

### Recherche : un index de mots

```ocaml signature
val search : db -> (int * string) list -> (unit, error) result
val snippet : ?width:int -> Lang.lang -> string -> string -> string * (int * int) list
```

`search db [ (notes, "en") ]` rend chaque propriété de texte cherchable dans sa langue, en un seul groupe
(`~why:"cepheus: search"`), sous la forme du fait `[notes cepheus/search "en"]` de sa chose propriété (la propriété 10,
que chaque base connaît) : `"fr"` et `"en"` (les limites de mots d'Unicode, le folding qui met tout en minuscules, les
stop words et le stemmer Snowball de la langue, les accents retirés) ou `"simple"` (ni stop word ni stemmer : des noms,
des codes). Les stop words sont les mots trop courants pour qu'on les cherche (« the », « le ») ; un stemmer ramène les
formes d'un mot à leur **stem**, leur racine commune. Chaque run garde alors, pour chaque mot de ses valeurs (son stem),
les choses qui le tiennent, combien de fois et où (le format de run 11, [les entrées de
recherche](formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun)), et le delta garde la même chose pour ses
changements. Une propriété déjà cherchable dans sa langue n'écrit rien. `Invalid` : une propriété qui n'existe pas, une
propriété du système ou qui n'est pas un texte, une langue inconnue, ou une propriété cherchable dans une autre langue
(un changement est une migration : retirer le fait, puis la déclarer de nouveau). `Schema.search v.schema p` est la
langue de p dans une vue.

`Question.Match (s, x, fields, query)` lie la variable de chose x à chaque chose dont les valeurs des champs
correspondent à la requête, et s, une variable calculée comme celle d'un `Trunc` (numérotée après celles de la
question, avec les Truncs, dans leur ordre), à son score : BM25F sur les champs avec leurs poids
(`[ (title, 2.); (notes, 1.) ]`), une `Money` de 6 chiffres ; `-1` pour aucun score. BM25 est le classement des
moteurs de recherche (un mot pèse plus quand il est rare parmi les choses et fréquent dans la chose, moins dans un long
texte), BM25F son extension à plusieurs champs. La requête : des mots, qui doivent tous correspondre ;
`"une phrase"` ; `a OR b` ; `-mot` (les choses qui le contiennent écartées) ; `mot*` (un préfixe) ; `mot~`, `mot~1`, `mot~2` (un mot à 1 ou 2
modifications près ; `~` seul : 0 pour 1 ou 2 lettres, 1 de 3 à 5, 2 à partir de 6). Un Match est en haut de
`items` ; le reste de la question joint x comme le fait tout pattern, si bien que `sort` par s décroissant avec `limit`
donne la meilleure page (les choses parcourues dans l'ordre de leurs scores, sans trier le reste), et `after` la
suivante. Le Match d'une vue lit les entrées de la propriété dès que chaque run les tient ; les runs écrits avant la
déclaration n'en tiennent aucune jusqu'à ce qu'un merge les réécrive (`snapshot` les réécrit tous), et jusque-là le
Match analyse les faits de la propriété, avec les mêmes lignes et les mêmes scores. `snippet lang query text` donne la
fenêtre d'au plus `width` octets (200) qui tient le plus de mots trouvés, et leurs intervalles d'octets dans cette
fenêtre ; `Lang.of_name "en"` est une langue.

L'analyseur, la construction de l'index et les requêtes sont un plugin, `cepheus_search` (un **plugin** est du code
chargé dans le programme qui tourne, au moment où il sert), chargé à leur premier usage (le premier groupe qui écrit
une propriété cherchable, le premier merge de l'une d'elles, le premier Match, le premier `snippet`), si bien qu'un
programme qui ne cherche jamais n'en tient pas le code. La commande `cepheus` le porte ; un programme OCaml lie la
bibliothèque `cepheus_plugins` pour le porter comme la commande, ou `cepheus_search` et appelle
`Cepheus_search.Search.install ()` pour l'avoir dès son départ. Dans un programme qui ne l'a d'aucune de ces façons, un
groupe qui laisse une propriété cherchable est refusé (`Invalid`, qui dit pourquoi), comme le sont un Match, un
snapshot et une ouverture dont le journal en a besoin ; son client (`Cepheus_server.Client`) envoie ses Matches au
serveur, qui y répond, et cesse de suivre une base au premier groupe qui écrit une propriété cherchable (le serveur
répond à ses lectures à partir de là).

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

## Règles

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

Une règle est faite des patterns et des intervalles d'une question (`where`, `ranges`, les variables 0 à `vars - 1`) et
d'une tête : `Give pattern`, le fait qu'elle donne pour chaque réponse, ou `Never`, une contrainte ([règles](rules.md)).
`define db rules` rend les choses règles (entre 16 et 65 535, comme les propriétés) des règles, dans l'ordre donné, et
écrit en un seul groupe (`~why:"cepheus: rules"`) les nouvelles (au plus petit numéro libre) et celles dont la
définition a changé (trouvées par leur nom) ; une règle déjà définie avec la même définition n'écrit rien. Le writer
vérifie chaque règle (la range restriction : chaque variable de la tête apparaît dans le corps ; les types ; la
propriété de la tête ; erreurs `Invalid "rule NAME: …"`, [erreurs](errors.md#invalid--la-requête-est-fausse)) et dérive
dans ce groupe ce qu'elle donne sur toute la base, dans les limites du budget d'un changement ; une contrainte est
vérifiée sur toute la base. Un nom qui est celui d'une propriété est `Invalid`. Si un autre writer a pris un numéro
entre-temps, ou si un groupe écrit entre-temps a gêné le changement, `define` relit le schéma et réessaie
(`Conflict`). Dans une base sur le disque, le changement est calculé à côté du writer et revient une fois installé
([règles](rules.md#les-changements-des-règles-en-arrière-plan)) : un `write` envoyé entre-temps peut être placé avant lui.

La propriété `p` d'un pattern est l'id d'une propriété, ou `prop_var k` (un nombre négatif) pour la variable `?k` : un
autre pattern du corps, dont la propriété est une constante, a `?k` pour chose ou pour valeur. Une valeur lue sous une
propriété variable a le type de cette propriété ; une tête qui donne un fait que sa propriété ne peut pas prendre
refuse le groupe (erreurs `Invalid "rule R gives …"`). Ces règles tournent dépliées sur les faits de leurs petites
relations ([règles](rules.md#la-spécialisation-par-petites-relations)) ; les questions gardent des propriétés constantes.

Un pattern `[c, every l, m]` est la liste d'un **template** (une règle écrite une fois pour tous les membres d'une
liste) : « pour chaque valeur m de la propriété l de c », les patterns qui nomment m écrits une fois pour chaque
membre, les variables qu'eux seuls tiennent nouvelles dans chaque copie (cls-int1 et prp-key d'OWL 2 RL, les règles du
W3C pour raisonner sur des ontologies, des descriptions de classes, de propriétés et de leurs liens) ; le writer le déplie sur les faits de l, donc une écriture de l est un
changement des règles, et aucune règle ne peut donner l ([templates](rules.md#templates--des-règles-sur-des-listes)). Une tête
`[x, cepheus/same, y]` (`Schema.p_same`, la propriété système 6) fait de x et y une seule chose
([égalité](rules.md#légalité--des-classes-de-choses-égales)).

`undefine db names` retire en un seul groupe les règles de ces noms : leurs définitions retirées, et les faits qu'elles
seules dérivaient avec elles (un nom qui n'est pas une règle est ignoré).

`why v e p x` est une preuve du fait `(e, p, x)` de la vue v : `Given` pour un fait affirmé, `By` pour un fait dérivé,
avec le nom de la règle et les preuves des faits de son corps, dans l'ordre des patterns de la règle ; `None` quand le
triplet n'est pas un fait de v. Calculée à l'appel, sur la vue : rien n'est rangé au moment de l'écriture (G20).

`sources v p` liste les propriétés dont les faits peuvent donner, par les règles et de proche en proche, les faits
dérivés de la propriété `p` (`Some []` pour une propriété qu'aucune règle ne donne), ou `None` quand une règle sur le
chemin lit une propriété variable : ce qu'un lecteur qui n'a droit qu'à certains kinds (un kind regroupe sous un nom
les propriétés d'une sorte de chose) doit lire pour lire les faits dérivés de `p` sans apprendre des faits qu'il n'a
pas le droit de lire.

`rule_budget` est (base, per) : un groupe dont les changements dérivés dépassent $\mathit{base} + \mathit{per} \times \text{ses changements affirmés}$ est refusé,
`Invalid "rule NAME derived more than N facts from a group of K facts"` ; (100 000, 100) par défaut, pour chaque base du
processus. Un changement des règles ou de l'ontologie peut aussi dériver jusqu'à `change_budget` (4) fois les faits de
la base d'avant lui : au-delà, `Invalid "rule NAME derived more than N facts from a change of the rules or the ontology"`.
Les candidats que lisent les règles (chaque fait qu'énumère un pattern d'un corps, d'un Not ou d'une contrainte)
peuvent aller jusqu'à `work_budget` (10) fois ce budget : au-delà, `Invalid "rule NAME read more than N candidates of
its patterns for a group of K facts"` (ou `for a change of the rules or the ontology`), NAME étant la règle dont le
pattern a lu le dernier.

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

`Owl.setup db` déclare le vocabulaire (`owl/Type`, `owl/SubClassOf`, …, en un seul groupe) et crée owl:Thing et
owl:Nothing (`[t, owl/Builtin, "Thing"]`), une seule fois : une base qui les a les garde, et les ids sont dans le
record (la valeur de type t qu'il rend). `Owl.rl o` est la liste des règles (`owl/cax-sco`, …) : définissez-les avec
`define`. `Owl.description o v p` est la chose qui décrit la propriété p (`[d, owl/Property, Link p]`), s'il y en a
une. `all_different`, `disjoint_classes` et `disjoint_properties` donnent les opérations qui écrivent ces axiomes
n-aires (qui portent sur n choses à la fois) sous forme de leurs paires. `same v x` est la classe des choses égales à
x, par id, x compris ([x] quand aucune autre chose ne lui est égale) ; `get`, `values`, `things` et les questions
lisent une chose qu'ils nomment comme le représentant de sa classe. Le tout : [OWL 2 RL](rules.md#owl-2-rl-une-bibliothèque-de-règles).

## Le reasoner EL

```ocaml signature
module Dl : sig
  type t = { owl : Owl.t; reasoner : int; sub_class_of : int; direct_sub_class_of : int; equivalent_class : int;
             type_ : int; direct_type : int; reflexive : int; has_self : int }
  val vocabulary : (string * typ * bool * bool) list           (* the properties Dl.setup declares beside Owl's *)
  val setup : db -> (t, error) result
  val el : t -> rule
end
```

`Dl.setup db` est `Owl.setup db`, puis les propriétés du reasoner (le moteur qui calcule ce qu'implique une ontologie
OWL 2 EL) déclarées en un seul groupe (`owl/Reflexive`, `owl/HasSelf`, `dl/Reasoner`, `dl/SubClassOf`,
`dl/DirectSubClassOf`, `dl/EquivalentClass`, `dl/Type`, `dl/DirectType`), une seule fois. `Dl.el d` est la règle du
reasoner, `dl/el` : `define db [ Dl.el d ]` met le reasoner en marche (l'ontologie est classifiée, c'est-à-dire que
chaque « tout A est un B » entre ses classes est calculé, et ses individus sont réalisés, c'est-à-dire que chaque
classe de chacun est calculée, dans ce groupe ; en arrière-plan sur une base sur le disque), `undefine db [ "dl/el" ]`
l'arrête (ses faits s'en vont). Dès lors, chaque groupe tient les faits `dl/` exacts, comme les faits dérivés des
règles ; `why` de l'un d'eux donne `By { rule = "dl/el"; from }`, `from` étant un ensemble minimal de faits de
l'ontologie qui l'implique. L'écriture d'un fait `dl/` est refusée, et de même une règle qui en lit un. Le code du
reasoner est un plugin, chargé par le premier groupe qui en a besoin : un programme qui ne classifie jamais n'en tient
rien ([son code, un plugin](reasoner.md#son-code-un-plugin)). Le tout : [le reasoner EL](reasoner.md).

## Lire

```ocaml signature
val get : view -> int -> (int * value) list       (* every fact of a thing: (property, value), sorted *)
val values : view -> int -> int -> value list      (* values v thing property *)
val things : view -> int -> value -> int list      (* things v property value: the things with this value, sorted *)
exception Unreadable of string
```

`get v e` est chaque fait de la chose e, trié par propriété puis par valeur ; `[]` pour un numéro qui n'est pas une
chose. `values v e p` est les valeurs de e pour p (l'ordre n'est pas spécifié) ; `[]` si p n'est pas une propriété.
`things v p x` est les choses qui ont la valeur x pour p, dans l'ordre croissant ; pour une propriété de lien,
`things v p (Link t)` est les choses qui pointent vers t par p. Les trois lisent les runs à travers le cache : quand une
page ne peut pas être lue sur le disque ou ne se vérifie pas contre son CRC (son checksum, un nombre calculé sur ses octets), elle n'est jamais
servie, et ils lèvent `Unreadable` avec le fichier et la page.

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

Une question a `vars` variables, numérotées de 0 à `vars - 1`, et des patterns dont la chose (`e`) et la valeur (`v`)
sont une variable, une chose (`Thing n`) ou une valeur (`Val x`) ; la propriété est toujours une constante. Une
variable à la place d'une chose est un lien ; le type d'une variable est le type des propriétés avec lesquelles elle
apparaît, et doit être un seul type. Les `ranges` gardent `lo <= x <= hi` pour une variable d'un type dont le mot
d'index est la valeur (int, date, money, bool, link), lus dans l'index trié, ou d'un float, ses bornes des floats et
chaque candidat vérifié dans le totalOrder de IEEE 754 (l'ordre de `sort` : `-0.` avant `0.`, NaN après l'infini) ;
plusieurs intervalles sur une même variable s'intersectent.

`find v q` rend chaque binding (une valeur pour chaque variable) qui fait de chaque pattern un fait de la vue, chacun une
fois (G11), comme des tableaux indexés par variable ; leur ordre n'est pas spécifié. Une constante que la vue n'a jamais
vue (un texte jamais écrit), ou un pattern sans variable qui n'est pas un fait, rend la réponse vide. Avec `vars = 0`,
une question est un test par oui ou non : `[ [||] ]` si ses patterns sont des faits, `[]` sinon.

`fold v q ~init ~step ~merge` replie les bindings sans construire de valeurs : `step acc w` reçoit dans `w` les mots
d'index d'un binding (les numéros de chose pour les liens, la valeur pour les entiers, les dates et money, 0 ou 1 pour
les booléens, les numéros du dictionnaire pour les textes et les flottants), dans un buffer qu'il réutilise, donc `step`
ne doit pas garder `w`. Quand la première variable a 20 000 candidats ou plus (`Query.parallel_min`), la question
tourne sur jusqu'à `Query.domains` domains (des fils d'exécution d'OCaml en parallèle ; le nombre recommandé pour la
machine, au plus 8) : les candidats sont coupés en slices (des tranches), chaque slice repliée à partir de son propre
`init ()`, et les résultats des slices joints par `merge` dans l'ordre des slices, si bien que le résultat ne dépend pas
du nombre de domains ; `step` peut tourner sur plusieurs domains à la fois et ne doit toucher que son accumulateur. Sous
le seuil, `init` est appelé une fois et `merge` jamais. Les domains à côté de celui de l'appelant viennent des helpers
du processus (`Pool` : les cœurs moins un, garés entre deux questions) : une question qui n'en trouve aucun de libre
tourne sur moins de domains, le sien au moins.

`~timeout:s` donne `s` secondes à la question (aucune limite par défaut) : au-delà, `find`, `fold` et `ask` rendent
`Error (Timeout m)`, `m` nommant le temps, en quelques millisecondes (l'horloge est lue tous les 1 024 candidats de
chaque domain) ; un timeout de 0 ou moins lève `Invalid_argument`. À travers le serveur, le `question_timeout` du
serveur borne en plus chaque question ([le serveur](server.md#clustertoml)).

`decode v q x w` est la valeur de la variable `x` de `q` dont le mot d'index est `w` : la valeur que donnerait `find`,
un `Text` pour le numéro du dictionnaire d'une variable texte, un `Float` pour celui d'un flottant, un `Link` pour une
chose, `Int`, `Date`, `Money` ou `Bool` pour les autres ; le type vient de la question, comme pour `find`. Un fold dont
les clés sont des mots donne leurs textes à ses clés une fois chacune, à la fin (ou dans `step`, avec un coût par
binding : une lecture du dictionnaire et une chaîne). Il lit la vue que le fold a lue ; il lève `Invalid_argument` pour
une variable hors de la question ou une question que `fold` refuse, et `Unreadable` quand la page du texte ne peut pas
être lue.

Erreurs des deux : `Invalid` (une propriété inconnue, une variable hors des bornes, dans aucun pattern ou de deux types,
une constante du mauvais type, un intervalle sur une variable texte, l'intervalle d'un float avec des bornes d'un autre
type) et `Damaged` (une page qui ne peut pas
être lue ou ne se vérifie pas).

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

Une somme par ville avec `fold`, dont la clé est le mot d'index de la ville, et les textes des villes donnés par
`decode` une fois chacun :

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

Comment on répond à une question, et ce que cela coûte : [architecture](architecture.md#questions),
[théorie](theory.md#4-generic-join).

## Des questions avec des opérateurs, un ordre et des pages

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

Ses noms sont dans le module `Question`, pour que `open Cepheus` n'apporte que `Question` et `ask` à côté des noms
qu'il apportait déjà (le `Not` ou le `Pattern` propre d'un programme reste le sien) ; `Question.[ ... ]` l'ouvre pour
une liste d'items. `ask v q` répond à une question qui a `Not`, `Or`, `In`, `Prefix`, `Less`, `Less_or_equal` et
`Optional` à côté de ses patterns et de ses intervalles, et rend ses lignes triées, coupées et découpées en pages : le
même sens et les mêmes bornes que depuis Cesia ([Not, Or et In](cesia.md#not-or-et-in),
[Prefix](cesia.md#prefix--le-début-dun-texte), [pages](cesia.md#sort-limit-et-after--des-pages),
[Less et Optional](cesia.md#less-lessorequal-et-optional)). `Less (x, y)` garde $x < y$ et `Less_or_equal (x, y)`
$x \le y$, deux variables d'un même type (pas des bools), dans l'ordre de `sort`. `Optional p` donne, pour chaque
ligne des autres éléments, une ligne pour chaque valeur de `p` (sa chose une variable qu'un pattern lie, ou un
`Thing` ; sa valeur une variable dans aucun autre élément), ou une ligne dont la cellule est `Value.missing`
(`Link min_int`, un id qu'aucune chose n'a : une valeur des lignes seulement, jamais d'un fait ; `Value.is_missing` la
reconnaît) ; une cellule absente se range après toute valeur, dans les deux sens, et une ligne `after` peut la tenir.
`give` nomme les variables de chaque ligne (vide : chaque variable de la
question) ; le `col` d'une clé est une colonne de `give` ; `limit` 0 rend toutes les lignes ; `after` est une ligne des
colonnes de `give`. `find` et `query` ne changent pas : une question de patterns et d'intervalles, avec chaque
variable donnée, a les lignes que rend `find`.

`Trunc (y, x, unit, zone)` fait de la variable `y` l'instant où commence l'unité de la date `x` dans l'heure locale du
fuseau (de `"second"` à `"millennium"` ; un fuseau IANA, comme `"Europe/Paris"`, ou `"UTC"`) : une variable calculée à
partir de `x` à mesure que chaque ligne est donnée, comme le `BIND` de SPARQL, numérotée après celles de la question
(le i-ième `Trunc` donne `vars + i`), en haut de `items` seulement, pour `give` et `sort`
([les rapports](cesia.md#les-rapports--avg-countx-values-quantile-variance-stddev-trunc)). Par le serveur, le même
élément, et les agrégats des rapports dans un select `Group` (`Avg`, `Distinct` pour `Count(x)`, `Values`,
`Quantile`, `Variance`, `Stddev` : [le protocole](server.md#le-protocole)). Les fenêtres et `Each` sont aussi celles
d'un select, sur un `Give` ou un `Group` : `Wire.Over (Give [| ... |], each, [| Running (Sum 2, 0); Rank (1, false);
Prev (1, 1) |])`, leurs colonnes celles de la réponse, comme le sont les clés de `Sort`, répondues par `Answer.answer`
au serveur et dans un programme qui lit en local ([les fenêtres](cesia.md#les-fenêtres--running-rank-prev-each)) ;
`ask` donne les lignes d'une question seules, comme il n'a pas d'agrégats.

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

`Less` et `Optional` : les factures payées après leur échéance, et chaque client avec son téléphone ou sans :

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

`Trunc` : le mois de chaque vente à Paris (une date s'affiche en millisecondes depuis 1970 : février à Paris commence
à 1801436400000, 23 h UTC le 31 janvier), les ventes triées par leurs dates :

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

## Le cache

`set_cache bytes` fixe combien d'octets de pages de runs le processus garde en mémoire, pour toutes ses bases à la fois
(au moins 16 pages de 16 KiB). Par défaut : 1 GiB, ou un huitième de la mémoire que le processus peut prendre quand
c'est moins (le plus petit `memory.max` de ses control groups, les groupes de contrôle du noyau qui bornent un
conteneur ou un scope systemd, et la mémoire de la machine), décidé quand la première page demande de la place, jamais
au démarrage : 384 MiB dans un conteneur de 3 GB. Il prend effet à mesure que les pages arrivent (un cache plus petit
évince à mesure que les pages suivantes sont lues) et à l'ouverture suivante (un run qui tient dans le cache est lu et
vérifié en entier à l'ouverture ; un plus grand, ses tables à l'ouverture et ses autres pages selon les besoins des
questions).
[opérations](operations.md#la-mémoire).

## RDF (la bibliothèque `cepheus_rdf`)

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

`read` donne les quads d'un fichier un à un, en mémoire bornée (JSON-LD lu en entier) ; `load` les écrit dans une base
par groupes, de façon reprenable, un fichier chargé deux fois ne changeant rien ; `dump` réécrit une vue. Les fonctions
`_via` font la même chose sur un backend : une base de ce process (`backend db`), ou celle d'un serveur (les écritures
par une connexion, les lectures dans la copie suivie du process : `cepheus load DB FICHIER --config`). L'exemple et
chaque règle du mapping : [RDF et ontologies](rdf.md).

## Opérations

| fonction | ce qu'elle fait |
|---|---|
| `snapshot : db -> (unit, error) result` | fait un merge maintenant : le delta (les changements depuis le dernier merge) et chaque run en un seul run, une seule base, la plus rapide à lire, pour que l'ouverture suivante ne rejoue rien ; il attend d'abord un merge en cours. Rien à faire s'il y a un seul run et qu'aucun groupe n'est venu depuis le dernier merge. Erreurs : `Io`, `Damaged` (une page d'un run), l'erreur qui a arrêté la base, `Closed` ; sur un fork, `Invalid "a fork has no files"` |
| `compact : db -> (unit, error) result` | `expire`, puis le compactage des effacements notés ([effacer](#effacer--le-droit-à-loubli)) : un nouveau segment, un merge complet dont le dictionnaire laisse les textes que seuls des faits effacés tenaient, les segments plus anciens réécrits sans leurs changements. Un `snapshot` avec des effacements notés fait de même. Erreurs : celles de `snapshot`, et `Damaged` pour un segment qui ne se vérifie pas |
| `erasures : db -> int` | les effacements notés et pas encore compactés |
| `verify : string -> (int, error) result` | lit tout le journal d'une base fermée depuis son premier segment et vérifie chaque frame, chaque trailer et chaque numéro de groupe : le nombre de groupes, ou `Damaged` qui nomme le premier défaut, ou `Io`. Il ne prend pas le lock : ne le lancez jamais sur une base ouverte. Les fichiers de run ne sont pas lus (ils sont vérifiés à chaque ouverture, et sont des caches du journal) |
| `notes : db -> string list` | ce que la dernière ouverture a mis de côté : `"snapshot <name> set aside: <reason>"` pour chaque fichier de run qui ne s'est pas vérifié, ou qui est d'un format plus ancien (`<name>.snap` : le journal est rejoué) ; `[]` pour un fork |

## Threads et domains

Une vue peut être lue depuis n'importe quel thread et n'importe quel domain en même temps, sans lock. `write` peut être
appelé depuis n'importe quel thread de n'importe quel domain : le writer et le syncer (le thread qui fait les fsyncs du
journal) sont deux threads d'un domain des writers, où ne tourne le travail d'aucun appelant (les bases du processus en
partagent autant que de cœurs, `Writers.writers`), l'appelant attend sur sa propre condition variable. Le `write` d'un fork prend le
mutex du fork, donc on peut écrire dans un même fork depuis plusieurs threads. Le `step` et l'`init` de `fold` peuvent
tourner sur d'autres domains.
