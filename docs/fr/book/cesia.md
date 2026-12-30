# Cepheus depuis Cesia

Ce chapitre est pour les programmeurs qui écrivent en [Cesia](https://github.com/www-celestial/cesia-lang) : comment un
programme Cesia atteint une base Cepheus, y écrit, la lit et lui pose des questions, ce que donne chaque appel, ce qu'il
coûte, et ce qu'il garantit. Les exemples ci-dessous tournent tels qu'ils sont écrits, contre un vrai serveur, à
chaque passage des tests (`test/cesia.sh`) : ce qui suit chacun est ce qu'il a affiché.

Un programme Cesia atteint une base par un serveur, `cepheus serve`
([serveur](server.md)). Il y a une seule façon : `cepheus.Connect`. Sur la machine du serveur, le même appel lit dans la
propre mémoire du programme ; ailleurs, il va au serveur par TLS. Le code du programme est le même aux deux endroits.

## Le package

Le client est un **package natif** de Cesia (un package : du code groupé sous un nom) : du code Cesia
(`cesia/cepheus/cepheus.ce`, les fonctions documentées ci-dessous) au-dessus d'un **moteur**, de l'OCaml compilé en
code machine (`cesia/native/`) : le propre lecteur de Cepheus, son moteur de questions (Generic Join) et son client du
protocole, dans un seul fichier que Cesia charge au premier appel du package. Un package natif est la façon dont Cesia
fait tourner de l'OCaml qui vient d'un autre projet : le moteur est compilé une fois contre l'interface native de
Cesia, `Cesia_v1`, dont la définition ne change jamais une fois publiée, si bien que le même fichier se charge dans
chaque Cesia ultérieur construit avec le même OCaml (le livre de Cesia, chapitre « Native packages »).

Un programme prend le package comme dépendance et le nomme dans son `use` :

```toml
# cesia.toml of the program
[deps.cepheus]
from = "github.com/www-celestial/cepheus"
version = "v0.2.0"
take = ["cesia/cepheus"]
```

```text
use deps/www-celestial/cepheus/cesia/cepheus
```

Le moteur est le fichier `native/cepheus-TAG.cmxs` du package, où `TAG` est ce que donne `cesia.Native()`, comme
`1-ocaml5.5.0-linux-x86_64` : la version de l'interface native, l'OCaml qui a construit ce Cesia, et le système.
Comme chaque fichier de `deps/`, il ne se charge que tel que `cesia.lock` dit qu'il a été installé (son empreinte
BLAKE2). `cesia pkg add github.com/www-celestial/cepheus@v0.2.0 cesia/cepheus` le va chercher avec le package : chaque
release de Cepheus contient le moteur compilé pour les releases de Cesia, et `cepheus-engines.txt`, l'empreinte de
chacun, que garde le lock file (l'adresse est `[native] engines` du `cesia.toml` de Cepheus). Un Cesia compilé depuis
ses sources a un OCaml à lui, si bien que la release n'a pas de moteur pour lui : `cesia pkg` le dit, et le moteur
compilé contre ce Cesia ([le démarrage rapide](quickstart.md#3-un-projet-pour-le-programme)), mis là où il le dit, est
gardé par le `cesia pkg install` suivant, avec son empreinte.

**La permission.** Un moteur est du code machine qui tourne avec les droits du programme : les permissions de Cesia
s'arrêtent à sa porte ; le faire tourner demande donc la confiance `native=cepheus` (le label de la dépendance), comme
une bibliothèque C demande `ffi=` :

```text
cesia run --allow native=cepheus,env shop.ce
```

`env` est pour `sys.Env`, dont se servent les exemples pour lire l'adresse et le token (la suite d'octets secrète qu'un
programme présente pour prouver ses droits). Le package demande à Cesia la permission de lire le fichier de certificat
qu'on lui donne (`ca`) ; il ne peut pas demander `net=`, que l'interface native de Cesia n'offre pas : avec
`native=cepheus`, le programme peut atteindre n'importe quel serveur.

**Démarrage.** Rien du moteur ne se charge avant le premier appel du package : un programme qui utilise le package ne
paie à son démarrage que la lecture du code Cesia du package, comme pour tout package, et le démarrage de Cesia lui-même
ne change pas. Le premier appel charge le moteur : la vérification de son empreinte,
l'édition de liens dynamique du moteur et des bibliothèques d'OpenSSL, une fois par processus.

## Connect

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/date
use std/fiber
use std/io
use std/result
use std/sys

Client = cepheus.Kind("client", {Name: cepheus.Text(), City: cepheus.Text(), Email: cepheus.Text(unique = true)})
Invoice = cepheus.Kind("invoice", {Client: cepheus.Link(), Total: cepheus.Money(2), Status: cepheus.Text()})

db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Client, Invoice], token = sys.Env("CEPHEUS_TOKEN")))
io.Print(cepheus.Get(Client, 1, db))
```

```text
Ok(missing)
```

`cepheus.Connect(url, kinds, token = missing, ca = missing, migrations = [], read = missing)` donne un `Ok` de la
base, à passer à chaque autre appel, ou un `Err` (`migrations` : [changer ses
données](#changer-ses-données--rename-migrate-drop-alter) ; `read` : [des lectures sur n'importe quel
membre](#des-lectures-sur-nimporte-quel-membre-dun-cluster-raft)). Ici le programme lit l'adresse dans `CEPHEUS_URL`, comme le fait un programme configuré par son
environnement ; écrite en entier, elle est :

```text
cepheus://srv1:7400/shop                     the database shop of the server srv1, port 7400 (the default)
cepheus://localhost:7400/shop?socket=DIR     the Unix socket in DIR instead of /run/cepheus
cepheus://srv1:7400,srv2:7400/shop           a primary and its replica: the one that takes writes, followed
```

Ce que fait `Connect`, dans l'ordre :

1. **Local ou distant.** Un **Unix-domain socket** est un canal entre deux programmes d'une même machine, nommé par un
   chemin : il ne peut pas traverser les machines, donc un programme qui atteint le serveur par l'un d'eux est sur la
   machine du serveur. Si l'URL nomme un dossier de socket (`?socket=`), le package se connecte par
   `DIR/.s.cepheus.PORT` ; sinon, si `/run/cepheus/.s.cepheus.PORT` existe et que l'hôte est une adresse de cette
   machine (le package le vérifie en y attachant un socket UDP, ce que seule une adresse locale permet), par celui-là ;
   sinon par TCP avec **TLS 1.3**, le chiffrement de la connexion, qui demande `ca`, le fichier de la certificate
   authority du cluster (l'autorité qui signe ses certificats), pour vérifier que le serveur est bien celui du cluster
   (`cepheus cluster init` le crée).
2. **Le token.** Le programme montre son token, un secret créé par `cepheus token add NAME --database shop=write` ; le
   serveur répond avec les droits de ce token sur chaque base : `read` ou `write` (G16).
3. **Les kinds.** Les propriétés des kinds que donne le programme et qui manquent à la base sont déclarées en un seul
   groupe ; une propriété déjà déclarée avec un autre type est un `Err` de Code `"invalid"`.
4. **Les lectures locales.** Sur la machine du serveur, le package **suit** ensuite la base : le serveur lui passe les
   fichiers de la base, déjà ouverts, puis chaque groupe qu'il écrit, qu'un domain du package (une unité de
   parallélisme d'OCaml, un thread système à lui) applique à un état dans la mémoire du programme. À partir de là, `Get`
   et `Find` lisent cet état, sans round trip (l'aller-retour d'une requête et de sa réponse) jusqu'au serveur
   ([lectures locales](#lectures-locales)).

`Connect` attend dans sa propre fiber : son travail au serveur (le handshake, la poignée de main qui ouvre la
connexion ; les déclarations, qui sont une écriture ; et les Opens) tourne sur un domain du package pendant que les
autres fibers du programme tournent. Un pair qui prend la connexion et ne répond pas (un serveur bloqué, un autre
programme sur le port) est abandonné après 5 s pour le handshake (connexion, TLS, Hello), avec un `Err` de Code
`"unreachable"` ([limites](limits.md#le-serveur)).

Une seule connexion sert toutes les fibers du programme (une **fiber** est l'un des threads légers de Cesia : beaucoup
tournent sur un seul cœur, chacune attendant sans retenir les autres) : voir
[beaucoup de fibers, une seule connexion](#beaucoup-de-fibers-une-seule-connexion).
`cepheus.Close(db)` la termine ; tout appel sur elle ensuite donne un `Err` de Code `"closed"`.

### Plusieurs serveurs : le failover

Un cluster garde ses bases sur plusieurs serveurs : un primary et sa replica, ou un cluster Raft de trois
([serveur](server.md#une-replica)). Donnez à `Connect` l'adresse de chaque serveur, séparées par des virgules (16 au
plus), comme la libpq de PostgreSQL prend plusieurs hôtes :

```text
cepheus://srv1:7400,srv2:7400/shop               a primary and its replica
cepheus://srv1:7400,srv2:7400,srv3:7400/shop     a Raft cluster of three
```

`Connect` les essaie dans l'ordre et garde le serveur qui **prend les écritures** : le primary, ou le leader
(`target_session_attrs=read-write` de la libpq). Chaque serveur dit dans son handshake s'il prend les écritures, où
elles vont sinon, et où sont les autres serveurs du cluster : le package va où on le lui dit. Chaque adresse est jointe
comme une adresse seule : en TLS avec `ca`, ou par le socket Unix du serveur quand le serveur est sur cette machine.

Quand ce serveur disparaît (tué, sa machine perdue), ou répond qu'il ne prend plus les écritures, le package trouve
celui qui les prend, par les mêmes tours (après 10 ms, puis un délai deux fois plus long à chaque fois, jusqu'à 1 s ;
50 ms dans un cluster Raft), et y envoie chaque requête sans réponse. Le programme voit des appels qui prennent plus de
temps, puis répondent comme d'habitude :

- **Une écriture est appliquée une fois.** Renvoyée avec sa session et son serial, elle reçoit sa première réponse si
  l'ancien serveur l'avait confirmée (G14).
- **Une lecture voit chaque écriture confirmée avant elle** (G15) : les lectures vont au serveur qui prend les
  écritures. Un `Watch` est redemandé à partir du groupe de son dernier message.
- **Dans un cluster Raft**, un nouveau leader prend la suite environ une seconde après la mort de l'ancien. **Avec une
  paire**, la replica prend les écritures une fois promue, à la main (`cepheus promote` :
  [pourquoi](server.md#une-replica)) ; les appels attendent jusque-là. La copie d'une paire est asynchrone : lors d'une
  promotion forcée, les écritures que le primary a confirmées après le groupe le plus récent de la replica sont
  perdues ; un cluster Raft n'en perd aucune.
- Après 30 s sans serveur qui prend les écritures, chaque appel en cours reçoit `unreachable` : une écriture parmi eux a
  été appliquée une fois ou pas du tout.

Avec une seule adresse, `Connect` se connecte là, quel que soit le serveur : sur une replica, les lectures y sont
servies et les écritures reçoivent `read_only`, comme avant.

Le même programme tourne sur un serveur ou sur plusieurs ; seule l'adresse change (avec les `use` du premier exemple) :

```cesia norun
use std/value

Ticket = cepheus.Kind("ticket", {Seat: cepheus.Int(unique = true)})

(* cepheus://srv1:7400,srv2:7400,srv3:7400/shop with ca, or a single server *)
shop = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Ticket], token = sys.Env("CEPHEUS_TOKEN"), ca = sys.Env("CEPHEUS_CA")))
sold = 0
for k in 1..50
  if result.IsOk(cepheus.Insert(Ticket, {Seat: k}, shop))
    sold += 1
  end
end
seats = result.Unwrap(cepheus.Find(1, (t) -> {Where: [[t, Ticket.Seat, 7]], Give: {T: t}}, shop))
io.Print(sold, "tickets sold, seat 7 sold once:", value.Len(seats) == 1)
```

```text
50 tickets sold, seat 7 sold once: true
```

`test/cesia.sh` fait tourner un tel programme à travers un leader tué (kill -9) et à travers un primary tué et sa
replica promue : chaque écriture répondue `Ok` est dans la base une fois, chaque fichier mis se relit en entier.

### Des lectures sur n'importe quel membre d'un cluster Raft

Par défaut, une connexion lit là où elle écrit, sur le leader. `read = "follower"` dans `Connect` (ou `?read=follower`
dans l'URL, `&` entre lui et `socket=`) répartit les lectures sur les membres d'un cluster Raft : la connexion va à la
première adresse qui répond, quel que soit son rôle, et chaque lecture là-bas attend que ce membre tienne chaque
écriture commitée avant le début de la lecture (il demande au leader son index de commit, ReadIndex : [le
serveur](server.md#les-lectures-et-ce-que-voit-un-programme)). Une lecture est donc **linearizable** sur un follower
comme sur le leader : elle voit chaque écriture confirmée avant elle, par ce programme ou un autre. Elle coûte un
message vers le leader et retour par lecture, au lieu du travail du leader.

```text
cepheus://srv1:7400,srv2:7400,srv3:7400/shop?read=follower     reads at srv1 (the first that answers), writes at the leader
cepheus.Connect(url, [Ticket], token = t, ca = c, read = "follower")      the same, the URL without ?read
```

Une écriture sur une telle connexion va au leader, et la connexion avec elle, lectures comprises : gardez une
connexion pour les lectures et une pour les écritures quand les lectures sont nombreuses. `read = "leader"` (ou rien)
lit sur le leader ; toute autre valeur est un `Err` de Code `"invalid"`. Un serveur seul, ou un primary et sa replica,
lisent là où ils ont toujours lu. Les lectures d'une base en mémoire restent sur le leader, qui seul la tient.

### Les membres d'un cluster : ClusterAdd, ClusterRemove, ClusterStatus

Un programme dont le token est un token admin qui lit la base à laquelle il se connecte (`cepheus token add ops
--database shop=read --admin` : un token admin seul n'a aucun droit sur une base, donc `Connect` le refuse, et un
token de données seul est `"denied"` ici) change les membres d'un cluster Raft comme le fait `cepheus cluster
add|remove|status` ([le serveur](server.md#des-membres-changés-pendant-quil-tourne)), un serveur à la fois ; le leader
fait chaque changement, et la connexion y va :

- `cepheus.ClusterAdd(address, db)` : le serveur à `address` (son port peer, `host:port`), préparé par `cepheus
  cluster join`, entre comme learner, prend une copie des bases et le log, et devient votant de lui-même une fois qu'il
  a rattrapé. Un `Ok` d'une map (`member`, `address`, `clients`, `role`, `raft.index`) une fois le changement
  commité, ou un `Err` : Code `"exists"`, `"busy"` (un autre changement n'est pas encore commité), `"unreachable"`,
  `"version"` (un serveur ou un membre d'un protocole peer plus ancien), `"invalid"` (un serveur qui n'attend pas
  d'entrer), `"denied"` (pas de token admin).
- `cepheus.ClusterRemove(name, db)` : le membre `name` s'en va, le leader aussi (il passe la direction). Un `Ok` d'une
  map une fois commité, ou un `Err` : `"unknown"`, `"busy"`, `"invalid"` (le dernier votant).
- `cepheus.ClusterStatus(db)` : les membres tels que les voit le serveur connecté, un `Ok` d'une map :
  `cluster.leader`, `cluster.voters`, `cluster.learners`, `cluster.change`, et une clé `member.NOM` par membre
  (`"voter, leader, peer 10.0.1.11:7401, clients 10.0.1.11:7400"`).

```text
cepheus.ClusterAdd("10.0.4.11:7401", db)    an Ok of member srv4, role "learner (a voter once it caught up)", raft.index
cepheus.ClusterStatus(db)                   an Ok of cluster.leader srv1, ..., member.srv4 "voter, peer 10.0.4.11:7401, ..."
cepheus.ClusterRemove("srv1", db)           an Ok of member srv1, removed "true", raft.index
```

Sur un serveur qui n'est membre d'aucun cluster Raft, chacun donne un `Err` de Code `"invalid"`.

Le même token liste les bases du serveur, ouvertes et fermées, comme le fait `cepheus db list details` :
`cepheus.ListDatabases(db)` donne un `Ok` d'une map de quatre clés par base, `db.NOM.state` (`"open"` ou
`"closed"`), `db.NOM.last_use` (une heure ISO), `db.NOM.size` (ses octets sur le disque) et `db.NOM.last_backup` (une
heure ISO, ou `"never"`) ; une fork, qui n'est pas un serveur, est refusée (`"invalid"`).

## Les kinds, et les valeurs qu'ils tiennent

Cepheus garde des **faits** : un fait est un triplet *(chose, propriété, valeur)*, « la facture 70021 a le statut
impayé ». Une **chose** est un numéro, son identifiant ; une **propriété** a un nom, un type, et dit si une chose peut
en avoir plusieurs valeurs (`many`) et si deux choses peuvent partager une valeur (`unique`). C'est le modèle
entity–attribute–value ([concepts](concepts.md)).

Un **kind** regroupe sous des noms de champs les propriétés d'une sorte de chose. `cepheus.Kind(name, fields)` en
déclare un : un nom fait de lettres minuscules, de chiffres, de `_` et de `-`, et une map de champs, chacun un type. Sa
propriété dans la base est le nom du kind, une barre oblique et celui du champ : `client/City`. La valeur qu'il donne est
une map de ses champs, chacun une propriété à nommer dans les questions et dans `Write` (`Client.City`), et le champ
`kind`, que le package garde pour lui :

| Type | Les valeurs de la propriété | En Cesia | Exemple |
|---|---|---|---|
| `cepheus.Text()` | un texte UTF-8 | un Text | `"Lyon"` |
| `cepheus.Int()` | un nombre entier de 63 bits | un Int | `42` |
| `cepheus.Float()` | un flottant de 64 bits (IEEE 754) | un Float (un Int est accepté aussi) | `2.5` |
| `cepheus.Bool()` | vrai ou faux | un Bool | `true` |
| `cepheus.Date()` | un instant en UTC, gardé en millisecondes depuis 1970 | un nombre de secondes depuis 1970, comme le donne `sys.Now()`, sous $4{,}6 \times 10^{15}$ dans les deux sens (146 millions d'années : ses millisecondes tiennent dans un Int) ; relu comme un Float | `1794268800.25` |
| `cepheus.Money(scale)` | un décimal exact de `scale` chiffres après la virgule (0 à 18), gardé en unités mineures | un nombre (Int ou Float), arrondi à l'échelle, dont les unités mineures tiennent dans un Int ; relu comme un Float | `1200.5` |
| `cepheus.Link()` | une autre chose de la base | son identifiant, un Int | `65536` |

Chacun prend `unique = false` et `many = false`. Money est exact dans la base (un entier d'unités mineures, donc les
sommes y sont exactes, `Sum` compris) et un Float en Cesia : un montant d'au plus 15 chiffres significatifs, comme
1 234 567 890 123,45, écrit puis relu, donne les mêmes unités mineures (un flottant de 64 bits en est à moins d'une
demi-unité) ; au-delà, ses derniers chiffres s'arrondissent.

`cepheus.Link(to = "client")` est un lien qui **nomme un kind**, la **foreign key** (la clé étrangère) de SQL
(`REFERENCES client`) : la chose vers laquelle il pointe doit être un client, c'est-à-dire avoir un fait du kind client
qu'une écriture lui a donné (une valeur d'un de ses champs ; un fait que seule une règle donne ne fait d'aucune chose un
client), vérifié par le serveur à chaque écriture sur l'état d'après le groupe, si bien qu'un client fait dans le même
groupe compte. `to` prend le nom du kind, un Text, pour qu'un kind puisse pointer vers lui-même (le parent d'une
catégorie, le chef d'un employé) et deux kinds l'un vers l'autre. `onDelete` dit ce que fait le lien quand sa chose
cesse d'être un client : `"refuse"` (par défaut) refuse le groupe qui la laisserait ainsi, `"cascade"` supprime aussi
la chose qui pointe, `"clear"` retire le lien ([supprimer une chose](#supprimer-une-chose)). Un `Link()` sans `to`
prend l'id de n'importe quelle chose, comme avant.

`outside = true` dans `Connect` (et `Fork`) permet à chaque `Link()` sans `to` de ses sortes de tenir l'id d'une chose
d'**une autre base** : la base d'une entreprise nomme les comptes et l'entreprise gardés dans celle de la plateforme (le
fait `[p cepheus/outside true]` sur la propriété, protocole 15). Sans lui, un id que cette base n'a jamais donné est
refusé (`no thing #70001 to link to`) ; un lien avec `to` reste aux choses de cette base. L'id nomme une chose qui vit
ailleurs : cette base n'en a aucun fait.

`cepheus.Date(within = "Client")` range un champ **dans un autre** champ de sa kind : un **index de deux champs**, comme
le `CREATE INDEX ON invoice (client, date)` de SQL. La base garde, pour chaque valeur de `Client`, ses choses dans
l'ordre de leur `Date`, de sorte que « les 3 dernières factures de chaque client » (`Each: [c]`, `Limit: 3`,
`Sort: [cepheus.Desc(d)]`) lit 3 lignes par client, et qu'une page des factures d'un client par date (`Sort`, `Limit`,
`After`) lit sa page, pas les dates de toutes les factures
([tutoriel 15](tutorials.md#15-les-dernières-factures-de-chaque-client-lues-dans-un-index-de-deux-champs)). `within`
nomme un autre champ de la kind par son nom dans la map de la kind, tous deux d'une seule valeur (pas `many = true`) ;
`Int`, `Bool`, `Date`, `Money` et `Link` le prennent, dont les valeurs gardent leur ordre dans l'index ; `Text` et
`Float` non. `Connect` (et `Fork`) le déclare avec la kind, dans le même groupe : une base qui a déjà les champs reçoit
l'index, que ses questions lisent dès que ses runs sont de nouveau fusionnés (le serveur fusionne au fil des écritures ;
jusque-là, sans lui, les mêmes lignes). Un champ déjà rangé dans un autre champ, au `Connect`, est un `Err` (un
changement est une migration). Une écriture de l'un des deux champs coûte 0,5 à 0,9 µs de plus par fait ; une écriture
des autres champs de la kind, rien.

`cepheus.Text(search = "en")` rend un champ de texte **cherchable** dans une langue : `"fr"`, `"en"`, ou `"simple"` (ni
stemmer ni stop word : pour des noms, des codes ; un stemmer ramène les formes d'un mot à leur racine, « delays » à
« delay », et les stop words sont les mots trop courants pour qu'on les cherche, comme « the »). La base garde un
**inverted index** de ses mots (un index inversé : pour chaque mot, les choses dont les valeurs le tiennent), que lit
`Match` ([Match](#match--une-recherche-classée)). `Connect` (et `Fork`) le déclare avec la kind, dans le même groupe ;
une base qui a déjà le champ reçoit l'index à son prochain merge complet, et jusque-là `Match` lit les valeurs du champ,
avec les mêmes lignes. Un champ déjà cherchable dans une autre langue, au `Connect`, est un `Err` (un changement est une
migration).

## Insert, Get, Update

```cesia norun
ada = result.Unwrap(cepheus.Insert(Client, {Name: "Ada Martin", City: "Lyon", Email: "ada@example.com"}, db, by = 7, why = "signup"))
io.Print(ada)
io.Print(cepheus.Get(Client, ada, db))
```

```text
65586
Ok({Name: "Ada Martin", City: "Lyon", Email: "ada@example.com"})
```

- `cepheus.Insert(kind, fields, db, by = 0, why = "")` : une nouvelle chose avec ces champs, en un seul **groupe** (une
  écriture de plusieurs faits, tout ou rien, gardée pour toujours dans l'historique avec `by`, le numéro de qui a
  écrit, et `why`) : un `Ok` de son identifiant. Un champ laissé de côté n'a pas de fait ; un champ à valeurs `many`
  prend une liste.
- `cepheus.Get(kind, id, db)` : un `Ok` de la map des champs de ce kind pour la chose, `missing` pour un champ dont elle
  n'a pas de valeur, une liste pour un champ à valeurs `many` (vide quand elle n'en a pas) ; un `Ok` de `missing` quand
  la chose n'a aucun des faits du kind (comme l'a montré le premier exemple).
- `cepheus.Update(kind, id, fields, db, by = 0, why = "")` : de nouvelles valeurs pour ces champs, en un seul groupe,
  chacune remplaçant la valeur du champ (une propriété à une seule valeur en garde une) : un `Ok` du numéro du groupe.
  Un champ à valeurs `many` change avec `Write` (`Add` et `Retract`), pour que ce qu'il ajoute et ce qu'il retire
  soient écrits en toutes lettres.

Comme partout en Cesia, la base vient en dernier : `db then cepheus.Get(Client, ada)` lit la même chose.

```cesia norun
for total in [1200, 80.5]
  result.Unwrap(cepheus.Insert(Invoice, {Client: ada, Total: total, Status: "unpaid"}, db))
end
bo = result.Unwrap(cepheus.Insert(Client, {Name: "Bo Lind", City: "Paris", Email: "bo@example.com"}, db))
result.Unwrap(cepheus.Insert(Invoice, {Client: bo, Total: 10, Status: "paid"}, db))
io.Print(cepheus.Update(Client, bo, {City: "Lyon"}, db))
io.Print(cepheus.Get(Client, bo, db))
io.Print(cepheus.Insert(Client, {Name: "Eve", Email: "ada@example.com"}, db))
```

```text
Ok(59)
Ok({Name: "Bo Lind", City: "Lyon", Email: "bo@example.com"})
Err({Kind: "cepheus", Code: "unique", Message: "client/Email \"ada@example.com\" is taken"})
```

## Write : des groupes de faits, tout ou rien

`cepheus.Write(ops, db, by = 0, why = "")` écrit un groupe d'opérations, tout ou rien : un `Ok` de `{Group, Things}`,
le numéro du groupe et les identifiants des choses qu'il a créées, ou un `Err` et rien d'écrit.

- `cepheus.Add(thing, property, value)` : le fait ajouté ; sur une propriété à une seule valeur, il remplace l'ancienne.
- `cepheus.Retract(thing, property, value)` : le fait retiré.
- `cepheus.Expect(thing, property, value)` : le groupe est refusé avec le Code `"conflict"` sauf si le fait tient avant
  lui ; `cepheus.Expect(thing, property)`, sauf si la chose n'a aucune valeur de la propriété. C'est ainsi qu'un
  programme écrit « seulement si personne ne l'a changé depuis que je l'ai lu », une vérification **optimiste** : rien
  n'est verrouillé par un lock ; le groupe qui arrive en second est refusé, et le programme relit.
- `cepheus.Incr(thing, property, by = 1, into = missing)` : un **compteur** que le groupe incrémente. La valeur de la
  chose pour une propriété `Int()` à une seule valeur (pas de valeur compte pour 0) augmente de `by` (un `by` négatif
  compte à rebours), lue par la base à ce point du groupe. `into = [thing, property]` y ajoute aussi la nouvelle
  valeur, une propriété `Int()` : une facture reçoit son numéro dans le groupe qui la crée. Une valeur au-delà des 63
  bits d'un Int refuse le groupe, Code `"invalid"`.
- `cepheus.New(k)` : la k-ième nouvelle chose du groupe, à toute place où va une chose : `New(1)`, `New(2)`...
  `Things[k]` est son identifiant.

```cesia norun
first = cepheus.Find(1, (i) -> {Where: [[i, Invoice.Total, 1200]], Give: {Invoice: i}}, db)
inv = result.Unwrap(first)[1].Invoice
pay = [cepheus.Expect(inv, Invoice.Status, "unpaid"), cepheus.Add(inv, Invoice.Status, "paid")]
io.Print(cepheus.Write(pay, db, by = 7, why = "paid by card"))
io.Print(cepheus.Write(pay, db, by = 7, why = "paid by card"))
io.Print(cepheus.Write([cepheus.Add(cepheus.New(1), Client.Name, "Cy"), cepheus.Add(cepheus.New(2), Invoice.Client, cepheus.New(1))], db))
```

```text
Ok({Group: 60, Things: []})
Err({Kind: "cepheus", Code: "conflict", Message: "#65587 does not have \"unpaid\" for invoice/Status (property 21)"})
Ok({Group: 61, Things: [65591, 65592]})
```

Le second paiement est refusé : le premier a rendu la facture payée. Chaque groupe est une **transaction** qui voit la
base telle qu'elle était après le groupe d'avant, et les groupes d'une base sont appliqués l'un après l'autre : ils
sont **serializable** (leur résultat est celui d'une exécution un par un), et plus encore, **strictly serializable** :
un groupe qui commence après qu'un autre a été confirmé vient après lui
([garanties](guarantees.md#g4-strict-serializability)).

Des numéros qui se suivent sans trou, comme la loi de beaucoup de pays le demande pour les factures, sont un compteur
que le groupe incrémente lui-même. Lire le plus grand numéro et écrire ce numéro plus un ne suffirait pas : deux
programmes qui lisent en même temps prennent le même numéro, et l'un d'eux doit réessayer. Avec `Incr`, la base lit le
compteur quand elle applique le groupe ; des groupes qui comptent en même temps ne sont donc jamais en conflit et ne
sautent jamais un numéro, et un groupe refusé n'en prend aucun :

```cesia norun
Counter = cepheus.Kind("counter", {Last: cepheus.Int()})
Bill = cepheus.Kind("bill", {Number: cepheus.Int(unique = true), Client: cepheus.Link()})
db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Client, Invoice, Counter, Bill], token = sys.Env("CEPHEUS_TOKEN")))
counter = result.Unwrap(cepheus.Insert(Counter, {Last: 0}, db))
bill = [cepheus.Incr(counter, Counter.Last, into = [cepheus.New(1), Bill.Number]), cepheus.Add(cepheus.New(1), Bill.Client, bo)]
first = result.Unwrap(cepheus.Write(bill, db)).Things[1]
second = result.Unwrap(cepheus.Write(bill, db)).Things[1]
io.Print(cepheus.Get(Bill, first, db), cepheus.Get(Bill, second, db))
refused = cepheus.Write([cepheus.Expect(bo, Client.City, "Rome"), cepheus.Incr(counter, Counter.Last, into = [cepheus.New(1), Bill.Number])], db)
io.Print(refused.Error.Code, cepheus.Get(Counter, counter, db))
```

```text
Ok({Number: 1, Client: 65589}) Ok({Number: 2, Client: 65589})
conflict Ok({Last: 2})
```

`Incr` est une opération du groupe, comme `Add` : les autres faits de la facture, ses lignes, sont dans le même
groupe, tout ou rien.

Une écriture par le réseau reçoit sa réponse une fois son groupe sur le disque du serveur (un fsync, l'appel système
qui attend que les octets soient vraiment sur le disque, G1) ; les écritures qui arrivent pendant que le disque
travaille partagent le suivant (le **group commit**). Si la connexion casse avant la réponse, le package se reconnecte
et envoie l'écriture à nouveau avec son numéro dans la **session** du programme : le serveur répond à une écriture
qu'il a déjà appliquée par sa première réponse ; elle est donc appliquée **une fois** (G14). Après 30 secondes sans
serveur, chaque appel en attente donne un `Err` de Code `"unreachable"`, et une écriture en cours a alors été
appliquée une fois ou pas du tout, la réponse honnête de toute base de données en réseau.

## Find : les questions

Une question est une fonction Cesia : ses paramètres sont les **variables**, et elle donne `{Where, Give}`. `Where` est
une liste de **patterns** `[thing, property, value]` (un pattern : un triplet de la question), chacun un fait qui doit
tenir, où la chose et la valeur peuvent être des variables ou des constantes (la propriété est toujours un champ d'un
kind) ; `Give` est une map de ce qu'il faut donner, chacun une variable ou un agrégat. `cepheus.Find(n, question, db)`
donne un `Ok` d'une liste de maps, une par réponse.

```cesia norun
unpaid = cepheus.Find(3, (c, i, total) -> {
  Where: [[c, Client.City, "Lyon"], [i, Invoice.Client, c], [i, Invoice.Status, "unpaid"], [i, Invoice.Total, total]],
  Give: {Invoice: i, Total: total},
}, db)
io.Print(unpaid)
```

```text
Ok([{Invoice: 65588, Total: 80.5}])
```

`n` est le nombre de variables de la question (ici 3 : `c`, `i` et `total`). Cesia ne laisse pas un package demander à
une fonction combien de paramètres elle a ; le programme le dit donc.

**Comment on y répond.** La question est jointe variable par variable, pas pattern par pattern (**Generic Join**, Ngo,
Ré et Rudra 2013) : pour chaque variable, le pattern qui lui donne le moins de candidats (des comptes exacts lus dans
les index) les donne, et chaque autre pattern de cette variable vérifie chacun par une recherche. Son travail ne dépasse
jamais la plus grande réponse que les patterns pourraient avoir (l'**AGM bound**, la borne AGM), là où un plan de
joins deux à deux, comme en fait une base SQL, peut faire bien plus sur un graphe
. Chaque réponse vient une fois : les réponses sont un ensemble (G11).

**Conditions.** `cepheus.Above(x, v)` ($x > v$), `cepheus.Below(x, v)` ($x < v$) et `cepheus.Between(x, lo, hi)`
($\mathit{lo} \le x \le \mathit{hi}$), pour une variable d'un Int, d'une Date ou de Money, lisent l'index trié : ce sont des intervalles de la
question, pas des filtres après elle. Sur une chose, ils prennent son id, un Int (`Above(c, bo)` : les clients faits
après Bo), et lisent les choses de la propriété de son pattern à partir de la première de l'intervalle, dans l'ordre de
leurs ids. Sur un Float, ils gardent les valeurs de leur côté dans l'ordre que donne `Sort`
(le totalOrder d'IEEE 754 : $-0$ avant $0$, NaN après l'infini), chaque candidat vérifié ([plus bas](#less-lessorequal-et-optional)).
Deux variables se comparent avec `cepheus.Less` et `cepheus.LessOrEqual` (même section). Toute autre condition est à
Cesia, sur les lignes qu'elle donne (`list.Filter`).
Une Date est gardée à la milliseconde et Money à ses chiffres, si bien qu'une borne qui tombe entre deux d'entre
elles (`Above(price, 10.005)` pour des centimes, une heure de `sys.Now()`) garde exactement les valeurs de son côté :
elle est arrondie vers l'intérieur de l'intervalle, 10,005 vers 10,01 pour Above et vers 10,00 pour Below. Une borne
de floats à moins de $2^{-50}$ (en relatif) d'une unité est cette unité, comme l'est un décimal écrit au centime
(10,01 fois 100 vaut `1000.9999999999999` en floats) : `Above(price, 10.01)` laisse 10,01 dehors. `Above(n, v)` avec
le plus grand Int, ou `Below(n, v)` avec le plus petit, ne garde rien.

**Agrégats.** Dans `Give`, `cepheus.Sum(x)`, `cepheus.Min(x)`, `cepheus.Max(x)` et `cepheus.Count()` groupent les
réponses par les autres champs de `Give`, comme le fait le `GROUP BY` de SQL ; `Count()` compte les réponses d'un
groupe. Ils sont calculés là où tourne la question (dans le programme sur la machine du serveur, sinon au serveur), si
bien qu'un total sur 400 000 factures traverse le réseau comme une seule ligne.

```cesia norun
byCity = cepheus.Find(4, (c, i, city, total) -> {
  Where: [[i, Invoice.Client, c], [c, Client.City, city], [i, Invoice.Total, total], cepheus.Above(total, 50)],
  Give: {City: city, Total: cepheus.Sum(total), Invoices: cepheus.Count()},
}, db)
io.Print(byCity)
```

```text
Ok([{City: "Lyon", Total: 1280.5, Invoices: 2}])
```

La facture de 10 est sous 50 : la ville de Bo est maintenant Lyon, et sa seule facture n'est pas comptée. Les
moyennes, les médianes et les quantiles, les dispersions, les listes de valeurs, le compte des valeurs différentes, et
le jour, le mois ou l'année d'une date dans un fuseau horaire sont dans
[les rapports](#les-rapports--avg-countx-values-quantile-variance-stddev-trunc).

**Une somme est exacte, ou refusée.** Une `Sum` d'ints ou de money est exacte tant que son total est un Int, de
$-2^{62}$ à $2^{62} - 1$ (environ $\pm 4{,}6 \times 10^{18}$) : 46 billiards d'euros en centimes, mais 4,6 unités
d'une `Money(18)` (une money d'échelle s se somme jusqu'à $2^{62} / 10^s$ unités). Quel que soit l'ordre des lignes
et les cœurs qui les additionnent, un total qui passe le plus grand Int en chemin et y revient est donné ; un total
au-delà n'est jamais donné « wrappé », c'est-à-dire repassé de l'autre côté des entiers : `Find` est un `Err` de Code
`"invalid"` qui nomme le champ et le groupe, et un watch de cette somme finit avec cet `Err` à l'écriture qui la fait
passer au-delà (les autres watches continuent). `Count()` ne peut pas les dépasser : il ajoute 1 par réponse, et
$2^{62}$ réponses prennent 146 ans à une par nanoseconde.

```cesia norun
Meter = cepheus.Kind("meter", {Site: cepheus.Text(), Pulses: cepheus.Int()})
meters = result.Unwrap(cepheus.Fork(cepheus.Empty, [Meter]))
for x in [["north", 4611686018427387903], ["north", 1], ["south", 4611686018427387903], ["south", 1], ["south", -1]]
  result.Unwrap(cepheus.Insert(Meter, {Site: x[1], Pulses: x[2]}, meters))
end
pulses = (site) -> cepheus.Find(2, (m, p) -> {Where: [[m, Meter.Site, site], [m, Meter.Pulses, p]], Give: {Total: cepheus.Sum(p), N: cepheus.Count()}}, meters)
io.Print(pulses("north"))
io.Print(pulses("south"))
```

```text
Err({Kind: "cepheus", Code: "invalid", Message: "Sum of meter/Pulses passed the 63 bits of an Int: group by a key, or ask its Avg and Count (exact)"})
Ok([{Total: 4611686018427387903, N: 3}])
```

Le total du nord, $2^{62}$, est un de plus que le plus grand Int ; celui du sud le dépasse et y revient. `Avg` est
exact au-delà de 63 bits (sa somme a autant de parties qu'il lui en faut,
[les rapports](#les-rapports--avg-countx-values-quantile-variance-stddev-trunc)), donc sa moyenne fois `Count()` donne
un tel total en floats. La `sum` d'un `bigint` de PostgreSQL y est un `numeric`, exact ; la `sum` de SQLite échoue avec
« integer overflow » dès qu'une somme partielle dépasse ses 64 bits, même quand le total n'y serait pas
.

**Son temps.** `timeout = secondes` borne une question : au-delà, `Find` est un `Err` de Code `"timeout"`, dont le
message nomme le temps, et le travail s'arrête (en quelques millisecondes : il est regardé tous les 1 024 candidats).
Au serveur, le `question_timeout` du serveur (30 s par défaut, [le serveur](server.md#clustertoml)) est le plus
qu'une question prend : un `timeout` plus court est celui de la question, un plus long ne compte que pour un token
admin. Dans la mémoire du programme (sur la machine du serveur), seul le `timeout` du programme la borne. Une question
que le programme n'attend plus (sa connexion fermée) s'arrête aussi au serveur.

```cesia norun
names = result.Unwrap(cepheus.Fork(cepheus.Empty, [Client]))
result.Unwrap(cepheus.Write([cepheus.Add(cepheus.New(k), Client.Name, "c$k") for k in 1..300], names))
rows = cepheus.Find(6, (a, x, b, y, c, z) -> {
  Where: [[a, Client.Name, x], [b, Client.Name, y], [c, Client.Name, z]],
  Give: {Count: cepheus.Count()},
}, names, timeout = 0.1)
io.Print(rows.Error.Code)
```

```text
timeout
```

Trois patterns qui ne partagent aucune variable sont tous les triplets de noms (un produit cartésien) : 300 noms font
27 millions de réponses, un million $10^{18}$ ; la question finit à son temps au lieu de tenir les cœurs (ici ceux du
programme, sur un fork à lui : [forks](#les-forks)). `cepheus.Watch` prend le même `timeout`, pour sa première
réponse.

## Not, Or et In

Trois conditions de `Where` disent ce qui ne doit pas tenir, ce qui peut tenir de plusieurs façons, et quelles valeurs
une variable peut prendre :

```cesia norun
clear = cepheus.Find(2, (c, i) -> {
  Where: [[c, Client.City, "Lyon"], cepheus.Not([i, Invoice.Client, c], [i, Invoice.Status, "unpaid"])],
  Give: {Client: c},
}, db)
io.Print(clear)
either = cepheus.Find(1, (c) -> {Where: [cepheus.Or([c, Client.Name, "Cy"], [c, Client.Email, "bo@example.com"])], Give: {Client: c}}, db)
io.Print(either)
some = cepheus.Find(2, (i, s) -> {Where: [[i, Invoice.Status, s], cepheus.In(s, ["paid", "late"])], Give: {Invoice: i}}, db)
io.Print(some)
```

```text
Ok([{Client: 65589}])
Ok([{Client: 65591}, {Client: 65589}])
Ok([{Invoice: 65587}, {Invoice: 65590}])
```

- `cepheus.Not(a, b, c, d)` : 1 à 4 patterns et conditions ; le binding (une valeur pour chaque variable de la
  question) est gardé quand aucune valeur des variables propres au Not ne les rend toutes vraies. Une variable est
  propre au Not quand elle n'apparaît à aucune autre place de la question : ici `i`, si bien que la première question
  se lit « les clients de Lyon sans facture qui soit à eux et impayée ». Ses autres variables doivent être liées par
  un pattern de la question.
- `cepheus.Or(a, b, c, d)` : 2 à 4 alternatives, chacune un pattern, une condition, ou un `cepheus.And(...)` de 1 à 4
  d'entre eux ; au moins une tient. Une variable présente dans chaque alternative est liée par le Or (`c` plus haut) ;
  une variable présente dans certaines seulement est propre à chaque alternative (« il en existe une valeur »), et ne
  peut pas être donnée. Chaque réponse vient une fois, même quand plusieurs alternatives tiennent pour elle. `And` ne
  sert qu'à une alternative : `Where` exige déjà tous ses items. Un `Or` d'un seul pattern dont les alternatives ne
  diffèrent que par leur valeur est refusé : c'est `In`.
- `cepheus.In(x, values)` : x est l'une des valeurs, de son type (des ids pour un lien : les factures de ces clients).
  Une valeur que la base ne tient pas n'est pas un candidat ; une liste vide n'a pas de réponse. Il prend jusqu'à
  100 000 valeurs, autant qu'une page a de lignes : les ids d'une page reviennent en une seule question
  ([limites](limits.md#les-questions)).

**Sens exact.** Chaque opérateur lit les faits de la vue à laquelle on répond à la question, y compris les faits que
dérivent les règles : ils sont dans chaque vue, exactement (G17) ; un `Not` lit donc un ensemble complet de faits. (Un
`Not` dans le corps d'une *règle* est la même fonction, [règles](#règles).) `Not` et `Or` ne peuvent pas contenir un
`Not` ou un `Or` : nommez une condition plus profonde avec une règle, comme un fait dérivé.

**Comment on y répond.** `In` est une relation d'une seule colonne pour Generic Join : ses valeurs sont les candidats
de x quand elles sont moins nombreuses que celles de chaque pattern, sinon chaque candidat est vérifié contre elles.
`Not` est un **anti-join** (on ne garde que ce qui ne trouve aucun partenaire) : un binding passe quand une recherche
ne trouve rien (un seul pattern : le fait est-il là, la chose a-t-elle une valeur, la valeur a-t-elle une chose), ou,
pour plusieurs items, quand la question propre au Not, ses autres variables fixées, n'a pas de réponse (demandée
jusqu'à sa première). `Or` est demandé une fois pour chaque alternative, avec les alternatives d'avant comme des
`Not`, si bien que les réponses des alternatives sont disjointes et qu'aucune n'a besoin d'être gardée pour retirer
les copies (sauf celles d'une alternative qui a ses propres variables, qui peut donner un binding une fois pour
chacune de leurs valeurs).

Un `Watch` (une question vivante, tenue à jour, plus bas) garde `Not`, `Or`, `In`, `Prefix`, `Less` et `Optional`, et un changement
n'envoie que les lignes qu'il ajoute ou retire. Le fait d'une frame (un bloc du journal qui porte un ou plusieurs
groupes) ne peut changer que les réponses qui s'accordent avec lui à l'un des patterns de la question, où que soit ce
pattern : pour un pattern qui tient des variables de la question, les réponses avec ces valeurs ; pour un pattern à
l'intérieur d'un `Not` ou d'une alternative dont toutes les variables lui sont propres, les réponses que ses autres
items atteignent à partir du fait (une facture payée : son client). Pour chacun de ces ensembles de valeurs, on répond
de nouveau à la question avec ces valeurs fixées, avant et après la frame, et la différence est le changement. Ainsi
un fait ajouté sous un `Not` retire les lignes qu'il exclut maintenant, un fait retiré peut rendre des lignes, une
alternative est lue avec celles d'avant elle, `In`, `Prefix` et `Less` filtrent les valeurs que donne le fait, et une
valeur ajoutée sous un `Optional` retire la ligne où elle manquait et donne la sienne (une valeur retirée, l'inverse).
Le coût
d'une frame est celui des réponses qu'elle touche, pas celui de toute la question (un fait qu'aucune variable de la
question n'atteint, comme sous un `Not` sur toute une propriété, redemande toute la question).

## Prefix : le début d'un texte

`cepheus.Prefix(x, text)` : le texte x commence par ces octets. Avec Sort et Limit, c'est une recherche pendant qu'on
tape :

```cesia norun
found = cepheus.Find(2, (c, n) -> {Where: [[c, Client.Name, n], cepheus.Prefix(n, "B")], Give: {Client: c, Name: n}, Sort: [n], Limit: 10}, db)
io.Print(found)
```

```text
Ok([{Client: 65589, Name: "Bo Lind"}])
```

- La comparaison porte sur les octets : `"Ad"` correspond à « Ada », pas à « ada » ni à « Ädam ». Une recherche qui
  ignore la casse garde un champ à elle sous la forme qu'elle cherche (le nom en minuscules, écrit avec le nom).
- x est une variable de texte qu'un pattern donne comme sa valeur ; le préfixe a de 1 à 1 024 octets.

**Comment on y répond.** Chaque run (un fichier trié de l'état de la base) tient, pour chaque propriété de texte, ses
textes distincts dans l'ordre de leurs octets :
les textes qui commencent par le préfixe en forment un seul tronçon, trouvé par deux binary searches (des recherches
par moitiés successives) ; avec les quelques textes écrits depuis le dernier merge (la fusion des runs en un seul), ils
sont les candidats de x, comme un `In` d'eux. Le travail est celui des textes qui correspondent et de leurs choses, pas
de chaque texte de la base ; et il ne lit que les textes de la propriété de x.

## Match : une recherche classée

`cepheus.Match(x, fields, query, score)` dans `Where` : x est une chose dont les valeurs des champs tiennent les mots
de la requête, et score, une variable, son rang (BM25, le classement des moteurs de recherche ; un Float, d'autant
meilleur qu'il est haut), à donner et par lequel trier. fields est un champ cherchable, ou une liste de champs et de
paires `[champ, poids]` (`[[Note.Title, 2], Note.Body]` : un mot du titre compte deux fois).
`cepheus.Snippet(text, query, language, width = 200)` coupe un texte autour des mots que la requête trouve et dit où
ils sont (des intervalles d'octets), pour qu'un écran les montre en gras ; il tourne dans le programme, sans round
trip. Ici sur un [fork](#les-forks), pour que la base des exemples garde ses ids :

```cesia norun
Note = cepheus.Kind("note", {Title: cepheus.Text(search = "en"), Body: cepheus.Text(search = "en")})
notes = result.Unwrap(cepheus.Fork(cepheus.Empty, [Note]))
for n in [["Late invoices", "Three invoices are late: the client paid none of them."], ["Delivery", "The delivery of the invoice was late by a day."], ["Holiday", "Nothing to say."]]
  result.Unwrap(cepheus.Insert(Note, {Title: n[1], Body: n[2]}, notes))
end
best = result.Unwrap(cepheus.Find(3, (x, t, s) -> {
  Where: [cepheus.Match(x, [[Note.Title, 2], Note.Body], "late invoice", s), [x, Note.Title, t]],
  Give: {Title: t, Score: s}, Sort: [cepheus.Desc(s)], Limit: 10,
}, notes))
io.Print([r.Title for r in best])
io.Print(cepheus.Snippet("The delivery of the invoice was late by a day.", "late invoice", "en"))
```

```text
["Late invoices", "Delivery"]
Ok({Text: "The delivery of the invoice was late by a day.", Marks: [[20, 27], [32, 36]]})
```

Le code de la recherche plein texte est le fichier `native/cepheus_search-TAG.cmxs`, à côté du moteur (sous Linux ;
ailleurs il est dans le moteur) : le moteur le charge à la première recherche, une fois ses octets conformes à
l'empreinte qu'il porte, si bien qu'un programme qui ne cherche jamais n'en paie rien. Sans ce fichier, les Match d'une
base sont répondus par son serveur et une base qui a une propriété cherchable est lue au serveur plutôt qu'en local ;
sur un fork, ce qui a besoin de la recherche (une écriture d'une propriété cherchable, un Match) et `Snippet` donnent
`Err`, en nommant le fichier qui manque. Une release de Cepheus a ce fichier à côté de chacun de ses moteurs, compilé
avec lui (`cepheus_search-engines.txt` les liste), et `cesia pkg add` l'apporte avec le moteur et le verrouille, comme le
demande `plugins` de `[native]` dans le `cesia.toml` de Cepheus (Cesia 1.3) : chaque `cesia pkg install` le garde ([le
démarrage rapide](quickstart.md#3-un-projet-pour-le-programme)).

« Late invoices » vient en premier : les deux mots sont dans son titre, qui pèse double, et « invoices » est
« invoice » pour le stemmer ; « Holiday » ne tient ni l'un ni l'autre. Les marks sont les octets de « invoice » (20 à
27) et de « late » (32 à 36).

La requête, telle que la lit un moteur de recherche :

| Requête | Ce qu'elle trouve |
|---|---|
| `late invoice` | les deux mots, n'importe où dans les champs, sous toute forme que le stemmer réunit (« invoices », « Invoice ») |
| `"late by a day"` | les mots côte à côte, dans cet ordre |
| `late OR overdue` | l'un ou l'autre mot |
| `late -delivery` | « late » et pas « delivery » |
| `deliv*` | un mot qui commence par « deliv » : une recherche pendant qu'on tape |
| `delivry~`, `delivry~1`, `delivry~2` | un mot à 1 ou 2 modifications près (une lettre ajoutée, retirée ou changée) ; `~` seul : 0 pour 1 ou 2 lettres, 1 de 3 à 5, 2 à partir de 6 |

- Chaque mot de la requête est analysé comme le sont les valeurs du champ : « Invoices » trouve « invoice ». Une
  requête demande un mot qui ne soit pas après `-` ; elle prend au plus 1 024 octets et 64 mots, phrases et
  alternatives ; un préfixe vaut pour les 128 mots de l'index les plus fréquents qui commencent par lui (parmi les
  16 384 premiers dans l'ordre des octets), un mot mal écrit pour les 128 plus fréquents à portée de ses modifications
  ([limites](limits.md#les-questions)).
- Un Match est en haut de `Where` ; le reste de la question joint x comme le fait tout pattern :
  `Sort: [cepheus.Desc(s)]` et `Limit` donnent la meilleure page (les choses qui correspondent, parcourues dans l'ordre
  de leurs scores, le reste de la question posé sur elles seules), `After` la page suivante, un `Count` par un champ les
  **facets** (les comptes à côté des résultats d'une recherche,
  [tutoriel 16](tutorials.md#16-chercher-dans-les-notes-des-factures-et-les-noms-des-clients-par-rang-avec-les-mots-surlignés-et-des-facets)).
- Les comptes d'une recherche (combien de choses tiennent un mot, leurs longueurs) sont ceux de la vue de la
  question : la même vue donne les mêmes scores, et une recherche à un groupe plus ancien donne ceux de ce groupe.
- `Watch` refuse une question avec un `Match` : chaque écriture du champ bouge chaque score.

**Comment on y répond.** Chaque run tient, pour chaque champ cherchable, ses mots (des stems, en minuscules, sans
accents), chacun avec les choses qui le tiennent, combien de fois et où ; les changements récents tiennent la même
chose pour les leurs. Les choses d'un mot sont lues dans chaque run et fusionnées, la place la plus récente décidant
 ; une phrase vérifie les positions ; un préfixe
ou un mot mal écrit lit le tronçon des mots de l'index qui peuvent correspondre (un Levenshtein automaton, un automate
qui accepte exactement les mots à quelques modifications près d'un mot, le parcourt pour le mot mal écrit). Chaque
chose qui correspond reçoit son score une fois, puis la question tourne sur x comme sur un `In` de ces choses.

## Sort, Limit et After : des pages

Trois autres clés de la question trient ses lignes, les coupent, et donnent la page qui suit une ligne :

```cesia norun
page = (after) -> ((i, t) -> {
  Where: [[i, Invoice.Total, t]],
  Give: {Invoice: i, Total: t},
  Sort: [cepheus.Desc(t)],
  Limit: 2,
  After: after,
})
first = result.Unwrap(cepheus.Find(2, page(missing), db))
io.Print(first)
io.Print(cepheus.Find(2, page(first[2]), db))
```

```text
[{Invoice: 65587, Total: 1200.0}, {Invoice: 65588, Total: 80.5}]
Ok([{Invoice: 65590, Total: 10.0}])
```

- `Sort: [key, ...]` : chaque clé est un champ de `Give`, sa variable ou son agrégat (`cepheus.Desc(cepheus.Sum(t))`
  quand `Give` tient `cepheus.Sum(t)`), dans l'ordre croissant, ou `cepheus.Desc(key)` pour les plus grandes valeurs
  d'abord. Les lignes égales sur les clés sont rangées par les autres champs de `Give`, par nom, si bien que deux
  lignes ne sont égales dans l'ordre que lorsqu'elles sont la même ligne. Les valeurs se comparent dans leur type : les
  nombres, les dates et Money comme des nombres ; `false` avant `true` ; les liens par leur id, l'ordre dans lequel
  les choses ont été créées ; les textes par leurs octets (UTF-8 : l'ordre de leurs code points, les numéros des
  caractères dans Unicode, si bien que « Z » vient avant « a » et « é » après « z », pas l'ordre d'une langue) ; les
  floats par le totalOrder d'IEEE 754. Un champ qu'un `Optional` a laissé `missing` vient après toute valeur, dans les
  deux sens, là où PostgreSQL met ses NULL en premier dans un ordre décroissant ([plus bas](#less-lessorequal-et-optional)).
- `Limit: k` : les k premières lignes, et les copies de la k-ième quand `Give` laisse de côté une variable (une page ne
  sépare jamais des lignes identiques). Sans `Sort`, k lignes de la réponse, dans l'ordre du moteur.
- `After: row` : les lignes qui viennent après cette ligne dans l'ordre : la page suivante. Il demande `Sort`, et une
  valeur pour chaque champ de `Give` (ou `missing` pour celui d'un `Optional`) ; la ligne n'a pas besoin d'être encore dans la base.

**La page précédente** est la même question avec chaque clé inversée (`Desc` ajouté ou retiré) et `After` la première
ligne de la page courante ; inversez ses lignes (`list.Reverse`). Il n'y a pas d'offset (« sauter les 4 000
premières ») : une page après une ligne coûte la même chose à n'importe quelle profondeur, là où un offset compte
chaque ligne qu'il saute, et une ligne écrite entre deux pages les décale d'une. Une ligne inchangée aux groupes des
deux pages vient une fois ; une ligne écrite entre elles se montre à sa place, si cette place est après le curseur (la
ligne après laquelle commence la page).

![Deux listes de factures triées par total, la plus grande d'abord. À gauche, la page 1 à son groupe : 300,00, 280,00 et 270,00, la dernière étant le curseur. À droite, l'ordre après une nouvelle facture de 1 000,00 écrite entre les pages, en vert en haut : After le curseur donne 250,00, 240,00 et 220,00 ; OFFSET 3 donne 270,00, 250,00 et 240,00, et montre 270,00 deux fois.](images/pages-after.svg)

**Comment on y répond.** Deux façons donnent les mêmes lignes :

- par un **heap** (un tas : une structure qui garde à portée les meilleures lignes) : chaque réponse de la question,
  gardée dans un buffer d'environ deux fois k lignes, trié et ramené à ses k premières chaque fois qu'il se remplit :
  le travail de la question elle-même plus $O(N \log k)$ comparaisons, avec $k$ lignes gardées, et k lignes envoyées
  au lieu de $N$ ;
- **dans l'ordre de l'index**, quand la première clé est un int, une date, Money, un lien ou un texte qu'un pattern
  donne comme sa valeur : la question est demandée de nouveau sur des fenêtres des valeurs de cette variable lues dans
  l'index de la propriété, à partir du curseur, la première fenêtre tenant k faits (une liste sans filtre lit sa page
  et rien de plus), chaque suivante au moins deux fois plus que la précédente, jusqu'à ce que k lignes soient
  trouvées : le travail des lignes dont la page a besoin. La fenêtre d'un texte, ce sont les textes suivants dans
  l'ordre de leurs octets, que chaque run sur le disque garde pour sa propriété (l'ordre que lit aussi `Prefix`),
  fusionnés sur les runs et les changements pas encore fusionnés. Son budget est la moitié de l'estimation, par le
  planner (la partie qui choisit comment répondre à une question), du travail du heap, en faits lus, puisqu'un fait lu
  de cette façon coûte environ deux fois une étape du heap ; au-delà, le heap répond, si bien que cette façon ne coûte
  jamais plus d'environ deux fois l'autre (la règle du ski-rental problem, le problème de la location de skis : louer
  jusqu'à ce que la location atteigne le prix, puis acheter). Elle abandonne plus tôt quand les lignes trouvées
  jusque-là disent que la page ne peut pas être remplie dans le budget : même au rendement le plus optimiste qu'elles
  permettent (la borne supérieure à 99 % de la moyenne d'un compte de Poisson,
  [Garwood 1936](references.md#les-joins), par l'approximation de [Wilson 1931](references.md#les-joins)), les lignes
  qui manquent demanderaient plus de faits qu'il n'en reste au budget ; une fenêtre suivante tient au moins les faits
  dont les lignes qui manquent ont besoin à ce rendement. Elle perd quand les lignes que veut la page sont loin dans
  l'ordre : les clients dont le nom commence par « ma », triés par nom, viennent après tous les « A » à « L » ; la
  marche abandonne alors après 2 fenêtres au lieu de 5 ;
- **dans l'ordre des ids des choses**, quand la première clé est la chose d'un pattern : une liste d'un kind
  par ses ids (`Sort: [c]` sur `[c, Client.Name, n]`), ou les choses d'une valeur d'un champ (les clients d'un tenant,
  c'est-à-dire d'un locataire de la plateforme, `[c, Client.Tenant, t]`), dans les `Above`, `Below` et `Between` de la
  question sur cette chose. Une fenêtre, ce sont les choses suivantes qui tiennent la propriété du pattern (qui tiennent
  sa valeur, quand c'est une constante), lues dans la colonne de la propriété, que chaque run sur le disque garde dans
  l'ordre des ids des choses, à partir du curseur, fusionnées sur les runs et les changements pas encore fusionnés ;
  des patterns que tient la chose, celui qui a le moins de faits. La première fenêtre tient k choses, k + 1 après un
  curseur (la chose du curseur d'abord : ses lignes peuvent venir après lui par les autres champs), les suivantes
  grandissent comme plus haut, dans le même budget : une page des choses d'un kind lit ses k choses et rien de plus, à
  n'importe quelle profondeur et quelle que soit la taille du kind. C'est la keyset query de PostgreSQL (la requête qui
  reprend après la dernière clé lue) sur sa clé primaire, `WHERE id > $1 ORDER BY id LIMIT 50`, sans index à choisir :
  une page de 51 sur 10 000, 100 000 ou 1 000 000 de choses prend 24 à 27 µs, là où le heap lisait tout le kind (2,1
  à 2,8, 8,5 à 11 et 81 à 99 ms), et le moteur de PostgreSQL 36 à 62 µs
 .

Le tri d'une réponse entière (sans `Limit`, ou les lignes qu'une fenêtre lit) de 4 096 lignes ou plus dont les
premières clés sont des ints, des dates, de la money, des links ou des bools ne fait aucune comparaison : la clé de
chaque ligne est faite des mots de ces colonnes l'un après l'autre, chacun compté depuis le plus petit de sa colonne
(depuis le plus grand en ordre décroissant) sur autant de bits que l'écart de la colonne en demande, jusqu'à 62 bits,
et les clés sont triées par un radix sort (un tri par les chiffres de la clé, sans comparaison) de 11 bits par passe
(n déplacements par passe, une passe sautée quand toutes les clés ont le même chiffre à cet endroit :
[Knuth 1998](references.md#les-index-et-la-compression), section 5.2.5, et [Herf 2001](references.md#les-index-et-la-compression)) ;
les lignes dont les clés sont égales, quand la clé ne tenait pas tout l'ordre (un texte ou un float après ces clés,
une colonne coupée à 62 bits), sont triées à nouveau par comparaisons. L'ordre est le même, ligne pour ligne.

![En haut, la clé d'une ligne : 1 100 moins son total en 17 bits, puis sa date depuis le 5 janvier en millisecondes en 34 bits, 51 bits dans un int, coupés en 5 chiffres de 11 bits, le chiffre 0 à droite trié d'abord. À gauche, les 11 factures de 2028 dans l'ordre lu, chacune avec ses 5 chiffres ; à droite, les mêmes factures triées, 1 100 d'abord, puis 1 000, 900, 700, 600, les quatre de 500 dans l'ordre de leurs dates, puis 400 et 300.](images/sort-radix.svg)

`Watch` prend aussi `Sort` et `Limit`, et garde les premières lignes de l'ordre à mesure qu'elles changent
([plus bas](#sort-et-limit-dans-un-watch)) ; il refuse `After`. Une question qui tient `Sort`, `Limit` ou `After` est refusée si elle tient une autre clé que
`Where`, `Give`, `Sort`, `Limit` et `After` : un `After` mal écrit donnerait sinon la première page encore et encore
(une question sans elles est lue comme avant, ses autres clés laissées de côté).

## Less, LessOrEqual et Optional

Deux variables comparées entre elles, des intervalles de floats, et une valeur qu'une chose peut ne pas avoir :

```cesia norun
Loan = cepheus.Kind("loan", {Client: cepheus.Link(), Rate: cepheus.Float(), Due: cepheus.Date(), PaidAt: cepheus.Date()})
(* a fork, so that what this example writes stays out of db *)
loans = result.Unwrap(cepheus.Fork(db, [Loan]))
for l in [{Client: ada, Rate: 2.5, Due: 1794268800, PaidAt: 1794268800}, {Client: bo, Rate: 3.1, Due: 1794268800, PaidAt: 1794441600}, {Client: ada, Rate: 2.99, Due: 1794355200}]
  result.Unwrap(cepheus.Insert(Loan, l, loans))
end
late = cepheus.Find(5, (l, c, n, d, p) -> {
  Where: [[l, Loan.Client, c], [c, Client.Name, n], [l, Loan.Due, d], [l, Loan.PaidAt, p], cepheus.Less(d, p)],
  Give: {Name: n, Due: d, Paid: p},
}, loans)
io.Print(late)
io.Print(cepheus.Find(2, (l, r) -> {Where: [[l, Loan.Rate, r], cepheus.Between(r, 2.5, 3.0)], Give: {Rate: r}, Sort: [r]}, loans))
emails = cepheus.Find(3, (c, n, e) -> {
  Where: [[c, Client.Name, n], cepheus.Optional([c, Client.Email, e])],
  Give: {Name: n, Email: e},
  Sort: [e],
}, db)
io.Print(emails)
```

```text
Ok([{Name: "Bo Lind", Due: 1794268800.0, Paid: 1794441600.0}])
Ok([{Rate: 2.5}, {Rate: 2.99}])
Ok([{Name: "Ada Martin", Email: "ada@example.com"}, {Name: "Bo Lind", Email: "bo@example.com"}, {Name: "Cy", Email: missing}])
```

La première question est « les prêts remboursés après leur échéance » : le premier prêt d'Ada a été payé le jour même,
son second n'est pas encore payé (il n'a pas de `PaidAt`, donc pas de ligne). La dernière est le `LEFT JOIN` de SQL (un
join qui garde chaque ligne du côté gauche, même sans rien en face) : chaque client, avec un e-mail ou sans.

- `cepheus.Less(x, y)` garde $x < y$, `cepheus.LessOrEqual(x, y)` $x \le y$ : deux variables d'un même type, chacune
  donnée par un pattern de la question (ou propres au `Not`, dans un `Not`). Les ints, floats, dates, money, textes et
  links se comparent comme `Sort` les range : les textes par leurs octets, les floats dans le totalOrder d'IEEE 754,
  les links par leur id (l'ordre dans lequel les choses ont été créées) ; un bool, ou deux types, est refusé
  (`invalid`). Il va en haut de `Where`, dans un `Not` et dans une alternative d'`Or`. Une variable contre une
  constante, c'est `Above` ou `Below` ; `Less(x, x)` ne garde rien et `LessOrEqual(x, x)` garde tout.
- `Above`, `Below` et `Between` prennent aussi une variable Float : ses valeurs dans le totalOrder, l'ordre de `Sort`
  ($-0$ avant $0$, donc `Below(r, 0)` garde $-0$ ; NaN après $+\infty$). `Above` et `Below` sont stricts : la borne
  elle-même est dehors.
- `cepheus.Optional([thing, property, v])` : pour chaque réponse du reste de `Where`, une ligne pour chaque valeur
  que la chose a de la propriété, ou une ligne où v est `missing` (absent) quand elle n'en a pas. La chose est une
  variable qu'un pattern de `Where` lie (ou l'id d'une chose) ; v est une variable dans aucun autre élément de la
  question ; `Optional` va en haut de `Where`, pas dans un `Not` ni dans un `Or`. Une propriété à plusieurs valeurs
  (`many`) donne une ligne par valeur, comme un `LEFT JOIN` ; deux `Optional` se multiplient leurs lignes. La map d'une
  ligne tient `missing` pour v, comme `Get` pour un champ sans valeur.
- **missing dans un ordre.** `Sort` met une valeur absente après toute valeur, en ordre croissant comme décroissant
  (PostgreSQL met par défaut ses NULL en dernier en croissant et en premier en décroissant : ici une page des plus
  grands d'abord ne commence jamais par les lignes qui n'ont pas la valeur). `After` prend une ligne dont le champ est
  absent : la page suivante continue parmi ces lignes.
- **missing dans un groupe.** `Count()` compte les lignes, celles où v est absent aussi, et v comme clé de `Give` fait
  un groupe des lignes absentes. `Sum`, `Min` et `Max` de v sont refusés (`invalid`) : donnez ses valeurs, ou comptez
  les lignes.
- La question inverse, « les clients sans e-mail », c'est `cepheus.Not([c, Client.Email, e])` ([Not, Or et
  In](#not-or-et-in)) ; le client d'une facture qui peut ne pas en avoir est une question à partir des factures (le
  lien va de la facture vers son client) : `Optional` lit une propriété d'une chose, pas les choses qui pointent vers
  elle.

**Comment on y répond.** `Less` lie la variable que le join atteint en second à partir de la valeur de la première :
pour les ints, les dates, money et les links, dont l'index garde les valeurs dans l'ordre, les candidats de la seconde
variable sont alors un range de l'index trié, une recherche (seek) jusqu'à la première valeur après l'autre et une
lecture à partir de là, pas un parcours de toutes les valeurs (l'inequality join, la jointure d'inégalité, de
[Khayyat 2015](references.md#les-joins)) ; le mot d'index d'un texte ou d'un float est un numéro du dictionnaire, dans
aucun ordre de valeurs, donc chaque candidat est vérifié (ses octets, son totalOrder). Le planner compte un tiers des
valeurs distinctes de la propriété pour le côté borné, la part que le planner de Selinger donne à un range ouvert
([Selinger 1979](references.md#les-joins)), si bien qu'un pattern lié vient en premier et que l'autre côté est
recherché. Deux grands ensembles que rien d'autre ne joint sont un produit cartésien : $n^2/2$ paires gardées de $n$
valeurs de chaque côté ; une telle question s'arrête à son temps et, au serveur, à son budget de travail
([limites](limits.md#les-questions)), comme tout produit cartésien.
`Optional` est lié en dernier, après le join et ses `Not` : chaque ligne du reste cherche les valeurs de la propriété
de la chose, une recherche dans l'index, comme `Get` lit un champ. C'est l'`OPTIONAL` de SPARQL pour un pattern, dont
[Pérez, Arenas et Gutierrez (2009)](references.md#les-joins) ont fixé le sens. Sa variable n'est dans aucun autre
élément parce que, avec une variable qu'une autre partie C a aussi, « A, puis B s'il peut, puis C » et « A et C, puis
B s'il peut » donnent des lignes différentes (une ligne où B a donné à la variable une valeur que C refuse ensuite est
perdue dans l'une et gardée avec B absent dans l'autre) ; leurs patterns *well-designed* (bien construits) sont ceux
où les deux s'accordent. Les éléments de `Where` n'ont pas d'ordre, donc une telle question n'aurait pas un seul sens :
elle est refusée.

`Optional` coûte ce que coûte le join ; `Less` ce que coûte le filtre des lignes dans le programme.

## Les rapports : Avg, Count(x), Values, Quantile, Variance, Stddev, Trunc

Les agrégats d'un **rapport** (un report : une question qui groupe ses réponses et les résume), à côté de `Sum`,
`Min`, `Max` et `Count()`, et le mois d'une date (ou son jour, sa semaine, son année...) dans un fuseau horaire comme
clé des lignes :

```cesia norun
Sale = cepheus.Kind("sale", {Client: cepheus.Link(), Amount: cepheus.Money(2), Day: cepheus.Date(), Tag: cepheus.Text(many = true)})
(* a fork, so that what this example writes stays out of db *)
sales = result.Unwrap(cepheus.Fork(db, [Sale]))
for x in [[ada, 10, 1801438200, ["new"]], [ada, 30, 1802250000, ["new", "web"]], [bo, 20, 1802250000, ["web"]], [bo, 60, 1806532200, []]]
  result.Unwrap(cepheus.Insert(Sale, {Client: x[1], Amount: x[2], Day: x[3], Tag: x[4]}, sales))
end
io.Print(cepheus.Find(4, (i, c, n, a) -> {
  Where: [[i, Sale.Client, c], [c, Client.Name, n], [i, Sale.Amount, a]],
  Give: {Name: n, Mean: cepheus.Avg(a), Median: cepheus.Median(a), Low: cepheus.Quantile(a, 0.25), Spread: cepheus.Stddev(a)},
  Sort: [n],
}, sales))
paris(d) = cepheus.Trunc(d, "month", zone = "Europe/Paris")
for r in result.Unwrap(cepheus.Find(3, (i, a, d) -> {Where: [[i, Sale.Amount, a], [i, Sale.Day, d]], Give: {Month: paris(d), Total: cepheus.Sum(a)}, Sort: [paris(d)]}, sales))
  io.Print(date.Format(date.FromUnix(r.Month)), r.Total)
end
io.Print(cepheus.Find(4, (i, c, n, t) -> {
  Where: [[i, Sale.Client, c], [c, Client.Name, n], cepheus.Optional([i, Sale.Tag, t])],
  Give: {Name: n, Tags: cepheus.Values(t), Different: cepheus.Count(t), Sales: cepheus.Count(i)},
  Sort: [n],
}, sales))
```

```text
Ok([{Name: "Ada Martin", Mean: 20.0, Median: 20.0, Low: 15.0, Spread: 14.142135623730951}, {Name: "Bo Lind", Mean: 40.0, Median: 40.0, Low: 30.0, Spread: 28.284271247461902}])
2027-01-31T23:00:00Z 60.0
2027-03-31T22:00:00Z 60.0
Ok([{Name: "Ada Martin", Tags: ["new", "web"], Different: 2, Sales: 2}, {Name: "Bo Lind", Tags: ["web"], Different: 1, Sales: 2}])
```

La moyenne d'Ada, de 10 et 30, est 20, sa médiane aussi, entre les deux ; son premier quartile est 15 (10 plus un quart
du chemin jusqu'à 30) ; la dispersion de deux valeurs est leur écart divisé par $\sqrt 2$. Les mois : la dernière
vente de Bo, de 22 h 30 UTC le 31 mars, est d'avril à Paris (0 h 30 le 1er avril, heure d'été), et la première d'Ada,
de 23 h 30 UTC le 31 janvier, de février (0 h 30 le 1er février) ; février commence à 23 h UTC le 31 janvier, avril à
22 h UTC le 31 mars. La deuxième vente d'Ada a deux tags, la dernière de Bo aucun : `Values` donne la liste des tags
différents, `Count(t)` les compte, `Count(i)` compte les ventes (`Count()` compterait les lignes, une par tag).

![À gauche, les quatre lignes du Where : Ada Martin 10,00 et 30,00, Bo Lind 20,00 et 60,00. Des flèches mènent les deux lignes de chaque client à une ligne du rapport : Ada Martin avec Mean 20,00, Median 20,00, Low 15,00 et Spread 14,14 ; Bo Lind avec 40,00, 40,00, 30,00 et 28,28.](images/report-groups.svg)

- `cepheus.Avg(x)` : la moyenne. D'ints et de floats un Float ; de money, de la money de son échelle, arrondie au plus
  proche en s'éloignant de zéro à mi-chemin (comme l'est un Float écrit dans un champ de money : 10,005 euros fait
  10,01) ; de dates, une date, arrondie à la milliseconde. C'est la somme exacte divisée une seule fois : la même quel
  que soit l'ordre des lignes.
- `cepheus.Count(x)` : le nombre de valeurs *différentes* de x dans le groupe, le `COUNT(DISTINCT x)` de SQL (des
  floats sont différents quand leurs bits le sont, comme `Sort` distingue $-0$ de $0$). `cepheus.Count()` compte
  toujours les réponses.
- `cepheus.Values(x)` : les valeurs différentes de x, une liste dans l'ordre de `Sort`, chacune une fois. Jointes en
  Cesia, c'est le `string_agg` de SQL : `text.Join(", ", row.Tags)`. Un champ `Values` n'est pas une clé de `Sort`.
- `cepheus.Quantile(x, p)`, p de 0 à 1 : la valeur à la fraction p des valeurs du groupe dans l'ordre, entre ses deux
  valeurs les plus proches (la définition 7 de Hyndman et Fan, le `percentile_cont` de PostgreSQL, celle par défaut de
  R et de NumPy) : avec n valeurs dans l'ordre et $h = p (n - 1)$,
  $x_{\lfloor h \rfloor} + (h - \lfloor h \rfloor)(x_{\lceil h \rceil} - x_{\lfloor h \rfloor})$, comptées depuis 0.
  D'ints et de floats un Float, de money de la money (arrondie à son échelle), de dates une date.
  `cepheus.Quantile(x, p, discrete = true)` : la première valeur dont le rang atteint $p\,n$ (la définition 1,
  `percentile_disc`), une des valeurs, de tout type (le nom médian d'une liste de textes). `cepheus.Median(x)` est
  `cepheus.Quantile(x, 0.5)` :

  | le sucre | sa forme simple | SQL |
  |---|---|---|
  | `cepheus.Median(x)` | `cepheus.Quantile(x, 0.5)` | `percentile_cont(0.5) WITHIN GROUP (ORDER BY x)` |
  | `cepheus.Count(x)` | (aucune : son propre agrégat) | `count(DISTINCT x)` |

- `cepheus.Variance(x)` et `cepheus.Stddev(x)` (la variance et l'écart type, standard deviation) : de l'échantillon,
  divisées par $n - 1$ (le `variance`, le `var_samp`, le `stddev`, le `stddev_samp` de PostgreSQL) : `missing` pour
  un groupe d'une seule valeur, comme le `NULL` de PostgreSQL ; avec `population = true`, divisées par n (`var_pop`,
  `stddev_pop`). D'ints, de floats et de money (dans ses unités, des euros au carré pour la variance), un Float.
- `cepheus.Trunc(d, unit, zone = "UTC")` : l'instant où commence l'unité de la date d dans l'heure locale du fuseau,
  une clé des lignes comme l'est une variable (et une clé de `Sort`). Les unités : `"second"`, `"minute"`, `"hour"`,
  `"day"`, `"week"` (ISO 8601 : depuis le lundi), `"month"`, `"quarter"`, `"year"`, `"decade"`, `"century"` (de 2001
  à 2100 est le XXIe, comme compte PostgreSQL), `"millennium"`. Un fuseau (une time zone) est un nom IANA, comme
  `"Europe/Paris"` ou `"America/New_York"`, heure d'été comprise, ou `"UTC"`. Un jour, une semaine, un mois commence
  au premier instant dont l'heure locale est à son minuit ou après : un jour dont un changement d'heure saute le
  minuit commence au changement, et les jours se suivent sur la ligne du temps ; une heure, une minute ou une seconde
  commence là où le dit l'horloge de l'instant, si bien que l'heure qu'un retour à l'heure d'hiver répète fait deux
  lignes, chacune son instant. Le `date_trunc(unit, d, zone)` de PostgreSQL 18.6 donne les mêmes instants (55 784
  essayés, jours de changement d'heure compris), sauf pour les heures d'un fuseau qui bouge de 30 minutes (l'île Lord
  Howe) : là PostgreSQL garde le décalage de l'instant et fait commencer une telle heure 30 minutes avant le
  changement.
- **missing.** La valeur absente d'un Optional est laissée de côté par `Count(x)` et `Values(x)` (comme SQL laisse de
  côté ses `NULL` : la vente de Bo sans tag) ; `Avg`, `Quantile`, `Median`, `Variance` et `Stddev` de la variable
  d'un Optional sont refusés (`invalid`), comme l'est `Sum`. Un `Trunc` d'une date absente est absent.
- **Erreurs.** Un fuseau qui n'en est pas un (`"Europe/Pariss"`, ou un nom qui n'est aucun fuseau de la base, comme
  `"../etc/passwd"`), une unité qui n'en est pas une, `Avg` d'un texte, une fraction hors de 0 à 1 : `Err` de Code
  `"invalid"`, qui les nomme ([erreurs](errors.md)). Un `Trunc` d'une date parmi les plus petites (146 millions
  d'années avant 1970) dont l'unité commence avant la plus petite date est un `Err` de Code `"invalid"` qui nomme son
  champ, jamais une date wrappée (une `Sum` au-delà de 63 bits aussi, [plus haut](#find--les-questions)) ; un
  `Quantile` entre deux valeurs reste entre elles.

**Comment on y répond.** Chaque groupe garde, à côté de sa clé, ce dont a besoin chaque agrégat, à mesure que les
lignes viennent, sur chaque cœur qui les lit, fusionné à la fin. La moyenne, la variance et l'écart type viennent de
**sommes exactes** (exact sums) : la somme des valeurs et la somme de leurs carrés, gardées comme des entiers d'autant
de morceaux de 30 bits qu'il leur faut (un float, qui vaut exactement $m \cdot 2^e$, à sa place binaire), si bien
qu'aucun arrondi n'a lieu avant la fin ; la variance est alors $\frac{n \sum x^2 - (\sum x)^2}{n (n - 1)}$, son
numérateur exact, divisé une seule fois et arrondi au float le plus proche (l'écart type est sa racine carrée). La
formule des manuels en floats perd tous ses chiffres quand les valeurs sont loin de 0 (des dates, en millisecondes
depuis 1970) et la mise à jour de Welford ([Welford 1962](references.md#les-rapports)) dépend de l'ordre des lignes ;
des sommes exactes donnent les mêmes bits quels que soient l'ordre et le nombre de cœurs, ce que fait PostgreSQL pour
ses agrégats `numeric` (en floats, ceux de `float8` dépendent de l'ordre). `Count(x)`, `Values` et `Quantile` gardent
les valeurs différentes de chaque groupe avec leurs comptes (une table à adressage ouvert) : un groupe d'un million de
lignes à cent valeurs différentes tient cent entrées ; un quantile est la valeur d'un rang, trouvée par **sélection**
(selection : le FIND de Hoare, [Hoare 1961](references.md#les-rapports) : une partition autour de la médiane de trois,
linéaire en moyenne, qui trie le reste après quelques tours, si bien qu'aucune entrée ne la rend quadratique :
[Musser 1997](references.md#les-rapports)). Un `Trunc` est calculé à partir de la date à mesure que chaque ligne est
donnée, à partir des règles du fuseau : la base des fuseaux horaires du système (ses fichiers TZif, [RFC
8536](references.md#les-rapports), dans `$TZDIR` ou `/usr/share/zoneinfo`, que met à jour le package `tzdata` du
système), chaque fuseau lu une seule fois par un processus ; un serveur lit une nouvelle version des règles à son
prochain démarrage, comme le fait PostgreSQL compilé avec les données de fuseaux du système.

**Suivi.** Un `Watch` d'un rapport garde chaque groupe par différence : les sommes, les sommes exactes et les comptes
des sacs ajoutent une ligne qui vient et retirent une ligne qui part ; un groupe dont les lignes changent est remplacé
en entier (son ancienne ligne retirée, sa nouvelle ajoutée), et rien d'autre n'est redemandé. Les `Values` d'un
groupe sont une ligne par valeur au serveur et dans le protocole ; le package les replie en une seule map, si bien
qu'un message donne la map du groupe en entier.

**Bornes.** Les valeurs qu'un groupe garde (`Count(x)`, `Values`, `Quantile`) comptent dans les cellules de la
réponse, la borne de mémoire d'une question au serveur ([limites](limits.md#les-questions)) : au-delà, `Err` de Code
`"too_large"`, jamais un serveur à court de mémoire.

## Les fenêtres : Running, Rank, Prev, Each

Une **window** (une fenêtre : un champ calculé à partir des autres lignes de la réponse) est un champ de `Give` dont
la valeur vient des autres lignes de la réponse, lues dans l'ordre de `Sort` : un total cumulé, une moyenne mobile, la
place de la ligne, la ligne d'avant. Et `Each` coupe les lignes en groupes : les fenêtres repartent de la première
ligne de chaque groupe, et `Limit` est celle de chaque groupe.

```cesia norun
day(d) = date.FormatDate(date.FromUnix(d))
for r in result.Unwrap(cepheus.Find(5, (i, c, n, a, d) -> {
  Where: [[i, Sale.Client, c], [c, Client.Name, n], [i, Sale.Amount, a], [i, Sale.Day, d]],
  Give: {Name: n, Day: d, Amount: a, SoFar: cepheus.Running(cepheus.Sum(a)), Before: cepheus.Prev(a),
         Mean2: cepheus.Running(cepheus.Avg(a), last = 2), Row: cepheus.Running(cepheus.Count())},
  Sort: [d],
}, sales))
  io.Print(day(r.Day), r.Name, r.Amount, r.SoFar, r.Before, r.Mean2, r.Row)
end
(* each client's balance: the windows start again at each client's first sale *)
for r in result.Unwrap(cepheus.Find(5, (i, c, n, a, d) -> {
  Where: [[i, Sale.Client, c], [c, Client.Name, n], [i, Sale.Amount, a], [i, Sale.Day, d]],
  Give: {Name: n, Day: d, Amount: a, Balance: cepheus.Running(cepheus.Sum(a))},
  Sort: [n, d],
  Each: [n],
}, sales))
  io.Print(r.Name, day(r.Day), r.Amount, r.Balance)
end
(* the largest sale of each client: Limit is each group's *)
io.Print(cepheus.Find(4, (i, c, n, a) -> {
  Where: [[i, Sale.Client, c], [c, Client.Name, n], [i, Sale.Amount, a]],
  Give: {Name: n, Amount: a}, Sort: [cepheus.Desc(a)], Limit: 1, Each: [n],
}, sales))
(* the clients by their total, with their places: a window over a report's groups *)
io.Print(cepheus.Find(4, (i, c, n, a) -> {
  Where: [[i, Sale.Client, c], [c, Client.Name, n], [i, Sale.Amount, a]],
  Give: {Name: n, Total: cepheus.Sum(a), Place: cepheus.Rank(), SoFar: cepheus.Running(cepheus.Sum(cepheus.Sum(a)))},
  Sort: [cepheus.Desc(cepheus.Sum(a))],
}, sales))
```

```text
2027-01-31 Ada Martin 10.0 10.0 missing 10.0 1
2027-02-10 Bo Lind 20.0 30.0 10.0 15.0 2
2027-02-10 Ada Martin 30.0 60.0 20.0 25.0 3
2027-03-31 Bo Lind 60.0 120.0 30.0 45.0 4
Ada Martin 2027-01-31 10.0 10.0
Ada Martin 2027-02-10 30.0 40.0
Bo Lind 2027-02-10 20.0 20.0
Bo Lind 2027-03-31 60.0 80.0
Ok([{Name: "Bo Lind", Amount: 60.0}, {Name: "Ada Martin", Amount: 30.0}])
Ok([{Name: "Bo Lind", Total: 80.0, Place: 1, SoFar: 80.0}, {Name: "Ada Martin", Total: 40.0, Place: 2, SoFar: 120.0}])
```

![Six mois dans l'ordre de Sort, chacun avec son total. Le total cumulé d'un mois est la somme de janvier jusqu'à lui : 1 200, 2 000, 3 500... Pour avril, le frame de last = 3 couvre février, mars et avril, dont la moyenne est 1 066,67, et Prev donne les 1 500 de mars.](images/windows-running.svg)

Le 10 février, la vente de Bo vient avant celle d'Ada : `Sort` ordonne les lignes d'un même jour par leurs autres
champs, le montant d'abord (20 avant 30), donc le total cumulé, la ligne d'avant et le numéro de la ligne sont les
mêmes à chaque exécution. La figure montre les mois du [tutoriel 13](tutorials.md#13-un-solde-mensuel-avec-un-total-cumulé-lécart-au-mois-précédent-et-une-moyenne-mobile-sur-3-mois) :
chaque fenêtre lit les lignes dans l'ordre de `Sort`, de la première jusqu'à la ligne, ou les 3 dernières.

- `cepheus.Running(f)` : l'agrégat f sur les lignes depuis la première du groupe de la ligne jusqu'à la ligne (le
  `f(x) OVER (ORDER BY ... ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)` de SQL) ; `cepheus.Running(f, last = n)` :
  sur la ligne et les n - 1 d'avant (`ROWS BETWEEN n - 1 PRECEDING AND CURRENT ROW`), moins pour les premières lignes
  du groupe, comme le **frame** de SQL (le cadre : les lignes qu'un agrégat de fenêtre lit pour une ligne) tient les
  lignes qu'il peut. f est `Sum`, `Avg`, `Min` ou `Max` d'un champ de `Give`, des types que ces agrégats prennent (une
  somme d'ints ou de money, une moyenne d'ints, de floats, de money ou de dates, le plus petit ou le plus grand int,
  money ou date), ou `Count()`, les lignes du frame : `Running(Count())` est le numéro de la ligne, le `row_number()` de
  SQL.
- `cepheus.Rank()` : la place de la ligne dans l'ordre de `Sort` au sein de son groupe, les lignes égales sur les clés
  de `Sort` la partageant et les places qu'elles prennent sautées : 1, 2, 2, 4 (le `rank()` de SQL) ;
  `cepheus.Rank(dense = true)` : aucune sautée, 1, 2, 2, 3 (`dense_rank()`).
- `cepheus.Prev(x)` : le champ x de `Give` dans la ligne d'avant, dans l'ordre de `Sort` au sein du groupe (le
  `lag(x)` de SQL) ; `cepheus.Prev(x, back = n)` : n lignes avant (`lag(x, n)`, le même mois l'an dernier :
  `back = 12`) ; `missing` pour les premières lignes du groupe, comme `lag` donne `NULL`. La valeur de la ligne
  suivante est `Prev` dans l'ordre inverse (le `lead` de SQL).
- `Each: [x, ...]`, une clé de la question à côté de `Sort` et `Limit` : des champs de `Give` qui sont des variables
  ou des `Trunc` (les clés d'un rapport), qui coupent les lignes en groupes (le `PARTITION BY` de SQL). Les fenêtres
  repartent de la première ligne de chaque groupe ; `Limit: k` garde les k premières lignes de chaque groupe et les
  copies de sa k-ième (le `LATERAL (... ORDER BY ... LIMIT k)` de SQL, ou `row_number() OVER (PARTITION BY ...) <=
  k`) ; `Limit: 1` est le `DISTINCT ON` de SQL. Les lignes viennent toujours dans l'ordre de `Sort`, celui de toute la
  réponse : pour avoir les lignes de chaque groupe ensemble, trier d'abord par le groupe.

  | le sucre | sa forme simple | SQL |
  |---|---|---|
  | `cepheus.Running(cepheus.Count())` | (aucune : les lignes du frame comptées) | `row_number() OVER (...)` |
  | `cepheus.Prev(x)` | `cepheus.Prev(x, back = 1)` | `lag(x) OVER (...)` |
  | `Limit: 1, Each: [x]` | (aucune : la Limit de chaque groupe) | `DISTINCT ON (x)` |

- **L'argument d'une fenêtre est un champ de `Give`**, écrit comme `Sort` écrit ses clés : une variable, un agrégat
  ou un `Trunc` que `Give` donne. Ainsi des lignes égales dans l'ordre de `Sort` sont la même ligne, et la valeur d'une
  fenêtre est la même à chaque exécution. Dans un rapport, une ligne est un groupe : le total cumulé des sommes des
  groupes est `Running(Sum(Sum(t)))`, la `Sum` du champ `Sum(t)`, et la moyenne des totaux des trois derniers mois
  `Running(Avg(Sum(t)), last = 3)`, comme SQL écrit `sum(sum(t)) OVER (...)` et `avg(sum(t)) OVER (...)`.
- **L'ordre.** Une fenêtre a besoin de `Sort` (sans lui, `Err` de Code `"invalid"`, jamais des lignes dans un ordre
  que personne n'a choisi). L'ordre de `Sort` est total : ses clés, puis chaque autre champ par son nom, donc
  `Running` compte une par une, dans cet ordre, les lignes égales sur les clés (le `ROWS` de SQL). Le frame par défaut
  de PostgreSQL pour `sum(x) OVER (ORDER BY ...)` est `RANGE` : les lignes égales sur l'`ORDER BY` partagent un seul
  total, celui d'après la dernière d'entre elles ; avec un ordre unique les deux sont les mêmes. `Rank` compare les
  clés données à `Sort`, pas les autres champs.
- **Les pages.** Les fenêtres sont calculées avant `After` et `Limit` : un total cumulé sur la deuxième page continue
  celui de la première, un `Rank` compte les lignes des pages d'avant, un `Prev` lit la dernière ligne de la page
  d'avant. `Each` ne prend pas d'`After` (`Limit` est alors celle de chaque groupe, donc une page n'a pas de dernière
  ligne) : paginer les groupes avec une question à eux, puis demander leurs lignes avec `In`.
- **missing.** Une valeur absente (celle d'un `Optional`, un `Prev` de la première ligne, une variance d'une seule
  valeur) est laissée de côté par `Sum`, `Avg`, `Min` et `Max`, comme SQL laisse de côté `NULL` ; un frame sans
  aucune valeur donne `missing`. `Count()` compte les lignes du frame, quelles que soient leurs valeurs.
- **Les types et l'exactitude.** Comme ceux des agrégats : une somme cumulée d'ints est un Int, de money de la money ;
  une moyenne d'ints un Float, de money de la money de son échelle arrondie au plus proche en s'éloignant de zéro à
  mi-chemin, de dates une date ; à partir de **sommes exactes**, donc une moyenne mobile sur un frame qui glisse a
  les mêmes bits que la moyenne de ses lignes calculée à part. Une somme cumulée au-delà des 63 bits d'un Int est un
  `Err` de Code `"invalid"` qui nomme le champ qu'elle somme (dans une ligne que la réponse donne ; une somme au-delà
  dans une ligne après la page n'est pas une erreur).
- **Les erreurs.** Une fenêtre sans `Sort`, une fenêtre d'un champ que `Give` ne donne pas, une fenêtre comme clé de
  `Sort`, `Running` de `Count(x)`, de `Values` ou d'un quantile, `last` ou `back` hors de 1 à 100 000, `Each` sans
  `Sort`, `Each` sans `Limit` ni fenêtre, `Each` avec `After`, `Each` d'un agrégat, une fenêtre ou `Each` sur un
  rapport avec `Values` : `Err` de Code `"invalid"`, qui le nomme ([erreurs](errors.md)).

**Comment c'est répondu.** Les lignes sont faites comme sans fenêtres (les k premières de l'ordre pour une `Limit`,
lues dans l'index de la première clé quand c'en est un, [pages](#sort-limit-et-after--des-pages)), les lignes de
chaque groupe listées une fois dans l'ordre (un tri par comptage de leurs groupes), et chaque fenêtre est alors un
passage sur chaque groupe, les méthodes de [Leis 2015](references.md#les-fenêtres) : un frame depuis la première
ligne garde son agrégat au fil des lignes (la cumulative aggregation, l'agrégation cumulative) ; un frame des n
dernières lignes ajoute la ligne qui arrive et retire celle qui part (la removable cumulative aggregation, l'agrégation
cumulative qu'on peut retirer), que les sommes exactes permettent sans aucune erreur, là où des sommes de floats
dériveraient ; `Min` et `Max` sur les n dernières lignes, qu'aucune soustraction ne défait, gardent une file des
candidats du frame, chacun plus tard et meilleur que celui d'avant, donc chaque ligne entre et sort une seule fois
([Lemire 2006](references.md#les-fenêtres)). Une fenêtre coûte un passage sur ses lignes, quel que soit son frame. Avec
`Each` et `Limit: k`, chaque groupe garde ses k premières lignes pendant que la question est lue, sur chaque cœur :
pour k jusqu'à 32 dans l'ordre, une ligne mise à sa place et celles au-delà de la k-ième (sauf ses copies) retirées
aussitôt ; pour un k plus grand, au plus 2k lignes, triées pour revenir à ses k premières quand elles sont pleines. Un
binding (une liaison des variables) au-delà de la k-ième du groupe est mis de côté après une seule comparaison, avant
d'être fait ligne : le travail est d'environ une comparaison par ligne, la mémoire de k lignes par groupe. Quand le
champ de `Each` est un lien `[i, Invoice.Client, c]` et le premier champ de `Sort` la date `[i, Invoice.Date, d]`
déclarée `within` lui, les k premières factures de chaque groupe sont lues dans l'index (et celles à égalité avec la
k-ième), et la question est posée sur elles seules : k lignes par groupe, pas chaque facture. Une page
après un curseur ne trie pas les lignes d'avant : un seul passage sur elles donne leur nombre, leurs sommes, leurs
meilleures valeurs et les quelques dernières lignes qu'un frame ou un `Prev` demande, lues dans l'intervalle de la
première clé avant le curseur quand c'est celle d'un index, et la page elle-même est lue comme l'est une page sans
fenêtres.

**Surveillé.** Un `Watch` d'une question avec des fenêtres ou `Each` est refusé (`invalid`) : un total cumulé, une
place ou une ligne d'avant dépend de chaque ligne d'avant, et les premières lignes d'un groupe avec `Each` de chaque
ligne du groupe, donc un seul changement changerait chaque ligne d'après. Surveiller la question sans elles et les
calculer dans le programme, ou redemander `Find` quand le watch dit que les lignes ont changé.

**Les bornes.** Au plus 64 fenêtres par question ; `last` et `back` au plus 100 000 lignes ; les lignes, les clés des
groupes et les valeurs des fenêtres comptent dans les cellules de la réponse ([limites](limits.md#les-questions)) :
au-delà, `Err` de Code `"too_large"`.

## Watch : les questions vivantes

Une **question vivante** (live question) est un `Find` qui reste ouvert. `cepheus.Watch(n, question, db, size = 64, until = missing)`
prend la même question que `Find` et donne un `Ok` de `{Changes, Watch}` : `Changes` est un **channel** de Cesia (une
queue entre fibers, c'est-à-dire une file qui porte des valeurs d'une fiber à une autre, lue par `fiber.Receive` ou
`for` ; le livre de Cesia, chapitre « Fibers ») qui tient au plus `size` messages. Ce qu'il donne est un
**watch** (de l'anglais « surveiller » : la question tenue ouverte). Son premier message est la **réponse**,
`{Group, Rows}` : les lignes que donne `Find` au groupe `Group`. Chaque message suivant est un **changement**,
`{Group, Added, Removed}` : les lignes venues et les lignes parties avec le groupe `Group`, si bien que les lignes
tenues, `Added` ajoutées et `Removed` retirées, sont alors les lignes de `Find` à ce groupe. Chaque message a les quatre
champs ; les deux qu'il n'utilise pas sont `missing`.

```cesia norun
unpaidOf(c) = (i, total) -> {
  Where: [[i, Invoice.Client, c], [i, Invoice.Status, "unpaid"], [i, Invoice.Total, total]],
  Give: {Invoice: i, Total: total},
}
w = result.Unwrap(cepheus.Watch(2, unpaidOf(ada), db))
io.Print(fiber.Receive(w.Changes))
small = result.Unwrap(cepheus.Insert(Invoice, {Client: ada, Total: 45, Status: "unpaid"}, db))
result.Unwrap(cepheus.Update(Invoice, small, {Status: "paid"}, db))
io.Print(fiber.Receive(w.Changes))
io.Print(fiber.Receive(w.Changes))
cepheus.Close(w)
```

```text
Ok({Group: 65, Rows: [{Invoice: 65588, Total: 80.5}], Added: missing, Removed: missing})
Ok({Group: 66, Rows: missing, Added: [{Invoice: 65596, Total: 45.0}], Removed: []})
Ok({Group: 67, Rows: missing, Added: [], Removed: [{Invoice: 65596, Total: 45.0}]})
```

- Un changement ne vient que quand les lignes changent, et seulement une fois son groupe sur le disque du serveur (G1) :
  un écran ne montre jamais une écriture qu'un crash pourrait défaire.
- Les lignes sont celles de `Find`, avec leurs répétitions : un `Give` qui laisse de côté une variable donne une ligne
  pour chaque binding, comme le fait `Find`. Les agrégats (`Sum`, `Count`, `Min`, `Max`, et ceux d'un rapport :
  `Avg`, `Values`, `Quantile`...) se suivent aussi : un changement retire alors l'ancienne ligne d'un groupe et ajoute
  la nouvelle. Une écriture qui fait passer la `Sum` d'un groupe au-delà des 63 bits d'un Int finit ce watch avec
  l'`Err` de `Find` (`"invalid"`, qui nomme le champ), comme une qui apporte une date dont le `Trunc` commence avant la
  plus petite date ; les autres watches du programme continuent.
- **La première réponse n'est jamais vieille.** Elle contient chaque écriture confirmée avant que le watch soit demandé,
  quel que soit celui qui l'a écrite et sur n'importe quelle connexion, comme un `Find` fait à ce moment ; c'est vrai du
  premier watch d'une question, de celui qui le rejoint, et de celui redemandé après une connexion coupée. Un programme
  peut donc lire les droits d'une personne par un `Watch` et agir dès son premier message. Sur une
  [replica](server.md#une-replica), c'est l'état le plus récent de la replica : une écriture confirmée par le primary
  pendant son retard peut manquer, comme pour un `Find` fait là. Le watch d'une vue passée (`cepheus.At`) donne, par
  nature, la réponse à ce moment passé.
- **Pas de trou, pas de répétition.** Quand la connexion casse ou que le serveur redémarre, le watch reprend de
  lui-même au groupe de son dernier message : le serveur répond que rien de ce que lit la question n'a changé depuis
  (et rien ne vient), ou par la réponse à son groupe le plus récent, que le package transforme en changement à partir
  des lignes qu'il tient. Le programme ne voit ni trou ni message deux fois.
- **Une fiber lente ne retient personne.** Chaque fiber qui suit une question garde sa propre queue de 256 messages
  dans le package ; celle qui prend plus de retard perd cette queue et reçoit à nouveau la réponse entière,
  `{Group, Rows}`, à sa prochaine lecture, plutôt que chaque changement manqué. Au serveur, une connexion qui tient
  plus de 8 MiB de messages qu'elle n'a pas encore pris termine ses watches par `"lagging"` (« en retard »), et le
  package relance le watch depuis son dernier groupe. Les écritures n'attendent jamais un watch.
- **Un seul watch par question.** Toutes les fibers du programme qui suivent la même question (les mêmes patterns,
  constantes et `Give`) partagent un seul watch : le serveur calcule ses changements une fois, et le package donne à
  chaque fiber sa copie. Une fiber qui rejoint un watch calculé au serveur coûte un aller-retour, partagé par toutes
  celles qui le rejoignent en même temps, pour que sa première réponse contienne chaque écriture confirmée avant ; sur
  la machine du serveur, elle n'en coûte aucun.
- **Où c'est calculé**, comme pour `Find` : sur la machine du serveur, dans le programme, à partir des groupes qu'il
  suit pour ses lectures locales (il calcule les changements de chaque frame pendant que le serveur la force sur le
  disque, et les donne une fois qu'elle est durable) ; ailleurs au serveur, qui les pousse. Les watches d'un fork se
  calculent dans le fork, à chacune de ses écritures.
- `cepheus.Close(w)` termine le watch : son channel se ferme une fois son dernier message pris. Un watch ne se termine
  de lui-même que quand sa base est fermée ou que son token n'a plus le droit de lire la base : le channel se ferme, et
  le `cepheus.Watch` suivant de cette question dit pourquoi.
- `until`, un channel, termine le watch dès qu'il se ferme, comme le fait `cepheus.Close(w)`. Un écran vivant de
  `std/live` de Cesia en donne un, `s.Ended`, qui se ferme quand sa page s'en va : son affichage est alors
  `live.Show("unpaid", cepheus.Watch(1, unpaidOf(c), db, until = s.Ended)?.Changes)`, et le watch se termine avec la
  page.

**Comment un changement se calcule.** Une question est un join de patterns (une conjunctive query, une requête faite de
conditions qui doivent toutes être vraies). Quand un groupe ajoute des faits, les nouvelles lignes sont les bindings
qui utilisent un fait ajouté dans au moins un pattern ; chacun est trouvé une fois, au premier pattern qui correspond à
un fait ajouté (les patterns d'avant lui lisent la base sans les faits du groupe, ceux d'après avec eux), chaque partie
une seule recherche dans les index, ce fait fixé : la **delta query** (la requête du changement) d'Ammar, McSherry,
Salihoglu et Joglekar (2018), menée par le même Generic Join que `Find`. Les faits retirés donnent de la même façon les
lignes retirées, sur la base d'avant le groupe. `Sum` et `Count` suivent par différence ; `Min` et `Max` sont
redemandés pour la clé dont l'extremum est parti. Les questions qui ne diffèrent que par leurs constantes (les factures
impayées de chaque client) partagent un seul **template** (un modèle de question, dont les constantes deviennent des
paramètres) : le changement d'un fait se calcule une fois et ses lignes vont aux watches dont les constantes leur
correspondent, si bien qu'un groupe coûte autant avec 10 watches qu'avec 10 000.

![À gauche, le groupe 66 ajoute la facture impayée 65596 d'Ada, de total 45, et le groupe 67 la marque payée. Au milieu, le template unpaidOf(c) et ses trois motifs calcule chaque changement une fois (la delta query). À droite, la watch de c = ada, partagée par les fibers A et B, reçoit les lignes ; celle de c = bo ne reçoit rien. En dessous, les trois messages que reçoit la fiber A : la réponse au groupe 65, puis la facture 65596 ajoutée au groupe 66, puis retirée au groupe 67.](images/watch-flow.svg)


### Sort et Limit dans un watch

`Watch` prend `Sort` et `Limit` comme `Find` : à chaque message ses lignes sont celles de `Find` avec les mêmes `Sort`
et `Limit` au groupe du message (les k premières lignes dans l'ordre, et les copies de la k-ième), et chaque message
donne ses lignes dans l'ordre : les `Rows` d'une réponse, les `Added` et les `Removed` d'un changement, chacun trié.
Les messages gardent leurs deux formes, si bien qu'un lecteur de watch en lit un avec `Sort` comme un autre ; les
lignes tenues restent un ensemble auquel on ajoute `Added` et dont on retire `Removed` : une page qui les montre dans
l'ordre place `Added` à sa place ou retrie les k lignes (`std/live` tient les lignes d'un affichage comme un
ensemble).

```cesia norun
top2 = (i, total) -> {
  Where: [[i, Invoice.Total, total]],
  Give: {Invoice: i, Total: total},
  Sort: [cepheus.Desc(total)],
  Limit: 2,
}
w = result.Unwrap(cepheus.Watch(2, top2, db))
io.Print(fiber.Receive(w.Changes))
big = result.Unwrap(cepheus.Insert(Invoice, {Client: bo, Total: 500, Status: "paid"}, db))
io.Print(fiber.Receive(w.Changes))
result.Unwrap(cepheus.Update(Invoice, big, {Total: 5}, db))
io.Print(fiber.Receive(w.Changes))
cepheus.Close(w)
```

```text
Ok({Group: 67, Rows: [{Invoice: 65587, Total: 1200.0}, {Invoice: 65588, Total: 80.5}], Added: missing, Removed: missing})
Ok({Group: 68, Rows: missing, Added: [{Invoice: 65597, Total: 500.0}], Removed: [{Invoice: 65588, Total: 80.5}]})
Ok({Group: 69, Rows: missing, Added: [{Invoice: 65588, Total: 80.5}], Removed: [{Invoice: 65597, Total: 500.0}]})
```

- Une ligne qui vient avant la dernière ligne de la fenêtre (window : les k lignes que le watch tient) y entre, et
  pousse dehors les lignes au-delà de la k-ième ; une ligne de la fenêtre qui part est remplacée par la suivante de
  l'ordre, que le watch lit par un seul `Find` des lignes d'après sa dernière (`After` elle, `Limit` les lignes qui
  manquent) au groupe du changement. Le watch tient k lignes, jamais toute la réponse, et sa première réponse coûte une
  page.
- Une ligne de la fenêtre dont les champs changent part et revient avec ses nouveaux champs dans le même changement, à
  sa nouvelle place (ou pas du tout, quand sa nouvelle place est au-delà de la k-ième). Une écriture qui ne change rien
  à la fenêtre (une ligne au-delà de la k-ième, un fait qu'aucune ligne de la question ne lit) ne donne aucun message.
- `Sort` sans `Limit` garde toutes les lignes de la réponse, dans l'ordre.
- Refusés, `invalid` : `After` (les lignes d'un watch sont les premières de son ordre, à mesure qu'elles changent),
  `Limit` sans `Sort` (l'ordre du moteur n'est pas un ordre qu'un watch peut garder), `Sort` ou `Limit` avec des
  agrégats, un `Limit` de plus de 100 000 lignes (comme pour `Find`). Face à un serveur d'une version antérieure
  (protocole 4 ou plus ancien), un tel watch est refusé dans le programme, jamais envoyé : « this server speaks
  protocol 4: a watch with Sort and Limit needs a server of protocol 5 ». Un watch sans eux part comme avant.
- **Ce qu'il coûte.** Un changement coûte les delta queries ci-dessus, comme pour tout watch, plus la comparaison de
  chaque ligne qu'elles ajoutent ou retirent avec la dernière ligne de la fenêtre, $O(d \log k)$ pour $d$ lignes, plus un
  `Find` d'une page quand une ligne quitte la fenêtre. Sur l'application du [guide](app.md#9-le-tableau-de-bord-en-direct),
  les dix derniers paiements de son tableau de bord : la première réponse en 97 µs contre 6 299 µs pour les paiements des
  dernières 24 heures que la page triait (3 410 lignes tenues au lieu de 10), et un groupe au hub (le fil qui calcule les
  changements) 11,9 µs à la médiane contre 10,0, 18,7 en moyenne contre 13,5 (un paiement repris remplit à nouveau la
  fenêtre : un `Find` d'une page).

**Comment la fenêtre est tenue.** Le watch tient sa fenêtre W (les lignes de `Find` avec `Limit` k) et L, sa dernière
ligne. Une ligne de la réponse est dans W exactement quand elle vient à L ou avant dans l'ordre (toutes les lignes
d'avant la k-ième, et toutes les copies de la k-ième), sauf si W est toute la réponse (moins de k lignes : alors toutes
y sont). Donc, après un groupe, les lignes de la nouvelle réponse à L ou avant sont celles de W, moins les lignes
retirées à L ou avant, plus les lignes ajoutées à L ou avant : les lignes des delta queries, chacune comparée à L. Si
elles sont k ou plus, la nouvelle W est leurs k premières et les copies de la k-ième ; si elles sont moins, chaque
ligne qui manque encore à la nouvelle W vient après L, et un seul `Find` avec `After` L et `Limit` les lignes qui
manquent les donne (un remplissage qui en trouve moins qu'il n'en demande les a toutes trouvées, et W est alors toute
la réponse). `spec/WatchWindow.tla` vérifie la règle : après chaque groupe W est les lignes de `Find`, et TLC la casse
quand on enlève le remplissage, quand la coupe sépare les copies de la k-ième ligne, ou quand « à L ou avant » devient
« avant L » ; `test/live_sim.ml` la vérifie contre `Find` et un oracle à lui à chaque message.

## Règles

Une **règle** dérive des faits à partir de faits, et la base les tient à jour à chaque écriture : « un client qui a une
facture en retard est en retard de paiement » ([règles](rules.md) dit comment, et ce que cela coûte).
`cepheus.Rule(name, n, rule)` en écrit une comme une question : une fonction de `n` variables qui donne
`{Where, Then}`, `Where` ses patterns (et `Above`, `Below`, `Between`), `Then` le fait qu'elle donne pour chaque
réponse. `cepheus.Define(rules, db)` les définit, en un seul groupe :

```cesia norun
Standing = cepheus.Kind("standing", {Overdue: cepheus.Bool()})
db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Client, Invoice, Standing], token = sys.Env("CEPHEUS_TOKEN")))
overdue = cepheus.Rule("overdue", 2, (c, i) -> {Where: [[i, Invoice.Client, c], [i, Invoice.Status, "late"]], Then: [c, Standing.Overdue, true]})
io.Print(cepheus.Define([overdue], db))
late = result.Unwrap(cepheus.Insert(Invoice, {Client: bo, Total: 30, Status: "late"}, db))
io.Print(cepheus.Get(Standing, bo, db))
result.Unwrap(cepheus.Update(Invoice, late, {Status: "paid"}, db))
io.Print(cepheus.Get(Standing, bo, db))
```

```text
Ok(missing)
Ok({Overdue: true})
Ok(missing)
```

- Le fait dérivé est écrit dans le même groupe que la facture qui le donne, et s'en va dans le groupe qui paie la
  facture, puisqu'il n'a pas d'autre preuve : une question le lit comme n'importe quel fait (ici `Get`), et un `Watch`
  de ce fait change avec lui.
- `Define` trouve chaque règle par son nom : une règle déjà définie telle qu'elle est donnée n'écrit rien, une règle
  dont la définition a changé est remplacée ; un programme définit donc ses règles à chaque démarrage, après `Connect`.
  La première définition dérive ce que la règle donne sur les faits déjà là.
- `Then: cepheus.Never` fait une **contrainte** : un groupe qui donnerait une réponse à son `Where` est refusé en
  entier, avec le Code `"invalid"` et le nom de la règle (G18).
- `Where` prend des patterns, `Above`, `Below`, `Between` et `Not` ; `Or`, `In` et `Prefix` sont pour les questions.
  Une variable de `Then` doit être dans un pattern de `Where` hors d'un `Not`, et une règle ne peut pas prendre le nom
  d'une propriété : les deux sont refusés avec le Code `"invalid"`.
- Les règles sont pour les tokens qui écrivent toute la base ([droits](server.md#les-droits-g16)) : une règle lit chaque
  kind.

Le `Where` d'une règle peut tenir `cepheus.Not(...)` : une réponse tient quand aucun fait ne correspond à ses patterns,
ses variables qui ne sont dans aucun autre pattern lui étant propres (« il n'y a pas de facture `j` de `c` qui soit
impayée »). La valeur de `Then` peut être `cepheus.Sum(x)`, `Min(x)`, `Max(x)` ou `Count()` : la règle donne à sa
chose un seul fait, la somme, la plus petite ou la plus grande valeur de `x`, ou le nombre de réponses, tenu à jour
par différence à chaque écriture ([règles](rules.md#la-négation-et-les-agrégats--les-strata)) :

```cesia norun
Books = cepheus.Kind("books", {Due: cepheus.Money(2), Clear: cepheus.Bool()})
db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Client, Invoice, Books], token = sys.Env("CEPHEUS_TOKEN")))
dueOf = cepheus.Rule("due-of", 3, (c, i, t) -> {Where: [[i, Invoice.Client, c], [i, Invoice.Status, "unpaid"], [i, Invoice.Total, t]], Then: [c, Books.Due, cepheus.Sum(t)]})
clear = cepheus.Rule("clear", 3, (c, i, j) -> {Where: [[i, Invoice.Client, c], cepheus.Not([j, Invoice.Client, c], [j, Invoice.Status, "unpaid"])], Then: [c, Books.Clear, true]})
io.Print(cepheus.Define([dueOf, clear], db))
io.Print(cepheus.Get(Books, ada, db))
io.Print(cepheus.Get(Books, bo, db))
owed = result.Unwrap(cepheus.Find(1, (i) -> {Where: [[i, Invoice.Client, ada], [i, Invoice.Status, "unpaid"]], Give: {Invoice: i}}, db))
result.Unwrap(cepheus.Update(Invoice, owed[1].Invoice, {Status: "paid"}, db))
io.Print(cepheus.Get(Books, ada, db))
```

```text
Ok(missing)
Ok({Due: 80.5, Clear: missing})
Ok({Due: missing, Clear: true})
Ok({Due: missing, Clear: true})
```

- Un ensemble de règles où une propriété dépend de sa propre absence (`Not`) ou de son propre agrégat est refusé avec
  le Code `"invalid"`, qui nomme le cycle : une telle règle rendrait fausse sa propre prémisse.
- La propriété d'un agrégat prend une seule valeur, et seule cette règle la donne : une écriture de cette propriété est
  refusée. Une chose sans réponse n'a pas de fait (le `Due` d'Ada s'en est allé avec sa dernière facture impayée). Une
  somme au-delà du plus grand int refuse le groupe ; elle ne repart jamais de l'autre bout.

Une règle calcule aussi : `formula.Bind` et `formula.Test` dans son `Where`, `formula.Over` dans son `Then` (une
médiane, un cumul), `cepheus.Optional` pour un fait qui peut manquer, et une propriété `Errors` pour les codes des
erreurs de ses formules ([formules](formulas.md)). Et une règle peut lire ce que le reasoner EL déduit des axiomes OWL
d'une base (`dl/Type`, `dl/SubClassOf`), mis en marche par `cepheus.Define(dl.El(), db)`
([le reasoner EL](reasoner.md#depuis-cesia)). Les axiomes d'un document RDF chargé parviennent aux règles et au reasoner
par `owl.Mapping()` ([plus bas](#owl-2-rl)).

**Une règle se retire** par son nom : `cepheus.Undefine(names, db)` retire les règles de ces noms en un groupe, et les
faits qu'elles seules dérivaient partent avec elles ; ce que des programmes ont écrit reste. Ici dans une vue de
`Suppose` ([l'historique](#lhistorique--groups-history-at-suppose-revert-et-restore)), pour que la base garde ses
règles :

```cesia norun
q = result.Unwrap(cepheus.Suppose(db))
io.Print(cepheus.Undefine(["clear", "no such rule"], q))
io.Print(cepheus.Get(Books, ada, q), cepheus.Get(Books, ada, db))
io.Print(cepheus.Undefine(["client/City"], q).Error.Code)
cepheus.Close(q)
```

```text
Ok(missing)
Ok(missing) Ok({Due: missing, Clear: true})
invalid
```

Un nom qu'aucune règle ne porte n'est pas une erreur, et quand aucun n'est celui d'une règle, rien n'est écrit ; le nom
d'une propriété est un `Err` de Code `"invalid"`, et rien n'est retiré. `Undefine(["dl/el"], db)` arrête le reasoner EL.

Quand il ne reste aucune règle, tous les faits que les règles dérivaient partent.

Une règle peut nommer une chose par son numéro, tant que cette chose est elle-même : quand une règle ou un programme
l'a faite la même qu'une autre (`cepheus.Same`), `Define` est un `Err` de Code `"invalid"`, et de même, plus tard, une
écriture qui ferait d'une chose qu'une règle nomme la même qu'une autre.

## OWL 2 RL

**OWL 2** est le langage des **ontologies** du W3C : une ontologie dit ce que veulent dire les mots d'un domaine de
connaissance, ses **classes** (« un professeur est une personne ») et ses propriétés (« le directeur de thèse, advisor,
est un professeur », « un e-mail est celui d'une seule personne »). **OWL 2 RL** en est la partie que des règles
calculent entièrement : le W3C la donne sous forme de 78 règles ([règles](rules.md#owl-2-rl-une-bibliothèque-de-règles) dit
comment Cepheus tient chacune). Depuis Cesia, c'est le package `owl`, à côté de `cepheus`, que le programme prend
aussi :

```toml
take = ["cesia/cepheus", "cesia/cepheus/owl"]
```

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus/owl
use std/list

Person = cepheus.Kind("person", {Name: cepheus.Text(), Email: cepheus.Text(many = true), Advisor: cepheus.Link(many = true)})
Label = cepheus.Kind("label", {Name: cepheus.Text(unique = true)})
onto = result.Unwrap(cepheus.Fork(cepheus.Empty, [owl.Vocabulary, Person, Label]))
io.Print(cepheus.Define(owl.Rl(), onto))
(* the ontology: a professor is a person; an advisor is a professor; an e-mail is one person's *)
c = result.Unwrap(cepheus.Write([
  cepheus.Add(cepheus.New(1), Label.Name, "Person"), cepheus.Add(cepheus.New(2), Label.Name, "Professor"),
  cepheus.Add(cepheus.New(2), owl.SubClassOf, cepheus.New(1)),
  cepheus.Add(cepheus.New(3), owl.Property, Person.Advisor), cepheus.Add(cepheus.New(3), owl.Range, cepheus.New(2)),
  cepheus.Add(cepheus.New(4), owl.Property, Person.Email), cepheus.Add(cepheus.New(4), owl.InverseFunctional, true)], onto)).Things
(* two records of one professor, the same e-mail in both, and a student whose advisor is the first *)
r = result.Unwrap(cepheus.Write([
  cepheus.Add(cepheus.New(1), Person.Email, "ada@uni.org"), cepheus.Add(cepheus.New(2), Person.Email, "ada@uni.org"),
  cepheus.Add(cepheus.New(2), Person.Name, "Ada"), cepheus.Add(cepheus.New(3), Person.Advisor, cepheus.New(1))], onto)).Things
io.Print(cepheus.Same(r[1], onto))
io.Print(cepheus.Get(Person, r[1], onto))
io.Print(list.Sort(result.Unwrap(cepheus.Get(owl.Vocabulary, r[2], onto)).Type), "are", c[1], "and", c[2])
(* a class disjoint from Person: Ada in it is refused *)
io.Print(cepheus.Write([cepheus.Add(cepheus.New(1), owl.DisjointWith, c[1]), cepheus.Add(r[1], owl.Type, cepheus.New(1))], onto))
result.Unwrap(cepheus.Write([cepheus.Retract(r[2], Person.Email, "ada@uni.org")], onto))
io.Print(cepheus.Same(r[1], onto), cepheus.Get(Person, r[1], onto))
```

```text
Ok(missing)
Ok([65542, 65543])
Ok({Name: "Ada", Email: ["ada@uni.org"], Advisor: []})
[65538, 65539] are 65538 and 65539
Err({Kind: "cepheus", Code: "invalid", Message: "constraint owl/cax-dw: [#65545 owl/DisjointWith #65538] [#65542 owl/Type #65545] [#65542 owl/Type #65538]"})
Ok([65542]) Ok({Name: missing, Email: ["ada@uni.org"], Advisor: []})
```

- **Le vocabulaire** est un kind comme un autre, nommé `owl` : `owl.Vocabulary`, donné à `Connect` (ou à `Fork`) avec
  les kinds propres du programme, déclare ses propriétés `owl/Type`, `owl/SubClassOf` et les autres (les mêmes que
  déclare la bibliothèque du moteur : [le vocabulaire](rules.md#le-vocabulaire)), et chacune est un nom du package :
  `owl.SubClassOf`. Une classe est une chose de la base, comme une autre ; une ontologie est faite de faits, écrits
  avec `Write`, versionnés comme les autres.
- **Un axiome sur une propriété** (une affirmation de l'ontologie) est un fait de sa **description**, une chose à part
  dont l'`owl.Property` est la propriété : `[d, owl.Property, Person.Advisor]`, puis `[d, owl.Range, professor]`. Une
  propriété d'un kind, écrite là où va un lien, est son id dans la base (relue, elle est cet Int).
- **`owl.Rl()` est une donnée** : une liste de 63 maps `{Rule, Library}`, une par règle, nommée `owl/` suivi du nom du
  W3C (`owl/cax-sco`). `Define` prend la définition de chaque règle dans la bibliothèque du moteur, pour cette base,
  crée une seule fois les choses owl:Thing et owl:Nothing (leur `owl.Builtin` est `"Thing"` et `"Nothing"`), et
  définit les règles en un seul groupe, comme n'importe quelles règles : un programme les définit à chaque démarrage, et
  la seconde fois n'écrit rien. C'est une liste comme une autre : `list.Filter` en garde une partie.
- **Un document chargé** ([Load](#les-documents-rdf--load-loads-et-dump)) écrit ces axiomes dans la forme RDF d'OWL,
  sur les choses de ses IRI. `owl.Mapping()`, une liste de règles comme celle d'`owl.Rl()`, les donne au vocabulaire
  ci-dessus : un programme définit les deux, `Define(list.Concat(owl.Mapping(), owl.Rl()), db)`, pour qu'on raisonne
  sur le document (ou `owl.Mapping()` avec `dl.El()` :
  [le reasoner EL](reasoner.md#un-document-chargé--owlmapping)). `Define` met d'abord en place le vocabulaire de RDF ;
  aucune règle du mapping n'a de propriété variable, si bien qu'un `Not` ou un agrégat peut vivre à côté.
- **Des choses rendues une seule.** `owl/prp-ifp` a fait des deux fiches une seule chose : `cepheus.Same(x, db)` donne
  la **classe** de x, les choses que les règles ont rendues identiques à x. Les faits d'une classe sont gardés sur
  l'une d'elles, et `Get`, `Find` et `Watch` lisent n'importe quelle chose d'une classe comme celle-là : le nom écrit
  sur la seconde fiche se lit sur la première. L'e-mail retiré, ce sont de nouveau deux choses.
- **Refus.** Une contrainte d'OWL 2 RL (ici `owl/cax-dw` : aucune chose dans deux classes disjointes) refuse son groupe
  en entier, avec le Code `"invalid"` et le nom de la règle. Une règle du programme qui donne la liste de l'un des
  templates de la bibliothèque (`owl.IntersectionOf`, `owl.HasKey` : des règles sur tous les membres d'une liste à la
  fois) est refusée par `Define` : seule une écriture change une telle liste.
  Aucune règle à côté de celles d'OWL 2 RL ne peut tenir un `Not` ou un agrégat : ses règles sur une propriété qui est
  une variable peuvent donner n'importe quelle propriété, et une telle règle pourrait donc lire sa propre absence. C'est
  pourquoi cet exemple tourne sur un [fork](#les-forks) : la base du chapitre tient les règles avec `Not` et `Sum` plus
  haut. `owl.Rl()` sans le vocabulaire, ou un nom qui n'est pas l'une de ses règles, est un `Err` de Code `"invalid"`.
- **Droits.** Les règles d'OWL 2 RL lisent des propriétés qui sont des variables, si bien que ce qu'elles donnent peut
  venir de n'importe quel kind : un token ne le lit, et ne lit `Same`, que s'il lit chaque kind
  ([droits](server.md#les-droits-g16)) ; `Define` demande un token qui écrit toute la base. Un token de certains kinds
  reçoit `denied` pour `Same`, pour une question et pour `Define`, et ne reçoit de `Get` aucun des faits que les règles
  peuvent donner : il n'apprend aucune égalité.
- **Sécurité.** Rien de nouveau n'est décodé : les maps de `owl.Rl()` ne font que nommer des règles, que `Define` prend
  dans la bibliothèque du moteur (un nom qui lui manque est un `Err`), et le writer (le seul thread qui applique les
  groupes de la base) les vérifie comme n'importe quelle règle, sous les budgets des règles (une tempête d'égalités
  coûte n − 1 faits, jamais n², [règles](rules.md#légalité--des-classes-de-choses-égales)). `Same` par le réseau pose au
  serveur au plus deux questions, chacune sous son budget de question.

## Fichiers

Un **kind de fichiers** garde des fichiers dans la base : `Scans = cepheus.Files("scan")` est un kind avec les champs
`Name`, `Size`, `Type`, `Owner` et `Content`, donné à `Connect` comme n'importe quel autre.
`cepheus.Put(Scans, name, bytes, db, type, owner, cold)` stocke un fichier et donne son id une fois ses octets et ses
faits sur le disque du serveur ; `cepheus.Read(Scans, id, db, from, len)` donne ses octets, tous ou un intervalle
(seuls les chunks, les morceaux du fichier, qui sont sous cet intervalle sont lus) ; `cepheus.List(Scans, db)` ses
fichiers (un `Find`) ; `cepheus.Delete(Scans, id, db)` retire ses faits ([supprimer une chose](#supprimer-une-chose)) ;
`cepheus.Erase(owner, db)` détruit la clé
d'un propriétaire, après quoi chaque fichier qu'il possédait est illisible, partout où ses octets sont allés (un
`Erase` avec un kind le fait aussi, pour chaque chose effacée : [effacer une chose](#effacer-une-chose--le-droit-à-loubli)). Les droits
d'un token sur le kind sont ses droits sur les fichiers. Comment les octets sont gardés (des chunks stockés une seule
fois, compressés, scellés, vérifiés à chaque lecture) : [le vault](vault.md).

```text
Scans = cepheus.Files("scan")
db = cepheus.Connect("cepheus://srv1:7400/shop", [Client, Scans], token = sys.Env("CEPHEUS_TOKEN"), ca = "/etc/cepheus/ca.pem")?
f = cepheus.Put(Scans, "2026-11.pdf", sys.Read("2026-11.pdf")?, db, type = "application/pdf", owner = ada)?
head = cepheus.Read(Scans, f, db, from = 0, len = 1024)?
```

## Supprimer une chose

`cepheus.Delete(kind, id, db, by = 0, why = "")` supprime une chose d'un kind, le `DELETE` de SQL : au serveur, ses
faits de ce kind (chaque valeur de chaque champ du kind) sont retirés, et chaque lien qui nomme le kind et pointe vers
elle fait ce que dit son `onDelete`, le tout en un seul groupe : un `Ok` du numéro du groupe, ou un `Err` et rien
d'écrit.

```cesia norun
Order = cepheus.Kind("order", {Client: cepheus.Link(to = "client"), Total: cepheus.Money(2)})
Line = cepheus.Kind("line", {Order: cepheus.Link(to = "order", onDelete = "cascade"), Price: cepheus.Money(2)})
db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Client, Invoice, Order, Line], token = sys.Env("CEPHEUS_TOKEN")))
order = result.Unwrap(cepheus.Insert(Order, {Client: ada, Total: 30}, db))
for price in [10, 20]
  result.Unwrap(cepheus.Insert(Line, {Order: order, Price: price}, db))
end
io.Print(cepheus.Insert(Order, {Client: order, Total: 1}, db).Error.Message)
io.Print(cepheus.Delete(Client, ada, db).Error.Message)
io.Print(cepheus.Delete(Order, order, db))
io.Print(cepheus.Find(1, (l) -> {Where: [[l, Line.Order, order]], Give: {Line: l}}, db))
```

```text
order/Client links to client things only, and #65599 is not one
the client #65586 cannot be deleted while the order #65599 links to it (order/Client: refuse)
Ok(81)
Ok([])
```

- **refuse** (par défaut) : un groupe qui laisse une chose qui n'est plus du kind alors qu'un lien de `"refuse"` pointe
  encore vers elle est refusé en entier, avec le Code `"invalid"`, qui nomme le kind, la chose, une chose qui pointe
  vers elle et la propriété.
- **cascade** : la chose qui pointe est supprimée aussi, dans le kind de son lien (`Line.Order` est du kind line), comme
  `Delete` le ferait, et les liens vers elle suivent à leur tour ; une chose atteinte deux fois n'est suivie qu'une
  fois, si bien qu'un cycle (deux choses qui pointent l'une vers l'autre, une chose qui pointe vers elle-même, un arbre
  de catégories) se termine.
- **clear** : le lien est retiré ; la chose qui pointe garde ses autres champs.

Exactement : une chose **cesse d'être** d'un kind quand un groupe la laisse sans aucun fait du kind qu'une écriture a
affirmé, quoi que ce soit qui l'ait fait, un `Delete` ou le `Retract` de son dernier champ ; les liens suivent leur
`onDelete` de la même façon. Un `Delete` d'une chose sans fait du kind ne change rien (un `Ok`, son groupe n'écrit
aucun fait). Les faits qu'un `Delete` et ses liens lisent et retirent sont au plus le budget de travail du groupe, un
million pour un seul `Delete` (10 x (100 000 + 100 par opération), le budget des règles) : au-delà, le groupe est
refusé en entier, Code `"invalid"`, et rien n'est fait ; supprimez d'abord les choses qui pointent, dans des groupes à
elles. Les choses qui pointent vers une chose sont trouvées par l'index par valeur, qui tient chaque fait : une seule
recherche par propriété de lien, quel que soit leur nombre.
Les règles voient un `Delete` comme les retraits qu'il
fait : ce qu'elles dérivent suit, et un `Never` est vérifié sur l'état d'après. `Watch` les voit comme n'importe quel
changement : les lignes qu'ils emportent. Une chose supprimée reste dans l'historique, comme chaque groupe. Supprimer
des choses d'un kind demande un token qui peut ajouter à ce kind et à chaque kind qu'une cascade ou un clear peut
atteindre à partir de lui, et lire chaque kind dont les liens le refusent (G16) : refusé en entier sinon, avant que
rien ne soit fait. Aucune règle ne donne un lien qui nomme un kind (un ensemble de règles qui le ferait est refusé à
`Define`).

Les liens d'un kind sont déclarés par `Connect` (et `Fork`) avec le kind : une propriété qui n'a pas de `to` dans la base
le reçoit, et le serveur vérifie chaque valeur qu'elle tient déjà (un `Err` qui en nomme une qui n'est pas une chose du
kind) ; une qui nomme un autre kind, ou un autre `onDelete`, est un `Err` à `Connect` (les changer est une migration,
pas encore construite). Un `Link()` sans `to` accepte une base où un autre programme en a déclaré un : ses écritures
sont vérifiées de la même façon.

Il y a un seul `Delete`, pour chaque kind. Sur un kind de [fichiers](#fichiers), il fait ce qu'il a toujours fait, les
faits d'un fichier retirés, avec deux vérifications à lui : le groupe est refusé, Code `"conflict"`, si le fichier a
changé entre-temps, et une chose qui n'est pas un fichier du kind est un `Err` de Code `"missing"` ; ses octets restent
dans le vault tant que l'historique les cite.

## Effacer une chose : le droit à l'oubli

`cepheus.Erase(id, db, kind = K, by = 0, why = "")` fait ce que fait `Delete(K, id, db)`, et plus : la chose, et chaque
chose qu'un `cascade` supprime avec elle, est effacée. Ses champs du kind quittent l'état tout de suite ; au compactage
suivant (le merge suivant, dans les `erase_within` secondes, une heure par défaut, ou au démarrage suivant du serveur)
ils quittent aussi l'historique sur le disque, dans chaque groupe jusqu'à celui-ci : le journal, les runs, la copie
d'un replica, le log d'un cluster Raft. Le groupe garde qui, pourquoi et quand, et le serveur détruit la clé du vault
de chaque chose effacée qui possède des fichiers. Un `Ok` du numéro du groupe ; un lien en `"refuse"` le refuse comme
il refuse un `Delete`.

```text
Visit = cepheus.Kind("visit", {Page: cepheus.Text(), At: cepheus.Date()}, keep = 30)
db = cepheus.Connect("cepheus://srv1:7400/shop", [Client, Order, Line, Visit], token = sys.Env("CEPHEUS_TOKEN"), ca = "/etc/cepheus/ca.pem")?
g = cepheus.Erase(order, db, kind = Order, why = "a request to be forgotten")?   # its lines too (onDelete = "cascade")
cepheus.Get(Order, order, db)?                                                     # missing, at once
```

Un retrait cache une valeur de l'état, et l'historique la garde ; `Erase` la sort aussi de l'historique, comme le droit
à l'effacement du RGPD (article 17) le demande pour les données d'une personne. Une fois son groupe durable,
l'effacement est noté (`DIR/erasures`), et au compactage suivant chaque valeur d'une chose effacée, d'un champ de son
kind, dans chaque groupe jusqu'à celui de l'effacement, quitte :

- le **journal** : chaque segment plus ancien qui tient un tel changement est réécrit sans lui, à côté de l'ancien, puis
  renommé par-dessus (une panne laisse l'ancien segment ou le nouveau, entier). Chaque groupe reste, avec son numéro,
  son heure, `by` et `why` ; un groupe qui a perdu des changements en garde une trace ;
- les **runs** : un merge complet les réécrit en un seul, dont le dictionnaire ne tient aucun texte que seules des
  valeurs effacées tenaient ; l'index de recherche perd leurs mots dans le même merge ;
- la **copie d'un replica** et chaque membre d'un **cluster Raft**, qui compactent leurs propres fichiers ; le log Raft
  et le commit buffer du serveur lâchent les frames une fois que chaque membre tient ce qui suit
  ([serveur](server.md#effacement-et-rétention)) ;
- le **vault** : la clé de chaque chose effacée qui possède des fichiers est détruite tout de suite, sur chaque serveur
  qui applique le groupe : ses fichiers sont illisibles partout où leurs octets sont allés ([le vault](vault.md)).

Le compactage a lieu après le premier merge que des changements amènent après l'effacement (pas les octets de quelques longs textes), dans les `erase_within` secondes au plus tard, au
démarrage suivant du serveur, ou à `cepheus compact DIR` sur une base qu'aucun serveur ne tient. Comme le `DELETE` et
le `VACUUM` de PostgreSQL, les octets partent quand les fichiers sont réécrits, pas quand l'effacement reçoit sa
réponse.

**La place sur le disque** revient au compactage, pas avant : d'ici là chaque `Erase` ajoute un groupe (avec les valeurs
qu'il retire), et le compactage lui-même a besoin de place à côté des anciens fichiers, pour un run de tout ce qui
reste et pour un segment à la fois. 1 000 notes de 2 000 octets, un groupe chacune, dans un run : 4,2 MB sur le
disque ; 6,1 MB une fois 900 effacées une à une ; 0,7 MB après le compactage. Ce qui reste est ce qui n'a pas été
effacé, une fois dans le journal et une fois dans le run, et 100 à 200 octets environ pour chaque groupe jamais écrit,
effacé ou non : son numéro, son heure, qui, pourquoi, et la marque qu'il a perdu des faits. Effacer beaucoup de petites
choses, un groupe chacune, ne rend donc que peu de place, ou aucune ; effacez-en de grandes, ou plusieurs dans un
groupe. Un disque plein fait attendre le compactage, et ne garde jamais la base fermée
([l'ouverture](operations.md#louverture-et-la-recovery)).

**Ce qui n'est pas effacé**, dit clairement :

- **Une sauvegarde prise avant le compactage** tient les valeurs, entières : Cepheus ne peut pas atteindre une copie
  hors de son répertoire de données. Une sauvegarde prise entre l'effacement et son compactage tient les valeurs et
  l'effacement : restaurée jusqu'à sa fin, son premier démarrage les compacte ; restaurée à un groupe d'avant
  l'effacement, elles reviennent. Ne gardez pas les sauvegardes plus longtemps que le délai que vous promettez, ou
  effacez de nouveau après une restauration. Une copie faite autrement (un export, un log, le cache d'un programme) est
  au programme d'effacer.
- **Les blocs libres du système de fichiers** : les anciens segments et runs sont supprimés, pas écrasés ; leurs octets
  restent sur le disque jusqu'à ce qu'il réutilise les blocs (un disque chiffré les rend illisibles une fois sa clé
  partie).
- **Le groupe** : son numéro, son heure, `by` et `why` restent (n'écrivez aucune donnée personnelle dans `why`), et le
  numéro de la chose aussi, que les liens d'autres choses peuvent encore nommer.
- **Les autres kinds et les liens** : les champs de la chose d'un autre kind restent (`Erase` de nouveau avec ce kind).
  Un lien vers elle depuis une autre chose suit son `onDelete` : `"refuse"` refuse l'effacement, `"cascade"` efface
  aussi la chose qui pointe, `"clear"` retire le lien, dont l'ancienne valeur (un nombre) reste dans l'historique.
- **Les valeurs que des règles ont dérivées de valeurs effacées sur d'autres choses** : elles quittent l'état à
  l'effacement (les règles ne les donnent plus) ; leurs anciennes entrées dans l'historique restent.

Un kind peut être **gardé** un nombre de jours, comme `Visit` plus haut : `Connect` le déclare (le fait
`cepheus/keep` de chacune de ses propriétés), et toutes les heures le serveur efface les choses du kind faites il y a
plus de 30 jours, comme le fait `Erase` : leurs champs quittent le disque au compactage qui suit, pas seulement les
réponses. Il faut un serveur de protocole 12.

## Changer ses données : Rename, Migrate, Drop, Alter

Une nouvelle version d'un programme donne ses changements du schéma à `Connect` (ou `Fork`), qui les fait avant de
déclarer les kinds : chacun ne fait rien une fois fait, et le programme qui démarre le premier les fait pendant que les
autres attendent.

```text
Client = cepheus.Kind("client", {FullName: cepheus.Text(), Age: cepheus.Int(), Home: cepheus.Link(to = "town")})
Changes = [cepheus.Rename("Name", Client.FullName), cepheus.Migrate(Client.Age, (x) -> text.Number(x)),
           cepheus.Drop(Client, "Fax"), cepheus.Alter(Client.Home)]
db = cepheus.Connect("cepheus://srv1:7400/shop", [Town, Client], token = sys.Env("CEPHEUS_TOKEN"), migrations = Changes)?
```

`Rename(from, to)` garde l'id et les valeurs du champ ; `Migrate(field, fn)` remplit une nouvelle propriété du type
que le kind déclare pour le champ, `fn` donnant chaque valeur (`missing` : aucune ; un `Err` arrête le changement, qui
reprend au démarrage suivant), pendant que les écritures continuent ; `Drop(kind, name)` cache un champ tout de suite
et retire ses valeurs ensuite (elles restent dans l'historique) ; `Alter(field)` donne au champ ce que le kind déclare
de `unique`, `to`, `onDelete`, `within` et `search`. `cepheus.Change(changes, db)` les fait sur une base déjà
connectée. Un programme qui déclare encore l'ancien schéma reçoit un `Err` de code `"invalid"` qui dit ce qu'est devenu
le nom. [Changer ses données](changes.md) raconte comment se déroule un changement de type, et ses limites.

## Les bases en mémoire et Expire

Une base tenue en mémoire seulement (`memory = true` dans `cluster.toml`, ou `cepheus db add NOM --memory`) se
connecte et s'écrit comme une autre ; un redémarrage de son serveur la démarre vide ([les bases en
mémoire](server.md#les-bases-en-mémoire-et-expire)). Ses choses peuvent avoir une durée de vie, en secondes, comme
l'`EXPIRE` de Redis : donnée à l'insertion, ou plus tard ; une fois passée, la chose disparaît tout de suite de chaque
réponse (un `Get`, un `Find`, un `Watch`), supprimée comme `Delete` la supprime. Un nombre négatif de secondes
l'enlève (le `PERSIST` de Redis).

```text
Session = cepheus.Kind("session", {User: cepheus.Link(to = "user"), Token: cepheus.Text(unique = true)})
sessions = cepheus.Connect("cepheus://srv1:7400/sessions", [Session], token = sys.Env("CEPHEUS_TOKEN"))?
s = cepheus.Insert(Session, {User: ada, Token: t}, sessions, expire = 1800)?
cepheus.Expire(s, 1800, sessions)?   (* seen again: another half hour *)
```

`cepheus.Expire(id, seconds, db)` donne une `Err` de code `"invalid"` sur une base sur le disque (ou un fork),
`"denied"` pour un token qui ne peut pas écrire toute la base. Un token admin (qui lit la base à laquelle il est
connecté, comme pour [les membres d'un cluster](#les-membres-dun-cluster--clusteradd-clusterremove-clusterstatus)) ajoute et supprime des bases pendant
que le serveur tourne : `cepheus.AddDatabase(name, db, memory = false)` et `cepheus.DropDatabase(name, db, force =
false)` (`"busy"` tant que d'autres connexions l'ont ouverte, sauf `force`), comme le font `cepheus db add` et `drop`
([bases ajoutées et supprimées](server.md#des-bases-ajoutées-et-supprimées-pendant-que-le-serveur-tourne)).

## Les forks

Un **fork** est une base dans la mémoire du programme qui part d'une autre : il lit et écrit comme une base, avec chaque
vérification (types, `unique`, `Expect`, le schéma), et rien de ce qu'il écrit ne va nulle part : la base dont il est
parti ne change pas, ni son historique (G8). En faire un ne copie rien : le fork partage l'état dont il part (une
structure **persistante** : un changement fait de nouveaux nœuds et garde les anciens, si bien que les deux états
restent lisibles).

`cepheus.Fork(from, kinds = [])` donne un `Ok` d'un fork de `cepheus.Empty` (une base vide, pour un test qui n'a besoin
d'aucun serveur), d'un autre fork, ou d'une base lue sur la machine du serveur (son état local en ce moment), avec ces
kinds déclarés dedans :

```cesia norun
what = result.Unwrap(cepheus.Fork(db))
result.Unwrap(cepheus.Update(Client, ada, {City: "Nice"}, what))
io.Print(cepheus.Get(Client, ada, what))
io.Print(cepheus.Get(Client, ada, db))
```

```text
Ok({Name: "Ada Martin", City: "Nice", Email: "ada@example.com"})
Ok({Name: "Ada Martin", City: "Lyon", Email: "ada@example.com"})
```

Un fork d'une base lue au serveur (un programme sur une autre machine) n'est pas encore construit : il donne un `Err` de
Code `"invalid"` : voir [Ce qui n'est pas encore construit](#ce-qui-nest-pas-encore-construit).

### Tests

Un test de `cesia test` n'a besoin d'aucun serveur : il fait un fork de `cepheus.Empty` avec les kinds qu'il utilise.
Un fichier de test se tient à côté du code qu'il teste (`shop.test.ce` à côté de `shop.ce`), et ses fonctions sont
nommées `is` suivi d'une majuscule :

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/result

Invoice = cepheus.Kind("invoice", {Total: cepheus.Money(2), Status: cepheus.Text()})

defn isPaidOnce()
  t = cepheus.Fork(cepheus.Empty, [Invoice])?
  inv = cepheus.Insert(Invoice, {Total: 12, Status: "unpaid"}, t)?
  pay = [cepheus.Expect(inv, Invoice.Status, "unpaid"), cepheus.Add(inv, Invoice.Status, "paid")]
  cepheus.Write(pay, t)?
  cepheus.Write(pay, t).Error.Code == "conflict" and cepheus.Get(Invoice, inv, t)?.Status == "paid"
end
```

```text
cesia test --allow native=cepheus
```

Les propres tests du package sont de tels tests, chaque fonction sur des forks de `Empty`
(`cesia/tests/cepheus.test.ce`).

## Declare : des kinds sur une base qui tourne

`Connect` déclare les kinds qu'on lui donne ; un programme qui apprend un kind plus tard (un utilisateur ajoute un type
de page, un modèle apporte le sien) le déclare sur la base ouverte avec `cepheus.Declare(kinds, db)`. Ceux qui manquent
à la base sont ajoutés en un groupe ; un kind déjà déclaré est laissé tel quel, si bien qu'un programme déclare à chaque
démarrage. `cepheus.Schema(db)` dit combien de place il reste : propriétés et règles se partagent les numéros 16 à
65 535, et `Free` compte ceux qu'aucune ne tient.

```cesia norun
use std/dict
use std/text
Books = cepheus.Kind("books", {Due: cepheus.Money(2), Clear: cepheus.Bool()})
Remark = cepheus.Kind("remark", {About: cepheus.Link(to = "client"), Body: cepheus.Text()})
io.Print(cepheus.Declare([Books, Remark], db))
n = result.Unwrap(cepheus.Insert(Remark, {About: ada, Body: "prefers e-mail"}, db))
io.Print(cepheus.Get(Remark, n, db))
io.Print(cepheus.Declare([cepheus.Kind("remark", {Body: cepheus.Int()})], db))
io.Print(result.Unwrap(cepheus.Schema(db)).Free)
```
```text
Ok(missing)
Ok({About: 65586, Body: "prefers e-mail"})
Err({Kind: "cepheus", Code: "invalid", Message: "remark/Body is declared already as another kind of property: its type changes by a Migrate"})
65498
```
- Un champ d'un autre type, d'un autre nombre de valeurs ou d'un autre drapeau unique que celui de la base est un `Err`
  de Code `"invalid"` : son type change par `Migrate` ([changer ses données](#changer-ses-données--rename-migrate-drop-alter)).
- `Books` a été déclaré par [l'exemple des règles](#règles) sur cette base : ici le programme le reprend seulement,
  pour le lire. Les appels suivants du handle (`Get`, `Find`, les règles) lisent et écrivent les kinds déclarés dessus.
- Une déclaration au-delà du 65 535e numéro est un `Err` dont le message commence par `"schema full"` ; un token a
  besoin du droit d'ajouter à un kind pour le déclarer.

## RDF depuis un programme : Predicate, Thing et IriOf

Une base qui tient du RDF (un document chargé, [plus bas](#les-documents-rdf--load-loads-et-dump)) nomme ses choses par
des IRI et ses propriétés par des prédicats. Un programme écrit les mêmes faits avec trois appels :

- `cepheus.Predicate(iri, field)` est la propriété qu'un chargement RDF donne au prédicat `iri` pour des valeurs du
  type de `field` : elle va là où va le champ d'un kind (les patterns, `Add`, `Find`, `Define`, et les listes de
  `Connect`, `Fork` et `Declare`). Text, Int, Float, Bool, Date, Money et Link sont `xsd:string` (ou un texte dans une
  langue, `lang = "fr"`), `xsd:integer`, `xsd:double`, `xsd:boolean`, `xsd:dateTime` (ou `xsd:date`), `xsd:decimal` et
  un lien. Les liens de `rdf:type`, `rdfs:subClassOf`, `rdfs:domain`, `owl:sameAs` et des autres IRI OWL qu'un
  chargement lit comme des classes sont les champs d'`owl.Vocabulary` (`owl.Type`, `owl.SubClassOf`...) : `Predicate`
  les refuse et nomme le champ à prendre.
- `cepheus.Thing(iri, db)` est la chose d'une IRI, créée quand la base n'en a pas : la même IRI, la même chose.
- `cepheus.IriOf(thing, db)` est son IRI, ou missing pour une chose qu'aucune IRI ne nomme.
- Les trois marchent sur toute base : un fork, une base lue ici (sur la machine du serveur), et une base lue au
  serveur (un cluster Raft, un programme sur une autre machine, un token aux droits par kind), où chacune de leurs
  lectures est une question au serveur. Quand `Declare` ou `Connect` nomme un prédicat, le vocabulaire de RDF est mis
  en place d'abord : un token qui ne peut pas ajouter à `rdf` et à `owl` est refusé avant qu'aucun kind ne soit
  déclaré, et un `Connect` refusé ferme sa connexion.

```cesia norun
label = result.Unwrap(cepheus.Predicate("http://www.w3.org/2000/01/rdf-schema#label", cepheus.Text(), lang = "fr"))
result.Unwrap(cepheus.Declare([label], db))
lyon = result.Unwrap(cepheus.Thing("https://example.org/city/lyon", db))
result.Unwrap(cepheus.Write([cepheus.Add(lyon, label, "Lyon, ville des lumières")], db))
io.Print(cepheus.IriOf(lyon, db), cepheus.IriOf(ada, db))
io.Print(result.Unwrap(cepheus.Thing("https://example.org/city/lyon", db)) == lyon)
io.Print(cepheus.Sparql("SELECT ?l WHERE { <https://example.org/city/lyon> ?p ?l }", db))
```
```text
Ok("https://example.org/city/lyon") Ok(missing)
true
Ok({Vars: ["l"], Rows: [{l: {Literal: "Lyon, ville des lumières", Lang: "fr", Datatype: missing}}]})
```
Un prédicat prend plusieurs valeurs et n'est pas unique, comme en RDF : un attribut à une seule valeur se dit en OWL
(`owl:FunctionalProperty`). SPARQL ([SPARQL](sparql.md)) lit ce que le programme a écrit comme il lit un document
chargé.

## Why : la preuve d'un fait

`cepheus.Why(fact, db, limit = 1000)` dit pourquoi un fait tient : un `Ok` de sa **preuve**, un arbre dont les feuilles
sont des faits qu'un programme a écrits et dont les nœuds sont des règles, chacune avec les faits qu'elle a lus (les
preuves du moteur sont [bien fondées](rules.md#why) : aucun fait ne repose sur lui-même). Elle est calculée quand on la
demande ; rien n'est gardé au moment de l'écriture.

![La preuve du TTC d'une commande, telle que Why la donne : le fait order/Ttc par la règle order-ttc, depuis order/Ht par la règle order-ht, depuis les faits line/Order et line/Amount des quatre lignes, chacun donné par un programme, dans le tutoriel de la page des formules.](images/why-proof.svg)

```cesia norun
defn show(p, indent)
  (** A proof, one fact a line: what a program wrote, or the rule that gave it with the facts it read below. *)
  if dict.Has("Given", p)
    io.Print("$indent$(p.Fact) given")
  else
    io.Print("$indent$(p.Fact) by $(p.Rule)")
    for f in p.From
      show(f, "$indent  ")
    end
  end
end
show(result.Unwrap(cepheus.Why([ada, Books.Clear, true], db)), "")
io.Print(cepheus.Why([ada, Client.Name, "Ada Martin"], db))
io.Print(cepheus.Why([ada, Client.Name, "Eve"], db))
```
```text
[65586, "books/Clear", true] by clear
  [65587, "invoice/Client", 65586] given
Ok({Fact: [65586, "client/Name", "Ada Martin"], Given: true})
Ok(missing)
```
- `fact` est `[thing, field, value]`, ou une liste de ceux-ci pour une preuve chacun. Un fait qui ne tient pas donne
  `Ok(missing)`.
- Un nœud est `{Fact, Given: true}` (écrit par un programme), `{Fact, Rule, From}` (celui d'une règle, depuis les faits
  de `From` ; `"dl/el"` pour ceux du reasoner EL, depuis ses axiomes), `{More: n}` (à la place des `n` prémisses
  au-delà de `limit` nœuds en tout ou de 8 Mio de faits ; `n` vaut 0 quand elles n'ont pas été comptées ; `limit` va de
  1 à 100 000) ou `{Hidden: true}` : un fait que le token ne peut pas lire, dont rien n'est dit, pas même sa
  propriété. Un token qui ne peut pas lire `cepheus/same` reçoit `{Hidden: true}` pour un fait demandé d'une chose
  qu'une autre représente, et pour la réécriture d'une égalité : il n'apprend aucune égalité.
- Une règle avec `Not` prouve son fait par les faits qu'elle a lus ; ce qui est absent n'est pas un fait, et n'a pas de
  preuve.
- Sur un serveur, `Why` y est demandé (protocole 16) ; `At` et `Suppose` donnent la preuve qui tenait alors, ou qui
  tiendrait.

## L'historique : Groups, History, At, Suppose, Revert et Restore

Chaque groupe qu'une base a écrit est dans son journal, avec son auteur et sa raison (le `by` et le `why` de chaque
écriture) : le journal est l'historique. Un programme le lit, lit la base telle qu'elle était, essaie un changement sans
le faire, et en défait un :

| Appel | Ce qu'il donne |
|---|---|
| `cepheus.Groups(filter, db)` | les groupes qui passent un filtre (auteur, raison, temps, choses, numéros), les plus récents d'abord |
| `cepheus.History(things, db)` | les groupes qui ont changé ces choses, chacun avec ses changements de celles-ci |
| `cepheus.At(group, db)` | la base telle qu'elle était après un groupe : un handle pour lire, en lecture seule |
| `cepheus.Suppose(db, ops, rules, without, outside)` | la base maintenant avec ces opérations écrites (et ces règles définies, et des choses laissées de côté, sauf les liens des champs `outside`) : un handle pour lire |
| `cepheus.Revert(groups, db)` | une écriture qui défait ce que des groupes ont affirmé |
| `cepheus.Restore(things, group, db)` | une écriture qui donne à ces choses les faits qu'elles avaient après un groupe |

Une vue passée est faite depuis le journal : la base maintenant, avec les changements des groupes d'après celui
demandé défaits, les plus récents d'abord. Rien d'autre n'est gardé pour elle.

![En haut, le journal de la page 65536 : le groupe 3, par 7, « create », ajoute page/Title « Lyon » ; le groupe 4, par 8, « rename », retire Lyon et ajoute Paris ; le groupe 5, par 7, « rename again », retire Paris et ajoute Rome. En bas, depuis la vue maintenant (Rome) : le groupe 5 défait (Paris revient, Rome part), puis le groupe 4 défait (Lyon revient, Paris part), ce qui donne At(3), la vue d'alors, titrée Lyon.](images/history-at.svg)

Ada déménage à Paris, par l'auteur 9 ; son historique, la base avant le déménagement, une hypothèse, et le
déménagement défait :

```cesia norun
moved = result.Unwrap(cepheus.Update(Client, ada, {City: "Paris"}, db, by = 9, why = "move"))
h = result.Unwrap(cepheus.History([ada], db, limit = 1))
g = h.Groups[1]
io.Print(g.Group == moved, g.By, g.Why, g.Changes)
before = result.Unwrap(cepheus.At(moved - 1, db))
io.Print(result.Unwrap(cepheus.Get(Client, ada, before)).City)
io.Print(cepheus.Write([cepheus.Add(ada, Client.City, "Nice")], before).Error.Code)
cepheus.Close(before)
bill = [cepheus.Add(cepheus.New(1), Invoice.Client, ada), cepheus.Add(cepheus.New(1), Invoice.Status, "unpaid"),
  cepheus.Add(cepheus.New(1), Invoice.Total, 100)]
q = result.Unwrap(cepheus.Suppose(db, bill))
io.Print(cepheus.Get(Books, ada, q), cepheus.Get(Books, ada, db))
cepheus.Close(q)
r = result.Unwrap(cepheus.Revert(moved, db, by = 9, why = "undo the move"))
io.Print(r.Reverted, result.Unwrap(cepheus.Get(Client, ada, db)).City)
io.Print(value.Len(result.Unwrap(cepheus.Groups({By: 9}, db)).Groups))
```
```text
true 9 move [{Kind: "retracted", Fact: [65586, "client/City", "Lyon"]}, {Kind: "added", Fact: [65586, "client/City", "Paris"]}]
Lyon
invalid
Ok({Due: 100.0, Clear: missing}) Ok({Due: missing, Clear: true})
1 Lyon
2
```
- **Le filtre de Groups** : `By`, `Why` (un préfixe de la raison), `From` et `Until` (des temps, en secondes depuis
  1970), `After` et `Before` (des numéros de groupe), `Things`, `Limit` (50 par défaut, 1000 au plus) et
  `Changes: true` pour les changements de chaque groupe. Un changement est `{Kind, Fact}` : `"added"`, `"retracted"`,
  `"derived"` et `"underived"` (ceux d'une règle), `"asserted"` (un fait dérivé maintenant écrit aussi),
  `"unasserted"` (un fait écrit qu'une règle donne encore) ou `"erased"` (un `Erase`). `Before`, dans la réponse quand
  il reste des groupes : redonnez-le pour les suivants.
- **At** lit les faits et les règles d'alors, avec le schéma d'aujourd'hui (un champ renommé depuis lit ses anciennes
  valeurs sous son nouveau nom), et est en lecture seule (`"invalid"`, « a past view is read-only »). Il défait les
  groupes du journal depuis maintenant jusqu'à celui-là, 1 000 000 de changements au plus : au-delà, un `Err` de Code
  `"too_old"` qui nomme le plus ancien groupe qu'il atteint. Les faits d'une chose effacée se lisent missing avant son
  effacement aussi. Un fork n'a pas de journal : il garde ses groupes en mémoire, à partir de sa première demande
  d'historique (`Groups`, `History`, `At`, `Revert`, `Restore`) ou de son premier chargement RDF, donc son historique
  commence là ; avant, ses écritures ne gardent rien, comme toute écriture d'un fork.
- **Suppose** est un fork de la base maintenant, où tout ce qui est écrit reste et où les règles s'appliquent : `Find`,
  `Get` et `Why` le lisent comme ils lisent la base, qui ne change pas. Avec `rules`, elles sont définies d'abord :
  « que donnerait cette règle ? ». Une vue est aussi une base pour `Suppose` : la seconde vue part de la première telle
  qu'elle est, et reste quand la première est fermée.
- **Ce qu'une vue refuse**, sur un serveur comme sur un fork (`"invalid"`) : `Declare`, `Unnamed`, `Locale`,
  `FormulaSteps` et les fichiers, qui sont ceux de sa base ; `Groups`, `History`, `At`, `Revert` et `Restore`, dont
  l'historique est celui de sa base ; et `Fork`.
- **Sans certaines choses.** Avec `without` (« sans »), une liste de choses, rien n'est dit d'elles dans la vue : chaque
  fait écrit de l'une d'elles et chaque lien vers l'une sont enlevés d'abord, puis les règles sont définies et les
  opérations écrites ([l'exemple](#une-vue-sans-certaines-choses)).
- **Sur un serveur**, une vue de `At` ou de `Suppose` est tenue par la connexion : fermez-la avec `Close` une fois
  finie. Elle est fermée après 600 s sans usage, et une connexion en tient 16 au plus (un `Err` de Code `"too_large"`
  au-delà). Une vue `Suppose` tient 1 000 000 de changements au plus (avec ceux de la vue dont elle est faite), et toutes les vues d'un serveur 4 000 000
  (`"too_large"` jusqu'à ce qu'une se ferme).
- **Revert** défait les faits que les groupes ont affirmés, chacun gardé par un `Expect` de la valeur que le groupe a
  laissée : un fait qu'un groupe plus récent a changé encore est un `Err` de Code `"conflict"` qui nomme ce groupe, et
  rien n'est écrit ; avec `partial = true` il est laissé et listé dans `Skipped`. Les faits des règles suivent par les
  règles ; les changements du schéma, des règles et de l'horloge restent (comptés dans `Kept`).
  `Restore(things, group, db)` donne aux choses les faits qu'elles avaient après `group`, en une écriture.
- Lire l'historique demande le droit de lire les kinds des changements : un token avec des
  [droits par kind](server.md#les-droits-g16) voit les changements des kinds qu'il lit, et aucun groupe qui n'en a pas.
  Il ne défait que des groupes dont il peut lire chaque changement, et ne restaure que des choses dont il peut lire
  chaque fait, maintenant et alors : sinon un `Err` de Code `"denied"` qui nomme le groupe ou la chose, avant tout
  calcul, pour qu'aucune valeur d'un autre kind ne lui parvienne.

### Une vue sans certaines choses

Que peut voir un lecteur d'une base dont certaines choses ne sont pas pour lui ? Cacher les lignes qui les nomment ne
suffit pas : un total, une absence ou une déduction parleraient encore d'elles. `Suppose(db, without = things)` donne la
base comme si rien n'avait été écrit de ces choses, et chaque question qu'on lui pose répond d'après le reste. Ici sans
Ada, une cliente :

```cesia norun
invoices(d) = value.Len(result.Unwrap(cepheus.Find(1, (i) -> {Where: [[i, Invoice.Client, ada]], Give: {Invoice: i}}, d)))
v = result.Unwrap(cepheus.Suppose(db, without = [ada]))
io.Print(cepheus.Get(Client, ada, v), invoices(v), cepheus.Get(Books, ada, v))
io.Print(result.Unwrap(cepheus.Get(Client, ada, db)).City, invoices(db), cepheus.Get(Books, ada, db))
cepheus.Close(v)
```

```text
Ok(missing) 0 Ok(missing)
Lyon 3 Ok({Due: missing, Clear: true})
```

- **Ce qui part** : les faits écrits de ces choses, et les liens vers elles (le nom et la ville d'Ada ; le `Client` de
  ses factures, qui restent, sans client). Les règles répondent alors pour ce qui reste : un fait qui ne suivait que de
  ceux-là est parti, un fait qu'une autre preuve donne reste, et `Why` donne cette preuve ; un `Not` et un agrégat
  comptent ce qui reste. C'est ce que chaque lecteur peut conclure des faits qu'il peut voir [Baader 2012] : une
  conclusion reste quand une de ses justifications (un ensemble de faits qui suffit à la prouver) est entière.
- **Seulement les choses nommées.** Les blocs, les fichiers, les étapes ou les changements d'une page sont des choses à
  part entière : le programme les liste aussi ([ci-dessous](#les-choses-dune-chose)). Un texte qui cite une chose par
  son nom reste tel quel.
- **Une règle qui nomme l'une d'elles** (son numéro dans `Where`, `Then` ou `Ranges`) est laissée de côté en entier :
  elle dirait quelque chose de cette chose, ou lirait une absence que seule la vue a.
- **Un axiome part en entier.** Un `owl.IntersectionOf` « A et B » sans B n'est pas lu comme « A », qui dirait plus que
  la base : une classe perd toute sa définition quand un de ses membres, sa propriété ou sa classe est laissé de côté,
  et un `owl.HasKey` toutes ses propriétés. Une expression de classe sans nom à elle part avec les axiomes qui la
  nomment. Une vue ne déduit donc jamais ce que la base ne déduit pas, sauf ce que lit un `Not` ou un agrégat.
- **Rien n'est supprimé** : le `onDelete` d'un lien ne suit pas et ne refuse pas, et ce qui était lié à ces choses reste.
- **Une contrainte** (une règle dont le `Then` est `Never`) ne refuse pas la vue : ce que la vue enfreint faute de ces
  choses se lit tel quel, un programme n'y compte donc pas sur ses contraintes. Une contrainte juge ce que `ops` et
  `rules` changent : une opération qui en enfreint une elle-même est un `Err`, comme dans la base.
- **Une propriété à une valeur** garde, dans la vue, la valeur qu'un programme a écrite. Sans certaines choses, les règles
  peuvent lui en donner une autre (une valeur par défaut qu'une absence permet maintenant) : la vue n'est pas refusée, et
  les règles ne donnent alors à cette chose aucune valeur de cette propriété, ni l'une ni l'autre des leurs : une valeur
  gardée ou choisie parlerait de ce qui est laissé de côté.
- **Les liens vers une autre base.** Un lien compte par son numéro, quelle que soit sa base. Quand les liens d'un champ
  tiennent les numéros des choses d'une autre base (`outside = true` : les comptes des pages d'un tenant), un compte qui
  a le numéro d'une page laissée de côté partirait aussi : nommez ces champs dans `outside`, comme
  `outside = [Sheet.By]`, et ils restent tels quels, comme une règle qui nomme un compte par son numéro dans l'un
  d'eux. Un champ qui n'est pas déclaré avec `outside = true` y est `"invalid"`.
- **Ensuite** `rules` et `ops` : ce qui est écrit de ces choses dans la vue y est.
- Il ne faut que le droit de lire. Un token avec des [droits par kind](server.md#les-droits-g16) qui ne peut pas lire un
  des faits à enlever reçoit un `Err` de Code `"denied"`. Le numéro d'une propriété ou d'une règle est `"invalid"`.
- `without` tient 1 000 000 de choses au plus, et les faits enlevés comptent dans les 1 000 000 de changements de la
  vue : un `Err` de Code `"too_large"` au-delà de l'un ou de l'autre.

#### Les choses d'une chose

Une feuille d'un wiki et ses blocs. Sans la feuille seule, ses blocs disent encore ce qu'elle contient ; le programme
les liste. `By` tient le numéro d'un compte, d'une autre base :

```cesia norun
Sheet = cepheus.Kind("sheet", {Title: cepheus.Text(), By: cepheus.Link()})
Block = cepheus.Kind("block", {In: cepheus.Link(to = "sheet"), Body: cepheus.Text()})
wiki = result.Unwrap(cepheus.Fork(cepheus.Empty, [Sheet, Block], outside = true))
insert(kind, fields) = result.Unwrap(cepheus.Insert(kind, fields, wiki))
plans = insert(Sheet, {Title: "Plans", By: 70001})
insert(Block, {In: plans, Body: "We buy the mill"})
insert(Block, {In: plans, Body: "In June"})
bodies(d) = [r.T for r in result.Unwrap(cepheus.Find(2, (b, t) -> {Where: [[b, Block.Body, t]], Give: {T: t}, Sort: [t]}, d))]
inside(s) = [r.B for r in result.Unwrap(cepheus.Find(1, (b) -> {Where: [[b, Block.In, s]], Give: {B: b}}, wiki))]
io.Print(bodies(result.Unwrap(cepheus.Suppose(wiki, without = [plans]))))
io.Print(bodies(result.Unwrap(cepheus.Suppose(wiki, without = list.Concat([plans], inside(plans)), outside = [Sheet.By]))))
```

```text
["In June", "We buy the mill"]
[]
```

## Les documents RDF : Load, Loads et Dump

`cepheus.Load(source, format, db)` charge un document RDF, un `Text` ou le `{Path}` d'un fichier, dans n'importe
laquelle des syntaxes de [RDF](rdf.md) : N-Triples, N-Quads, Turtle, TriG, RDF/XML, JSON-LD, et celles d'OWL, la
syntaxe fonctionnelle et OWL/XML (les deux qu'enregistre Protégé ; `"owl"` lit celle que tient un fichier `.owl`). Sur
un serveur, le document y va et s'y charge.

```cesia norun
park = text.Join("\n", [
  "@prefix : <https://example.org/park#> .",
  "@prefix owl: <http://www.w3.org/2002/07/owl#> .",
  "@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .",
  "<https://example.org/park> a owl:Ontology ; owl:imports <http://purl.org/dc/terms/> .",
  ":Laptop rdfs:subClassOf :Computer .",
  ":Computer rdfs:subClassOf :Equipment .",
  ":Printer rdfs:subClassOf :Equipment .",
  ":x1 a :Laptop ; rdfs:label \"X1 Carbon\" ."])
r = result.Unwrap(cepheus.Load(park, "ttl", db, name = "park"))
io.Print(r.Triples, r.Skipped, value.Len(r.Groups))
io.Print(result.Unwrap(cepheus.Load(park, "ttl", db)).Triples)
l = result.Unwrap(cepheus.Loads(db))[1]
io.Print(l.Name, l.Ontology, l.Imports)
laptop = result.Unwrap(cepheus.Thing("https://example.org/park#Laptop", db))
io.Print(result.Unwrap(cepheus.Dump("ttl", db, things = [laptop])))
io.Print(result.Unwrap(cepheus.Dump("functional", db, things = [laptop])))
```
```text
7 0 2
0
park https://example.org/park ["http://purl.org/dc/terms/"]
@prefix ns1: <https://example.org/park#> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
ns1:Laptop rdfs:subClassOf ns1:Computer .

Prefix(:=<https://example.org/park#>)
Prefix(owl:=<http://www.w3.org/2002/07/owl#>)
Prefix(rdf:=<http://www.w3.org/1999/02/22-rdf-syntax-ns#>)
Prefix(xsd:=<http://www.w3.org/2001/XMLSchema#>)
Prefix(rdfs:=<http://www.w3.org/2000/01/rdf-schema#>)


Ontology(<https://example.org/park>
Import(<http://purl.org/dc/terms/>)

Declaration(Class(:Computer))
Declaration(Class(:Laptop))
SubClassOf(:Laptop :Computer)
)

```
- **Reprenable.** Un document se charge en groupes (250 000 triples chacun par défaut sur un serveur), chacun notant
  jusqu'où il est allé dans le document : un chargement coupé (une connexion perdue, une erreur) reprend depuis son
  dernier groupe quand le même document est chargé à nouveau, et un document chargé en entier ne l'est pas une
  deuxième fois (son digest, l'empreinte de ses octets, le nomme : `Triples` 0, la deuxième ligne).
- **Son registre.** `Loads(db)` liste chaque document chargé : son `Name`, son IRI `owl:Ontology` et sa version, ses
  `owl:imports` (gardés, pas suivis : un programme charge ce qu'il importe), les `Groups` qui l'ont écrit
  (`Revert(r.Groups, db)` retire le document) et le digest de ses octets.
- **Une nouvelle version.** `Load(v2, "ttl", db, replaces = r.Load)` n'écrit que la différence avec la version chargée,
  en retraits et en ajouts ; un blank node (un nœud sans IRI) dont les triples restent les mêmes (une restriction) est
  laissé tel quel.
- **Outside.** Ce sur quoi les règles d'OWL 2 RL ne raisonnent pas (les listes, les clés, les chaînes de propriétés...)
  est compté dans `Outside`, `{What, Count, Examples}` chacun : chargé, et dit.
- **Dump** écrit les triples de la base dans une syntaxe : N-Triples, N-Quads, Turtle, TriG, RDF/XML, JSON-LD, ou la
  syntaxe fonctionnelle d'OWL et OWL/XML, où les triples sont relus comme les axiomes d'OWL (une classe qu'aucun axiome
  ne déclare est déclarée par son usage). `things` garde les triples de ces choses et ceux des blank nodes qu'elles
  atteignent (une classe avec ses restrictions) ; `derived = true` ajoute les faits des règles ; `to = {Path}` écrit un
  fichier.

## Module : le morceau dont un modèle a besoin

Un modèle de pages (un projet, un parc d'ordinateurs) emporte les classes qu'il utilise, et ce dont elles ont besoin :
leurs superclasses, les restrictions sur elles, les domaines et les ranges de leurs propriétés, les règles qui les
lisent. Pas toute la connaissance de la base, et rien qui n'y touche pas. `cepheus.Module(signature, db)` donne ce
morceau, un **⊥-module** (lire « module bottom », Cuenca Grau et al. 2008 [Cuenca Grau 2008]) : les axiomes qui disent
quelque chose des classes et des propriétés de la signature, à nouveau pour chacune qu'un tel axiome fait entrer,
jusqu'à ce qu'il n'en reste aucun.

```cesia norun
m = result.Unwrap(cepheus.Module(["https://example.org/park#Laptop"], db, format = "ttl"))
io.Print(m.Signature)
io.Print(m.Axioms, m.Rules)
io.Print(m.Text)
```
```text
["https://example.org/park#Computer", "https://example.org/park#Equipment", "https://example.org/park#Laptop"]
["SubClassOf(<https://example.org/park#Laptop> <https://example.org/park#Computer>)", "SubClassOf(<https://example.org/park#Computer> <https://example.org/park#Equipment>)", "Declaration(Class(<https://example.org/park#Computer>))", "Declaration(Class(<https://example.org/park#Equipment>))", "Declaration(Class(<https://example.org/park#Laptop>))"] []
@prefix ns1: <https://example.org/park#> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
ns1:Laptop rdfs:subClassOf ns1:Computer .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
ns1:Computer rdfs:subClassOf ns1:Equipment ;
  a owl:Class .
ns1:Equipment a owl:Class .
ns1:Laptop a owl:Class .

```
![Le module de :Laptop, tour par tour : au tour 0, la signature {:Laptop} ; le tour 1 prend SubClassOf(:Laptop :Computer) et ajoute :Computer ; le tour 2 prend SubClassOf(:Computer :Equipment) et ajoute :Equipment. Laissés de côté comme locaux : SubClassOf(:Printer :Equipment), :Printer étant hors de la signature, et ClassAssertion(:Laptop :x1), un fait d'un individu que data = true garderait.](images/module-growth.svg)

- `signature` liste des IRI, des choses (par leurs IRI) et des propriétés (le champ d'un kind, un prédicat). Le module
  garde `Laptop ⊑ Computer` et `Computer ⊑ Equipment`, et laisse `Printer` : rien de lui ne dit quoi que ce soit d'un
  portable.
- Un axiome est laissé de côté quand il tient quelles que soient les classes de la signature, toute classe et toute
  propriété hors de la signature étant vides (il est **local**) ; le module est alors tout ce dont un reasoner a
  besoin : classifié seul, il donne ce que la base donne entre les classes de la signature (le théorème 21 de
  [Cuenca Grau 2008]).
- Une règle du programme rejoint le module quand les propriétés et les classes que lisent ses patterns sont toutes dans
  la signature, et fait entrer ce qu'elle nomme ; les déclarations et les labels de chaque entité à la fin sont gardés,
  et les faits sur les individus (`x1 a Laptop`) seulement avec `data = true`.
- `Text`, avec un `format` (les noms de Dump), sont les triples du module, à charger dans la base du modèle ; `Axioms`
  est chaque axiome dans la syntaxe fonctionnelle d'OWL, `Rules` les noms des règles. Sur un serveur, il y est fait.

## Lectures locales

Sur la machine du serveur, un programme lit sa propre copie de la base : `Get` et `Find` ne coûtent aucun round trip
jusqu'au serveur. Ce qu'il lit n'est jamais périmé : une lecture qui commence après qu'une écriture a été confirmée, à
ce programme ou à n'importe quel autre, voit cette écriture. Les lectures sont **linearizable** (Herlihy et Wing 1990 :
chaque lecture et chaque écriture semble prendre effet à un instant entre son appel et sa réponse, dans un ordre qui
respecte le temps réel), et, avec les groupes, strictly serializable (G15).

![À gauche, le processus du serveur, cepheus serve : ses listeners (le socket Unix, et TCP avec TLS 1.3), ses I/O domains, une base avec son writer, son journal et ses runs, le commit buffer et la page de visibilité dans /dev/shm. À droite, trois programmes : l'un, ailleurs, lit par TCP et TLS en 41,3 µs ; l'un, sur la même machine, par le socket Unix en 9,7 µs ; l'un, en lecture locale, reçoit les fichiers run et les frames par le follow stream, mappe la page de visibilité en lecture seule et lit dans sa propre mémoire en 0,22 µs.](images/server-reads.svg)

Comment, en bref ([le serveur](server.md#lectures-locales-g15) le raconte en entier) :

- Le serveur passe au programme les fichiers de run de la base, déjà ouverts (`SCM_RIGHTS` : un socket Unix peut porter
  des fichiers ouverts d'un programme à un autre), si bien que le programme n'a besoin d'aucun droit sur les fichiers du
  serveur, et que son token décide de ce qu'il peut lire (G16). Un token qui a des [droits par kind](server.md#les-droits-g16)
  ne peut pas lire toute la base : ses lectures vont au serveur, qui ne lui donne que les kinds qu'il lit.
- Ensuite, le serveur envoie les octets de chaque groupe sur le follow stream (le flux qui suit la base) avant de les
  forcer sur son disque, et le package les applique à un nouvel état pendant que le disque travaille.
- Un seul numéro en shared memory (de la mémoire partagée entre processus), une page du serveur que chaque lecteur local
  mappe en lecture seule, dit quel état est visible : le serveur l'écrit après chaque fsync et avant de répondre aux
  writers. Une lecture le charge et sert l'état tenu sous lui, ou attend les microsecondes qu'il faut pour que cet état
  soit appliqué. Aucune écriture n'attend un lecteur.
- Chaque page lue dans un fichier de run est vérifiée par son CRC (son checksum, un nombre calculé sur ses octets) à son arrivée (G7).

Le follow stream est ouvert quand `Connect` revient ; la première lecture locale peut attendre que le follower (le
lecteur qui suit la base) applique les groupes écrits depuis le run le plus récent de la base (son rattrapage), et les
suivantes seulement, de temps en temps, les microsecondes d'une frame en route. Ce que cela coûte : un domain du
programme applique chaque groupe qu'écrit le serveur, quel que soit le programme qui l'écrit (1,7 µs par changement
seul, environ 4,5 µs sous 18 000 groupes par seconde, mesuré au serveur), et le programme tient un cache des
pages des runs les plus récents de la base (256 MB au plus : les runs qu'un merge a remplacés en sortent aussitôt) et
les changements depuis le dernier merge.

Si le follow stream se termine (le serveur a redémarré), le package lit au serveur en attendant et suit à nouveau, au
plus toutes les 100 ms, sans que le programme s'en aperçoive.

## Beaucoup de fibers, une seule connexion

Toutes les fibers du programme partagent l'unique connexion à la base. Une requête part aussitôt, avec son numéro ; la
fiber qui l'a envoyée attend, les autres tournent ; un domain du package lit les réponses, qui arrivent dans n'importe
quel ordre, appariées par leur numéro, et réveille chaque fiber quand sa réponse est arrivée. Ainsi :

- 200 fibers qui insèrent chacune une chose envoient 200 écritures à la fois, que le serveur groupe en quelques
  fsyncs : elles finissent ensemble, en à peu près le temps de quelques écritures, pas de 200
 .
- Un long `Find` au serveur ne retient aucun `Get` d'une autre fiber.
- Les propres appels d'une fiber gardent son ordre : elle attend chaque réponse avant son appel suivant, donc elle lit
  ce qu'elle a écrit (« read your writes ») et ses écritures atteignent la base dans l'ordre où elle les a faites
  (« monotonic writes », Terry et al. 1994).

## Erreurs

Chaque appel donne une valeur : `result.Ok` de son résultat, ou `result.Err` de `{Kind: "cepheus", Code, Message}`, que
`?` prend dans une fonction. Une faute du programme dans la forme d'un appel (une base qui n'en est pas une, une
question qui n'est pas `{Where, Give}`) est un bug : elle arrête la fiber, comme `bug.Panic`, et nomme ce qui était
attendu.

| Code | Quand | Que faire |
|---|---|---|
| `conflict` | un `Expect` du groupe n'a pas tenu | relire et décider à nouveau |
| `unique` | une valeur d'une propriété `unique` est prise | une autre valeur, ou la chose qui l'a |
| `invalid` | une valeur du mauvais type, un champ que le kind n'a pas, un kind non déclaré dans cette base, une question que le moteur refuse, une adresse sans `ca` par le réseau, un lien vers une chose qui n'est pas de son kind, une suppression qu'un lien refuse, une cascade au-delà du budget du groupe | corriger l'appel ; supprimer d'abord ce qui pointe vers elle |
| `damaged` | une page d'un fichier de run ne s'est pas vérifiée contre son CRC | l'exploitation du serveur : [opérations](operations.md) |
| `io`, `busy` | le disque du serveur a lâché, ou un autre processus tient la base | l'exploitation du serveur |
| `closed` | la base a été fermée par `Close` | se reconnecter |
| `auth`, `denied` | le token est inconnu, ou n'a pas le droit sur cette base ou sur un kind que l'appel lit ou auquel il ajoute (G16) | les droits du token : `cepheus token add` |
| `unreachable` | aucun serveur n'a répondu (à `Connect`), ou aucun pendant 30 s (à un appel ensuite), ou, avec plusieurs serveurs, aucun n'a pris les écritures pendant 30 s | démarrer le serveur, promouvoir la replica ; une écriture a été appliquée une fois ou pas du tout |
| `unknown_database` | le serveur n'a pas de base de ce nom | l'ajouter à `cluster.toml` |
| `too_large`, `stopping`, `too_many_connections`, `version` | les limites et l'état du serveur ([erreurs](errors.md)) | comme le dit le message |

## Ce qui n'est pas encore construit

- Les forks d'une base lue au serveur, que le serveur fera.
- Un programme atteint une seule base par connexion : `Connect` à nouveau pour une autre.
- Un changement du champ dans lequel un champ est rangé (`within`), sur une base qui l'a (une migration : retirer son
  fait `cepheus/within`, puis `Connect` avec le nouveau) ; `within` sur un `Text` (dans l'ordre de ses octets) ou un
  `Float`.
- Un changement du kind qu'un lien nomme, ou de son `onDelete`, sur une base qui l'a (une migration) ; `Delete` comme
  opération de `Write`, à côté d'autres dans un même groupe ; une valeur par défaut pour un lien (le `SET DEFAULT` de
  SQL).
- `Erase` d'une chose supprimée avant ; une rétention de moins d'un jour ; enlever la rétention d'un kind (`Connect`
  avec le kind sans `keep` le laisse gardé).
- Les règles dont la propriété est une variable, autres que celles d'OWL 2 RL de `owl.Rl()`.
- `Load`, `Dump` et `Module` pour un token avec des [droits par kind](server.md#les-droits-g16) : ils lisent ou
  écrivent chaque kind, et demandent le droit de lire (`Dump`, `Module`) ou d'écrire (`Load`) toute la base.
- Suivre les `owl:imports` d'un document (ils sont gardés dans son registre, et un programme les charge).
- La recherche : d'autres langues que le français et l'anglais (chacune est une liste de stop words et un stemmer à
  ajouter), les synonymes, un champ cherchable dans deux langues, un score qu'une écriture du champ met à jour dans un
  `Watch`.
- Les fenêtres : les frames `RANGE` (les lignes égales dans l'ordre comptées ensemble, et les frames d'une durée de
  dates), `Next` (le `lead` de SQL : `Prev` dans l'ordre inverse), `ntile`, `percent_rank`, une `Variance`, un
  `Stddev` ou un quantile mobiles, et un watch d'une question avec des fenêtres ou `Each`.

## Références

- **[Ngo 2013]** H. Q. Ngo, C. Ré, A. Rudra. Skew Strikes Back: New Developments in the Theory of Join Algorithms.
  *SIGMOD Record* 42(4), 2013. https://doi.org/10.1145/2590989.2590991 — Generic Join, que fait tourner `Find`.
- **[Baader 2012]** F. Baader, M. Knechtel, R. Peñaloza. Context-dependent Views to Axioms and Consequences of Semantic
  Web Ontologies. *Journal of Web Semantics* 12–13, 22–40, 2012. https://doi.org/10.1016/j.websem.2011.11.006
  — ce que chaque lecteur peut conclure : ce qui a une justification dont il peut voir tous les axiomes ; ce que garde
  une vue de `Suppose` faite `without` certaines choses.
- **[Herlihy 1990]** M. P. Herlihy, J. M. Wing. Linearizability: A Correctness Condition for Concurrent Objects.
  *ACM TOPLAS* 12(3), 463–492, 1990. https://doi.org/10.1145/78969.78972 — ce que garantit une lecture locale.
- **[Terry 1994]** D. B. Terry et al. Session Guarantees for Weakly Consistent Replicated Data. *PDIS* 1994.
  https://doi.org/10.1109/PDIS.1994.331722 — read your writes et monotonic writes, que gardent les appels d'une fiber.
- **[Ongaro 2014b]** D. Ongaro. Consensus: Bridging Theory and Practice. Thèse de doctorat, Stanford, 2014, §6.3 —
  les numéros de session qui appliquent une seule fois une écriture renvoyée.
- **[Leis 2015]** V. Leis, K. Kundhikanjana, A. Kemper, T. Neumann. Efficient Processing of Window Functions in
  Analytical SQL Queries. *PVLDB* 8(10), 1058–1069, 2015. https://doi.org/10.14778/2794367.2794375 — l'agrégation
  cumulative, et celle qu'on peut retirer, des fenêtres ([fenêtres](#les-fenêtres--running-rank-prev-each)).
- **[Lemire 2006]** D. Lemire. Streaming Maximum-Minimum Filter Using No More than Three Comparisons per Element.
  *Nordic Journal of Computing* 13(4), 328–339, 2006. https://arxiv.org/abs/cs/0610046 — `Min` et `Max` sur les n
  dernières lignes.
- **[Kulkarni 2012]**, **[Cuenca Grau 2008]**, **[Sattler 2009]** et les spécifications des syntaxes d'OWL :
  l'historique, les modules et les syntaxes de `Load`, dans les [références](references.md#formules-historique-et-syntaxes-dowl).
- Les autres travaux sur lesquels repose le serveur : [références](references.md#le-serveur).
