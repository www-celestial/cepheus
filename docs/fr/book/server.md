# Le serveur

Cepheus tourne comme un serveur : un seul processus sur une machine tient ses bases de
données, et les programmes s'y connectent. Cette page en dit tout : ce qu'est le serveur et pourquoi il est construit
ainsi, comment le faire tourner (`cluster.toml`, les tokens, c'est-à-dire les secrets que les programmes présentent
pour prouver leurs droits, les commandes, le démarrage, l'arrêt, le crash), un seul fsync (l'appel système qui attend
que les octets écrits soient vraiment sur le disque) pour les écritures de toutes ses bases (le commit buffer, un
journal propre au serveur que toutes ses bases partagent), le wire protocol (le format exact des
octets échangés sur une connexion) octet par octet, les lectures dans la mémoire même d'un programme sur la machine du
serveur, la sécurité, et les trois garanties que le serveur ajoute (G14, G15 et G16).

Les termes sont expliqués à leur première apparition et dans le [glossaire](glossary.md). Le moteur à l'intérieur du
serveur est celui que décrivent les autres pages ([architecture](architecture.md)) ; ses garanties G1 à G13 tiennent à
travers le serveur ([garanties](guarantees.md)).

## Ce que c'est, et pourquoi

Un **serveur**, ici, est un processus qui tourne longtemps, qui possède les fichiers des bases et qui répond aux
requêtes envoyées sur un **socket** (un canal du noyau, le cœur du système d'exploitation, entre deux processus :
un **Unix-domain socket** relie deux processus d'une même machine par un chemin dans le système de fichiers ; **TCP**
relie deux machines, ou deux processus d'une même machine par l'adresse **loopback** 127.0.0.1, l'adresse de la
machine elle-même). Un programme est un **client** : il se connecte, prouve qui il est, et envoie des requêtes.

```text
cepheus serve --config /etc/cepheus/cluster.toml
├── listeners     the Unix socket DIR/.s.cepheus.PORT (same machine) and TCP host:port with TLS 1.3
├── I/O domains   k OCaml domains; a thread a connection, spread over them
├── databases     each declared in cluster.toml: its writer and syncer (threads of the writers' domains), its merges,
│                 its session table (G14), its follow stream to the local readers and its visibility page (G15)
├── commit buffer DATA/server.wal.1 and .2: one fsync a round for the writes of every database (a domain of its own)
├── tokens        tokens.toml, beside cluster.toml, read again when it changes
└── one cache     the page cache of every database's runs ([storage] cache)
```

![À gauche, le processus du serveur, cepheus serve : ses listeners (le socket Unix, et TCP avec TLS 1.3), ses I/O domains, une base avec son writer, son journal et ses runs, le commit buffer et la page de visibilité dans /dev/shm. À droite, trois programmes : l'un, ailleurs, lit par TCP et TLS en 41,3 µs ; l'un, sur la même machine, par le socket Unix en 9,7 µs ; l'un, en lecture locale, reçoit les fichiers run et les frames par le follow stream, mappe la page de visibilité en lecture seule et lit dans sa propre mémoire en 0,22 µs.](images/server-reads.svg)

Pourquoi un serveur plutôt qu'une bibliothèque que chaque programme ouvre :

- **Un seul writer, sans lock entre les programmes** (un lock réserve une donnée à un seul utilisateur à la fois et
  fait attendre les autres). Une base a un seul writer, le thread qui applique ses groupes un à la fois
  ([G9](guarantees.md#g9-un-seul-writer)). Dans un serveur, les écritures de tous les programmes atteignent ce writer
  par le socket, et leurs groupes partagent ses fsyncs (l'appel système qui attend que les octets soient vraiment sur
  le disque) : c'est le group commit entre programmes, où les écritures qui arrivent pendant un fsync partagent le
  suivant ([architecture](architecture.md#le-journal--un-write-ahead-log)).
- **Les droits.** Un programme reçoit exactement les droits de son token, base par base (G16) ; il n'a besoin d'aucune
  permission sur les fichiers des données.
- **Le chemin vers plusieurs machines.** La réplication et Raft ([une replica](#une-replica), [un cluster de
  trois](#un-cluster-de-trois-raft)) vont de serveur à serveur ; un programme garde le même code.

Pourquoi des **domains et des threads OCaml** : OCaml 5 exécute les threads (les fils d'exécution d'un processus) d'un
même domain un à la fois (ils partagent le runtime lock du domain, le lock qui ne laisse qu'un thread à la fois
exécuter du code OCaml ; un appel système le relâche, le décodage, la lecture des index et le codage ne le relâchent
pas) ; les domains tournent en parallèle. Un **domain** est une unité de parallélisme d'OCaml, avec son propre runtime
lock et son propre minor heap (la zone de mémoire où naissent les petites valeurs), associée à un thread du système.
Le serveur répartit ses connexions sur k I/O domains (en round robin : chacun à son tour), de sorte que k requêtes
tournent à la fois sur k cœurs ; dans un domain, **un thread par connexion** se bloque dans sa lecture et n'a besoin
d'aucune event loop (une boucle qui surveille toutes les connexions à la fois). Les lectures ne prennent aucun lock
entre elles : une vue est une valeur persistante, qui ne change jamais ([concepts](concepts.md#les-vues)).

## Faire tourner un serveur

### cluster.toml

La configuration d'un serveur, le même fichier sur chaque machine d'un cluster (les serveurs qui tiennent les mêmes
bases) sauf pour `me` (une seule machine est un cluster d'un seul peer, un peer étant l'un de ces serveurs). Chaque
clé, et chaque règle contre laquelle elle est vérifiée avant que rien ne s'ouvre :

```toml norun
[cluster]
name = "shop-prod"                 # lower-case letters, digits, '_', '-'
id = "cph-c-6f1e9a2b7d40c381"      # made by `cepheus cluster init`; checked at every connection (Welcome)
me = "srv1"                        # which [[peer]] this machine is

[[peer]]                           # one; or several: a primary and its replicas (needs [tls], below)
name = "srv1"
address = "127.0.0.1:7401"         # host:port of this peer's port, mutual TLS, opened only with several peers

[clients]
socket = "/run/cepheus"            # the directory of the Unix socket .s.cepheus.PORT (PORT: listen's, or 7400)
listen = "0.0.0.0:7400"            # TCP for programs, always TLS: needs [tls]
domains = 4                        # the I/O domains, 1 to 64; default min(4, cores / 2)
max_connections = 512              # connections open at once (local readers' included), 1 to 65536; default 512
idle_timeout = 600                 # seconds without a whole request before a connection is closed; 0: never; default 600
question_timeout = 30              # seconds a question may take (a Find, a watch's first answer); 0: no limit; default 30

[tls]                              # made by `cepheus cluster init` (the CA and srv1) and `cepheus cluster cert`
ca = "/etc/cepheus/ca.pem"         # the cluster's CA: the certificates it signed are trusted
cert = "/etc/cepheus/srv1.pem"     # this server's certificate (its chain), signed by the CA
key = "/etc/cepheus/srv1.key"      # its private key, readable by the server's user only

[storage]
data = "/var/lib/cepheus"          # one directory a database inside it, and the server's own files
cache = "4G"                       # the page cache of the runs: K, M, G or bytes; default 1G, or 1/8 of the memory limit
erase_within = 3600                # seconds an erasure waits at most for a merge before its compaction; 0 to 2592000; default 3600
idle_close = 0                     # seconds a database nobody holds stays open before it is closed; 0 to 604800; default 0: never

[log]
slow_ms = 200                      # a question or a write of this many ms or more gets a line; 0: none; default 200

[[database]]                       # at least one; names unique: lower-case letters, digits, '_', '-', at most 64
name = "shop"
[[database]]
name = "stock"
```

- Les chemins relatifs le sont par rapport au répertoire de `cluster.toml`.
- `[clients]` demande `socket`, `listen`, ou les deux. `listen` demande `[tls]` : sur TCP, un programme parle toujours
  TLS (le protocole qui chiffre une connexion TCP, décrit plus bas), si bien que son token ne traverse jamais un
  réseau en clair (une seule façon de faire, même sur loopback).
- Une section ou une clé inconnue, une clé manquante, un mauvais type, deux bases ou deux peers du même nom : le
  serveur refuse de démarrer, et dit quelle ligne ou quelle clé (une configuration n'est jamais devinée).
- Une base déclarée et pas encore sur le disque est créée au premier démarrage (son répertoire sous `data`).
- `max_connections` borne les connexions ouvertes à la fois, de l'instant où le serveur les accepte jusqu'à leur
  fermeture (un thread chacune, et un file descriptor, le numéro par lequel un processus désigne un fichier ou un
  socket ouvert). À la limite, une nouvelle connexion prend la place de la plus ancienne connexion qui n'a encore
  montré aucun token, et celle-ci est fermée sans un mot (une connexion qui a montré son token n'est jamais prise :
  ceux qui se connectent sans rien envoyer ne peuvent pas tenir les programmes dehors) ; quand chaque connexion en a
  montré un, la nouvelle est fermée aussitôt : sur le Unix socket après une frame
  d'erreur (un message du protocole qui porte une erreur) `too_many_connections`, sur TCP sans un mot et avant son
  handshake TLS (les premiers échanges, où les deux côtés s'accordent sur des clés), pour qu'une connexion refusée ne
  coûte au serveur aucun handshake. Le log dit combien ont été refusées,
  au plus une fois par seconde. La valeur par défaut, 512, laisse de la place sous la limite par défaut de systemd, 1 024 descriptors par
  service (`LimitNOFILE`), que se partagent les fichiers des bases (un segment de journal, un fichier de run par
  niveau) ; relevez les deux ensemble. Un serveur à court de descriptors le dit dans son log et recommence à accepter
  dès que des connexions se ferment (`accept` échoue avec `EMFILE` ; la connexion attend dans la file du noyau).
- `idle_timeout` : une connexion doit envoyer une requête entière dans ce nombre de secondes après sa requête
  précédente, et doit prendre ce que le serveur lui envoie dans le même délai ; sinon le serveur lui envoie une frame
  d'erreur `idle` (id de requête 0) et la ferme. Avant son Hello, elle a 10 s depuis que le serveur l'a acceptée (ou
  `idle_timeout`, s'il est plus court) pour son handshake TLS et son Hello, quel que soit `idle_timeout` (0 compris) ;
  le client d'un programme abandonne après 5 s. Des octets qui arrivent au compte-gouttes sans former une requête ne
  gardent pas une connexion ouverte : l'horloge est regardée après chaque lecture, dans le handshake TLS et aussi dans
  un record TLS (un bloc chiffré du flux TLS), si bien que l'autre bout qui envoie un octet à la fois, chacun dans le
  timeout du socket, est fermé (l'attaque Slowloris, R. Hansen 2009 : tenir les connexions d'un serveur en envoyant
  très lentement). La bibliothèque d'un
  programme garde sa connexion en vie avec `Ping`, ou se reconnecte : le client (le moteur du package Cesia) renvoie
  une lecture (Open, Get, Find, Ping, status) sur une nouvelle connexion après une connexion rompue, dans son budget de retries (le nombre de
  nouvelles tentatives permis), comme il le fait pour les écritures (G14). Le `idle_session_timeout` de PostgreSQL est
  désactivé par défaut et son `authentication_timeout` est d'une minute ; le `timeout` de Redis est désactivé par
  défaut.
- `question_timeout` : une question (un Find, la première réponse d'un Watch) finit avec l'erreur `timeout` une fois
  qu'elle a tourné ce nombre de secondes, son message nommant le temps ; le travail s'arrête là (il est regardé tous
  les 1 024 candidats de chacun de ses domains, une lecture de l'horloge monotone, celle qu'un changement de l'heure ne
  fait pas bouger, ce qui coûte moins de 1 % à une question, mesuré). Un programme peut donner à une question un temps
  plus court (`timeout` en Cesia : protocole 6) ; un plus long ne compte que d'un token admin,
  pour qu'un token qui peut lire ne prenne pas plus des cœurs du serveur que le serveur n'en donne à chaque programme.
  Une question dont le programme a fermé sa connexion s'arrête aussi, ses domains rendus (la connexion est regardée
  avec le `POLLRDHUP` de `poll` au plus toutes les 10 ms de la question : le `client_connection_check_interval` de
  PostgreSQL, désactivé par défaut chez lui). Le `statement_timeout` de PostgreSQL est désactivé par défaut ; SQLite
  n'a pas de réglage à lui (le `sqlite3_progress_handler` ou le `sqlite3_interrupt` d'un programme) ; Datomic prend le
  `:timeout` d'une requête. Les écritures n'ont pas de temps : un groupe est tout ou rien, et les budgets du writer le
  bornent ([limites](limits.md#les-écritures)).
- `slow_ms` : une question (un Find, la première réponse d'un watch) ou une écriture qui prend ce nombre de
  millisecondes ou plus au serveur, de sa requête à sa réponse (celle d'une écriture une fois son groupe durable),
  reçoit une ligne dans le log du serveur, ses valeurs laissées de côté : `cepheus: slow question: database shop, token
  shop-web, 1722.7 ms, 37074621 candidates, 20 rows, ok: find give x0 x1 where [x0 invoice/status ?] [x0
  invoice/client x2] [x1 invoice/client x2] sort column 1 desc limit 20`. De 0 à 3 600 000 (une heure) ; 0 : aucune ligne. Ce que tient la ligne, et comment
  la lire : [les questions et les écritures lentes](production.md#les-questions-et-les-écritures-lentes).
- `erase_within` : un effacement ([plus bas](#effacement-et-rétention)) est compacté après le premier merge qui le
  suit, et au plus tard au premier tick (chaque seconde) une fois qu'il a attendu ce nombre de secondes : 0 compacte à
  la seconde suivante, au prix d'un merge complet de la base à chaque fois.
- `idle_close` : une base sur le disque qu'aucune connexion ne tient et que personne n'a utilisée depuis ce nombre de
  secondes est fermée, puis rouverte à la connexion suivante ([plus bas](#des-bases-fermées-quand-personne-ne-sen-sert)) ;
  0, le défaut, garde toutes les bases ouvertes.

### tokens.toml

Le fichier des tokens des programmes, à côté de `cluster.toml`, lisible par le seul utilisateur du serveur (mode
0600). Il contient des hashs (une empreinte calculée à partir de chaque token, dont on ne peut pas retrouver le
token), jamais des tokens ; les commandes plus bas l'écrivent.

```toml norun
[[token]]
name = "shop-web"
hash = "blake2b-256:9f4c...e1"
databases = { shop = "write", stock = "read" }
[[token]]
name = "billing"
hash = "blake2b-256:0c7d...a2"
databases = { shop = { read = ["client", "invoice"], add = ["invoice"] } }
[[token]]
name = "ops"
hash = "blake2b-256:51aa...07"
admin = true
```

- `read` : Open, Get, Find sur cette base. `write` : la lecture et Write. `admin = true` : les opérations du serveur
  (`status`) ; aucun droit sur les données à lui seul.
- **Les droits par kind**, `{ read = [...], add = [...] }` : le droit de lire, et d'ajouter, seulement les kinds
  nommés. Le **kind** d'une propriété (sa sorte) est son nom jusqu'à son premier `/` : `invoice/Total` est du kind
  `invoice`, comme le nomme le `cepheus.Kind("invoice", ...)` du client Cesia. Voir [les droits](#les-droits-g16).
- **Un motif de noms**, `"t-*" = "write"` : un préfixe suivi d'une seule `*` à sa fin atteint toute base dont le nom
  commence par le préfixe et continue (`t-*` atteint `t-42`, pas `t-`), y compris celles ajoutées plus tard, comme une
  ligne du `pg_hba.conf` de PostgreSQL nomme des bases. Une base nommée exactement l'emporte sur tout motif, et le
  motif le plus long sur les autres. `cepheus token add app --database 't-*=write'` ; un motif ailleurs qu'à la fin, ou
  seul (`*`), est refusé.
- Le serveur relit le fichier dans la seconde qui suit un changement (de sa date de modification, de sa taille ou de
  son inode) ; un token retiré, ou dont les droits ont été réduits, prend effet à la requête suivante de chaque
  connexion qui le tient (G16). Un fichier qui ne se lit pas comme du TOML valide n'est pas chargé (le serveur dit
  pourquoi, et garde les tokens qu'il avait).
- Un fichier absent ne contient aucun token : le serveur refuse alors tous les programmes.

### Les commandes

```text
cepheus cluster init NAME --dir DIR [--host H]...
                                         a new cluster: its CA (DIR/ca.pem, DIR/ca.key), the certificate of its first
                                         peer srv1 for the hosts H (default localhost and 127.0.0.1: DIR/srv1.pem,
                                         .key), DIR/cluster.toml (a fresh id, srv1, a socket in DIR/run, TCP on
                                         127.0.0.1:7400 with TLS, the data in DIR/data, one database "main")
cepheus cluster cert NAME --dir DIR [--host H]...
                                         a certificate of the cluster's CA for NAME and its hosts (another server, a
                                         renewed one): DIR/NAME.pem, DIR/NAME.key
cepheus serve --config FILE              run the server until SIGTERM or SIGINT
cepheus stop --config FILE               SIGTERM to the server that holds FILE's data, and wait for it to end
cepheus status [--format text|prometheus] --config FILE
                                         what the server holds and does, and its times; an admin token in
                                         CEPHEUS_TOKEN; --format prometheus: in Prometheus's text format
                                         (production.md, "What to watch")
cepheus token add NAME --database DB=read|write|read:KIND,...;add:KIND,... ... [--admin] --config FILE
                                         a new token, printed once on stdout (cph_ and 43 characters); its hash goes
                                         to tokens.toml
cepheus token list --config FILE         names and rights (never the tokens)
cepheus token remove NAME --config FILE  removed: its connections are refused at their next request
cepheus cluster init --config FILE       the running single server grows into a Raft cluster of one: it stops
                                         cleanly and starts again as its leader; an admin token in CEPHEUS_TOKEN
                                         ([members changed while it runs](#members-changed-while-it-runs))
cepheus cluster join --config FILE       this server, stopped, with no database of its own, waits to join a Raft
                                         cluster from its next start
cepheus cluster add HOST:PORT [--wait S] --config FILE
                                         the server at that peer address (made ready by cluster join) joins as a
                                         learner, then becomes a voter once it caught up; waits for it S seconds at
                                         most (3600 by default, 0: not); an admin token
cepheus cluster remove NAME --config FILE
                                         member NAME leaves the cluster, the leader too (it hands its leadership
                                         over); an admin token
cepheus cluster status --config FILE     the members, their roles and addresses, the change under way; an admin token
cepheus replicate PEER --config FILE     this server, stopped, becomes a replica of PEER at its next start
                                         (DATA/cepheus.role; [a replica](#a-replica))
cepheus promote [--force] --config FILE  the running replica becomes a primary; an admin token in CEPHEUS_TOKEN;
                                         --force without its primary's handover
cepheus db add NAME [--memory] --config FILE
                                         a database added to the running server, on the disk or held in memory only;
                                         an admin token in CEPHEUS_TOKEN ([databases added and dropped while the
                                         server runs](#databases-added-and-dropped-while-the-server-runs))
cepheus db drop NAME [--force] --config FILE
                                         a database dropped from the running server, its files removed; refused while
                                         other connections have it open, unless --force
cepheus db list [--details] --config FILE
                                         the databases the running server holds; --details: each one's state (open,
                                         closed), last use, size and last backup
cepheus import DB FILE --kind KIND [--map COL=FIELD]... [--link FIELD=KIND/KEY|id]... [--skip-bad] [--upsert] --config FILE
                                         the things of FILE (CSV or JSON lines), checked whole, then written; a token
                                         that writes DB in CEPHEUS_TOKEN ([import and export](operations.md#import-and-export))
cepheus export DB --kind KIND [--format jsonl|csv] [--link FIELD=KIND/KEY|id]... --config FILE
                                         every thing of KIND at one group, on stdout; a token that reads DB
cepheus verify DIR                       a database's files checked as they are, nothing changed: every frame,
                                         every page, the runs against the journal, the vault's records; each damage
                                         named (operations.md, "Verification")
cepheus backup --config FILE DEST        every database of FILE's server copied while it serves, into DEST/DATE,
                                         each copy checked, cut after its last whole frame, forced; no token
                                         (production.md, "Backups")
cepheus restore SRC DIR [--to-group N | --to-time T] [--replace]
                                         a backup restored into DIR, to its end, a group or a time, opened and
                                         checked, in a new epoch; --replace moves a database in DIR aside
cepheus verify|backup|restore --help     the usage, and the exit status: 0 done, 1 damage found, 2 refused or failed
cepheus erase DIR THING KIND [--why TEXT]
                                         on a database no server holds: the thing erased (as Erase), then compacted
cepheus compact DIR                      on a database no server holds: its retention, then its erasures compacted
                                         ([erasure and retention](#erasure-and-retention))
cepheus widen DIR                        on a database no server holds: switched to the wide thing numbers (up to
                                         2^46 - 1, its next runs of format 12), as a group past 2^31 - 1 does it; one
                                         way ([wide thing numbers](production.md#wide-thing-numbers))
```

Un premier serveur sur un portable :

```sh
cepheus cluster init shop --dir ~/shop
cepheus token add app --database main=write --config ~/shop/cluster.toml > ~/shop/app.token
cepheus serve --config ~/shop/cluster.toml &
# a program connects to ~/shop/run/.s.cepheus.7400 with the token of app.token
```

`cepheus status` affiche une paire `key: value` par ligne : `server` (l'id du serveur, créé à son premier démarrage et
gardé dans `data/cepheus.server`), `cluster`, `uptime_ms`, `connections`, `requests`, `gc_minor` et `gc_major` (les
passes du garbage collector du runtime OCaml depuis le démarrage ; le garbage collector est la partie qui libère la
mémoire que plus rien n'utilise), `stopping`, et pour chaque base `database.NAME.group` (son groupe durable le plus
récent), `.facts` et `.resent` (les écritures qui ont reçu une seconde fois leur réponse, tirée de la table des
sessions, G14) ; `role` et les lignes des replicas (une replica est un second serveur qui garde une copie des bases
d'un autre : [une replica](#ce-que-sert-une-replica)). Après elles, les temps du serveur : le cache de pages et le
disque, et pour chaque base les octets de son journal et de ses runs, ses merges, et ses questions et ses écritures
(les comptes depuis le démarrage, p50, p99 et maximum sur la dernière minute) ; `--format prometheus` affiche les
mêmes nombres dans le format texte de Prometheus. Chaque ligne : [ce qu'il faut surveiller](production.md#ce-quil-faut-surveiller).

### Les fichiers du serveur

```text
DATA/cepheus.lock          held (lockf) while the server runs: one server a data directory; holds its pid
DATA/cepheus.server        the server's id, made at its first start
DATA/NAME/                 a database: its files as in operations.md, and
DATA/NAME/sessions         its session table, a checkpoint (G14): written every second while writes come, and at stop
DATA/NAME/shared           the database is the server's: its journal is forced through the commit buffer
DATA/NAME/vault/           its files' bytes ([the vault](vault.md)), made at its first file
DATA/cepheus.role          the server's role, mode 0600: absent, a primary; replica_of (cepheus replicate), or
                           promoted_from and the epochs it opened (cepheus promote) ([a replica](#a-replica))
DATA/NAME/epochs           the database's history of promotions, mode 0600: absent, epoch 1 from group 1
DATA/NAME/handover         on a replica, the group its primary's clean stop handed over, mode 0600
CONFIG/vault.key           the master key of every vault of the server: 32 random bytes, mode 0600, beside
                           cluster.toml (never in DATA: a copy of the data opens no file without it), made at the
                           first file; keep a copy apart from the data, since without it no file opens
DATA/server.wal.1, .2      the commit buffer (below): two files that alternate; removed at start, once their frames
                           are in the journals, and at a clean stop
/dev/shm/cepheus-ID.visible
                           a database's visibility page (G15; ID: the database's id in hex): 4 KiB of memory (tmpfs),
                           the first 8 bytes the visibility number, mode 0600; made once, never replaced while the
                           server or a local reader runs; the server maps it and holds a lock on it (a copy of the data
                           directory run beside is refused), its local readers map it read-only. A database removed
                           leaves it until the next reboot (or remove it by hand once no server or reader runs)
SOCKET/.s.cepheus.PORT     the Unix socket, made at start, removed at stop
```

### Démarrage, arrêt, crash

**Démarrage.** Lire et vérifier `cluster.toml` et `tokens.toml` ; prendre le lock du répertoire des données (un second
serveur sur les mêmes données est refusé : G9 étendue au serveur) ; lire les fichiers du commit buffer
([plus bas](#plusieurs-bases-un-seul-fsync--le-commit-buffer)) ; ouvrir chaque base, en parallèle (un domain chacune, au
plus `domains` à la fois), chacune avec sa recovery (ce que fait une ouverture après un crash pour retrouver le
dernier état durable, [exploitation](operations.md#louverture-et-la-recovery)), qui récrit d'abord dans son journal
les frames (les blocs du journal, écrits chacun d'un seul tenant) que le buffer garde pour elle, et sa table des
sessions (son checkpoint, une copie sauvegardée de la table, puis le journal qui le suit) ; vider le buffer et lancer
ses rounds (ses fsyncs communs, décrits plus bas) ; ouvrir les listeners (les sockets sur
lesquels le serveur attend les connexions ; un fichier de socket laissé par un serveur mort est supprimé, un fichier
sur lequel répond un serveur vivant est refusé) ; démarrer les I/O domains ; dire à systemd que le serveur est prêt
(`READY=1` sur `$NOTIFY_SOCKET`, un seul datagramme : `sd_notify(3)`). Le serveur affiche une ligne : la durée des
ouvertures, le groupe de chaque base, les listeners.

**Arrêt** (`SIGTERM`, `SIGINT`, `cepheus stop`). Le leader d'un cluster Raft passe d'abord la direction à un autre
([plus bas](#larrêt-propre-du-leader--la-direction-passée)). Plus aucune nouvelle connexion ; les nouvelles requêtes reçoivent
`Err stopping` ; les écritures en cours deviennent durables et reçoivent leur réponse ; chaque base est fermée
proprement (son journal forcé, son marqueur `closed` : l'ouverture suivante ne force rien) et sa table des sessions
sauvegardée ; les fichiers du commit buffer sont supprimés ; le fichier du socket est supprimé ; le serveur sort avec
le code 0.

**Crash** (kill -9, coupure de courant). Chaque base fait sa recovery comme le moteur le fait à son démarrage suivant
(G1 à G13), avec les frames que le commit buffer a gardées ; les tables des sessions sont reconstruites à partir de leurs checkpoints et du journal (G14). La
bibliothèque d'un programme se reconnecte et renvoie ses écritures restées sans réponse : chacune est appliquée une
fois.

**Un disque en panne.** Quand le writer d'une base s'arrête sur une écriture ou un fsync qui a échoué
([G10](guarantees.md#g10-arrêt-sur-une-erreur-du-disque)), le serveur s'arrête (en moins d'une seconde) et sort avec
une erreur : systemd le redémarre, et la recovery décide de ce qui est durable
([G13](guarantees.md#g13-on-ne-se-fie-jamais-à-un-fsync-qui-a-échoué)). PostgreSQL fait de même depuis ses releases du
14 février 2019 (11.2, 10.7, 9.6.12...) : un fsync qui échoue l'arrête (PANIC) au lieu d'être retenté, parce que
« fsync() will report back that it succeeded, but the data ... would not actually be written » (ses release notes :
fsync() dira qu'il a réussi, alors que les données ne seraient pas vraiment écrites ; le réglage `data_sync_retry`,
désactivé par défaut, rétablit l'ancien comportement).

Une unité systemd :

```ini
[Service]
Type=notify
ExecStart=/usr/local/bin/cepheus serve --config /etc/cepheus/cluster.toml
User=cepheus
Restart=on-failure
TimeoutStopSec=120
MemoryMax=8G
```

### Effacement et rétention

Un `Erase` (le `cepheus.Erase(thing, db, kind = K)` de Cesia) est une écriture comme
une autre : il prend le droit que prend un `Delete`, va au primary (ou au leader Raft), et est appliqué par chaque
serveur qui applique le groupe. Chacun d'eux alors :

- détruit la clé du vault de chaque chose effacée qui possède des fichiers (`DIR/vault` ; G24), tout de suite ; un
  serveur mort avant de l'avoir fait, ou qui n'a pas pu atteindre son vault, le fait à son démarrage suivant. Seulement
  une clé qui existait quand l'effacement a été appliqué : une chose effacée dans un seul kind, ou écrite à nouveau,
  peut posséder un fichier ensuite, dont la clé reste ([le vault](vault.md#effacer-un-propriétaire)) ;
- note l'effacement (`DIR/erasures`), et le compacte après le premier merge qui suit, ou une fois qu'il a attendu
  `erase_within` secondes, ou à son démarrage suivant : les faits effacés quittent son journal et ses runs
  ([effacer](cesia.md#effacer-une-chose--le-droit-à-loubli)). Un replica compacte ainsi sa propre copie ; un membre Raft aussi, et
  son log Raft commence un nouveau segment, les plus anciens étant coupés dès que chaque membre tient ce qui suit ;
- après le compactage, le round suivant de son commit buffer va à l'autre fichier, et le fichier qu'il quitte, qui
  peut tenir les frames du groupe d'effacement et celles d'avant, est supprimé une fois ses journaux forcés.

Toutes les heures, chaque base applique sa rétention : les choses d'un kind gardé tant de jours (`cepheus.Kind(name,
fields, keep = 30)`) et faites avant sont effacées, par groupes de mille (by 0, why `"cepheus: keep
KIND"`), et le log dit combien. Un replica, et un follower Raft, le laissent au primary ou au leader, dont ils
appliquent les groupes. `cepheus compact DIR` fait les deux d'un coup sur une base qu'aucun serveur ne tient ;
`cepheus erase DIR THING KIND` y efface une chose ([les commandes](#les-commandes)). Aucune des deux n'a la master key
du vault : quand la base en a un, la clé des fichiers de la chose effacée est détruite au démarrage suivant du serveur.

### Des bases ajoutées et supprimées pendant que le serveur tourne

`cepheus db add NOM` crée une base pendant que le serveur sert, `cepheus db drop NOM` en supprime une, `cepheus db
list` les nomme : un token admin dans `CEPHEUS_TOKEN` ; par le protocole, les requêtes Admin `db add NOM [memory]`,
`db drop NOM [force]` et `db list` ; `cepheus.AddDatabase` et `cepheus.DropDatabase` en Cesia. Ce sont `CREATE DATABASE` et `DROP DATABASE [WITH (FORCE)]`
de PostgreSQL :

- **Où c'est gardé.** `cluster.toml` reste la source au démarrage ; ce qui a été ajouté ou supprimé depuis est dans
  le catalogue du serveur, `DATA/databases.toml` (mode 0600 ; écrit à côté, forcé, renommé et son dossier forcé avant
  la réponse ; comme PostgreSQL garde ses bases dans le catalogue `pg_database`, à côté de ses fichiers de
  configuration) : un `[[database]]` par base ajoutée (son nom, `memory`, son id), un `[[dropped]]` par nom supprimé.
  Au démarrage, le serveur tient les bases de `cluster.toml` moins celles supprimées, puis celles ajoutées. Une base de
  `cluster.toml` supprimée le reste jusqu'à ce qu'on l'ajoute de nouveau (une base nouvelle, vide) ; un nom déclaré
  dans `cluster.toml` avec un autre `memory` que celui du catalogue arrête le démarrage, en le disant.
- **Un ajout.** Le nom est fait de minuscules, de chiffres, de `_` et de `-`, 64 au plus (`invalid` sinon) ; un nom
  que le serveur tient est `exists`, de même qu'un dossier de ce nom dans le dossier des données qu'aucune base du
  serveur ne possède (déplacez-le d'abord). La base est créée et ouverte comme au démarrage, et les droits des tokens
  sont relus : un token qui la nomme l'atteint à son prochain Open, sans redémarrage (un token peut nommer une base
  avant qu'elle existe : `cepheus token add app --database tenant42=write`). La réponse : `database`, `index`,
  `memory`, et dans un cluster Raft `raft.index`.
- **Une suppression.** Refusée (`busy`, en disant combien) tant qu'une autre connexion a la base ouverte ; avec
  `--force` (`force`) elle est supprimée quand même, et ces connexions reçoivent `unknown_database` ("database N was
  dropped") à leur prochaine requête sur elle, une écriture en cours y reçoit `closed`. Ses watches finissent, son
  writer s'arrête, son dossier `DATA/NOM` est supprimé, ses frames dans le commit buffer sont lâchées. La dernière base
  du serveur n'est pas supprimée.
- **Une replica** suit le catalogue de son primary : elle le demande chaque seconde (protocole des peers 5,
  `Catalog`), ouvre ce que le primary a ajouté (copié et suivi comme toute base) et supprime ce qu'il a supprimé, son
  dossier avec. `cepheus db add` sur une replica est `read_only`, avec l'adresse du primary.
- **Un cluster Raft.** Le changement est une entrée du log (kind 5 : ajout ou suppression, en mémoire ou non, le nom),
  appliquée par chaque serveur dans l'ordre du log, comme etcd et CockroachDB ajoutent et retirent leurs ranges par
  leurs logs Raft ; un membre qui ne dirige pas renvoie la requête au leader (`moved`, que suivent `cepheus db` et les
  clients). L'id de la base est fait de l'id du cluster, du nom et de l'index de l'entrée, le même sur chaque serveur :
  un nom supprimé puis ajouté de nouveau est une autre base, et les frames du log qui nomment une base supprimée sont
  sautées. Un serveur qui démarre applique les entrées de son log que son catalogue ne tient pas encore ; une copie des
  bases ([plus bas](#un-serveur-en-retard-sur-le-début-du-log--une-copie-des-bases)) emporte le catalogue.
- `cepheus db list` : une ligne par base, `db.NOM: disk|memory, index I, group G, open on N connections`, et pour une
  base fermée faute d'usage `db.NOM: disk, index I, closed`. `cepheus db list --details` (la requête Admin `db list
  details`) : quatre lignes par base, `db.NOM.state` (`open` ou `closed`), `db.NOM.last_use` (son dernier Open, ou la
  fin de la dernière connexion qui l'avait ouverte, en UTC), `db.NOM.size` (les octets de son dossier) et
  `db.NOM.last_backup` (l'heure du dernier `cepheus backup` qui l'a copiée entière, lue dans `DATA/backups.toml`, ou
  `never`).

### Des bases fermées quand personne ne s'en sert

Un serveur d'une base par tenant tient beaucoup de bases dont personne ne se sert pendant des heures. Avec `[storage]
idle_close = N` (en secondes, de 1 à 604 800), le ticker ferme, une fois par seconde, chaque base sur le disque
qu'aucune connexion n'a ouverte, qu'aucun watch ni lecteur local ne suit, et que personne n'a utilisée depuis N
secondes : son writer s'arrête comme à un arrêt (son journal forcé, sa table des sessions écrite), son coffre et sa page
de suivi se ferment, et elle ne coûte plus que son disque (`database NOM closed: ...` dans le log). Son index et son
entrée au catalogue restent : le prochain Open de son nom, ou la prochaine requête sur son index, la rouvre au même
index (`database NOM opened again`), comme à un démarrage ; deux connexions qui l'ouvrent en même temps attendent une
seule ouverture, la seconde la trouvant ouverte (comme le `singleflight` de Go). PgBouncer ferme ainsi une connexion
serveur oisive après `server_idle_timeout`, et HikariCP une connexion oisive après `idleTimeout`.

- **Ce qui garde une base ouverte.** Une connexion qui l'a ouverte (même une qui n'envoie rien), un watch sur elle, un
  lecteur local qui la suit ; une base en mémoire n'est jamais fermée (la fermer la viderait). Le temps compte depuis
  son dernier Open ou la fin de la dernière connexion qui l'avait ouverte.
- **Une course.** Un Open inscrit sa connexion sous le verrou où la fermeture cherche les connexions, puis vérifie que
  la base est toujours là : soit l'Open passe d'abord et rien n'est fermé, soit il trouve la base fermée et la rouvre.
  Une requête qui atteint une base fermée un instant plus tôt la rouvre de la même façon.
- **Ce pour quoi ce n'est pas fait.** Le primary d'une replica et un cluster Raft gardent toutes leurs bases ouvertes
  (leurs logs et leurs copies suivent chacune) : `idle_close` est celui d'un serveur seul.
- **Une sauvegarde** copie une base fermée comme une base arrêtée ; une base rouverte pendant sa copie est lue comme
  une base ouverte ([sauvegardes](production.md#les-sauvegardes)). Une suppression rouvre d'abord une base fermée, puis la
  supprime comme toute autre ; l'ajout d'un nom fermé est `exists`.

## Plusieurs bases, un seul fsync : le commit buffer

**Pourquoi.** Une écriture est confirmée une fois sa frame durable, et rendre des octets durables coûte un **fsync**
(l'appel système qui ne revient qu'une fois que le disque tient ce qui a été écrit dans un fichier : 3 ms ou plus sur
le SSD de cette machine). Dans une même base, les écritures qui arrivent pendant qu'un fsync tourne partagent le
suivant (group commit, [architecture](architecture.md#le-journal--un-write-ahead-log)). D'une base à l'autre, elles ne
le partageaient pas tant que chaque base forçait son propre journal : 64 bases écrites à la fois faisaient 64 fsyncs
de 64 fichiers, et chaque écriture attendait après beaucoup d'entre eux. Les bases de PostgreSQL partagent un seul **WAL** (write-ahead log :
le fichier où chaque changement est rendu durable avant de compter), si bien que les commits de toutes se groupent.

**Ce qu'il fait.** Le serveur tient un journal à lui, le **commit buffer** :

```text
database d1: frame -> d1's journal (written, no fsync) --+
database d2: frame -> d2's journal (written, no fsync) --+--> a round: d1's frame | d2's frame | ...
database dN: frame -> dN's journal (written, no fsync) --+      appended to DATA/server.wal.N, one fsync,
                                                                then each of its frames is confirmed
```

Le syncer de chaque base (le thread qui fait les fsyncs de son journal) écrit sa frame dans son journal sans fsync, en
donne une copie au buffer, et attend la confirmation de cette frame avant d'écrire la suivante (une seule frame en vol
par base : la recovery en a besoin, plus bas). Un **round** (une tournée du buffer) prend toutes les frames venues
pendant que le round précédent était forcé, les ajoute en un seul enregistrement au fichier actif du buffer, et le
force une fois ; puis chaque frame du round est confirmée. Un seul round est en vol à la fois, si bien qu'avec 64
bases écrites à la fois, un fsync confirme jusqu'à 64 frames. Une frame qui arrive quand le buffer est au repos
(aucun round écrit ou en attente) et qu'aucun journal n'en force une à lui est forcée dans son propre journal, comme
avant le buffer : une base écrite seule ne paie aucune seconde écriture, et les frames des autres qui arrivent
entre-temps partagent le round suivant. `cepheus status` les compte : `commit_buffer.rounds`, `commit_buffer.frames`
(les frames que les rounds ont forcées) et `commit_buffer.alone` (les frames forcées dans leur propre journal).

Chaque journal reste la vérité de sa base (ses runs, sa recovery, ses sauvegardes et ses lecteurs locaux sont comme
avant) ; le buffer ne garde une seconde copie de chaque frame que jusqu'à un **checkpoint** de son journal (un fsync
de celui-ci). Ses deux fichiers alternent : quand le fichier actif dépasse 64 MB, le round suivant va dans l'autre,
une fois celui-ci propre ; le thread de nettoyage du serveur force chaque journal qui a des frames dans l'ancien
fichier, après quoi ce fichier peut être recommencé (son en-tête et son premier round écrits à côté, forcés, puis
renommés par-dessus lui). Un journal est aussi forcé quand il quitte un segment, avant qu'un merge ne nomme un run
(aucun run ne repose sur des frames que seul le buffer tient), et à la fermeture. Une frame de plus de 1 MiB, et la
frame d'un grand groupe, est forcée dans son propre journal et pas copiée : écrite deux fois, elle coûterait plus que
son propre fsync.

**Recovery.** Après une coupure de courant, les frames qu'un journal a écrites après son dernier fsync peuvent chacune
être perdues, gardées ou torn (déchirées : une partie seulement de leurs octets a atteint le disque), l'une
indépendamment de l'autre : la règle propre d'un journal (une fin torn est coupée ; une frame qui se vérifie après une
qui ne se vérifie pas est un dommage) couperait des frames confirmées, ou prendrait pour un dommage un trou suivi d'une
frame gardée. Donc au démarrage, avant d'ouvrir ses bases, le serveur lit les deux fichiers du buffer (le plus récent
peut finir par un round torn : celui qui était en vol au crash, jamais confirmé) ; l'ouverture de chaque base récrit
les frames que le buffer tient pour elle à leur place dans son journal, même là où le page cache (la copie des
fichiers que le noyau garde en mémoire) les montre déjà (un fsync qui a échoué a pu marquer ces pages clean,
c'est-à-dire identiques au disque : seule une écriture les rend à nouveau dirty, à écrire,
[G13](guarantees.md#g13-on-ne-se-fie-jamais-à-un-fsync-qui-a-échoué)), et les force ; chaque frame placée avant la dernière d'entre
elles et que le buffer ne tient pas doit se vérifier (elle a été forcée : sinon `Damaged`) ; la règle propre du journal
prend ensuite ce qui suit, au plus la seule frame en vol. Puis les deux fichiers sont supprimés et les rounds
commencent. Un arrêt propre force chaque journal et supprime les fichiers : un démarrage après lui ne lit rien.

**Les pannes.** Une écriture ou un fsync du buffer qui échoue, ou ceux d'un journal à un checkpoint, arrête le
buffer : chaque écriture suivante échoue avec `Io` et plus rien n'est confirmé
([G10](guarantees.md#g10-arrêt-sur-une-erreur-du-disque)) ; le round qui a échoué est aussitôt retranché de son fichier ; la
base dont l'écriture a échoué s'arrête, et le serveur sort en moins d'une seconde, comme plus haut. Une base ouverte
par un serveur est refusée par le propre processus d'un programme après un crash, tant que le serveur n'a pas démarré
une fois dessus : [exploitation](operations.md#une-base-dun-serveur), où le retour à une version antérieure est
expliqué aussi.

**Testé par** `test/wal_sim.ml` (trois bases qui partagent un buffer dont les fichiers alternent après 300 à
3 300 octets : écritures, rounds, nettoyages, merges, grands groupes et longues frames, morts du processus, coupures de
courant, crashs à l'intérieur de n'importe quel appel au disque, ceux de la recovery aussi, fsyncs du buffer et des
journaux qui échouent, une version sans le buffer qui ouvre une base après un crash ; après chaque recovery, chaque
base tient chaque groupe confirmé, exactement les groupes écrits, dans l'ordre ; `BUFFER_SEEDS`, 300 dans
`tools/test.sh`), `test/exhaustive.ml` partie 6 (chaque point de crash d'une exécution fixe de deux bases, chaque
fsync de celle-ci échouant à son tour, avec une réouverture dans le même boot), et `test/server_crash.ml` (un vrai
serveur de deux bases, tué 20 fois sous des clients qui écrivent : l'écriture de chaque reçu est là, une fois).
**Vérifié par model checking** (un programme parcourt tous les états d'un modèle du système) :
`spec/CommitBuffer.tla`.

## Le protocole

### Le framing

Le framing est le découpage d'une connexion en messages. Une connexion porte des **frames** (des messages, chacun d'un
seul bloc) dans les deux sens. Une frame commence par sa longueur : un lecteur prend donc une frame entière sans
l'analyser, et refuse une frame qui dépasse la limite avant de la lire :

```text
frame  = length u32 LE (the bytes after this field, 6 to 16 MiB + 6) | id u32 LE | kind u8 | flags u8 | body
flags  = bit 0 more: the reply continues in the next frame of this id (the rows of a Find)
         bit 1 error: the body is an error
```

- `id` : choisi par le client ; une réponse porte l'id et le kind (le type de message) de sa requête.
- Une frame de plus de 16 MiB reçoit la réponse `too_large` et la connexion se ferme : l'autre bout de la connexion,
  s'il annonce 4 GiB, ne peut pas faire allouer cette mémoire au serveur. Avant Hello, la limite est de 4 KiB :
  l'autre bout, tant qu'il n'a montré aucun token, tient au plus 64 KiB de la mémoire du serveur. Un nombre annoncé dans un corps (de faits,
  de lignes, d'opérations) plus grand que les octets qui restent est refusé avant que rien ne soit alloué.
- Les **valeurs** sont codées comme dans le journal : un octet de tag, qui donne le type (0
  int, 1 float, 2 false, 3 true, 4 text, 5 date, 6 money, 7 link), puis un varint en zigzag, les 8 octets d'un float,
  ou une longueur et les octets d'un texte. Un **varint** est un entier en groupes de 7 bits, les bits bas d'abord, le
  bit de poids fort de chaque octet disant « encore » (LEB128) ; le **zigzag** envoie 0, -1, 1, -2... sur 0, 1, 2,
  3..., si bien que les petits nombres négatifs restent courts. Un seul codage des valeurs partout : le journal, le
  wire protocol, et plus tard la réplication.

### Requêtes et réponses

| kind | corps de la requête | corps de la réponse |
|---|---|---|
| 1 Hello | la version en varint (1 à 16), le token en string, le programme en string, la session en varint (0 : une nouvelle) | Welcome : l'id du serveur, l'id du cluster, la session, la limite des frames, la limite des écritures en cours ; puis la place du serveur ([failover](#le-failover--ce-que-voit-un-programme)) : les membres d'un cluster Raft (un nombre, puis l'adresse de chacun pour les programmes ; 0 ailleurs), son rôle (0 il prend les écritures, 1 une replica, 2 un membre Raft qui ne dirige pas en ce moment), où vont les écritures (une adresse pour les programmes, ou vide), les adresses des autres serveurs du cluster. Un client plus ancien saute ces octets. Un second Hello sur une connexion est `invalid` (son token reste celui du premier) |
| 2 Open | le nom de la base | Opened : le handle (le numéro de la base ouverte sur cette connexion), le groupe le plus récent, les propriétés (id, nom, code du type, many, unique) ; au-delà de la limite des frames, en frames d'environ 1 MiB de propriétés, toutes sauf la dernière avec `more`, chacune avec son handle, son groupe et son nombre |
| 3 Get | handle, chose | Facts : le groupe de la vue, le nombre, (propriété, valeur)... ; au-delà de la limite des frames, en frames d'environ 1 MiB de faits, toutes sauf la dernière avec `more`, chacune avec son groupe et son nombre |
| 4 Find | handle, question, select, puis, seulement quand la question en a, ses opérateurs et son ordre : un octet 1, ses opérateurs (un nombre, puis chacun : 0 un pattern, 1 un range, 2 In : variable, nombre, valeurs, 3 Not : nombre, éléments, 4 Or : nombre d'alternatives, chacune un nombre et ses éléments, 5 Prefix : variable, texte, 6 Less : deux variables, 7 LessOrEqual : deux variables, 8 Optional : un pattern, depuis la version 7 ; 9 Trunc : sa variable, la variable de la date, l'unité et le fuseau (deux textes), depuis la version 9 ; 10 Match : la variable de son score (en zigzag, -1 pour aucune), la variable de sa chose, un nombre de champs, chacun une propriété et son poids (les 8 octets du float), la requête (un texte), depuis la version 11), Sort (un nombre, puis la colonne de chaque clé et un octet 1 quand elle est décroissante), Limit (0 : aucune), After (un octet 0, ou 1, un nombre et les valeurs) ; puis, depuis la version 6 et seulement quand le programme en donne un, le temps de la question en millisecondes (de 1 à une semaine ; l'ordre est alors envoyé, vide s'il le faut) | Rows (en frames d'environ 1 MiB, toutes sauf la dernière avec `more` ; un Give sans Sort qui dépasse les cellules que le serveur tient, lignes fois colonnes, est envoyé à mesure que ses lignes sont trouvées, aucune n'est tenue) : le groupe de la vue, les colonnes, le nombre, les valeurs ligne par ligne ; une cellule qu'un Optional a laissée sans valeur est le link $-2^{62}$, qu'aucune chose n'a (une valeur des lignes seulement) |
| 5 Write | handle, serial, floor, by (zigzag), why, nombre, opérations ; depuis la version 13, seulement quand il en a, les durées de vie : un nombre, puis chaque chose et ses secondes (zigzag ; [Expire](#les-bases-en-mémoire-et-expire)) | Receipt : le groupe, le nombre, (id temporaire de la nouvelle chose, son id)... |
| 6 Ping | des octets quelconques | Pong : les mêmes octets |
| 7 Admin | "status" ; "db add NOM", "db add NOM memory", "db drop NOM", "db drop NOM force", "db list" (un token admin ; [bases ajoutées et supprimées](#des-bases-ajoutées-et-supprimées-pendant-que-le-serveur-tourne)) ; "cluster init", "cluster add HOST:PORT", "cluster remove NOM", "cluster status" ([des membres changés pendant qu'il tourne](#des-membres-changés-pendant-quil-tourne)) | Status : le nombre, (clé, valeur)... |
| 8 Follow | handle (sur le Unix socket seulement) | Start : l'id de la base, le numéro de visibilité, le nombre, (lo, hi) de chaque run, du plus récent au plus ancien ; les descriptors de `visible` et de chaque run voyagent avec son premier octet. La connexion est alors le follow stream de la base ([lectures locales](#lectures-locales-g15)) |
| 11 Watch | handle, question, select, from (le groupe de la réponse que tient le programme ; 0 : aucune), puis ses opérateurs, Sort et Limit tels que Find les code, quand il en a (pas d'After ; Sort et Limit depuis la version 5), et le temps de sa première réponse comme celui de Find (version 6) | des pushes (des messages que le serveur envoie sans qu'on les lui demande) sur l'id du Watch, jusqu'à Unwatch ou une erreur ([questions vivantes](#les-questions-vivantes-watch)) |
| 12 Unwatch | l'id du Watch | Unwatched |
| 14 Put (version 3) | handle, serial, floor, by (zigzag), why, le kind du fichier, le nom, le media type, le propriétaire (0 : la clé propre de la base), cold (un octet), puis les premiers octets du fichier ; le flag `more` quand des Pieces suivent | Receipt du groupe de ses faits (kind/Name, Size, Type, Owner, Content), une fois ses octets et ce groupe durables ([le vault](vault.md) : le vault de fichiers, où le serveur garde les octets des fichiers) |
| 15 Piece | d'autres octets du Put de cet id ; `more` sauf sur le dernier | (la réponse du Put) |
| 16 Load | handle, chose, la propriété Content du kind, from, length (zigzag ; -1 : jusqu'à la fin) | les octets, en frames de 1 MiB, toutes sauf la dernière avec `more` |
| 17 Erase | handle, owner (une chose, > 0 ; réservé à un token qui écrit toute la base) | Erased |
| 18 Reads | un octet : 1, les lectures de cette connexion sur n'importe quel membre d'un cluster Raft (version 14 ; [les lectures sur n'importe quel membre](#les-lectures-et-ce-que-voit-un-programme)), 0 sur le leader | Status : "reads", "follower" ou "leader" (ce que fait le serveur : un serveur seul et une replica lisent chez eux) |
| 19 Why (version 16) | le handle (ou l'id d'une vue), 0, la limite (de 1 à 100 000 nœuds en tout), le nombre de faits, puis chaque fait : chose, propriété, valeur | Proofs : le nombre, puis pour chaque fait un octet 0 (pas un fait) ou 1 et sa preuve, nœud par nœud en préordre : Given, By (le nom de la règle, puis ses enfants), Hidden (un fait d'une propriété que le token ne peut pas lire : rien de lui), Cut (le nombre de prémisses restantes au-delà de la limite ou de 8 Mio de faits, 0 : pas comptées) |
| 20 View (version 16) | le handle, un groupe (un varint facultatif : une vue passée, en lecture seule) ou aucun (un fork de la base maintenant), les règles à y définir (un nombre, puis chaque nom et texte), les opérations à y écrire (celles de Write) | Viewed : l'id de la vue, $2^{30}$ ou plus, nommé à la place d'un handle par Get, Find, Watch, Why, Write et les requêtes RDF |
| 21 Unview (version 16) | l'id de la vue | Unviewed : la vue fermée, ses watches terminés |
| 22 Groups (version 16) | le handle, le filtre (by, un préfixe de la raison, from et until en millisecondes, after, before : chacun un varint ou un texte facultatif ; les choses : un nombre, puis chacune ; la limite, de 1 à 1000), un octet : 0 aucun changement, 1 chaque changement, 2 ceux des choses du filtre | Grouped : le nombre, puis chaque groupe (son numéro, son temps, son auteur, sa raison, son nombre de changements, et ses changements comme demandé : 1000 par groupe au plus), puis `before` (facultatif) : celui des suivants |
| 23 Revert (version 16) | le handle, les groupes (un nombre, puis chacun), un octet 1 pour partial, by (zigzag), why | Reverted : le reçu d'un Write, puis les faits remis, les changements gardés, et les faits sautés (chacun chose, propriété, valeur et le groupe plus récent qui l'a changé) |
| 24 Restore (version 16) | le handle, les choses (un nombre, puis chacune), le groupe, by, why | le reçu d'un Write |
| 25 RdfLoad (version 16) | le handle, la syntaxe, la base, les graphes, why, le nom (facultatif), le digest et la taille du document, le registre qu'il remplace (facultatif), le groupe d'où il repart, puis ses premiers octets ; le flag `more` quand des Pieces suivent, comme pour un Put | RdfLoaded : la chose du registre, les triples écrits, ceux sautés, les groupes qui l'ont écrit, ce sur quoi aucune règle ne raisonne (chacun un texte, un nombre et ses premiers exemples) |
| 26 RdfDump (version 16) | le handle, la syntaxe, les choses (un nombre, puis chacune ; aucune : chaque sujet), un octet 1 avec les faits dérivés | les octets du document, en frames d'environ 1 Mio, toutes sauf la dernière avec `more` |
| 27 Module (version 16) | le handle, la signature (un nombre, puis chaque IRI ou nom de propriété), des choses (un nombre, puis chacune : leurs IRI), un octet 1 avec les données, une syntaxe (facultative) | Extracted : la signature, les axiomes (des textes en syntaxe fonctionnelle), les noms des règles, le texte du module (facultatif) ; au-delà d'une frame, en parties avec `more`, chacune tenant des entrées entières des listes et une tranche du texte |
| 28 RdfLoads (version 16) | le handle | Records : le nombre, puis pour chaque chargement sa chose, son nom, son IRI `owl:Ontology` et sa version (des textes facultatifs), ses imports, ses groupes et son digest |

Sur un follow stream, le serveur pousse (id de requête 0) :

| kind | corps |
|---|---|
| 9 frame | le numéro (0 : une partie du rattrapage, pas visible à elle seule), le premier groupe, le nombre, puis les groupes tels que le journal les code ; une frame longue continue dans des frames du flag `more` qui ne portent que des octets |
| 10 runs | le numéro (le lecteur abandonne ses états sous des numéros plus petits), le nombre, (lo, hi) de chaque run, du plus récent au plus ancien ; leurs descriptors voyagent avec son premier octet |
| 13 durable | le numéro : les frames envoyées sous ce numéro et en dessous sont durables (les questions vivantes du lecteur donnent leurs changements) ; un lecteur qui ne connaît pas ce kind le saute |

- Une **question** est une donnée : des variables, des patterns (chose, propriété, valeur, chacune une variable, une
  chose ou une valeur) et des intervalles (ranges), comme le `Find` d'un programme Cesia ([Cepheus depuis Cesia](cesia.md#find--les-questions)) ; aucun code ne traverse le
  réseau, et chaque propriété est vérifiée contre le schéma de la base.
- **select** : `Give [x...]` donne ces variables de chaque réponse, dans cet ordre (aucune : toutes) ;
  `Group ([k...], [a...])` donne une ligne par clé distincte : les variables de la clé, puis les agrégats `Count`,
  `Sum x` (int, money), `Min x`, `Max x` (int, money, date), calculés dans le serveur sans construire les réponses (Q4
  plus bas : 100 lignes au lieu de 45 064) ; depuis la version 9, `Avg x` (le tag 4), `Distinct x` (5, le `Count(x)`
  de Cesia), `Values x` (6), `Quantile x p discrete` (7 : la variable, p en 8 octets d'un float, un octet),
  `Variance x population` (8) et `Stddev x population` (9 : la variable, un octet)
  ([les rapports](cesia.md#les-rapports--avg-countx-values-quantile-variance-stddev-trunc)). Une ligne d'un groupe
  avec `Values` est une ligne par valeur de sa liste, les autres cellules du groupe répétées (plusieurs `Values` : leurs
  listes côte à côte, une cellule après la fin d'une liste absente), ses lignes l'une après l'autre : une liste est
  plusieurs lignes, comme la liste d'une chose est plusieurs faits. Une cellule qu'un agrégat d'un rapport laisse vide
  (la variance d'un échantillon d'une seule valeur) est absente. À partir de la version 10,
  `Over (select, [each...], [window...])` (le tag 2) : le select sur lequel il porte (un Give ou un Group), les
  colonnes de ses lignes qui les coupent en groupes (un compte, puis chacune), puis ses fenêtres (un compte, puis
  chacune : 0 `Running`, son agrégat codé comme celui d'un Group, `Count` ou `Sum`, `Avg`, `Min`, `Max` d'une colonne,
  puis `last`, 0 pour un frame depuis la première ligne du groupe ; 1 `Rank`, les clés de Sort par lesquelles il classe
  et un octet 1 pour dense ; 2 `Prev`, une colonne et `back`) ; la colonne de chaque fenêtre vient après celles de ses
  lignes, dans cet ordre ([les fenêtres](cesia.md#les-fenêtres--running-rank-prev-each)). Au plus 64 fenêtres et 64
  colonnes d'Each ; un `Over` d'un `Over` est refusé à la lecture.
- **Les versions.** La version 16 ajoute `Why` (kind 19), les vues que tient une connexion (`View`, 20, et `Unview`,
  21), l'historique (`Groups`, 22, `Revert`, 23, `Restore`, 24), le RDF sur le serveur (`RdfLoad`, 25, `RdfDump`, 26,
  `RdfLoads`, 28), le ⊥-module d'une signature (`Module`, 27), et les formules d'une question (`Bind` et `Test`, les
  tags 11 et 12 des opérateurs d'une question : une formule en son texte canonique, 65 536 octets au plus). Un
  programme de version 16 se connecte à un serveur plus ancien dans la version de ce serveur, et un appel qui demande 16
  (`Why`, `At`, `Suppose`, `Groups`, `Revert`, `Restore`, `Load`, `Dump`, `Loads`, `Module` de Cesia, une question avec
  une formule) est refusé dans le programme (`invalid` : il demande un serveur de protocole 16) avant d'être envoyé ;
  de même `Migrate(champ, fn, from = ancien)`, dont un serveur plus ancien connaît les requêtes mais dont il retirerait
  les valeurs converties à mesure que l'ancienne propriété se vide (`Migrate` sans `from` y fonctionne). La
  version 15 ajoute les liens qui nomment une chose d'une autre base (les faits de `cepheus/outside`, la propriété 15,
  dans un Write : `Connect(..., outside = true)`) et rien d'autre. La version 14 ajoute `Reads` (kind 18) et rien
  d'autre : un programme de version 14 ne
  l'envoie après la poignée de main qu'à un serveur de 14, et face à un plus ancien lit sur le leader, comme avant. La
  version 13 ajoute les durées de vie d'un Write (`Expire`, après ses opérations) et rien d'autre : un programme de
  version 13 se connecte à un serveur de 12 en 12, et une écriture avec une durée de vie est
  refusée dans le programme (`invalid` : elle demande un serveur du protocole 13) avant d'être envoyée. La version 12 ajoute l'opération Erase (le tag 6, plus bas) et la rétention d'un kind (le fait
  `cepheus/keep`, la propriété 12, une écriture comme une autre) et rien d'autre : un programme de version 12 se
  connecte à un serveur de 11 en 11, et un groupe avec un Erase ou un fait de la propriété 12 (un `Connect` avec un
  kind gardé tant de jours) est refusé dans le programme (`invalid` : "this server speaks protocol 11: Erase and the
  retention of a kind (keep) need a server of protocol 12") avant d'être envoyé, puisqu'un serveur plus ancien ferme
  la connexion sur une opération qu'il ne connaît pas et ne connaît pas la propriété 12. La version 11 ajoute les recherches (`Match`, le tag 10 des opérateurs) et la déclaration d'une
  propriété cherchable (le fait `cepheus/search`, la propriété 10, une écriture comme une autre) et rien d'autre : un
  programme de version 11 se connecte à un serveur de 10 en 10, et une question avec un `Match`, ou un `Connect` qui
  déclare un champ cherchable, est refusé dans le programme (`invalid` : « this server speaks protocol 10: Match and
  searchable properties need a server of protocol 11 ») avant d'être envoyé, puisqu'un serveur plus ancien refuse la
  requête en entier et ne connaît aucune propriété 10 ; une question sans eux est codée comme avant. Un `Watch` avec un
  `Match` est refusé par chaque serveur (chaque écriture du champ bouge chaque score : il faut redemander). La version
  10 ajoute les fenêtres et Each (le tag 2 du select) et rien d'autre : un programme de
  version 10 se connecte à un serveur de 9 en 9, et une question avec elles est refusée dans le programme (`invalid` :
  « this server speaks protocol 9: Running, Rank, Prev and Each need a server of protocol 10 ») avant d'être envoyée,
  puisqu'un serveur plus ancien ne peut pas lire le select ; une question sans elles est codée comme avant. Un `Watch`
  avec elles est refusé par chaque serveur (`invalid`). La version 9 ajoute les agrégats des rapports (les tags 4 à 9 des agrégats du select) et
  l'opérateur Trunc (le tag 9) et rien d'autre : un programme de version 9 se connecte à un serveur de 8 en 8, et une
  question avec l'un d'eux est refusée dans le programme (`invalid` : « this server speaks protocol 8: Trunc, Avg,
  Count(x), Values, Quantile, Variance and Stddev need a server of protocol 9 ») avant d'être envoyée, puisqu'un
  serveur plus ancien refuse la requête en entier ; une question sans eux est codée comme avant. La version 8 ajoute l'opération Delete (le tag 5, plus bas) et les liens qui nomment un kind (les
  faits de `cepheus/to` et `cepheus/delete`, les propriétés 7 et 8, dans un Write) et rien d'autre : un programme de
  version 8 se connecte à un serveur de 7 en 7, et un groupe avec un Delete ou l'un de ces faits est refusé dans le
  programme (`invalid` : « this server speaks protocol 7: Delete and links that name a kind need a server of protocol
  8 ») avant d'être envoyé, puisqu'un serveur plus ancien ferme la connexion sur une opération qu'il ne connaît pas et
  ne connaît aucune propriété 7 ou 8 ; un Delete d'un fichier (le `Delete` du package Cesia sur un kind de fichiers) est
  codé comme avant. La version 7 ajoute les opérateurs Less, LessOrEqual et Optional (les tags 6 à 8) et rien
  d'autre : un programme de version 7 se connecte à un serveur de 6 en 6, et une question avec l'un d'eux est refusée
  dans le programme (`invalid` : « this server speaks protocol 6: Less, LessOrEqual and Optional need a server of
  protocol 7 ») avant d'être envoyée, puisqu'un serveur plus ancien refuse un opérateur qu'il ne connaît pas ; une
  question sans eux est codée comme avant. La version 6 ajoute le temps d'une question (celui d'un Find, de la première réponse d'un Watch)
  et rien d'autre : un programme de version 6 se connecte à un serveur de 5 en 5, et une question avec un `timeout`
  est refusée dans le programme (`invalid` : « this server speaks protocol 5: a question's timeout needs a server of
  protocol 6 ») avant d'être envoyée, puisqu'un serveur plus ancien refuse les octets après la question ; le
  `question_timeout` propre au serveur borne chaque question quelle que soit la version du programme. La version 5
  ajoute le Sort et le Limit d'un Watch ([questions vivantes](#les-questions-vivantes-watch)) et rien d'autre :
  un programme de version 5 se connecte à un serveur de 4 en 4, et un watch avec Sort ou Limit est refusé dans le
  programme (`invalid` : « this server speaks protocol 4: a watch with Sort and Limit needs a server of protocol 5 »)
  avant d'être envoyé, puisqu'un serveur plus ancien refuse l'ordre d'un Watch. La version 4 ajoute l'opération `Incr` (plus bas : ajouter un nombre à un compteur) et rien d'autre : un programme de version 4 se
  connecte à un serveur de 3 en 3, et un groupe avec un `Incr` est refusé dans le programme (`invalid` : « this server
  speaks protocol 3 or older: Incr needs a server of protocol 4 ») avant d'être envoyé. La version 3 ajoute les
  fichiers (Put, Piece, Load, Erase) et rien d'autre : un programme de version 3 se connecte à un serveur de 2 en 2
  (comme plus bas), et un fichier est refusé dans le programme (`invalid` : « this server speaks protocol 2 or older:
  files need a server of protocol 3 »). La version 2 ajoute les opérateurs et l'ordre de la question (plus bas) et rien
  d'autre ; un serveur parle les versions 1 à 16, et répond de la même façon à chaque connexion. Une bibliothèque dit 2
  dans Hello ; un serveur de version 1 se contente de la refuser (`version`) et ferme, et la bibliothèque se reconnecte
  en 1 : ses questions de patterns et de ranges reçoivent leur réponse comme avant, et une question avec `Not`, `Or`,
  `In`, `Prefix`, Sort, Limit ou After est refusée dans le programme (`invalid` : « this server speaks protocol 1: ...
  need a server of protocol 2 ») plutôt qu'envoyée. Un programme de version 1 est servi par un serveur de 2 exactement
  comme avant.
- **L'ordre** : Sort, Limit et After sur les colonnes du select ([pages](cesia.md#sort-limit-et-after--des-pages)). Il suit
  le select seulement quand la question en a un, si bien que toute autre question est codée comme avant ; un serveur
  qui ne le connaît pas refuse un tel Find (« bytes after the request ») plutôt que d'y répondre sans trier.
- Une **opération** : 0 Add, 1 Retract, 2 Expect une valeur, 3 Expect aucune ; puis la chose (en zigzag : un id
  négatif est une nouvelle chose du groupe), la propriété, la valeur. 4 Incr (version 4) : la chose, la propriété,
  `by` (zigzag), puis un octet 0, ou 1 suivi de la chose (zigzag) et de la propriété d'`into`. Un token ajoute un
  `Incr` quand il peut ajouter au kind du compteur et à celui d'`into` ([les droits](#les-droits-g16)). 5 Delete
  (version 8) : la chose (zigzag), puis le nom du kind (une string d'au plus 255 octets) : les faits de la chose de ce
  kind retirés au writer, et les liens qui nomment le kind suivis ([supprimer une chose](cesia.md#supprimer-une-chose)).
  6 Erase (version 12) : comme Delete, et les choses qu'il supprime effacées ([effacer](cesia.md#effacer-une-chose--le-droit-à-loubli)) ;
  les droits d'un token sont vérifiés comme pour un Delete.
- Chaque lecture nomme le groupe de la vue qui lui a répondu, chaque reçu (Receipt, la réponse à une écriture) son
  groupe : un programme peut vérifier ce qu'il a lu contre ce qu'il a écrit.

### L'ordre, le pipelining et la back-pressure

- **Pipelining** : un client peut envoyer des requêtes sans attendre les réponses, jusqu'à la limite qu'annonce
  Welcome (1 024 écritures en cours, c'est-à-dire envoyées et pas encore répondues, par connexion). Les lectures d'un
  même lot reçoivent leurs réponses en un seul appel système.
- **Les réponses peuvent arriver dans le désordre**, reliées à leur requête par l'id : un long Find ne retient pas les
  courts Gets envoyés après lui (les écritures reçoivent leur réponse quand elles sont durables, les lectures tout de
  suite). PostgreSQL et Redis répondent dans l'ordre sur une connexion.
- **Ce qui reste ordonné** : les écritures d'une connexion vers une base atteignent son writer dans l'ordre d'envoi
  (« monotonic writes », Terry et al. 1994) ; une requête envoyée après l'arrivée du reçu d'une écriture voit cette
  écriture (« read your writes »), puisqu'un reçu n'est envoyé qu'une fois son groupe publié (G5).
- **Back-pressure** (le côté lent qui ralentit le côté rapide au lieu d'être submergé) : à la limite des écritures en
  cours, le serveur cesse de lire ce socket ; les buffers du noyau (sa mémoire d'attente) se remplissent et les
  écritures du client attendent. Rien n'est perdu et aucune erreur n'est à traiter. Les lignes d'un Find sont envoyées
  frame par frame : la frame suivante n'est codée qu'une fois que le socket a pris la précédente (les index words de
  sa réponse, la forme sur 64 bits de chaque valeur dans les index, sont d'abord rassemblés, 8 octets par valeur, si
  bien qu'une très grande réponse coûte ses words dans la mémoire du serveur jusqu'à ce qu'elle soit envoyée).

### Les questions vivantes (Watch)

Un `Watch` tient une question à jour : c'est une question vivante (live question), qu'on appelle aussi un watch. Ses
pushes arrivent sur l'id du Watch, kind 11, chacun un message :

```text
answer = 0 | group | cols | count | rows                          the whole answer at group
change = 1 | group | cols | added: count | rows | removed: count | rows
same   = 2 | group                                                 nothing the question reads changed since from
```

- Le premier push est la réponse au groupe durable le plus récent, ou `same` (« le même ») quand `from` est donné, que
  le ring des changements récents du serveur (un anneau qui garde les changements de son dernier million de faits, les
  plus anciens remplacés par les nouveaux) couvre chaque groupe après lui, et qu'aucun d'eux ne touche les patterns de
  la question (une propriété et ses constantes). Ensuite un `change` pour chaque groupe durable qui change les lignes,
  dans l'ordre des groupes. Une longue réponse ou un long changement continue dans des frames d'environ 1 MiB avec le
  flag `more`, chacune de la même forme, ses lignes ajoutées à celles du message.
- **Durable d'abord.** Un changement se calcule pendant que sa frame est forcée sur le disque (le syncer passe la frame
  au hub de la base, le thread qui calcule ses questions vivantes, au moment où il la prend) et part une fois la frame
  durable : rien de ce qu'un crash pourrait défaire n'est jamais montré.
- **Une erreur termine le watch** : `lagging` (« en retard » : la connexion tient plus de 8 MiB de pushes qu'elle n'a
  pas pris, ou le hub a pris 65 536 frames de retard, ou un grand groupe dans sa propre frame a changé la base : le
  programme relance le watch depuis le groupe de son dernier message) ; `denied` (le token n'a plus le droit de lire la
  base : G16 se vérifie à chaque message, la table des tokens n'étant relue que quand elle a changé) ; `stopping` (le
  serveur ou la base s'arrête) ; `internal` (le serveur a échoué sur la question du watch à une frame, ce qui ne
  termine que les watches de cette question, ou sur les watches de la base dans leur ensemble, ce qui les termine
  tous : relancer le watch ; le log dit pourquoi).
- **Personne n'attend un watch.** Le writer et le syncer donnent chaque frame à une queue et continuent ; un thread de
  hub par base suivie l'évalue, tous les threads de hub dans un domain à eux (créé au premier `Watch` : rien ne tourne
  pour une base que personne ne suit) ; un push va dans le buffer de sa connexion, qu'un thread de la connexion envoie,
  si bien qu'un programme qui ne lit jamais ne retient que sa propre connexion (testé : `test/server_limits.ml` ;
  mesuré plus bas).
- **Le follow stream** porte `durable` (kind 13) après que chaque frame est durable : un lecteur local calcule les
  questions vivantes de son propre programme à partir des frames qu'il applique, pendant le fsync du serveur, et les
  donne à `durable`. Un lecteur d'une version plus ancienne saute ce kind.
- **Sort et Limit** (version 5) : les lignes du watch sont celles de Find avec les mêmes Sort et Limit au groupe de
  chaque message, et les lignes de chaque message viennent dans l'ordre (celles de la réponse, les lignes ajoutées et
  les lignes retirées d'un changement). Le hub tient la fenêtre (window) de chaque watch de ce genre, k lignes et sa
  dernière : les lignes d'un frame sont comparées à la dernière, et une ligne qui quitte la fenêtre est remplacée par
  un seul Find After la dernière ligne, Limit les lignes qui manquent, sur le fil du hub, avec la question même du watch
  (les droits pour lesquels sa première réponse a été vérifiée) et le budget de questions du serveur (au-delà, ce watch
  se termine `too_large`). Un Limit de plus de 100 000, un After, un Limit sans Sort, et des agrégats avec Sort ou Limit
  sont refusés (`invalid`) : [Sort et Limit dans un watch](cesia.md#sort-et-limit-dans-un-watch), la règle vérifiée par
  model checking dans `spec/WatchWindow.tla`.
- **Les bornes.** Une connexion garde au plus 1 024 watches, le serveur 65 536, et ce que leurs fenêtres et leurs
  groupes gardent entre deux messages compte comme des cellules, au plus celles d'une réponse pour une connexion ; la
  première réponse d'un watch est construite dans les bornes d'une réponse, sous le lock du hub. Au-delà de l'une
  d'elles, le Watch est `too_large` ; un watch que le serveur a terminé ne compte plus
  ([limites](limits.md#le-serveur)).
- Ce qu'est un changement, et comment il se calcule : [Cepheus depuis Cesia](cesia.md#watch--les-questions-vivantes) ;
  la règle de reprise est vérifiée par model checking dans `spec/Watch.tla` (pas de trou, pas de répétition, les lignes
  jamais plus anciennes que le dernier message : 1 015 657 états ; sans le test des patterns touchés ou sans la borne
  du ring, TLC trouve un contre-exemple).

### Erreurs

Chaque réponse est une valeur ou une erreur `{code, message}`. Les codes du moteur : `conflict`, `invalid`, `unique`,
`damaged`, `io`, `busy`, `closed` ([erreurs](errors.md)). Ceux du serveur :

| code | quand | que faire |
|---|---|---|
| `auth` | Hello avec un token inconnu ; une requête avant Hello ; un token retiré depuis | vérifier le token ; la connexion se ferme |
| `denied` | il manque au token le droit pour cette base ou cette opération ; une session d'un autre token | un token qui a ce droit |
| `version` | Hello avec une version du protocole que le serveur ne parle pas (il parle les versions 1 à 16) | une bibliothèque se reconnecte dans la version d'avant ; sinon, un serveur et une bibliothèque d'une même release |
| `too_large` | une frame de plus de 16 MiB (la connexion se ferme) ; une question qui dépasse le budget de travail du serveur, ou une réponse qu'il tiendrait au-delà de ses cellules (un Find avec Sort ou des agrégats, la première réponse d'un watch) ; un Watch au-delà des watches d'une connexion ou du serveur ([limites](limits.md#les-questions)) | écrire en groupes plus petits ; poser une question plus étroite, ou demander des pages ; faire d'abord un Unwatch |
| `unknown_database` | un nom ou un handle que le serveur ne tient pas | la déclarer dans cluster.toml |
| `stopping` | le serveur s'arrête | se reconnecter : la bibliothèque le fait |
| `too_many_connections` | une nouvelle connexion sur le Unix socket alors que le serveur tient `max_connections` connexions (id de requête 0 ; sur TCP la connexion est fermée sans un mot) | se connecter plus tard, ou relever la limite |
| `idle` | aucune requête entière pendant `idle_timeout` secondes, ou aucun Hello dans les 10 s qui suivent la connexion (id de requête 0, puis le serveur ferme la connexion) | envoyer `Ping` entre-temps, ou se reconnecter : le client Cesia le fait |
| `timeout` | une question (un Find, la première réponse d'un Watch) a dépassé son temps : le `question_timeout` du serveur, ou le temps plus court que son programme lui a donné ; les frames déjà envoyées d'un Find en flux finissent par elle ([limites](limits.md#les-questions)) | poser une question plus étroite, ou demander des pages ; donner un `timeout` plus long (un token admin au-delà de celui du serveur) |
| `refused` | une écriture renvoyée après qu'une écriture plus tardive de sa session a été appliquée, et dont la première erreur s'est perdue quand le serveur a redémarré (si c'est le même serveur qui l'a refusée, son erreur est redonnée à la place) | elle n'a pas été appliquée : décider à nouveau |
| `missing` | Load d'une chose qui n'a pas de fichier de ce kind ; un chunk (un morceau d'un fichier) que le vault ne tient pas | |
| `erased` | Load, ou Put, d'un propriétaire dont la clé a été effacée | |
| `invalid` | une requête mal formée (la connexion se ferme), une question qui ne passe pas la vérification, un numéro de série sous le floor de sa session, un why qui commence par le marqueur du serveur, `Follow` sur une connexion qui a des écritures en cours | corriger la requête |
| `denied` (Follow) | `Follow` sur TCP : les lectures locales sont pour les programmes de la machine du serveur, par son Unix socket | lire à travers le serveur ; le client Cesia le fait de lui-même |
| `busy` (Follow) | `Follow` quand les fichiers de runs n'ont pas pu être ouverts huit fois de suite (des merges les supprimant entre-temps) | suivre à nouveau : le client Cesia le fait, en moins de 100 ms |
| `internal` | le serveur a échoué sur une requête, ou dans une autre tâche de la connexion (la réponse d'une écriture, un push), sur ce qu'il n'attendait pas : un bug, ou de la mémoire qui a manqué. Sur l'id de la requête, ou sur l'id 0 ; puis la connexion se ferme, ses écritures en cours recevant d'abord leur réponse ([plus bas](#une-requête-qui-fait-échouer-le-serveur)) | se reconnecter (le client Cesia le fait) ; signaler la ligne du log du serveur |
| `read_only` | `Write`, `Put` ou `Erase` sur une replica ; le message nomme son primary (le serveur qui prend les écritures) et l'adresse du primary, et l'adresse du primary pour les programmes suit le message, comme pour `not_leader` | écrire au primary : un client à qui l'on donne plusieurs serveurs y va de lui-même ([failover](#le-failover--ce-que-voit-un-programme)) |
| `denied` (Follow, replica) | `Follow` sur une replica : son état est en retard sur celui de son primary | lire par le socket ; le client Cesia le fait de lui-même |
| `invalid` (promote) | `promote` (qui fait d'une replica un primary : la promotion) sur un primary, pendant que le primary envoie encore, ou sans son handover (la passation que fait l'arrêt propre du primary) et sans `--force` | arrêter proprement le primary, puis promouvoir ; `--force` une fois qu'il ne peut plus écrire |
| `busy` (promote) | une promotion en cours, ou une page de visibilité tenue par un autre serveur de cette machine | promouvoir à nouveau une fois qu'elle s'est terminée |
| `unreachable` (promote) | la connexion a rompu avant la réponse : la promotion a été faite une fois ou pas du tout | `cepheus status` dit laquelle des deux |

### Les vues d'une connexion (protocole 16)

Une **vue** est une base qu'une connexion lit à part de la base maintenant : la base telle qu'elle était après un groupe
passé (`At` en Cesia), ou un fork d'elle maintenant où les écritures restent (`Suppose`). `View` en fait une et donne
son id, à partir de $2^{30}$, qu'une requête suivante nomme à la place du handle d'une base : `Get`, `Find`, `Watch`,
`Why`, les requêtes RDF, et `Write` pour un fork (une vue passée est en lecture seule : `invalid`, « a past view is
read-only »).

- **Faite depuis le journal.** Une vue passée est l'état actuel de la base avec les changements des groupes plus récents
  défaits, les plus récents d'abord ([l'historique](cesia.md#lhistorique--groups-history-at-suppose-revert-et-restore)) ;
  1 000 000 de changements au plus sont défaits pour une vue, au-delà de quoi la requête reçoit `too_old`, qui nomme le
  plus ancien groupe atteint. Un fork partage l'état d'où il part (une structure persistante) : il ne copie rien.
- **Tenue par la connexion.** Une connexion tient 16 vues au plus (`too_large` au-delà) ; `Unview` en ferme une, une vue
  sans usage pendant 600 s est fermée par le ticker du serveur, et toutes se ferment avec leur connexion. La mémoire
  d'une vue, ce sont ses changements défaits, ou les écritures de son fork.
- **Les droits.** Une vue se lit avec les droits du token sur sa base ; les faits d'une vue passée d'un kind que le token
  ne peut pas lire ne sont pas donnés, comme pour la base maintenant.

## Écritures appliquées une seule fois, les sessions (G14)

Une écriture dont la réponse se perd (la connexion a rompu, le serveur est mort) laisse son programme dans le doute :
renvoyée, elle pourrait être appliquée deux fois (deux clients créés par une seule inscription). Les sessions lèvent
le doute.

- Welcome donne à la connexion une **session** (un nombre aléatoire de 62 bits) ; une bibliothèque qui se reconnecte
  l'envoie dans son Hello et la reprend.
- La bibliothèque numérote ses écritures dans la session : c'est le **numéro de série** (le champ serial) 1, 2, 3... ;
  avec chaque écriture, elle envoie son **floor** (son plancher), le plus petit numéro de série qui attend encore sa
  réponse.
- Le serveur garde, pour chaque base et chaque session, les reçus des numéros de série égaux ou supérieurs au floor.
  Un numéro de série revu reçoit son premier reçu (son groupe, et ses nouvelles choses numérotées comme la première
  fois) ; un numéro de série encore en cours attend l'issue du premier, et ne s'exécute jamais deux fois. C'est la
  méthode de la thèse d'Ongaro (section 6.3 : « Each server's state machine maintains a session for each client ...
  latest serial number processed ... along with the associated response », la state machine de chaque serveur garde
  une session par client, avec le dernier numéro de série traité et sa réponse), avec le floor pour que plusieurs
  écritures d'une session puissent être en cours.
- Chaque groupe que le serveur écrit porte son **origine** : le nom du token, la session, le numéro de série et le
  floor, dans le `why` du groupe, avant le texte du programme lui-même. Ainsi l'historique dit quel programme a écrit chaque groupe, et c'est le journal qui fait
  foi pour la table.
- La table est sauvegardée dans `DATA/NAME/sessions` chaque seconde tant que des écritures arrivent, et à l'arrêt
  (écrite à côté, forcée sur le disque, renommée). Au démarrage : le checkpoint, puis le journal après son groupe
  (`Journal.read_after`). Un checkpoint qui ne passe pas la vérification (son CRC, un checksum qui change si
  les octets changent) est ignoré : le journal est lu depuis son début, plus lentement, jamais faux.
- Une session oublie ses reçus une heure après sa dernière écriture ; une session garde au plus 4 096 reçus (une
  bibliothèque qui n'avance jamais son floor perd les plus anciens).

**G14 Écritures appliquées une seule fois.** *Promesse.* Une écriture envoyée avec une session et un numéro de série
est appliquée au plus une fois, quelles que soient les pannes ; une écriture renvoyée avec sa session et son numéro de
série jusqu'à ce qu'elle reçoive sa réponse est appliquée exactement une fois, et chaque réponse nomme le même groupe
et les mêmes nouvelles choses. *Sous* F1, F2 (les crashs et les coupures de courant du serveur), des connexions
rompues, des octets perdus ou retardés. *Conditions* : la même session et le même numéro de série sont renvoyés dans
l'heure qui suit la dernière écriture de la session ; le programme envoie un numéro de série donné avec les mêmes
opérations (un corps différent reçoit le reçu du premier). *Non couvert* : une écriture dont les retries sont épuisés
(`unreachable`) : appliquée une fois ou pas du tout, la réponse honnête que donne toute base de données en réseau pour
un commit dont la réponse s'est perdue.

*Esquisse de preuve.* (1) Dans un même processus serveur, la table est consultée et l'écriture marquée en cours sous
un seul lock, avant qu'elle soit envoyée au writer : une seconde copie la trouve en cours ou faite, donc une seule
copie s'exécute. (2) À travers un crash : le reçu de chaque écriture dont le groupe vient au plus tard au groupe du
checkpoint est dans le checkpoint, parce que le groupe du checkpoint est
$\min(\text{le groupe publié}, \text{le groupe publié quand chaque écriture en cours a été envoyée})$, et qu'une
écriture envoyée quand le groupe publié était $P$ prend un groupe après $P$ ; chaque écriture après le groupe du
checkpoint est dans le journal avec son origine, lu au démarrage. Un groupe durable est donc toujours retrouvé, et une
écriture qui n'était pas durable n'a pas été appliquée (G1, G3), si bien que la renvoyer l'applique une fois. (3) Les
ids des nouvelles choses sont recalculés à partir du premier nouvel id du groupe et de l'ordre de première apparition
dans les opérations, la règle par laquelle le moteur les numérote.

*Tests.* `server_sim` (simulation : chaque reçu, premier ou renvoyé, contre le journal : chaque (session, numéro de
série) dans au plus un groupe, le reçu le nomme ainsi que ses nouvelles choses ; à travers des crashs, des coupures de
courant, des checkpoints abîmés et des connexions rompues) ; `server_crash` (un vrai serveur tué 20 fois sous quatre
clients qui écrivent : aucune valeur deux fois, aucune confirmée puis absente) ; `server_unit` (la table : en cours,
faite, les floors, le checkpoint et son CRC).

## Lectures locales (G15)

Un programme sur la machine du serveur peut lire une base dans sa propre mémoire, sans round trip (l'aller-retour
d'une requête et de sa réponse) : c'est une **lecture locale**. Elle coûte 0,22 µs là où une lecture par le Unix
socket coûte 10,2 µs, et elle voit chaque écriture confirmée avant qu'elle ne
commence, exactement comme une lecture au serveur (G15). Le code du programme est le même : le client Cesia suit de
lui-même une base qu'il ouvre par le Unix socket, et lit à travers le serveur quand il ne le peut pas (sur TCP, ou
pendant que son follower est refait).

### Ce que le programme garde, et ce qu'on lui envoie

Un **follower** est la copie d'une base que garde un lecteur local : les **fichiers de runs** du serveur (les fichiers
triés et immuables du LSM-tree, [architecture](architecture.md)), lus par le page cache du programme lui-même (la
mémoire où il garde des pages de ces fichiers), chaque page vérifiée par son CRC à son arrivée (G7), et un delta des
groupes les plus récents (leurs changements, en mémoire), qu'il applique lui-même comme l'a fait le serveur
(`Resolve.replay`). Le serveur les lui envoie sur une seconde connexion au Unix socket (le **follow stream**, le flux
qui le tient à jour, ouvert par la requête `Follow`) :

```text
Follow {db}            the reader's right is checked (G16); then, over this connection only:
Start  {id, n, runs}   the descriptors of the visibility page and of each run file, passed by the kernel (SCM_RIGHTS)
Frame  {0, groups}     the groups after the newest run, up to the state visible under n (a catch-up)
Frame  {n, none}       that state is visible under n
Frame  {n+1, groups}   each frame the writer makes, sent as the writer takes it, before its fsync
Runs   {n, runs}       new runs (a merge, or a large group's run): the reader rests its states on them
```

- **Des descriptors, pas des chemins.** Un **file descriptor** est la poignée d'un processus sur un fichier ouvert ;
  un Unix-domain socket peut porter des descriptors d'un processus à un autre (« SCM_RIGHTS: Send or receive a set of
  open file descriptors from another process », unix(7) : envoyer ou recevoir des file descriptors ouverts d'un autre
  processus) : le receveur obtient son propre descriptor du même fichier ouvert. Le programme n'a besoin d'aucune
  permission sur le répertoire des données, et le serveur décide, après le token, quelle base il peut lire (G16). Le
  serveur ouvre chaque fichier de run à neuf pour chaque lecteur (pour qu'aucun autre processus ne déplace son offset,
  sa position de lecture dans le fichier) et ferme sa propre copie une fois envoyée ; la page de visibilité est un
  seul descriptor en lecture seule que le serveur garde ouvert et passe à chaque lecteur (elle est mappée,
  c'est-à-dire placée dans la mémoire du processus, jamais lue à un offset). Un fichier de run ne change jamais une
  fois nommé, et un descriptor garde un fichier lisible après qu'un merge a supprimé son nom, si bien qu'un lecteur
  qui tient un état plus ancien lit toujours les bons octets. Le module `Unix` d'OCaml n'a pas de `sendmsg` : les 130
  lignes de `server/fdpass_stubs.c` le font, derrière un seul module OCaml (`Fdpass`), testé avec des messages
  aléatoires et des descriptors lus en morceaux aléatoires.
- **Règles** ([règles](rules.md)) : les faits dérivés (ceux que donne une règle) arrivent au lecteur tels qu'ils sont
  sur le disque, avec leur sorte (le flag du run, les kinds de la frame), et le lecteur les applique comme le fait la
  recovery ; il n'évalue jamais une règle, si bien que son état sous un numéro est celui du serveur, faits dérivés
  compris.
- **Les frames voyagent pendant le fsync.** Le lecteur décode et applique une frame (ici celle du journal : les
  groupes qu'un même fsync rend durables) pendant que le disque du serveur la force (environ 3 ms ici), et garde de
  côté l'état qu'elle donne, sous le numéro avec lequel elle a été envoyée. Il ne montre jamais cet état avant que le
  numéro ne le dise.

### Ce que voit une lecture locale : un seul numéro en shared memory

Les lectures **linearizable** (Herlihy et Wing 1990) sont des lectures qui semblent chacune se produire à un instant
unique entre leur appel et leur retour. Pour une base dont les écritures forment un seul ordre de groupes (G4), cela
revient exactement à trois conditions sur chaque lecture, que `spec/LocalReads.tla` énonce et vérifie :

- **Fresh** (à jour) : une lecture contient chaque groupe dont l'auteur (le programme qui l'a écrit) a reçu sa réponse
  avant que la lecture ne commence (pas de lecture périmée) ;
- **Ordered** (ordonnée) : une lecture contient chaque groupe qu'une autre lecture a rendu avant que celle-ci ne
  commence (pas de **new-old inversion** : deux lecteurs dont le plus tardif voit un état plus ancien ; le
  registre *atomic* de Lamport l'interdit, son registre *regular* le permet, On Interprocess Communication, 1986) ;
- **Durable** (durable) : une lecture rend l'état exact après un groupe durable (G5), jamais un état qu'un crash peut
  reprendre.

La règle qui donne les trois est un seul numéro, le **numéro de visibilité**, dans une page de shared memory (une
mémoire que plusieurs processus voient à la fois) : les 8 premiers octets de `/dev/shm/cepheus-ID.visible`, un fichier
de 4 KiB en mémoire (tmpfs, un système de fichiers qui vit en mémoire) que le serveur mappe en lecture-écriture et que
chaque lecteur mappe en lecture seule (`mmap` avec `MAP_SHARED` : une seule page physique, ce que le serveur y écrit
est vu aussitôt par chaque processus ; le lecteur ne peut pas l'écrire). En mémoire plutôt que sur le disque : le
numéro n'a besoin d'aucun fsync (après un reboot il ne reste aucun lecteur), il survit à la mort d'un serveur (la
règle plus bas en a besoin), et une page de tmpfs n'est jamais réécrite sur un disque, si bien que l'écriture du
serveur dans cette page n'en attend jamais un.

Un lecteur mappe la page par un petit stub C (une fonction écrite en C qu'OCaml appelle), avec `PROT_READ` et
`MAP_SHARED`, plutôt qu'avec `Unix.map_file`, qui mappe en lecture-écriture (un mapping partagé demande alors un
descriptor ouvert en écriture, qui laisserait un lecteur déplacer le numéro) ; et d'un mapping privé mmap(2) dit :
« It is unspecified whether changes made to the file after the mmap() call are visible in the mapped region » (on ne
sait pas si les changements faits au fichier après l'appel à mmap() sont visibles dans la région mappée). La règle,
pas à pas :

- Chaque frame est envoyée marquée du numéro sous lequel elle sera visible : le numéro courant plus 1.
- Une fois que le fsync de la frame est revenu et qu'elle est publiée, le serveur écrit le nouveau numéro, puis répond
  aux auteurs de la frame, puis laisse les lectures distantes (celles qui passent par le serveur) la voir.
- Une lecture charge le numéro et sert l'état que le lecteur tient sous ce numéro ; s'il ne le tient pas encore (la
  frame est encore en route, ou en train d'être appliquée), elle l'attend, et n'en sert jamais un plus ancien.
- Un serveur qui démarre ajoute 2 au numéro avant toute chose : un lecteur du serveur mort peut tenir un état sous le
  numéro qu'aurait pris la dernière frame du serveur mort, une frame que la mort a pu perdre, et la frame suivante du
  nouveau serveur prend un autre numéro.

Ainsi un groupe devient visible pour chaque lecteur, local ou distant, en un seul instant : l'écriture du numéro. Une
lecture qui commence plus tard le charge ; une lecture qui a chargé un numéro plus ancien a commencé avant. L'état
sous un numéro est le même pour chaque lecteur (les mêmes groupes dans le même ordre), et il est durable avant que le
numéro soit écrit (G5, G13).

**G15 Les lectures locales sont linearizable.** *Promesse.* Chaque lecture, dans un lecteur local ou au serveur,
contient chaque groupe répondu à n'importe quel programme avant qu'elle ne commence, et chaque groupe qu'une lecture a
rendu avant qu'elle ne commence, et elle est l'état exact après un groupe durable ; avec l'ordre des groupes (G4),
groupes et lectures ensemble sont strictly serializable (équivalents à une exécution une par une, dans un ordre qui
respecte le temps réel). *Sous* F1 (la mort du serveur ou d'un lecteur : l'état d'un lecteur survit à la mort du
serveur, et n'est servi que sous son propre numéro), des lecteurs lents, en pause ou arrêtés (un lecteur ne retient
que ses propres lectures), des streams rompus. *Conditions* : une seule machine : le serveur et ses lecteurs partagent
la page de visibilité, qui n'est jamais supprimée ni remplacée tant qu'ils tournent (un lecteur lit le fichier qu'on
lui a passé : un nouveau fichier le laisserait lire un numéro que personne ne fait avancer) ; un lecteur qui prend
plus de 64 MiB de frames de retard est coupé, et suit à nouveau. *Non couvert* : une vue qu'un programme garde exprès
lit l'état de cette vue, comme partout (une vue ne change jamais, G5). Après une coupure de courant, chaque lecteur
meurt avec la machine.

*Esquisse de preuve.* Soit $w(n)$ l'instant où le serveur écrit le numéro $n$, et $S(n)$ l'état qu'il couvre. (1)
Durable : le serveur n'écrit $n$ qu'après que le fsync de la frame de $S(n)$ est revenu ; un lecteur ne sert $S(n)$
que quand il charge $n$ ; dans un même processus serveur, les numéros suivent les frames une à une, et un nouveau
processus démarre au dernier numéro + 2, si bien qu'un numéro qu'un lecteur tient d'un processus antérieur, au plus le
dernier numéro + 1, n'est jamais écrit à nouveau. (2) Fresh : l'auteur d'un groupe $g$ de $S(n)$ reçoit sa réponse
après $w(n)$ ; une lecture qui commence après la réponse charge un numéro $m \ge n$, et $S(m)$ contient $S(n)$. (3)
Ordered : une lecture qui a rendu $S(n)$ a chargé $n$ après $w(n)$ ; une lecture qui commence après elle charge
$m \ge n$. Les lectures distantes prennent la vue du serveur pour le numéro courant, qu'il fixe après $w(n)$ : le même
argument.

*Tests.* `spec/LocalReads.tla`, model-checked par TLC (le model checker de TLA+, qui visite chaque état atteignable ;
`tools/tlc.sh`) : la règle construite tient Fresh, Ordered et Durable avec deux lecteurs, des lectures distantes et
trois écritures (3 436 820 états distincts), et avec un lecteur, des lectures distantes, trois écritures et une mort
du serveur dont la frame en cours est gardée ou perdue (210 716) ; chaque partie retirée en casse une, et TLC affiche
la trace la plus courte : sans le 2 au démarrage, un groupe que le redémarrage a rendu durable reçoit sa réponse
pendant qu'un lecteur sert l'état d'avant sous le numéro inchangé (Fresh, 8 états) ; le numéro écrit avant le fsync
montre un groupe qu'une mort reprend ensuite (Durable, 6 états) ; les lectures distantes déplacées au fsync, avant le
numéro, donnent une new-old inversion (Ordered, 8 états). `server_sim` (la simulation : des lecteurs locaux qui
suivent le vrai code du fan-out, l'envoi des frames à chaque lecteur, et du follower, en pause, lents, tués et
redémarrés, leurs streams coupés quand le serveur meurt ; chaque lecture, locale ou distante, vérifiée pour les trois
conditions contre l'état du modèle à son groupe) ; `server_crash` (un vrai serveur tué 20 fois pendant que deux
lecteurs lisent dans leur propre mémoire : chaque lecture contient chaque écriture répondue et chaque état rendu avant
qu'elle ne commence) ; `server_unit` (descriptors passés : 400 messages aléatoires ; la page partagée).

### Les règles qu'avait d'abord la conception, et pourquoi elles ont été laissées

La conception du 2026-11-08 proposait un **lease** (une permission qui expire d'elle-même ; Gray et Cheriton,
SOSP 1989) : le serveur envoie `Durable {n, until T}` après le fsync, `T` lu sur la monotonic clock de la machine
(l'horloge qui ne recule jamais), un lecteur sert son état durable le plus récent tant que son horloge lit moins que
`T`, et le serveur répond aux auteurs du groupe n une fois que chaque lecteur dont le `T` est encore à venir a envoyé
son ack de n (son accusé de réception). TLC trouve que cette règle garde Fresh et Durable (289 765 états distincts
avec un lecteur, deux écritures et quatre ticks d'horloge d'un lease de deux) mais casse Ordered, dans une trace de 7
états : le groupe $n$ est publié à son fsync et une lecture distante le rend ; un lecteur local dont le lease court
n'a pas encore appliqué `Durable n`, et une lecture qui commence après la lecture distante rend $n - 1$. Deux lecteurs
locaux donnent la même inversion. De telles lectures forment un registre *regular*, pas un registre *atomic* : la
linearizability demande un instant unique où un groupe devient visible partout, et deux processus qui l'apprennent
chacun par un message ne peuvent pas basculer en un seul instant sans un autre échange pendant lequel les lectures
attendent : dans les Paxos quorum leases, le détenteur d'un lease ne lit localement qu'après avoir vérifié « whether
an update to any of the leased objects is ongoing (i.e., in the process of being committed), and if not » (si une mise
à jour de l'un des objets couverts par le lease est en cours, c'est-à-dire en train d'être validée, et sinon) (Moraru,
Andersen, Kaminsky, SoCC 2014). Sur une seule machine, la shared memory donne cet instant gratuitement. Le premier
brouillon de la conception (un lecteur qui renouvelle son propre lease quand il envoie son ack) casse aussi Fresh (une
trace de 12 états : le lecteur est lent ; son lease expire, si bien que le serveur répond aux auteurs des groupes 1 et
2 sans son ack ; le lecteur prend alors le vieux `Durable 1`, renouvelle son propre lease à partir de ce moment, et
sert le groupe 1 à une lecture qui commence après que le groupe 2 a reçu sa réponse). Les deux sont gardées dans le
modèle, chacune avec sa configuration, pour montrer qu'elles cassent.

Ce que la règle du numéro change par rapport au lease : aucune écriture n'attend aucun lecteur (le lease faisait
attendre à chaque écriture un round trip vers le lecteur le plus lent, et jusqu'à la durée du lease pour un lecteur
arrêté) ; aucune horloge n'est lue lors d'une lecture ; aucun message ne revient du lecteur ; un serveur qui démarre
n'attend rien (le lease le faisait attendre la durée d'un lease). Un lecteur sur une autre machine n'a pas de
page partagée : ses lectures locales demanderaient des leases entre serveurs (quorum leases), que Cepheus n'a pas
encore ; dans un cluster Raft, le leader sert les lectures, sous un lease à lui ([les
lectures](#les-lectures-et-ce-que-voit-un-programme)).

## Une replica

Une **replica** est un second serveur, sur une autre machine, qui garde une copie de chaque base d'un **primary** (le
serveur qui prend les écritures), groupe par groupe, dans son propre journal, forcé par ses propres fsyncs. Elle donne
une seconde copie qui survit à la perte de la machine du primary, un endroit d'où prendre les sauvegardes sans toucher
au primary, et, à la main, un nouveau primary quand l'ancien a disparu (`cepheus promote`). Elle est **asynchrone** :
le primary confirme une écriture dès que son propre fsync revient et n'attend jamais une replica, si bien qu'une
replica a du retard, son lag, et qu'une écriture confirmée pendant ce lag
n'est que sur le primary. Un cluster Raft ([plus bas](#un-cluster-de-trois-raft)) attend une majorité avant de
confirmer.

### En mettre une en place

Les deux serveurs partagent un même `cluster.toml` sauf pour `me`, avec un `[[peer]]` chacun et `[tls]` : les serveurs
ne se joignent que par TCP avec TLS mutuel (chacun montre un certificat de la CA du cluster, l'autorité de
certification qui signe les certificats de ses serveurs), si bien que deux peers sans `[tls]` sont refusés au
démarrage.

```toml norun
[cluster]
name = "shop"
id = "cph-c-6f1e9a2b7d40c381"
me = "srv2"                        # "srv1" on the primary's machine

[[peer]]
name = "srv1"
address = "10.0.1.11:7401"         # the peer port: servers only, mutual TLS
[[peer]]
name = "srv2"
address = "10.0.2.11:7401"

[tls]
ca = "/etc/cepheus/ca.pem"
cert = "/etc/cepheus/srv2.pem"     # srv2's own: cepheus cluster cert srv2 --host 10.0.2.11
key = "/etc/cepheus/srv2.key"
```

```sh
# on srv1's machine (the CA's key stays there, or offline)
cepheus cluster cert srv2 --dir /etc/cepheus --host 10.0.2.11     # copy ca.pem, srv2.pem and srv2.key to srv2
# on srv2's machine, the server stopped, its data directory empty
cepheus replicate srv1 --config /etc/cepheus/cluster.toml
systemctl start cepheus
```

`cepheus replicate PEER` écrit `DATA/cepheus.role` (mode 0600, `replica_of = "srv1"`) ; il refuse un serveur qui
tourne, un peer que le fichier ne déclare pas, et le serveur lui-même. À son démarrage, la replica crée chaque base
qu'elle n'a pas encore, avec l'id qu'elle a chez son primary (elle le lui demande ; le démarrage échoue, et dit
pourquoi, quand le primary ne répond pas à ce moment-là), et se connecte au port peer du primary, une fois par base.
Un serveur dont le cluster n'a qu'un peer n'ouvre aucun port peer : un ancien `cluster.toml` ne change rien. Avec
plusieurs peers, chaque serveur écoute sur l'adresse de son propre `[[peer]]`.

### Ce qui voyage, et pourquoi c'est sûr

Le **sender** du primary (l'envoyeur), un thread par replica et par base, lit le journal de la base tel que ses
fichiers le tiennent, frame après frame, octet pour octet avec le CRC de chaque frame, à partir du groupe qui suit le
plus récent de la replica, et seulement jusqu'au groupe **durable** le plus récent du primary. Il n'envoie jamais une
frame dont le fsync n'est pas revenu : si ce fsync échouait, le primary s'arrêterait, et son démarrage suivant
pourrait ne pas garder la frame ([G10](guarantees.md#g10-arrêt-sur-une-erreur-du-disque),
[G13](guarantees.md#g13-on-ne-se-fie-jamais-à-un-fsync-qui-a-échoué)), laissant à la replica un groupe que le primary n'a pas.
Donc **le journal d'une replica est toujours un préfixe des groupes durables de son primary**. Le sender est réveillé
après chaque frame durable, par la condition que signale déjà le flux des lecteurs locaux : le writer et le syncer ne
font rien de plus pour lui.

La replica vérifie le CRC-32C de chaque frame, la décode (chaque nombre borné par les octets qui restent), rejoue ses
groupes (replay) comme le fait la recovery (un grand groupe fusionné d'un coup dans un run, comme sur le primary), et
les ajoute à son propre journal par son propre writer et son propre syncer : les frames qui arrivent pendant qu'une
autre est forcée partagent le fsync suivant, et toutes les bases de la replica partagent son commit buffer. Puis elle
dit au primary jusqu'à quel groupe elle les tient durablement (`Applied`). Une replica très en retard, ou arrêtée
pendant un jour, lit à partir de là où elle en est : le rattrapage et le flux en direct sont un seul chemin. Le primary
garde en mémoire une frame par replica, quel que soit le retard de la replica ; la replica garde au plus 64 MiB de
frames données à son writer et pas encore durables (toujours une frame au moins, jusqu'aux 256 MiB que permet le
journal).

Le protocole des peers ne passe que par le port peer, dans les frames du [protocole](#le-framing), kinds 20 à 26, et 30
à 33 pour les fichiers du vault ([plus bas](#les-fichiers-du-vault-sur-une-replica)) :

| message | de | contient |
|---|---|---|
| `PeerHello` | les deux | la version (1), l'id du cluster, le nom du serveur ; un autre id de cluster est refusé |
| `Replicate` | replica | la base, son groupe suivant, ses epochs (l'historique de ses promotions, [plus bas](#la-promotion-à-la-main)) ; la réponse : l'id de la base, le groupe le plus récent du primary, ses epochs, ou une erreur (`diverged`, `newer`, `unknown_database`, `not_primary`) |
| `Epochs` | un primary qui démarre | rien ; la réponse : le groupe le plus récent et les epochs de chaque base |
| `Frame` | primary | le premier groupe, le nombre, le CRC, la longueur, puis les octets, en morceaux de 1 MiB |
| `Beat` | primary | son groupe durable le plus récent, chaque seconde sans frame |
| `Stopped` | primary | son arrêt propre : chaque groupe jusqu'à celui-ci a été envoyé ([plus bas](#la-promotion-à-la-main)) |
| `Applied` | replica | elle tient durablement chaque groupe jusqu'à celui-ci |
| `Files` (30) | replica | la base : la connexion porte ensuite `Records` et `Key` (version 4) |
| `Records` (31) | replica | des noms (au plus 4 096) ; la réponse : les records, scellés, tels que le vault les tient, en frames d'environ 1 MiB, ou `missing`, `damaged` |
| `Key` (32) | replica | un domaine ; la réponse : sa clé, scellée par la clé maître, ou rien |
| `Erased` (33) | primary | les domaines que son vault a effacés : tous au début du flux, puis chaque nouveau en moins d'une seconde |

Le certificat que montre un peer doit être signé par la CA du cluster et nommer un `[[peer]]` autre que le serveur
lui-même ; un serveur qui se connecte vérifie le certificat de l'autre pour son adresse et son nom. Chaque côté donne à
l'autre 5 s pour son handshake et son Hello, puis 30 s de silence avant de fermer le flux ; la replica se reconnecte
après 0,1 s, puis après un délai deux fois plus long à chaque fois, jusqu'à 5 s.

### Les fichiers du vault sur une replica

Un groupe peut ajouter un fichier : un fait `KIND/Content` dont la valeur est la racine de l'arbre du fichier dans le
[vault](vault.md). Avant d'appliquer une frame, la replica cherche ces racines dans les groupes de la frame (les
propriétés nommées `.../Content` de type texte, d'après le schéma et les déclarations de la frame elle-même), et pour
chaque racine que son vault ne tient pas en entier, elle tire ce qui lui manque du primary, sur une connexion à part
(`Files`) : l'arbre est parcouru depuis la racine, les noms qui manquent sont demandés par lots (`Records`), chaque
record est vérifié comme le vault vérifie les siens (son CRC, puis ouvert sous la clé de son domaine et son nom recalculé
à partir de ses octets : un record changé en route, ou un autre envoyé sous ce nom, est refusé), la clé de son domaine
est demandée une fois (`Key`), et chaque record est forcé avant que la frame soit appliquée. Ainsi **une replica ne tient
jamais un fait qui nomme un fichier qui lui manque** (G22 tient sur la replica), ses sauvegardes tiennent les octets des
fichiers, et une replica promue les sert. C'est la façon dont les volume servers de SeaweedFS copient un needle par son
id (la conception seulement), avec des noms qui sont le hash du contenu lui-même.

Le vault de la replica s'ouvre avec la clé maître du primary : copiez le `vault.key` du primary à côté du
`cluster.toml` de la replica (mode 0600), comme on copie les certificats. Une replica n'en fabrique jamais. Sans elle,
ou avec une autre, la replica attend avant le premier groupe qui ajoute un fichier, réessaie toutes les 2 s, le dit dans
le log une fois par minute et dans `cepheus status` (`replica.files`), et prend les fichiers une fois la clé là. Un
fichier que le primary ne peut pas donner (un record manquant ou abîmé dans son vault) est sauté, compté
(`replica.files_skipped`, à côté de `replica.files_copied`, les records tirés) et écrit dans le log : ses faits sont
appliqués, comme sur le primary, qui sert `damaged` pour lui aussi. L'effacement d'un propriétaire atteint la replica par
le flux (`Erased`) : la clé de son domaine y est détruite aussi. Un `Erase` d'une chose ([effacement et
rétention](#effacement-et-rétention)) la détruit quand la replica applique le groupe, et un fichier dont un `Erase` de
la même frame efface le propriétaire (ou le fichier lui-même) n'est pas tiré du tout ; un fichier dont le primary a déjà
effacé le propriétaire (sa clé y est un effacement) non plus : ses records ne sont jamais copiés. Un primary du protocole des peers 3 (une version plus
ancienne, pendant une mise à jour) n'envoie pas de fichiers : la replica le dit une fois dans son log.

### Ce que sert une replica

Les lectures (`Open`, `Get`, `Find`, `Watch`) : l'état après un de ses groupes, chaque groupe d'avant compris, jamais
un groupe que son primary n'a pas rendu durable. Une lecture sur une replica n'est pas linearizable (elle ne voit pas
forcément chaque écriture confirmée avant son début) : elle peut manquer une écriture que le primary a confirmée un
instant plus tôt (G15 tient sur la machine du primary). `Write`, `Put` et `Erase` reçoivent `Err read_only`, dont le
message nomme le primary et son adresse, et dont le corps porte, après le message, l'adresse du primary pour les
programmes, comme celui de `not_leader`. `Follow` (les lectures locales) reçoit `denied` : le client Cesia
lit alors par le socket. `Load` donne les octets d'un fichier : la replica les tient avant le groupe qui nomme le
fichier ([plus haut](#les-fichiers-du-vault-sur-une-replica)).

`cepheus status` dit `role: replica of srv1` et, pour chaque base, `replica_of`, `replica.connected`,
`replica.primary_group` (le groupe le plus récent du primary, d'après ses beats, les messages qu'il envoie chaque
seconde), `replica.handover`, `replica.epoch`, `replica.files_copied` et `replica.files_skipped` (les records du vault
tirés, les fichiers que le primary n'a pas pu donner ou avait effacés), et, tant que suivre échoue, `replica.error`, tant
que les fichiers attendent `vault.key`, `replica.files`. Sur le primary,
`role: primary`, l'`epoch` de chaque base et, pour chaque replica qui le suit : `replica.srv2.group` (ce qu'elle tient
durablement), `replica.srv2.lag_us_p50`, `_p99`, `_max` et `lag_samples` : des microsecondes, de l'instant où le
sender a vu un groupe durable jusqu'à l'`Applied` de la replica pour ce groupe.

### La promotion, à la main

```sh
cepheus stop --config /etc/cepheus/cluster.toml                            # on srv1: its clean stop hands over
CEPHEUS_TOKEN=cph_... cepheus promote --config /etc/cepheus/cluster.toml   # on srv2, an admin token
```

- **Le handover** (la passation). L'arrêt propre d'un primary (`SIGTERM`, `cepheus stop`) répond à ses écritures en
  cours, ferme ses bases, envoie à chaque replica ses dernières frames et `Stopped {group}`, et attend (au plus 10 s)
  qu'elle dise qu'elle les tient ; la replica écrit alors `DIR/handover` (0600). Après un handover, **aucun groupe que
  le primary a confirmé ne manque sur la replica.**
- `cepheus promote` est refusé tant que le primary envoie encore à la replica (il est vivant : l'arrêter d'abord), et,
  sans `--force`, à moins que chaque base n'ait reçu son handover. Avec `--force` (le primary a disparu : sa machine a
  brûlé, il ne démarre pas), les groupes qu'il a confirmés après le plus récent de la replica sont perdus ; le lag dit
  combien de millisecondes d'écritures cela représente.
- Puis les followers (les threads de la replica qui suivent le primary) s'arrêtent, chaque frame donnée au writer est
  durable, chaque base ouvre une nouvelle **epoch** (une époque : une période de l'histoire de la base sous un même
  primary) à partir du groupe qui suit son plus récent, `DATA/cepheus.role` dit `promoted_from` (le point de commit de
  la promotion : un crash après lui est réparé au démarrage suivant), la page de visibilité de chaque base est ouverte
  (les lecteurs locaux sont admis), et les écritures sont prises. La table des sessions a suivi les groupes (G14) : un
  programme qui renvoie, avec sa session et son serial, une écriture que l'ancien primary a confirmée reçoit son
  premier reçu du nouveau primary.
- Les programmes qui nomment les deux serveurs (`cepheus://srv1:7400,srv2:7400/shop`) joignent le nouveau primary
  d'eux-mêmes, leurs écritures attendant pendant ce temps ([failover](#le-failover--ce-que-voit-un-programme)) ; un
  programme qui nomme un seul serveur le joint à sa propre adresse.

**Pourquoi une promotion n'est pas automatique.** Deux serveurs ne peuvent pas élire l'un d'eux sans risque. Une
replica qui n'entend plus son primary ne peut pas distinguer un primary mort d'un lien coupé : se promouvoir elle-même
après un délai ferait deux primaries chaque fois que le lien casse et que le primary vit (un split brain : chacun
confirme des écritures qui manquent à l'autre), et elle perdrait à chaque fois les écritures du lag. Un choix
automatique sûr demande une majorité qui voit la décision, ce qu'est Raft (l'article de Raft, section 5 ; la thèse,
chapitre 3) : pour un failover sans opérateur, faites tourner trois serveurs ([un cluster de
trois](#un-cluster-de-trois-raft)). Avec une paire, l'opérateur décide, après avoir isolé l'ancien primary (plus bas),
et les clients suivent.

**Les epochs.** Chaque base garde l'historique de ses promotions dans `DIR/epochs` (0600) : une liste de (epoch, son
premier groupe) ; sans le fichier, l'epoch 1 à partir du groupe 1 (toute base faite avant les replicas). L'idée est la
timeline history de PostgreSQL. Quand une copie demande à suivre un primary, elle envoie son historique et son groupe
le plus récent : son historique doit être un préfixe de celui du primary, et son groupe le plus récent doit tomber dans
sa dernière epoch sur le primary. Sinon, elle tient des groupes que le primary n'a jamais eus (écrits par un ancien
primary après la promotion, ou jamais envoyés à la replica qui a été promue) : elle est refusée (`diverged`), jamais
fusionnée. Une copie dont l'historique est plus récent que celui du primary est refusée aussi (`newer`). L'ancien
primary devient une replica du nouveau avec `cepheus replicate srv2` et rattrape à partir de là où il s'est arrêté ;
une fois qu'il a divergé, il faut le recopier depuis rien (un répertoire de données vide).

**Deux primaries à la fois** (un split brain : deux serveurs qui prennent les écritures d'une même base). Ce que cette
version empêche : une promotion pendant que le primary parle à sa replica ; un ancien primary qui redémarre (systemd, un
reboot) alors qu'il joint un serveur d'une epoch plus récente : à son démarrage, à côté de ses ouvertures, un primary de
plusieurs peers demande aux autres leurs epochs (au plus 1 s) et refuse de démarrer si l'un en tient une plus récente ;
et la fusion d'un historique qui a divergé. Ce qu'elle ne peut pas empêcher : après une promotion forcée, un ancien
primary coupé du nouveau mais encore joint par des programmes confirme des écritures qui n'existent que chez lui (elles
sont refusées comme divergentes quand on en fait une replica). Isolez-le avant `--force` : arrêtez-le, coupez-le du
réseau, ou éteignez-le. Dans un cluster Raft ([plus bas](#un-cluster-de-trois-raft)), cela ne peut pas arriver : un
leader ne confirme rien sans une majorité.

### Les sauvegardes depuis la replica

Le répertoire de données d'une replica tient les fichiers des bases de son primary (leur id, leurs runs, leurs
segments), si bien que [`cepheus backup`](production.md#les-sauvegardes) avec le `cluster.toml` de la replica les copie
pendant que la replica tourne, et le primary ne fait aucun travail pour cela : avec un primary et une replica,
sauvegardez la replica. Son vault tient chaque fichier que nomment ses groupes ([plus
haut](#les-fichiers-du-vault-sur-une-replica)), si bien que la sauvegarde tient les octets des fichiers avec les faits
qui les citent ; sauvegardez à part le `vault.key` de la replica (celui du primary), comme pour tout serveur. La copie
tient les groupes que tenait la replica (quelques-uns derrière le primary au plus, son
retard dans `cepheus status`), et `epochs` aussi : une copie sans lui recommencerait à l'epoch 1, et un historique
promu la refuserait comme replica. Le script de sauvegarde des versions d'avant les copie de la même façon.

### Comment c'est testé

- `replica_sim` (une simulation déterministe : une seed, la graine du hasard, décide de tout, et `--seed N` la
  rejoue) : un primary et sa replica sur deux disques simulés ; des écritures en sessions, de grands groupes, des
  merges des deux côtés ; le sender qui lit le journal du primary une frame à la fois dans un lien d'un nombre borné
  d'octets ; le lien coupé n'importe où (la replica se reconnecte à partir de son groupe durable le plus récent) ou
  laissé coupé pendant que le primary écrit à travers plusieurs segments ; des frames abîmées en route (un bit inversé,
  coupées court : le CRC les refuse) ou bien formées et fausses (d'autres octets ou d'autres groupes sous un bon CRC :
  le décodage les refuse, et rien ne change) ; des coupures de courant et des morts du processus des deux machines à
  l'intérieur de n'importe quel appel au disque ; des fsyncs qui échouent sur le primary. À chaque recovery de la
  replica et à la fin, son journal est un préfixe des groupes durables du primary, groupe par groupe. Puis une
  promotion : après un handover aucun groupe confirmé ne manque, et chaque écriture confirmée d'une session reçoit son
  premier reçu de la table de la replica promue ; après une coupure de courant et `--force`, la replica est toujours un
  préfixe. La replica promue écrit dans l'epoch 2, l'ancien primary continue parfois d'écrire (un split brain), puis
  demande à suivre : les epochs ne l'acceptent que si son journal est vraiment un préfixe de celui du nouveau primary,
  toujours quand il ne tient rien après la promotion, et alors les deux journaux finissent identiques.
- `server_replica` : deux vrais serveurs en TLS mutuel sur loopback : une copie depuis rien pendant qu'un programme
  écrit ; la replica tuée (kill -9) qui rattrape ; des refus au port peer (un certificat d'une autre CA, un certificat
  de la CA pour un nom qu'aucun peer n'a, le nom du serveur lui-même, un autre id de cluster, une base inconnue) ; des
  écritures refusées sur une replica ; des promotions refusées pendant que le primary envoie et sans handover ; le
  handover de l'arrêt propre et `cepheus promote` (chaque groupe confirmé est là, une écriture renvoyée reçoit son
  premier reçu, des écritures prises dans l'epoch 2) ; un ancien primary informé au démarrage de l'epoch plus récente ;
  l'ancien primary qui suit le nouveau ; les mêmes groupes dans les deux journaux ; les modes des fichiers (0600, le
  répertoire de données 0700) ; un changement des règles sur le primary et un chargement sur le chemin des grands
  groupes avec les conséquences de la règle, tous deux lus sur la replica ; des fichiers mis sur le primary, tirés par
  la replica avant les groupes qui les nomment (sans `vault.key` elle attend et le dit, puis les prend), lus là,
  l'effacement d'un propriétaire qui l'atteint, le vault de sa sauvegarde qui donne les octets, la replica promue qui
  les sert.
- `vault_unit` : `Vault.copy_file` depuis rien, de nouveau (rien de demandé), la racine seule puis le reste ; un record
  changé en route, ou un autre envoyé sous un nom, refusé et rien de gardé ; un domaine effacé refusé.
- `test/cesia.sh` (failover) : un programme Cesia à qui l'on donne les adresses des deux serveurs écrit et met des
  fichiers ; le primary est tué (kill -9) une fois que la replica tient chaque groupe, la replica promue avec `--force`
  pendant que le programme continue d'écrire : chaque écriture répondue Ok est là une fois, chaque fichier se relit en
  entier depuis le nouveau primary.

### Sécurité

- **Qui peut se connecter.** Le port peer ne parle que le TLS mutuel : un certificat de la CA du cluster qui nomme un
  autre `[[peer]]` (jamais le serveur lui-même), puis l'id du cluster. Le token d'un programme n'y ouvre rien, et le
  certificat d'un serveur n'ouvre rien sur le port des clients.
- **Ce qu'envoie un peer est vérifié avant d'être utilisé.** La longueur de chaque frame est vérifiée avant que rien ne
  soit alloué pour elle (16 MiB par message, 256 MiB par frame de journal), son CRC-32C avant qu'elle ne soit décodée,
  son décodage est borné par ses octets, et ses groupes doivent suivre le plus récent de la replica sans trou. Une
  frame qui échoue à l'une de ces vérifications est refusée, l'état de la replica inchangé, et le flux recommence. Un
  primary vérifie l'historique d'une replica avant de lui envoyer quoi que ce soit.
- **Le déni de service.** Au plus 256 connexions de peers à la fois ; 5 s depuis l'accept pour un handshake et son
  Hello, un octet à la fois ou non (l'horloge regardée après chaque lecture, dans le handshake et dans un record TLS),
  30 s de silence sur un flux ; la replica tient au plus 64 MiB de frames en vol, le primary une frame par replica.
- **Les fichiers.** `cepheus.role`, `epochs` et `handover` sont écrits à côté (un nouveau nom ouvert avec `O_EXCL`, si
  bien qu'un lien posé là n'est jamais suivi), forcés, renommés, puis le répertoire est forcé, mode 0600 ; le
  répertoire de données 0700.
- **Ce que cela n'arrête pas.** Un peer dont la clé est volée peut agir comme une replica (lire chaque base) ou, comme
  primary, envoyer des groupes à une replica : gardez les clés des peers comme celle de la CA, lisibles par le seul
  utilisateur du serveur.

## Un cluster de trois (Raft)

Avec trois `[[peer]]` ou plus, les serveurs forment un **cluster Raft** (Raft : un algorithme de consensus, par lequel
des serveurs s'accordent sur une même suite d'écritures ; Ongaro et Ousterhout, *In Search of an Understandable
Consensus Algorithm*, USENIX ATC 2014 ; la thèse d'Ongaro, Stanford 2014). Un serveur, le **leader**, prend chaque
écriture ; il ne confirme une écriture qu'une fois qu'une **majorité** des serveurs (2 sur 3, 3 sur 5) la tient forcée
sur leurs disques ; quand le leader est perdu (sa machine, son réseau, son processus), les autres en élisent un nouveau
d'eux-mêmes, et aucune écriture que l'ancien leader a confirmée n'est perdue. Un cluster de 3 survit à la perte d'un
serveur, un cluster de 5 à celle de 2.

![Deux diagrammes de séquence d'une écriture. À gauche, un primary et sa replica : le primary force l'écriture, répond Ok, et seulement ensuite envoie la frame, que la replica force plus tard ; entre les deux, l'écriture est sur le primary seul. À droite, Raft à 3 serveurs : le leader force l'entrée dans son log pendant qu'il l'envoie aux deux followers ; dès que le fsync d'un follower est acquitté, 2 sur 3 la tiennent, elle est committed, et le programme reçoit Ok ; le troisième follower peut venir plus tard.](images/replica-raft.svg)

### En mettre un en place

Le même `cluster.toml` sur chaque machine sauf pour `me`, trois `[[peer]]` et `[tls]` ; chaque `[[peer]]` peut dire où
les programmes le joignent (`clients` ; par défaut son propre hôte, au port de la section `[clients]` de ce fichier) :

```toml norun
[cluster]
name = "shop"
id = "cph-c-6f1e9a2b7d40c381"
me = "srv1"                        # "srv2", "srv3" on the other machines

[[peer]]
name = "srv1"
address = "10.0.1.11:7401"         # the peer port: servers only, mutual TLS
clients = "10.0.1.11:7400"         # where programs reach srv1 (a follower sends them there)
[[peer]]
name = "srv2"
address = "10.0.2.11:7401"
[[peer]]
name = "srv3"
address = "10.0.3.11:7401"

[clients]
listen = "0.0.0.0:7400"

[tls]
ca = "/etc/cepheus/ca.pem"
cert = "/etc/cepheus/srv1.pem"
key = "/etc/cepheus/srv1.key"
```

Les trois démarrent sur des **répertoires de données vides** : chaque base reçoit le même id sur chaque serveur
(calculé à partir de l'id du cluster et du nom de la base) et le même premier groupe, et chaque groupe suivant arrive
par le log du cluster (plus bas). Un répertoire de données écrit par un serveur seul est refusé (`was not made by this
Raft cluster`) : un serveur seul qui tourne devient un cluster par `cepheus cluster init`, et les autres le
rejoignent un à la fois ([plus bas](#des-membres-changés-pendant-quil-tourne)). Les fichiers
([plus bas](#les-fichiers-du-vault-dans-un-cluster)) demandent un seul `vault.key` partagé par tous les serveurs : le
premier fichier mis sur le leader le crée à côté du `cluster.toml` du leader s'il manque, comme sur un serveur seul ;
copiez-le (mode 0600) à côté du `cluster.toml` des autres serveurs, comme on copie les certificats. Un serveur dont le
répertoire de données a été perdu redémarre vide et prend une copie des bases au leader
([plus bas](#un-serveur-en-retard-sur-le-début-du-log--une-copie-des-bases)). Avec 1 `[[peer]]`, un serveur est
seul, avec 2 c'est un primary et sa replica ([plus haut](#une-replica)), avec 3 ou plus un cluster Raft : une seule
façon de basculer (fail over : passer à un autre serveur quand l'un tombe) pour un cluster de chaque taille. Un
serveur dont le `DATA/raft/members` existe est membre d'un cluster Raft, quels que soient ses `[[peer]]` : une fois
les membres changés pendant que le cluster tourne, c'est ce fichier qui les nomme
([plus bas](#des-membres-changés-pendant-quil-tourne)). Dans un cluster Raft, `cepheus replicate` et `cepheus promote` sont refusés, et `DATA/cepheus.role` ne doit pas exister. Un
nombre pair de serveurs fonctionne, mais ajoute une machine qui peut tomber en panne sans ajouter une panne à laquelle
le cluster survit (une majorité de 4, c'est 3).

### Des membres changés pendant qu'il tourne

Les membres d'un cluster changent pendant qu'il sert, **un serveur à la fois** (la thèse d'Ongaro, section 4.1) :
quand un seul serveur est ajouté ou retiré, toute majorité des anciens membres et toute majorité des nouveaux ont un
serveur en commun, si bien que deux leaders ne sont jamais élus dans un même terme, quelle que soit la liste que
chaque serveur tient. Le consensus joint de la thèse (section 4.3), qui change plusieurs serveurs d'un coup par une
configuration des deux listes, est laissé de côté, comme la bibliothèque raft d'etcd le laisse hors de ses
changements en une étape : une machine remplacée, c'est un serveur ajouté, puis un serveur retiré.

```sh
# on the CA's machine: srv4's certificate (its name is the member's name)
cepheus cluster cert srv4 --dir /etc/cepheus --host 10.0.4.11
# on srv4's machine: cluster.toml with the cluster's id, [tls], [clients], and one [[peer]], srv4 itself
# (address = "10.0.4.11:7401"); its data folder empty; then
cepheus cluster join --config /etc/cepheus/cluster.toml
systemctl start cepheus
# on any member, an admin token in CEPHEUS_TOKEN
cepheus cluster add 10.0.4.11:7401 --config /etc/cepheus/cluster.toml
cepheus cluster status --config /etc/cepheus/cluster.toml
```

```text
member: srv4
address: 10.0.4.11:7401
clients: 10.0.4.11:7400
role: learner (a voter once it caught up)
raft.index: 48211
srv4: voter
cluster.id: cph-c-6f1e9a2b7d40c381
cluster.me: srv1
cluster.leader: srv1
cluster.term: 7
cluster.commit: 48236
cluster.voters: 4
cluster.learners: 0
cluster.change: none
member.srv1: voter, leader, peer 10.0.1.11:7401, clients 10.0.1.11:7400
member.srv2: voter, peer 10.0.2.11:7401, clients 10.0.2.11:7400, match 48236 of 48236
member.srv3: voter, peer 10.0.3.11:7401, clients 10.0.3.11:7400, match 48236 of 48236
member.srv4: voter, peer 10.0.4.11:7401, clients 10.0.4.11:7400, match 48236 of 48236
```

La même chose depuis un programme, avec un token admin : les requêtes Admin `cluster add HOST:PORT`, `cluster remove
NOM`, `cluster status` et `cluster init` ([le protocole](#requêtes-et-réponses)) ; `cepheus.ClusterAdd`,
`ClusterRemove` et `ClusterStatus` en Cesia ([Cepheus depuis Cesia](cesia.md#les-membres-dun-cluster--clusteradd-clusterremove-clusterstatus)).

**Un changement est une entrée du log** (de sorte 6) qui tient toute la nouvelle liste des membres, chacun avec un
nom, son adresse peer, l'adresse où les programmes l'atteignent, et s'il vote. Chaque serveur utilise la liste la
plus récente de son log, commitée ou non (la règle de la thèse : un serveur n'attend pas le commit), et revient à la
précédente quand cette entrée est coupée. Le leader prend un changement à la fois : un deuxième, tant que le premier
n'est pas commité, est refusé (`busy`, « try again once it is »). Un changement demandé à un follower est envoyé au
leader, comme une écriture.

**Un nouveau serveur entre comme learner** (les learners du raft d'etcd ; la thèse, section 4.2.1). `cepheus cluster
join`, sur le nouveau serveur arrêté, vérifie qu'il a `[tls]`, aucune base à lui et aucun log Raft, et écrit un
`DATA/raft/members` qui ne nomme personne : démarré, le serveur attend, répond `no_leader` aux programmes, et son
port peer prend un flux de n'importe quel certificat de la CA du cluster. `cepheus cluster add HOST:PORT` fait
joindre au leader cette adresse peer par le TLS mutuel du port peer : le serveur qui est là doit parler le protocole
peer 7 (sinon `version`) et attendre d'entrer (`invalid` pour un serveur qui tourne seul, un primary ou une
replica) ; le nom de son certificat devient le nom du membre (`exists` si un membre l'a). Le leader propose alors la
liste avec lui comme **learner** : il reçoit chaque entrée, comme un follower, mais ne compte dans aucune majorité
(aucun commit, aucune élection, aucun bail ne l'attend) et ne se présente jamais à une élection. En retard sur le
début du log, il prend d'abord une copie des bases ([plus bas](#un-serveur-en-retard-sur-le-début-du-log--une-copie-des-bases)),
qui porte la liste des membres à l'index de la copie, puis les entrées d'après. Le leader **le promeut de lui-même**
une fois qu'il a rattrapé : il lui envoie le log par tours, chacun jusqu'à la fin du log telle qu'elle était au début
du tour, et un tour qui finit en moins d'un timeout d'élection (0,5 s) le rend prêt (les tours de la thèse) ; la
liste avec lui comme votant est le changement suivant. Un serveur qui met une heure à copier une grosse base ne fait
donc jamais attendre le cluster : une écriture n'a toujours besoin que d'une majorité des votants. `cepheus cluster
add` attend qu'il soit votant (`--wait S` : S secondes au plus, 3600 par défaut ; 0 rend la main dès qu'il est
learner).

**Un membre s'en va** avec `cepheus cluster remove NOM`. Une fois le changement commité, le leader envoie le commit
au serveur retiré, pour qu'il le sache ; ce serveur écrit `DATA/raft/removed`, ne sert plus rien (ses programmes sont
envoyés à un membre : `not_leader` avec l'adresse de ce membre), et le dit dans `cepheus status` (`raft.removed`) et
`cepheus cluster status` (`cluster.removed`) : arrêtez-le. Un serveur retiré ne reprend plus part : pour le faire
revenir, videz son dossier de données, `cepheus cluster join` là-bas, et ajoutez-le de nouveau. **Le leader
lui-même** peut être retiré : dès que la nouvelle liste est dans son log, il ne compte plus dans ses majorités (la
thèse, section 4.2.2), commite le changement avec les autres, puis se retire, en passant la direction comme à un
arrêt propre ([plus bas](#larrêt-propre-du-leader--la-direction-passée)) : `Timeout_now` à un votant qui tient tout
son log, élu aussitôt. Le dernier votant n'est jamais retiré (`invalid` : ajoutez-en un autre d'abord).

**Où sont gardés les membres.** Les `[[peer]]` du `cluster.toml` sont la source au premier démarrage d'un cluster,
chacun votant. Chaque changement commité et appliqué est écrit dans `DATA/raft/members` (0600 : écrit à côté, forcé,
renommé par-dessus, avant que le serveur applique quoi que ce soit après lui), qui dès lors **l'emporte sur** les
`[[peer]]` du `cluster.toml` ; à chaque démarrage, les changements du log d'après sont relus. Aucun `cluster.toml`
n'a donc à être modifié quand un membre arrive ou s'en va (celui d'un nouveau serveur ne nomme que lui) : une fois ce
fichier là, c'est lui seul qui dit qui sont les membres et où on les atteint (un `[[peer]]` qu'il ne nomme pas n'est
pas membre). Un `DATA/raft/members` qui ne se vérifie pas (son CRC-32C) refuse le démarrage : le serveur ne peut pas
connaître les membres de son cluster (restaurez-le depuis une sauvegarde du dossier, ou faites entrer le serveur de
nouveau). `cepheus status` donne `raft.members` (le nom de chaque membre, `(learner)` après celui d'un learner).

**Un crash pendant un changement** le laisse fait ou pas fait : c'est une entrée, commitée avec une majorité des
votants de la liste qu'elle porte, ou coupée. `test/server_members.ml` tue le leader (`kill -9`) pendant qu'un
quatrième serveur est ajouté, puis le redémarre : chaque membre finit avec la même liste, aucun terme n'a deux
leaders, et le quatrième serveur est votant à la fin (ajouté de nouveau si le changement a été perdu).

**Un serveur seul devenu cluster**, sans arrêt de ses programmes : `cepheus cluster init --config FILE` sur un serveur
seul qui tourne, dont le `cluster.toml` a `[tls]` et son propre `[[peer]]` (un seul, `me`, son adresse peer libre).
Le serveur s'arrête proprement (son commit buffer vidé dans les journaux), garde ses bases avec leurs propres ids dans
`DATA/databases.toml` (les ids que vérifient les serveurs d'un cluster), commence un log Raft à l'index 2 (l'entrée 1,
avant lui, ce sont les bases telles qu'elles sont : un serveur ajouté plus tard en prend une copie), et écrit
`DATA/raft/members` qui le nomme seul, votant : cette écriture est le point de commit (un crash avant elle laisse un
serveur seul). Il redémarre dans le même processus comme leader d'un cluster d'un seul ; pendant ce temps ses
programmes reçoivent `no_leader` et renvoient leurs requêtes, si bien qu'aucune n'échoue. La commande attend qu'il
réponde comme leader (120 s au plus). Ajoutez ensuite les autres comme plus haut : avec deux votants, une écriture
a besoin des deux, ajoutez donc le troisième aussitôt. Le test fait grandir un serveur sous les écritures d'un
programme, ajoute deux serveurs, lit sur un follower, tue le leader pendant un troisième ajout, retire le leader,
puis un follower, et vérifie que chaque écriture dont le programme a eu la réponse est sur chaque membre restant.

### Un seul log pour le cluster

Le cluster tient un seul **log** (le log répliqué de Raft, distinct du journal de chaque base) : chaque entrée est une
frame du journal d'une base, entière, marquée de l'id de la base (ou le no-op du leader, plus bas). Son index est la
place de l'entrée, son **term** le numéro du mandat du leader qui l'a faite (un term grandit à chaque élection, et a
au plus un leader). Sur le leader, chaque base résout ses écritures comme le fait un serveur seul (une frame pour
toutes les écritures arrivées pendant que la précédente était commitée : le group commit), puis **propose** la
frame : le leader l'ajoute à son log et la force, pendant qu'il l'envoie aux followers (les autres serveurs, qui
suivent le leader), dont chacun la force aussi et le dit. Une fois qu'une majorité la tient forcée (le fsync du leader
lui-même et celui d'un follower, en parallèle), l'entrée est **committed** (acquise : aucun leader futur ne la perdra) :
le leader écrit la frame dans le journal de la base (sans fsync : le log la tient forcée), la publie, et répond au
programme. Chaque serveur applique ensuite chaque frame committed à sa propre base, dans l'ordre du log. Le journal
d'une base ne tient donc **que des frames committed** : rien n'est jamais repris d'un journal, d'un run ou d'une vue.

Toute frame que fait une base passe par le log : celle d'une écriture (un `Incr` compris, son compteur lu à son point
sur le leader), celle d'un chargement, et le groupe d'un changement des règles calculé en arrière-plan
([règles](rules.md#les-changements-des-règles-en-arrière-plan)), proposé seul une fois que plus rien d'autre n'est en vol.
Un changement qui tourne pendant que son leader cesse d'être leader reçoit `not_leader`, rien de lui n'étant écrit.

**Les grands groupes en morceaux.** Une frame de plus d'un MiB passe par le log en **morceaux** (pieces) d'un MiB,
des entrées proposées d'un coup, l'une après l'autre parmi celles de cette base, dans le term du leader ; chacune est
répliquée, forcée et committed comme toute entrée, et la frame est appliquée en entier, sur chaque serveur, quand
l'entrée de son dernier morceau l'est (relue alors dans le log : un follower garde un groupe en transit sur son
disque, pas dans sa mémoire). Une suite qui n'est pas entière quand arrive une entrée d'un term plus récent (son
leader a changé), ou une frame ou un premier morceau de la même base, n'est jamais appliquée, sur aucun serveur :
chacun le décide à partir du seul log committed, donc tous décident pareil, et un groupe est appliqué en entier ou
pas du tout. Le log n'est pas coupé, et aucune copie des bases n'est faite, au milieu d'une suite encore ouverte. Un
groupe fait au plus 256 MiB dans un cluster (la borne du journal ; au-delà `invalid`, « over the frame limit ») ; une
requête fait au plus 16 MiB sur le fil, si bien qu'un groupe plus gros vient des conséquences d'un changement des
règles. Un chargement prend le chemin ordinaire du writer, pas celui des grands groupes (qui écrit une frame dans le
journal par morceaux avant qu'elle soit committed).

Le log est `DATA/raft/` (0700) : des segments `log.<first index>` (0600), chacun un en-tête et des **rounds**, un
round étant les entrées d'un même fsync, vérifiés par CRC-32C comme les frames d'un journal
 ; et `DATA/raft/state` (0600), le term du serveur, son vote, et sa marque de
réparation, écrits à côté, forcés et renommés. Chaque seconde, une fois le journal de chaque base forcé, les segments
entiers du log que chaque journal tient et que chaque serveur tient (le **plancher**, floor : ce que tient chaque
serveur, pour autant que le leader le sache) sont supprimés. Le plancher n'attend pas un serveur muet depuis cinq
minutes, ni un serveur qui a de toute façon besoin d'une copie des bases (plus bas) : une machine morte ne fait plus
grossir le log sans fin. Un serveur qui fait sa recovery récrit dans les journaux les frames dont le log sait qu'elles
sont committed, coupe chaque journal après elles, et applique le reste une fois qu'il apprend jusqu'où le cluster a
commité.

### Un serveur en retard sur le début du log : une copie des bases

Un follower à qui le leader ne peut plus envoyer d'entrées, parce qu'elles viennent avant le début de son log (il est
resté arrêté plus longtemps que n'attend le plancher, son log était abîmé, ou son répertoire de données est neuf),
prend une **copie des bases** : le rôle d'InstallSnapshot dans Raft (le message qui envoie à un follower l'état entier
de la machine à états ; thèse d'Ongaro, chapitre 5). Le leader lui envoie `Snap`, l'index qui précède le début de son
log et le term de cette entrée ; un follower qui tient cette entrée (ou dont le propre début est au-delà) répond comme
à un Append, et un follower qui ne la tient pas demande une copie au leader sur le port peer (`Copy`, protocole des
peers 3) :

1. Le leader lit son **index appliqué** X (chaque entrée jusqu'à lui est dans ses bases) et le term de X, épingle X
   (son log garde les entrées d'après X pendant qu'il envoie, et une minute après), puis copie chaque base comme le
   fait `cepheus backup` : son id et son historique, sa table des sessions, ses runs (chacun ouvert avant que le
   journal soit listé : un merge qui en supprime un pendant ce temps ne l'enlève pas), les segments de son journal,
   puis son vault (les packs, puis les clés), chaque fichier jusqu'à la taille qu'il avait à son ouverture, envoyé en
   frames d'un MiB, son chemin et sa taille d'abord.
2. Le follower les écrit dans `DATA/raft/copy.partial/` (dossiers 0700, fichiers 0600, chacun forcé), et refuse un
   chemin hors de ceux que tient une base, un fichier de plus d'octets qu'annoncé, une base que son `cluster.toml` ne
   nomme pas, et une copie plus grande que son espace libre (statvfs) moins 64 MiB. Puis chaque base est vérifiée
   comme [`cepheus verify`](#les-commandes) en vérifie une (les CRC de chaque frame et ses groupes numérotés à partir
   de 1, les pages de chaque run, les runs contre le journal, les enregistrements du vault) : son id doit être celui du
   cluster, son groupe le plus récent au moins celui que tient le follower ; la frame qu'on écrivait au moment de la
   copie est coupée. Une copie qui échoue à l'un de ces points est supprimée, jamais appliquée, et le follower
   réessaie plus tard (1 s, doublé jusqu'à 30 s).
3. Raft décide : un follower dont le log tient l'entrée X du même term garde son log, et la copie est laissée (la règle
   de Raft : ses entrées d'après X ont pu être acquittées) ; sinon il ne répond plus à rien, écrit l'index de la copie,
   renomme le dossier `DATA/raft/copy/` (le point de commit : l'instant à partir duquel la copie est acquise), s'arrête
   proprement et redémarre dans le même processus. Avant que ses bases s'ouvrent, chacune est remplacée par sa copie,
   le log est fait pour commencer à X + 1, et le dossier est supprimé en dernier. Une copie coupée par un crash ou un
   `kill -9` de l'un ou l'autre côté est supprimée au démarrage suivant ou par l'essai suivant ; une copie committed est
   installée, un crash au milieu de l'installation la refaisant.
4. Le follower applique ensuite les entrées du leader d'après X : celles dont la copie tient déjà les groupes (le
   leader en a appliqué d'autres pendant qu'il copiait) sont sautées, groupe par groupe.

Une copie ne demande ni nouvelle commande ni arrêt du cluster : `cepheus status` dit `raft.copy` pendant qu'on en
prend une (ses octets jusque-là) et ce qu'a fait la dernière.

### Un serveur démarré sur un répertoire de données vide

Le term, le vote et le log d'un serveur doivent lui survivre : la sûreté de Raft repose sur eux. Un serveur dont le
répertoire de données a été perdu (un disque remplacé) a pu voter, dans un term encore en cours, pour un candidate
contre lequel il voterait maintenant, et acquitter des entrées qu'une majorité a commitées avec lui : redémarré vide
et participant aussitôt, il pourrait élire un second leader dans ce term, ou élire un leader à qui manque une entrée
committed. Un serveur qui démarre sans état Raft est donc **frais** (fresh) : il ne répond à aucun vote ni à aucun
Append, ne prend aucun term, ne se présente à rien, et demande à chaque peer son état (`Ask` : son term, son dernier
index, s'il est frais ; un serveur abîmé ne répond pas). Il sort de cet état avec les réponses de ⌊n/2⌋ + 1 autres serveurs ni frais ni
abîmés (toute majorité qui a élu un leader ou commité une entrée avec son vote en tient un, qui tient toujours ce
qu'il a acquitté) : son term devient le plus récent
des leurs, son vote dans ce term le sien (il a pu y voter), et sa marque de réparation leur dernier index le plus
récent, si bien que par [la règle de 2018](#un-log-abîmé--la-règle-de-2018) il ne vote à nouveau qu'une fois qu'il
tient chaque entrée jusque-là, reçue d'un serveur qui la sait committed. En pratique il prend ensuite une copie des
bases et suit. Un nouveau cluster, c'est une majorité, lui compris, de serveurs frais, ou un serveur dont chacun des
autres a répondu sans histoire (frais, ou de term 0 au log vide : sorti de cet état ainsi et qui n'a entendu parler
d'aucune élection depuis) : ils sortent de cet état et élisent un leader. Ce que cela ne couvre pas : une majorité
qui perd ses données d'un coup (ou ne les a jamais eues : un serveur qui n'a pris part à rien, à côté d'un serveur dont
le disque a été perdu) : ce que seule cette majorité tenait est perdu, comme dans tout cluster Raft.

### Les élections

Un follower qui n'entend rien d'un leader pendant son **election timeout** (son délai d'élection : 500 ms, plus un
temps tiré au hasard jusqu'à 500 ms de plus, pour que deux serveurs commencent rarement en même temps) demande aux
autres leurs **pre-votes** (des votes d'essai) pour son prochain term (thèse 9.6) : un serveur n'en accorde un que
s'il n'a entendu aucun leader pendant le timeout minimal et que le log du demandeur est au moins aussi à jour que le
sien ; un pre-vote ne change rien chez le votant. Avec une majorité de pre-votes, le serveur augmente son term, vote
pour lui-même (vote forcé avant que rien ne parte) et demande des votes ; un serveur vote au plus une fois par term
(son vote forcé avant qu'il ne réponde), pour un log au moins aussi à jour que le sien, et jamais dans les 500 ms qui
suivent un message d'un leader ou son propre démarrage (la **stickiness**, l'attachement au leader en place, thèse
4.2.3). Un serveur qui a gagné une majorité devient leader : sa première entrée est un **no-op** de son term (une
entrée qui ne fait rien, section 8 de Raft), puisqu'un leader ne commit une entrée d'un term antérieur qu'à travers
une des siennes (section 5.4.2) ; il sert les programmes une fois son no-op committed et chaque entrée d'avant
appliquée. Un leader qui n'entend aucune majorité pendant un election timeout se retire (**CheckQuorum**, thèse 6.2).

Pourquoi ces durées : les heartbeats (les messages par lesquels le leader montre qu'il est là) partent toutes les
50 ms ; un follower répond aussitôt à un heartbeat, quoi que fasse son disque (son acquittement d'entrées attend leur
fsync, celui d'un heartbeat non), si bien que le timeout couvre le réseau et une pause du processus, pas un fsync
lent. Une bascule prend le timeout (0,5 à 1 s), un tour de pre-votes et un tour de votes (un fsync pour le vote), et le
no-op du nouveau leader (un fsync) : mesuré plus bas. etcd attend plus longtemps par défaut
(« By default, etcd uses a 100ms heartbeat interval » : un heartbeat toutes les 100 ms ; « By default, etcd uses a
1000ms election timeout » : un election timeout de 1 000 ms ; son guide de réglage pour la v3.5), et demande que
« Election timeouts must be at least 10 times the round-trip time » (l'election timeout doit valoir au moins 10 round
trips) : sur un LAN (0,1 à 0,5 ms), 500 ms font mille round trips.

![Une frise de 0 à 1 500 ms en quatre couloirs. srv1, le leader, envoyait un heartbeat toutes les 50 ms et est tué à 0. srv2 et srv3 attendent la fin de leur election timeout, 500 ms plus jusqu'à 500 de plus ; srv2 arrive au bout le premier, gagne le pre-vote et le vote, commit son no-op et est prêt à 893 ms. Les écritures du programme attendent, et sa première écriture est committed à 910 ms. Sous l'axe, l'étendue de 21 failovers : un leader prêt entre 557 et 1 395 ms.](images/raft-failover.svg)

### L'arrêt propre du leader : la direction passée

`cepheus stop` sur le leader (SIGTERM) passe d'abord la direction à un autre (leadership transfer, thèse d'Ongaro,
section 3.10) : le leader abandonne son lease et ne prend plus d'écritures (la bibliothèque d'un programme les renvoie
au nouveau leader, dans sa session : G14), attend que le follower le plus à jour dont il a eu des nouvelles récemment
tienne tout son log forcé, et lui envoie `Timeout_now`. Ce follower se présente à l'élection aussitôt, sans pre-vote,
en demandant `Vote_now` : un votant l'accorde même s'il a eu des nouvelles du leader (le drapeau de la thèse, section
4.2.3), selon les mêmes règles par ailleurs (un vote par term, un log au moins aussi à jour, ni abîmé, ni frais). Le
nouveau leader est élu en un tour de votes au lieu d'un election timeout, et l'arrêt continue. Le lease est abandonné
avant que rien ne parte : les votes qui suivent n'attendent pas les promesses sur lesquelles il repose, donc l'ancien
leader ne sert plus aucune lecture dès qu'un nouveau peut être élu. Au bout de deux election timeouts sans nouveau
leader, l'arrêt continue quand même. L'arrêt d'un follower est comme avant.

### Les lectures, et ce que voit un programme

Le leader sert chaque écriture, et chaque lecture sauf si le programme demande ses lectures à n'importe quel membre
(plus bas). Une lecture sur le leader est **linearizable** (elle voit chaque écriture confirmée avant son début) sous
le **lease** du leader (un bail : une promesse valable un temps donné, thèse 6.4.1) : les votants qui ont répondu à un
heartbeat ont promis de ne voter pour personne pendant 500 ms à partir de sa réception ; le leader sert à partir de
l'instant où ce heartbeat a été envoyé, pendant 450 ms, pour que des horloges qui divergent jusqu'à 10 % gardent le
lease à l'intérieur des promesses. Un leader dont le lease a expiré (une majorité n'a pas répondu récemment) ne sert
rien jusqu'à ce qu'il soit renouvelé. Le lease est le défaut (`[cluster] lease = true`) : il fait confiance à
l'horloge monotone de chaque serveur (un saut de l'heure du jour ne change rien) pour avancer à 10 % près de celle des
autres, et au leader pour ne pas être figé entre la vérification du lease et la lecture (une machine virtuelle mise en
pause, un processus stoppé) plus longtemps qu'une élection : au-delà de ces bornes, un nouveau leader peut commiter des
écritures qu'une lecture sur l'ancien ne voit pas. Les leases de CockroachDB reposent sur la même dérive d'horloge
bornée (son `--max-offset`). Avec `lease = false` dans `[cluster]`, aucune lecture ne se fie à une horloge : le leader
prend son index de commit comme index de la lecture, confirme par un tour de heartbeats qu'une majorité des votants
le suit encore, et sert la lecture une fois cet index appliqué (**ReadIndex**, thèse 6.4) ; des lectures qui arrivent
ensemble partagent un tour. Cela coûte un aller-retour vers une majorité par lecture (ou par groupe de lectures) ; un
cluster sur des machines dont les horloges ou les pauses ne sont pas fiables (certaines machines virtuelles) devrait
le prendre.

**Des lectures sur n'importe quel membre.** Un programme peut demander ses lectures au membre auquel il est connecté :
`read = "follower"` dans le `Connect` de Cesia ou `?read=follower`
dans l'URL ([Cepheus depuis Cesia](cesia.md#des-lectures-sur-nimporte-quel-membre-dun-cluster-raft)). La bibliothèque
se connecte à la première adresse qui répond, quel que soit son rôle, et le dit après la poignée de main (`Reads`,
protocole wire 14). Chaque lecture là-bas (une question, un `Get`, un `Open`, un `Watch`, le `Load` d'un fichier)
demande d'abord au leader un index de lecture (`Read_index`, sur le port peer : le leader y répond depuis son lease,
ou après son tour de heartbeats avec `lease = false`), puis attend que le membre l'ait appliqué : la lecture est
**linearizable** comme sur le leader, et les lectures se répartissent sur les membres. Une écriture est envoyée au
leader comme d'habitude, et la connexion avec elle : gardez une connexion pour les lectures. Quand aucun leader ne
confirme un index en deux timeouts d'élection (une élection est en cours), la lecture reçoit `no_leader` et la
bibliothèque réessaie. Un learner sert aussi ces lectures ; un membre retiré, ou un serveur qui attend d'entrer, non.
Les lectures d'une base en mémoire restent sur le leader, le seul serveur qui la tient.

Un follower répond à chaque lecture (sauf si sa connexion y a demandé ses lectures) et à chaque écriture par `Err not_leader`, dont le message nomme le leader et dont
le corps porte, après le message, l'adresse du leader pour les programmes (le décodeur de chaque client, jusqu'au
protocole 1, saute les octets qui suivent le message d'une erreur : pas de nouvelle version du protocole ; de même, le
`Welcome` d'un serveur Raft porte, après ses champs, l'adresse de chaque membre pour les programmes). La bibliothèque
OCaml le suit (`Client`, qu'utilisent la commande `cepheus`, les tests et les benchmarks) : elle se connecte au leader
et renvoie la requête, une écriture avec sa session et son serial, pour qu'elle soit appliquée une fois (G14). Le client
Cesia le suit de la même façon ([failover](#le-failover--ce-que-voit-un-programme)). Tant qu'il
n'y a pas de leader (une élection est en cours) ou que le nouveau n'est pas prêt, un serveur répond `Err no_leader`, et
la bibliothèque réessaie après une pause (10 ms, qui double jusqu'à 50 ms dans un cluster, 1 s ailleurs), dans son
budget de retries (30 s) ; un programme dont le serveur a disparu essaie le membre suivant que ce serveur a nommé dans
son Welcome. Une écriture qui était en vol quand son leader a cessé d'être leader reçoit le même traitement : appliquée
une fois ou pas du tout, le nouveau leader répondant à son renvoi à partir de sa table des sessions si elle était
committed.

Ce qui n'est pas encore là : les lectures locales (`Follow`) sur les serveurs d'un cluster (`denied` : la bibliothèque
lit par le socket) ; des lectures sur les followers sous des leases à eux, sans aller-retour vers le leader
(conception 8.4) ; les watches ne passent au leader que quand le programme les rouvre.

### Les fichiers du vault dans un cluster

`Put`, `Load` et `Erase` vont au leader, comme les lectures et les écritures. Les octets d'un Put sont rangés dans le
vault du leader (scellés, dédupliqués : [le vault](vault.md)) ; puis, avant que les faits du fichier soient écrits,
chaque enregistrement de l'arbre du fichier (ses nœuds et ses chunks, scellés, les mêmes octets partout puisque le
nonce d'un enregistrement est son nom) et la clé de son domaine (scellée par la clé maître) passent par le log en
entrées d'environ un MiB, au plus 16 MiB d'entre elles attendant leur commit à la fois ; la connexion du Put attend
qu'une majorité les tienne forcées, puis écrit les faits comme toute écriture. Chaque serveur applique ces entrées à
son propre vault, dans l'ordre du log, forcées, avant l'entrée suivante : un fait ne nomme jamais un fichier dont un
serveur n'a pas les enregistrements (G22), et un nouveau leader donne les octets du fichier. Un `Erase` est aussi une
entrée, appliquée par chaque serveur une fois committed : la clé du domaine détruite partout. Un fichier se retire
comme tout fait ; ses octets restent, comme sur un serveur seul.

Les serveurs partagent un seul `vault.key` ([le mettre en place](#en-mettre-un-en-place)). Un follower n'en crée
jamais : celui à qui il manque, ou qui en tient un autre, ne peut pas appliquer les entrées d'un fichier ; il réessaie
toutes les 2 s, le dit dans le log une fois par minute et dans `cepheus status` (`raft.files`), et n'applique rien de
ce qui suit en attendant, jusqu'à ce que la clé du leader y soit copiée.

### Un log abîmé : la règle de 2018

Alagappan et al. (*Protocol-Aware Recovery for Consensus-Based Storage*, FAST 2018) ont montré que les systèmes de
consensus « can lose data or become unavailable » (peuvent perdre des données ou devenir indisponibles) quand un seul
secteur du log d'un serveur est abîmé : un serveur qui prend son log abîmé pour un log plus court peut voter pour un
candidate (un serveur qui demande des votes) à qui manquent des entrées qu'il avait acquittées, et une entrée
committed est perdue. Cepheus distingue une fin torn (le round qu'on écrivait au moment d'un crash, jamais acquitté :
coupé) d'un dommage (un round qui ne se vérifie pas suivi d'un round qui se vérifie, ou écrit en entier : refusé),
comme le fait son journal. Sur un dommage, un serveur **ne supprime jamais** ce qu'il a trouvé : le segment abîmé et
ceux qui le suivent sont mis de côté (renommés `*.damaged`), les rounds d'avant le dommage sont gardés, et
`DATA/raft/state` note l'index le plus récent que nomme un en-tête qui se vérifie (l'entrée la plus récente qu'il a pu
acquitter). Il **ne vote plus et ne se présente plus** à une élection tant qu'il ne tient pas chaque entrée jusqu'à
cet index, reçue d'un leader dont le commit index (l'index jusqu'où il sait les entrées committed) l'atteint ; en
attendant, il stocke et acquitte ce que le leader envoie, comme tout follower. La règle est la nôtre, éclairée par
l'article (dont la propre recovery, CTRL, va chercher les entrées abîmées chez les autres serveurs) ; sa preuve est le
modèle TLA+ plus bas, où le même serveur qui vote comme si son log était plus court perd une entrée committed. Le coût
porte sur la disponibilité, jamais sur la sûreté : si une majorité est abîmée à la fois, aucun leader n'est élu tant
qu'un serveur abîmé ne s'est pas réparé auprès d'un peer (plus bas). Un `DATA/raft/state` abîmé (son CRC ne correspond
pas) empêche le démarrage : le serveur ne peut pas savoir quels votes il a donnés.

**Réparé par n'importe quel peer.** Un serveur abîmé n'attend pas de leader : quand son election timeout passe (il ne
se présente à rien), il demande à chaque peer les entrées d'après son commit index (`Fetch_entries`). Un peer qui
n'est ni abîmé ni frais donne celles que couvre son propre commit index, et seulement celles-là (`Entries`) : une
entrée committed est la même sur chaque serveur, donc le serveur abîmé les prend comme d'un leader, une entrée à lui
qui les contredit étant coupée (elle n'était pas committed), et sa réparation finit une fois qu'il tient chaque entrée
jusqu'à sa marque, forcée, reçue d'un peer dont le commit index l'atteint. Un peer dont le log commence après la fin
de celui du serveur abîmé le dit, et le serveur abîmé lui prend une copie des bases. Ainsi un cluster dont une
majorité est abîmée d'un coup (deux disques sur trois avec un secteur abîmé après une coupure de courant) élit de
nouveau un leader dès qu'un serveur sain sait leurs marques committed, ce que CTRL, la recovery de l'article, fait en
interrogeant aussi les autres. Il reste sans leader seulement quand aucun serveur sain ne le sait (des entrées que
seule une majorité abîmée tenait) : l'opérateur restaure alors les serveurs abîmés
([sauvegardes](production.md#les-sauvegardes)).

### Le protocole des peers, version 7

Sur le port peer, dans les frames du [protocole](#le-framing) : `PeerHello` dit version 7 ; un peer de version 2 à 6
est accepté (une mise à jour serveur par serveur : un serveur refusé avec `version` réessaie en disant un de moins, et
on ne lui envoie jamais ce qu'ajoute une version plus récente ; la version 7 ajoute les membres changés pendant que
le cluster tourne ([plus haut](#des-membres-changés-pendant-quil-tourne)) : la réponse au Hello dit où les
programmes atteignent le serveur et s'il fait tourner Raft (un membre, ou un serveur qui attend d'entrer), un flux
`Raft` commence par la liste des membres de son expéditeur, une copie des bases porte la liste à son index (`Members`,
tag 6, après `Begin`), et `Read_index` (un numéro que donne le demandeur) et `Read_index_reply` (ce numéro, l'index,
confirmé ou refusé) portent les lectures sur n'importe quel membre ; un membre de 6 ou plus ancien ne reçoit ni l'un
ni l'autre, un changement des membres est refusé (`version`) tant qu'un membre que le changement garde parle 6 ou plus
ancien (il s'arrêterait à l'entrée du changement, d'une sorte qu'il ne connaît pas), et une lecture sur un follower
dont le leader parle 6 ou plus ancien va au leader (`not_leader`) ; la version 6 lit les frames d'une base large (des
numéros de chose au-delà de $2^{31} - 1$, [les numéros de choses larges](production.md#les-numéros-de-choses-larges)) :
un primary refuse le flux d'une telle base à une replica d'une version plus ancienne (`version` : « database NAME has
thing numbers past 2^31 - 1 (wide): PEER speaks peer protocol N, which cannot hold them; upgrade it »), dès le début
ou au passage, et un leader Raft n'envoie aucune entrée à un membre plus ancien tant qu'une base du cluster est large,
en le disant une fois dans son log ; la version 5 ajoute `Catalog` (kind 34 : une replica
demande le `DATA/databases.toml` de son primary, [bases ajoutées et
supprimées](#des-bases-ajoutées-et-supprimées-pendant-que-le-serveur-tourne)) ; la version 4 ajoute les fichiers du vault d'une replica
([plus haut](#les-fichiers-du-vault-sur-une-replica)), dont un cluster Raft ne se sert pas : ses fichiers passent par
son log ; un follower de version 2 en retard sur le début du leader reste en retard,
comme avant), un peer de version 1 est refusé avec `version`. `Raft` (kind 27) fait d'une connexion un flux de messages de Raft, dans un seul sens, venant du
peer du certificat, chacun une frame de kind 28 (id 0) : `Pre_vote` et `Vote` (un term, le dernier index et le
dernier term du demandeur), leurs réponses (accordé, un term), `Append` (le term du leader, un numéro, l'index et le
term qui précèdent les entrées, les terms et les octets des entrées, le commit index, et le plancher : l'index le plus
récent que tient chaque serveur), et sa réponse (ok et l'index le plus récent tenu forcé, ou refusé et où réessayer).
La version 3 ajoute `Snap` (l'index qui précède le début du log du leader, son term, le commit index, le plancher),
`Ask` et `State` (la question d'un serveur frais et le term, le dernier index et la fraîcheur d'un peer),
`Timeout_now` (un term) et `Vote_now` (comme `Vote`), `Fetch_entries` (un index) et `Entries` (comme les entrées d'un
Append, toutes committed), et `Copy` (kind 29 : une copie des bases, ses frames `Begin` avec l'index, son term, les
octets et les bases, puis le catalogue de la source quand elle en a un, `File` avec une base, un chemin et une taille, `Bytes`, `End`).
Chaque serveur garde une connexion vers chaque autre serveur pour ce qu'il envoie ; les réponses reviennent sur celle
de l'autre. Un message plus vieux qu'un election timeout dans la file d'un expéditeur est abandonné (Raft renvoie ce
qui compte).

`cepheus status` dit `raft.role` (leader, follower, pre-candidate, candidate), `raft.term`, `raft.leader`,
`raft.ready` (un leader dont le no-op est committed et appliqué), `raft.commit`, `raft.applied`, `raft.log` (les index
qu'il tient), `raft.forced`, et sur le leader, pour chaque autre serveur, `raft.peer.srv2: match M, next N` ;
`raft.repair` tant que la règle de 2018 retient un serveur, `raft.copy` pendant qu'on prend une copie des bases et ce
qu'a fait la dernière, `raft.files` tant que les entrées d'un fichier attendent le `vault.key` du cluster,
`raft.failed` si son disque a échoué (le serveur s'arrête alors, comme sur tout disque en panne), `raft.members` (les
membres en vigueur, `(learner)` après le nom d'un learner), `raft.removed` sur un serveur retiré. `cepheus cluster
status` donne la vue du cluster : `cluster.leader`, `.term`, `.commit`, `.voters`, `.learners`, `.change` (un
changement pas encore commité, ou `none`), `cluster.joining` sur un serveur qui attend d'être ajouté,
`cluster.removed` sur un serveur retiré, et une ligne `member.NOM` par membre (son rôle, `leader`, ses adresses peer
et clients, et sur le leader jusqu'où il tient le log : `match M of N`).

### La sécurité d'un cluster

- **Qui peut parler Raft.** Le TLS mutuel du port peer ([celui d'une replica](#sécurité)) : un certificat de la CA du
  cluster qui nomme un autre membre (la liste en vigueur, ou les `[[peer]]` du `cluster.toml` avant tout changement),
  puis l'id du cluster ; un peer du protocole 1 reçoit `version`. Un flux Raft n'est accepté que d'un membre, et chaque
  message qu'il porte est celui de ce peer (son expéditeur est le nom du certificat, jamais un champ). Un serveur qui
  attend d'entrer accepte un flux de n'importe quel certificat de la CA du cluster : il ne connaît encore aucun
  membre ; il ne se présente à rien, et aucun candidat ne compte son vote, jusqu'à ce qu'une liste le nomme votant.
- **Qui peut changer les membres.** Un token admin (`cepheus cluster add|remove|init`, les requêtes Admin
  `cluster ...`), et seul le leader fait le changement. Un serveur ajouté doit tenir un certificat de la CA du cluster
  (son nom devient celui du membre) et avoir été préparé sur sa propre machine (`cepheus cluster join`) : un serveur
  qui tourne seul, ou comme primary ou replica, est refusé. Une liste de membres qu'envoie un peer est vérifiée comme
  les `[[peer]]` du `cluster.toml` le sont (des noms, des adresses `host:port`, aucun nom deux fois, 64 membres au
  plus) avant d'être utilisée ; `DATA/raft/members` (0600) est vérifié par son CRC-32C à chaque démarrage. Un serveur
  retiré ne sert aucune lecture ni écriture, même à un programme qui y a demandé ses lectures.
- **Ce qu'envoie un peer est vérifié avant d'être utilisé.** La longueur d'une frame avant qu'elle soit lue (16 MiB),
  les nombres de chaque message contre les octets qui restent (un message qui ne se décode pas ferme le flux), le CRC
  de l'en-tête, le CRC du corps et le trailer de chaque frame committed avant qu'elle soit appliquée, et l'id de sa
  base contre celui de ce serveur ; une entrée d'un leader qui contredit une entrée committed est refusée, jamais
  prise.
- **Des promesses tenues à travers les crashs.** Le term et le vote sont forcés (écrits à côté, fsync, renommage, le
  répertoire forcé) avant que tout message de ce term ne parte, et une entrée n'est acquittée qu'une fois forcée : TLA+
  montre qu'un cluster sans l'un ou l'autre perd une écriture committed ou élit deux leaders dans un même term. Un log
  abîmé suit la règle de 2018 ([plus haut](#un-log-abîmé--la-règle-de-2018)).
- **Le déni de service.** Au plus 256 connexions de peers, deux flux Raft par peer (un plus ancien est fermé), 4 096
  messages en file pour un peer (puis abandonnés : Raft renvoie ce qui compte), les messages plus vieux qu'un election
  timeout abandonnés.
- **Une copie des bases est vérifiée avant d'être utilisée.** Seulement d'un peer de la liste, par le même TLS
  mutuel ; chaque chemin est l'un de ceux que tient une base (`../` ou tout autre nom refusé), chaque fichier fait
  exactement sa taille annoncée, le tout ne dépasse pas l'espace libre moins 64 MiB (un peer ne peut pas remplir le
  disque) ; chaque base est vérifiée comme `cepheus verify` en vérifie une, son id celui du cluster, son groupe le plus
  récent au moins celui du follower (une copie en retard sur lui est refusée) ; c'est seulement ensuite qu'elle est
  committed, et installée au démarrage suivant. Une copie abîmée ou mensongère est supprimée, jamais appliquée.
- **Un groupe en morceaux est appliqué en entier ou pas du tout.** L'offset et la longueur d'un morceau sont vérifiés
  contre la longueur de sa frame (au plus 256 MiB) avant que rien ne soit alloué ; la frame n'est assemblée que quand
  sa suite est entière, et les CRC de son en-tête, de son corps et de son trailer sont vérifiés avant qu'elle soit
  appliquée, comme pour toute frame committed ; une suite cassée n'est jamais appliquée, sur aucun serveur.
- **Une réparation ne prend que des entrées committed.** Un peer ne donne à un serveur abîmé que les entrées que couvre
  son propre commit index, et le serveur abîmé refuse toute entrée au-delà du commit index que porte le message ; un
  peer abîmé ou frais n'en donne aucune.
- **Un serveur qui a perdu ses données ne participe pas** tant qu'une majorité des autres ne lui a pas dit leurs terms
  et leurs logs (la règle des serveurs frais plus haut) : il ne vote pas deux fois dans un term et n'élit pas un leader
  à qui manque ce qu'il avait acquitté.
- **Les fichiers.** `DATA/raft/` 0700, son état, ses segments, ses copies, `members` et `removed` 0600 ; le
  `vault.key` du cluster 0600, jamais créé par un follower.
- **Ce que cela n'arrête pas.** Un peer dont la clé est volée peut perturber les élections (un term élevé) ou, élu,
  écrire des entrées : gardez les clés des peers comme celle de la CA, lisibles par le seul utilisateur du serveur.

### Comment c'est prouvé

- **TLA+** (`spec/Raft.tla`, vérifié par `tools/tlc.sh`) : l'algorithme du cluster avec le Pre-Vote laissé libre
  (n'importe quel serveur peut se présenter : un sur-ensemble de ce que permettent les pre-votes), la stickiness, le
  no-op, des votes durables, des acquittements d'entrées forcées seulement, des redémarrages qui perdent ce qui n'était
  pas forcé, la règle de 2018, le lease, et ce qu'ajoute cette version : le début du log déplacé derrière ce qu'un
  serveur sait committed, sans aucun plancher (n'importe quel serveur, à n'importe quel moment), des copies des bases à
  n'importe quel index qu'un serveur sait committed, données par n'importe quel serveur et installées selon la règle de
  Raft ; des disques perdus (tout l'état d'un serveur disparu, tant que les abîmés et les perdus restent une minorité)
  et la règle des serveurs frais ; la direction passée (TimeoutNow, des votes malgré une promesse) ; et la réparation
  par n'importe quel peer (des entrées committed données à un serveur abîmé). Les messages sont perdus, retardés, remis
  dans le désordre et dupliqués. Invariants (des propriétés qui doivent tenir dans chaque état) : au plus un leader par
  term, des logs qui s'accordent sur une entrée s'accordent sur tout ce qui la précède, chaque leader d'un term
  suivant tient chaque entrée committed, jamais deux entrées committed au même index, une lecture sous le lease voit
  chaque entrée committed, et ce qu'un serveur tient pour committed (ses bases, son commit index) l'était. Vérifié par
  parties, chacune de façon exhaustive dans ses bornes (3 serveurs, des terms jusqu'à 2, des logs de 2 entrées, 2
  messages en vol ; TLC 1.7.4) : les élections et le log avec un redémarrage qui perd ce qui n'était pas forcé (14 136
  156 états distincts, tout le graphe jusqu'à la profondeur 71), la règle de 2018 avec un serveur abîmé (5 786 757
  états, profondeur 58), le lease avec un redémarrage (5 853 164 états, profondeur 49), les copies et le début du log
  (33 671 601 états, profondeur 51), un disque perdu avec des logs d'une entrée (1 079 221 états, profondeur 43), la
  direction passée sous le lease (6 220 449 états, profondeur 50), et la réparation par n'importe quel peer avec un
  serveur abîmé (20 193 842 états distincts, profondeur 59) : aucun invariant cassé. Chaque règle retirée seule en
  casse un, TLC imprimant les étapes : commiter des entrées de terms plus anciens en les comptant (LeaderCompleteness,
  la figure 8 de l'article, avec des terms jusqu'à 4 : 1 148 600 états), un vote oublié à un redémarrage
  (ElectionSafety), un acquittement avant le fsync (LeaderCompleteness), des votes qui ignorent les logs
  (LeaderCompleteness), un serveur abîmé qui vote comme si son log était plus court (LeaderCompleteness : la panne de
  l'article), une promesse qui finit avant le lease qu'elle soutient, un serveur qui vote juste après son démarrage,
  des votes accordés malgré une promesse, et des lectures avant que le no-op soit committed (chacun : ReadFresh, une
  lecture périmée) ; et ceux de cette version : une copie installée sur un log qui tient sa dernière entrée (ses
  entrées acquittées d'après elle perdues : CommitInLog), une copie au-delà de ce que sait committed celui qui la
  donne (CommittedPrefix), un serveur frais qui sort de cet état sur une seule réponse (LeaderCompleteness, 183 077
  états), ou sans la marque de réparation (LeaderCompleteness), un leader qui garde son lease pendant qu'il passe la
  direction (ReadFresh : le nouveau leader commite pendant que l'ancien lit), et une réparation qui reçoit des entrées
  au-delà du commit index de celui qui les donne (CommittedPrefix).
- **Simulation** (`raft_sim`, 3 et 5 serveurs, une seule seed qui décide de tout, `--seed N` la rejoue) : le cœur Raft,
  le log et les entrées (frames, morceaux) du serveur lui-même, chaque serveur sur un disque simulé avec sa propre
  horloge (jusqu'à 3 % d'écart) ; des messages perdus, dupliqués et remis dans le désordre ; des partitions (un serveur
  seul, une minorité, un lien coupé dans un sens) ; des morts du processus, des coupures de courant (les octets non
  forcés perdus ou déchirés), des morts au milieu d'un appel au disque, un octet forcé du log inversé avant un
  redémarrage, un disque entier perdu, des fsync lents (jusqu'à 300 ms), des pauses (jusqu'à 400 ms), des serveurs
  démarrés à des moments différents, des arrêts propres du leader avec sa direction passée ; une écriture sur huit
  grande, en morceaux ; des copies de la machine à états qui prennent 20 à 420 ms, cassées quand l'un des côtés meurt,
  une sur dix abîmée en route. Vérifié : au plus un leader par term ; chaque entrée appliquée où que ce soit est celle
  du log committed ; une grande écriture appliquée en entier ou pas du tout ; chaque écriture dont un client a appris
  qu'elle était committed est dans le log final à son index ; des lectures linéarisables (une lecture à l'index r rend
  l'état du log committed en r, voit chaque écriture répondue avant qu'elle commence, aucune écriture commencée après
  qu'elle a fini, et aucune lecture finie avant qu'elle commence n'a vu un index plus récent) ; une fois les pannes
  arrêtées, un seul commit et un seul log partout. Seeds 1 à 2 000 de 3 serveurs et 1 à 1 000 de 5 : aucun échec
  (226 632 et 117 016 vérifications ; 1 045 et 612 copies installées, 232 cassées par la mort de leur source, 108
  refusées car abîmées ; 1 346 et 749 disques perdus ; 2 710 et 1 604 directions passées ; `tools/test.sh` en lance 100
  et 50). Comptés à part : 53 parties de 3 serveurs et 3 de 5 finissent avec une majorité abîmée qu'aucun serveur sain
  ne peut réparer (des entrées qu'elle seule tenait : le coût de la règle de 2018, plus haut). En chemin elle a trouvé,
  à côté des six bugs de la version d'avant : un serveur qui a perdu son disque et revote dans un term où il avait
  voté, et prend un leader à qui manque ce qu'il avait acquitté (la règle des serveurs frais) ; un serveur abîmé compté
  comme une réponse saine par un serveur frais ; deux serveurs frais qui attendaient chacun la fin de l'état de
  l'autre ; et une copie faite, ou le log coupé, au milieu des morceaux d'une frame (il manquait alors au follower ses
  premiers morceaux).
- **De vrais serveurs** (`server_raft`) : trois serveurs en TLS mutuel sur loopback ; un programme connecté à un
  follower écrit par le leader ; le leader tué (kill -9) pendant qu'un programme écrit, un nouveau élu, chaque écriture
  dont le programme a appris qu'elle était committed présente, une écriture renvoyée dans sa session recevant son
  premier reçu ; l'ancien leader revenu comme follower, à jour ; des refus sur le port peer ; les modes des fichiers ;
  deux fichiers mis par le leader, relus là et sur le leader suivant, un follower sans `vault.key` qui attend puis les
  prend une fois la clé copiée, les fichiers d'un propriétaire effacés partout ; `cepheus stop` sur le leader pendant
  des écritures, la direction passée, rien de perdu ; les logs de deux serveurs abîmés d'un coup, réparés par le
  troisième, de nouveau un leader, rien de perdu ; un chargement, un changement des règles à côté de groupes qui
  comptent avec un compteur, un chargement de plus de 8 MiB en morceaux, le leader tué : le nouveau tient tout ; un
  redémarrage serveur par serveur ; des chargements au-delà d'un segment du log, puis le répertoire de données d'un
  follower supprimé : il prend une copie et suit, de même tué pendant sa copie et avec sa source tuée pendant elle ;
  un groupe de 32 MiB en morceaux, avec un follower tué pendant lui, puis le leader tué pendant lui : tout ou rien sur
  chaque serveur.
- **Les membres et les lectures sur les followers** (`server_members`, 35 vérifications) : un serveur seul devenu
  cluster (`cepheus cluster init`) pendant qu'un programme écrit, deux serveurs préparés par `cepheus cluster join` et
  ajoutés sous les écritures (chacun learner, puis votant) ; 50 lectures sur un follower, chacune voyant l'écriture
  commitée sur le leader juste avant elle ; le leader tué (kill -9) pendant qu'un quatrième serveur est ajouté, puis
  redémarré : chaque membre avec la même liste, aucun terme avec deux leaders, le quatrième votant à la fin ; le
  leader retiré (il passe la direction), puis un follower : les membres restants élisent et le programme continue
  d'écrire, chaque écriture dont il a eu la réponse est sur chacun d'eux, relue là, et aucune de ses écritures n'a
  échoué ; les retirés le disent. Puis la retenue d'une base large envers un membre du protocole peer 5 (joué par le
  test), avec `lease = false` : des entrées envoyées avant l'élargissement, aucune après pendant que les écritures
  sont commitées, le log du leader disant pourquoi, et un changement des membres refusé pendant ce temps (`version`).
  Les changements de membres et ReadIndex ne sont encore ni dans le modèle TLA+ ni dans la simulation : leur argument
  est celui de la thèse (chapitres 4 et 6), et ce test.
- **Un programme Cesia** (`test/cesia.sh`, failover) : avec les adresses des trois serveurs, il écrit et met des
  fichiers pendant que le leader est tué (kill -9) : chaque écriture répondue Ok est là une fois, chaque fichier se
  relit en entier depuis le nouveau leader, et une écriture l'a attendu.

## Le failover : ce que voit un programme

Un programme à qui l'on donne **l'adresse de chaque serveur** suit le serveur qui prend les écritures : le primary
d'une paire, le leader d'un cluster Raft. L'adresse les liste, séparés par des virgules, comme la libpq de PostgreSQL
prend plusieurs hôtes :

```text
cepheus://srv1:7400,srv2:7400/shop               a primary and its replica
cepheus://srv1:7400,srv2:7400,srv3:7400/shop     a Raft cluster of three
```

**Le trouver.** Chaque serveur dit, dans son `Welcome` ([le protocole](#le-protocole)), s'il prend les écritures, où
elles vont sinon (le primary d'une replica, le leader d'un follower), et les adresses des autres serveurs du cluster.
Le client essaie les adresses dans leur ordre et garde le premier serveur qui prend les écritures, comme le fait la
libpq avec `target_session_attrs=read-write` ; un serveur qui ne les prend pas est laissé pour celui qu'il nomme, puis
l'adresse suivante ; les adresses que nomment les serveurs s'ajoutent à celles du programme, comme le client d'etcd
synchronise ses endpoints depuis les membres du cluster (clientv3, Apache-2.0 : l'idée seulement). Un tour qui n'en
trouve aucun (une élection, une promotion en cours) est refait après 10 ms, puis après un délai deux fois plus long à
chaque fois, jusqu'à 50 ms dans un cluster Raft et 1 s pour une paire.

**Le suivre.** Quand son serveur disparaît (tué, sa machine perdue) ou répond qu'il ne prend plus les écritures
(`not_leader`, `no_leader`, `read_only`), le client cherche de nouveau, par les mêmes tours, et y envoie chaque requête
sans réponse ; les requêtes du pipeline gardent leur ordre d'envoi. Dans un cluster Raft, un nouveau leader est prêt
environ une seconde après la mort de l'ancien ([les élections](#les-élections)), et une requête en vol l'attend. Pour
une paire, la replica refuse les écritures jusqu'à ce qu'elle soit promue ([à la main](#la-promotion-à-la-main)) : les
requêtes attendent jusque-là.

**Ce que voit le programme.** Des appels qui prennent plus de temps, puis répondent comme d'habitude ; aucune erreur
tant qu'un serveur qui prend les écritures est trouvé dans le budget de retries (30 s depuis le premier refus ou la
première coupure). Ensuite :

- **Les écritures, une fois.** Une écriture renvoyée porte sa session et son serial : le nouveau serveur y répond à
  partir de la table des sessions qui a suivi les groupes (G14), si bien qu'une écriture que l'ancien serveur a
  confirmée n'est pas appliquée deux fois, et qu'une qu'il n'avait pas confirmée est appliquée une fois. Après 30 s
  sans serveur qui prend les écritures, les appels en cours reçoivent `unreachable` : une écriture parmi eux a été
  appliquée une fois ou pas du tout.
- **Les lectures, linearizable.** Les lectures vont au serveur qui prend les écritures, comme les écritures : une
  lecture voit chaque écriture confirmée avant son début (G15 sur le primary, le leader sous son lease). Un watch est
  redemandé à partir du groupe de son dernier message, et continue.
- **Les fichiers.** `Put` et `Load` suivent de la même façon ; le nouveau serveur tient chaque fichier que nomment ses
  groupes : un follower Raft les prend par le log, une replica les tire avant chaque groupe ([plus
  haut](#les-fichiers-du-vault-sur-une-replica)).
- **Ce que perd une paire.** La copie d'une replica est asynchrone : lors d'une promotion forcée, les écritures que le
  primary a confirmées après le groupe le plus récent de la replica sont perdues (le lag dans `cepheus status`), et
  leur programme a appris qu'elles étaient confirmées. Un arrêt propre passe d'abord chaque groupe ; un cluster Raft
  n'en perd aucune.

Avec **une seule adresse**, le client se connecte là, quel que soit le rôle du serveur : sur une replica, les lectures
y sont servies et les écritures reçoivent `read_only`, comme dans les versions d'avant ; sur un serveur seul, un
primary ou un membre Raft, il suit le serveur qui prend les écritures comme plus haut quand il peut joindre les autres
(en TCP, avec la CA), en apprenant leurs adresses par le `Welcome`. Un serveur d'une version plus ancienne ne dit rien
de sa place : le client le prend alors tel qu'il est.

Un programme Cesia ([Cepheus depuis Cesia](cesia.md#plusieurs-serveurs--le-failover)), qui tourne tel quel contre une
paire ou un cluster :

```sh
export CEPHEUS_URL=cepheus://srv1:7400,srv2:7400/shop CEPHEUS_CA=/etc/cepheus/ca.pem CEPHEUS_TOKEN=cph_...
cesia run --allow native=cepheus,env,read src/main.ce      # writes on while srv1 is killed and srv2 promoted
```

*Testé par* `server_unit` (la place dans le `Welcome` : aucune d'un serveur plus ancien, avec et sans les membres ;
relue telle qu'écrite), `server_raft` (un programme connecté à un follower écrit par le leader ; le leader tué pendant
des écritures), `server_replica`, et `test/cesia.sh` (un programme Cesia à travers un leader tué, puis à travers un
primary tué et sa replica promue : chaque écriture répondue Ok là une fois, chaque fichier entier).

## Sécurité

### Les tokens

Un **token** est un secret qu'un programme présente pour prouver qui il est : 32 octets aléatoires venus du noyau
(`/dev/urandom`), montrés une seule fois sous la forme `cph_` suivi de 43 caractères de base64url (RFC 4648,
section 5). Le serveur en garde le **hash BLAKE2b-256** (BLAKE2b : une fonction de hash cryptographique, RFC 7693 ;
`Digest.BLAKE256` d'OCaml), le retrouve par son hash et le compare en temps constant (chaque octet, sans s'arrêter à
la première différence). Un `tokens.toml` volé ne donne aucun token : on ne peut pas remonter d'un hash au token.

Une seule façon d'authentifier un programme, où qu'il tourne : le token, sur le Unix socket comme sur TCP (dans TLS).
Pas de certificats clients (une opération de CA et un fichier de clé pour chaque déploiement), ni les peer credentials
du noyau (l'identité du processus à l'autre bout du socket : une seconde façon, et du C pour `SO_PEERCRED`).

### Les droits (G16)

**G16 Droits.** *Promesse.* Une connexion fait exactement ce que son token permet : une requête sur une base pour
laquelle le token n'a pas le droit est refusée avec `denied`, et de même `status` sans `admin` ; aucun groupe n'est
écrit par un token sans `write` sur sa base. Un token retiré ou restreint dans `tokens.toml` prend effet à la requête
suivante de chaque connexion, dans la seconde qui suit le changement du fichier ; le follow stream d'un lecteur local,
qui ne fait pas de requête, vérifie son token avant chaque frame qu'il envoie et chaque seconde, et se termine quand
le token ne peut plus lire : les états du lecteur disparaissent, et ses lectures vont au serveur, qui les refuse (dans
les deux secondes environ qui suivent le changement du fichier : le rechargement, puis un tick d'une
seconde). *Conditions* : le token est secret ; seul l'utilisateur du serveur peut écrire `tokens.toml`. *Preuve* : chaque
requête passe par une seule vérification des droits de la connexion pour sa base, recalculée chaque fois que la table
des tokens change (une comparaison de l'identité de la table par requête) ; les écritures portent le nom du token dans
leur origine ; les descriptors des fichiers d'une base ne sont passés qu'après la vérification de `Follow` ; pour un
token par kind, chaque fait d'un `Get`, chaque pattern d'un `Find` ou d'un `Watch` (ceux qui sont à l'intérieur de
`Not` et de `Or` aussi : l'absence ou l'alternative d'un fait d'un kind lit ce kind) et chaque fait d'un `Write` est
vérifié contre un octet par propriété, refait quand le schéma change. `In`, `Prefix`, Sort, Limit et After agissent
ensuite sur les lignes d'une question dont le token lit tous les kinds, si bien que les lignes, leur ordre, leur
nombre et une page après un curseur fait à la main ne révèlent rien qu'une question de ces kinds ne pourrait révéler,
et un `Prefix` ne lit l'ordre que des textes de sa propre propriété (son temps dépend des textes de cette propriété,
d'aucune autre). *Tests* : `server_unit` (chaque token contre chaque requête sur chaque base, un token retiré, des
droits restreints, une origine forgée refusée, une frame au-delà de la limite, chaque requête d'un token par kind,
600 questions aléatoires avec `Not`, `Or`, `In`, Sort, Limit et After (des curseurs faits à la main) d'un token par
kind contre les réponses d'un token write, `tokens.toml` réécrit octet pour octet) ; `server_sim` (des requêtes aléatoires de chaque token vérifiées
contre ses droits, et chaque groupe du journal contre ceux de son token) ; `server_crash` (un token retiré du fichier
pendant que son programme est connecté et lit dans sa propre mémoire).

Un token qui a des **droits par kind** (`{ read = ["client", "invoice"], add = ["invoice"] }`, ou
`--database "shop=read:client,invoice;add:invoice"`) ne lit et n'ajoute que ces kinds :

- `Get` ne donne que les faits des kinds qu'il lit, comme si la chose n'en avait pas d'autres. Un `Find` ou un `Watch`
  qui a un pattern sur un kind qu'il ne lit pas est refusé avec `denied` dès son arrivée. `Open` liste toujours le nom
  de chaque propriété : le schéma n'est pas une donnée.
- `Write` n'ajoute, ne retire ou n'attend (Expect) que des faits des kinds qu'il ajoute, et ne déclare que des
  propriétés de ces kinds ; un groupe qui a un seul fait d'un autre kind est refusé en entier avec `denied`. Un `Incr`
  ajoute au kind de son compteur et à celui de son `into` : il lui faut les deux (comme un `Expect`, il apprend au
  token la valeur du compteur). Les règles sont pour les tokens `write` seulement : une règle lit chaque kind.
- Un lien qui nomme un kind (`Link(to = "client")`) est aussi une lecture de ce kind : son écriture est refusée quand la
  chose n'est pas un client, ce qui dit si elle en est un. Un fait d'un tel lien demande donc le droit de lire le kind
  qu'il nomme. Un `Delete` d'une chose d'un kind, et un retrait d'un fait d'un kind que des liens nomment (il peut
  laisser une chose sans fait du kind), peuvent atteindre chaque kind dont les liens le nomment, et ainsi de suite, par
  le schéma : le token doit pouvoir ajouter au kind, et à chaque kind qu'un `cascade` ou un `clear` atteint, et lire
  chaque kind dont les liens `refuse` (le refus nomme une de ses choses) ; sinon le groupe est refusé en entier avec
  `denied`, en nommant le kind, avant que rien ne soit fait. Ce qui est atteint est celui du schéma, pas des données :
  un token apprend la même chose quelles que soient les choses.
- Il ne lit jamais dans sa propre mémoire : un lecteur local projette en mémoire (map) toute la base, si bien que le
  serveur refuse son `Follow`, et ses lectures vont au serveur. Les clients le font d'eux-mêmes.
- Avec des règles, il ne lit une propriété que s'il lit le kind de la propriété **et chaque kind dont peuvent venir
  les faits dérivés de la propriété** par les règles (`sources`,
  [règles](rules.md#une-propriété-comme-variable--la-forme-des-règles-dowl-du-w3c) ; une règle sur une propriété variable peut
  lire n'importe quel kind) : sinon un fait dérivé lui dirait quelque chose des faits qu'il ne peut pas lire. Une telle
  propriété est, pour lui, un kind qu'il ne lit pas (`Get` laisse ses faits de côté, une question sur elle reçoit
  `denied`). Un refus par les règles ne nomme que la règle (`constraint NAME`, `rule NAME refused the group`) :
  l'instance de la contrainte ou les prémisses d'un fait dérivé peuvent être de kinds qu'il ne lit pas. *Testé par*
  `test/server_unit.ml` (« rules and kinds » : 25 seeds de règles aléatoires sur trois kinds et de faits aléatoires,
  cinq tokens qui lisent certains kinds, chaque `Get` et chaque question après chaque groupe comparés à ce que
  l'oracle, un modèle simple qui donne la bonne réponse, calcule à partir des règles).

La vérification ne coûte presque rien à côté d'une écriture à travers le serveur ; un token `read` ou `write` paie une
comparaison de plus par requête.

### Une requête qui fait échouer le serveur

Une requête peut rencontrer ce que le serveur n'attendait pas : un bug (un index hors des bornes, une valeur
introuvable), ou de la mémoire qui a manqué. Elle n'emporte jamais avec elle le thread de sa connexion, ni le thread
d'une autre connexion ou celui des watches de la base. Chaque endroit qui sert l'autre côté arrête l'échec chez lui :
la requête, la réponse d'une écriture, un push, les propres threads de la connexion, une question suivie à une frame.

- **La requête** reçoit `internal` sur son id, avec un message fixe : aucune exception, aucun chemin, aucun état du
  serveur ne passe sur le réseau. Un échec dans un autre thread de la connexion (la réponse de son écriture, son push)
  dit `internal` sur l'id 0, et la connexion ne lit plus aucune requête après lui.
- **La connexion se ferme**, et lâche ce qu'elle tenait : ses écritures en cours reçoivent d'abord leur réponse, ses
  watches et ses fichiers inachevés sont abandonnés, ses threads finissent, son socket est fermé. Un programme qui fait
  échouer le serveur en boucle lui coûte à chaque fois sa propre connexion, et n'épuise ni les descriptors ni les
  threads (testé : 200 connexions de suite).
- **Une question suivie** qui échoue à une frame termine ses propres watches avec `internal` ; les autres questions
  continuent. Un échec du hub en dehors d'une question termine chaque watch de la base avec `internal`, et le hub
  repart de l'état de cette frame, pour qu'un nouveau watch parte juste.
- **Le log** reçoit une ligne sur la sortie d'erreur : ce qui a échoué (le numéro de la connexion, le nom de son
  token, l'id et le kind de la requête) et le texte de l'exception, coupé à 300 octets, chaque octet hors de l'ASCII
  imprimable écrit `\ddd`, pour que les octets d'un client dans le texte d'une exception ne puissent ni former une
  ligne à eux, ni parler au terminal qui affiche le log. Au plus une telle ligne par seconde : la suivante compte
  celles qui ont été laissées de côté. Les lignes sont dans [erreurs](errors.md#les-lignes-sur-la-sortie-derreur).
- **Une frame est entière ou n'est pas** : une réponse dont le codage échoue ne laisse rien d'elle dans la sortie, un
  push de plusieurs frames est donné entier ou pas du tout, et une réponse de plusieurs frames qui échoue après
  quelques-unes finit par `internal` sur son id, que le client prend pour sa fin.

La mémoire qui a manqué : OCaml lève `Out_of_memory` quand une allocation ne peut pas être obtenue (sous Linux,
surtout une taille au-delà de ce que la machine pourrait donner, celle que demande la requête elle-même), et le tas
est encore sain, si bien que le serveur continue. Une machine vraiment à court de mémoire voit plutôt le processus tué
par le noyau ; systemd le redémarre, et la recovery décide de ce qui est durable. Une pile qui déborde lève
`Stack_overflow` en OCaml 5, qui déroule la pile de ce thread : le serveur continue.

*Testé par* `test/server_unit.ml` (huit exceptions levées par une requête, les octets d'un client dans le texte d'une
exception, une réponse coupée entre ses frames, une écriture dont le passage de relais échoue, la réponse d'une
écriture et un push qui échouent, une question suivie et un hub qui échouent, des échecs en boucle) et
`test/server_guard.ml` (de vrais sockets : une connexion avec un watch et une écriture en cours, 200 connexions qui
échouent, un échec dans un autre thread sur un Unix socket et sur TCP ; les descriptors et les threads du processus
comptés avant et après).

### Qui peut atteindre le socket

Le répertoire du Unix socket est la porte d'entrée sur une machine : donnez-lui le mode `0750`, avec pour propriétaire
l'utilisateur du serveur et pour groupe Unix celui des programmes autorisés à se connecter
(`chgrp cepheus /run/cepheus`) ; le token reste nécessaire. Le serveur met le socket en mode 0660 dès qu'il l'a lié à
son adresse, quel que soit son umask (le masque des droits qu'un processus retire aux fichiers qu'il crée) : Linux ne
laisse un programme se connecter qu'avec le droit d'écrire sur le socket (unix(7)), si bien que le groupe de son
propriétaire peut se connecter, et personne d'autre. Sur TCP, TLS.

### Le répertoire de données

Ses fichiers tiennent les faits en clair (le journal, les runs, les tables des sessions) : chaque fichier que fait une
base est en mode 0600 et chaque dossier en 0700, quel que soit l'umask du processus. Un répertoire de données qui
laisse entrer son groupe ou les autres (fait à la main sous l'umask habituel, 0755) est rendu au seul serveur à son
démarrage, et le log le dit ; un répertoire qu'il ne peut pas changer (un autre propriétaire) est refusé. *Testé par*
`test/server_limits.ml` (un répertoire de données de mode 755 : 0700 après le démarrage, chaque fichier de la base
0600 et chaque dossier 0700, le socket 0660).

### Aucun chemin dans une réponse

Une erreur des propres fichiers du serveur (le disque, le vault et sa clé) parvient au programme comme son code
(`io`, `busy`) et un message fixe, "the server could not use its files (its log says why)" ; ce qu'elle dit (les
chemins, les mots du système) va dans le log du serveur seulement. *Testé par* `test/server_unit.ml` (une clé du vault
lisible par d'autres : `io` pour le programme, son chemin dans le log seulement).

### Le déni de service

Ce que l'autre bout d'une connexion, quel qu'il soit, peut faire tenir ou faire au serveur ; chaque borne est
refusée, ou attendue, avant d'être dépassée ([limites](limits.md#le-serveur)) :

- **Avant un token.** Une frame avant Hello fait au plus 4 KiB, si bien que l'autre bout, tant qu'il ne montre aucun
  token, tient le buffer de 64 KiB de sa connexion et rien de plus, pendant 10 s au plus depuis l'accept (son
  handshake TLS et son Hello, un octet à la fois ou non) ; à `max_connections`, une nouvelle connexion prend la place
  de la plus ancienne de ce genre, jamais celle d'un programme.
- **Les bouts lents.** Après Hello, une requête entière dans les `idle_timeout` secondes qui suivent la précédente :
  l'horloge est regardée après chaque lecture, dans un record TLS aussi.
- **La lecture.** Une frame plus longue agrandit le buffer de sa connexion, qui revient à 64 KiB une fois qu'elle a
  servi ; les buffers agrandis tiennent au plus 64 MiB de plus, pour tout le serveur, et une connexion qui les
  dépasserait attend de la place : 512 connexions qui commencent chacune une frame de 16 MiB ne font pas tenir 8 GiB
  au serveur.
- **Ce qui reste à envoyer.** Une connexion dont les réponses pas encore envoyées dépassent 1 MiB n'a plus aucune de
  ses requêtes décodée tant qu'elles ne sont pas parties : 100 Gets d'un texte de 900 KB envoyés en 1 400 octets et
  jamais lus tiennent un MiB et une réponse, pas 90 MB.
- **Les frames.** Aucune réponse ne dépasse la limite des frames, que chaque client refuse : un Get ou un Open qui la
  dépasserait est envoyé en frames de l'indicateur `more` ; un nom fait au plus 255 octets et un texte la frame moins
  4 KiB, si bien qu'un token qui peut ajouter à un kind ne peut pas rendre la base impossible à ouvrir ; un groupe
  dont le reçu dépasserait une frame est refusé avant d'être appliqué.
- **Les réponses.** Une réponse que le serveur tient (Sort, agrégats, la première réponse d'un watch) est bornée par
  ses cellules, lignes fois colonnes, celles d'une question et celles de toutes les connexions ensemble ; un Find sans
  Sort qui les dépasse ne tient aucune de ses lignes (il est posé de nouveau, et ses lignes envoyées à mesure qu'elles
  sont trouvées), si bien qu'un produit cartésien de patterns qui ne partagent aucune variable (chaque réponse de l'un
  avec chaque réponse de l'autre ; la taille du produit, la borne AGM : Atserias, Grohe, Marx 2008) coûte au serveur
  son temps, pas sa mémoire. Une question prend au plus 64 patterns, et son travail est compté en lookups (des
  recherches dans un index).
- **Les watches.** 1 024 par connexion, 65 536 pour le serveur, et ce que gardent leurs fenêtres et leurs groupes
  compte dans les cellules d'une connexion.

*Testé par* `test/server_unit.ml` ("the bounds of an answer at the server" : un produit cartésien demandé de toutes
les façons, le pool tenu par d'autres (la réserve de cellules commune aux connexions), 65 patterns, un pattern répété,
les watches d'une connexion et du serveur ; "replies within the frame limit" : un Open de 17 MB de noms et un Get de
17 MB de faits rejoints à partir de leurs frames, des noms et des textes au-delà de leurs bornes, un reçu au-delà
d'une frame) et `test/server_limits.ml` (un vrai serveur : des connexions qui ne montrent aucun token et tiennent
chaque place pendant qu'un programme se connecte, un handshake TLS et un record TLS après Hello envoyés un octet à la
fois) et `test/server_guard.ml` (de vrais sockets : une frame de 16 MiB avant Hello, trois frames de 700 KB
commencées à la fois sous une borne de 1 MiB, 3 000 Finds de 14 KB envoyés à la fois par un client qui ne lit encore
rien).

### TLS

**TLS** (Transport Layer Security, version 1.3 : RFC 8446) chiffre une connexion TCP et prouve au client que le
serveur est bien celui qu'il voulait : pendant le **handshake** (les premiers round trips, où les deux côtés
s'accordent sur des clés), le serveur montre un **certificat**, une clé publique et un nom signés par une **autorité
de certification** (CA, certificate authority) en qui le client a confiance.

- **La CA du cluster.** `cepheus cluster init` crée une CA propre au cluster (une clé ECDSA sur la courbe P-256, un
  certificat auto-signé valable 10 ans : `ca.pem`, `ca.key`) et le certificat de son premier serveur (valable 825
  jours, son nom et ses hôtes dans son subjectAltName, le champ contre lequel TLS vérifie les noms) ;
  `cepheus cluster cert` signe les suivants. Les clés sont écrites lisibles par leur seul propriétaire, avant qu'aucun
  octet de la clé ne soit dans le fichier. `ca.key` signe des certificats et rien d'autre : gardez-la hors ligne.
- **Ce que vérifie un programme.** Il ne fait confiance qu'à la CA du cluster (`ca`, un paramètre qu'on lui donne), et
  vérifie que le certificat du serveur nomme l'hôte auquel il s'est connecté (une adresse IP dans les entrées IP du
  certificat, un nom dans ses entrées DNS, qu'il envoie aussi comme SNI, Server Name Indication, le nom du serveur
  envoyé au début du handshake) ; puis, dans Welcome, que l'id du cluster est celui qu'il attend, quand on lui en a
  donné un. Le TLS du serveur refuse tout ce qui est plus ancien que TLS 1.3, et ne reprend aucune session TLS (pas de
  tickets : un programme garde sa connexion).
- **Ce que vérifie le serveur.** Le token du programme, dans TLS (les programmes ne montrent aucun certificat : choix 2
  de la conception). Entre serveurs (une replica et son primary, un cluster Raft), les deux côtés montrent un certificat
  de la CA qui nomme un peer de la liste : du mutual TLS, comme le font FoundationDB et etcd ([celui d'une
  replica](#sécurité)).
- **Refusé, et testé** (`server_tls`) : un serveur dont le certificat a été signé par une autre CA ; un certificat de
  la bonne CA qui ne nomme pas l'hôte qu'a utilisé le programme ; un serveur d'un autre id de cluster ; une connexion
  TCP sans CA ; un client en clair (sans TLS) sur le port TLS, qui ne reçoit aucun Welcome ; et le serveur continue de
  servir après chacun.

**Quelle bibliothèque.** OpenSSL 3, le `libssl` du système (les correctifs de sécurité arrivent avec les mises à jour
du système, le même jour que pour PostgreSQL, qui l'utilise aussi), par environ 370 lignes de C à nous
(`server/tls_stubs.c`) derrière une seule interface OCaml (`server/tls.ml`). OpenSSL ne travaille que sur des buffers
en mémoire (des memory BIOs, qui tiennent lieu de réseau) : le côté OCaml lit et écrit le socket, si bien que le
thread bloqué à lire une requête ne tient aucun lock pendant qu'un autre thread envoie une réponse, et OpenSSL
n'attend jamais. Le calcul du handshake (l'échange de clés et les signatures : une nouvelle connexion coûte 2,6 ms,
mesurées plus bas) tourne sans le runtime lock. L'autre voie, ocaml-tls (Kaloper-Meršinjak et al., USENIX Security
2015), écrit le protocole en OCaml, mais ses ciphers (les algorithmes de chiffrement) sont en C eux aussi
(mirage-crypto), il demande quatorze packages opam, et ce n'est pas un projet OSS-Fuzz (le service qui soumet en
continu les grands logiciels libres au fuzzing : des millions d'entrées générées pour y trouver des fautes) ; OpenSSL
en est un (choix 3 de la conception).

## Les bases en mémoire et Expire

Une base tenue en mémoire seulement : `memory = true` dans son `[[database]]` de `cluster.toml`, ou `cepheus db add
NOM --memory`. Elle est faite pour ce qu'un redémarrage peut perdre : les sessions, les compteurs, les clés
d'idempotence.

```toml norun
[[database]]
name = "sessions"
memory = true
```

- **La même base.** Le même moteur, sur un disque tenu en mémoire (`Mem_disk`) : les mêmes écritures, questions,
  watches, règles et vérifications, les mêmes groupes et reçus ; son journal ne garde rien une fois ses groupes
  fusionnés, ses runs sont fusionnés comme sur un disque. Rien d'elle n'atteint le disque : pas de dossier, pas de
  commit buffer, pas de sauvegarde (`cepheus backup` la laisse de côté), pas de lecteur local (`Follow` est `denied`),
  pas de fichier du vault (`Put` et `Load` sont `invalid`).
- **Vide à chaque démarrage.** Un redémarrage la démarre vide, ses déclarations aussi (un programme déclare ses kinds
  à chaque Connect, donc le premier programme les déclare de nouveau). Dans un cluster Raft elle est au leader seul :
  ses écritures ne passent pas par le log, et un serveur qui devient leader la tient vide, comme après un redémarrage.
  Une replica envoie ses programmes à son primary pour elle (`not_leader` avec l'adresse du primary, que suit un
  client à qui on a donné l'adresse de chaque serveur).
- **Expire.** La durée de vie d'une chose, en secondes depuis le commit de son écriture : `cepheus.Expire(id,
  seconds, db)`, ou `cepheus.Insert(kind, fields, db, expire = seconds)` pour une nouvelle chose. Une
  nouvelle durée remplace l'ancienne ; un nombre négatif de secondes l'enlève (le `PERSIST` de Redis). Une fois
  passée, la chose est supprimée comme par `Delete` de chacun de ses kinds (les liens qui nomment le kind suivis), dans
  un groupe dont le `why` est `cepheus: expire`. Elle disparaît tout de suite de chaque réponse : avant une requête sur
  la base, le serveur supprime les choses échues (l'expiration paresseuse de Redis) ; et elles sont balayées en
  arrière-plan dix fois par seconde, 1 000 par groupe, quand personne ne demande (l'expiration active de Redis, à son
  `hz` de 10 par défaut). `invalid` sur une base sur le disque, ou au-delà de cent ans ; un token qui écrit la base.
- `cepheus status` : `database.NOM.memory` (true), `.memory_bytes` (les octets que tiennent ses runs et son journal),
  `.expiring` (ses choses qui ont une durée de vie), ses fusions.
- Le protocole 13 : les durées de vie d'un Write viennent après ses opérations, un nombre, puis chaque chose et ses
  secondes (zigzag), seulement quand il en a ([requêtes et réponses](#requêtes-et-réponses)).

## Ce qu'il ne fait pas encore

- Find rassemble les index words de sa réponse avant de les envoyer (plus haut) ; les forks ne passent pas encore par
  le protocole.
- Des lecteurs locaux sur d'autres machines (une replica sert ses lectures par son socket ; un membre d'un cluster
  Raft les sert ainsi aussi, chacune confirmée par l'index de lecture du leader ; des lectures sur les followers sous
  des leases à eux, sans aller-retour, ne sont pas construites), et une seule copie partagée des pages pour beaucoup de lecteurs d'une même machine.
- La promotion d'une replica se fait à la main ([pourquoi](#une-replica)) ; pour un failover sans opérateur, un
  cluster Raft.
- Dans un cluster Raft ([plus haut](#un-cluster-de-trois-raft)) : les lectures locales ; plusieurs membres changés
  en une étape (le consensus joint : un serveur à la fois à la place) ; un learner gardé learner pour de bon (une
  copie sans vote ailleurs : chacun de ceux qu'on ajoute est promu une fois qu'il a rattrapé).

Ce qui est construit : le client Cesia ([Cepheus depuis Cesia](cesia.md)), par lequel un programme Cesia atteint une
base par un serveur seulement, par `cepheus.Connect`, et lit localement sur la machine du serveur ; les questions
vivantes sur le protocole ([plus haut](#les-questions-vivantes-watch)) ; plusieurs bases qui partagent un seul fsync
([le commit buffer](#plusieurs-bases-un-seul-fsync--le-commit-buffer)) ; une replica qui suit son primary ([plus
haut](#une-replica)) ; trois serveurs qui élisent un leader et confirment les écritures sur une majorité, avec une
copie des bases pour un serveur en retard sur le début du log, les groupes en morceaux, les fichiers du vault, la
direction passée à un arrêt propre et la réparation par n'importe quel peer ([plus haut](#un-cluster-de-trois-raft)),
ses membres changés pendant qu'il tourne et un serveur seul devenu cluster
([plus haut](#des-membres-changés-pendant-quil-tourne)), des lectures linearizable sur n'importe quel membre
(ReadIndex) ; `Incr`, un compteur augmenté dans son groupe
([groupes](concepts.md#les-groupes--une-écriture-est-une-transaction)) ; des bases ajoutées et supprimées
pendant que le serveur tourne ([plus haut](#des-bases-ajoutées-et-supprimées-pendant-que-le-serveur-tourne)) ; des
bases tenues en mémoire seulement, avec `Expire` ([plus haut](#les-bases-en-mémoire-et-expire)). Pas construit : ce
que nomme la liste plus haut. La bibliothèque OCaml ouvre encore un répertoire de base dans
son propre processus (`Cepheus.open_`) : c'est le moteur que fait tourner le serveur, et ce que pilotent ses tests et
ses benchmarks ; les programmes, en Cesia, passent par le serveur.
