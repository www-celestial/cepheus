# SPARQL

**SPARQL** (le SPARQL Protocol and RDF Query Language du W3C, version 1.1) pose des questions à des données RDF et les
change. Cepheus y répond sur le RDF que tient une base ([RDF et ontologies](rdf.md) : les fichiers chargés, les faits
qu'OWL 2 RL a dérivés), sans second store (un second lieu où garder les données) ni second moteur : un **basic graph
pattern** (un ensemble de triples à variables, les triples d'une requête, `?p schema:name ?n`) est fait de questions
de Cepheus, auxquelles répond le Generic Join du moteur (sa jointure, qui avance une variable à la fois sur tous les
patterns) sur ses index ; un **update** (une requête qui change les données : `INSERT DATA`, `DELETE ... WHERE`) est
un seul groupe de Cepheus, tout ou rien, avec son qui et son pourquoi, dans le journal pour toujours. Chaque forme,
pattern, fonction, agrégat et property path (un chemin le long des propriétés) de SPARQL 1.1 Query et Update, ses
quatre formats de résultats, et son protocole en HTTP sur le serveur ; depuis Cesia et depuis la ligne de commande.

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

Dans un fork (la base d'un test, sans serveur), les mêmes appels : un update, puis une requête avec un paramètre.

```cesia norun
test = result.Unwrap(cepheus.Fork(cepheus.Empty))
two = "PREFIX : <http://example.org/> INSERT DATA { :ada :name \"Ada\" ; :born 1815 . :bob :name \"Bob\" ; :born 1950 }"
io.Print(result.Unwrap(cepheus.SparqlUpdate(two, test)).Added, "triples added in one group")
old = "SELECT ?n WHERE { ?p <http://example.org/name> ?n ; <http://example.org/born> ?y FILTER(?y < ?limit) }"
for row in result.Unwrap(cepheus.Sparql(old, test, params = {limit: 1900})).Rows
  io.Print(row.n)
end
```

```text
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

**`REGEX` et `REPLACE`** tournent sur le moteur d'expressions régulières du cœur de Cepheus, celui qu'utilisent les
`REGEXTEST`, `REGEXEXTRACT` et `REGEXREPLACE` des formules ([formules](formulas.md#les-expressions-régulières)) : les
motifs et les flags de XPath (`s`, `m`, `i`, `x`, `q`), reconnus par une Pike VM (d'après Pike et Thompson ; Cox 2009),
si bien qu'une correspondance prend au plus (la longueur du texte) × (la longueur du motif) pas quel que soit le
motif : une requête est un texte venu de n'importe qui, et aucun motif ne peut la faire revenir en arrière sans fin
(backtracking). Ce qu'une VM ne sait pas faire est refusé avec un message : les back-references (`\1`, un renvoi au
texte d'un groupe). Les tests `functions` ci-dessus passent sur lui comme avant qu'il ne rejoigne le cœur.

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
