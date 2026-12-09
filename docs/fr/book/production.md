# En production

Comment faire tourner un serveur Cepheus sur une machine qui lui est réservée : comme service systemd (le gestionnaire
de services de Linux, qui lance les programmes au démarrage et les relance), avec des sauvegardes prises chaque nuit et
un exercice de restauration, ce qu'il faut surveiller dans `cepheus status` et dans le log (les messages que le serveur
écrit : les temps des questions et des écritures, les lentes, Prometheus), comment faire une mise à jour, et que faire après un crash (l'arrêt brutal du processus) ou une coupure de
courant. Les commandes ont été lancées sur une machine de test ; leur sortie est montrée avec les chemins de cette
page. Un premier serveur sur un portable : [le démarrage rapide](quickstart.md). Chaque clé de `cluster.toml` et chaque
commande : [le serveur](server.md).

## La machine

| chemin | ce qu'il contient | propriétaire |
|---|---|---|
| `/usr/local/bin/cepheus` | le serveur et ses commandes | root |
| `/etc/cepheus/` | `cluster.toml`, `tokens.toml`, les certificats et les clés | cepheus, mode 0700 |
| `/var/lib/cepheus/` | les données : un dossier par base de données, et les fichiers propres au serveur ([fichiers du serveur](server.md#les-fichiers-du-serveur)) | cepheus, mode 0700 |
| `/run/cepheus/` | le Unix socket (un canal entre deux programmes d'une même machine, nommé par un chemin), créé à chaque démarrage | cepheus, groupe cepheus, mode 0750 |
| `/backup/cepheus/` | les copies de chaque nuit ; sur un autre disque, et copiées sur une autre machine | cepheus |

Un utilisateur propre au serveur, le binaire construit comme dans le [démarrage rapide](quickstart.md#1-compiler-et-installer),
et un cluster (les serveurs qui tiennent les mêmes bases) dont le certificat nomme le nom d'hôte et l'adresse de la
machine :

```sh
sudo useradd --system --home-dir /var/lib/cepheus --shell /usr/sbin/nologin cepheus
sudo install -m 755 _build/default/bin/main.exe /usr/local/bin/cepheus
sudo cepheus cluster init prod --dir /etc/cepheus --host db1.example.com --host 10.0.0.5
```

```text
/etc/cepheus/srv1.pem
/etc/cepheus/srv1.key
/etc/cepheus/cluster.toml
```

`cluster init` écrit un `cluster.toml` pour un portable ; sur un serveur, changez `[clients]` et `[storage]`, et nommez
vos bases de données (une base déclarée ici est créée au démarrage suivant ; une base ajoutée pendant que le serveur
tourne, avec `cepheus db add`, est gardée dans le catalogue du serveur `DATA/databases.toml`, plus bas) :

```toml norun
[clients]
socket = "/run/cepheus"
listen = "0.0.0.0:7400"

[storage]
data = "/var/lib/cepheus"
cache = "4G"

[[database]]
name = "shop"
```

Puis donnez les fichiers à l'utilisateur du serveur, et retirez de la machine la clé de la CA (l'autorité de
certification du cluster) : elle signe des certificats et rien d'autre ([TLS](server.md#tls)) ; ne la remettez que pour
en signer un avec `cepheus cluster cert` :

```sh
sudo chown -R cepheus:cepheus /etc/cepheus
sudo chmod 700 /etc/cepheus
sudo mv /etc/cepheus/ca.key /root/cepheus-ca.key
```

Un token (la suite d'octets secrète qu'un programme présente pour prouver ses droits) pour chaque programme, et un avec
`--admin` pour `cepheus status`. Chacun n'est montré qu'une fois : écrivez-le dans un fichier que seul son lecteur peut
lire (`umask 077`), et donnez à chaque programme le sien :

```sh
sudo -u cepheus sh -c 'umask 077; cepheus token add shop-web --database shop=write --config /etc/cepheus/cluster.toml > /etc/cepheus/shop-web.token'
sudo -u cepheus sh -c 'umask 077; cepheus token add ops --admin --config /etc/cepheus/cluster.toml > /etc/cepheus/ops.token'
```

```text
cepheus: token shop-web added to /etc/cepheus/tokens.toml; it is shown only now
cepheus: token ops added to /etc/cepheus/tokens.toml; it is shown only now
```

Une base par client, créée pendant que le serveur sert, et supprimée avec ses fichiers (un token admin ; `CREATE
DATABASE` et `DROP DATABASE` de PostgreSQL) ; une base tenue en mémoire seulement, pour les sessions, qu'un redémarrage
vide ([les bases en mémoire](server.md#les-bases-en-mémoire-et-expire)) :

```sh
export CEPHEUS_TOKEN=$(sudo cat /etc/cepheus/ops.token)
cepheus db add tenant42 --config /etc/cepheus/cluster.toml
cepheus db add sessions --memory --config /etc/cepheus/cluster.toml
cepheus db list --config /etc/cepheus/cluster.toml
cepheus db drop tenant42 --config /etc/cepheus/cluster.toml
```

Les bases ajoutées sont gardées dans `/var/lib/cepheus/databases.toml` (le catalogue, 0600) : sauvegardez-le avec le
dossier des données, et gardez dans `cluster.toml` celles que chaque démarrage doit avoir. Une suppression est
refusée tant qu'un programme a la base ouverte (`busy`) ; `--force` en coupe ces programmes. Une replica et les
serveurs d'un cluster Raft prennent le changement de leur primary ou de leur log ([bases ajoutées et
supprimées](server.md#des-bases-ajoutées-et-supprimées-pendant-que-le-serveur-tourne)).

Un programme de cette machine n'atteint le socket que si son utilisateur est dans le groupe `cepheus` (`sudo usermod -aG cepheus
USER`) ; son token reste nécessaire ([qui peut atteindre le socket](server.md#qui-peut-atteindre-le-socket)). Les programmes
d'autres machines se connectent par TCP avec TLS, avec le `ca.pem` du cluster.

## Un service

`/etc/systemd/system/cepheus.service` :

```ini
[Unit]
Description=Cepheus database server
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
User=cepheus
Group=cepheus
ExecStart=/usr/local/bin/cepheus serve --config /etc/cepheus/cluster.toml
RuntimeDirectory=cepheus
RuntimeDirectoryMode=0750
StateDirectory=cepheus
StateDirectoryMode=0700
Restart=on-failure
TimeoutStopSec=120
LimitNOFILE=4096
MemoryMax=8G

[Install]
WantedBy=multi-user.target
```

- `Type=notify` : le serveur dit à systemd qu'il est prêt une fois chaque base ouverte et le socket à l'écoute, donc les
  services rangés après lui démarrent quand il répond ([démarrage](server.md#démarrage-arrêt-crash)).
- `RuntimeDirectory` crée `/run/cepheus` à chaque démarrage, au nom de l'utilisateur et du groupe du serveur, mode
  0750 (le serveur met son socket en 0660, pour que les programmes du groupe puissent se connecter) ;
  `StateDirectory` crée `/var/lib/cepheus` s'il manque, au nom de l'utilisateur du serveur, 0700 (un répertoire de
  données où d'autres peuvent entrer est mis en 0700 par le serveur à son démarrage, et son log le dit).
- `Restart=on-failure` : après un kill (le processus tué par un signal), un crash, ou la sortie qui suit un disque en
  échec ([G10](guarantees.md#g10-arrêt-sur-une-erreur-du-disque)), systemd redémarre le serveur, et la recovery (la remise en
  état de chaque base à l'ouverture, en relisant son journal) décide de ce qui est durable. Un arrêt propre
  (`systemctl stop`, SIGTERM) n'est pas suivi d'un redémarrage.
- `TimeoutStopSec` : un arrêt attend les écritures en cours et un merge (la fusion des fichiers triés d'une base) en
  route, puis ferme chaque base ; laissez-lui le temps plutôt que de laisser systemd le tuer (un kill est sans danger,
  mais le démarrage suivant fait alors une recovery).
- `LimitNOFILE` à côté de `max_connections` (512 par défaut) : une connexion tient un descriptor (le numéro par lequel un
  processus désigne un fichier ou un socket ouvert), et les fichiers des bases aussi ([cluster.toml](server.md#clustertoml)) ;
  montez les deux ensemble.
- `MemoryMax` au-dessus du `cache` de `cluster.toml` et des changements depuis le dernier merge
  ([mémoire](operations.md#la-mémoire)), et au-dessus de ce que tiennent les bases en mémoire
  (`database.NAME.memory_bytes`).

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now cepheus
journalctl -u cepheus -n 1 -o cat
```

```text
cepheus: ready in 23.9 ms: shop at group 1; socket /run/cepheus/.s.cepheus.7400, tcp 0.0.0.0:7400; 4 I/O domains, at most 512 connections; server cph-s-9fa7ee8710147141, cluster cph-c-59f1eb5ca605aacd
```

## Les sauvegardes

`cepheus backup` copie chaque base du serveur pendant qu'il sert, dans un dossier nommé par la date
([commandes](server.md#les-commandes)). Elle ne demande ni arrêt ni token (le jeton secret d'un programme) : lancez-la
sous l'utilisateur du serveur, qui lit le dossier des données. Pour chaque base, dans l'ordre qui garde une copie
cohérente pendant que le serveur écrit ([sauvegarde et restauration](operations.md#sauvegarde-et-restauration)) : son
id et son historique de promotions ; ses runs (les copies triées de son état, dans des fichiers), chacun ouvert avant
qu'on liste le journal (le fichier où la base ne fait qu'ajouter ses écritures ; un merge, la fusion de runs, qui en
retire un pendant ce temps le laisse lisible par son descripteur) ; ses segments (les fichiers successifs du journal),
dans l'ordre de leurs noms ; son [vault](vault.md) (le coffre de ses fichiers), après le journal, pour que chaque
fichier que ses faits citent soit dans la copie. Puis chaque copie est vérifiée comme
[`cepheus verify`](operations.md#la-vérification-scrubbing) vérifie une base (chaque frame du journal, c'est-à-dire
chaque bloc écrit d'un seul tenant et vérifié par ses CRC ; chaque page des runs ; les enregistrements du vault),
arrêtée après sa dernière frame entière (la frame en cours d'écriture au moment de la copie est laissée de côté ; une
frame écrite entière qui ne se vérifie pas est un dommage, jamais laissée de côté en silence), forcée sur le disque, et
marquée fermée. Les copies sont faites dans `DEST/DATE.partial`, renommé `DEST/DATE` seulement quand toutes sont
entières et forcées : un dossier daté est toujours entier ; une sauvegarde tuée en route laisse son dossier
`.partial`, que la sauvegarde suivante retire (ce nom seul, à cet utilisateur : rien d'autre dans DEST n'est jamais
retiré). DEST appartient à l'utilisateur du serveur : un dossier où d'autres utilisateurs peuvent écrire est refusé.

Une copie tient chaque groupe (une écriture, appliquée tout entière ou pas du tout) confirmé avant le début de la
copie de son journal, y compris ceux du commit buffer (le journal commun du serveur, où les écritures de plusieurs
bases partagent un seul fsync, l'appel système qui attend que les octets soient vraiment sur le disque : ils sont dans
le cache de pages du journal), et jamais un groupe déchiré. Elle laisse de côté `lock`, `shared` et `sessions`, et
s'ouvre comme une base à part entière. Prise sur une [replica](server.md#les-sauvegardes-depuis-la-replica) (une
copie de la base tenue à jour sur une autre machine), elle ne coûte rien au primary (le serveur qui reçoit les
écritures) et tient les groupes que tenait la replica : avec un primary et une replica, sauvegardez la replica.
Son vault tient chaque fichier que nomment ses groupes (elle les tire avant de les appliquer : [le
serveur](server.md#les-fichiers-du-vault-sur-une-replica)), si bien que sa sauvegarde tient les octets des fichiers avec
les faits qui les citent ; gardez `vault.key` (celui du primary, copié sur la replica) à part. Les bases sont celles
que nomment `cluster.toml` et le catalogue `DATA/databases.toml` (ajoutées pendant que le serveur tournait, moins
celles supprimées) ; une base en mémoire n'a rien à copier et est laissée de côté ; copiez `databases.toml` avec les
sauvegardes.

```sh
sudo -u cepheus cepheus backup --config /etc/cepheus/cluster.toml /backup/cepheus
```

```text
shop: group 4954, 2.5 MB (journal 0.7 MB, runs 1.9 MB), 0.50 s
/backup/cepheus/2026-11-24T224915 (1.15 s)
```

Une ligne par base (le groupe que tient sa copie, sa taille et son temps), puis le dossier. Prise ici pendant qu'un
programme écrivait 200 groupes par seconde : le serveur était au groupe 4947 quand la sauvegarde a commencé, et la
copie tient le groupe 4954. Le code de sortie : 0, fait ; 1, une copie a un dommage, nommé sur ses lignes (le dossier
est gardé sous `DEST/DATE.damaged` pour qu'on le regarde : vérifiez la base en service une fois son serveur arrêté, et
gardez les sauvegardes d'avant) ; 2, refusée ou échouée (une autre sauvegarde écrit dans DEST, un DEST où d'autres
utilisateurs peuvent écrire, une base dont le serveur s'est arrêté brutalement et doit d'abord la reprendre, un disque
plein), et rien n'est nommé `DEST/DATE`.
`cepheus backup --help` dit la même chose.

Chaque nuit à 3 h, sous l'utilisateur du serveur, avec `/etc/systemd/system/cepheus-backup.service` :

```ini
[Unit]
Description=Copy the Cepheus databases

[Service]
Type=oneshot
User=cepheus
Group=cepheus
ExecStart=/usr/local/bin/cepheus backup --config /etc/cepheus/cluster.toml /backup/cepheus
```

et `/etc/systemd/system/cepheus-backup.timer` (`Persistent` : une nuit où la machine était éteinte est rattrapée à son
démarrage) :

```ini
[Unit]
Description=Copy the Cepheus databases every night

[Timer]
OnCalendar=*-*-* 03:00:00
Persistent=true

[Install]
WantedBy=timers.target
```

```sh
sudo install -d -o cepheus -g cepheus -m 700 /backup/cepheus
sudo systemctl daemon-reload
sudo systemctl enable --now cepheus-backup.timer
sudo systemctl start cepheus-backup
journalctl -u cepheus-backup -n 2 -o cat
```

Une sauvegarde échouée est une unité en échec (`systemctl --failed`, le code de sortie dans le journal système) :
surveillez-la comme le serveur. Copiez le dossier de chaque nuit sur une autre machine
(`rsync -a /backup/cepheus/ backup-host:cepheus/`) : une copie sur le même disque ne survit pas au disque. Et gardez
à part, une fois, une copie de `/etc/cepheus/vault.key` : les fichiers du vault sont scellés par elle, elle n'est
jamais dans les données, et une sauvegarde d'un vault n'ouvre aucun fichier sans elle ([le vault](vault.md)). Rien ne
retire les anciennes sauvegardes : retirez-les vous-même
(`find /backup/cepheus -maxdepth 1 -name '20*' -mtime +30 -exec rm -r {} +` garde un mois). Le temps d'une
sauvegarde et d'une restauration à 10 M de faits, à côté de `pg_basebackup` de PostgreSQL et de `.backup` de SQLite :
[mesures](benchmarks.md#la-sauvegarde-et-la-restauration-2026-11-24-à-10-millions-de-faits).

### L'exercice de restauration

Une sauvegarde qu'on n'a jamais restaurée n'est pas une sauvegarde. Restaurez la plus récente une fois par mois et
avant chaque mise à jour :

```sh
mkdir -p ~/drill
cepheus restore /backup/cepheus/2026-11-24T224915/shop ~/drill/shop
```

```text
copied: journal 0.7 MB, runs 1.9 MB
group 4954: written 2026-11-24 22:49:15, through the token app
/home/you/drill/shop: restored from /backup/cepheus/2026-11-24T224915/shop at group 4954; its next writes open epoch 2 from group 4955 (0.69 s)
```

`cepheus restore` copie la sauvegarde dans `DIR.restoring`, l'ouvre comme un serveur ouvre une base (chaque run
vérifié, les groupes d'après le run le plus récent rejoués), vérifie chaque frame et chaque page, et seulement alors la
renomme `DIR` : une restauration qui échoue, ou qu'on tue, ne laisse pas de demi-base derrière elle (la restauration
suivante retire ce qu'elle a laissé). Elle refuse un dossier qui tient une base (`--replace` met d'abord celle-ci de
côté, sans jamais la retirer, même une base qui a crashé) ou qu'un serveur en marche tient, et un dossier à côté d'un
commit buffer qu'a laissé l'arrêt pas propre d'un serveur quand il tient des frames de cette base
([sauvegarde et restauration](operations.md#sauvegarde-et-restauration)). La dernière ligne nomme le groupe atteint ; celle
d'avant, quand et par quel token il a été écrit. L'exercice réussit quand la restauration finit avec le code 0 à un
groupe au moins égal à celui que montrait le serveur en service quand la sauvegarde a commencé ; une sauvegarde qui ne
se restaure pas nomme son dommage (code 1) : restaurez alors celle de la nuit d'avant. La restauration ouvre la copie
dans son propre processus, donc l'exercice peut se faire sur la machine du serveur en service ; seul le fait de
*servir* la copie y est refusé tant que ce serveur tourne, puisque la copie est l'une de ses bases
(`/dev/shm/cepheus-ID.visible is held by another server`).

Pour y essayer les programmes, servez-la sur un serveur à part (port 7500, pour qu'il ne réponde jamais aux programmes
en service) :

```sh
cepheus cluster init drill --dir ~/drill/etc
mkdir ~/drill/etc/data && mv ~/drill/shop ~/drill/etc/data/shop
sed -i 's/127.0.0.1:7400/127.0.0.1:7500/; s/^name = "main"/name = "shop"/' ~/drill/etc/cluster.toml
cepheus serve --config ~/drill/etc/cluster.toml
```

### Restaurer jusqu'à un groupe : défaire une mauvaise écriture

Le journal garde chaque groupe, donc une restauration peut s'arrêter juste avant celui qui a fait le mal, comme la
restauration à un instant donné de PostgreSQL (point-in-time recovery) arrête le rejeu de son WAL (son journal) à une
cible. `--to-group N` restaure jusqu'au groupe N ; `--to-time T`, jusqu'au dernier groupe écrit à T ou avant
(`2026-11-24T14:05`, ou `14:05:30`, à l'heure locale de la machine, ou en UTC avec un `Z` final ; exactement ces
chiffres et un jour du calendrier : `2026-02-31` ou `14:05:60` est refusé, jamais déplacé vers une autre heure). Le reçu d'une
écriture nomme son groupe (`Group` en Cesia, `receipt.group` en OCaml), et la restauration affiche l'heure et le token
du groupe atteint : restaurez d'abord dans un dossier d'essai, et regardez.

```sh
cepheus restore /backup/cepheus/2026-11-24T224915/shop ~/drill/shop --to-group 4800 --replace
```

```text
copied: journal 0.7 MB, runs 1.9 MB
group 4800: written 2026-11-24 22:49:15, through the token app
/home/you/drill/shop: restored from /backup/cepheus/2026-11-24T224915/shop at group 4800; its next writes open epoch 2 from group 4801 (0.81 s)
the database that was there is kept in /home/you/drill/shop.before-restore-2026-11-24T224935: remove it once the restore is checked
```

En production, le serveur arrêté d'abord :

```sh
sudo systemctl stop cepheus
sudo -u cepheus cepheus restore /backup/cepheus/2026-11-24T224915/shop /var/lib/cepheus/shop --to-group 4800 --replace
sudo systemctl start cepheus
```

Comment : les runs des groupes jusqu'à N sont copiés (un run plus récent tiendrait le futur), les segments jusqu'à N,
et la frame qui tient N, quand des groupes plus récents la partagent, est réécrite sans eux ; l'ouverture rejoue les
groupes depuis le run gardé le plus récent jusqu'à N. Une restauration à un groupe ancien rejoue donc le journal depuis
le dernier run d'avant lui, comme PostgreSQL rejoue son WAL depuis sa sauvegarde de base. Les écritures d'après N ne
sont pas perdues : la base mise de côté les tient (c'est une base arrêtée : `cepheus restore` restaure aussi depuis
elle).

**Les epochs.** Une base restaurée écrit ses groupes suivants dans une nouvelle epoch (une époque de son historique),
au-dessus de chaque epoch que connaissaient son historique et la base qu'elle remplace
([les epochs](server.md#la-promotion-à-la-main)), comme la restauration à un instant donné de PostgreSQL commence une
nouvelle timeline (sa lignée d'historique) : les groupes d'après N
qu'une replica (ou la copie locale d'un programme) tient encore sont de l'ancien historique, et une replica qui les
tient est refusée comme divergente plutôt que suivie comme s'ils étaient de cette base. Refaites-la depuis le primary
restauré (`cepheus replicate`). Quand le disque d'un primary est perdu et qu'une replica tourne, promouvez la replica
(`cepheus promote`) plutôt que de restaurer : elle tient chaque groupe qu'elle a reçu, plus que la sauvegarde de la
nuit. Un cluster Raft (trois serveurs qui élisent un chef) ne se restaure pas encore jusqu'à un groupe : restaurez
dans un serveur seul.

### Du script à la commande

Avant le 2026-11-24, cette page donnait un script shell, `cepheus-backup DATA DEST`, qui copie les mêmes fichiers dans
le même ordre. Il marche toujours, et ses copies se restaurent avec `cepheus restore` (une fin déchirée, si la copie en
a une, est coupée par l'ouverture, comme après un crash). `cepheus backup` fait plus : il vérifie chaque copie, la
coupe à sa dernière frame entière, la force sur le disque, ne nomme le dossier qu'une fois entier, copie le vault,
refuse une deuxième sauvegarde dans le même dossier, et échoue par son code de sortie au lieu de laisser un dossier
peut-être à moitié fait. Pour passer à la commande, changez la ligne `ExecStart` du service comme plus haut et retirez
`/usr/local/bin/cepheus-backup`. Le script, tel qu'il était :

```sh
#!/bin/sh
# cepheus-backup DATA DEST: a copy of every database of the data folder DATA, taken while the server runs, in
# DEST/<date>/<database>. Prints the folder it made.
set -eu
data=$1
dest=$2/$(date +%Y-%m-%dT%H%M%S)
for db in "$data"/*/; do
  [ -f "$db/cepheus" ] || continue
  out=$dest/$(basename "$db")
  mkdir -p "$out/snapshots" "$out/journal"
  # 1. the database's id, and its history of promotions if it has one (a replica's: server.md, "A replica")
  cp "$db/cepheus" "$out/"
  if [ -f "$db/epochs" ]; then cp "$db/epochs" "$out/"; fi
  # 2. the runs, before the segments; a merge may remove one meanwhile: only a run still there must copy
  for f in "$db"/snapshots/*.run; do
    [ -e "$f" ] || continue
    cp "$f" "$out/snapshots/" || [ ! -e "$f" ]
  done
  # 3. the segments, in the order of their names
  for f in "$db"/journal/*.seg; do
    cp "$f" "$out/journal/"
  done
done
echo "$dest"
```

## Ce qu'il faut surveiller

`cepheus status` affiche un `key: value` par ligne. Interrogez-le sous l'utilisateur du serveur, qui peut lire le token
admin, chaque minute par exemple, et gardez les lignes avec leur heure :

```sh
sudo -u cepheus sh -c 'CEPHEUS_TOKEN=$(cat /etc/cepheus/ops.token) cepheus status --config /etc/cepheus/cluster.toml'
```

Le serveur d'une boutique, 14 s après son démarrage sur 100 000 factures : 18 000 questions sur les factures d'un
client, 70 écritures de 1 000 factures, un import de 300 000 en un groupe, 500 écritures simples, puis quatre
questions qui lisent beaucoup (une vraie exécution de la version que décrit ce livre) :

```text
server: cph-s-9fa7ee8710147141
cluster: cph-c-59f1eb5ca605aacd
uptime_ms: 14195
connections: 1
requests: 18580
gc_minor: 4040
gc_major: 41
stopping: false
questions.timed_out: 1
questions.cancelled: 0
questions.helpers: 0
domains: 8
domains.cap: 128
commit_buffer.rounds: 0
commit_buffer.frames: 0
commit_buffer.alone: 570
role: primary
disk.free_bytes: 3799736320
disk.size_bytes: 240065183744
slow_ms: 200
latency_window_s: 60
cache.capacity_bytes: 4294967296
cache.resident_bytes: 1835008
cache.hits: 291
cache.misses: 217
database.shop.group: 673
database.shop.facts: 1410532
database.shop.resent: 0
database.shop.followers: 0
database.shop.frames: 571
database.shop.follow_ns_a_frame: 1977
database.shop.visible: 573
database.shop.watches: 0
database.shop.epoch: 1
database.shop.journal_bytes: 1808294
database.shop.runs_bytes: 6735456
database.shop.merges: 1
database.shop.merge_us_sum: 207384
database.shop.merge_bytes: 2678640
database.shop.questions: 18004
database.shop.questions_slow: 4
database.shop.question_us_sum: 6640904
database.shop.question_us_p50: 8
database.shop.question_us_p99: 17
database.shop.question_us_max: 2357964
database.shop.question_samples: 18004
database.shop.writes: 571
database.shop.writes_slow: 1
database.shop.write_us_sum: 3708511
database.shop.write_us_p50: 3135
database.shop.write_us_p99: 26623
database.shop.write_us_max: 624869
database.shop.write_samples: 571
```

| ligne | ce que c'est | à surveiller |
|---|---|---|
| `server`, `cluster` | l'id du serveur (créé à son premier démarrage, gardé dans `DATA/cepheus.server`) et celui du cluster | un changement : un autre serveur, ou un autre dossier de données |
| `uptime_ms` | les millisecondes depuis le démarrage | plus bas qu'à la dernière interrogation : le serveur a redémarré ; lisez le log |
| `connections` | les connexions ouvertes en ce moment, celles des lecteurs locaux comprises | près de `max_connections` : les nouvelles sont refusées, et le log le dit |
| `requests` | les requêtes répondues depuis le démarrage | un rythme qui baisse alors que des programmes tournent |
| `gc_minor`, `gc_major` | les collections du runtime OCaml jusqu'ici (les passages du garbage collector, qui reprend la mémoire inutilisée) | à côté de la mémoire du processus : un rythme qui ne cesse de croître |
| `stopping` | un arrêt est en cours | `true` en dehors d'un arrêt prévu |
| `questions.timed_out`, `questions.cancelled` | les questions finies par leur temps (`question_timeout`, ou celui, plus court, d'un programme), et parce que leur programme a fermé sa connexion, depuis le démarrage | un rythme qui croît : des questions trop larges pour leur temps (voyez quels programmes les posent), ou des programmes qui abandonnent |
| `questions.helpers` | les domains qui aident de grandes questions en ce moment (garés une seconde après leur dernière) | toujours à sa borne (les cœurs moins un) pendant que des questions attendent : les cœurs de la machine sont la limite |
| `domains`, `domains.cap` | les domains que tient le serveur en ce moment (les siens, ceux des writers de ses bases, de ses connexions, des helpers des questions), et le plafond du runtime (`OCAMLRUNPARAM=d=N`, 128 par défaut) | `domains` près du plafond : les merges et les questions tournent alors sur moins de domains ([limites](limits.md#les-fichiers-et-la-plateforme)) |
| `commit_buffer.rounds`, `.frames`, `.alone` | les fsyncs du buffer, les frames qu'ils ont rendues durables, les frames forcées dans leur propre journal (une base écrite seule) | `.frames` / `.rounds` : les frames partagées par un seul fsync ([commit buffer](server.md#plusieurs-bases-un-seul-fsync--le-commit-buffer)) |
| `role` | `primary` ; `replica of PEER` sur une replica, avec les lignes `replica.*` de chaque base ; `primary (promoted from PEER)` après un `cepheus promote` ([ce que sert une replica](server.md#ce-que-sert-une-replica)) | un changement que vous n'avez pas fait (un `cepheus promote`) |
| `database.NAME.replica.files_copied`, `.files_skipped`, `.files` | sur une replica : les records du vault tirés du primary, les fichiers qu'il n'a pas pu donner (manquants ou abîmés chez lui, ou effacés), et, tant que les fichiers attendent, pourquoi ([les fichiers du vault sur une replica](server.md#les-fichiers-du-vault-sur-une-replica)) | `.files` présent : copiez le `vault.key` du primary à côté du `cluster.toml` de la replica (0600) ; `.files_skipped` qui monte : `cepheus verify` sur le primary |
| `database.NAME.group` | son groupe durable le plus récent | immobile alors que des programmes écrivent : leurs écritures échouent ; lisez leurs erreurs et le log |
| `database.NAME.facts` | les faits de son état le plus récent | la croissance, pour le disque et la mémoire |
| `database.NAME.memory`, `.memory_bytes`, `.expiring` | une base en mémoire ([les bases en mémoire](server.md#les-bases-en-mémoire-et-expire)) : les octets que tiennent ses runs et son journal en mémoire, et ses choses qui ont une durée de vie | `.memory_bytes` à côté de la mémoire de la machine ; `.expiring` qui ne fait que monter : le balayage ne suit pas, ou les durées sont trop longues |
| `database.NAME.resent` | les écritures répondues de nouveau depuis la table des sessions : envoyées de nouveau après une connexion coupée, appliquées une seule fois ([G14](server.md#écritures-appliquées-une-seule-fois-les-sessions-g14)) | une hausse régulière : des connexions se coupent (le réseau, `idle_timeout`, des redémarrages) |
| `database.NAME.followers` | les programmes de cette machine qui lisent dans leur propre mémoire ([lectures locales](server.md#lectures-locales-g15)) | moins que les programmes qui devraient le faire |
| `database.NAME.frames`, `.follow_ns_a_frame` | les frames publiées, et le temps moyen du serveur par frame pour les publier aux lecteurs locaux, en nanosecondes | un temps qui grandit avec `followers` |
| `database.NAME.visible` | le numéro de visibilité que partagent les lecteurs locaux (G15) | il avance avec les frames |
| `database.NAME.watches` | les questions vivantes (tenues à jour) ouvertes ([Watch](cesia.md#watch--les-questions-vivantes)) | plus que les écrans ouverts |
| `database.NAME.epoch` | l'epoch de la base (son époque : un numéro qui compte ses primaries) : 1, et un de plus à chaque promotion d'une replica ([ce que sert une replica](server.md#ce-que-sert-une-replica)) et à chaque restauration ([restaurer jusqu'à un groupe](#restaurer-jusquà-un-groupe--défaire-une-mauvaise-écriture)) | un changement que vous n'avez pas fait |
| `slow_ms`, `latency_window_s` | `[log] slow_ms` de `cluster.toml` (0 : aucune ligne), et la fenêtre des percentiles ci-dessous : les 60 dernières secondes (six tranches de 10 s, l'actuelle et les cinq d'avant : entre 50 et 60 s de valeurs) | |
| `cache.capacity_bytes`, `.resident_bytes` | la place du cache de pages (`[storage] cache`) et les pages qu'il tient en ce moment, toutes bases ensemble | `resident` à la place pendant que `misses` monte : le cache est trop petit pour ce que lisent les questions |
| `cache.hits`, `cache.misses` | depuis le démarrage : les lectures d'une page en mémoire que la politique du cache a comptées (un hit, une page trouvée), et les pages lues sur le disque (un miss, chacune vérifiée par son CRC). Une page relue sans cesse pendant que la politique ne l'a pas regardée de nouveau compte une fois : la lecture d'une telle page est une lecture de tableau, comptée nulle part, donc `hits` n'est pas chaque lecture, et leur rapport est celui des lectures que la politique a vues ([le cache](theory.md)) | un rythme de `misses` qui croît alors que les questions restent les mêmes |
| `disk.free_bytes`, `.size_bytes` | le système de fichiers du dossier des données : les octets libres pour l'utilisateur du serveur (le `f_bavail` de statvfs), et sa taille | sous les `runs_bytes` de la plus grande base plus un jour de journal : un merge complet tient ses runs en double pendant qu'il tourne ([espace disque](operations.md#lespace-disque-et-les-merges)) |
| `database.NAME.journal_bytes`, `.runs_bytes` | les octets des segments de son journal et de ses runs, lus sur le disque à chaque status (un stat par fichier) | le journal grandit pour toujours ; les runs à peu près une fois les données |
| `database.NAME.merges`, `.merge_us_sum`, `.merge_bytes` | depuis le démarrage : les merges installés, leur temps ensemble en microsecondes (celui d'un merge en arrière-plan, de son début à son rattrapage), et les octets des runs qu'ils ont écrits | un temps moyen par merge qui ne cesse de grandir à `merge_bytes` égal par merge : le disque |
| `database.NAME.questions`, `.questions_slow`, `.question_us_sum` | depuis le démarrage : les questions répondues au serveur (un Find, la première réponse d'un watch ; pas les lectures locales d'un programme), celles qui ont pris `slow_ms` ou plus, et leur temps ensemble, en microsecondes | un rythme de `questions_slow` : leurs lignes du log disent lesquelles ([les questions lentes](#les-questions-et-les-écritures-lentes)) |
| `database.NAME.question_us_p50`, `_p99`, `_max`, `.question_samples` | sur la fenêtre : le temps au serveur en microsecondes, de la requête lue à la réponse codée, de la question médiane (p50 : la moitié des questions ont pris moins), du 99e percentile (p99 : 99 sur 100 ont pris moins) et de la plus lente, à 1/32 près au-dessus (3,1 %) ; et combien de questions tient la fenêtre (0 : les temps valent 0) | un p99 qui grandit alors que `question_samples` reste le même : des questions qui lisent plus, ou une machine qui a moins |
| `database.NAME.writes`, `.writes_slow`, `.write_us_sum`, `.write_us_p50`, `_p99`, `_max`, `.write_samples` | la même chose pour les écritures, de la requête lue à la réponse codée une fois son groupe durable : l'attente du writer, le fsync et le commit buffer y sont (une écriture répondue de nouveau depuis la table de sa session, ou refusée avant le writer, n'est pas comptée) | un p99 qui grandit : les fsyncs du disque (comparez `commit_buffer.frames` / `.rounds`), la bascule d'un merge, ou de grands groupes |

À côté, le disque : un merge complet tient en double les runs de la base pendant qu'il tourne, et le journal garde
chaque groupe pour toujours, donc gardez libre au moins la taille des runs de la plus grande base, et surveillez la
croissance du journal ([espace disque](operations.md#lespace-disque-et-les-merges)). Et le log, `journalctl -u cepheus` :
chaque ligne commence par `cepheus:`, et celles-ci demandent un coup d'œil
([toutes les lignes](errors.md#les-lignes-sur-la-sortie-derreur)) :

| ligne | que faire |
|---|---|
| `N connections refused so far: the limit of M is reached (max_connections)` | montez `max_connections` et `LimitNOFILE`, ou trouvez le programme qui laisse fuir des connexions |
| `accept: out of file descriptors or memory (raise LimitNOFILE, or lower max_connections)` | ce qu'elle dit |
| `background merge failed`, `a merge could not be installed`, `a merge could not catch up` | le disque : la place, les erreurs dans le log du système ; la base continue avec ses anciens runs |
| `database NAME: the sessions could not be saved` | le disque ; le démarrage suivant lit une plus grande part du journal |
| `FILE not reloaded: MSG` | `tokens.toml` est mal formé : le serveur garde les tokens qu'il avait |
| `database NAME stopped: MSG`, avant une sortie | un disque en échec : voir [après un crash](#après-un-crash-ou-une-coupure-de-courant) |
| `slow question: ...`, `slow write: ...` | ci-dessous |

### Les questions et les écritures lentes

Une question ou une écriture qui prend `[log] slow_ms` ou plus (200 ms par défaut ; 0 : aucune) reçoit une ligne ;
celles du serveur ci-dessus :

```text
cepheus: slow question: database shop, token shop-web, 2092.8 ms, 36761990 candidates, 1 row, ok: find group count where [x0 invoice/client ?] [x1 invoice/status ?]
cepheus: slow question: database shop, token shop-web, 1722.7 ms, 37074621 candidates, 20 rows, ok: find give x0 x1 where [x0 invoice/status ?] [x0 invoice/client x2] [x1 invoice/client x2] sort column 1 desc limit 20
cepheus: slow question: database shop, token shop-web, 2358.0 ms, 36761990 candidates, ok: watch group count where [x0 invoice/client ?] [x1 invoice/status ?]
cepheus: slow question: database shop, token shop-web, 303.0 ms, 20111134 candidates, 0 rows, timeout: find group count where [x0 invoice/status ?] [x1 invoice/status ?] [x2 invoice/status ?]
cepheus: slow write: database shop, token shop-web, 624.9 ms, group 173, ok: 900000 operations (900000 adds) of invoice/status, invoice/total, invoice/client
```

- **Ce qu'elle tient** : la base, le nom du token (jamais le token), le temps au serveur (de la requête lue à la
  réponse codée ; pour une écriture, une fois son groupe durable), et l'issue : `ok`, ou le code de son erreur
  (`timeout`, `cancelled` quand son programme a fermé sa connexion, `too_large`, `invalid`, `conflict`...), jamais le
  message de l'erreur, qui peut citer une valeur. Une question dit ensuite ses candidats (le compte que compte son
  budget de travail : [limites](limits.md#les-questions)), ses lignes (celles d'un Find ; la première réponse d'un watch
  n'en donne pas ici) et sa **forme** : son select, ses patterns avec le nom de leurs propriétés, ses variables `x0`,
  `x1`..., ses conditions et son ordre, chaque constante écrite `?` (une chose, une valeur, les bornes d'un intervalle,
  un préfixe, la ligne d'un `After` ; les valeurs d'un `In` comptées, un `Limit` donné : la taille d'une page, pas une
  valeur des données). Une écriture dit ses opérations par sorte, les propriétés qu'elle nomme (les 8 premières ;
  « and others » au-delà) et son groupe.
- **Aucune valeur des données, aucun token** : le nom d'une propriété est celui du schéma, échappé comme chaque nom du
  log (un octet hors de l'ASCII imprimable écrit `\ddd`), et une ligne est coupée à 2 000 octets. Le log peut donc
  aller là où les données ne peuvent pas (un service de logs), et un token qui peut lire n'y fait rien fuir.
  `test/server_observe.ml` pose des questions lentes et écrit des valeurs à lui, puis cherche chacune dans le log :
  aucune n'est trouvée.
- **Au plus 10 lignes par seconde** : la ligne écrite suivante dit combien ont été laissées de côté (`(and N slow
  questions or writes not written since the line before)`), et `questions_slow` et `writes_slow` les comptent toutes.
  Une machine lente pour tout écrit 10 lignes par seconde, pas une par question.
- **Comment la lire** : beaucoup de candidats pour peu de lignes, c'est une question qui lit beaucoup pour garder peu :
  un pattern plus sélectif d'abord (une constante), un intervalle, ou une page avec `Sort` et `Limit` sur le chemin de
  l'index. Des candidats proches des lignes, et un long temps, c'est une machine occupée (les cœurs, le disque :
  `cache.misses`). Une écriture lente de peu d'opérations est une attente : le fsync (`write_us_p99`), la bascule d'un
  merge, ou un grand groupe devant elle dans le writer.

### Avec Prometheus

`cepheus status --format prometheus` affiche les mêmes nombres dans le format texte d'exposition de Prometheus,
version 0.0.4 (prometheus.io/docs/instrumenting/exposition_formats/ ; Prometheus est l'outil de surveillance qui
relève ces nombres et en garde l'historique) : une famille par clé, en unités de base (secondes, octets), celles
d'une base avec le label `database` (une étiquette qui nomme), celles d'une replica ou d'un pair Raft avec `peer` ;
les temps des questions et des écritures en summaries (un summary : des quantiles sur la fenêtre, ici 0,5, 0,99 et 1,
le maximum, NaN quand elle est vide ; `_sum` et `_count` depuis le démarrage, comme ceux d'un summary) ; les ids et le
rôle en labels d'une valeur 1, et aucun autre texte (le message d'une erreur est laissé de côté). Elle lit le
serveur par sa socket avec le token admin, comme `cepheus status`, donc le serveur n'ouvre aucun port HTTP : une
seule écoute, une seule façon d'entrer. Pour le textfile collector de node_exporter (l'agent de Prometheus qui lit
des fichiers `.prom` d'un dossier), depuis un timer ou cron chaque minute (écrire à côté, puis renommer, pour que le
collector ne lise jamais un demi-fichier) :

```sh
#!/bin/sh
# /usr/local/bin/cepheus-metrics: cepheus status for node_exporter (--collector.textfile.directory=/var/lib/node_exporter)
set -eu
out=/var/lib/node_exporter/cepheus.prom
CEPHEUS_TOKEN=$(cat /etc/cepheus/ops.token) cepheus status --format prometheus --config /etc/cepheus/cluster.toml > "$out.tmp"
mv "$out.tmp" "$out"
```

```text
# HELP cepheus_database_question_seconds Time of a question at the server, from its request to its reply
# TYPE cepheus_database_question_seconds summary
cepheus_database_question_seconds_count{database="shop"} 18004
cepheus_database_question_seconds_sum{database="shop"} 6.640904
cepheus_database_question_seconds{database="shop",quantile="0.5"} 0.000008
cepheus_database_question_seconds{database="shop",quantile="0.99"} 0.000017
cepheus_database_question_seconds{database="shop",quantile="1"} 2.357964
# HELP cepheus_database_writes_slow_total Writes that took the slow time or more
# TYPE cepheus_database_writes_slow_total counter
cepheus_database_writes_slow_total{database="shop"} 1
```

Des alertes utiles : `rate(cepheus_database_questions_slow_total[5m]) > 0`, un
`cepheus_database_write_seconds{quantile="0.99"}` au-dessus du fsync habituel du disque, `cepheus_disk_free_bytes`
sous le plus grand `cepheus_database_runs_bytes`, et `time() - node_textfile_mtime_seconds{file="cepheus.prom"}`
au-dessus de quelques minutes (le cron s'est arrêté, ou le serveur ne répond pas).

### Ce que coûte le chronométrage

Chaque question et chaque écriture est chronométrée au serveur par deux lectures de l'horloge monotone
(`clock_gettime` par le vDSO, la petite bibliothèque que le noyau place dans chaque processus pour lire l'heure sans
appel système : 17 ns seule sur [la machine des benchmarks](benchmarks.md)) et une inscription dans trois cache lines
(les blocs de 64 octets que le processeur lit d'un coup) des tranches de son domain (4 ns). Le début est la lecture que
la connexion fait de toute façon après l'arrivée de ses octets, pour sa limite d'inactivité, et la fin donne à cette
limite sa dernière requête : un programme qui attend chaque réponse ne fait pas lire l'horloge au serveur plus souvent
qu'avant. Mesuré avec les compteurs du processeur (`perf_event_open`, espace utilisateur : les instructions du thread
qui sert, les cycles de tout le serveur), deux serveurs lancés à la fois, chacun sur une base de 100 000 choses
(échangées à chaque tour), leurs salves demandées dans l'ordre ABBA, 21 tours, les serveurs sur un cœur et le client
sur un autre :

| une question ponctuelle (une valeur unique) | instructions | cycles |
|---|---|---|
| une à la fois (chaque réponse attendue) | +215 par question, +0,85 % (25 220 avant, à chaque tour) | pas mesurable : ±15 % d'un tour à l'autre (le réveil du thread) |
| 32 en vol | +86 par question (médiane), moyenne géométrique +0,9 % (95 % : de 0,1 à 1,75 %) | +4,1 % (95 % : de 2,5 à 5,7 %) |

Avec 32 en vol, les questions lues ensemble ont besoin chacune d'une lecture de l'horloge à leur fin, au milieu de
leurs lectures de la mémoire, que cette lecture attend (le vDSO ordonne sa lecture du TSC, le compteur de cycles du
processeur) : environ 2,5 % des 4,1 % (le même serveur sans ses lectures d'horloge ni son inscription : +1,6 %,
intervalle de -0,04 à 3,3 %). Un témoin au même code (une fonction ajoutée, jamais appelée) donne 1,0014 (de 0,987 à
1,016) : le plancher de la méthode. Une écriture attend son fsync, environ 4 ms sur ce disque : son chronométrage s'y
perd (B/A 0,96, intervalle de 0,94 à 1,17). `cepheus status` coûte un readdir et un stat par fichier de chaque base,
un statvfs et une copie des tranches, sans tenir aucun verrou du serveur.

### À côté des géants

- **PostgreSQL** écrit dans son log une instruction qui a pris au moins `log_min_duration_statement` (« Causes the
  duration of each completed statement to be logged if the statement ran for at least the specified amount of
  time », désactivé par défaut), son texte avec ses valeurs, ce qui peut mettre des données personnelles dans le log ;
  Cepheus écrit la forme, jamais les valeurs. `pg_stat_statements`, un module contrib chargé par
  `shared_preload_libraries`, garde la forme de chaque instruction (ses constantes remplacées) avec ses appels, son
  temps total et moyen, ses lignes et ses blocs : mieux que Cepheus, qui ne garde pas de table des formes, seulement
  les lignes des lentes et un histogramme par base. Ses statistiques sont des vues SQL (`pg_stat_database`,
  `pg_stat_bgwriter`...), lues par un exporter à part ; son `blks_hit` compte chaque lecture d'un buffer, là où
  `cache.hits` de Cepheus compte celles de la politique. Son `auto_explain` écrit aussi le plan d'une instruction lente ;
  Cepheus n'écrit aucun plan. Aucun des deux n'a de percentiles : pg_stat_statements a la moyenne, le minimum, le
  maximum et l'écart type.
- **Le coût du chronométrage lui-même** : PostgreSQL laisse `track_io_timing` désactivé par défaut (« as it will
  repeatedly query the operating system for the current time, which may cause significant overhead on some
  platforms ») et fournit `pg_test_timing` pour mesurer cette horloge ; `pg_stat_statements` lit l'horloge autour de
  chaque instruction, comme Cepheus autour de chaque question.
- **SQLite** n'a rien de cela : un programme chronomètre ses propres instructions (`sqlite3_trace_v2`,
  `sqlite3_profile`).
- **Datomic** Pro appelle une fonction de l'exploitant chaque minute avec ses métriques (`datomic.metricsCallback` :
  pour chacune, comme le temps d'une transaction ou d'une lecture du stockage, son compte, sa somme, son minimum et son
  maximum), et Datomic Cloud les envoie à CloudWatch ; pas de percentile non plus.
- **Les exporters de Prometheus** pour PostgreSQL et MySQL sont d'autres processus qui se connectent avec un
  utilisateur à eux ; `cepheus status --format prometheus` est cet exporter, avec le token admin, et aucun processus
  qui tourne entre deux relevés.

## Les mises à jour

1. Lisez ce que la nouvelle version change dans [les formats de fichiers](formats.md) et dans [le serveur](server.md),
   et faites l'[exercice de restauration](#lexercice-de-restauration) sur la sauvegarde la plus récente.
2. Construisez-la, et installez-la par-dessus l'ancien binaire (le serveur qui tourne garde sa propre copie ouverte,
   avec les plugins qu'elle porte) : `sudo install -m 755 _build/default/bin/main.exe /usr/local/bin/cepheus`.
3. `sudo systemctl restart cepheus` : un arrêt propre, qui force chaque journal sur le disque et vide le commit buffer,
   puis un démarrage de la nouvelle version.
4. `journalctl -u cepheus -n 1 -o cat` : la ligne « ready » (prêt), chaque base à son groupe. Une ouverture qui
   convertit un format est plus lente une fois (plus bas).
5. Reconstruisez le moteur des programmes Cesia depuis le même commit, et leur `cesia.lock`
   ([démarrage rapide](quickstart.md#3-un-projet-pour-le-programme)) : sur la machine du serveur, un moteur lit lui-même
   les fichiers de la base ([lectures locales](cesia.md#lectures-locales)), donc il doit connaître les formats qu'écrit le
   serveur.

Ce qu'une nouvelle version peut faire à son premier démarrage, une seule fois :

- **Des runs d'un format antérieur** sont mis de côté et leurs groupes rejoués depuis le journal, qui les tient tous :
  une ouverture plus lente (5,2 s pour 10 M faits depuis le format 7), et le premier merge écrit le nouveau format
  ([runs](formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun)). Le format de run 9 (l'ordre des textes de
  `Prefix`) est venu de cette façon après le format 8 ; une version antérieure met à son tour de côté les runs de
  format 9 et rejoue le journal : revenir en arrière coûte une ouverture lente, et ne perd rien.

Ce qui ne va que dans un sens, de sorte que revenir à une version antérieure demande une sauvegarde prise avant la mise
à jour :

- **Le format du journal.** Un journal de format 1 est converti au format 2 à la première ouverture, segment par
  segment ([formats](formats.md#un-groupe)) ; une version qui ne lit que le format 1 ne peut plus le lire ensuite.
- **Le commit buffer.** Les versions d'avant lui ne lisent pas `DATA/server.wal.1` et `.2`. Ne revenez en arrière
  qu'après un arrêt propre, qui les supprime ; après un crash, démarrez d'abord cette version une fois et arrêtez-la
  ([une base d'un serveur](operations.md#une-base-dun-serveur)). Fait ici : la version antérieure, démarrée après un
  arrêt propre, a ouvert la base à son groupe, et cette version de nouveau après elle.
- **Les numéros de choses larges.** Une base qui dépasse $2^{31} - 1$ (ou `cepheus widen`) est large à partir de là
  ([plus bas](#les-numéros-de-choses-larges)) ; une version d'avant eux la refuse.
- **Les membres d'un cluster Raft changés pendant qu'il tourne** (`cepheus cluster init|add|remove`,
  [plus bas](#remplacer-une-machine-sans-arrêt)) : son log tient le changement, une entrée qu'une version d'avant le
  protocole peer 7 ne connaît pas (elle s'y arrête, en disant `committed entry N is of an unknown kind`). Mettez
  d'abord à jour chaque membre, un à la fois (l'arrêt propre du leader passe la direction) : un changement est refusé
  (`version`) tant qu'un membre qu'il garde parle un protocole peer plus ancien.

### Les numéros de choses larges

Une base donne ses numéros de chose à partir de 65 536, et jamais deux fois le même. Jusqu'à $2^{31} - 1$
(2 147 483 647), elle est **étroite** : ses fichiers sont ceux que lit toute version. Le groupe qui crée un numéro
plus grand la rend **large**, une fois pour toutes : son fichier meta `DIR/cepheus` passe au format 2 (forcé avant la
frame de ce groupe), et ses runs sont écrits au format 12 à partir du merge suivant, leurs rank tables gardées par
morceaux des numéros qui tiennent une chose ([formats](formats.md#dircepheus)). Une base large crée des numéros
jusqu'à $2^{46} - 1$ ; un groupe au-delà est refusé ([limites](limits.md#choses-propriétés-valeurs)). Rien ne change
pour un programme : les numéros sont des `int` OCaml, des entiers de 64 bits en JSON et sur le réseau, comme le rowid
de SQLite et les ids d'entité de Datomic font 64 bits.

Le passage ne va que dans un sens, comme F1 fait passer un schéma entre deux états que chaque serveur lit avant que le
suivant soit écrit (Rae et al., VLDB 2013) : une version d'avant les numéros larges ouvre une base étroite comme
toujours, et refuse une base large à sa première lecture, `DIR/cepheus is not a Cepheus database file`, avant de
toucher un autre fichier (vérifié : le binaire de main sur une base poussée au-delà de $2^{31} - 1$, `test/wide.sh`,
chaque fichier le même après). Donc :

- **Mettez d'abord à jour chaque serveur** : le primary et ses replicas, les trois membres d'un cluster Raft, et les
  moteurs des programmes Cesia sur la machine du serveur (ils lisent les fichiers : [lectures
  locales](cesia.md#lectures-locales)), avant qu'une base approche $2^{31} - 1$. À partir du passage, un primary
  n'envoie les frames de la base qu'à une replica de cette version (protocole des peers 6) : une plus ancienne se voit
  refuser son flux avec `version`, qui dit pourquoi, et suit de nouveau une fois mise à jour (`test/server_wide.ml`) ;
  un leader Raft n'envoie aucune entrée de son log à un membre plus ancien tant qu'une base du cluster est large (son
  fichier meta est écrit avant que la frame soit proposée), et le dit une fois dans son log : ce membre prend du
  retard jusqu'à sa mise à jour.
- **Ou faites le passage au moment de votre choix**, sur une base qu'aucun serveur ne tient : `cepheus widen DIR` (le
  serveur arrêté, ou la base absente de sa configuration) ; `cepheus widen` une seconde fois dit qu'elle est déjà
  large.
- **Revenir** à une version d'avant les numéros larges demande une sauvegarde prise avant le passage.

Une version qui rencontre un format plus récent que le sien, un fichier meta au-delà du format 2 ou un run au-delà du
format 12, refuse l'ouverture, `DIR is a Cepheus database of format N, newer than this binary` ou `DIR holds a run of
format N, newer than this binary`, et ne change aucun fichier (`test/wide.ml`).

## Remplacer une machine sans arrêt

La machine d'un cluster Raft (un disque à changer, un déménagement, une machine plus grosse) se remplace pendant que le
cluster sert : le nouveau serveur est ajouté, puis l'ancien retiré, un changement à la fois
([des membres changés pendant qu'il tourne](server.md#des-membres-changés-pendant-quil-tourne)). Les programmes ne
voient aucune erreur : tout au plus la pause d'une élection quand l'ancienne machine était le leader, qui passe
d'abord la direction.

1. **Un certificat pour le nouveau serveur**, sur la machine de la CA : `cepheus cluster cert srv4 --dir /etc/cepheus
   --host 10.0.4.11`. Copiez `ca.pem`, `srv4.pem` et `srv4.key` sur la nouvelle machine, et le `vault.key` du cluster
   à côté de son `cluster.toml` si le cluster tient des fichiers (mode 0600 pour les clés).
2. **Le nouveau serveur, préparé.** Installez la même version que les membres. Son `cluster.toml` est celui d'un membre
   avec `me = "srv4"`, un seul `[[peer]]`, lui-même (`address = "10.0.4.11:7401"`, `clients = "10.0.4.11:7400"`), ses
   propres fichiers `[tls]`, et les mêmes `[[database]]` que les membres ; son dossier de données vide. Puis :

   ```sh
   cepheus cluster join --config /etc/cepheus/cluster.toml
   sudo systemctl start cepheus
   ```

   Il attend : `cepheus cluster status` là-bas dit `cluster.joining`.
3. **Ajoutez-le**, depuis n'importe quel membre, un token admin dans `CEPHEUS_TOKEN` :

   ```sh
   cepheus cluster add 10.0.4.11:7401 --config /etc/cepheus/cluster.toml
   ```

   Il entre comme learner, prend une copie des bases puis le log d'après (`raft.copy` dans son `cepheus status`
   pendant la copie), et devient votant de lui-même une fois qu'il a rattrapé ; la commande rend la main à ce moment
   (`srv4: voter`). Un learner ne compte dans aucune majorité : une copie lente ne retient jamais une écriture.
4. **Retirez l'ancien** : `cepheus cluster remove srv1 --config /etc/cepheus/cluster.toml`. S'il est leader, il passe
   la direction une fois le changement commité. Son `cepheus status` dit `raft.removed` : arrêtez-le (`sudo systemctl
   disable --now cepheus` là-bas), et gardez son dossier de données jusqu'à la prochaine sauvegarde du cluster.
5. **Vérifiez** : `cepheus cluster status` sur un membre liste `srv2`, `srv3`, `srv4`, tous votants, `cluster.change:
   none`. Aucun `cluster.toml` n'est à modifier : les membres sont gardés dans le `DATA/raft/members` de chaque
   serveur, qui l'emporte sur ses `[[peer]]` ; mettez à jour les listes `[[peer]]` des membres quand cela vous
   arrange, comme trace pour le prochain lecteur.

Le cluster garde sa taille à chaque étape sauf une : avec 3 votants, il en a 4 tant que le nouveau serveur est votant
et l'ancien pas encore retiré (une majorité de 4, c'est 3) : retirez donc l'ancien peu après. Une machine déjà perdue
se remplace de la même façon : son successeur ajouté (un learner ne change aucune majorité tant qu'il n'a pas
rattrapé), puis la perdue retirée, les autres répondant.

**Un serveur seul devenu cluster.** Un serveur qui tournait seul devient le premier membre d'un cluster sans arrêter
ses programmes. Son `cluster.toml` a besoin de `[tls]` et de son propre `[[peer]]` avec une adresse peer que les autres
machines atteignent, et son certificat du nom qu'elles lui donnent (`cepheus cluster init NOM --dir` écrit les deux
pour 127.0.0.1 ; `cepheus cluster cert srv1 --dir DIR --host 10.0.1.11` en fait un autre) : un serveur démarré sans
eux est redémarré une fois avec eux. Puis `cepheus cluster init --config FILE` : il s'arrête proprement et redémarre
comme leader d'un cluster d'un seul, ses bases gardées, ses programmes recevant `no_leader` pendant ce temps, pour que
leurs bibliothèques renvoient leurs requêtes. Ajoutez ensuite deux serveurs comme plus haut (avec deux votants, une
écriture a besoin des deux : ajoutez le troisième aussitôt). Revenir à un serveur seul demande une sauvegarde prise
avant.

## Après un crash ou une coupure de courant

**Ce qui se passe tout seul.** systemd redémarre le serveur (`Restart=on-failure` ; après une coupure de courant, au
démarrage de la machine). Chaque base fait sa recovery à son ouverture : les frames du commit buffer réécrites dans son
journal, une fin torn du journal (écrite à moitié) coupée, les groupes d'après le run le plus récent rejoués
([recovery](operations.md#louverture-et-la-recovery)). Chaque écriture qui a reçu la réponse `Ok` est là (G1) ; une écriture
en cours peut y être ou non, et la bibliothèque du programme l'envoie de nouveau : elle est appliquée une seule fois
(G14). Ici, un serveur tué par `kill -9` pendant qu'un programme écrivait 2 000 commandes :

```text
cepheus.service: Main process exited, code=killed, status=9/KILL
cepheus.service: Failed with result 'signal'.
cepheus.service: Scheduled restart job, restart counter is at 1.
cepheus: ready in 30.9 ms: shop at group 3846; socket /run/cepheus/.s.cepheus.7400, tcp 0.0.0.0:7400; 4 I/O domains, at most 512 connections; server cph-s-9fa7ee8710147141, cluster cph-c-59f1eb5ca605aacd
```

Le programme a fini avec `2000 orders answered Ok`, et la base tenait exactement 2 000 groupes de plus qu'avant ;
`database.shop.resent: 1` ensuite : l'écriture en cours au moment du kill, envoyée de nouveau par le programme et
répondue depuis la table des sessions.

**Ce qu'il faut vérifier.** `journalctl -u cepheus -b` : la ligne « ready » et la durée des ouvertures ; puis
`cepheus status` : chaque base à un groupe au moins aussi haut que le dernier que ses programmes ont vu confirmé.

**Quand une base est endommagée.** Un démarrage qui trouve des octets durables changés ne démarre pas : il sort en
nommant le fichier et l'offset (la position en octets), par exemple après un octet inversé dans un segment d'une copie
de test :

```text
cepheus: database shop: damaged: 00000000000000000001.seg: damaged frame at offset 46961 (written whole)
```

systemd réessaie jusqu'à sa limite de démarrages, et le log répète la ligne. Ne supprimez pas de fichiers :
`cepheus verify /var/lib/cepheus/shop` nomme chaque dommage de la base, sans rien changer ; puis restaurez par-dessus
la sauvegarde la plus récente qui passe l'exercice, le serveur arrêté
(`cepheus restore BACKUP/shop /var/lib/cepheus/shop --replace`, qui garde de côté le dossier endommagé)
([quand la recovery dit `Damaged`](operations.md#quand-la-recovery-dit-damaged)) ; le sens du message :
[erreurs](errors.md#damaged--des-données-durables-perdues-ou-changées).

**Un disque en échec.** Une écriture ou un fsync raté arrête la base, et le serveur sort (`database NAME stopped: ...`) ;
systemd le redémarre, et la recovery décide de ce qui est durable
([G13](guarantees.md#g13-on-ne-se-fie-jamais-à-un-fsync-qui-a-échoué)). Un système de fichiers passé en lecture seule refuse le
démarrage jusqu'à ce qu'il soit réparé : lisez le log du système pour y trouver l'erreur du disque
([quand une écriture renvoie `Io`](operations.md#quand-une-écriture-renvoie-io)).

**Un programme qui ouvre lui-même les fichiers.** Après un crash, une base que tenait le serveur est refusée au propre
processus d'un programme (`Busy`) jusqu'à ce que le serveur ait démarré dessus une fois
([une base d'un serveur](operations.md#une-base-dun-serveur)).

**Le disque lui-même.** Une coupure de courant ne garde ce qui a reçu la réponse `Ok` que si le disque garde ce que
`fsync` a rendu durable : les disques grand public peuvent tenir des écritures dans un cache volatil. Utilisez des
disques avec power-loss protection (une réserve d'énergie qui écrit ce cache sur le disque à la coupure) pour les
données qui comptent ([disques](operations.md#les-disques)).
