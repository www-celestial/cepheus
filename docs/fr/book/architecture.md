# Sous le capot

Comment le moteur est construit, partie par partie, pour le lecteur qui veut savoir ce qui se passe quand un programme
écrit et lit. Le modèle qu'il sert est dans les [concepts](concepts.md), et ce qu'il promet dans les
[garanties](guarantees.md).

```text
client threads              the writer's domain                                  the disk
write db ops ─► queue ─► writer: resolves a batch on the working view
                         (types, new ids, one value, unique, Expect)
                                │ the batch's groups, encoded
                                ▼
                         syncer: one frame, pwrite, fsync ─────────────────► DIR/journal/<n>.seg
                                │
                                ▼
                         publishes the new view (one atomic store), wakes the clients of that frame

readers: view db ─► a view = the runs (pages of run files, through the cache), newest first + the delta (persistent maps)

a merge domain: the delta and the newest runs, merged in order ─► DIR/snapshots/<lo>-<hi>.run.tmp ─ fsync, rename ─►
                one run, at the first level that holds them all; the runs it replaced are removed
```

## Le journal : un write-ahead log

Un **write-ahead log** est un fichier où chaque changement est écrit, et rendu durable, avant de compter : après un
crash, la base le rejoue et ne perd rien de ce qui a été confirmé. Le log de Cepheus est le **journal** : un par base,
en fichiers segments de 64 MiB au plus, auxquels on ne fait qu'ajouter. Chaque groupe y est écrit une fois, déjà
vérifié et résolu : la recovery ne fait qu'appliquer les groupes dans l'ordre.

**Durable** veut dire sur le disque lui-même, pas dans la mémoire du système : une écriture n'est confirmée qu'après un
**fsync**, l'appel système qui ne revient qu'une fois que le disque tient les octets. Le journal est une suite de
**frames**, chacune l'unité d'une écriture et d'un fsync, qui ne tient que des groupes entiers : un groupe est donc dans
une frame ou dans aucune. Chaque frame porte un CRC-32C, une somme de contrôle que tout octet changé casserait, calculée
par l'instruction du processeur lui-même.

**Group commit.** Un fsync coûte autant pour un groupe que pour mille : les groupes qui arrivent pendant qu'un fsync
tourne attendent ensemble et partagent le suivant. Le writer travaille en deux étages : un thread *writer* vérifie et
résout les écritures qui attendent, pendant qu'un thread *syncer* écrit le lot en une frame, la force, publie la
nouvelle vue et répond aux clients de cette frame. Avec beaucoup de clients, la limite est le disque, pas le moteur.

## La recovery : torn writes et dommages

La **recovery** est ce que fait une ouverture après un crash : elle reconstruit l'état à partir des runs sur disque et
du journal qui les suit, en lisant les frames dans l'ordre et en vérifiant les CRC de chacune. Une frame qui ne se
vérifie pas est soit un **torn write**, une frame que la coupure de courant a interrompue pendant son écriture, jamais
confirmée, que la recovery coupe ; soit un **dommage**, des octets autrefois durables qui ont changé, que la recovery
refuse de jeter en silence : l'ouverture échoue avec `Damaged`, en nommant le fichier et la position. Les deux se
distinguent par des signes que la frame a été écrite en entier un jour, comme une frame valide après elle. Après un
fsync qui échoue, le writer s'arrête et coupe le journal à sa dernière frame durable : le disque reste la vérité.

## Les index : les runs et le delta

Une vue, ce sont deux choses :

- les **runs** : les faits tels qu'après les derniers merges, triés et compressés, dans des fichiers lus à travers le
  cache, du plus récent au plus ancien. Un run garde chaque fait dans trois ordres : par chose (tous les faits d'une
  facture ensemble), par propriété puis valeur (les choses dont la ville est Lyon) et par propriété puis chose (un
  champ de beaucoup de choses). Les textes sont numérotés une fois dans un dictionnaire ; une recherche, c'est quelques
  tests de bits et une recherche dichotomique, jamais le parcours d'une liste.
- le **delta** : les changements depuis le dernier merge, dans des **maps persistantes**, des arbres jamais modifiés sur
  place : un changement fait une nouvelle version qui partage avec l'ancienne chaque nœud qu'il ne touche pas.

Comme le delta est persistant et que les runs ne changent jamais, une vue est une valeur : en garder une ne coûte rien,
et un fork est une vue avec son propre delta.

## Les runs sur disque

Un **fichier run** tient un run : les changements d'une suite de groupes par-dessus l'état d'en dessous, en pages de 16
KiB, chacune avec son CRC dans la table des pages du fichier. Les runs d'une base forment une chaîne depuis le premier
groupe. Les runs sont des caches du journal : ils épargnent à un redémarrage le rejeu de tout ce qui les précède, et un
run qui ne se vérifie pas à l'ouverture est mis de côté et ses groupes rejoués depuis le journal : un run endommagé coûte
du temps, jamais un fait.

## Les merges : un log-structured merge-tree à leveling

Un **log-structured merge-tree** garde les écritures récentes dans une petite structure en mémoire, le delta, et les
déplace en bloc dans de grands runs triés sur disque, en fusionnant des runs triés au lieu de modifier des pages sur
place. Cepheus range ses runs en **niveaux**, chacun quatre fois plus grand que celui du dessus, et un run par niveau
(**leveling**), pour qu'une lecture visite peu de runs. Un merge démarre quand le delta tient 200 000 changements ; il
tourne dans un domain à lui, à côté des écritures, écrit le nouveau run dans un fichier au fil de l'eau, puis bascule
les vues dessus d'un coup. Un crash à n'importe quel moment laisse les runs d'avant ou les runs d'après, entiers (G12).
`snapshot` fusionne tout en un seul run.

## Grands groupes

Un chargement est le même `write`, en quelques grands groupes. Un groupe de 20 000 ajouts ou plus prend un chemin plus
rapide vers le même résultat : ses faits vont dans des tableaux compacts hors de la vue du garbage collector, sont
numérotés, triés sur plusieurs cœurs et fusionnés aussitôt dans un fichier run, pendant qu'un autre cœur écrit la frame
du groupe dans le journal. Au moindre doute, comme une valeur déjà prise, le groupe prend le chemin ordinaire, qui
décide comme toujours, erreurs comprises.

## Les pages et le cache

Les runs sont lus en pages de 16 KiB à travers un seul cache pour le processus, celui de Cepheus : sa taille est
`set_cache` (1 GiB par défaut, ou un huitième de la mémoire que le processus peut utiliser quand c'est moins). Chaque
page est vérifiée contre son CRC quand elle arrive du disque : une page endommagée n'est jamais servie, une erreur de
disque revient comme une erreur, et une base plus grande que la mémoire marche. Quand le cache est plein, les pages à
retirer sont choisies par **S3-FIFO**, une politique qui laisse partir les pages d'un long parcours sans chasser celles
qui sont lues encore et encore.

## Un seul writer, threads et domains

Chaque base a exactement un writer, tenu par un seul processus. Un seul writer, c'est pas de verrous entre writers,
pas de deadlock, et un ordre total des groupes sans trou, ce qui fait du journal un historique qu'on peut rejouer et
copier sur une replica. Des bases différentes écrivent en parallèle. OCaml 5 fait tourner du code en parallèle avec
des **domains**, chacun sur son cœur : les writers ont leurs propres domains, pour que le travail d'aucun client ne
les ralentisse, et les lecteurs lisent leurs vues depuis n'importe quel domain, sans verrou.

## Questions

Une question est une requête conjonctive : des patterns joints sur leurs variables
([concepts](concepts.md#les-questions)). Cepheus y répond par **Generic Join**, un join optimal dans le pire cas : il lie
une variable à la fois, chaque fois à partir du pattern qui offre le moins de candidats, lus comme des comptes exacts
dans les index, et ne garde un candidat que si chaque autre pattern sur cette variable l'accepte. Sur une chaîne de
patterns, il fait ce que feraient des recherches imbriquées dans les index ; sur un cycle, comme les triangles d'un
graphe, il ne construit jamais plus de lignes que la réponse ne peut en tenir. Chaque réponse sort une seule fois
(G11).

## Règles

Une règle dérive des faits à partir de faits (Datalog), et le writer garde les faits dérivés dans la vue, comme des
faits, à chaque groupe : après les changements propres du groupe, il décide quoi retirer et fait tourner les règles sur
ce qui a été ajouté, et les changements dérivés rejoignent la frame du groupe. Le rejeu les applique et n'évalue rien.
Un changement des règles est calculé en arrière-plan, comme un merge, et installé comme un seul groupe. Tout le
détail : [règles](rules.md).
