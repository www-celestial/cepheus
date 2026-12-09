# Tutoriels : des problèmes d'entreprise résolus pas à pas, PostgreSQL à côté

Chaque tutoriel prend un problème que les logiciels de gestion rencontrent tous les jours, et le résout avec Cepheus
pas à pas : le problème, la solution de Cepheus, ce que PostgreSQL écrit pour la même chose, et la différence, mesurée
ou garantie. Les mots sont expliqués là où ils apparaissent pour la première fois, et dans le
[glossaire](glossary.md) ; chaque appel est décrit exactement dans [Cepheus depuis Cesia](cesia.md).

**Comment lire le code.** Les blocs Cesia tournent tels qu'ils sont écrits, contre un vrai serveur, à chaque passage
des tests (`test/cesia.sh`) : chaque bloc tourne avec tous les blocs d'avant lui, comme un seul programme, et ce qui
le suit est ce qu'il a affiché. Les tutoriels partagent donc une seule base, comme les parties d'une même application.
Le SQL est celui de PostgreSQL 18.6, lancé avec `psql` sur les mêmes tables qui tiennent les mêmes lignes ; ce qui le
suit est ce que PostgreSQL a répondu.

## La base des tutoriels

Des clients et leurs factures, les données que tous les tutoriels utilisent. Un **kind** (une sorte) regroupe les
propriétés d'une sorte de chose ; une **chose** (thing) est un numéro, son id ; une propriété à plusieurs valeurs
(`many`) tient une liste (les téléphones d'un client) ; `Closed` est un drapeau qu'a un compte fermé ;
`Link(to = "client")` relie une facture à une chose qui doit être un client, la foreign key (clé étrangère) de SQL
([tutoriel 10](#10-un-client-qui-a-des-factures-ne-se-supprime-pas-les-lignes-dune-facture-partent-avec-elle)).

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/date
use std/fiber
use std/io
use std/list
use std/math
use std/result
use std/sys
use std/text
use std/value

Client = cepheus.Kind("client", {Name: cepheus.Text(), City: cepheus.Text(), Phone: cepheus.Text(many = true), Closed: cepheus.Bool()})
Invoice = cepheus.Kind("invoice", {
  Client: cepheus.Link(to = "client"), Number: cepheus.Int(unique = true), Total: cepheus.Money(2), Status: cepheus.Text(),
  Date: cepheus.Date(), Due: cepheus.Date(), PaidAt: cepheus.Date(),
})

defn connect(kinds)
  (** The tutorials' database, with these kinds declared in it: its address and its token from the environment. *)
  result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), kinds, token = sys.Env("CEPHEUS_TOKEN")))
end

db = connect([Client, Invoice])
ada = result.Unwrap(cepheus.Insert(Client, {Name: "Ada Martin", City: "Lyon", Phone: ["04 00 00 00 01", "06 00 00 00 01"]}, db))
bo = result.Unwrap(cepheus.Insert(Client, {Name: "Bo Lind", City: "Paris", Phone: ["01 00 00 00 02"]}, db))
cy = result.Unwrap(cepheus.Insert(Client, {Name: "Cy Moreau", City: "Nice"}, db))
di = result.Unwrap(cepheus.Insert(Client, {Name: "Di Weber", City: "Lyon", Closed: true}, db))
io.Print(ada, bo, cy, di)
```

```text
65536 65537 65538 65539
```

Les mêmes tables dans PostgreSQL, comme un utilisateur de PostgreSQL les écrit (les téléphones d'un client dans une
table à eux, puisqu'un client peut en avoir plusieurs) :

```sql
CREATE TABLE client (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name text NOT NULL, city text NOT NULL,
                     closed bool NOT NULL DEFAULT false);
CREATE TABLE phone (client bigint NOT NULL REFERENCES client, number text NOT NULL);
CREATE TABLE invoice (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, client bigint NOT NULL REFERENCES client,
                      number bigint UNIQUE, total numeric(12,2) NOT NULL, status text NOT NULL,
                      date timestamptz NOT NULL, due timestamptz, paid_at timestamptz);
```

## 1. Des numéros de facture sans trou

**Le problème.** Une facture porte « un numéro séquentiel, basé sur une ou plusieurs séries, qui identifie la
facture de façon unique » (la directive européenne sur la TVA, 2006/112/CE, article 226), et les administrations
fiscales de plusieurs pays, dont la France, le lisent comme une suite sans trou : un numéro qui manque doit être
expliqué. Beaucoup de personnes et de programmes facturent en même temps, et certaines factures sont refusées en
route (un compte fermé, une vérification qui échoue) : une facture refusée ne doit prendre aucun numéro.

**La solution de Cepheus.** Un **compteur**, une chose avec une propriété `Int`, que le groupe qui fait la facture
incrémente avec `cepheus.Incr` : la base lit le compteur quand elle applique le groupe, et `into` écrit la nouvelle
valeur comme numéro de la facture, dans le même groupe. Un **groupe** est une écriture de plusieurs faits, tout ou
rien : refusé, il n'écrit rien, donc il ne prend aucun numéro.

```cesia norun
Counter = cepheus.Kind("counter", {Last: cepheus.Int()})
db = connect([Client, Invoice, Counter])
numbers = result.Unwrap(cepheus.Insert(Counter, {Last: 0}, db))

defn bill(client, total, at, db)
  (** An invoice of this client, numbered in the group that makes it: refused whole, taking no number, when the
      client's account is closed. *)
  cepheus.Write([
    cepheus.Expect(client, Client.Closed),
    cepheus.Incr(numbers, Counter.Last, into = [cepheus.New(1), Invoice.Number]),
    cepheus.Add(cepheus.New(1), Invoice.Client, client),
    cepheus.Add(cepheus.New(1), Invoice.Total, total),
    cepheus.Add(cepheus.New(1), Invoice.Date, at),
    cepheus.Add(cepheus.New(1), Invoice.Status, "unpaid")
  ], db)
end
```

Pas à pas : `Expect(client, Client.Closed)` ne tient que si le client n'a pas de fait `Closed` (Di en a un) ; `Incr`
compte un de plus ; `New(1)` est la chose que le groupe crée, la facture, qui reçoit le numéro. Maintenant 30 factures
en même temps, une **fiber** chacune (un des threads légers de Cesia), un tiers d'entre elles pour Di :

```cesia norun
who = [ada, bo, di]
when = [1772409600, 1748822400, 1772409600]
tasks = [fiber.Spawn(() -> bill(who[1 + math.Mod(k, 3)], 10 * k, when[1 + math.Mod(k, 3)], db)) for k in 1..30]
outcomes = [result.Unwrap(fiber.Wait(t)) for t in tasks]
io.Print("written:", list.Count(result.IsOk, outcomes), "refused:", list.Count(result.IsErr, outcomes))
got = result.Unwrap(cepheus.Find(2, (i, n) -> {Where: [[i, Invoice.Number, n]], Give: {Number: n}, Sort: [n]}, db))
io.Print([r.Number for r in got])
io.Print(cepheus.Get(Counter, numbers, db))
```

```text
written: 20 refused: 10
[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
Ok({Last: 20})
```

(Les factures d'Ada sont datées du 2 mars 2026, celles de Bo du 2 juin 2025 : `when` donne des secondes depuis 1970,
comme `sys.Now()`.) Les 20 factures écrites tiennent les numéros 1 à 20, quel que soit l'ordre où les fibers ont
tourné, et les 10 refusées n'en ont pris aucun.

**PostgreSQL** donne des numéros avec une **sequence** (une séquence), `nextval`, qui ne revient jamais en arrière :
une transaction qui prend un numéro puis est annulée (rollback) laisse un trou. Les mêmes 20 factures y ont pris les
numéros 1 à 20 ; ensuite :

```sql
CREATE SEQUENCE invoice_number;
BEGIN;
INSERT INTO invoice (client, number, total, status, date) VALUES (1, nextval('invoice_number'), 10, 'unpaid', now());
ROLLBACK;
INSERT INTO invoice (client, number, total, status, date)
  VALUES (1, nextval('invoice_number'), 20, 'unpaid', now()) RETURNING number;
```

```text
 number
--------
     22
```

Le numéro 21 est parti avec la transaction annulée. C'est voulu : la documentation de PostgreSQL dit qu'une valeur
donnée par `nextval` n'est pas reprise quand sa transaction échoue, pour que des transactions qui numérotent en même
temps ne s'attendent jamais, et que les échecs et les pannes laissent donc des trous ([Sequence Manipulation
Functions](https://www.postgresql.org/docs/18/functions-sequence.html)). La façon sans trou dans PostgreSQL est une
ligne de compteur que la transaction de chaque facture met à jour :

```sql
CREATE TABLE counter (id int PRIMARY KEY, last bigint NOT NULL);
-- the counter row stays locked until the transaction ends
WITH n AS (UPDATE counter SET last = last + 1 WHERE id = 1 RETURNING last)
INSERT INTO invoice (client, number, total, status, date) SELECT 1, last, 30, 'unpaid', now() FROM n;
```

**La différence.** Les deux ne laissent aucun trou de cette façon ; le coût diffère. L'`UPDATE` de PostgreSQL pose un
lock (un verrou) sur la ligne du compteur jusqu'à la fin de la transaction, et une transaction se termine une fois son
commit sur le disque (un fsync, l'écriture forcée sur le disque) : chaque facture attend que celle d'avant soit écrite,
si bien que les factures se font un fsync à la fois, quel que soit le nombre de personnes qui facturent. Cepheus ne
pose aucun lock : son writer unique applique les groupes dans l'ordre, en lisant le compteur à chacun, et les groupes
qui arrivent pendant que le disque travaille partagent le fsync suivant (le group commit), si bien que 30 personnes
attendent ensemble à peu près un fsync, pas 30 l'un après l'autre. Mesuré avec 64 écrivains sur un même compteur :
Cepheus 5 890 écritures par seconde, PostgreSQL 154 ([ce que cela coûte](#ce-que-cela-coûte)).

## 2. Une file de jobs où chaque job est pris une seule fois

**Le problème.** Le travail à faire plus tard est mis dans une file : envoyer une relance, faire un PDF, appeler une
banque. Plusieurs workers (des processus qui font ce travail) prennent les jobs, en même temps ; chaque job doit être
fait une seule fois, jamais par deux workers, et un worker qui s'arrête au milieu d'un job (une panne, un déploiement)
ne doit pas le perdre.

**La solution de Cepheus.** Un job est une chose avec un `State`. Un worker prend un job par un groupe qui ne tient que
si le job est encore en file (`Expect`), et le marque pris dans le même groupe : de deux workers qui essaient le même
job, le groupe du second est refusé avec le Code `"conflict"`, et ce worker en prend un autre. Rien n'est verrouillé :
le refus est la réponse du même aller-retour.

```cesia norun
Job = cepheus.Kind("job", {Task: cepheus.Text(), State: cepheus.Text(), Worker: cepheus.Int(), Since: cepheus.Date()})
db = connect([Client, Invoice, Counter, Job])
for k in 1..40
  result.Unwrap(cepheus.Insert(Job, {Task: "send reminder $k", State: "queued"}, db))
end

defn take(w, db)
  (** Worker w takes one of the four oldest queued jobs (each worker aims at another one): an Ok of its id, an Ok of
      missing when none is queued, or the write's Err; a job another worker took first is a conflict, and w looks
      again. *)
  while true
    next = cepheus.Find(1, (j) -> {Where: [[j, Job.State, "queued"]], Give: {Job: j}, Sort: [j], Limit: 4}, db)?
    return result.Ok(missing) if value.Len(next) == 0
    j = next[1 + math.Mod(w, value.Len(next))].Job
    taken = cepheus.Write([
      cepheus.Expect(j, Job.State, "queued"),
      cepheus.Add(j, Job.State, "taken"), cepheus.Add(j, Job.Worker, w), cepheus.Add(j, Job.Since, sys.Now())
    ], db)
    return result.Ok(j) if result.IsOk(taken)
    return taken if taken.Error.Code != "conflict"
  end
end

defn worker(w, db)
  (** Takes jobs until none is queued, does each, and marks it done: an Ok of the number of jobs it did. *)
  did = 0
  while true
    j = take(w, db)?
    break if value.IsMissing(j)
    (* the work itself: here, send the reminder *)
    cepheus.Update(Job, j, {State: "done"}, db)?
    did += 1
  end
  result.Ok(did)
end
```

Quatre workers, en même temps :

```cesia norun
crew = [fiber.Spawn(() -> worker(w, db)) for w in 1..4]
did = [result.Unwrap(result.Unwrap(fiber.Wait(c))) for c in crew]
done = result.Unwrap(cepheus.Find(1, (j) -> {Where: [[j, Job.State, "done"]], Give: {Done: cepheus.Count()}}, db))
io.Print("jobs done by the workers:", list.Reduce((a, b) -> a + b, 0, did), "jobs done in the database:", done[1].Done)
```

```text
jobs done by the workers: 40 jobs done in the database: 40
```

Les workers ont fait 40 jobs à eux tous et la base tient 40 jobs faits : si deux workers avaient pris un même job, ils
en auraient compté 41. **Un worker qui s'arrête** laisse son job pris ; un balayage remet en file les jobs pris il y a
plus de 5 minutes, chacun seulement si personne ne l'a repris depuis (le même état et la même heure, deux `Expect`) :

```cesia norun
lost = result.Unwrap(cepheus.Insert(Job, {Task: "send reminder 41", State: "taken", Worker: 9, Since: sys.Now() - 3600}, db))
stale = result.Unwrap(cepheus.Find(2, (j, s) -> {
  Where: [[j, Job.State, "taken"], [j, Job.Since, s], cepheus.Below(s, sys.Now() - 300)],
  Give: {Job: j, Since: s},
}, db))
for r in stale
  back = [cepheus.Expect(r.Job, Job.State, "taken"), cepheus.Expect(r.Job, Job.Since, r.Since), cepheus.Add(r.Job, Job.State, "queued")]
  io.Print(result.IsOk(cepheus.Write(back, db)))
end
io.Print(result.Unwrap(cepheus.Get(Job, lost, db)).State)
```

```text
true
queued
```

**PostgreSQL** prend un job avec un lock de ligne, `FOR UPDATE`, et `SKIP LOCKED` laisse un worker passer les lignes
que d'autres workers ont verrouillées au lieu de les attendre :

```sql
CREATE TABLE job (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, task text NOT NULL, state text NOT NULL,
                  worker int, since timestamptz);
UPDATE job SET state = 'taken', worker = 1, since = now()
 WHERE id = (SELECT id FROM job WHERE state = 'queued' ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED)
 RETURNING id;
UPDATE job SET state = 'queued' WHERE state = 'taken' AND since < now() - interval '5 minutes';
```

**La différence.** Les deux prennent chaque job une seule fois : PostgreSQL par le lock de ligne (le second worker
saute la ligne, ou, sans `SKIP LOCKED`, attend et la trouve prise), Cepheus par `Expect` dans un ordre strictement
sérialisable ([G4](guarantees.md#g4-strict-serializability)). La documentation de PostgreSQL prévient que sauter les
lignes verrouillées donne une vue incohérente des données, bonne pour une table utilisée comme file et pas pour un
travail général ([SELECT, the locking
clause](https://www.postgresql.org/docs/18/sql-select.html#SQL-FOR-UPDATE-SHARE)) ; un job gardé verrouillé pendant tout
son travail tient une connexion et une transaction ouverte pendant ce temps, ce qui retient le nettoyage de la table
par `VACUUM`. Cepheus ne tient rien pendant le travail : l'état d'un job est un fait, son histoire gardée (qui l'a
pris, quand, pourquoi il est revenu). Ce que PostgreSQL fait et que Cepheus ne fait pas : un lock tenu par un worker
qui meurt part avec sa connexion, donc son job revient tout seul ; avec Cepheus, c'est le balayage plus haut qui le
fait.

## 3. Des données de test qui ne laissent rien

**Le problème.** Un test, ou un « et si » (les totaux si les prix montaient de 5 %), écrit de vraies données par le
vrai code, vérifie le résultat, et ne doit rien laisser derrière lui : ni dans la base, ni dans ses compteurs, ni dans
son histoire.

**La solution de Cepheus.** Un **fork** : une base dans la mémoire du programme qui part d'une autre, avec chaque
vérification (les types, `unique`, `Expect`, les règles), et dont les écritures ne vont nulle part. En faire un ne
copie rien (le fork partage l'état d'où il part) ([les forks](cesia.md#les-forks)).

```cesia norun
what = result.Unwrap(cepheus.Fork(db))
for k in 1..3
  result.Unwrap(bill(bo, 1000 * k, 1772409600, what))
end
io.Print(cepheus.Get(Counter, numbers, what), cepheus.Get(Counter, numbers, db))
io.Print(bill(di, 50, 1772409600, what).Error.Code)
```

```text
Ok({Last: 23}) Ok({Last: 20})
conflict
```

Le fork a numéroté trois factures, 21 à 23, avec le code du [tutoriel 1](#1-des-numéros-de-facture-sans-trou) ; le
compteur de la base est toujours à 20, et la facture de Di est refusée dans le fork comme elle le serait dans la base.
Un test de `cesia test` n'a besoin d'aucun serveur : il fait un fork de `cepheus.Empty`, une base vide, avec les kinds
qu'il utilise.

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/list
use std/result

Counter = cepheus.Kind("counter", {Last: cepheus.Int()})
Invoice = cepheus.Kind("invoice", {Number: cepheus.Int(unique = true), Total: cepheus.Money(2)})

defn isNumberedWithoutGap()
  t = cepheus.Fork(cepheus.Empty, [Counter, Invoice])?
  c = cepheus.Insert(Counter, {Last: 0}, t)?
  bill = [cepheus.Incr(c, Counter.Last, into = [cepheus.New(1), Invoice.Number]), cepheus.Add(cepheus.New(1), Invoice.Total, 10)]
  first = cepheus.Write(bill, t)?.Things[1]
  refused = cepheus.Write(list.Prepend(cepheus.Expect(c, Counter.Last, 99), bill), t)
  second = cepheus.Write(bill, t)?.Things[1]
  refused.Error.Code == "conflict" and cepheus.Get(Invoice, first, t)?.Number == 1 and cepheus.Get(Invoice, second, t)?.Number == 2
end
```

```text
cesia test --allow native=cepheus
```

**PostgreSQL** fait tourner un test dans une transaction qu'il annule :

```sql
BEGIN;
INSERT INTO invoice (client, number, total, status, date) VALUES (2, nextval('invoice_number'), 1000, 'unpaid', now());
ROLLBACK;
SELECT last_value FROM invoice_number;
```

```text
 last_value
------------
         23
```

**La différence.** La transaction annulée a laissé sa séquence avancée (`last_value` 23 : le trou du tutoriel 1 de
nouveau), et tant qu'une telle transaction est ouverte, les lignes qu'elle a changées restent verrouillées contre tout
autre écrivain ; un code testé qui fait son commit lui-même termine la transaction du test, et ses données restent. Un
fork ne laisse rien nulle part, c'est garanti : la base d'où il part et son histoire ne changent pas
([G8](guarantees.md#g8-les-forks)), aucun lock n'est pris, et autant de forks d'une même base qu'on veut vivent en même
temps, chacun le sien. Ce que PostgreSQL fait et qu'un fork ne fait pas : les écritures d'une transaction vont sur son
disque, là où celles d'un fork restent dans la mémoire du programme, donc un test qui écrit des gigaoctets a besoin de
cette mémoire ; et un fork d'une base lue au serveur (un programme sur une autre machine) n'est pas encore construit
([cesia](cesia.md#ce-qui-nest-pas-encore-construit)).

## 4. Des pages qui ne sautent jamais une ligne

**Le problème.** Une liste de factures se lit une page à la fois, les plus grandes d'abord. Entre deux pages, d'autres
écrivent : une nouvelle facture ne doit pas faire montrer deux fois une ligne à la page suivante ni en cacher une, et
la page 400 doit coûter ce que coûte la page 1.

**La solution de Cepheus.** `Sort`, `Limit` et `After` : la page suivante, ce sont les lignes qui viennent après la
dernière ligne montrée, dans l'ordre ([les pages](cesia.md#sort-limit-et-after--des-pages)).

```cesia norun
page = (after) -> ((i, t, c, n) -> {
  Where: [[i, Invoice.Total, t], [i, Invoice.Client, c], [c, Client.Name, n]],
  Give: {Total: t, Client: n},
  Sort: [cepheus.Desc(t)],
  Limit: 3,
  After: after,
})
first = result.Unwrap(cepheus.Find(4, page(missing), db))
io.Print(first)
(* meanwhile, another clerk writes an invoice larger than all of them *)
result.Unwrap(bill(ada, 1000, 1772409600, db))
io.Print(cepheus.Find(4, page(first[3]), db))
```

```text
[{Total: 300.0, Client: "Ada Martin"}, {Total: 280.0, Client: "Bo Lind"}, {Total: 270.0, Client: "Ada Martin"}]
Ok([{Total: 250.0, Client: "Bo Lind"}, {Total: 240.0, Client: "Ada Martin"}, {Total: 220.0, Client: "Bo Lind"}])
```

La seconde page continue après 270, quoi qu'il soit venu avant elle entre-temps ; la nouvelle facture est sur la
première page, pour qui la lira ensuite.

**PostgreSQL** fait des pages avec `OFFSET`, les lignes à sauter :

```sql
SELECT total FROM invoice ORDER BY total DESC LIMIT 3;            -- 300.00, 280.00, 270.00
INSERT INTO invoice (client, number, total, status, date) VALUES (1, nextval('invoice_number'), 1000, 'unpaid', now());
SELECT total FROM invoice ORDER BY total DESC LIMIT 3 OFFSET 3;
```

```text
 total
--------
 270.00
 250.00
 240.00
```

**La différence.** Avec `OFFSET`, la facture écrite entre les pages a poussé chaque ligne d'un rang : 270 apparaît deux
fois, et une ligne effacée entre les pages en cacherait une. `OFFSET 12000` lit aussi et jette 12 000 lignes avant la
page, si bien qu'une page profonde coûte ce que coûtent toutes les pages d'avant elle. La réponse de PostgreSQL aux
deux est la **keyset pagination** (des pages par la clé de la dernière ligne), `WHERE (total, id) < (270.00, 18) ORDER
BY total DESC, id DESC`, avec un index sur `(total, id)` et la colonne qui départage écrite à la main. `After`, c'est
cela, intégré : il départage par les autres champs de la ligne elle-même, si bien que deux lignes ne sont égales dans
l'ordre que si elles sont la même ligne, et n'a besoin d'aucun index choisi pour lui ; la page après une ligne coûte
la même chose à toute profondeur ([comment on y répond](cesia.md#sort-limit-et-after--des-pages)).

![Deux listes de factures triées par total, la plus grande d'abord. À gauche, la page 1 à son groupe : 300,00, 280,00 et 270,00, la dernière étant le curseur. À droite, l'ordre après une nouvelle facture de 1 000,00 écrite entre les pages, en vert en haut : After le curseur donne 250,00, 240,00 et 220,00 ; OFFSET 3 donne 270,00, 250,00 et 240,00, et montre 270,00 deux fois.](images/pages-after.svg)

**Une liste des clients par leurs ids**, comme une page d'admin montre un kind : la même question, triée par la chose ;
`Above` sur une chose garde celles faites après elle.

```cesia norun
clients = (after) -> ((c, n) -> {
  Where: [[c, Client.Name, n]],
  Give: {Id: c, Name: n},
  Sort: [c],
  Limit: 2,
  After: after,
})
one = result.Unwrap(cepheus.Find(2, clients(missing), db))
io.Print(one)
io.Print(cepheus.Find(2, clients(one[2]), db))
io.Print(cepheus.Find(2, (c, n) -> {Where: [[c, Client.City, "Lyon"], [c, Client.Name, n], cepheus.Above(c, ada)], Give: {Id: c, Name: n}, Sort: [c]}, db))
```

```text
[{Id: 65536, Name: "Ada Martin"}, {Id: 65537, Name: "Bo Lind"}]
Ok([{Id: 65538, Name: "Cy Moreau"}, {Id: 65539, Name: "Di Weber"}])
Ok([{Id: 65539, Name: "Di Weber"}])
```

```sql
SELECT id, name FROM client ORDER BY id LIMIT 2;                       -- 1 Ada Martin, 2 Bo Lind
SELECT id, name FROM client WHERE id > 2 ORDER BY id LIMIT 2;          -- 3 Cy Moreau, 4 Di Weber
SELECT id, name FROM client WHERE city = 'Lyon' AND id > 1 ORDER BY id; -- 4 Di Weber
```

Les deux lisent une page à partir de son curseur : PostgreSQL l'index de sa clé primaire, Cepheus la colonne de
`Client.Name`, qui garde les choses dans l'ordre de leurs ids ; une page de 51 sur un million de choses coûte ce que
coûte une page de 51 sur dix mille ([ce que cela coûte](#ce-que-cela-coûte)).

## 5. Les clients sans facture cette année

**Le problème.** Le marketing veut les clients qui n'ont rien acheté cette année, pour les appeler. La réponse porte
sur ce qui n'est *pas* dans la base.

**La solution de Cepheus.** `cepheus.Not` : le client est gardé quand aucune de ses factures n'est datée de cette
année. Les variables `i` et `d` sont propres au `Not` (elles n'apparaissent nulle part ailleurs dans la question) :
« il n'y a pas de `i` et de `d` tels que... ».

```cesia norun
y2026 = 1767225600
y2027 = 1798761600
idle = (c, n, i, d) -> {
  Where: [[c, Client.Name, n], cepheus.Not([i, Invoice.Client, c], [i, Invoice.Date, d], cepheus.Between(d, y2026, y2027 - 0.001))],
  Give: {Name: n},
  Sort: [n],
}
io.Print(cepheus.Find(4, idle, db))
```

```text
Ok([{Name: "Bo Lind"}, {Name: "Cy Moreau"}, {Name: "Di Weber"}])
```

Les factures de Bo sont de 2025, Cy n'en a pas, et celles de Di ont été refusées. La liste peut rester vivante sur
l'écran du marketing : un `Watch` (une question tenue à jour) de la même question envoie les lignes qu'elle perd et
qu'elle gagne. Bo achète :

```cesia norun
w = result.Unwrap(cepheus.Watch(4, idle, db))
fiber.Receive(w.Changes)
result.Unwrap(bill(bo, 75, 1772409600, db))
io.Print(result.Unwrap(fiber.Receive(w.Changes)).Removed)
cepheus.Close(w)
```

```text
[{Name: "Bo Lind"}]
```

**PostgreSQL** écrit `NOT EXISTS` :

```sql
SELECT name FROM client c
 WHERE NOT EXISTS (SELECT 1 FROM invoice i WHERE i.client = c.id
                   AND i.date >= '2026-01-01' AND i.date < '2027-01-01')
 ORDER BY name;
```

**La différence.** Les deux font un **anti-join** (une jointure qui garde ce qui n'a pas de correspondant) : pour
chaque client, une recherche qui ne doit rien trouver (le plan de PostgreSQL dit `Hash Anti Join` ou `Nested Loop
Anti Join`). Deux différences restent. Le `NOT IN` de SQL, la forme que beaucoup écrivent d'abord, ne donne plus aucune
ligne dès que sa sous-requête donne un seul `NULL` (`x NOT IN (1, NULL)` est inconnu, jamais vrai) ; Cepheus n'a pas
de `NULL`, et `Not` a un seul sens. Et un `Watch` garde la réponse vivante, chaque changement calculé à partir des faits
qui ont changé ([Not, Or et In](cesia.md#not-or-et-in)), là où l'écran de PostgreSQL redemande.

## 6. Les factures de Lyon ou de Paris, impayées ou contestées

**Le problème.** Le service du recouvrement veut les factures de deux villes qui sont impayées ou contestées,
comptées par ville et par état ; puis une liste de ce qui est urgent : les factures impayées de Paris au-dessus de 200,
et toutes celles qui sont contestées, où qu'elles soient.

**La solution de Cepheus.** `cepheus.In` pour « l'une de ces valeurs », `cepheus.Or` pour « l'une de ces conditions ».
D'abord, des factures sont payées et d'autres contestées (`byTotal` trouve une facture par son total, unique ici) :

```cesia norun
defn byTotal(t)
  (** The invoice of this total. *)
  result.Unwrap(cepheus.Find(1, (i) -> {Where: [[i, Invoice.Total, t]], Give: {Invoice: i}}, db))[1].Invoice
end
for t in [30, 60, 10]
  result.Unwrap(cepheus.Update(Invoice, byTotal(t), {Status: "paid"}, db))
end
result.Unwrap(bill(cy, 55, 1772409600, db))
for t in [90, 40, 55]
  result.Unwrap(cepheus.Update(Invoice, byTotal(t), {Status: "disputed"}, db))
end
open = cepheus.Find(4, (i, c, city, s) -> {
  Where: [[i, Invoice.Client, c], [c, Client.City, city], cepheus.In(city, ["Lyon", "Paris"]),
    [i, Invoice.Status, s], cepheus.In(s, ["unpaid", "disputed"])],
  Give: {City: city, Status: s, Invoices: cepheus.Count()},
  Sort: [city, s],
}, db)
io.Print(open)
urgent = cepheus.Find(5, (i, c, n, t, s) -> {
  Where: [[i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t], [i, Invoice.Status, s],
    cepheus.Or(cepheus.And([c, Client.City, "Paris"], [i, Invoice.Status, "unpaid"], cepheus.Above(t, 200)), [i, Invoice.Status, "disputed"])],
  Give: {Name: n, Total: t, Status: s},
  Sort: [n, t],
}, db)
io.Print(urgent)
```

```text
Ok([{City: "Lyon", Status: "disputed", Invoices: 1}, {City: "Lyon", Status: "unpaid", Invoices: 8}, {City: "Paris", Status: "disputed", Invoices: 1}, {City: "Paris", Status: "unpaid", Invoices: 9}])
Ok([{Name: "Ada Martin", Total: 90.0, Status: "disputed"}, {Name: "Bo Lind", Total: 40.0, Status: "disputed"}, {Name: "Bo Lind", Total: 220.0, Status: "unpaid"}, {Name: "Bo Lind", Total: 250.0, Status: "unpaid"}, {Name: "Bo Lind", Total: 280.0, Status: "unpaid"}, {Name: "Cy Moreau", Total: 55.0, Status: "disputed"}])
```

La facture contestée de Cy est à Nice : hors de la première question, dans la seconde.

**PostgreSQL** écrit `IN` et `OR`, les mêmes mots :

```sql
SELECT c.city, i.status, count(*) FROM invoice i JOIN client c ON c.id = i.client
 WHERE c.city IN ('Lyon', 'Paris') AND i.status IN ('unpaid', 'disputed')
 GROUP BY c.city, i.status ORDER BY c.city, i.status;
SELECT c.name, i.total, i.status FROM invoice i JOIN client c ON c.id = i.client
 WHERE (c.city = 'Paris' AND i.status = 'unpaid' AND i.total > 200) OR i.status = 'disputed'
 ORDER BY c.name, i.total;
```

**La différence.** Les mots sont les mêmes ; la façon diffère. Chaque alternative de l'`Or` de Cepheus est posée comme
une question à elle, à partir de l'index qui lui donne le moins de candidats (ici les factures contestées, lues dans
l'index de `Status`), avec les alternatives d'avant elle comme des `Not`, si bien que leurs réponses ne se recouvrent
jamais et qu'aucune n'est gardée pour retirer des copies ; chaque réponse vient une fois, c'est garanti
([G11](guarantees.md#g11-des-réponses-exactes)). PostgreSQL lit un `OR` sur deux tables d'un join comme un filtre sur
les lignes jointes (son plan ici : un `Hash Join` dont le `Join Filter` est l'`OR`, sur chaque facture), sauf s'il le
réécrit (un `BitmapOr` marche dans une seule table) ; la réécriture à la main est une `UNION`, qui trie ou hache
chaque ligne pour retirer les copies. `In` est une liste de valeurs dans les deux.

## 7. Un stock qui ne descend jamais sous zéro

**Le problème.** Une boutique vend ses dernières lampes à beaucoup d'acheteurs à la fois. Le stock ne doit jamais
descendre sous zéro : aucune lampe vendue qui ne soit pas là, quel que soit le nombre d'acheteurs qui cliquent au même
moment.

**La solution de Cepheus.** Le stock est un compteur que chaque commande décompte avec `Incr`, dans le groupe de la
commande, et une **contrainte**, une règle dont la tête est `cepheus.Never`, refuse chaque groupe après lequel un stock
serait négatif ([les règles](cesia.md#règles), [G18](guarantees.md#g18-les-contraintes-tiennent)). La règle est définie
une fois, au démarrage du programme :

```cesia norun
Item = cepheus.Kind("item", {Name: cepheus.Text(), Stock: cepheus.Int()})
db = connect([Client, Invoice, Counter, Job, Item])
never = cepheus.Rule("stock-never-negative", 2, (x, q) -> {Where: [[x, Item.Stock, q], cepheus.Below(q, 0)], Then: cepheus.Never})
io.Print(cepheus.Define([never], db))
lamp = result.Unwrap(cepheus.Insert(Item, {Name: "desk lamp", Stock: 10}, db))
orders = [fiber.Spawn(() -> cepheus.Write([cepheus.Incr(lamp, Item.Stock, by = -1)], db)) for k in 1..12]
outcomes = [result.Unwrap(fiber.Wait(o)) for o in orders]
io.Print("sold:", list.Count(result.IsOk, outcomes), "refused:", [r.Error.Code for r in list.Filter(result.IsErr, outcomes)])
io.Print(cepheus.Get(Item, lamp, db))
```

```text
Ok(missing)
sold: 10 refused: ["invalid", "invalid"]
Ok({Name: "desk lamp", Stock: 0})
```

Douze acheteurs, dix lampes : dix commandes écrites, deux refusées, le stock à 0. Les autres faits d'une commande (ses
lignes, son client) vont dans le même groupe que l'`Incr`, donc une commande refusée n'en laisse aucun.

**PostgreSQL** écrit un `CHECK` et un `UPDATE` qui décompte :

```sql
CREATE TABLE item (id int PRIMARY KEY, name text NOT NULL, stock int NOT NULL CHECK (stock >= 0));
INSERT INTO item VALUES (1, 'desk lamp', 0);
UPDATE item SET stock = stock - 1 WHERE id = 1;
```

```text
ERROR:  new row for relation "item" violates check constraint "item_stock_check"
DETAIL:  Failing row contains (1, desk lamp, -1).
```

**La différence.** Les deux gardent le stock à zéro ou plus, c'est garanti. Un `CHECK` voit une seule ligne ; une
contrainte de Cepheus est une question sur n'importe quels faits (« les lampes réservées ne dépassent jamais les lampes
en stock », sur les lignes des commandes), là où PostgreSQL a besoin d'un trigger (un code lancé à chaque écriture), et
un trigger qui lit d'autres lignes est trompé par deux transactions à la fois (chacune lit les lignes de l'autre comme
elles étaient avant elle) sauf s'il tourne sous `SERIALIZABLE` ou pose des locks ; le writer unique de Cepheus vérifie
chaque groupe contre la base que les groupes d'avant ont faite. Et le coût, comme pour le compteur du tutoriel 1 :
chaque `UPDATE` de la ligne de la lampe attend que celui d'avant ait fait son commit, 154 commandes par seconde au plus
avec 64 acheteurs, contre 5 890 pour Cepheus ([ce que cela coûte](#ce-que-cela-coûte)).

## 8. Les factures payées en retard, les prêts entre 2,5 et 3 %

**Le problème.** La finance veut les factures payées après leur échéance (deux dates d'une même facture comparées
entre elles), et les prêts dont le taux est entre 2,5 et 3 % (un intervalle de floats, des nombres à virgule).

**La solution de Cepheus.** `cepheus.Less(x, y)` garde $x < y$, deux variables d'un même type ; `Between` prend une
variable `Float` ([Less, LessOrEqual et Optional](cesia.md#less-lessorequal-et-optional)). D'abord, trois des
factures d'Ada sont payées, avec leurs échéances :

```cesia norun
for x in [[120, 1774915200, 1776211200], [150, 1774915200, 1774915200], [180, 1777507200, 1779235200]]
  result.Unwrap(cepheus.Update(Invoice, byTotal(x[1]), {Due: x[2], PaidAt: x[3], Status: "paid"}, db))
end
late = result.Unwrap(cepheus.Find(6, (i, c, n, t, d, p) -> {
  Where: [[i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t], [i, Invoice.Due, d], [i, Invoice.PaidAt, p], cepheus.Less(d, p)],
  Give: {Client: n, Total: t, Due: d, Paid: p},
  Sort: [t],
}, db))
io.Print([{Client: r.Client, Total: r.Total, DaysLate: (r.Paid - r.Due) / 86400} for r in late])

Loan = cepheus.Kind("loan", {Client: cepheus.Link(), Rate: cepheus.Float()})
db = connect([Client, Invoice, Counter, Job, Item, Loan])
for x in [[ada, 2.4], [bo, 2.5], [cy, 2.75], [ada, 3.0], [bo, 3.1]]
  result.Unwrap(cepheus.Insert(Loan, {Client: x[1], Rate: x[2]}, db))
end
io.Print(cepheus.Find(4, (l, c, n, r) -> {
  Where: [[l, Loan.Rate, r], cepheus.Between(r, 2.5, 3.0), [l, Loan.Client, c], [c, Client.Name, n]],
  Give: {Client: n, Rate: r},
  Sort: [r],
}, db))
```

```text
[{Client: "Ada Martin", Total: 120.0, DaysLate: 15.0}, {Client: "Ada Martin", Total: 180.0, DaysLate: 20.0}]
Ok([{Client: "Bo Lind", Rate: 2.5}, {Client: "Cy Moreau", Rate: 2.75}, {Client: "Ada Martin", Rate: 3.0}])
```

La facture de 150 a été payée le jour de son échéance : `Less` est strict, donc elle n'est pas en retard
(`LessOrEqual` la garderait).

**PostgreSQL** écrit la comparaison et l'intervalle dans `WHERE` :

```sql
SELECT c.name, i.total, i.due, i.paid_at FROM invoice i JOIN client c ON c.id = i.client
 WHERE i.due < i.paid_at ORDER BY i.total;
SELECT c.name, l.rate FROM loan l JOIN client c ON c.id = l.client
 WHERE l.rate BETWEEN 2.5 AND 3.0 ORDER BY l.rate;
```

**La différence.** Les mêmes réponses. Deux dates d'une même facture se comparent ligne par ligne dans les deux. Entre
deux choses (les factures datées après le dernier paiement d'un client, par exemple), Cepheus lit le second côté comme
un range (un intervalle) de son index trié une fois le premier lié, l'inequality join (la jointure d'inégalité) de
[Khayyat 2015](references.md#les-joins). Sur les floats, Cepheus range comme son `Sort`, dans le totalOrder d'IEEE
754 : $-0$ vient avant $0$, donc `Below(r, 0)` garde un $-0$ ; le `float8` de PostgreSQL tient $-0 = 0$, donc
`r < 0` le laisse dehors. Les deux mettent NaN après tout nombre. Mesuré sur les données des benchmarks :
[plus bas](#ce-que-cela-coûte).

## 9. Les clients avec leur téléphone, s'ils en ont un

**Le problème.** La liste des clients pour le centre d'appels : chaque client, avec chacun de ses téléphones, et les
clients sans téléphone aussi, en dernier, pour qu'ils en reçoivent un.

**La solution de Cepheus.** `cepheus.Optional([c, Client.Phone, p])` : pour chaque client, une ligne par téléphone,
ou une ligne où `p` est `missing` (absent) quand le client n'en a pas. C'est le `LEFT JOIN` de SQL.

```cesia norun
calls = (c, n, p) -> {Where: [[c, Client.Name, n], cepheus.Optional([c, Client.Phone, p])], Give: {Name: n, Phone: p}, Sort: [n]}
io.Print(cepheus.Find(3, calls, db))
byPhone = (c, n, p) -> {Where: [[c, Client.Name, n], cepheus.Optional([c, Client.Phone, p])], Give: {Name: n, Phone: p}, Sort: [cepheus.Desc(p)]}
io.Print(cepheus.Find(3, byPhone, db))
```

```text
Ok([{Name: "Ada Martin", Phone: "04 00 00 00 01"}, {Name: "Ada Martin", Phone: "06 00 00 00 01"}, {Name: "Bo Lind", Phone: "01 00 00 00 02"}, {Name: "Cy Moreau", Phone: missing}, {Name: "Di Weber", Phone: missing}])
Ok([{Name: "Ada Martin", Phone: "06 00 00 00 01"}, {Name: "Ada Martin", Phone: "04 00 00 00 01"}, {Name: "Bo Lind", Phone: "01 00 00 00 02"}, {Name: "Cy Moreau", Phone: missing}, {Name: "Di Weber", Phone: missing}])
```

Ada a deux téléphones, donc deux lignes ; les clients sans téléphone viennent en dernier, dans les deux ordres. Sur
l'écran du centre d'appels la liste est vivante : Cy donne un téléphone, et le changement retire la ligne de Cy sans
téléphone et donne la ligne avec.

```cesia norun
w = result.Unwrap(cepheus.Watch(3, calls, db))
fiber.Receive(w.Changes)
result.Unwrap(cepheus.Write([cepheus.Add(cy, Client.Phone, "04 00 00 00 03")], db))
change = result.Unwrap(fiber.Receive(w.Changes))
io.Print(change.Added, change.Removed)
cepheus.Close(w)
```

```text
[{Name: "Cy Moreau", Phone: "04 00 00 00 03"}] [{Name: "Cy Moreau", Phone: missing}]
```

**PostgreSQL** écrit un `LEFT JOIN` :

```sql
SELECT c.name, p.number FROM client c LEFT JOIN phone p ON p.client = c.id ORDER BY p.number DESC;
```

```text
    name    |     number
------------+----------------
 Di Weber   |
 Cy Moreau  |
 Ada Martin | 06 00 00 00 01
 Ada Martin | 04 00 00 00 01
 Bo Lind    | 01 00 00 00 02
```

**La différence.** PostgreSQL met ses `NULL` en dernier en ordre croissant et *en premier* en ordre décroissant, si
bien que la liste du centre d'appels par téléphone, du plus grand au plus petit, commence par les clients qui n'en ont
pas, sauf si la requête dit `NULLS LAST` ; Cepheus met une valeur absente en dernier dans les deux sens. Le sens est
celui du `LEFT JOIN` de SQL, et de l'`OPTIONAL` de SPARQL, pour un pattern ([Pérez, Arenas et Gutierrez
2009](references.md#les-joins)), avec une règle dont PostgreSQL n'a pas besoin : la variable optionnelle n'est dans
aucune autre partie de la question, si bien que la question a un seul sens quel que soit l'ordre de ses parties.
Mesuré : [plus bas](#ce-que-cela-coûte).

## 10. Un client qui a des factures ne se supprime pas, les lignes d'une facture partent avec elle

**Le problème.** Un client s'en va, ou a été saisi deux fois, et quelqu'un le supprime. Ses factures doivent rester, et
garder leur client : une facture est une pièce comptable, gardée dix ans en France (Code de commerce, article L123-22),
et une facture dont le client a disparu ne pointe vers rien. Un brouillon de facture qu'on jette, en revanche, emporte
ses lignes : une ligne n'a pas de sens sans sa facture. Et la note d'un employé sur ce brouillon reste : elle perd
seulement son lien.

**La solution de Cepheus.** Un lien qui nomme un kind, `cepheus.Link(to = "client")`, que la base des tutoriels déclare
pour `Invoice.Client` dès le début : à chaque écriture, la chose liée doit être un client, c'est-à-dire avoir un fait
du kind client (un champ d'un client) ; c'est la **foreign key** (clé étrangère) de SQL, `REFERENCES client`.
`onDelete` dit ce que fait un lien quand sa chose cesse d'être du kind : `"refuse"`, par défaut, refuse la
suppression ; `"cascade"` supprime avec elle la chose qui pointe ; `"clear"` retire le lien.
`cepheus.Delete(kind, id, db)` supprime une chose d'un kind, le `DELETE` de SQL : ses faits de ce kind sont retirés,
et les liens vers elle suivent leur `onDelete`, en un seul groupe.

```cesia norun
Line = cepheus.Kind("line", {Invoice: cepheus.Link(to = "invoice", onDelete = "cascade"), Label: cepheus.Text(), Amount: cepheus.Money(2)})
Note = cepheus.Kind("note", {About: cepheus.Link(to = "invoice", onDelete = "clear"), Text: cepheus.Text()})
db = connect([Client, Invoice, Counter, Line, Note])
io.Print(cepheus.Insert(Invoice, {Client: numbers, Total: 5, Status: "draft"}, db))
```

```text
Err({Kind: "cepheus", Code: "invalid", Message: "invoice/Client links to client things only, and #65540 is not one"})
```

Pas à pas : `Connect` déclare les deux nouveaux kinds et leurs liens ; une facture dont le client est le compteur du
tutoriel 1 est refusée, puisque cette chose n'est pas un client. Maintenant Ada, qui a des factures :

```cesia norun
io.Print(cepheus.Delete(Client, ada, db))
io.Print(cepheus.Get(Client, ada, db))
```

```text
Err({Kind: "cepheus", Code: "invalid", Message: "the client #65536 cannot be deleted while the invoice #65542 links to it (invoice/Client: refuse)"})
Ok({Name: "Ada Martin", City: "Lyon", Phone: ["04 00 00 00 01", "06 00 00 00 01"], Closed: missing})
```

Sa suppression est refusée, en nommant une de ses factures, et rien n'a été écrit. Une nouvelle cliente, Eve, et un
brouillon pour elle avec deux lignes et une note, puis jeté, pendant qu'un écran regarde les lignes du brouillon :

```cesia norun
eve = result.Unwrap(cepheus.Insert(Client, {Name: "Eve Roux", City: "Lille"}, db))
draft = result.Unwrap(cepheus.Insert(Invoice, {Client: eve, Total: 120, Status: "draft"}, db))
paper = result.Unwrap(cepheus.Insert(Line, {Invoice: draft, Label: "paper", Amount: 20}, db))
ink = result.Unwrap(cepheus.Insert(Line, {Invoice: draft, Label: "ink", Amount: 100}, db))
memo = result.Unwrap(cepheus.Insert(Note, {About: draft, Text: "Eve asked for a discount"}, db))
w = result.Unwrap(cepheus.Watch(2, (l, a) -> {Where: [[l, Line.Invoice, draft], [l, Line.Amount, a]], Give: {Line: l, Amount: a}}, db))
fiber.Receive(w.Changes)
io.Print(cepheus.Delete(Invoice, draft, db, why = "draft thrown away"))
io.Print(result.Unwrap(fiber.Receive(w.Changes)).Removed)
cepheus.Close(w)
io.Print(cepheus.Get(Invoice, draft, db), cepheus.Get(Line, paper, db), cepheus.Get(Line, ink, db), cepheus.Get(Note, memo, db))
io.Print(cepheus.Delete(Client, eve, db), cepheus.Get(Client, eve, db))
```

```text
Ok(190)
[{Line: 65614, Amount: 100.0}, {Line: 65613, Amount: 20.0}]
Ok(missing) Ok(missing) Ok(missing) Ok({About: missing, Text: "Eve asked for a discount"})
Ok(191) Ok(missing)
```

Un seul groupe a supprimé le brouillon et ses deux lignes (`cascade`) et retiré le lien de la note (`clear`), et
l'écran l'a reçu comme un seul changement qui emporte les deux lignes. Eve n'avait alors plus de facture, et est
supprimée. Une chose supprimée reste dans l'historique : le journal garde chaque groupe, celui-ci aussi, avec qui et
pourquoi ([Cepheus depuis Cesia](cesia.md#supprimer-une-chose)) ; `cepheus.Erase(eve, db, kind = Client)` la sortirait
aussi de l'historique ([effacer](cesia.md#effacer-une-chose--le-droit-à-loubli)).

**PostgreSQL** déclare la même chose avec `REFERENCES … ON DELETE` :

```sql
CREATE TABLE line (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
                   invoice bigint NOT NULL REFERENCES invoice ON DELETE CASCADE,
                   label text NOT NULL, amount numeric(12,2) NOT NULL);
CREATE TABLE note (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
                   invoice bigint REFERENCES invoice ON DELETE SET NULL, text text NOT NULL);
INSERT INTO invoice (client, total, status, date) VALUES (99, 5, 'draft', now());
DELETE FROM client WHERE name = 'Ada Martin';
```

```text
ERROR:  insert or update on table "invoice" violates foreign key constraint "invoice_client_fkey"
DETAIL:  Key (client)=(99) is not present in table "client".
ERROR:  update or delete on table "client" violates foreign key constraint "invoice_client_fkey" on table "invoice"
DETAIL:  Key (id)=(1) is still referenced from table "invoice".
```

```sql
INSERT INTO client (name, city) VALUES ('Eve Roux', 'Lille') RETURNING id;
INSERT INTO invoice (client, total, status, date) VALUES (5, 120, 'draft', now()) RETURNING id;
INSERT INTO line (invoice, label, amount) VALUES (22, 'paper', 20), (22, 'ink', 100);
INSERT INTO note (invoice, text) VALUES (22, 'Eve asked for a discount');
DELETE FROM invoice WHERE id = 22;
SELECT count(*) AS lines FROM line WHERE invoice = 22;
SELECT invoice, text FROM note;
DELETE FROM client WHERE name = 'Eve Roux';
```

```text
 id
----
  5

 id
----
 22

DELETE 1
 lines
-------
     0

 invoice |           text
---------+--------------------------
         | Eve asked for a discount

DELETE 1
```

`REFERENCES client` sans `ON DELETE` est `NO ACTION`, qui refuse comme `RESTRICT` (il vérifie à la fin de
l'instruction, ou de la transaction quand la contrainte est différée) ; `SET NULL` est le `clear` de Cepheus, et
PostgreSQL a aussi `SET DEFAULT`, que Cepheus n'a pas : un lien n'a pas de valeur par défaut.

**La différence.** Les trois mêmes réponses, et quatre différences. Trouver les lignes d'une facture à supprimer est
une recherche par valeur dans les lignes : PostgreSQL n'indexe pas de lui-même la colonne qui pointe (« the
declaration of a foreign key constraint does not automatically create an index on the referencing columns »,
[Foreign Keys](https://www.postgresql.org/docs/18/ddl-constraints.html#DDL-CONSTRAINTS-FK)), si bien que sans un
`CREATE INDEX ON line (invoice)` chaque facture supprimée lit toutes les lignes ; Cepheus indexe chaque fait dans les
deux sens, par sa valeur aussi, si bien que les choses qui pointent vers une chose sont toujours à une recherche de là.
PostgreSQL fait une cascade avec les droits du propriétaire des tables : un rôle qui peut supprimer des factures, et ne
peut pas supprimer de lignes, supprime quand même leurs lignes (lancé sur PostgreSQL 18.6 : son `DELETE FROM line`
refusé, son `DELETE FROM invoice` a ensuite emporté la ligne) ; un token de Cepheus ne supprime que s'il peut écrire
chaque kind que sa suppression peut atteindre, et est refusé en entier sinon. Une cascade de Cepheus est bornée :
au-delà du budget de travail du groupe (un million de faits pour un seul `Delete`) elle est refusée en entier, rien de
fait, là où PostgreSQL supprime n'importe quel nombre de lignes, dans une seule transaction qui tient leurs locks. Et un
client supprimé reste dans l'historique de Cepheus, là où la ligne de PostgreSQL a disparu une fois `VACUUM` passé ;
effacer une chose de l'historique est une autre opération, `Erase`, dont les faits quittent le disque au compactage
suivant comme ceux de PostgreSQL au `VACUUM` ([effacer](cesia.md#effacer-une-chose--le-droit-à-loubli)). Une chose cesse aussi d'être un
client quand son dernier fait de client est retiré, par `Retract` comme par `Delete`, et les liens vers elle suivent
leur `onDelete` de la même façon. Mesuré : [plus bas](#ce-que-cela-coûte).

## 11. Un rapport mensuel des ventes, par client, dans le fuseau horaire de l'entreprise

**Le problème.** Le comptable veut les ventes de chaque mois : le total, la facture moyenne, combien de clients ont
acheté et combien de factures, puis la même chose par client. L'entreprise est à Paris, donc un mois est un mois de
Paris : une facture écrite à 0 h 30 le 1er février à Paris est de février, bien qu'il soit encore 23 h 30 le 31
janvier en UTC, l'heure dans laquelle une date est gardée. Et le rapport reste sur un écran, vivant.

**La solution de Cepheus.** Quatre agrégats de `Give` ([les rapports](cesia.md#les-rapports--avg-countx-values-quantile-variance-stddev-trunc)) :
`cepheus.Sum(t)`, `cepheus.Avg(t)` (la moyenne, exacte : la money reste de la money, arrondie au centime),
`cepheus.Count(c)` (le nombre de clients *différents*, le `COUNT(DISTINCT client)` de SQL) et `cepheus.Count()` (le
nombre de réponses) ; et `cepheus.Trunc(d, "month", zone = "Europe/Paris")`, l'instant où commence le mois d'une date
à Paris (avec son heure d'été), un champ de `Give` qui est une clé des lignes, comme le `GROUP BY date_trunc(...)` de
SQL. Sept factures de janvier à avril 2027, gardées dans `sales` :

```cesia norun
written = [[ada, 100, 1800007200], [bo, 250, 1801438200], [ada, 80, 1802250000], [cy, 40, 1803135600],
           [bo, 120, 1806273000], [ada, 60, 1806532200], [cy, 200, 1807516800]]
sales = [result.Unwrap(cepheus.Insert(Invoice, {Client: x[1], Total: x[2], Status: "unpaid", Date: x[3]}, db)) for x in written]
paris(d) = cepheus.Trunc(d, "month", zone = "Europe/Paris")
months = (i, c, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1798758000, 1809122399), [i, Invoice.Client, c], [i, Invoice.Total, t]],
  Give: {Month: paris(d), Total: cepheus.Sum(t), Mean: cepheus.Avg(t), Clients: cepheus.Count(c), Invoices: cepheus.Count()},
}
report = (i, c, d, t) -> {Where: months(i, c, d, t).Where, Give: months(i, c, d, t).Give, Sort: [paris(d)]}
for r in result.Unwrap(cepheus.Find(4, report, db))
  io.Print(date.Format(date.FromUnix(r.Month)), r.Total, r.Mean, r.Clients, r.Invoices)
end
```

```text
2026-12-31T23:00:00Z 100.0 100.0 1 1
2027-01-31T23:00:00Z 370.0 123.33 3 3
2027-02-28T23:00:00Z 120.0 120.0 1 1
2027-03-31T22:00:00Z 260.0 130.0 2 2
```

Pas à pas : `Between` garde les dates du 1er janvier 2027 à minuit à Paris (le 31 décembre 2026, 23 h UTC) jusqu'à
la fin d'avril à Paris ; `Trunc` donne à chaque facture le début de son mois à Paris, si bien que février commence à
23 h UTC le 31 janvier, et avril à 22 h UTC le 31 mars, Paris étant alors à l'heure d'été (UTC+2). La facture de Bo
de 23 h 30 UTC le 31 janvier est de février, et celle d'Ada de 22 h 30 UTC le 31 mars d'avril. Le même rapport en
UTC, `Trunc(d, "month")`, les met toutes deux un mois plus tôt :

```cesia norun
utc = (i, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1798758000, 1809122399), [i, Invoice.Total, t]],
  Give: {Month: cepheus.Trunc(d, "month"), Total: cepheus.Sum(t)},
  Sort: [cepheus.Trunc(d, "month")],
}
io.Print([{Month: date.FormatDate(date.FromUnix(r.Month)), Total: r.Total} for r in result.Unwrap(cepheus.Find(3, utc, db))])
```

```text
[{Month: "2027-01-01", Total: 350.0}, {Month: "2027-02-01", Total: 120.0}, {Month: "2027-03-01", Total: 180.0}, {Month: "2027-04-01", Total: 200.0}]
```

Par client : le mois est une clé avec le nom du client.

```cesia norun
byClient = (i, c, n, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1798758000, 1809122399), [i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t]],
  Give: {Month: paris(d), Client: n, Total: cepheus.Sum(t), Invoices: cepheus.Count()},
  Sort: [paris(d), n],
}
for r in result.Unwrap(cepheus.Find(5, byClient, db))
  io.Print(date.Format(date.FromUnix(r.Month)), r.Client, r.Total, r.Invoices)
end
```

```text
2026-12-31T23:00:00Z Ada Martin 100.0 1
2027-01-31T23:00:00Z Ada Martin 80.0 1
2027-01-31T23:00:00Z Bo Lind 250.0 1
2027-01-31T23:00:00Z Cy Moreau 40.0 1
2027-02-28T23:00:00Z Bo Lind 120.0 1
2027-03-31T22:00:00Z Ada Martin 60.0 1
2027-03-31T22:00:00Z Cy Moreau 200.0 1
```

Sur l'écran du comptable le rapport est vivant : un `Watch` de la même question (un watch d'agrégats garde chaque
groupe : pas de `Sort`) reçoit, quand Bo est facturé de 90 le 25 avril, le changement de la seule ligne d'avril.

```cesia norun
w = result.Unwrap(cepheus.Watch(4, months, db))
fiber.Receive(w.Changes)
result.Unwrap(cepheus.Insert(Invoice, {Client: bo, Total: 90, Status: "unpaid", Date: 1808643600}, db))
change = result.Unwrap(fiber.Receive(w.Changes))
row(r) = {Month: date.Format(date.FromUnix(r.Month)), Total: r.Total, Mean: r.Mean, Clients: r.Clients}
io.Print([row(r) for r in change.Added], [row(r) for r in change.Removed])
cepheus.Close(w)
```

```text
[{Month: "2027-03-31T22:00:00Z", Total: 350.0, Mean: 116.67, Clients: 3}] [{Month: "2027-03-31T22:00:00Z", Total: 260.0, Mean: 130.0, Clients: 2}]
```

**PostgreSQL** groupe par `date_trunc` avec le fuseau, et compte les clients différents avec `COUNT(DISTINCT ...)` :

```sql
SELECT date_trunc('month', date, 'Europe/Paris') AS month, sum(total) AS total, avg(total) AS mean,
       count(DISTINCT client) AS clients, count(*) AS invoices
  FROM invoice WHERE date BETWEEN '2027-01-01 00:00 Europe/Paris' AND '2027-04-30 23:59:59 Europe/Paris'
 GROUP BY 1 ORDER BY 1;
```

```text
         month          | total  |         mean         | clients | invoices
------------------------+--------+----------------------+---------+----------
 2027-01-01 00:00:00+01 | 100.00 | 100.0000000000000000 |       1 |        1
 2027-02-01 00:00:00+01 | 370.00 | 123.3333333333333333 |       3 |        3
 2027-03-01 00:00:00+01 | 120.00 | 120.0000000000000000 |       1 |        1
 2027-04-01 00:00:00+02 | 260.00 | 130.0000000000000000 |       2 |        2
```

(Le fuseau de la session est ici Europe/Paris : PostgreSQL affiche le début de chaque mois avec son décalage, +01 en
hiver et +02 en été.)

**La différence.** Les mêmes mois, les mêmes totaux et les mêmes comptes : PostgreSQL 18.6 et Cepheus lisent la même
base des fuseaux (celle du système, `/usr/share/zoneinfo`), et leurs débuts d'un jour, d'une semaine, d'un mois ou
d'une année s'accordent sur chacun des 55 784 instants essayés (`bench/pg/trunc.sql`), jours de changement d'heure
compris. Trois différences. La moyenne : le `avg` d'un `numeric` de PostgreSQL donne 16 décimales
(123.3333333333333333), le `Avg` de money de Cepheus est de la money, arrondie au centime en s'éloignant de zéro à
mi-chemin (123,33), à partir de la somme exacte ; d'ints et de floats c'est un float. Le fuseau : le `timestamptz` de
PostgreSQL s'affiche dans le fuseau de la session, Cepheus donne l'instant (des secondes depuis 1970, en UTC) et le
programme l'affiche comme il veut. Et un fuseau qui bouge d'une demi-heure (l'île Lord Howe, en Australie) : pour une
heure, PostgreSQL garde le décalage propre à l'instant, si bien que l'heure qu'un retour d'une demi-heure répète
commence 30 minutes avant le changement, quand les horloges montraient une autre heure ; Cepheus la fait commencer au
changement, pour que les heures, comme les jours, se suivent sur la ligne du temps
([Trunc](cesia.md#les-rapports--avg-countx-values-quantile-variance-stddev-trunc)). Le changement du watch est
calculé par différence : les sommes, la somme exacte de la moyenne et le sac des clients d'avril se retranchent et
s'ajoutent ; rien d'autre n'est redemandé.

## 12. La médiane et la dispersion des délais de paiement, la liste des produits de chaque facture

**Le problème.** Le responsable du crédit veut savoir avec quel retard paie chaque client : le délai médian (la moitié
des paiements arrivent plus tôt, la moitié plus tard), le délai que tiennent 90 % des paiements, la moyenne et la
dispersion (l'écart type) ; et le service des commandes veut chaque facture avec la liste de ses produits.

**La solution de Cepheus.** `cepheus.Median(x)`, qui est `cepheus.Quantile(x, 0.5)`, la valeur entre les deux du
milieu comme le `percentile_cont` de PostgreSQL (la définition 7 de Hyndman et Fan) ; `cepheus.Quantile(x, 0.9)` ;
`cepheus.Stddev(x)`, l'écart type de l'échantillon ; et `cepheus.Values(n)`, les valeurs différentes d'un groupe en
liste, dans l'ordre, le `array_agg(DISTINCT ...)` de SQL, jointes en Cesia avec `text.Join` (le `string_agg` de SQL).
Un paiement garde son délai en jours, que le programme calcule quand le paiement arrive : une question n'a pas encore
d'arithmétique (le lot B13 du plan), donc le délai est un fait, comme le serait une colonne.

```cesia norun
Payment = cepheus.Kind("payment", {Invoice: cepheus.Link(to = "invoice"), Days: cepheus.Int()})
db = connect([Client, Invoice, Line, Payment])
days = [0, 30, 12, 5, 45, 3, 60]
for k in 1..7
  result.Unwrap(cepheus.Insert(Payment, {Invoice: sales[k], Days: days[k]}, db))
end
delays = (p, i, c, n, x) -> {
  Where: [[p, Payment.Invoice, i], [p, Payment.Days, x], [i, Invoice.Client, c], [c, Client.Name, n]],
  Give: {Client: n, Median: cepheus.Median(x), Late90: cepheus.Quantile(x, 0.9), Mean: cepheus.Avg(x), Spread: cepheus.Stddev(x), Payments: cepheus.Count()},
  Sort: [n],
}
for r in result.Unwrap(cepheus.Find(5, delays, db))
  io.Print(r)
end
all = (p, x) -> {Where: [[p, Payment.Days, x]], Give: {Median: cepheus.Median(x), Late90: cepheus.Quantile(x, 0.9), Spread: cepheus.Stddev(x), Middle: cepheus.Quantile(x, 0.5, discrete = true)}}
io.Print(cepheus.Find(2, all, db))
```

```text
{Client: "Ada Martin", Median: 3.0, Late90: 10.2, Mean: 5.0, Spread: 6.244997998398398, Payments: 3}
{Client: "Bo Lind", Median: 37.5, Late90: 43.5, Mean: 37.5, Spread: 10.606601717798213, Payments: 2}
{Client: "Cy Moreau", Median: 32.5, Late90: 54.5, Mean: 32.5, Spread: 38.890872965260115, Payments: 2}
Ok([{Median: 12.0, Late90: 51.00000000000001, Spread: 23.348294523216403, Middle: 12}])
```

Pas à pas : Ada a payé après 0, 12 et 3 jours, donc sa médiane est 3 ; Bo après 30 et 45, donc sa médiane est entre
les deux, 37,5, comme celle à 90 % est 43,5 (30 + 0,9 × 15) ; la dispersion de Cy est la plus grande. Sur les sept
paiements, la médiane est le quatrième délai dans l'ordre, 12, et celui à 90 % vaut 51.00000000000001 dans les deux
systèmes : 0,9 × 6 vaut un peu plus que 5,4 en floats, et tous deux interpolent comme le disent Hyndman et Fan, entre
les sixième et septième délais. Avec `discrete = true` le quantile est un des délais, le `percentile_disc` de
PostgreSQL. Une moyenne et une dispersion d'ints sont des floats ; `Stddev` d'un seul paiement est `missing`, comme
le `stddev` de PostgreSQL est `NULL`. Les produits de chaque facture :

```cesia norun
for x in [[1, "paper", 30], [1, "ink", 70], [2, "toner", 150], [2, "paper", 60], [2, "ink", 40], [4, "paper", 40]]
  result.Unwrap(cepheus.Insert(Line, {Invoice: sales[x[1]], Label: x[2], Amount: x[3]}, db))
end
products = (l, i, n, a) -> {
  Where: [[l, Line.Invoice, i], [l, Line.Label, n], [l, Line.Amount, a]],
  Give: {Invoice: i, Products: cepheus.Values(n), Lines: cepheus.Count(), Amount: cepheus.Sum(a)},
  Sort: [i],
}
for r in result.Unwrap(cepheus.Find(4, products, db))
  io.Print(r.Invoice, r.Products, text.Join(", ", r.Products), r.Lines, r.Amount)
end
```

```text
65616 ["ink", "paper"] ink, paper 2 100.0
65617 ["ink", "paper", "toner"] ink, paper, toner 3 250.0
65619 ["paper"] paper 1 40.0
```

Chaque facture est une ligne : `Values` donne ses produits en liste, triés, chacun une fois (l'ordre de `Sort` : les
textes par leurs octets), et `text.Join` fait le texte d'une facture imprimée.

**PostgreSQL** écrit les quantiles comme des ordered-set aggregates (des agrégats sur un ensemble ordonné),
`WITHIN GROUP (ORDER BY ...)`, et les listes avec `array_agg` et `string_agg` :

```sql
SELECT c.name, percentile_cont(0.5) WITHIN GROUP (ORDER BY p.days) AS median,
       percentile_cont(0.9) WITHIN GROUP (ORDER BY p.days) AS late90, avg(p.days) AS mean,
       stddev(p.days) AS spread, count(*) AS payments
  FROM payment p JOIN invoice i ON i.id = p.invoice JOIN client c ON c.id = i.client
 GROUP BY c.name ORDER BY c.name;
SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY days) AS median, percentile_cont(0.9) WITHIN GROUP (ORDER BY days) AS late90,
       stddev(days) AS spread, percentile_disc(0.5) WITHIN GROUP (ORDER BY days) AS middle FROM payment;
SELECT invoice, array_agg(DISTINCT label ORDER BY label) AS products, string_agg(DISTINCT label, ', ' ORDER BY label) AS text,
       count(*) AS lines, sum(amount) AS amount
  FROM line GROUP BY invoice ORDER BY invoice;
```

```text
    name    | median | late90 |        mean         |       spread        | payments
------------+--------+--------+---------------------+---------------------+----------
 Ada Martin |      3 |   10.2 |  5.0000000000000000 |  6.2449979983983982 |        3
 Bo Lind    |   37.5 |   43.5 | 37.5000000000000000 | 10.6066017177982129 |        2
 Cy Moreau  |   32.5 |   54.5 | 32.5000000000000000 | 38.8908729652601138 |        2

 median |      late90       |       spread        | middle
--------+-------------------+---------------------+--------
     12 | 51.00000000000001 | 23.3482945232164044 |     12

 invoice |     products      |       text        | lines | amount
---------+-------------------+-------------------+-------+--------
       1 | {ink,paper}       | ink, paper        |     2 | 100.00
       2 | {ink,paper,toner} | ink, paper, toner |     3 | 250.00
       4 | {paper}           | paper             |     1 |  40.00
```

**La différence.** Les mêmes médianes, quantiles et listes. Le `avg` et le `stddev` d'un entier de PostgreSQL sont
des `numeric`, de 16 à 20 chiffres ; ceux de Cepheus sont des floats, calculés à partir de sommes exactes (la somme
des délais et celle de leurs carrés, gardées comme des entiers), si bien qu'ils sont les mêmes quel que soit l'ordre
des lignes et le nombre de cœurs qui les lisent, et que la moyenne d'un watch est exactement celle de Find.
PostgreSQL trie chaque groupe pour trouver son quantile ; Cepheus garde les valeurs différentes de chaque groupe avec
leurs comptes et sélectionne la k-ième (la sélection de Hoare, à peu près linéaire), si bien qu'un groupe d'un million
de paiements à cent délais différents tient cent entrées. PostgreSQL calcule le délai à partir des dates dans la
question (`paid_at - due`) ; Cepheus en a besoin comme fait tant qu'une question n'a pas d'arithmétique.

## 13. Un solde mensuel avec un total cumulé, l'écart au mois précédent et une moyenne mobile sur 3 mois

**Le problème.** L'équipe financière suit ce qui est facturé chaque mois de 2028 : le total du mois, le total depuis
janvier, l'écart au mois d'avant, et la moyenne des trois derniers mois, qui lisse un mois haut ou bas par hasard. Et
le relevé de chaque client liste ses factures une page à la fois, avec le solde après chaque facture : sur la page 2,
le solde doit continuer celui de la page 1, pas repartir de zéro.

**La solution de Cepheus.** Trois **windows** (des fenêtres : des champs de `Give` dont la valeur vient des lignes
autour de la ligne, dans l'ordre de `Sort`, [les fenêtres](cesia.md#les-fenêtres--running-rank-prev-each)) :
`cepheus.Running(f)`, l'agrégat f sur les lignes depuis la première jusqu'à celle-ci (un total cumulé, le
`sum(...) OVER (ORDER BY ...)` de SQL), et sur les n dernières lignes avec `last = n` (une moyenne mobile,
`ROWS BETWEEN n - 1 PRECEDING AND CURRENT ROW`) ; `cepheus.Prev(x)`, le champ x de la ligne d'avant (le `lag` de SQL).
Dans un rapport, une ligne est un mois : le total cumulé des totaux des mois est `Running(Sum(Sum(t)))`, la somme du
champ `Sum(t)`, comme SQL écrit `sum(sum(total)) OVER (...)`. Onze factures de janvier à juin 2028 :

```cesia norun
half = [[ada, 700, 1830675600], [bo, 500, 1831971600], [cy, 300, 1833181200], [ada, 500, 1834390800],
        [bo, 900, 1835600400], [ada, 600, 1836723600], [cy, 400, 1838793600], [bo, 500, 1840003200],
        [ada, 1100, 1841731200], [bo, 1000, 1843459200], [cy, 500, 1845014400]]
for x in half
  result.Unwrap(cepheus.Insert(Invoice, {Client: x[1], Total: x[2], Status: "unpaid", Date: x[3]}, db))
end
month(d) = cepheus.Trunc(d, "month")
balance = (i, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Invoice.Total, t]],
  Give: {Month: month(d), Billed: cepheus.Sum(t), SoFar: cepheus.Running(cepheus.Sum(cepheus.Sum(t))),
         Before: cepheus.Prev(cepheus.Sum(t)), Mean3: cepheus.Running(cepheus.Avg(cepheus.Sum(t)), last = 3)},
  Sort: [month(d)],
}
defn fromLast(r)
  (** The change from the month before: none for the first month. *)
  if r.Before == missing
    return missing
  end
  r.Billed - r.Before
end
for r in result.Unwrap(cepheus.Find(3, balance, db))
  io.Print(date.FormatDate(date.FromUnix(r.Month)), r.Billed, r.SoFar, r.Before, fromLast(r), r.Mean3)
end
```

```text
2028-01-01 1200.0 1200.0 missing missing 1200.0
2028-02-01 800.0 2000.0 1200.0 -400.0 1000.0
2028-03-01 1500.0 3500.0 800.0 700.0 1166.67
2028-04-01 900.0 4400.0 1500.0 -600.0 1066.67
2028-05-01 1100.0 5500.0 900.0 200.0 1166.67
2028-06-01 1500.0 7000.0 1100.0 400.0 1166.67
```

![Six mois dans l'ordre de Sort, chacun avec son total. Le total cumulé d'un mois est la somme de janvier jusqu'à lui : 1 200, 2 000, 3 500... Pour avril, le frame de last = 3 couvre février, mars et avril, dont la moyenne est 1 066,67, et Prev donne les 1 500 de mars.](images/windows-running.svg)

Pas à pas : `Sort` met les mois dans l'ordre, et chaque fenêtre les lit dans cet ordre. `SoFar` est la somme de
`Billed` de janvier jusqu'au mois ; `Before` est le `Billed` du mois d'avant, absent pour janvier, qui n'en a pas
(comme le `lag` de SQL donne `NULL`) ; l'écart est calculé dans le programme à partir des deux. `Mean3` est la moyenne
du mois et des deux d'avant : celle de janvier est son propre total et celle de février la moyenne de deux mois, comme
le frame de SQL tient les lignes qu'il peut. La moyenne de money est de la money, arrondie au centime au plus proche en
s'éloignant de zéro à mi-chemin, à partir de la somme exacte.

**Le relevé, une page à la fois.** Les factures d'Ada de 2028 avec le solde après chacune, deux par page :

```cesia norun
statement = (after) -> ((i, d, t) -> {
  Where: [[i, Invoice.Client, ada], [i, Invoice.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Invoice.Total, t]],
  Give: {Invoice: i, Date: d, Total: t, Balance: cepheus.Running(cepheus.Sum(t))},
  Sort: [d],
  Limit: 2,
  After: after,
})
one = result.Unwrap(cepheus.Find(3, statement(missing), db))
two = result.Unwrap(cepheus.Find(3, statement(one[2]), db))
for r in list.Concat(one, two)
  io.Print(date.FormatDate(date.FromUnix(r.Date)), r.Total, r.Balance)
end
```

```text
2028-01-05 700.0 700.0
2028-02-17 500.0 1200.0
2028-03-15 600.0 1800.0
2028-05-12 1100.0 2900.0
```

La deuxième page commence après la dernière ligne de la première et son solde continue à partir de 1 200 : une
fenêtre est calculée sur chaque ligne avant la page, puis `After` et `Limit` coupent la page. Cepheus ne trie pas ces
lignes pour cela : un seul passage sur elles donne leur somme, et la page elle-même est lue dans l'index des dates,
comme l'est une page sans fenêtres ([comment c'est répondu](cesia.md#les-fenêtres--running-rank-prev-each)).

**PostgreSQL** écrit les mêmes fenêtres avec `OVER`, et une fenêtre sur les groupes d'un rapport avec un agrégat dans
un autre :

```sql
SELECT date_trunc('month', date) AS month, sum(total) AS billed,
       sum(sum(total)) OVER w AS so_far, lag(sum(total)) OVER w AS before,
       sum(total) - lag(sum(total)) OVER w AS change,
       avg(sum(total)) OVER (w ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) AS mean3
  FROM invoice WHERE date >= '2028-01-01' AND date < '2029-01-01'
 GROUP BY 1 WINDOW w AS (ORDER BY date_trunc('month', date)) ORDER BY 1;
```

```text
         month          | billed  | so_far  | before  | change  |         mean3
------------------------+---------+---------+---------+---------+-----------------------
 2028-01-01 00:00:00+00 | 1200.00 | 1200.00 |         |         | 1200.0000000000000000
 2028-02-01 00:00:00+00 |  800.00 | 2000.00 | 1200.00 | -400.00 | 1000.0000000000000000
 2028-03-01 00:00:00+00 | 1500.00 | 3500.00 |  800.00 |  700.00 | 1166.6666666666666667
 2028-04-01 00:00:00+00 |  900.00 | 4400.00 | 1500.00 | -600.00 | 1066.6666666666666667
 2028-05-01 00:00:00+00 | 1100.00 | 5500.00 |  900.00 |  200.00 | 1166.6666666666666667
 2028-06-01 00:00:00+00 | 1500.00 | 7000.00 | 1100.00 |  400.00 | 1166.6666666666666667
```

(Le fuseau de la session est UTC ici, comme le sont les mois de `Trunc(d, "month")`.) La deuxième page du relevé,
après la facture d'Ada du 17 février (son id est 4 dans PostgreSQL) : la condition de keyset doit rester hors de la
fenêtre, sinon le solde repart de zéro à la page (la première requête ci-dessous), donc la fenêtre va dans une
sous-requête qui lit chaque ligne avant la page (la deuxième) :

```sql
SELECT date::date, total, sum(total) OVER (ORDER BY date, id ROWS UNBOUNDED PRECEDING) AS balance
  FROM invoice WHERE client = 1 AND date >= '2028-01-01' AND (date, id) > ('2028-02-17 09:00+00', 4)
 ORDER BY date, id LIMIT 2;
SELECT date::date, total, balance FROM (SELECT date, total, id, sum(total) OVER (ORDER BY date, id ROWS UNBOUNDED PRECEDING) AS balance
                 FROM invoice WHERE client = 1 AND date >= '2028-01-01') s
 WHERE (date, id) > ('2028-02-17 09:00+00', 4) ORDER BY date, id LIMIT 2;
```

```text
    date    |  total  | balance
------------+---------+---------
 2028-03-15 |  600.00 |  600.00
 2028-05-12 | 1100.00 | 1700.00

    date    |  total  | balance
------------+---------+---------
 2028-03-15 |  600.00 | 1800.00
 2028-05-12 | 1100.00 | 2900.00
```

**La différence.** Les mêmes mois, totaux, écarts et moyennes. Trois différences. Le `avg` d'un `numeric` de
PostgreSQL donne 16 décimales (1166.6666666666666667), la moyenne de money de Cepheus est de la money, au centime, à
partir de la somme exacte, la même quel que soit l'ordre des lignes. Le frame par défaut de PostgreSQL pour
`sum(...) OVER (ORDER BY ...)` est `RANGE` : les lignes égales sur l'`ORDER BY` partagent un seul total, celui d'après
la dernière d'entre elles ; `Running` compte les lignes une par une (`ROWS`), et comme `Sort` départage les égalités
par chaque autre champ, son ordre et ses totaux sont les mêmes à chaque exécution (avec un ordre unique, comme des mois,
les deux frames donnent la même chose). Et la page après un curseur : en SQL le curseur doit être tenu hors de la
fenêtre à la main, sinon le solde repart à chaque page, une erreur qu'aucun message ne montre ; avec `After` la fenêtre
lit toujours les lignes avant la page.

## 14. Les 3 dernières factures de chaque client, la dernière de chacun, un classement des clients par chiffre d'affaires

**Le problème.** L'écran des chargés de clientèle montre, pour chaque client, les trois dernières factures de l'année ;
le recouvrement ne veut que la dernière facture de chaque client ; et le directeur commercial classe les clients par
chiffre d'affaires, deux clients du même chiffre partageant une place.

**La solution de Cepheus.** `Each`, une liste de champs de `Give` qui coupent les lignes en groupes : `Limit` est alors
celle de chaque groupe, les k premières lignes de chacun dans l'ordre de `Sort` (le `LATERAL (... LIMIT 3)` de SQL, ou
`row_number() OVER (PARTITION BY ...)` gardé à 3 ou moins) ; `Limit: 1` est la première ligne de chaque groupe, le
`DISTINCT ON` de SQL. Et `cepheus.Rank()`, la place de la ligne dans l'ordre de `Sort`, les lignes égales sur les clés
de `Sort` la partageant (le `rank()` de SQL), `Rank(dense = true)` sans place sautée (`dense_rank()`),
`Running(Count())` le numéro de la ligne (`row_number()`).

```cesia norun
latest = (i, c, n, d, t) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t]],
  Give: {Client: n, Date: d, Total: t},
  Sort: [n, cepheus.Desc(d)],
  Limit: 3,
  Each: [n],
}
for r in result.Unwrap(cepheus.Find(5, latest, db))
  io.Print(r.Client, date.FormatDate(date.FromUnix(r.Date)), r.Total)
end
last = (i, c, n, d, t) -> {Where: latest(i, c, n, d, t).Where, Give: latest(i, c, n, d, t).Give, Sort: [cepheus.Desc(d)], Limit: 1, Each: [n]}
io.Print([{Client: r.Client, Date: date.FormatDate(date.FromUnix(r.Date))} for r in result.Unwrap(cepheus.Find(5, last, db))])
```

```text
Ada Martin 2028-05-12 1100.0
Ada Martin 2028-03-15 600.0
Ada Martin 2028-02-17 500.0
Bo Lind 2028-06-01 1000.0
Bo Lind 2028-04-22 500.0
Bo Lind 2028-03-02 900.0
Cy Moreau 2028-06-19 500.0
Cy Moreau 2028-04-08 400.0
Cy Moreau 2028-02-03 300.0
[{Client: "Cy Moreau", Date: "2028-06-19"}, {Client: "Bo Lind", Date: "2028-06-01"}, {Client: "Ada Martin", Date: "2028-05-12"}]
```

![Les factures de 2028 triées par client, puis par date de la plus récente : avec Each par client et Limit 3, les trois premières lignes de chaque client sont gardées et les autres laissées de côté ; avec Limit 1, la première de chacun.](images/windows-each.svg)

Les lignes viennent toujours dans l'ordre de `Sort` : triées d'abord par le client, les lignes de chaque client sont
ensemble ; les dernières factures, triées par la date seule, viennent de la plus récente, quel que soit le client. Le
classement est un rapport avec ses places :

```cesia norun
board = (i, c, n, t, d) -> {
  Where: [[i, Invoice.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Invoice.Client, c], [c, Client.Name, n], [i, Invoice.Total, t]],
  Give: {Client: n, Revenue: cepheus.Sum(t), Place: cepheus.Rank(), Dense: cepheus.Rank(dense = true), Row: cepheus.Running(cepheus.Count())},
  Sort: [cepheus.Desc(cepheus.Sum(t))],
}
for r in result.Unwrap(cepheus.Find(5, board, db))
  io.Print(r.Place, r.Dense, r.Row, r.Client, r.Revenue)
end
```

```text
1 1 1 Ada Martin 2900.0
1 1 2 Bo Lind 2900.0
3 2 3 Cy Moreau 1200.0
```

![Trois clients triés par chiffre d'affaires, le plus grand d'abord : Ada et Bo ont tous deux 2 900, Cy 1 200. Rank donne 1, 1, 3 ; Rank(dense = true) 1, 1, 2 ; Running(Count()), le numéro de la ligne, 1, 2, 3.](images/windows-rank.svg)

**PostgreSQL** écrit les 3 dernières de chacun avec `LATERAL` (un index sur `(client, date)` lui fait lire 3 lignes par
client) ou avec `row_number()` dans une sous-requête, la dernière avec `DISTINCT ON`, et les places avec `rank()` :

```sql
SELECT c.name, l.date::date, l.total FROM client c
  CROSS JOIN LATERAL (SELECT date, total FROM invoice i WHERE i.client = c.id AND date >= '2028-01-01'
                      ORDER BY date DESC LIMIT 3) l
 ORDER BY c.name, l.date DESC;
SELECT name, date::date, total FROM (
  SELECT c.name, i.date, i.total, row_number() OVER (PARTITION BY c.name ORDER BY i.date DESC) AS n
    FROM invoice i JOIN client c ON c.id = i.client WHERE i.date >= '2028-01-01') s
 WHERE n <= 3 ORDER BY name, date DESC;
SELECT DISTINCT ON (c.name) c.name, i.date::date FROM invoice i JOIN client c ON c.id = i.client
 WHERE i.date >= '2028-01-01' ORDER BY c.name, i.date DESC;
SELECT rank() OVER w AS place, dense_rank() OVER w AS dense, row_number() OVER w AS row, c.name, sum(i.total) AS revenue
  FROM invoice i JOIN client c ON c.id = i.client WHERE i.date >= '2028-01-01'
 GROUP BY c.name WINDOW w AS (ORDER BY sum(i.total) DESC) ORDER BY 1, 4;
```

```text
    name    |    date    |  total
------------+------------+---------
 Ada Martin | 2028-05-12 | 1100.00
 Ada Martin | 2028-03-15 |  600.00
 Ada Martin | 2028-02-17 |  500.00
 Bo Lind    | 2028-06-01 | 1000.00
 Bo Lind    | 2028-04-22 |  500.00
 Bo Lind    | 2028-03-02 |  900.00
 Cy Moreau  | 2028-06-19 |  500.00
 Cy Moreau  | 2028-04-08 |  400.00
 Cy Moreau  | 2028-02-03 |  300.00

    name    |    date    |  total
------------+------------+---------
 Ada Martin | 2028-05-12 | 1100.00
 Ada Martin | 2028-03-15 |  600.00
 Ada Martin | 2028-02-17 |  500.00
 Bo Lind    | 2028-06-01 | 1000.00
 Bo Lind    | 2028-04-22 |  500.00
 Bo Lind    | 2028-03-02 |  900.00
 Cy Moreau  | 2028-06-19 |  500.00
 Cy Moreau  | 2028-04-08 |  400.00
 Cy Moreau  | 2028-02-03 |  300.00

    name    |    date
------------+------------
 Ada Martin | 2028-05-12
 Bo Lind    | 2028-06-01
 Cy Moreau  | 2028-06-19

 place | dense | row |    name    | revenue
-------+-------+-----+------------+---------
     1 |     1 |   1 | Ada Martin | 2900.00
     1 |     1 |   2 | Bo Lind    | 2900.00
     3 |     2 |   3 | Cy Moreau  | 1200.00
```

**La différence.** Les mêmes factures et les mêmes places, et une chose que PostgreSQL laisse ouverte. Son
`DISTINCT ON` ordonne les lignes par le client (son `DISTINCT ON` doit commencer l'`ORDER BY`), donc les dernières
factures viennent par client ; `Each` garde l'ordre de `Sort`, ici la plus récente d'abord. Son `row_number()` numérote
Ada et Bo, du même chiffre d'affaires, dans un ordre qu'il ne promet pas (l'`ORDER BY 1, 4` ci-dessus trie la sortie
après coup) : `Rank` et `Running(Count())` suivent `Sort`, puis chaque autre champ de la ligne, donc Ada vient avant Bo
à chaque exécution. `LATERAL` a besoin de la table des clients pour partir et d'un index sur `(client, date)` pour ses
3 lignes par client ; `Each` n'a besoin ni de l'une ni de l'autre : il garde les 3 plus récentes de chaque client dans
leur ordre pendant qu'il lit les factures une seule fois, une facture au-delà de la troisième plus récente d'un client
mise de côté après une seule comparaison, avant d'être faite ligne.

## 15. Les dernières factures de chaque client, lues dans un index de deux champs

**Le problème.** L'écran des chargés de clientèle du tutoriel 14, à la taille d'une vraie entreprise : des dizaines de
milliers de clients, des centaines de milliers de factures. `Each` garde les 3 dernières de chaque client en lisant
chaque facture une fois, et la page d'un client, ses factures de la plus récente à la plus ancienne, lit toutes les
factures du client pour donner les deux premières. Les deux devraient lire ce qu'ils montrent, et guère plus.

**La solution de Cepheus.** `within`, un **index de deux champs** : `cepheus.Date(within = "Client")` garde, pour
chaque client, ses factures dans l'ordre de leur date, une liste par client. La kind est déclarée à nouveau avec lui,
les mêmes champs (`Connect` ajoute ce qui manque à la base : ici, l'index), et les questions ne changent pas : `Each`
par client trié par la date lit, pour chaque client, ses 3 premières factures dans l'index (et celles à égalité avec la
troisième), puis pose la question sur elles seules ; une page d'un client triée par la date lit sa page à partir du
curseur.

```cesia norun
Dated = cepheus.Kind("invoice", {
  Client: cepheus.Link(to = "client"), Number: cepheus.Int(unique = true), Total: cepheus.Money(2), Status: cepheus.Text(),
  Date: cepheus.Date(within = "Client"), Due: cepheus.Date(), PaidAt: cepheus.Date(),
})
indexed = connect([Client, Dated])
latest = (i, c, n, d, t) -> {
  Where: [[i, Dated.Client, c], [i, Dated.Date, d], cepheus.Between(d, 1830297600, 1861919999), [c, Client.Name, n], [i, Dated.Total, t]],
  Give: {Client: c, Name: n, Date: d, Total: t},
  Sort: [cepheus.Desc(d)],
  Limit: 3,
  Each: [c],
}
for r in result.Unwrap(cepheus.Find(5, latest, indexed))
  io.Print(r.Name, date.FormatDate(date.FromUnix(r.Date)), r.Total)
end
mine = (i, d, t) -> {
  Where: [[i, Dated.Client, ada], [i, Dated.Date, d], cepheus.Between(d, 1830297600, 1861919999), [i, Dated.Total, t]],
  Give: {Date: d, Total: t},
  Sort: [cepheus.Desc(d)],
  Limit: 2,
}
first = result.Unwrap(cepheus.Find(3, mine, indexed))
more = (i, d, t) -> {Where: mine(i, d, t).Where, Give: mine(i, d, t).Give, Sort: mine(i, d, t).Sort, Limit: 2, After: first[2]}
second = result.Unwrap(cepheus.Find(3, more, indexed))
io.Print([date.FormatDate(date.FromUnix(r.Date)) for r in first], [date.FormatDate(date.FromUnix(r.Date)) for r in second])
```

```text
Cy Moreau 2028-06-19 500.0
Bo Lind 2028-06-01 1000.0
Ada Martin 2028-05-12 1100.0
Bo Lind 2028-04-22 500.0
Cy Moreau 2028-04-08 400.0
Ada Martin 2028-03-15 600.0
Bo Lind 2028-03-02 900.0
Ada Martin 2028-02-17 500.0
Cy Moreau 2028-02-03 300.0
["2028-05-12", "2028-03-15"] ["2028-02-17", "2028-01-05"]
```

Les mêmes lignes que celles du tutoriel 14, dans l'ordre de `Sort` (la plus récente d'abord, quel que soit le client) :
l'index change ce qui est lu, jamais la réponse. Il est tenu dans chaque run de la base et dans ses changements récents,
comme chaque index de Cepheus :

![Les factures de 2028 dans l'ordre de leurs ids, chacune avec son client et sa date ; à côté, l'index de invoice/Date within invoice/Client tel qu'un run le tient : un groupe par client (Ada Martin, Bo Lind, Cy Moreau), sa première ligne et ses lignes (date, facture) triées par la date. Each, Limit: 3, la plus récente d'abord, lit les 3 dernières lignes de chaque groupe, 9 lignes en tout ; une page d'Ada à partir d'un curseur lit ses lignes depuis la date du curseur en descendant.](images/pair-layout.svg)

Une question lit l'index dès que chaque run le tient : un run écrit avant la déclaration n'en tient aucun jusqu'à ce
que le merge suivant le réécrive (le serveur fusionne au fil des écritures, et `cepheus snapshot` les réécrit tous), et
jusque-là la question est répondue sans lui, avec les mêmes lignes. Chaque écriture du client ou de la date d'une
facture tient à jour l'index des changements récents, 0,5 à 0,9 µs par fait (une nouvelle facture 5,5 à 6,5 µs, une
date changée 2,9 à 4,6 µs) ; une écriture de ses autres champs ne paie rien.

**PostgreSQL** fait l'index sur `(client, date)` et écrit les 3 dernières de chaque client avec `LATERAL`, qui lit 3
lignes de l'index par client, et la page d'un client par une condition keyset sur la date :

```sql
CREATE INDEX invoice_client_date ON invoice (client, date DESC);
SELECT c.name, l.date::date, l.total FROM client c
  CROSS JOIN LATERAL (SELECT date, total FROM invoice i WHERE i.client = c.id AND date >= '2028-01-01' AND date < '2029-01-01'
                      ORDER BY date DESC LIMIT 3) l
 ORDER BY l.date DESC;
SELECT date::date, total FROM invoice WHERE client = 1 AND date >= '2028-01-01' AND date < '2029-01-01'
 ORDER BY date DESC LIMIT 2;
SELECT date::date, total FROM invoice WHERE client = 1 AND date >= '2028-01-01' AND date < '2028-03-15 09:00:00+00'
 ORDER BY date DESC LIMIT 2;
```

```text
    name    |    date    |  total
------------+------------+---------
 Cy Moreau  | 2028-06-19 |  500.00
 Bo Lind    | 2028-06-01 | 1000.00
 Ada Martin | 2028-05-12 | 1100.00
 Bo Lind    | 2028-04-22 |  500.00
 Cy Moreau  | 2028-04-08 |  400.00
 Ada Martin | 2028-03-15 |  600.00
 Bo Lind    | 2028-03-02 |  900.00
 Ada Martin | 2028-02-17 |  500.00
 Cy Moreau  | 2028-02-03 |  300.00

    date    |  total
------------+---------
 2028-05-12 | 1100.00
 2028-03-15 |  600.00

    date    | total
------------+--------
 2028-02-17 | 500.00
 2028-01-05 | 700.00
```

**La différence.** Les mêmes lignes, et le même index : une clé de deux colonnes, tenue triée (Graefe 2011). Le
`LATERAL` de PostgreSQL a besoin de la table des clients pour partir (un client sans facture est une ligne qu'il lit
aussi) et sa page keyset d'une condition écrite à la main sur la date de la dernière ligne ; la question de Cepheus est
celle du tutoriel 14, et l'`After` de sa page est la dernière ligne. Mesuré sur 10 000 clients et 245 000 factures
([les
benchmarks](benchmarks.md#each-sur-un-index-de-deux-propriétés-ses-lignes-mises-à-plat-2026-11-27-à-1-million-de-faits)),
les 3 dernières factures de chaque client prennent 14,0 ms contre 61,3 pour le `LATERAL` (175 ms sans l'index), la
dernière de chacun 4,87 ms contre 141 pour `DISTINCT ON`, les 10 dernières d'un client 14,1 µs contre 106 pour un index
scan et les 10 suivantes 35,0 µs contre 155 pour un keyset ; l'index prend 1,9 MB des 10,6 du run, celui de PostgreSQL
9,95 MB à côté de sa table :

![Une ligne par question, sur une échelle logarithmique du nombre de fois qu'un côté est plus rapide, un point gris pour les binaires de main (la paire lue, un buffer par groupe dans Each) et un point en couleur pour maintenant (les lignes mises à plat, triées une fois), une flèche du premier au second. Contre le LATERAL de PostgreSQL, les 3 dernières factures de chaque client passent de Cepheus 1,8 fois plus rapide à 4,4 fois ; la dernière facture de chaque client de 9,6 à 29 fois contre DISTINCT ON ; les 10 dernières du client qui en a le plus restent 7,5 fois plus rapides qu'un index scan et les 10 suivantes environ 4,5 fois plus rapides qu'un keyset ; les 3 dernières factures de chaque client sans la paire restent à PostgreSQL, 2,8 à 2,9 fois plus rapide.](images/bench-pairs.svg)

**Là où PostgreSQL gagne encore** : il fait autant d'index d'une table qu'on lui en demande, sur n'importe quelles
colonnes, trois ou plus dans une même clé ; Cepheus ordonne un champ à l'intérieur d'un autre champ au plus, donc un
second ordre des dates (à l'intérieur de la zone, par exemple) lit chaque facture, comme le fait le tutoriel 14.

## 16. Chercher dans les notes des factures et les noms des clients, par rang, avec les mots surlignés et des facets

**Le problème.** Les chargés de clientèle tapent quelques mots, comme dans un moteur de recherche : « late payment », le
début du nom d'un client (« mor » pour Moreau), un mot mal écrit (« delivry »). Ils veulent les factures dont les notes
le disent, les meilleures d'abord, les mots en gras, et combien il y en a de chaque statut. `Prefix` trouve un texte
par ses premiers octets, exactement tel qu'il est écrit : « Payment » n'est pas « payment », et un mot au milieu d'une
note n'est pas trouvé.

**La solution de Cepheus.** Un champ de texte déclaré **cherchable** dans une langue : `cepheus.Text(search = "en")`.
Chaque valeur est coupée en mots (les limites de mots d'Unicode), chaque mot mis en minuscules, ses accents retirés, et
réduit à son **stem**, sa racine, par le stemmer de la langue, qui retire les terminaisons (« delayed » et « delays »
donnent tous deux « delay ») ; la base garde, pour chaque stem, les choses dont les valeurs le tiennent, et où : un
**inverted index** (un index inversé : pour chaque mot, les choses qui le tiennent), dans chaque run et dans les
changements récents, comme chaque index de Cepheus. `Match(i, fields, query, score)` dans `Where` lie `i` à chaque
chose dont les champs correspondent à la requête, et `score` à son rang, BM25 (un mot pèse plus quand il est rare dans
le champ et fréquent dans la chose, moins dans un long texte) ; le reste de la question joint `i` comme le fait tout
pattern, si bien que `Sort: [cepheus.Desc(score)]` et `Limit` donnent la meilleure page, et qu'un `Count` par statut
donne les **facets**, les comptes à côté des résultats d'une recherche. `Snippet` coupe le texte autour des mots
trouvés et dit où ils sont, pour que l'écran les montre en gras.

```cesia norun
Noted = cepheus.Kind("invoice", {
  Client: cepheus.Link(to = "client"), Number: cepheus.Int(unique = true), Total: cepheus.Money(2), Status: cepheus.Text(),
  Date: cepheus.Date(within = "Client"), Due: cepheus.Date(), PaidAt: cepheus.Date(), Notes: cepheus.Text(search = "en"),
})
Named = cepheus.Kind("client", {Name: cepheus.Text(search = "simple"), City: cepheus.Text(), Phone: cepheus.Text(many = true), Closed: cepheus.Bool()})
found = connect([Named, Noted])
noted = [
  [ada, 9001, "paid", "Paid late: the bank transfer arrived two weeks after the due date."],
  [bo, 9002, "disputed", "Delivery delayed by the carrier; the client asks for a discount on the next order."],
  [cy, 9003, "unpaid", "Late payment again. Third reminder sent, and a late fee of 40 euros added to the next invoice."],
  [ada, 9004, "paid", "Paid on time by bank transfer."],
  [bo, 9005, "disputed", "The client disputes the delivery date: the parcel was left with a neighbour."],
  [cy, 9006, "unpaid", "Payment promised for next week, after a late validation by the bank."],
]
for n in noted
  result.Unwrap(cepheus.Insert(Noted, {Client: n[1], Number: n[2], Total: 100, Status: n[3], Date: 1846454400, Notes: n[4]}, found))
end
defn bold(t, marks)
  (** The text with its marked bytes between ** and **. *)
  parts = []
  at = 0
  for m in marks
    parts = list.Concat(parts, [text.ByteSlice(at + 1, m[1], t), "**", text.ByteSlice(m[1] + 1, m[2], t), "**"])
    at = m[2]
  end
  text.Join("", list.Concat(parts, [text.ByteSlice(at + 1, text.ByteLength(t), t)]))
end
defn search(query)
  (** The invoices whose notes match the query, the best first, with their client and their notes in bold. *)
  rows = result.Unwrap(cepheus.Find(5, (i, c, n, o, s) -> {
    Where: [cepheus.Match(i, Noted.Notes, query, s), [i, Noted.Client, c], [c, Named.Name, n], [i, Noted.Notes, o]],
    Give: {Name: n, Notes: o, Score: s},
    Sort: [cepheus.Desc(s)],
    Limit: 3,
  }, found))
  for r in rows
    sn = result.Unwrap(cepheus.Snippet(r.Notes, query, "en"))
    io.Print(r.Name, math.Round(r.Score * 1000) / 1000, bold(sn.Text, sn.Marks))
  end
end
search("late payment")
search("delivry~")
search("\"bank transfer\" -late")
```

```text
Cy Moreau 1.801 **Payment** promised for next week, after a **late** validation by the bank.
Cy Moreau 1.675 **Late** **payment** again. Third reminder sent, and a **late** fee of 40 euros added to the next invoice.
Bo Lind 0.942 The client disputes the **delivery** date: the parcel was left with a neighbour.
Bo Lind 0.893 **Delivery** delayed by the carrier; the client asks for a discount on the next order.
Ada Martin 2.154 Paid on time by **bank** **transfer**.
```

« late payment » trouve les deux notes qui tiennent les deux mots, quelle que soit leur casse (« Payment » est
« payment »). Celle qui dit « late » deux fois vient en second : la deuxième fois qu'un mot apparaît dans un texte
compte moins que la première (BM25 sature), et sa note est plus longue, ce qui donne moins de poids à chacun de ses
mots. « delivry~ » est un mot à une ou deux modifications près (une lettre ajoutée, retirée ou changée) d'un mot de
l'index : « delivery ». Une phrase entre guillemets demande ses mots côte à côte et dans l'ordre, et `-late` laisse de
côté les notes qui tiennent « late » : la première note d'Ada, payée en retard, n'y est pas.

Le nom d'un client est cherchable en `simple`, sans stemmer (un nom n'est pas un mot de l'anglais) : tapé `mor*`, son
préfixe trouve les mots de l'index qui commencent par lui. Les facets sont un `Count` par statut sur le même `Match` :

```cesia norun
typed = result.Unwrap(cepheus.Find(2, (c, n) -> {Where: [cepheus.Match(c, Named.Name, "mor*"), [c, Named.Name, n]], Give: {Name: n}}, found))
io.Print([r.Name for r in typed])
facets = result.Unwrap(cepheus.Find(3, (i, st, s) -> {
  Where: [cepheus.Match(i, Noted.Notes, "late OR delayed", s), [i, Noted.Status, st]],
  Give: {Status: st, Invoices: cepheus.Count()},
  Sort: [st],
}, found))
for r in facets
  io.Print(r.Status, r.Invoices)
end
```

```text
["Cy Moreau"]
disputed 1
paid 1
unpaid 2
```

**PostgreSQL** garde un `tsvector` de chaque note (ses stems et leurs positions) dans une colonne générée, avec un index
GIN dessus, et lit une requête dans la même syntaxe avec `websearch_to_tsquery` ; `ts_rank_cd` classe, `ts_headline`
marque les mots :

```sql
ALTER TABLE invoice ADD COLUMN notes text,
  ADD COLUMN notes_tsv tsvector GENERATED ALWAYS AS (to_tsvector('english', coalesce(notes, ''))) STORED;
CREATE INDEX invoice_notes ON invoice USING gin (notes_tsv);
SELECT c.name, round(ts_rank_cd(i.notes_tsv, q)::numeric, 3) AS rank,
       ts_headline('english', i.notes, q, 'StartSel=**, StopSel=**, HighlightAll=true') AS notes
  FROM invoice i JOIN client c ON c.id = i.client, websearch_to_tsquery('english', 'late payment') q
 WHERE i.notes_tsv @@ q ORDER BY rank DESC LIMIT 3;
SELECT name FROM client WHERE to_tsvector('simple', name) @@ to_tsquery('simple', 'mor:*');
SELECT status, count(*) FROM invoice WHERE notes_tsv @@ websearch_to_tsquery('english', 'late or delayed')
 GROUP BY status ORDER BY status;
```

```text
   name    | rank  |                                                   notes
-----------+-------+------------------------------------------------------------------------------------------------------------
 Cy Moreau | 0.114 | **Late** **payment** again. Third reminder sent, and a **late** fee of 40 euros added to the next invoice.
 Cy Moreau | 0.014 | **Payment** promised for next week, after a **late** validation by the bank.

   name
-----------
 Cy Moreau

  status  | count
----------+-------
 disputed |     1
 paid     |     1
 unpaid   |     2
```

Les mêmes notes et les mêmes comptes, dans un autre ordre : `ts_rank_cd` met en premier la note où « late » et
« payment » sont côte à côte. PostgreSQL n'a pas de fuzzy word (un mot approché, trouvé malgré une faute de frappe) :
« delivry » ne trouve rien.

**La différence.** La même idée, un inverted index de stems tenu avec les lignes, et la même syntaxe de requête. Cepheus
classe par BM25, le classement des moteurs de recherche (Lucene, Tantivy, Elasticsearch), là où le `ts_rank_cd` de
PostgreSQL note la proximité des mots et ne sait ni combien un mot est rare dans la table ni combien le texte est long ;
Cepheus trouve un mot mal écrit et le préfixe d'un mot à partir de l'index (le préfixe `:*` de PostgreSQL passe d'abord
par le stemmer, et PostgreSQL n'a pas de fuzzy word : il faudrait `pg_trgm` sur une table des mots) ; les comptes et
les scores d'une recherche sont ceux de la vue de la question, exacts à chaque groupe (ceux de PostgreSQL sont aussi
ceux de sa transaction). Mesuré sur 2 millions de passages de Wikipédia en français et en anglais ([les
benchmarks](benchmarks.md#la-recherche-plein-texte-2026-12-02-sur-2-millions-de-passages)) :
RÉSULTATS.

**Là où PostgreSQL gagne encore** : sa recherche de texte a un dictionnaire pour chacune d'une vingtaine de langues,
des thésaurus et des synonymes (`ALTER TEXT SEARCH CONFIGURATION`) ; Cepheus a le français, l'anglais et `simple`, et
pas de synonymes. Un `tsvector` peut être n'importe quelle expression d'une ligne (plusieurs colonnes, pondérées avec
`setweight`) ; Cepheus cherche dans les champs qu'un `Match` nomme, chacun avec son poids, et rien de calculé.

## Ce que cela coûte

Mesuré sur les données des benchmarks à 1 million de faits (11 363 clients, 227 260 factures, 56 797 liens de suivi),
les mêmes lignes dans PostgreSQL 18.6, sur une machine que d'autres jobs partageaient (une charge moyenne de 5 à 6,5
sur ses 8 threads) ; la méthode, chaque chiffre et son intervalle sont dans [les
benchmarks](benchmarks.md#less-optional-et-un-compteur-partagé-2026-11-25-à-1-million-de-faits) ; les lignes de
`Less`, d'`Optional`, des cascades et des fenêtres ont été mesurées de nouveau après le travail sur [les cas que
PostgreSQL gagnait encore](benchmarks.md#les-cas-que-postgresql-gagnait-encore-2026-11-26-à-1-million-de-faits)
(2026-11-26, une charge de 2,5 à 5,9), et celles de `Less`, d'`Optional` sur chaque client et des cascades encore une
fois après [les lignes avec chaque valeur
faite](benchmarks.md#les-lignes-avec-chaque-valeur-faite-et-les-cascades-2026-11-26-à-1-million-de-faits) (une charge de
2,0 à 4,0), avec chaque valeur reçue des deux côtés : les lignes de `Cepheus.ask` à côté d'un programme qui reçoit
celles de PostgreSQL par libpq.

| question | Cepheus | PostgreSQL 18.6 | |
|---|---:|---:|---|
| 64 écrivains sur un même compteur (`Incr` ; une ligne de compteur) | **5 890 écritures par seconde** | 154 | Cepheus, 38 fois |
| les clients d'une ville avec les clients que chacun suit (`Optional` ; `LEFT JOIN`), 490 lignes | **0,077 ms** | 0,441 ms | Cepheus, 5,7 fois |
| chaque client avec les clients qu'il suit, 56 797 lignes | **8,82 ms** | 17,5 ms | Cepheus, 2,0 fois |
| les liens de suivi vers un client plus récent (`Less(a, b)` ; `a < b`), 28 262 lignes | **4,47 ms** | 6,69 ms | Cepheus, 1,5 fois |
| les factures sous le total d'une facture (`Less` ; `total < (SELECT ...)`), 122 962 lignes | **18,2 ms** | 28,7 ms | Cepheus, 1,6 fois |
| un client qui a 10 000 factures, refusé (`Delete`, `refuse` ; `DELETE`, `REFERENCES`) | **6 µs** | 89 µs | Cepheus, 15 fois |
| une facture et ses 100 lignes (`cascade` ; `ON DELETE CASCADE`) | **129 µs** | 171 µs | Cepheus, 1,3 fois |
| une facture et ses 10 000 lignes | 16,7 ms | **4,92 ms** | PostgreSQL, 3,4 fois |
| une facture et le lien de ses 10 000 notes (`clear` ; `ON DELETE SET NULL`) | **6,21 ms** | 88,7 ms | Cepheus, 14 fois |
| la vérification d'un lien qui nomme un kind, à chaque écriture (celle d'une foreign key) | **0,2 µs** | 9,6 µs | Cepheus, 48 fois |
| le total médian de 245 000 factures (`Median` ; `percentile_cont`), 1 groupe | **28,8 ms** | 56,9 ms | Cepheus, 2,0 fois |
| les statuts différents par ville (`Count(s)` ; `count(DISTINCT)`), 100 groupes | **15,2 ms** | 190 ms | Cepheus, 13 fois |
| la facture moyenne par client (`Avg` ; `avg`), 10 000 groupes | **36,5 ms** | 65,5 ms | Cepheus, 1,8 fois |
| les totaux par mois à Paris (`Trunc` ; `date_trunc` avec un fuseau), 121 groupes | **20,9 ms** | 141 ms | Cepheus, 6,7 fois |
| une page de 51 sur 1 000 000 de choses par id, après celle du milieu (`Sort` sur la chose, `After` ; `WHERE id > $1 ORDER BY id LIMIT 51`) | **25,2 µs** | 60 µs | Cepheus, 2,4 fois |
| un total cumulé de 245 000 factures, par date (`Running(Sum(t))` ; `sum(total) OVER (ORDER BY date ...)`) | **92,9 ms** | 228 ms | Cepheus, 2,5 fois |
| une moyenne mobile de 3 des factures de chaque client (`Running(Avg(t), last = 3)`, `Each` ; `avg(...) OVER (PARTITION BY client ... ROWS 2 PRECEDING)`) | **157 ms** | 328 ms | Cepheus, 2,1 fois |
| les 3 dernières factures de chacun de 10 000 clients (`Each`, `Limit: 3` ; `LATERAL` avec un index sur `(client, date)`) | 106 ms | **53,8 ms** | PostgreSQL, 2,0 fois |
| la même, la date déclarée `within` le client ([tutoriel 15](#15-les-dernières-factures-de-chaque-client-lues-dans-un-index-de-deux-champs)) | **14,0 ms** | 61,3 ms | Cepheus, 4,4 fois |
| les totaux mensuels avec leur total cumulé, le mois d'avant et une moyenne sur 3 mois (un rapport ; `sum(sum(...)) OVER`, `lag`, `avg`) | **24,0 ms** | 196 ms | Cepheus, 8,2 fois |
| une page de 51 avec son total cumulé après la 200 000e facture (`After` ; une sous-requête et une condition de keyset) | **79,6 ms** | 195 ms | Cepheus, 2,5 fois |

- Un compteur que beaucoup d'écrivains partagent est là où un lock coûte le plus : PostgreSQL tient la ligne jusqu'à
  ce que chaque commit soit sur le disque, le writer de Cepheus lit le compteur à mesure qu'il applique chaque groupe,
  et les groupes partagent leur fsync.
- `Optional` coûte ce que coûte le même join, une cellule absente un bit d'un masque : sur une question sélective les
  index de Cepheus gagnent, et sur deux tables entières, chaque valeur reçue, Cepheus est 2,0 fois plus rapide que le
  hash join de PostgreSQL.
- `Less` coûte moins que filtrer les lignes dans le programme. Avec chaque valeur faite pour un programme, comme le
  tableau les donne, Cepheus est 1,5 fois plus rapide sur le check et 1,6 fois sur le range plus haut, découpé sur ses
  cœurs à son deuxième niveau (après le seul total de la borne) ; comme le serveur y répond (les mots d'index de leurs
  lignes) à côté du moteur seul de PostgreSQL, 1,6 et 2,4 fois. Le join porte des mots d'index, et les valeurs d'une
  ligne ne sont faites qu'une fois qu'elle est une réponse. Ces chiffres sont sur les 8 domains de la machine,
  PostgreSQL dans un seul process : sur un seul cœur, le parcours séquentiel de la table étroite par PostgreSQL répond
  encore au check 1,3 fois plus vite.
- Les suppressions sont le travail du moteur, rien sur le disque, à une charge de 2,7 à 3,1, sur 680 681 faits et les
  mêmes lignes ([les benchmarks](benchmarks.md#les-suppressions-et-les-liens-qui-nomment-un-kind-2026-11-25)). Trouver
  ce qui pointe vers une chose est une seule recherche dans Cepheus, quel que soit leur nombre, là où PostgreSQL fait
  passer la requête de sa foreign key par un trigger ; une grande cascade coûte à Cepheus ce que coûte le retrait de ses
  faits (0,8 µs par fait, tous retirés ensemble dans des maps construites en une passe), PostgreSQL ne fait que marquer
  ses lignes et laisse ses index à `VACUUM`.
- Les rapports sont le travail du moteur, sur 990 000 faits à une charge de 1,9 à 2,5 ([les
  benchmarks](benchmarks.md#les-rapports--avg-countx-values-quantile-stddev-trunc-2026-11-26-à-1-million-de-faits)) :
  Cepheus gagne à tous les nombres de groupes, en gardant les valeurs différentes de chaque groupe avec leurs comptes là
  où PostgreSQL trie ses lignes, un rapport par ville ou par client découpé sur ses cœurs, ses groupes dans une seule
  table plate par cœur.
- Une page d'un kind par les ids de ses choses lit la colonne de la propriété à partir du curseur, un seul run d'un
  million de choses, à une charge de 4,6 à 13 ([les benchmarks](benchmarks.md#les-pages-dun-kind-par-les-ids-de-ses-choses-2026-11-26-de-10-000-à-1-000-000-de-choses)) :
  24 à 34 µs à toute profondeur et toute taille, là où elle lisait tout le kind avant (81 à 99 ms à cette taille) ; la
  keyset query de PostgreSQL lit le B-tree de sa clé primaire à partir du curseur.
- Les fenêtres sont le travail du moteur sur 990 000 faits, à une charge de 2,5 à 5,9 ([les
  benchmarks](benchmarks.md#les-fenêtres-et-each-2026-11-26-à-1-million-de-faits)) : un seul passage par fenêtre sur des
  lignes triées une fois, des sommes exactes retirées quand un frame glisse ; une page lit les lignes avant elle en un
  seul passage, aucune triée. Le `LATERAL` de PostgreSQL avec un index sur `(client, date)` lit 3 lignes par client, là
  où Cepheus, sans index de deux propriétés, lit chaque facture une seule fois (1,2 fois plus vite que le
  `row_number()` de PostgreSQL sur elles) ; avec un, la date `within` le client, il lit lui aussi 3 lignes par client,
  1,8 fois plus vite que le `LATERAL` ([les
  benchmarks](benchmarks.md#un-index-de-deux-propriétés-2026-11-26-à-1-million-de-faits), 21 tours à une charge de 2,1
  à 4,2).

Les questions où PostgreSQL était plus rapide, avec les binaires de main et maintenant ([les benchmarks](benchmarks.md#les-cas-que-postgresql-gagnait-encore-2026-11-26-à-1-million-de-faits)) :

![Une ligne par question, sur une échelle logarithmique de combien de fois un côté est plus rapide, un point gris pour les binaires de main et un point en couleur pour maintenant, une flèche du premier au second. Les flèches vont à droite, vers Cepheus, sauf une qui bouge dans le bruit (Optional comme le serveur y répond, de 9,59 à 10,0 ms). Un rang d'un seul groupe passe de PostgreSQL 1,2 fois plus rapide à Cepheus 1,9 fois, de 100 et 10 000 groupes à Cepheus 3,1 et 1,8 fois, la dernière facture de chaque client à Cepheus 1,3 fois, une cascade de 100 lignes à Cepheus 1,4 fois, l'intervalle de Less avec chaque valeur à moins de 10 % ; PostgreSQL reste plus rapide sur le check de Less avec chaque valeur (2,3 fois, contre 3,0), Optional avec chaque valeur (1,2, contre 1,4), les 3 dernières de chaque client par LATERAL (2,0, contre 2,5) et une cascade de 10 000 lignes (4,2, contre 5,8).](images/bench-pg-won.svg)

Les mêmes questions avec chaque valeur faite, dans le même périmètre des deux côtés, et les cascades, mesurées depuis
([les benchmarks](benchmarks.md#les-lignes-avec-chaque-valeur-faite-et-les-cascades-2026-11-26-à-1-million-de-faits)) :

![Une ligne par question, sur une échelle logarithmique de combien de fois un côté est plus rapide, un point gris pour les binaires de main et un point en couleur pour maintenant, une flèche du premier au second. Avec chaque valeur faite, le check de Less : Cepheus, 1,5 fois (PostgreSQL 1,1 avant) ; l'intervalle de Less : Cepheus, 1,6 fois (1,3 avant) ; Optional sur chaque client : Cepheus, 2,0 fois (1,1 avant). Le moteur seul : Cepheus, 1,6 fois (à peu près pareil avant), Cepheus, 2,4 fois (1,9 avant) et Cepheus, 2,1 fois (1,3 avant). Une cascade de 100 lignes : Cepheus, 1,3 fois (1,2 avant) ; un clear de 10 000 notes : Cepheus, 14 fois (9,3 avant) ; une cascade de 10 000 lignes : PostgreSQL, 3,4 fois (4,0 avant).](images/bench-rows.svg)

## Chaque tutoriel en une ligne

| Problème | Cepheus | PostgreSQL | La différence |
|---|---|---|---|
| [des numéros de facture sans trou](#1-des-numéros-de-facture-sans-trou) | `Incr` dans le numéro, dans le groupe de la facture | `SEQUENCE` (des trous) ou une ligne de compteur (un lock jusqu'au commit) | aucun trou et aucun lock : les groupes partagent le fsync |
| [un job pris une seule fois](#2-une-file-de-jobs-où-chaque-job-est-pris-une-seule-fois) | `Expect` le job en file | `FOR UPDATE SKIP LOCKED` | rien de verrouillé pendant le travail ; un balayage pour les workers arrêtés |
| [des données de test qui ne laissent rien](#3-des-données-de-test-qui-ne-laissent-rien) | `Fork` | `BEGIN` … `ROLLBACK` | rien ne bouge, pas même un compteur ; aucun lock |
| [des pages qui ne sautent jamais une ligne](#4-des-pages-qui-ne-sautent-jamais-une-ligne) | `Sort`, `Limit`, `After` | `OFFSET`, ou keyset à la main | le keyset intégré, l'égalité départagée par la ligne |
| [les clients sans facture cette année](#5-les-clients-sans-facture-cette-année) | `Not` | `NOT EXISTS` | un seul sens (pas de `NULL`), vivant avec `Watch` |
| [Lyon ou Paris, impayées ou contestées](#6-les-factures-de-lyon-ou-de-paris-impayées-ou-contestées) | `In`, `Or` | `IN`, `OR`, `UNION` | chaque alternative à partir de son propre index, aucune copie à retirer |
| [un stock jamais sous zéro](#7-un-stock-qui-ne-descend-jamais-sous-zéro) | `Incr` et une règle `Never` | `CHECK` et `UPDATE` | une contrainte sur n'importe quels faits, pas une ligne |
| [payées en retard, des prêts dans un intervalle](#8-les-factures-payées-en-retard-les-prêts-entre-25-et-3-) | `Less`, `Between` sur un float | `a < b`, `BETWEEN` | le totalOrder sur les floats |
| [les clients avec leur téléphone](#9-les-clients-avec-leur-téléphone-sils-en-ont-un) | `Optional` | `LEFT JOIN` | l'absent en dernier dans les deux sens, vivant avec `Watch` |
| [un client qui a des factures gardé](#10-un-client-qui-a-des-factures-ne-se-supprime-pas-les-lignes-dune-facture-partent-avec-elle) | `Link(to, onDelete)`, `Delete` | `REFERENCES … ON DELETE` | des liens toujours indexés dans les deux sens ; une cascade demande les droits du token, et est bornée |
| [un rapport mensuel à l'heure de Paris](#11-un-rapport-mensuel-des-ventes-par-client-dans-le-fuseau-horaire-de-lentreprise) | `Trunc(d, "month", zone =)`, `Sum`, `Avg`, `Count(c)` | `date_trunc(..., zone)`, `avg`, `COUNT(DISTINCT)` | les mêmes mois ; une moyenne de money est de la money ; vivant par différence |
| [la médiane des délais, la liste des produits](#12-la-médiane-et-la-dispersion-des-délais-de-paiement-la-liste-des-produits-de-chaque-facture) | `Median`, `Quantile`, `Stddev`, `Values` | `percentile_cont`, `stddev`, `array_agg`, `string_agg` | des sommes exactes : les mêmes bits dans n'importe quel ordre ; un sac de valeurs par groupe |
| [un total cumulé, une moyenne mobile, un relevé par pages](#13-un-solde-mensuel-avec-un-total-cumulé-lécart-au-mois-précédent-et-une-moyenne-mobile-sur-3-mois) | `Running(Sum(...))`, `Running(Avg(...), last = 3)`, `Prev` | `sum(...) OVER`, `avg(...) OVER (ROWS ...)`, `lag` | les lignes comptées une par une dans un ordre total ; le solde d'une page continue celui de la page d'avant, sans sous-requête |
| [les 3 dernières de chaque client, un classement](#14-les-3-dernières-factures-de-chaque-client-la-dernière-de-chacun-un-classement-des-clients-par-chiffre-daffaires) | `Each` avec `Limit`, `Rank`, `Running(Count())` | `LATERAL`, `row_number()`, `DISTINCT ON`, `rank()` | ni index ni table extérieure nécessaires ; les égalités ordonnées de même à chaque exécution |
| [les dernières de chaque client, dans un index](#15-les-dernières-factures-de-chaque-client-lues-dans-un-index-de-deux-champs) | `Date(within = "Client")`, les mêmes `Each` et pages | `CREATE INDEX ON invoice (client, date)`, `LATERAL`, un keyset | la même question, k lignes lues par client ; l'index tenu dans chaque run, lu dès que chaque run l'a |
| [chercher dans les notes, par rang](#16-chercher-dans-les-notes-des-factures-et-les-noms-des-clients-par-rang-avec-les-mots-surlignés-et-des-facets) | `Text(search = "en")`, `Match`, `Snippet`, un `Count` par statut | `tsvector`, GIN, `websearch_to_tsquery`, `ts_rank_cd`, `ts_headline` | BM25 ; un préfixe et un mot mal écrit trouvés dans l'index ; des comptes exacts à chaque groupe |
