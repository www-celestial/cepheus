# SPARQL

**SPARQL** (le SPARQL Protocol and RDF Query Language du W3C, version 1.1) pose des questions à des données RDF et les
change. Cepheus y répond sur le RDF que tient une base ([RDF et ontologies](rdf.md) : les fichiers chargés, les faits
qu'OWL 2 RL a dérivés), sans second store (un second lieu où garder les données) ni second moteur : un **basic graph
pattern** (un ensemble de triples à variables, les triples d'une requête, `?p schema:name ?n`) est fait de questions
de Cepheus, auxquelles répond le Generic Join du moteur (sa jointure, qui avance une variable à la fois sur tous les
patterns) sur ses index ; un **update** (une requête qui change les données : `INSERT DATA`, `DELETE ... WHERE`) est
un seul groupe de Cepheus, tout ou rien, avec son qui et son pourquoi, dans le journal pour toujours. Chaque forme,
pattern, fonction, agrégat et property path (un chemin le long des propriétés) de SPARQL 1.1 Query et Update, ses
quatre formats de résultats, et son protocole en HTTP sur le serveur ; depuis Cesia, depuis OCaml, depuis la ligne de
commande.

## Un tutoriel : demander, changer, regarder en arrière, partager

Depuis Cesia, un programme sur la machine du serveur (ses lectures servies dans sa propre mémoire,
[Cepheus depuis Cesia](cesia.md)) : deux personnes écrites par un update, puis demandées. Un update donne le numéro de
son groupe.

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result
use std/sys

db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [], token = sys.Env("CEPHEUS_TOKEN")))
people = "PREFIX s: <http://schema.org/> PREFIX : <http://example.org/> INSERT DATA { :ada a s:Person ; s:name \"Ada Lovelace\" ; s:birthDate \"1815-12-10\"^^<http://www.w3.org/2001/XMLSchema#date> ; s:knows :babbage . :babbage a s:Person ; s:name \"Charles Babbage\" ; s:birthDate \"1791-12-26\"^^<http://www.w3.org/2001/XMLSchema#date> . }"
r = result.Unwrap(cepheus.SparqlUpdate(people, db, why = "two people"))
io.Print(r.Added, r.Removed)
```

```text
7 0
```

Une question avec un **paramètre** : `?before` reçoit sa valeur avant que la requête tourne, une valeur et jamais du
texte collé dans la requête, si bien qu'aucune valeur qu'un utilisateur tape ne peut changer ce qu'elle demande
(l'injection de SPARQL). Une ligne est une map des variables de la requête ; une chaîne revient en Text, une date en
literal (une valeur écrite dans le texte) avec son datatype (son type de donnée).

```cesia norun
q = "PREFIX s: <http://schema.org/> SELECT ?name ?born WHERE { ?p a s:Person ; s:name ?name ; s:birthDate ?born FILTER(?born < ?before) } ORDER BY ?born"
before = cepheus.Literal("1800-01-01", datatype = "http://www.w3.org/2001/XMLSchema#date")
for row in result.Unwrap(cepheus.Sparql(q, db, params = {before: before})).Rows
  io.Print(row.name, row.born.Literal)
end
```

```text
Charles Babbage 1791-12-26
```

Un update avec un `WHERE` : chaque nom en capitales, les anciens retirés, en un seul groupe. Son `WHERE` lit la base
telle qu'elle était quand l'update a commencé.

```cesia norun
up = "PREFIX s: <http://schema.org/> DELETE { ?p s:name ?n } INSERT { ?p s:name ?u } WHERE { ?p s:name ?n BIND(UCASE(?n) AS ?u) }"
u = result.Unwrap(cepheus.SparqlUpdate(up, db, why = "names in capitals"))
io.Print(u.Added, u.Removed)
io.Print(result.Unwrap(cepheus.Sparql("ASK { ?p <http://schema.org/name> \"ADA LOVELACE\" }", db)))
```

```text
2 2
true
```

Les autres formes : `CONSTRUCT` donne des triples (chacun `{S, P, O}`), les agrégats comptent et groupent, un path suit
`knows` sur un nombre quelconque de pas.

```cesia norun
g = result.Unwrap(cepheus.Sparql("PREFIX s: <http://schema.org/> CONSTRUCT { ?b s:knownBy ?a } WHERE { ?a s:knows ?b }", db))
io.Print(g[1].S.Iri, g[1].P.Iri, g[1].O.Iri)
n = result.Unwrap(cepheus.Sparql("SELECT (COUNT(*) AS ?n) WHERE { ?p a <http://schema.org/Person> }", db))
io.Print(n.Rows[1].n)
k = result.Unwrap(cepheus.Sparql("PREFIX s: <http://schema.org/> SELECT ?x WHERE { <http://example.org/ada> s:knows+ ?x }", db))
io.Print(k.Rows[1].x.Iri)
```

```text
http://example.org/babbage http://schema.org/knownBy http://example.org/ada
2
http://example.org/babbage
```

Les erreurs sont des valeurs : une requête qui n'est pas du SPARQL donne un Err de Code `syntax`, sa ligne et sa
colonne dans le message.

```cesia norun
bad = cepheus.Sparql("SELECT ?x WHERE { ?x ?p }", db)
io.Print(bad.Error.Code, bad.Error.Message)
```

```text
syntax 1:25: a variable or a term expected, not }
```

**Regarder en arrière.** Chaque update est un groupe du journal, avec le pourquoi qu'on lui a donné ;
`cepheus sparql DIR QUERY --at-group N` interroge la base telle qu'elle était juste après le groupe N (son journal
rejoué en mémoire : un time travel, un voyage dans le temps, les fichiers inchangés). Avec le dossier de la base (ici
une copie, ou une base qu'aucun serveur ne tient) :

```sh
cepheus sparql db 'SELECT ?n WHERE { ?p <http://schema.org/name> ?n }' --format csv
cepheus sparql db 'SELECT ?n WHERE { ?p <http://schema.org/name> ?n }' --format csv --at-group 10
```

```text
n
ADA LOVELACE
CHARLES BABBAGE
n
Ada Lovelace
Charles Babbage
```

**Voir le plan.** `--explain` écrit l'algèbre de la requête et chaque question de Cepheus que ses patterns sont
devenus, avec ses lignes et son temps (la requête 9 de LUBM : six patterns, une question) :

```sh
cepheus sparql db --file q9.rq --format tsv --explain > /dev/null
```

```text
project ?X ?Y ?Z
  bgp
    ?X <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://swat.cse.lehigh.edu/onto/univ-bench.owl#Student>
    ?Y <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://swat.cse.lehigh.edu/onto/univ-bench.owl#Faculty>
    ?Z <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://swat.cse.lehigh.edu/onto/univ-bench.owl#Course>
    ?X <http://swat.cse.lehigh.edu/onto/univ-bench.owl#advisor> ?Y
    ?Y <http://swat.cse.lehigh.edu/onto/univ-bench.owl#teacherOf> ?Z
    ?X <http://swat.cse.lehigh.edu/onto/univ-bench.owl#takesCourse> ?Z
question [?0 owl/Type #65682] [?1 owl/Type #65665] [?2 owl/Type #65663] [?0 rdf/http://swat.cse.lehigh.edu/onto/univ-bench.owl#advisor ?1] [?1 rdf/http://swat.cse.lehigh.edu/onto/univ-bench.owl#teacherOf ?2] [?0 rdf/http://swat.cse.lehigh.edu/onto/univ-bench.owl#takesCourse ?2]: 283 rows in 3.021 ms
answered in 4.144 ms
```

**Partager.** Le serveur répond au SPARQL 1.1 Protocol en HTTP quand cluster.toml a une section `[sparql]` : chaque
base à `/DB/sparql`, un token (le jeton qui porte les droits d'un client) dans `Authorization: Bearer`, le format de
la réponse selon `Accept`. Un token dont le droit nomme les graphes qu'il peut lire n'en voit aucun autre : un graphe
qu'il ne peut pas lire n'est pas un graphe pour lui, pas plus qu'un graphe qui n'existe pas.

```toml
[sparql]
listen = "127.0.0.1:7878"
```

```sh
curl -H "Authorization: Bearer $TOKEN" -H 'Accept: text/csv' --data-urlencode 'query=SELECT ?n WHERE { ?p <http://schema.org/name> ?n }' http://127.0.0.1:7878/kb/sparql
curl -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/sparql-update' --data-binary 'INSERT DATA { <urn:a> <urn:b> 1 }' http://127.0.0.1:7878/kb/sparql
cepheus token add analyst --database 'kb=read:rdf,owl;graphs:default,http://example.org/public' --config cluster.toml
```

Depuis OCaml, dans un fork (la base d'un test), un update et une requête avec un paramètre :

```ocaml
open Cepheus
module S = Cepheus_sparql

let () =
  let db = fork empty in
  let up = "PREFIX : <http://example.org/> INSERT DATA { :ada :name \"Ada\" ; :born 1815 . :bob :name \"Bob\" ; :born 1950 }" in
  (match S.update (Cepheus_rdf.backend db) up with
   | Ok s -> Printf.printf "%d triples added in one group\n" s.added
   | Error e -> print_endline (S.Sparql_update.error_message e));
  let q = "SELECT ?n WHERE { ?p <http://example.org/name> ?n ; <http://example.org/born> ?y FILTER(?y < ?limit) }" in
  match S.query ~params:[ "limit", S.int 1900 ] (view db) q with
  | Ok (S.Rows r) -> List.iter (fun row -> match row with [ Some (S.Lit l) ] -> print_endline l.lex | _ -> ()) r.rows
  | _ -> ()
```

```output
4 triples added in one group
Ada
```

## Comment une requête reçoit sa réponse

![Le chemin d'une requête : son texte parsé, traduit dans l'algèbre de SPARQL, ses basic graph patterns demandés à Cepheus comme des questions (une pour chaque choix des propriétés des prédicats), les opérateurs au-dessus d'eux sur des suites de solutions, la réponse écrite dans son format](images/sparql-pipeline.svg)

1. **Parsée** par une descente récursive sur la grammaire de SPARQL 1.1 (Query, et Update), les préfixes et la base
   résolus (RFC 3986), les blank nodes (les nœuds sans IRI) de la requête faits variables que personne ne peut nommer.
2. **Traduite** dans l'algèbre de SPARQL (la section 18.2 de la recommandation Query) : les groupes, `OPTIONAL` (des
   left joins, des jointures qui gardent le côté gauche même sans correspondance, avec leurs filtres), `MINUS`,
   `UNION`, `BIND`, `VALUES`, `GRAPH`, `SERVICE`, les sous-requêtes (leurs variables à part), les agrégats et les
   solution modifiers (ce qui trie, coupe et projette les solutions) ; les vérifications que demandent les notes de la
   grammaire (une variable liée deux fois, la projection d'une variable non groupée) refusent la requête ici.
3. **Un basic graph pattern, ce sont des questions de Cepheus.** Le prédicat de chaque triple pattern est ses
   propriétés dans le graphe actif, une par sorte d'objet ([le mapping](rdf.md#le-mapping) : des liens, un datatype,
   des textes dans une langue) : chaque choix d'une propriété pour chaque pattern dont les variables s'accordent sur
   leurs sortes est une question de Cepheus, à laquelle Generic Join répond sur les index du moteur
   (`?x a ub:Student . ?x ub:takesCourse ?c` est une question de deux patterns). Un prédicat qui est une variable se
   lit par des lookups d'index (des recherches dans un index) depuis chaque solution. Un `FILTER(lang(?x) = "en")` sur
   le pattern choisit la propriété du prédicat dans cette langue, `rdf/P @en` ([le mapping](rdf.md#le-mapping)) : une
   question, là où les centaines de langues du prédicat sont autant de choix, et seuls les textes en anglais sont lus
   (les labels en français des 3 premiers millions de triples de Wikidata : 10 098 lus par une question en 70 ms, la commande
   prenant 1,6 s, dont 1,4 s pour ouvrir la base ; les 583 203 labels prennent 5,8 s).
4. **Les opérateurs au-dessus** travaillent sur des suites de solutions (bag semantics : une même solution peut revenir
   plusieurs fois) : des joins par hash (une table de hachage d'un côté), ou, quand le côté gauche est petit et le
   droit un pattern, le droit demandé une fois pour chaque solution de gauche avec ses valeurs en place (un bind join :
   « les cours de cet étudiant » est un lookup d'index) ; `EXISTS` substitue les valeurs de la ligne dans son pattern ;
   la clôture d'un path est l'ALP de la section 18.5 (l'algorithme des paths de longueur quelconque), chaque nœud une
   fois.
5. **Écrite** dans le format demandé : JSON, XML, CSV, TSV pour des lignes ; N-Triples, Turtle, N-Quads, TriG, RDF/XML,
   JSON-LD pour des graphes.

**Ce que voit une requête.** La vue de la base à son début : l'état d'un seul groupe du début à la fin, comme chaque
question de Cepheus ; les faits écrits et ceux que les règles ont dérivés (la clôture d'OWL 2 RL quand la base
raisonne : les réponses de SPARQL sont alors celles qui découlent des données et de l'ontologie, l'entailment,
matérialisées). Les enregistrements propres au mapping (les membres d'un prédicat, les offsets d'un chargement) ne sont
pas des triples. **Les literals** reviennent tels que la base les tient : par leurs valeurs, leurs formes lexicales
canoniques (`"01"^^xsd:integer` en `"1"`, [le mapping](rdf.md#le-mapping)), comme Oxigraph les rend ; les tags de
langue en minuscules. **Les graphes** : le graphe par défaut, les named graphs (les graphes nommés) qui tiennent un
triple, et ceux faits par `CREATE GRAPH` ; `FROM` et `FROM NAMED` choisissent parmi eux.

**Un update** est calculé sur un fork de la vue la plus récente, ses opérations dans l'ordre, chacune voyant celles
d'avant, puis écrit en un seul groupe. Un prédicat pour lequel la base n'a pas encore de propriété (ou une nouvelle
sorte d'objet, ou un nouveau graphe) a ses propriétés déclarées d'abord, dans un groupe à elles (avec leurs membres,
comme un chargement les fait) ; si le groupe des données est ensuite refusé, ces propriétés restent, vides. La
suppression d'un triple dérivé ne supprime rien (sa règle le dérive à nouveau). `LOAD` ne lit rien sauf si le
programme lui donne un lecteur (désactivé sur le serveur et dans la ligne de commande).

## SPARQL 1.1 dans Cepheus, fonctionnalité par fonctionnalité

Les suites de tests du W3C (github.com/w3c/rdf-tests, `sparql/sparql11` et `sparql/sparql10`), lancées par
`test/sparql_suite.exe` et par `tools/test.sh` quand `RDF_SUITES` nomme leur dossier : les données de chaque test
chargées dans un fork, sa requête ou son update lancé, sa réponse comparée à celle attendue (les solutions comme des
multisets, dans l'ordre quand la requête les ordonne, les blank nodes par une bijection, les nombres par valeur dans
leur datatype ; les graphes par isomorphisme).

| fonctionnalité (suite SPARQL 1.1) | réussis | | fonctionnalité | réussis |
|---|---|---|---|---|
| aggregates | **47 / 47** | | negation (MINUS, NOT EXISTS) | **12 / 12** |
| bind | **10 / 10** | | project-expression | **7 / 7** |
| bindings (VALUES) | **30 / 30** | | property-path | **33 / 33** |
| cast | 0 / 6 | | subquery | **16 / 16** |
| construct | **7 / 7** | | service (la fédération) | **7 / 7** |
| exists | **6 / 6** | | syntax-query | **97 / 97** |
| functions | **76 / 76** | | syntax-fed | **3 / 3** |
| grouping | **6 / 6** | | syntax-update-1, -2 | **55 / 55** |
| csv-tsv-res, json-res | **11 / 11** | | basic-update, delete-*, add, copy, move, clear, drop, update-silent | **96 / 96** |
| **SPARQL 1.1, en tout** | **525 / 531** | | **SPARQL 1.0 (data-r2), en tout** | **468 / 478** |

Les 16 qui échouent sont un seul cas : un literal des données du test dont la forme lexicale n'est pas la forme
canonique de sa valeur (`"0"^^xsd:boolean`, `"01"^^xsd:integer`, `"1.0e0"^^xsd:double`), que Cepheus tient par sa
valeur et rend canonique (`"false"`, `"1"`, `"1.0E0"`) : les six tests `cast` lisent un booléen écrit `"0"`, les dix
de SPARQL 1.0 sont des `sameTerm` et des `DISTINCT` sur de tels literals, et leur `str`. Oxigraph tient les literals
de la même façon. Les suites non lancées : les entailment regimes (les règles d'inférence que SPARQL peut appliquer ;
l'inférence de Cepheus est OWL 2 RL matérialisé par ses règles, [règles](rules.md)), celles du protocole, du graph
store protocol et de la service description, décrites en prose (le protocole est testé par `test/sparql_http.sh` sur
un vrai serveur). Les tests de SERVICE tournent contre des endpoints (des adresses qui répondent en SPARQL) dans le
même process.

## Face aux géants

Les 14 requêtes de LUBM (Guo, Pan, Heflin 2005) sur LUBM(1) et LUBM(10), avec la clôture d'OWL 2 RL (les requêtes en
ont besoin : `ub:Student` est chaque étudiant de chaque sous-classe) : Cepheus répond sur les faits que ses règles ont
dérivés ; Oxigraph 0.5.13 et Apache Jena TDB2 6.3.0, qui ne raisonnent pas au chargement, sur la même clôture dumpée
par Cepheus. Chaque store ouvert une fois, chaque requête lancée 21 fois après une non comptée, sa réponse lue en
entier (`bench/sparql.sh` : Cepheus par `bench/qbench.exe`, Oxigraph par pyoxigraph, Jena par
`tdb2.tdbquery --repeat`, qui écrit ses lignes en TSV et mesure à la milliseconde), chaque process épinglé sur deux
cœurs physiques (les CPU 2, 3, 6, 7), la charge moyenne de la machine de 7 à 11 à cause d'autres jobs. Les trois
donnent le même nombre de lignes pour chaque requête. Le temps médian, en millisecondes :

**LUBM(1)**, 218 007 triples avec la clôture, n = 21 :

| requête | lignes | Cepheus | Oxigraph 0.5.13 | Jena TDB2 6.3.0 |
|---|---|---|---|---|
| q1 | 7 | **0,055 ms** | 0,235 ms | 12,0 ms |
| q2 | 0 | **0,091 ms** | 63,0 ms | 94,0 ms |
| q3 | 8 | **0,054 ms** | 0,157 ms | 4,00 ms |
| q4 | 29 | **0,124 ms** | 2,08 ms | 23,0 ms |
| q5 | 455 | **0,421 ms** | 9,72 ms | 19,0 ms |
| q6 | 11 610 | **12,2 ms** | 40,6 ms | 193 ms |
| q7 | 52 | **0,068 ms** | 3,32 ms | 10,0 ms |
| q8 | 11 610 | **26,9 ms** | 335 ms | 340 ms |
| q9 | 283 | **9,07 ms** | 210 ms | 145 ms |
| q10 | 7 | **0,147 ms** | 0,976 ms | 4,00 ms |
| q11 | 342 | **0,698 ms** | 20,9 ms | 56,0 ms |
| q12 | 23 | **0,243 ms** | 9,11 ms | 29,0 ms |
| q13 | 3 | **0,121 ms** | 0,178 ms | 6,00 ms |
| q14 | 8 732 | **18,8 ms** | 53,1 ms | 81,0 ms |

**LUBM(10)**, 1 948 147 triples avec la clôture, n = 21 :

| requête | lignes | Cepheus | Oxigraph 0.5.13 | Jena TDB2 6.3.0 |
|---|---|---|---|---|
| q1 | 7 | **0,075 ms** | 0,280 ms | 2,00 ms |
| q2 | 26 | **9,06 ms** | 1 807 ms | 233 ms |
| q3 | 8 | **0,051 ms** | 0,191 ms | 3,00 ms |
| q4 | 29 | **0,159 ms** | 2,85 ms | 5,00 ms |
| q5 | 455 | **0,781 ms** | 7,58 ms | 15,0 ms |
| q6 | 105 082 | 295 ms | 519 ms | **140 ms** |
| q7 | 52 | **0,116 ms** | 1,12 ms | 5,00 ms |
| q8 | 11 610 | **54,2 ms** | 505 ms | 84,0 ms |
| q9 | 2 666 | **73,8 ms** | 3 762 ms | 964 ms |
| q10 | 7 | **0,049 ms** | 0,178 ms | 3,00 ms |
| q11 | 342 | **0,376 ms** | 5,64 ms | 13,0 ms |
| q12 | 23 | **0,527 ms** | 9,75 ms | 23,0 ms |
| q13 | 47 | **0,178 ms** | 0,685 ms | 22,0 ms |
| q14 | 79 292 | 272 ms | 302 ms | **93,0 ms** |

![Des barres sur une échelle logarithmique du temps médian de chaque requête de LUBM sur LUBM(10) : Cepheus, Oxigraph et Jena TDB2](images/bench-sparql.svg)

- **Où Cepheus gagne.** Chaque requête de LUBM(1), et 12 sur 14 à LUBM(10), de 2 à 200 fois : une requête de jointures
  (q2, q8, q9, q12 : des étudiants, des départements, des universités, des directeurs de recherche et des cours) est
  une seule question de Cepheus avec tous ses patterns, à laquelle Generic Join répond une variable à la fois en
  partant du plus petit compte d'un index, là où les géants joignent pattern par pattern (q2 à LUBM(10) : 9 ms, 233 ms
  pour Jena, 1,8 s pour Oxigraph ; q9 : 74 ms, 964 ms, 3,8 s) ; une requête sélective (q1, q3, q7, q10, q13) est
  quelques lookups d'index, des dizaines de microsecondes.
- **Où Jena gagne.** Les deux requêtes à grande réponse de LUBM(10), q6 (105 082 étudiants) et q14 (79 292) : 140 et
  93 ms, Cepheus 295 et 272. La question elle-même prend à Cepheus 25 à 60 ms (`--explain` le dit) ; le reste est le
  nommage de chaque chose de la réponse, son IRI lu dans la table des IRI une chose à la fois, là où Jena lit sa node
  table (la table de ses nœuds) en bloc. Oxigraph, qui nomme de la même façon que Cepheus, est là plus lent que les
  deux.
- **BSBM.** Le Berlin SPARQL Benchmark (Bizer, Schultz 2009, version 3.1) : des produits d'une hiérarchie de types,
  leurs features (caractéristiques), des producteurs, les offres de vendeurs, les avis de personnes. Son générateur
  officiel est un programme Java ; les données ici sont celles de `bench/bsbm_nt.ml`, le schéma, le vocabulaire et les
  proportions de BSBM (20 offres et 10 avis par produit, les features d'un produit celles de son type), 1 000
  produits : 331 470 triples. Les 11 requêtes de son explore mix (la 3.1 n'a pas de requête 6), 5 instances chacune
  tirées des données, chacune lancée 11 fois après une non comptée, comme plus haut ; les trois donnent les mêmes
  lignes pour chacune des 55 instances. La médiane des médianes des instances :

| requête | ce qu'elle demande | Cepheus | Oxigraph 0.5.13 | Jena TDB2 6.3.0 |
|---|---|---|---|---|
| q1 | les produits d'un type avec deux features | **0,178 ms** | 1,13 ms | 11,0 ms |
| q2 | le détail d'un produit (3 OPTIONAL) | **0,455 ms** | 1,26 ms | 13,0 ms |
| q3 | avec une feature, sans une autre (OPTIONAL, !bound) | **0,155 ms** | 0,788 ms | 13,0 ms |
| q4 | UNION de deux ensembles de features, OFFSET | **0,404 ms** | 3,67 ms | 17,0 ms |
| q5 | les produits semblables (FILTER arithmétique) | **0,720 ms** | 14,1 ms | 82,0 ms |
| q7 | les offres et les avis d'un produit (OPTIONAL imbriqués) | **0,460 ms** | 1,90 ms | 22,0 ms |
| q8 | ses avis en anglais (langMatches, ORDER BY) | **0,288 ms** | 1,01 ms | 12,0 ms |
| q9 | DESCRIBE d'un auteur d'avis | **0,098 ms** | 0,208 ms | 4,00 ms |
| q10 | les offres des vendeurs américains (ORDER BY d'un cast) | **0,107 ms** | 1,24 ms | 9,00 ms |
| q11 | tous les triples d'une offre (prédicats variables, UNION) | **0,141 ms** | 0,319 ms | 3,00 ms |
| q12 | CONSTRUCT de l'export d'une offre | **0,173 ms** | 0,688 ms | 5,00 ms |

  Son update mix, 21 de chaque (chacune lancée une fois, sur les mêmes bases) : une nouvelle offre (`INSERT DATA`, 10
  triples) Cepheus 7,6 ms (de 3,3 à 16,8), Oxigraph 81 ms ; une offre supprimée (`DELETE WHERE`, 10 triples) 6,0 ms
  et 41 ms. Cepheus fait de chaque update un groupe durable (sa frame forcée sur le disque avant de répondre) ; le
  chiffre d'Oxigraph est son update suivi d'un flush de sa base (RocksDB ne force pas de write-ahead log à la fin
  d'une transaction : sans le flush, un update prend une fraction de milliseconde et n'est pas durable). Les updates
  de Jena ne sont pas chronométrés : sa commande lance une JVM pour chacun.
- **Ce qui n'est pas mesuré ici.** Les géants en HTTP (Fuseki, le serveur d'Oxigraph) : le coût propre du protocole est
  le même pour les trois, quelques centaines de microsecondes par requête.

## Le protocole, ses droits et ses limites

`[sparql]` dans cluster.toml ([limites](limits.md)) : `listen` (HTTP simple sur le loopback, l'adresse de la machine
elle-même ; HTTPS avec le `[tls]` du serveur ailleurs), `public` (des bases lues sans token, leurs lectures
seulement), `max_rows` (les solutions que peut tenir chaque étape d'une requête, 1 000 000), `max_body` (les octets
d'une requête HTTP, 16 Mio), `rate` (les requêtes par seconde d'un token, ou d'une adresse sans token ; 0 : aucune
borne), `service` (les endpoints que `SERVICE` peut interroger ; aucun : désactivé), `max_connections` (256). Le
`question_timeout` du serveur borne chaque requête et chaque update.

| requête HTTP | ce qu'elle fait |
|---|---|
| `GET /DB/sparql?query=...` | une requête ; `default-graph-uri`, `named-graph-uri` choisissent le dataset |
| `POST /DB/sparql`, `application/sparql-query` | le corps est la requête |
| `POST /DB/sparql`, `application/sparql-update` | le corps est un update : un seul groupe ; `using-graph-uri`, `using-named-graph-uri` |
| `POST /DB/sparql`, un formulaire | `query=` ou `update=` |
| `Accept` | `application/sparql-results+json` (le défaut pour des lignes), `+xml`, `text/csv`, `text/tab-separated-values` ; `text/turtle` (le défaut pour des graphes), `application/n-triples`, `application/rdf+xml`, `application/ld+json`, `application/n-quads`, `application/trig` |

Les réponses : 200 et les résultats ; 400 une requête qui n'est pas du SPARQL (sa ligne et sa colonne), 401 aucun
token ou un token inconnu (pour une base qui n'est pas `public`), 403 un droit qui ne le permet pas, 404 aucune base
de ce nom, 413 un corps au-delà de `max_body`, 415 un corps d'un autre type, 429 au-delà du `rate`, 503 au-delà de
`question_timeout` ou de `max_rows`, ou un serveur qui ne sert pas (l'update d'une réplique, un membre Raft qui n'est
pas le leader).

**Les droits avant toute sortie.** Un token lit en SPARQL ce qu'il lit par le wire protocol (le protocole de Cepheus,
[le serveur](server.md)) : un droit par kind (une sorte de propriétés, `read = ["rdf", "owl"]`) ne voit que les
propriétés de ses kinds, et un droit qui nomme des graphes (`graphs = ["default", "http://example.org/public"]`, dans
tokens.toml ou `cepheus token add ...;graphs:...`) ne voit que ceux-là : les propriétés d'un autre graphe ne sont rien
pour lui, en SPARQL comme avec Find, si bien que `ASK { GRAPH <g> {...} }`, `GRAPH ?g`, `FROM <g>` et
`FROM NAMED <g>` ne lui en disent pas plus sur un graphe qu'il ne peut pas lire que sur un graphe qui n'existe pas.
Un update demande le droit d'écrire toute la base.

**Ce qu'il coûte au reste.** Le moteur de SPARQL (le parser, l'évaluateur, l'endpoint et `cepheus sparql`) est dans la
commande `cepheus`, qui reste un seul fichier, mais il ne se charge que pour `cepheus sparql` et dans un serveur dont
le cluster.toml a `[sparql]`, au démarrage du serveur, avant que ses bases s'ouvrent : un plugin que porte la
commande, chargé comme celui du reasoner EL ([son code, un plugin](reasoner.md#son-code-un-plugin) : sous Linux depuis
un memfd scellé, un fichier en mémoire). Le runtime d'OCaml travaille à chaque démarrage pour chaque morceau de code
qu'un programme lie (sa table des frame descriptors, un par site d'appel) : liés dans la commande, les 4 600 de SPARQL
auraient coûté à chaque commande 0,3 ms (5 %) et 0,6 Mo. Chargé ainsi, toute autre commande, et un serveur sans
`[sparql]`, démarrent et tiennent la mémoire comme la version d'avant SPARQL (mesuré face à la version d'avant,
$n = 21$ en alternance, épinglé, sous une charge de 3 à 5,5 : `cepheus load --help` 6,82 ms contre 6,82, 14,6 Mo
contre 14,5 ; un serveur avec LUBM(10) prêt en 75,9 ms contre 73,7, 83,7 Mo contre 82,7 ; les chargements de LUBM(1),
LUBM(10) et schema.org, OWL 2 RL sur LUBM(1), et les dumps les mêmes, $n = 11$, aucune différence que le test de
Mann-Whitney trouve à 5 %).

## Les menaces, chacune avec son test

| menace | ce que fait Cepheus | test |
|---|---|---|
| une requête qui explose (un produit cartésien, chaque ligne d'un côté avec chaque ligne de l'autre ; la clôture d'un path sur un grand graphe) | chaque étape tient au plus `max_rows` solutions (comptées dans le fold du moteur, la boucle qui parcourt ses réponses : la question s'arrête aussitôt), la clôture d'un path au plus 1 000 000 nœuds depuis un départ, chaque boucle regarde l'échéance de la requête | `test/sparql_unit.ml` : un produit cartésien de clôtures arrêté par son temps, un au-delà de `max_rows` refusé, un path au-delà de sa borne refusé |
| une imbrication sans fin, une requête de plusieurs mégaoctets | les groupes, les expressions et les paths imbriqués à 256 niveaux au plus, un path de 1 000 pas au plus, 10 000 triple patterns au plus, une requête de 1 Mio au plus | 100 000 groupes imbriqués, une expression imbriquée à 100 000 niveaux, un path de 100 000 pas, 20 000 triple patterns : refusés |
| un VALUES énorme | lu en une passe, ses lignes celles d'une étape | 100 000 lignes répondues en moins de 5 s |
| une expression régulière qui revient en arrière sans fin (ReDoS, un déni de service par une expression régulière) | les expressions régulières de XPath exécutées par une Pike VM (une petite machine qui suit toutes les correspondances possibles à la fois) : chaque thread avance en même temps, si bien qu'une correspondance prend au plus (texte) x (pattern) pas ; les back-references (un renvoi à ce qu'un groupe a déjà reconnu) refusées | `(a+)+$` sur 5 000 `a` et un `!` : false, en quelques millisecondes |
| un update d'un graphe entier au-delà de ce qu'un groupe peut tenir | au plus 1 000 000 changements par requête (`max_changes`), sinon refusé en entier, rien d'écrit | un `DELETE` de 1 000 triples au-delà d'une borne de 500 refusé, rien d'écrit |
| un update qui échoue à mi-chemin | calculé sur un fork, écrit en un seul groupe : tout ou rien | un `CREATE GRAPH` d'un graphe qui existe, après un `INSERT DATA` : aucun des deux écrit |
| l'injection SPARQL | des paramètres typés : un `VALUES` en tête du `WHERE`, jamais du texte collé | une valeur qui, collée, rend le filtre toujours vrai : en paramètre, aucune ligne |
| un graphe ou une propriété qu'on ne peut pas lire | absent du dataset que voit le lecteur | `test/sparql_unit.ml` et `test/sparql_http.sh` (un token qui ne lit que le graphe par défaut) |
| SERVICE qui atteint l'intérieur du réseau (SSRF : le serveur poussé à appeler des adresses internes), LOAD qui lit les fichiers du serveur | tous deux désactivés ; SERVICE seulement vers les endpoints de `[sparql] service` (par curl : temps et taille bornés, pas de redirection) | SERVICE et LOAD refusés par défaut |
| une inondation de requêtes | `rate` par token, `max_connections`, `max_body`, l'en-tête d'une requête en 30 s et 64 Kio au plus | `test/sparql_http.sh` : 150 d'une rafale de 200 refusées avec 429, un autre token pas ralenti |
| le moteur de SPARQL changé entre son écriture et son chargement | ses octets sont ceux de la commande (ses données en lecture seule), écrits dans un memfd (un fichier en mémoire) scellé contre toute écriture, croissance ou réduction avant d'être chargé (Linux) ; ailleurs un fichier de mode 0600 fait par mkstemp, supprimé une fois chargé | `test/sparql_http.sh` : le serveur avec `[sparql]` a le memfd scellé dans ses maps, une commande qui ne demande rien à SPARQL ne le charge jamais |

## Les limites

- **Les formes lexicales** : un literal est tenu par sa valeur, si bien qu'une forme lexicale non canonique revient
  canonique (plus haut).
- **Un basic graph pattern de plus de 256 choix de propriétés** (les textes d'un prédicat en des centaines de
  langues, chacune sa propriété, sans `FILTER(lang(?x) = "...")` pour en choisir une) se lit un pattern à la fois, par
  des lookups d'index depuis chaque solution, pas en questions de Cepheus : les mêmes lignes, plus lentement (les
  583 203 labels de Wikidata dans toutes les langues : 5,8 s).
- **Depuis un programme hors de la machine du serveur**, le `Sparql` de Cesia répond Code `remote` : SPARQL lit là où
  la base est lue dans le programme (un fork, la machine du serveur) ; ailleurs, l'endpoint HTTP.
- **Le time travel** (`--at-group`) rejoue le journal depuis son début : son temps croît avec le journal.
- **La réponse de chaque étape est tenue en entier** en mémoire (bornée par `max_rows`) ; les réponses ne vont pas
  encore du moteur au réseau en streaming, au fur et à mesure. Une requête dont la connexion se ferme s'arrête à son
  prochain contrôle (ses questions de Cepheus regardent toutes les 10 ms).
- **Les entailment regimes** de SPARQL 1.1 (RDFS, OWL Direct Semantics) ne sont pas offerts comme tels : la clôture
  d'OWL 2 RL, quand la base raisonne, est ce que voit chaque requête.
- **Les utilitaires** : le plan (`--explain`) et le time travel (`--at-group`) sont ceux de la commande ; pas encore
  de fonction propre à Cepheus dans les requêtes (les métadonnées d'un fichier du vault, le groupe qui a écrit un
  fait).

## Références

- SPARQL 1.1 Query Language ; SPARQL 1.1 Update ; SPARQL 1.1 Protocol ; SPARQL 1.1 Query Results JSON Format ;
  SPARQL Query Results XML Format (Second Edition) ; SPARQL 1.1 Query Results CSV and TSV Formats ; SPARQL 1.1
  Federated Query (Recommandations du W3C, 2013). XQuery and XPath Functions and Operators 3.1 (Recommandation du W3C,
  2017) pour les fonctions, les casts et les expressions régulières ; XML Schema 1.1 Part 2: Datatypes (2012).
- Pérez, Arenas, Gutierrez, « Semantics and complexity of SPARQL » (ACM TODS 34(3), 2009) : la sémantique de
  l'algèbre, celle d'OPTIONAL.
- Ngo, Porat, Ré, Rudra, « Worst-case optimal join algorithms » (PODS 2012) et Ngo, Ré, Rudra, « Skew strikes back »
  (SIGMOD Record 2013) : Generic Join, qui répond à un basic graph pattern.
- R. Cox, « Regular Expression Matching: the Virtual Machine Approach » (2009), d'après celle de R. Pike : la Pike VM.
- Bizer, Schultz, « The Berlin SPARQL Benchmark » (International Journal on Semantic Web and Information Systems 5(2), 2009).
- Guo, Pan, Heflin, « LUBM: a benchmark for OWL knowledge base systems » (Journal of Web Semantics 3, 2005).
- Les suites de tests du W3C : github.com/w3c/rdf-tests (sparql/sparql11, sparql/sparql10).
- Oxigraph (oxigraph.org, 0.5.13), Apache Jena TDB2 (jena.apache.org, 6.3.0) : les géants mesurés.
