# Formats de fichier

Chaque fichier d'une base, octet par octet, tel que l'écrivent `src/journal.ml`, `src/group.ml`, `src/value.ml`,
`src/codec.ml` et `src/snapshot.ml`.

Tous les entiers sont little-endian (l'octet de poids faible d'abord). CRC est CRC-32C (Castagnoli), sous forme d'un
nombre de 32 bits non signé : le checksum d'iSCSI de la RFC 3720 (section 12.1), polynôme 0x1EDC6F41
(0x11EDC6F41 avec son terme en $x^{32}$, comme l'écrit la RFC), calculée bit-reflected (bits pris dans l'ordre inverse :
0x82F63B78), en partant de 0xFFFFFFFF et complémentée à la fin ; le CRC des 9 octets `123456789` est 0xE3069283, et les
exemples de la RFC 3720 (annexe B.4) donnent les valeurs qu'elle affiche, lues comme des nombres little-endian
(`test/unit.ml` les vérifie). L'instruction propre du processeur le calcule (`src/crc32c_stubs.c`) ; le format ne
dépend pas de la façon de le calculer.

## `DIR/cepheus`

`"cepheus database\n"` (17 octets) | identifiant (16 octets) | CRC des 33 octets d'avant (4 octets) : le format 1,
une base **étroite** (ses numéros de chose jusqu'à $2^{31} - 1$). Le format 2, une base **large** (jusqu'à
$2^{46} - 1$, ses runs au format 12) : `"cepheus database 2\n"` (19 octets) | identifiant (16 octets) | drapeaux u64
(bit 0 : large) | CRC des 43 octets d'avant (4 octets). Écrit avec un fichier temporaire (`DIR/cepheus.tmp`), fsync
(l'appel système qui attend que les octets écrits soient vraiment sur le disque), renommage, fsync du répertoire : une
fois à la création de la base, et une fois encore à son passage au format 2, avant la première frame ou le premier run
qui en a besoin (le groupe qui crée un numéro au-delà de $2^{31} - 1$, ou `cepheus widen DIR`). Les deux états sont
ceux de F1 (Rae et al., « Online, Asynchronous Schema Change in F1 », VLDB 2013) : un binaire d'avant les numéros
larges lit le format 1 et refuse le format 2 à sa première lecture (`DIR/cepheus is not a Cepheus database file`),
avant de toucher un autre fichier ; celui-ci refuse un format au-delà de 2, en disant qu'il est plus récent.

## `DIR/lock`

Un fichier vide, créé à la première ouverture. Une ouverture prend sur lui un lock `lockf` exclusif (`F_TLOCK` : il
échoue aussitôt plutôt que d'attendre) et le garde jusqu'à `close`, ou jusqu'à ce que le processus meure et que le noyau
le libère.

## `DIR/closed`

Vide. Laissé par une fermeture propre (chaque frame et chaque nom durables, aucun fsync en échec) et supprimé par
l'ouverture suivante, qui saute alors les fsyncs dont a besoin une recovery après un crash (G5 ; la recovery : la
remise en état à l'ouverture, en relisant le journal). Sa création n'est pas forcée sur le disque, ni sa suppression,
sauf dans une base qui a `shared`, où l'ouverture force le répertoire avant d'écrire quoi que ce soit (un marqueur
qu'une coupure de courant ferait revenir laisserait continuer une ouverture sans le buffer du serveur).

## `DIR/shared`

Vide. Créé par la première ouverture de la base par un serveur, dont le commit buffer (l'endroit où le serveur copie
les frames de plusieurs bases pour les confirmer par un seul fsync) force le journal à partir de là
([le serveur](server.md#plusieurs-bases-un-seul-fsync--le-commit-buffer)), et gardé tant qu'un serveur l'ouvre ; supprimé
par une ouverture dans le processus même d'un programme (`Cepheus.open_`) après une fermeture propre. Sa création et sa
suppression sont forcées (le fsync du répertoire). Une ouverture dans le processus même d'un programme refuse une base
qui a `shared` et pas `closed` (`Busy`) : ses frames confirmées les plus récentes peuvent n'être que dans
`DATA/server.wal.1` ou `.2`, les fichiers du serveur.

## `DIR/erasures`

Les effacements notés et pas encore compactés ([effacer](api.md#effacer--le-droit-à-loubli)) : présent seulement
tant qu'il y en a.

```text
"cepheus erasures\n" | count int | each: group int | thing int | kind string | CRC-32C of the bytes before u32
```

Écrit entier dès qu'un groupe d'effacement est durable (et par une ouverture qui en rejoue un, avant qu'un run tienne
son groupe) : à côté (`DIR/erasures.tmp`), forcé, renommé par-dessus, le répertoire forcé. Le compactage le supprime
une fois ses effacements faits ; un crash avant le laisse, et l'ouverture suivante compacte à nouveau. Un fichier qui
ne se vérifie pas est un dommage (l'ouverture refuse).

## Segment de journal `DIR/journal/<first group, 20 digits>.seg`

```text
header, 40 bytes:  0 magic "CPHJ" (0x4A485043) u32 | 4 format u32 (2) | 8 database id, 16 bytes
                   | 24 first group u64 | 32 zero u32 | 36 CRC of bytes 0..36 u32
frames, one after the other:
  header, 28 bytes: 0 magic "CPHF" (0x46485043) u32 | 4 body length u32 | 8 first group u64 | 16 group count u32
                    | 20 body CRC u32 | 24 CRC of bytes 0..24 u32
  body: the groups, each encoded as below
  trailer, 16 bytes: 0 body length u32 | 4 body CRC u32 | 8 header CRC u32 | 12 magic "CPHT" (0x54485043) u32
```

Le corps d'une frame (un bloc du journal écrit d'un seul tenant) fait au plus 256 MiB (268 435 456 octets,
`Journal.max_body`) : le writer refuse un groupe dont le codage le dépasserait (`Invalid`), et la recovery prend un
champ de longueur plus grand pour un en-tête qui ne se vérifie pas. La recovery lit un segment à travers une fenêtre de
4 MiB (`Journal.window`) : une frame qui y tient est vérifiée et décodée là où elle se trouve, une plus longue est
vérifiée par son CRC morceau par morceau (`Crc32c.extend`) et lue en entier seulement quand ses groupes doivent être
rejoués.

Une frame est écrite en un seul `pwrite` et forcée, sauf celle d'un grand groupe, qui est seul dans sa frame et écrit par
morceaux à mesure de son codage, à côté de son merge : le corps d'abord (forcé tous les 32 MiB en route), puis
l'en-tête, puis le trailer (la fin de frame), puis le fsync. Les octets sur le disque sont les mêmes dans les deux cas ;
l'ordre compte pour un crash : avant l'en-tête, les morceaux ne forment pas une frame et la recovery les coupe comme
une fin torn (écrite en partie seulement) ; après lui, la frame se vérifie, et un trailer manquant est reconstruit à
partir de son en-tête. Un trailer n'est jamais écrit avant son en-tête (derrière un en-tête qui ne se vérifie pas, un
trailer qui se vérifie se lirait comme un dommage).

Un segment est créé avec son en-tête, forcé, et son répertoire forcé, avant qu'aucune frame y entre. Un nouveau segment
commence quand la frame suivante ferait passer le segment courant au-delà de 64 MiB (67 108 864 octets) ; il est créé
avant que l'ancien soit fermé, pour qu'un échec laisse le journal sur l'ancien segment. Le compactage d'un effacement
en commence un aussi, sans rien en vol, pour que chaque segment d'avant soit scellé.

**Le compactage d'un effacement** est la seule fois où un segment est réécrit (à côté de l'ancien, `NAME.seg.tmp`,
forcé, renommé par-dessus, le répertoire forcé, comme la conversion du format 1 plus bas) : chaque segment scellé qui
tient un changement d'un fait effacé (un changement de la chose x, d'une propriété du kind k, dans un groupe jusqu'à
celui de l'effacement, d'un fait absent de l'état actuel) est écrit avec le même en-tête et les mêmes frames, les
groupes de chaque frame codés à nouveau sans ces changements. Chaque groupe reste, avec son numéro, son heure, `by`,
`why` et ses nouvelles choses ; un groupe qui a perdu des changements tient d'abord la **trace** (kind 6 sur la chose
0, kind `""`), qui n'efface rien. Un segment sans tel changement n'est pas écrit : un compactage refait (après un crash)
n'écrit rien de plus. Les runs reprennent dans le segment le plus récent, après la rotation, dont les offsets ne
bougent jamais.

## Un groupe

Les varints sont en LEB128 (des entiers de longueur variable : 7 bits par octet, les bits de poids faible d'abord) ;
« int » est un varint en zigzag (0, -1, 1, -2... → 0, 1, 2, 3...).

Un groupe est codé en **colonnes** (format de journal 2) : son en-tête, les textes qu'il utilise (chacun une fois),
puis ses changements comme des colonnes de nombres, une colonne pour les sortes, une pour les choses, une pour la
colonne de la valeur de chaque changement, puis chaque colonne de valeurs. Les changements gardent leur ordre : le
replay (la relecture du journal) les applique l'un après l'autre, et un groupe peut tenir deux changements d'un même
fait (un fait ajouté, puis retiré, dans la même écriture), ou les faits d'une propriété retirés avant la propriété
elle-même.

```text
number varint | time int (ms) | by int | why string | first new thing varint | count of new things varint
| count of changes n varint
| if n > 0:
    texts:   count varint | each text: string        (the group's texts, each once, in order of first use)
    columns: count varint | each: property varint | tag byte
    kinds:   n ints (a column, below): the kind of each change
    things:  n ints: the thing of each change
    cols:    n ints: the column of each change's value, a place in the list above
    then each column's values, in the order of its changes:
      tag 1 (Float): 8 bytes each (the IEEE bits)
      any other tag: an int column of its values: Int, Date, Money, Link: the number; Bool (tag 2): 0 or 1;
                     Text (tag 4): the text's place in the group's texts
kind   = 0 an asserted fact retracted | 1 a fact asserted | 2 a fact derived by a rule | 3 a derived fact without a
         proof any more | 4 a derived fact now asserted too | 5 an asserted fact retracted that a rule still derives
         | 6 an erasure's marker (not a fact): thing x, property 11 (cepheus/erase), the kind's name as a Text; first
         in its group, replayed first (x's asserted facts of the kind removed)
tag    = Value.encode's byte: 0 Int | 1 Float | 2 Bool | 4 Text | 5 Date | 6 Money | 7 Link (one column a
         property and tag: a property's values are all of its type, so one column a property in practice)
string = length varint | bytes (UTF-8 by convention; Cepheus does not look inside)
```

**Une colonne d'entiers** de m nombres est codée en blocs de 128 (le dernier plus court). Chaque bloc est un octet (les
bits 0-6 la largeur w en bits, au plus 63 ; le bit 7 le mode), puis :

- mode 0, un **frame of reference** (une base et une largeur) : la plus petite valeur $b$ du bloc (un int), puis chaque
  valeur moins $b$ en $w$ bits ;
- mode 1, des **deltas** : la première valeur (un int), la plus petite différence $d$ entre une valeur et celle d'avant
  (un int), puis pour chaque valeur suivante sa différence avec celle d'avant moins $d$, en $w$ bits.

Le codeur prend le mode qui rend le bloc le plus court. Les champs de $w$ bits se suivent, little-endian : le champ $i$
tient les bits $i \cdot w$ .. $i \cdot w + w - 1$ du flux de bits du bloc, le bit $k$ du flux étant le bit $k \bmod 8$ de l'octet $\lfloor k / 8 \rfloor$ ;
le bloc finit à son dernier octet entier. Les différences sont prises modulo $2^{63}$, comme reviennent à zéro les
entiers de 63 bits du moteur, donc n'importe quelles valeurs reviennent exactement (un bloc qui tient à la fois le plus
petit et le plus grand int prend 63 bits par valeur).

La frame d'un grand groupe est codée par la même fonction à partir des tableaux du groupe ; ses octets sont donc ceux
qu'écrit `Group.encode` pour le même groupe ; de même pour la frame d'un changement des règles dont les faits dérivés
sont dans un run à eux, ces faits lus dans les colonnes du run
([règles](rules.md#les-changements-des-règles-en-arrière-plan)). À 10 M de faits, le premier groupe du chargement (9,4 M
de changements) prend 21,6 MB au format 2, contre 94,1 MB au format 1 ([benchmarks](benchmarks.md)).

Un **changement du schéma** ([changer ses données](changes.md)) est fait de groupes comme les autres, sans nouveau
format : son état est fait de faits des choses de propriété, `cepheus/was` (propriété 13, un texte, plusieurs : les
anciens noms) et `cepheus/migration` (propriété 14, un texte, un seul) : `fill P S HOLDER UNTIL CURSOR` sur la
nouvelle propriété d'un changement de type pendant qu'elle se remplit (l'ancienne propriété P, le tampon S, le
détenteur du bail et sa fin en millisecondes, la dernière chose convertie, -1 une fois le parcours fait),
`migrated Q` sur une ancienne propriété qu'il a retirée (Q la nouvelle), `dropped` sur une propriété abandonnée ; un
suffixe ` left` une fois que le balayage a laissé des faits qu'un lien en `refuse` garde. Le nom d'une propriété
retirée est `N~P` (P son id), son ancien nom N en `cepheus/was` ; la propriété d'un remplissage est `N~new`, son
tampon `N~stamp`. Une version d'avant elles lit un tel journal jusqu'au premier groupe qui utilise la propriété 13 ou
14, et s'arrête là (« damaged: group N uses property 14, which does not exist »), comme avec `cepheus/search` plus
bas : rien n'est perdu, et cette version l'ouvre de nouveau (vérifié avec le binaire de main, 4576475, sur une copie
d'une base renommée, retypée et abandonnée par `cepheus migrate`).

Le **format 1** codait les changements l'un après l'autre (`kind byte | thing varint | property varint | value`, la
valeur comme un octet de tag puis son varint ou sa chaîne). Un journal au format 1 est **converti une seule fois à
l'ouverture**, avant que quoi que ce soit le lise : chaque segment de ce format est réécrit au format 2, ses frames
telles qu'elles étaient (le même premier groupe et le même compte chacune, leurs corps codés à nouveau), écrit à côté
de l'ancien (`NAME.seg.tmp`), forcé, renommé par-dessus, et le répertoire forcé. Un crash pendant la conversion laisse
chaque segment entier dans un format ou dans l'autre ; l'ouverture suivante convertit le reste et supprime un
`.seg.tmp` resté là. Pour les trouver, l'ouverture lit l'en-tête de 40 octets de chaque segment, et rien de plus d'un
segment au format 2. Une frame au format 1 qui ne se vérifie pas est coupée si c'est la fin torn du segment le plus
récent (rien qui se vérifie n'est écrit après elle) et refusée comme dommage sinon, comme le décide la recovery. Les
runs d'une base au format 1 sont des formats 5 et 6, que l'ouverture met de côté (plus bas) : les offsets qu'ils
nomment dans les anciens segments ne servent donc jamais.

## Run `DIR/snapshots/<lo, 20 digits>-<hi, 20 digits>.run`

Un run tient les changements des groupes lo+1 .. hi par-dessus l'état au groupe lo (lo = 0 : un bottom run, tout
l'état à hi). L'état de la base sur disque est une chaîne de runs depuis 0, chacun reposant sur la fin de celui d'en
dessous, plus le journal après le plus récent. Le format 11 tient chaque fait trois fois : par chose, par propriété et
valeur, et par propriété et chose (le **column order** : les lignes de chaque propriété à part, dans l'ordre des
choses), et, pour chaque propriété texte, ses textes distincts dans l'ordre de leurs octets (le **text order** :
`Prefix`), et, pour chaque paire de propriétés déclarée (`cepheus/within`,
[`Cepheus.within`](api.md#un-index-de-deux-propriétés--within)), les choses de chaque valeur de l'une dans l'ordre de
leurs valeurs de l'autre (les **pairs**, les paires), et, pour chaque propriété texte cherchable (`cepheus/search`,
[`Cepheus.search`](api.md#recherche--un-index-de-mots)), les choses dont les valeurs tiennent chaque mot (les **search
entries**, les entrées de recherche). Il code chaque section en **frame of reference** (Goldstein et al. 1998,
Zukowski et al. 2006) : un bloc de valeurs est rangé comme une base et, pour chaque valeur, sa différence avec la base
en autant de bits qu'en demande la plus grande différence du bloc (le bit packing des colonnes du journal, plus haut) ;
toute valeur se lit en $O(1)$ sans décoder ses voisines.

```text
header, 4096 bytes:  0 magic "CPHS" (0x53485043) u32 | 4 format u32 (11; 12 in a wide database) | 8 database id, 16 bytes
  | then u64 fields from 24: hi | lo | level | next thing | journal segment | journal offset | journal group at that
    offset | first text id s0
  | part a: rows n | thing range ne | things k | properties np | texts ns | text bytes | hash bits | its 26 section
    offsets (below, the last one the part's end)
  | part t: rows n | thing range ne | things k | properties np | its 26 section offsets
  | layout length | file pages P
  | 608 CRC of the page table u32 | 612 CRC of bytes 0..612 u32 | zeros to 4096
pages: P pages of 16 KiB at 4096 + 16384 f
page table, at 4096 + 16384 P: for each page k of the layout (ceil(layout length / 16384) of them), 8 bytes: the file
  page f that holds it (u32; 0xFFFFFFFF: none, the page reads as zeros) | the page's CRC-32C (u32)
```

**La disposition et le fichier.** Un merge (la fusion de runs triés en un seul) ne connaît ses comptes qu'une fois
fini ; il dispose donc un run selon des bornes supérieures de chaque section (tirées des lignes, des choses et des
textes de ses sources) : la disposition est un espace d'adresses où chaque section a sa place. Seules les pages de la
disposition qui tiennent des octets vont dans le fichier, serrées dans l'ordre où le merge les a finies ; la page table
dit où se trouve chacune. Un run prend donc sur le disque les octets qu'il tient (le bottom run de 10 M de faits :
54,4 MB dans le fichier pour une disposition de 1 118 MB), et aucun support des fichiers creux (sparse files) par le
système de fichiers n'est nécessaire. Une page de la disposition qu'aucune page du fichier ne tient se lit comme des
zéros ; aucune lecture d'un run n'en atteint jamais une, sauf au-delà du dernier champ d'une section.

**Les sections d'une partie**, dans cet ordre, chacune à un multiple de 8 octets :

```text
erank   (ceil(ne/32) + 1) u64     the rank table of things
tdir    (thing blocks + 1) u64    the byte offset of each thing block from tdata; the last, the end of the last block
tdata                             the thing blocks
poff    (np + 1) u64              the first row (by property) of each property; the last, n
pblk    (np + 1) u64              the first row block of each property
pdist   np u64                    the distinct values of each property
pidx    np x 32 bytes             each property's value index: vlo i64 | first rank word u64 (-1: no index)
                                  | rank words u64 | first offset block u64
vdir    (row blocks + 1) x 16     each row block: its byte offset from vdata u64 | its first value i64
vdata                             the row blocks
vrank   u64 words                 the value indexes' rank tables
vmh     16 bytes a block          the value indexes' row offsets (a monotone sequence, below): block headers
vmb                               their bits
smh     16 bytes a block          the texts' byte offsets (a monotone sequence): headers
smb                               their bits
sblob   text bytes + 8            the texts, one after the other
shash   4 x 2^hash bits           the texts' hash table (u32: a text's index from s0, plus 1; 0: empty)
cp      np x 64 bytes             each property's column: tlo | rank | words | q0 | dir | data | mh | mb (u64 each)
crank   u64 words                 the columns' rank tables
cdir    16 bytes a block          the columns' block directories
cdata                             the columns' values
cmh     16 bytes a block          the columns' row offsets (a monotone sequence): headers
cmb                               their bits
tord    (np + 1) u64, then u32s   the text order: each property's first entry (the last, the count of all), then the
                                  distinct texts of each text property's rows in the part, as text ids, in the order
                                  of their bytes (part t: only the np + 1 zeros)
pairs   8 + 96 q bytes, tables    the pairs (format 10): their count q, an entry each, then each one's tables (below)
search  16 + 64 q bytes, ...      the search entries (format 11): their count q, an entry each, each one's segments,
                                  then the segments' term blocks (below)
```

**Le text order** (format 9). Le merge rassemble les numéros de texte distincts de chaque propriété texte pendant
qu'il écrit les lignes de cette propriété (dans l'ordre des valeurs, donc chaque numéro une fois), lit chaque texte une
fois, les trie par leurs octets (UTF-8 : l'ordre de leurs code points, les numéros Unicode de leurs caractères), et
écrit les numéros. Les textes qui commencent par un préfixe en forment un seul tronçon, trouvé par deux binary searches
(des recherches par moitiés successives), chaque étape un texte lu à travers le cache ; les textes d'une vue qui ont un
préfixe sont l'union du tronçon de chaque run et des textes de la propriété dans le delta (au plus un seuil de merge
d'entre eux, regardés un par un) : un sur-ensemble des textes que tiennent ses faits, que le join (la jointure des
patterns de la question) vérifie ensuite. Quatre octets par texte distinct et par run.

**Les pairs** (format 10). Pour chaque paire que le schéma déclare quand le merge écrit le run (`p2 cepheus/within
p1` : p1 et p2 des propriétés à une valeur d'une même kind, p2 un int, une date, de la monnaie, un lien ou un bool,
dont les mots gardent l'ordre des valeurs), les lignes (w1, w2, e) des choses e dont le run change la paire : dans la
partie a, telles qu'elles sont à la fin du run (w1 la valeur de p1 de e, w2 sa valeur de p2), quand e tient les deux
là et qu'elles diffèrent de celles d'en dessous du run ; dans la partie t, telles qu'elles sont en dessous du run,
quand e y tenait les deux et qu'elles diffèrent à sa fin. Un run n'ajoute donc que des paires absentes en dessous de
lui et ne retire que des paires présentes en dessous de lui, comme ses faits ; un bottom run tient dans sa partie a la
paire de chaque chose qui a les deux, et rien dans sa partie t. Les lignes sont triées par (w1, w2, e) : les choses de
chaque valeur de p1 dans l'ordre de leurs valeurs de p2, à égalité par chose (Graefe, « Modern B-Tree Techniques »,
2011 : une clé de deux colonnes).

```text
pairs (at the part's 24th offset, to the 25th):
  0 q u64                      the pairs the part holds, by p2
  8 q entries of 12 u64:       p1 | p2 | rows n | groups g | w1 headers | w1 bits | first rows' headers | first rows'
                               bits | dir | data | 0 | 0  (each table's byte in the run; g = 0 when n = 0)
  each pair's tables, in that order, each at a multiple of 8:
    w1           the groups' values of p1, strictly increasing: a monotone sequence (below) of g entries
    first rows   a monotone sequence of g + 1 entries, from 0 to n: group j's rows are first(j) .. first(j + 1) - 1
    dir          24 bytes a block of 128 rows (the last one shorter): its least w2 i64 | its least thing i64 | the byte
                 of its bits from data lsl 16 lor ww lsl 8 lor we (u64)
    data         each block: its rows' w2 - least w2 in ww bits each, to a whole byte, then their e - least thing in
                 we bits each, to a whole byte (fields of w bits as the columns', w at most 63)
```

La section a la place d'une borne des lignes de chaque paire (les faits de p1 et p2 que prend le merge, une ligne par
chose au plus), chaque table la place de cette borne ; seuls les octets qu'elle tient vont au fichier. Une vue ne lit
une paire que quand le schéma la déclare et que chacun de ses runs la tient dans sa partie a (un run du format 9, ou
écrit pendant que la paire n'était pas déclarée, n'en tient aucune : le join ordinaire répond aux questions, avec les
mêmes lignes). Une ligne (w1, w2, e) d'un run est celle de la vue quand aucun run plus récent ne la tient dans sa partie
t et que le delta n'a aucun changement du p1 ou du p2 de e ; celles du delta lui-même sont celles de la vue
(`Store.pair_from`). Les lignes d'un w1 se trouvent par une binary search des valeurs des groupes ($O(\log g)$ champs,
puis deux offsets), celles à partir d'une valeur de w2 par une autre dans les lignes du groupe ; « les 3 dernières
factures de chaque client » lit 3 lignes par client. 245 000 factures prennent 1,9 Mo (7,8 octets par ligne : des dates
de 38 bits, des choses de 18).

**Les entrées de recherche** (format 11). Pour chaque propriété texte que le schéma déclare cherchable quand le merge
écrit le run (`p cepheus/search "fr"` : [`Cepheus.search`](api.md#recherche--un-index-de-mots)), les valeurs de p
d'une chose sont son **document**, que l'analyzer (ce qui change un texte en termes) coupe en termes (des stems, la
racine commune des formes d'un mot, passés par le folding :
[internals](internals.md#la-recherche-plein-texte-analyze-postings-sread-sbuild-search--le-plugin-cepheus_search)). Le run tient les **entrées** du
document : pour chaque terme t du document, (t, chose) avec le compte du terme dans le document, tf, la longueur du
document, dl, et les positions du terme ; pour la norme, le terme "", ("", chose) avec dl ; pour chaque mot tel qu'il
est écrit, passé par le folding mais sans stemmer (les recherches par préfixe et les recherches fuzzy, qui tolèrent
quelques fautes, le cherchent), (clé du mot, chose) sans rien de plus. Comme les faits et les paires : la partie a
tient les entrées des choses dont le run change le document, telles qu'elles sont à sa fin, quand elles diffèrent de
celles d'en dessous du run ; la partie t ces entrées telles qu'elles sont en dessous du run, quand elles diffèrent à sa
fin. Un run n'ajoute
donc que des entrées absentes en dessous de lui et ne retire que des entrées présentes en dessous de lui, et chaque
compte dont un score a besoin (les choses qui tiennent un terme, les documents, la somme de leurs longueurs) est une
somme des comptes des runs et de ceux du delta, exacte à chaque vue, quelle que soit la disposition des runs.

```text
search (at the part's 25th offset, to its end; empty when no property is searchable):
  0 q u64                      the properties it indexes, by id
  8 H u64                      the byte of its body from the section's start
  16 q entries of 8 u64:       p | its analyzer's code (fr 1, en 2, simple 3) | the analyzer's version | segments m |
                               the byte of its first segment's entry from the section's start | 0 | 0 | 0
  then each segment's entry, 8 u64: terms T | term blocks B | the byte of their directory from the body | its least
                               thing | its greatest thing | 0 | 0 | 0
  H the body: each segment's term blocks, then their directory (B u64: each block's byte from the body)
term block (up to 64 terms in the order of their bytes):
  count c (varint) | the records' bytes (varint) | c records: the term, coded from the one before it (the bytes it
  shares with it, the rest's length, the rest: varint, varint, bytes; the block's first shares none) | its entries n |
  a sum (dl for the norm "", tf otherwise) | its list's bytes (varints) | then the c lists, one after the other
a word's key:  0x01 | the word | 0x00 | k, the bytes the term shares with the word's start (u8) | the term's rest
a list of n entries:
  n <= 4   n, then each entry: its thing's difference from the one before (the first whole) | tf | dl | its
           positions, each its difference from the one before (varints; a word's: its thing alone)
  n > 4    n, then the things, tf, dl as columns (blocks of 128, a frame of reference or deltas, as the journal's
           columns), P the positions (varint), and every entry's positions as differences in one column
           (a word's list: its things alone; the norm's: tf 0 and no position)
```

Les segments d'une partie tiennent des intervalles de choses croissants et disjoints, si bien que les entrées d'un
terme dans une partie sont ses listes dans l'ordre des segments. Un merge qui prend des runs qui tiennent tous les
entrées de p les copie, terme après terme, la place la plus récente d'une entrée décidant de son état, comme pour les
faits : un terme qu'un seul run tient est copié tel que sont ses octets, les autres décodés, fusionnés et codés de
nouveau ; les nouveaux documents d'un grand groupe sont analysés par le merge sur jusqu'à 4 domains. Un bottom merge
qui prend un run sans les entrées de p (écrit avant que p soit déclarée cherchable, ou du format 10) analyse de nouveau
chaque document de p, 4 MiB de texte à la fois, un segment chacun. Un terme de 65 536 entrées ou plus dans ses sources
est lu et écrit en flux (stream), un bloc de 128 à la fois : sa mémoire est celle de ses octets codés ; un grand groupe
mergé seul est lui aussi analysé 4 MiB de texte à la fois, un segment chacun. Une vue ne lit les entrées de p que quand chacun
de ses runs les tient dans sa langue et sa version ; jusque-là, un `Match` sur p analyse ses faits (les mêmes lignes
et les mêmes scores, plus lentement). La place de la section est sa taille exacte : elle est faite avant que le run
soit disposé, dans un spool (en mémoire, puis dans un fichier à côté du run au-delà de 16 MiB).

La partie a tient les faits que le run ajoute, la partie t les faits des runs d'en dessous qu'il retire (vide dans un
bottom run) ; un run n'ajoute que des faits absents en dessous de lui et ne retire que des faits présents en dessous de
lui, donc chaque compte d'une vue est une somme des comptes des runs. La partie t n'a pas de textes (ns 0). Un run
tient les textes s0 .. s0+ns-1 : ceux enregistrés entre le run d'en dessous et lui. Un mot de valeur est la valeur
elle-même pour int, date, money, link et bool (0/1), un numéro de texte pour text, et le numéro de texte de ses 8
octets IEEE pour un float.

**Par chose.** `erank` est une rank table (Jacobson 1989) : le mot $j$ tient, dans ses 32 bits de poids faible, lesquelles
des choses $32j$ .. $32j + 31$ la partie tient, et dans ses 32 bits de poids fort combien de choses elle tient sous $32j$ ;
le dernier mot tient $k$. Le slot (la place) de la chose $e$ est son rank. Les slots sont groupés en **thing blocks** (blocs
de choses) de 128 (le slot $s$ est dans le bloc $\lfloor s / 128 \rfloor$). Dans un bloc, une propriété que chaque slot a au plus une fois est
un **champ** du record de chaque slot quand cela ne prend pas plus de bits qu'une colonne à elle (le client, la date,
le statut et le total d'une facture : une recherche lit un seul champ du record de la facture) ; toute autre propriété
est une **colonne** du bloc (les offsets de ses slots et ses valeurs : les follows d'un client, ou les propriétés des
quelques clients parmi un bloc de factures).

```text
thing block (at tdata + tdir[s / 128]; a block that fits in a page never crosses one: the merge starts it on the next
page otherwise):
  0 B u16 (its slots) | 2 m u16 (its entries) | 4 hv u8 (1: a record's first bit says its slot has values in a
  column) | 5 zero bytes to 8 | 8 R u32 (the bits of a record) | 12 zero u32
  | 16: m entries of 16 bytes, by property: p u16 | wv u8 (bits a value, the flag included) | mode u8 (bit 7: each
        value's lowest bit is its derived flag; bit 6: a field of the records, bit 5: with a bit "present" before it;
        otherwise bits 0-5: bits of a residual, 0 when every slot has c values) | c u32 (a field: its bit in a record;
        a column: the least count) | base i64 (the least value)
  | m u32: each column's data, its byte from the block's start (0 for a field)
  | at 16 + 20 m, rounded up to 8: B records of R bits: [the "has values in a column" bit] then each field
  | each column's data: B + 1 residuals of wr bits (when wr > 0), then its values, by slot, sorted within a slot
```

Un champ est la différence de sa valeur avec la base de l'entrée, après un bit « présent » quand un slot n'a pas la
propriété. Le slot $k$ d'une colonne a les valeurs $c k + \mathit{res}_k$ .. $c (k+1) + \mathit{res}_{k+1} - 1$ de la colonne (pas de résidus quand chaque slot
a $c$ valeurs). Une valeur marquée comme dérivée (celle d'une règle, pas affirmée : [règles](rules.md)) garde son
drapeau dans le bit le plus bas de ses bits de valeur ; une entrée sans valeur dérivée n'y dépense aucun bit. Les
valeurs d'un slot pour une propriété sont contiguës et triées, donc un test d'appartenance est une recherche
dichotomique sur des champs de largeur fixe. Une chose qui a des milliers de valeurs fait un bloc plus grand qu'une
page : son en-tête (quelques centaines d'octets) est copié une fois par recherche et le reste lu dans les pages champ
par champ, donc une recherche reste en $O(\log n)$.

**Par propriété.** `poff[p]..poff[p+1]` sont les lignes de la propriété p (mot de valeur, chose), triées par valeur
puis par chose ; `pdist[p]` compte ses valeurs distinctes. Les lignes de chaque propriété sont coupées en **row
blocks** (blocs de lignes) de 128 (le premier de la propriété p est le bloc `pblk[p]`) ; un bloc ne traverse jamais une
page :

```text
row block (at vdata + vdir[j].offset; its first value vdir[j].first):
  0 wv u8 (bits a value, the flag included) | 1 fl u8 (1: each value's lowest bit is its derived flag)
  | 2 wt u8 (bits a thing) | 3 gaps u8 | 4 the least thing u32 (format 12: 4 zeros, 8 the least thing u64)
  | 8 (format 12: 16): the values, each its difference from the block's first value in wv bits (sorted, so the block's first is its
    least), rounded up to a byte | then the things, wt bits each:
      gaps 0: each its difference from the least thing;
      gaps 1: a row whose value is the row before's: its thing minus the thing before minus 1; the other rows: their
              thing minus the least (the writer takes this coding when it takes fewer bits: long runs of one value)
```

Une propriété a un **value index** quand sa rank table prend au plus 2 octets par ligne (ou 4 KiB) : liens, textes,
dates, petits entiers. `pidx[p]` donne vlo, la plus petite valeur que le merge pouvait rencontrer pour $p$, et ses mots de
rank dans `vrank` : le mot $j$ dit lesquelles des valeurs $\mathit{vlo} + 32j$ .. $\mathit{vlo} + 32j + 31$ $p$ prend (32 bits de poids faible) et
combien elle en prend sous elles (32 bits de poids fort) ; le dernier mot tient pdist. L'offset $q$ des offsets de $p$ (une
suite monotone qui commence au bloc d'offsets `pidx[p]` first) est la première ligne, depuis `poff[p]`, de la $q$-ième
valeur distincte de $p$, et l'offset pdist les lignes de $p$. Les lignes de $(p, w)$ se trouvent donc avec un mot de rank et
deux offsets, en $O(1)$, quel que soit le nombre de lignes ; sans index, par une recherche dichotomique des premières
valeurs des row blocks, puis une à l'intérieur d'un bloc.

**Par colonne (le column order).** Les lignes (chose, valeur) de chaque propriété à part de celles des autres, dans
l'ordre des choses, les valeurs d'une chose triées : le vertical partitioning (Abadi, Marcus, Madden, Hollenbach, VLDB
2007), une colonne de la propriété seule. Toute recherche d'une propriété d'une chose dans une partie (ses valeurs, leur
compte, un test d'appartenance) lit ici ; les thing blocks servent « tous les faits d'une chose » (un bloc, toutes ses
propriétés) et les merges. L'entrée `cp[p]` :

```text
tlo    the thing of bit 0 of p's first rank word (a multiple of 32)
rank   the byte (in the run) of p's first rank word; -1: p has no rows in the part (the other fields unused)
words  its rank words: word j holds which of the things tlo + 32j .. tlo + 32j + 31 hold p (low 32 bits) and how
       many things of p come before them (high 32 bits); the last word holds the things of p (its bits 0)
q0     the first thing of p (by rank, from 0) that has several values; the things of p when none has
dir    the byte of p's block directory: block j (rows 128j .. 128j + 127): u64 (its byte from data) lsl 16 | mode
       lsl 8 | wv, then its base i64; mode bit 0: each value's lowest bit is its derived flag; bit 1: the values are
       coded from their thing (value - thing); wv the bits a value, its flag included
data   the byte of p's values, bit-packed block after block
mh mb  p's row offsets, a monotone sequence (below) of things - q0 + 1 entries, from 0 to rows - q0; unused when q0
       is the things of p
```

La $q$-ième chose de $p$ a la seule ligne $q$ tant que $q < q_0$ ; à partir de $q_0$, ses lignes sont
$q_0 + m(q - q_0)$ .. $q_0 + m(q - q_0 + 1) - 1$. Une propriété dont toutes les choses ont une seule valeur (le client, le total, le statut, la date d'une
facture) n'a donc aucun offset : sa ligne est le rank de sa chose. La ligne $r$ de $p$ est le champ $r \bmod 128$ du bloc $\lfloor r / 128 \rfloor$ :
sa valeur est la base du bloc plus le champ (plus la chose, dans un bloc codé à partir de la chose : le client d'une
facture est son propre numéro moins 1 à 20, 5 bits au lieu de 8). Les propriétés tenues par les mêmes choses partagent
une seule rank table (`rank` le même octet) : le run de 10 M de faits en a deux, celle des clients et celle des
factures. Le column order prend 13,9 MB de ce run (valeurs 11,4, rank tables 1,2, répertoires 1,25, offsets 0,01) :
une recherche du client d'une facture lit un mot de rank, une entrée de répertoire et un champ.

**Une suite monotone** (des offsets qui ne décroissent jamais) est rangée en blocs de 128 : un en-tête de 16 octets par
bloc (sa première valeur i64, puis un u64 qui tient la largeur $w$ dans son octet de poids faible et l'offset en octets des
bits du bloc au-dessus), et les bits du bloc à part ; l'entrée $q$ est l'en-tête du bloc $\lfloor q / 128 \rfloor$ plus le champ $q \bmod 128$ de $w$ bits.

**Le dictionnaire.** `soff` (une suite monotone de ns + 1 offsets) donne les octets du texte s0+i : `sblob[soff i ..
soff (i+1))`. `shash` est une hash table en open addressing (les entrées rangées dans la table elle-même) avec linear
probing (en cas de collision, on essaie le slot suivant ; Knuth, TAOCP vol. 3, 6.4) de $2^b$ slots
($b$ le plus petit avec $2^b \ge 2\, \mathit{ns}$ : au plus à moitié pleine) : le slot d'un texte est formé des $b$ bits de poids faible de son
hash, le suivant quand il est pris. Le hash d'un texte $s$ de $n$ octets, en arithmétique sur 63 bits (les ints d'OCaml :
modulo $2^{63}$), avec $K =$
0x2545F4914F6CDD1D (le multiplicateur de xorshift64*, Vigna 2016) :

```text
h := n * K
for each group g of 7 bytes of s (little-endian; the last group padded with zeros): h := (h xor g) * K
h := h xor (h lsr 32); h := h * K; h := h xor (h lsr 29)
```

Un texte se trouve en sondant à partir de son slot jusqu'à ce que le slot soit vide (absent) ou tienne un texte égal :
environ 1,5 sonde pour un texte présent (Knuth 6.4, à moitié de charge). Rien ne lit les textes dans l'ordre des
octets : la liste triée de numéros du format 6 (`ssort`) a disparu.

**Écriture.** Un merge est la seule façon d'écrire un run (`Snapshot.merge`) : le delta, les runs les plus récents de
la vue, et les faits triés d'un grand groupe, fusionnés dans l'ordre de chaque section et déversés dans
`<lo>-<hi>.run.tmp`. Les paires sont notées pendant que la passe par chose écrit les faits de p1 et p2 de chaque chose
(les valeurs d'en dessous du run lues dans les runs sur lesquels il repose, pour un run qui n'est pas un bottom run),
gardées en mémoire (24 octets par ligne, et autant pour leur tri), triées par un radix sort par w1, puis les lignes de
chaque groupe par w2, et écrites après le text order. Les colonnes sont écrites par la passe par chose (ses lignes arrivent dans l'ordre des choses
pour chaque propriété) ; la présence des choses de chaque propriété est gardée comme un bit par chose jusqu'à la fin de
la passe, puis écrite en rank tables, une pour les propriétés tenues par les mêmes choses ; une page de la
disposition part (son CRC calculé, écrite comme la page suivante du fichier, admise dans le cache, sauf pour le run
d'un grand groupe, lu plus tard depuis le fichier) dès que tous ses octets sont écrits. Puis la page table, l'en-tête,
un fsync (pendant que des clients écrivent, le fichier est aussi forcé tous les 8 MiB en route, pour qu'aucun fsync du
journal n'attende derrière des centaines de MB de dirty pages d'un merge, des pages modifiées en mémoire et pas encore
écrites), et, une fois le groupe du run durable dans le journal, le renommage à son nom et un fsync du
répertoire ; c'est seulement alors que les runs qu'il a remplacés sont supprimés, ainsi que tout autre run hors de la
chaîne (G12). Aucun run n'est gardé de côté comme solution de repli : le journal tient chaque groupe, donc un run
trouvé endommagé à une ouverture est mis de côté et ses groupes rejoués depuis le journal. Un fichier `.tmp` trouvé à
l'ouverture est un merge qu'un crash a interrompu : il est supprimé. Les faits dérivés d'un grand changement des
règles ([règles](rules.md#les-changements-des-règles-en-arrière-plan)) s'écrivent de la même façon, seuls, dans
`<lo>-<hi>.run.change.tmp`, au niveau 0 et sans fsync : ce run est provisoire, son état n'est celui d'aucun groupe,
donc il n'est jamais renommé ; son fichier s'en va une fois installé un merge qui l'a pris (ou quand le changement se
termine sans être installé, ou à la fermeture), et à l'ouverture comme tout fichier `.tmp`. Une ouverture refuse un run
nommé dont le niveau est 0. Le journal tient la frame du changement avec chaque fait dérivé, donc rien sur le disque ne
dépend de ce fichier.

**Ouverture.** L'ouverture prend, parmi les chaînes que permettent les noms, celle qui atteint le groupe le plus récent
avec le moins de runs, et vérifie chaque run : son en-tête, sa page table (par son CRC, et le fait qu'elle associe
chaque page du fichier au plus une fois), l'ordre de ses sections, ses rank tables, le répertoire des thing blocks
(dans l'ordre, dans sa place), les offsets des propriétés, les row blocks (autant qu'en demandent les lignes de chaque
propriété, dans l'ordre), les value indexes (dans leur place), les offsets des textes, et chaque colonne (son entrée
dans ses sections, les comptes de sa rank table, ses offsets de 0 à ses lignes chacun plus grand que le précédent, ses
blocs dans l'ordre et dans leur place, ses lignes celles de la propriété par valeur), et les paires (leur compte et
leurs entrées dans la section, chaque paire deux numéros de propriété et dans l'ordre de p2, ses comptes, ses tables
dans l'ordre et dans la section, les valeurs de ses groupes strictement croissantes, ses premières lignes de 0 à ses
lignes, les bits de ses blocs dans l'ordre et dans ses données) ; un run qui ne se vérifie pas est
mis de côté et le choix refait sans lui. Un run qui tient dans le cache est lu et vérifié en entier à l'ouverture ;
pour un run plus grand, les pages que lisent ses vérifications (ses tables) sont lues et vérifiées d'abord, quand le
cache a de la place pour elles toutes. Dans les deux cas, les pages sont lues dans l'ordre du fichier, les pages du
fichier qui se suivent en une seule lecture (jusqu'à 1 MiB), par jusqu'à 4 domains (des fils d'exécution d'OCaml qui
tournent en parallèle) à partir de 64 pages (chacun avec son propre descripteur ; le CRC fait l'essentiel du temps
d'une ouverture à chaud, quand le fichier est déjà dans la mémoire du noyau, et la latence du disque l'essentiel d'une
ouverture à froid). Le replay commence à la
position du journal inscrite dans l'en-tête du run le plus récent, dont le groupe peut précéder celui du run lui-même :
un merge en arrière-plan part d'une vue en avance sur le disque, et sa position est la fin de la dernière frame
durable. Les groupes jusqu'à celui du run sont lus et sautés. Un journal qui finit avant le groupe du run le plus
récent est un dommage (le groupe du run était durable avant que son fichier reçoive son nom).

Une page est l'unité du cache : elle est lue du fichier en entier (16 384 octets à 4096 + 16384 f, f venant de la page
table), vérifiée contre son CRC, et servie seulement ensuite. Un champ de 2, 4 ou 8 octets dans une table est aligné sur
sa taille, donc aucun ne traverse une page ; un champ serré au bit près le peut, et il est alors lu dans les deux pages.

Le **format 10** (le format 11 sans les entrées de recherche : 25 offsets de section par partie, les CRC de l'en-tête
à 592 et 596) est lu tel qu'il est, à l'ouverture, sans rien rejouer : ses parties ne tiennent aucune entrée de
recherche, donc un `Match` sur une vue qui tient un tel run analyse les faits, et le bottom merge suivant
(`Cepheus.snapshot`) écrit les entrées. Une version qui lit le format 10 met de côté un run du format 11 (elle dit "an
earlier format (11)") et rejoue le journal, dont le format n'a pas changé ; une base dont le journal tient un fait de
`cepheus/search` (la propriété 10) s'arrête au groupe de la déclaration ("damaged: group N uses property 10, which does
not exist") après avoir rejoué les groupes d'avant, les runs du format 11 retirés ; rien n'est perdu : la version qui
connaît `search` ouvre la base à nouveau, les mêmes faits et les mêmes réponses. Vérifié avec le binaire de main
(0b44b84) et celui-ci sur des copies d'une base de 700 groupes (un run du format 11 et des groupes après lui dans le
journal) : avec une propriété cherchable, l'ouverture par main s'arrête au groupe de la déclaration comme plus haut, et
cette version ouvre ensuite la copie avec les mêmes 2 000 faits (la même empreinte de chaque fait) ; sans propriété
cherchable, main l'ouvre (le run mis de côté, le journal rejoué) avec les mêmes faits, et cette version de nouveau
après lui.

Le **format 9** (le format 10 sans les paires : 24 offsets de section par partie, les CRC de l'en-tête à 576 et 580)
est lu tel qu'il est, à l'ouverture, sans rien rejouer : ses parties ne tiennent aucune paire, donc une vue qui tient un
tel run ne lit aucune paire, et le merge suivant qui le réécrit écrit le format 10 (`Cepheus.snapshot` réécrit chaque
run). Une version qui lit le format 9 met de côté un run du format 10 (elle dit "an earlier format (10)") et rejoue le
journal, dont le format n'a pas changé ; une base dont le journal tient un fait de `cepheus/within` (la propriété 9)
ne s'ouvre pas là : cette version ne connaît pas de propriété 9, comme celle d'avant `cepheus/to` ne connaissait pas la
propriété 7. Elle s'arrête au groupe de la déclaration ("damaged: group N uses property 9, which does not exist") après
avoir rejoué les groupes d'avant et les avoir fusionnés en runs du format 9, le run du format 10 retiré ; rien n'est
perdu, puisque le journal tient chaque groupe : la version qui connaît `within` ouvre la base à nouveau, les mêmes faits
et les mêmes réponses, et lit de nouveau la paire dès qu'un merge a réécrit ces runs. Vérifié avec le binaire de main
(ec4bb86) et celui-ci sur des copies d'une base d'un million de faits : les faits et les réponses de `Each` avec
`Limit: 3` et `Limit: 1` et des deux pages d'un client les mêmes à chaque étape, dans les deux sens.

Le **format 8** (le format 9 sans le text order) et le **format 7** (le format 8 sans le column order) sont mis de côté
à l'ouverture de la même façon : leurs groupes rejoués depuis le journal (une base de 10 M de faits depuis le format 7 :
5,2 s, une seule fois), le premier merge écrivant le format 10. Une version qui lit le format 8 met de côté de la même
façon un run du format 9 (elle dit "an earlier format (9)") et rejoue le journal, dont le format n'a pas changé.

Les **formats 5 et 6** (chaque fait deux fois en mots fixes : par chose une propriété u16 et une valeur i64, par
propriété une valeur i64 et une chose u32, un offset dense u64 par slot de chose ; le format 6 avec le drapeau d'un fait
dérivé dans le bit 63 des mots de valeur ; 24,6 octets par fait à 10 M de faits) sont mis de côté à l'ouverture, comme
l'ont été les formats 1 à 4 : les runs sont des caches du journal, qui tient chaque groupe, donc leurs groupes sont
rejoués (une base de 10 M de faits se rejoue en à peu près le temps de son chargement) et le premier merge écrit le
format actuel.

**Le format 12 : une base large.** Les choses d'une base large sont loin les unes des autres (des numéros au-delà de
$2^{31}$, créés au fil des années et la plupart supprimés depuis, ou une base passée par `cepheus widen`) : une rank
table du format 11, un mot tous les 32 numéros à partir de 0, serait aussi longue que les numéros sont grands. Le
format 12 est le format 11 avec trois changements, et seule une base large l'écrit (son fichier meta au format 2), de
sorte que les runs d'une base étroite restent lisibles par tous les binaires :

- chaque rank table (l'`erank` de la partie, et celle de chaque colonne) ne garde que ses **morceaux** de 512 numéros
  qui tiennent une chose, comme les bitmaps Roaring ne gardent que leurs conteneurs qui tiennent une valeur (Chambi,
  Lemire, Kaser et Godin, « Better bitmap performance with Roaring bitmaps », 2016) : son nombre de morceaux $c$ u64 |
  leurs clés (numéro `lsr` 9, croissantes) $c$ u64 | leurs mots, 16 par morceau ($16c$ u64, les mots du format 11 :
  les bits de présence de 32 numéros, les choses d'avant dans la table `lsl` 32) | le nombre de ses choses `lsl` 32.
  Un morceau se trouve par sa clé d'un coup quand les clés se suivent (une partie dense), sinon par une recherche
  binaire ; un numéro d'aucun morceau n'est tenu par aucune chose, et les choses d'avant lui sont celles d'avant le
  morceau suivant. L'entrée d'une colonne tient 0 là où le format 11 tient sa première chose, et son nombre de morceaux
  là où le format 11 tient ses mots ; la place de l'`erank` est de $8 (2 + 17 \min(k + 1, ne / 512 + 1))$ octets ;
- l'en-tête d'un row block fait 16 octets : sa plus petite chose un u64 à 8 ;
- un merge passe d'une chose que tient une source à la suivante (`Store.base_next`), pas par chaque numéro.

Le run est le format en mémoire : machines 64 bits little-endian seulement. Le journal est le format portable. Le
format 4 (un seul snapshot `<group>.snap` qui tient toute la base, avec une table dense d'offsets par chose) et ceux
d'avant sont mis de côté à l'ouverture (ce sont des caches) : le journal est rejoué, et le premier merge les supprime.
Le format 1 gardait aussi les faits de lien par cible (`roff`, `rp`, `re`) ; le format 2 avait un CRC par MiB et était
mappé en entier ; le format 3 n'avait pas de groupe du journal dans son en-tête.

## Le vault `DIR/vault/`

Le fichier des clés, les packs, leurs index, un record et un nœud, octet par octet : [le vault](vault.md#formats) (le
vault : là où Cepheus garde les octets des fichiers ; un pack : un fichier où il ajoute ses records, ses entrées
écrites ; un nœud : une entrée de l'arbre qui relie les morceaux d'un fichier).

## Les fichiers du serveur

**L'origine d'un groupe** (dans son `why`, pour les groupes écrits par le serveur ;
[serveur](server.md#écritures-appliquées-une-seule-fois-les-sessions-g14)) :

```text
why = "\000cph1\000" (6 bytes) | session varint | serial varint | floor varint | token name (varint length, bytes)
    | the program's why (the rest)
```

Un `why` qui ne commence pas par les 6 octets appartient au programme seul. Le serveur refuse un `why` de programme qui
commence par eux.

**`DATA/NAME/sessions`**, le checkpoint de la table des sessions (écrit à côté, forcé, renommé, le répertoire forcé) :

```text
magic "cepheus sessions\n" (17 bytes) | format varint (1) | group varint (every receipt up to it is here)
| count varint | each session: id varint | token name (length, bytes) | floor varint | highest applied serial varint
                 | time of its last write (zigzag, ms) | count varint | each receipt: serial, group, first new thing (varints)
| CRC-32C u32 LE of everything before
```

Un checkpoint dont le CRC ne correspond pas est ignoré : le journal est alors lu depuis son début.

**`DATA/cepheus.lock`** : le pid du serveur en décimal et un saut de ligne, sous un lock `lockf` exclusif tant qu'il
tourne.
**`DATA/cepheus.server`** : l'identifiant du serveur (`cph-s-` et 16 chiffres hexadécimaux) et un saut de ligne.

**`DATA/server.wal.1` et `DATA/server.wal.2`**, les deux fichiers du commit buffer, qui alternent (`src/wal.ml` ;
[le serveur](server.md#plusieurs-bases-un-seul-fsync--le-commit-buffer)) :

```text
file   = header, 40 bytes: 0 magic "CPHW" (0x57485043) u32 | 4 format u32 (1) | 8 generation u64 | 16 zero, 20 bytes
                           | 36 CRC of the 36 bytes before
       | rounds, from offset 40
round  = header, 28 bytes: 0 magic "CPHR" (0x52485043) u32 | 4 body length u32 | 8 round number u64 (0, 1, 2... in
                           its file) | 16 entries u32 | 20 body CRC u32 | 24 CRC of the 24 bytes before
       | body: entries, each: database id (16 bytes, as in DIR/cepheus) | length u32 | one frame of that database's
                           journal, whole (header, groups, trailer: the bytes its segment holds)
       | trailer, 16 bytes: body length u32 | body CRC u32 | header CRC u32 | magic "CPHT" (0x54485043)
```

Un fichier est commencé avec son en-tête et son premier round (une tournée du buffer : les entrées qu'un seul fsync confirme) ensemble :
écrit à côté sous le nom `server.wal.N.tmp`, forcé, renommé à son nom, le répertoire forcé, si bien qu'un crash laisse
soit l'ancien fichier, soit le nouveau, entier. Les rounds suivants y sont ajoutés, chacun forcé. Le fichier le plus
récent a la génération la plus haute. Les deux fichiers sont supprimés au démarrage d'un serveur (une fois que le
journal de chaque base contient leurs frames, forcées) et à un arrêt propre (une fois chaque journal forcé) : un
répertoire de données au repos n'en a aucun. À la recovery, chaque round du fichier le plus ancien doit passer la
vérification ; dans le fichier le plus récent, le premier round qui ne la passe pas est une fin torn (le round en cours
au moment du crash, jamais confirmé) si aucun round écrit en entier ne le suit, et un dommage sinon, comme dans un
journal ; un fichier dont l'en-tête ne passe pas la vérification est un dommage.

**`DATA/raft/`**, le log et l'état d'un cluster Raft (des serveurs qui gardent le même log, la liste ordonnée des
écritures, par l'algorithme de consensus Raft ; `server/raftlog.ml` ;
[le serveur](server.md#un-cluster-de-trois-raft)), le dossier en mode 0700, chaque fichier en 0600 :

```text
state    = magic "cepheus raft state\n" (19 bytes) | term u64 | vote (varint length, a peer's name; empty: none)
         | repair u64 (0, or the newest index a damaged log may have acknowledged) | CRC-32C u32 of everything before
log.<first index, 20 digits> = header, 52 bytes: 0 magic "CPHL" (0x4C485043) u32 | 4 format u32 (1)
                           | 8 first index u64 | 16 term of the entry before it u64 | 24 cluster id (22 bytes)
                           | 46 two zero bytes | 48 CRC of the 48 bytes before
         | rounds
round    = header, 36 bytes: 0 magic "CPHE" (0x45485043) u32 | 4 body length u32 | 8 first index u64 | 16 count u32
                           | 20 commit index u64 (the one known when its entries were given to the disk, never
                             past the round's last entry: entries no truncation can remove)
                           | 28 body CRC u32 | 32 CRC of the 32 bytes before
         | body: count entries, each: term u64 | length u32 | bytes
         | trailer, 16 bytes: body length u32 | body CRC u32 | header CRC u32 | magic "CPHT" (0x54485043)
entry    = empty: a leader's no-op
         | 0x01 | the database's id (16 bytes) | one frame of its journal, whole
         | 0x02 | the database's id | the frame's length u64 | this piece's offset in it u64 | the piece's bytes
                           (a frame past 1 MiB, in pieces of 1 MiB that follow each other among the database's
                           entries, of one term: applied whole at its last piece)
         | 0x03 | the database's id | varint count | key entries of its vault, 112 bytes each (a domain's key sealed
                           by the master key) | varint count | (varint length | a sealed record of the vault)...
         | 0x04 | the database's id | varint owner (a domain of its vault erased)
copy/index = magic "cepheus raft copy\n" (18 bytes) | index u64 | its term u64 | the peer it came from (varint
             length, a name) | CRC-32C u32 of everything before
```

`state` est écrit à côté, forcé, renommé par-dessus l'ancien, et le répertoire forcé ; s'il ne passe pas la
vérification, le démarrage est refusé. Un serveur qui démarre sans `state` est frais (fresh : celui d'un nouveau
cluster, ou un serveur dont les données ont été perdues) : il n'en écrit aucun tant que les réponses d'une majorité ne
l'ont pas fait sortir de cet état ([le serveur](server.md#un-serveur-démarré-sur-un-répertoire-de-données-vide)).
`copy.partial/` tient une copie des bases qu'on prend à un peer (supprimée au démarrage suivant, ou par l'essai
suivant) ; `copy/` une copie entière et vérifiée, son `index` écrit avant que le dossier prenne son nom (le point de
commit) : au démarrage suivant, chaque `copy/NOM/` remplace `DATA/NOM/`, le log est fait pour commencer après l'index
(chaque `log.*` supprimé, un segment vide écrit), puis `copy/` est supprimé, si bien qu'un crash n'importe où refait ce
qui ne l'était pas. Un round est l'ensemble des entrées d'un fsync. À la recovery, dans le segment le
plus récent, le premier round qui ne passe pas la vérification est une fin torn (coupée) si aucun en-tête de round qui
passe la vérification ne le suit et qu'aucun trailer ne met là un round entier ; tout le reste est un dommage : le
segment et ceux d'après sont renommés `*.damaged` (gardés), les rounds d'avant le dommage sont écrits de nouveau sous le
nom du segment, et `state` enregistre `repair` (la règle de 2018).
