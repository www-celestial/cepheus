# RDF et ontologies

Cepheus lit et écrit les fichiers dans lesquels le monde publie ses données et ses ontologies : **RDF** (le Resource
Description Framework du W3C : un dataset, un ensemble de triples `sujet prédicat objet`, chaque nom un IRI, une
adresse web) dans ses six syntaxes, N-Triples, N-Quads, Turtle, TriG, RDF/XML et JSON-LD, et les deux propres à OWL,
la syntaxe fonctionnelle et OWL/XML (avec RDF/XML, les trois formes qu'enregistre Protégé). Un fichier se charge dans
une base comme des faits, en streaming (lu au fil de l'eau, sans tout garder en mémoire) et de façon reprenable ;
une ontologie écrite dans la forme RDF d'OWL (schema.org, FOAF, Dublin Core, SKOS, PROV-O, la Gene Ontology, l'univ-bench
de LUBM...) est raisonnée par les règles d'OWL 2 RL ([règles](rules.md#owl-2-rl-une-bibliothèque-de-règles)) ; une
base se réécrit en RDF, les faits écrits, ou avec les faits dérivés. Bibliothèque `cepheus_rdf` (module
`Cepheus_rdf`), commandes `cepheus load` et `cepheus dump`.

Un triple RDF est déjà un fait : `(chose, propriété, valeur)` est le `(sujet, prédicat, objet)` de RDF
([concepts](concepts.md#les-faits--le-modèle-entityattributevalue)). Ce que cette page ajoute, c'est la correspondance
exacte : quelle chose est un IRI, quelle propriété est un prédicat (une propriété de Cepheus a un seul type, un
prédicat RDF prend n'importe quel objet), quelle valeur est un literal (une valeur écrite dans le texte, avec son
datatype, son type de donnée), et comment la forme RDF d'OWL devient le vocabulaire de la bibliothèque OWL.

## Un tutoriel : une ontologie, des données, un fait dérivé, un export

En ligne de commande, sans serveur : `cepheus load` ouvre le dossier d'une base dans son propre process (comme
`cepheus restore` ; une base qu'un serveur tient est occupée, et `cepheus load DB FICHIER... --config FICHIER` y charge
à travers le serveur, comme tout programme écrit). Ici le vocabulaire de schema.org, puis un document JSON-LD de deux
livres qui nomme le contexte de schema.org, que `--context` lit dans un fichier (le contexte distant d'un document
n'est jamais récupéré sans permission) :

```json
{
  "@context": "https://schema.org/",
  "@graph": [
    { "@id": "https://example.org/book/1", "@type": "Book", "name": "Notes on the Analytical Engine",
      "author": { "@id": "https://example.org/ada" }, "datePublished": "1843", "numberOfPages": 66 },
    { "@id": "https://example.org/ada", "@type": "Person", "name": "Ada Lovelace", "birthDate": "1815-12-10" },
    { "@id": "https://example.org/book/2", "@type": "Book", "name": "Frankenstein",
      "author": { "@id": "https://example.org/mary" }, "datePublished": "1818" },
    { "@id": "https://example.org/mary", "@type": "Person", "name": "Mary Shelley" }
  ]
}
```

Puis (les commentaires du bloc, en anglais) : `--reason` définit OWL 2 RL avant de charger schema.org lui-même ;
`--derived` ajoute à l'export ce que les règles ont dérivé ; sans lui, l'export rend exactement ce qui a été chargé.

```sh
cepheus load db schemaorg-current-http.ttl --reason        # OWL 2 RL from now on, then schema.org itself
cepheus load db books.jsonld --context https://schema.org/=jsonldcontext.jsonld
cepheus dump db --derived --format ttl > closure.ttl      # with what the rules derived
cepheus dump db --format nq > db.nq                       # what was loaded, exactly
```

```text
cepheus: schemaorg-current-http.ttl: 17,515 triples in 1 group, 3,989 things and 475 properties made, in 2.01 s (8,694 triples/s; the groups' writes 1.19 s)
cepheus: books.jsonld: 14 triples in 1 group, 13 things and 8 properties made, in 2.85 s (4 triples/s; the groups' writes 0.21 s)
```

Dans `closure.ttl`, Ada telle que les règles la laissent (`schema:` est `http://schema.org/`, `ns54:`
`https://example.org/`) : une Person par le document, une `foaf:Person` par l'`owl:equivalentClass` de schema.org, une
Thing par `rdfs:subClassOf`, et son nom sous chaque propriété dont schema.org dit que `schema:name` est en dessous ou
la même :

```text
ns54:ada a foaf:Person, schema:Person, schema:Thing ;
  rdfs:label "Ada Lovelace" ;
  schema:name "Ada Lovelace" ;
  schema:birthDate "1815-12-10" ;
  ns18:hasName "Ada Lovelace" ;
  ns11:title "Ada Lovelace" ;
  dcterms:title "Ada Lovelace" .
```

Le second chargement a pris 2,85 s pour 14 triples : ses 8 propriétés nouvelles (une par prédicat et sorte d'objet)
et leurs membres sont un groupe à eux, et une écriture de l'ontologie est un changement des règles, qui les déplie à
nouveau sur les 17 515 triples de schema.org ([règles](rules.md#les-changements-des-règles-en-arrière-plan)). Un
chargement qui apporte de nouveaux prédicats le paie, une fois ; les 1 281 238 triples de LUBM(10) se chargent en
5 s environ.

La même chose avec une ontologie et des données à vous, deux fichiers Turtle, puis deux questions en SPARQL et le dump
avec les faits dérivés :

```turtle
# onto.ttl
@prefix : <http://example.org/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
:Professor rdfs:subClassOf :Person .
:advisor rdfs:range :Professor ; owl:inverseOf :advises .
:name rdfs:domain :Person .
```

```turtle
# data.ttl
@prefix : <http://example.org/> .
:ada :name "Ada Lovelace"@en ; :advisor :babbage .
:babbage :name "Charles Babbage" .
```

```sh
cepheus load people onto.ttl --reason --quiet
cepheus load people data.ttl --quiet
cepheus sparql people 'SELECT ?type WHERE { <http://example.org/babbage> a ?type } ORDER BY ?type' --format csv
cepheus sparql people 'SELECT ?who WHERE { <http://example.org/babbage> <http://example.org/advises> ?who }' --format csv
cepheus dump people --derived --format ttl
```

```text
type
http://example.org/Person
http://example.org/Professor
who
http://example.org/ada
@prefix ns1: <http://example.org/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
ns1:advisor rdfs:range ns1:Professor, ns1:Person ;
  owl:inverseOf ns1:advises .
ns1:name rdfs:domain ns1:Person .
ns1:Professor rdfs:subClassOf ns1:Person .
ns1:babbage a ns1:Professor, ns1:Person ;
  ns1:advises ns1:ada ;
  ns1:name "Charles Babbage" .
ns1:ada a ns1:Person ;
  ns1:advisor ns1:babbage ;
  ns1:name "Ada Lovelace"@en .
```

- Babbage est un Professor par le range (le type de la valeur) de `advisor`, et une Person deux fois : par
  `Professor ⊑ Person` et par le domain (le type du sujet) de `name`.
- `advises` n'a jamais été écrit : `owl:inverseOf` le donne.
- `name` est deux propriétés : une pour les textes en anglais, une pour les textes sans langue. Un prédicat est une
  propriété par sorte d'objet (ci-dessous).
- Le dump avec `--derived` contient la clôture ; sans lui, exactement les deux documents.

![Un document Turtle à gauche, à droite les faits qu'un chargement en fait (tirés d'un vrai chargement) : la chose de :ada avec son rdf/iri, son owl/Type, ses noms dans deux propriétés (en anglais, sans langue), son âge en Int, son advisor en lien ; en dessous, les enregistrements du mapping : le membre de :advisor et le chargement](images/rdf-mapping.svg)

## Le mapping

| RDF | dans Cepheus |
|---|---|
| un IRI, sujet ou objet | une chose, avec le fait `[t rdf/iri "IRI"]` : la table IRI ↔ chose, gardée dans la base, la même chose à chaque chargement |
| un blank node (un nœud sans IRI) que le document nomme (`_:b1`) | une chose nommée `"_:" ^ scope ^ ":" ^ label`, le scope étant les 16 premiers chiffres hexadécimaux du digest du fichier (BLAKE2b) : stable dans un chargement et d'un chargement du même fichier à l'autre |
| un blank node anonyme (`[ ]`, les nœuds d'une collection, un nœud JSON-LD sans `@id`) | une chose sans nom |
| un prédicat qui a des IRI ou des blank nodes pour objets | la propriété `rdf/P` (un lien, plusieurs valeurs) |
| un prédicat qui a des literals | une propriété par datatype : `rdf/P ^^D`, `rdf/P ^^D FORME`, ou `rdf/P @tag` pour une langue (le tag en minuscules) |
| un triple d'un named graph (un graphe nommé) G | le même, avec ` graph G` après le nom |
| `rdf:type`, `rdfs:subClassOf`, `owl:equivalentClass`, ... avec des liens | les propriétés de la bibliothèque OWL elles-mêmes (`owl/Type`, `owl/SubClassOf`, ...) |
| une propriété d'un prédicat, du graphe par défaut | une chose **membre**, sa description pour OWL : `[m rdf/predicate t_P] [m rdf/kind "suffixe"] [m owl/Property p]` |
| un chargement | une chose `[L rdf/source scope]`, et `[L rdf/loaded N]` pour chaque groupe : l'offset du fichier qu'il a atteint |

Aucun IRI ne contient d'espace, si bien que le nom d'une propriété se relit en son prédicat et sa sorte. Propriétés et
règles se partagent les ids 16 à 65 535 : un dataset de plus de prédicats fois sortes que cela est refusé quand les ids
s'épuisent, avec un message, avant que le groupe qui demande le suivant soit écrit.

**Les literals.** Un literal est exactement une valeur de son datatype, ou son texte : aucun literal n'est perdu.

| datatype | valeur | la forme de la propriété |
|---|---|---|
| `xsd:string` | `Text` | aucune |
| `rdf:langString` (un texte dans une langue) | `Text` (`"Hello"@en` est `Text "Hello"` dans la propriété `rdf/P @en`) | aucune (la langue est dans le nom) |
| `xsd:integer`, `int`, `long`, `short`, `byte`, `nonNegativeInteger` et les autres entiers | `Int` (63 bits, dans l'étendue du type) | aucune |
| `xsd:decimal` | `Money` de 6 chiffres après la virgule (de -4,6 x 10^12 à 4,6 x 10^12, au millionième) : `12.50` est `Money 12500000` | aucune |
| `xsd:double`, `xsd:float` | `Float` (un float arrondi à 32 bits) | aucune |
| `xsd:boolean` | `Bool` | aucune |
| `xsd:dateTime`, `xsd:date` | `Date` : un dateTime avec un fuseau, son instant ; une date, son jour | son fuseau tel qu'écrit : `Z`, `local` (aucun), `+02:00` |
| tout autre (`xsd:time`, `gYear`, `duration`, `anyURI`, `rdf:HTML`, `rdf:JSON`, un datatype à soi) | `Text`, sa forme lexicale | aucune |
| un literal que la valeur de son datatype ne peut tenir (un entier au-delà de 63 bits, un décimal de 7 chiffres après sa virgule ou au-delà de 4,6 x 10^12, une heure plus fine que la milliseconde, un literal mal typé) | `Text`, sa forme lexicale | `lex` |

Ce qui change au retour, c'est seulement une forme lexicale qui n'est pas canonique : `"01"^^xsd:integer` revient en
`"1"`, `"1e10"^^xsd:double` en `"1.0E10"`, `"12.50"^^xsd:decimal` en `"12.5"` et `"+3"` en `"3.0"` (le décimal
canonique de XSD : un chiffre de chaque côté du point), `"1"^^xsd:boolean` en `"true"` : la même valeur, comme Oxigraph
les rend. Tout autre literal revient tel qu'il a été écrit (une date garde son fuseau) ; un tag de langue revient en
minuscules (`"Hi"@EN` en `"Hi"@en` : RDF 1.1 compare les tags sans la casse, son espace de valeurs les tient en
minuscules), si bien que `"Hi"@EN` et `"Hi"@en` sont un seul terme.

Pourquoi une propriété par langue, et une pour les décimaux. Le texte d'une chose dans une langue est une lecture,
comme toute valeur d'une propriété : un rang, deux offsets, le texte (le label français d'une chose de Wikidata,
0,5 µs). Toutes les langues d'un prédicat dans une propriété ont été essayées : les labels de Wikidata en des
centaines de langues font ainsi moins de propriétés, et ses 3 premiers millions de triples se chargeaient plus vite,
en moins de mémoire et de disque (6 846 propriétés au lieu de 10 634, 32 s au lieu de 43, 717 Mo de mémoire au lieu de 989, 409 Mo sur le disque au lieu de 676) ; mais une chose y tient 57 labels en moyenne, et son label dans
une langue les lisait tous, 5 µs au lieu de 0,5 : une lecture plus lente que celle-ci, donc pas gardée. Une propriété
est une section de chaque run, avec une rank table (la table des rangs) sur les choses de sa première à sa dernière :
des centaines de propriétés clairsemées coûtent leurs sections à chaque run. Un tag de langue doit être fait des lettres, chiffres et `-` de BCP 47 (la grammaire de RDF 1.1 ; un tag du
`xml:lang` de RDF/XML ou du `@language` de JSON-LD qui tient un autre caractère est refusé, avec sa ligne), pour tenir
dans le nom d'une propriété. Les 6 chiffres des décimaux : le plus de décimaux d'une tranche de 3 millions de triples
de Wikidata qu'une seule échelle tient exactement (98,3 % : 6 en tient 20 969 sur 21 342, 9 en tient 20 795, 2 en
tient 19 802) ; les autres sont leur texte, exact lui aussi.

**Les doublons et la reprise.** Le même IRI est la même chose, un blank node nommé du même fichier le même nom de
skolem (le nom qui remplace un blank node), et un `Add` d'un fait qui existe ne change rien : un fichier chargé deux
fois ne change rien ; le second `cepheus load` voit que la base le tient en entier et le dit (`--again` le recharge, et
les faits sont les mêmes). Chaque groupe d'un chargement est atomique et note l'offset qu'il a atteint : un chargement
arrêté par un crash, une coupure de courant ou une erreur reprend, quand on le relance, après son dernier groupe
(N-Triples et N-Quads par un seek, un saut dans le fichier ; les autres syntaxes sont relues jusque-là sans écrire,
pour garder leurs préfixes et leur base). Une erreur donne sa ligne et sa colonne ; rien du groupe où elle est n'est
écrit.

**Les named graphs.** Par défaut (`--graph keep`) les triples d'un named graph vont dans des propriétés à eux
(`rdf/P graph G`), à part de ceux du graphe par défaut, et OWL 2 RL raisonne sur le graphe par défaut. `--graph merge`
charge chaque triple dans le graphe par défaut ; `--graph IRI` charge le graphe par défaut d'un fichier dans le graphe
IRI.

**`rdf/iri` prend plusieurs valeurs et n'est pas unique** : l'égalité d'OWL (`owl:sameAs`, une propriété functional
ou inverse functional) fait de deux choses une seule, et la réécriture du moteur donne au représentant les IRI de ses
membres ([égalité](rules.md#légalité--des-classes-de-choses-égales)) ; une propriété unique ou à une valeur refuserait
cette fusion. Un chargement garde la table à une chose par IRI ; deux chargements dans une base en même temps
pourraient chacun faire une chose d'un IRI nouveau pour les deux (un chargement à la fois par base).

## La forme RDF d'OWL et la bibliothèque OWL

Le vocabulaire de la bibliothèque diffère de la forme RDF d'OWL de quatre façons ([le vocabulaire](rules.md#le-vocabulaire)) :
les axiomes sur une propriété sont sur une chose qui la décrit, les listes sont les valeurs d'une propriété à
plusieurs valeurs, une chaîne est une chose à deux liens, et les axiomes n-aires sont leurs paires. Un chargement fait
le pont de deux façons : des **règles** là où Datalog sait le dire (tenues à jour par chaque écriture qui suit,
retraits compris), et la **dernière étape** du chargement là où il ne sait pas (la propriété d'une liste ne peut pas
être la tête d'une règle ; une paire demande x ≠ y ; une chaîne de trois demande une propriété à elle).

| la forme RDF d'OWL | ce qui donne le vocabulaire de la bibliothèque |
|---|---|
| `rdf:type`, `rdfs:subClassOf`, `owl:equivalentClass`, `owl:disjointWith`, `owl:complementOf`, `owl:sameAs`, `owl:differentFrom`, `owl:someValuesFrom`, `owl:allValuesFrom`, `owl:onClass`, `owl:hasValue` (une chose) | les mêmes faits : ces prédicats sont les propriétés de la bibliothèque |
| `rdfs:domain`, `rdfs:range` sur P | une règle les donne aux membres de P (un range à ses membres de liens seulement) |
| `P a owl:FunctionalProperty` (et InverseFunctional, Transitive, Symmetric, Asymmetric, Irreflexive) | une règle : `[m owl/Functional true]` sur les membres de P (les quatre derniers sur ses membres de liens) |
| `rdfs:subPropertyOf`, `owl:equivalentProperty`, `owl:propertyDisjointWith`, `owl:inverseOf` entre P et Q | une règle, sorte par sorte : le membre de P d'une sorte reçoit le membre de Q de la même sorte (`name ⊑ rdfs:label` : les noms en anglais sous les labels en anglais) ; les inverses entre liens seulement ; la dernière étape fait les membres qui manquent à Q |
| `owl:onProperty P` d'une restriction | une règle : l'`owl/OnProperty` de la restriction est chaque membre de P (de liens seulement pour `allValuesFrom` et `hasValue`) |
| `owl:maxCardinality`, `owl:maxQualifiedCardinality` 0 ou 1 | une règle copie l'entier |
| `owl:intersectionOf`, `owl:unionOf`, `owl:oneOf`, `owl:disjointUnionOf` (une liste) | la dernière étape : un fait par membre |
| `owl:hasKey` (une liste) | la dernière étape : le membre unique de P, une propriété de la clé |
| `owl:propertyChainAxiom` (p1 ... pn) | la dernière étape : des chaînes de deux sur les nœuds de la liste, une propriété `rdf/chain NŒUD i` pour chaque étape du milieu |
| `owl:AllDisjointClasses`, `owl:AllDifferent`, `owl:AllDisjointProperties` (`owl:members`, `owl:distinctMembers`) | la dernière étape : leurs paires dans `rdf/disjointPair`, `rdf/differentPair`, `rdf/disjointPropertyPair`, que des règles changent en celles de la bibliothèque |
| `owl:NegativePropertyAssertion` | `owl:sourceIndividual`, `owl:targetIndividual` tels quels ; `owl:assertionProperty` par une règle |

Tout est aussi gardé tel que chargé (le `rdf:first` et le `rdf:rest` des listes, les axiomes bruts), si bien que
`cepheus dump` rend les fichiers, et qu'une requête [SPARQL](sparql.md) voit le RDF tel qu'il a été écrit.

**Ce sur quoi aucune règle ne raisonne est dit, jamais jeté.** La dernière étape le liste, avec un compte et les
premiers sujets : `owl:minCardinality`, `owl:cardinality`, `owl:qualifiedCardinality` et un `maxCardinality` au-dessus
de 1 (hors d'OWL 2 RL), `owl:hasSelf` et `owl:ReflexiveProperty` (sauf si le vocabulaire du [reasoner
EL](reasoner.md) est déclaré : ils sont alors ses entrées `owl/HasSelf` et `owl/Reflexive`), les
data ranges (`owl:onDatatype`,
`owl:withRestrictions`, un `oneOf` de literals), un `hasValue` d'un literal (aucune règle de la bibliothèque n'en
prend), une clé dont la propriété a des valeurs de plusieurs sortes ou pas encore (relancez la dernière étape après
les données : chaque `cepheus load` la lance après ses fichiers). Leurs triples sont dans la base ; seul le raisonnement les laisse.

## Les syntaxes, et les suites de tests du W3C

| syntaxe | lecteur | sa suite du W3C (rdf-tests, rdf11 ; json-ld-api, toRdf) |
|---|---|---|
| N-Triples | une déclaration par ligne, des IRI absolus | **70 / 70** |
| N-Quads | la même, un graphe après l'objet | **87 / 87** |
| Turtle | une descente récursive sur la grammaire de Turtle, `[ ]` et `( )` imbriqués à 256 niveaux au plus | **313 / 313** (145 tests d'évaluation) |
| TriG | la même, des blocs de graphes | **357 / 357** (143 tests d'évaluation) |
| RDF/XML | un lecteur XML 1.0 à lui, puis la grammaire de RDF 1.1 XML Syntax, un nœud de premier niveau à la fois | **166 / 166** (132 tests d'évaluation) |
| JSON-LD | JSON (RFC 8259), puis les algorithmes de JSON-LD 1.1 (le traitement des contextes, l'expansion, la node map, vers RDF) | **449 / 457** de JSON-LD 1.1 (les 11 tests réservés aux processeurs 1.0 non lancés) |

Le dataset de chaque test d'évaluation est aussi écrit par chacun des six writers et relu (**2 083 / 2 083** allers-
retours, et 17 qu'une syntaxe ne peut pas porter : un named graph en Turtle, un caractère de contrôle en XML), et
chargé dans un fork puis dumpé (**414 / 414** donnent le dataset attendu, literals canoniques). `test/rdf_suite.exe DIR`
les lance.

Les huit tests JSON-LD qui échouent : `tc037` et `tc038` (un contexte propre à une propriété qui est un alias de
`@nest`), `te075` (sa sortie attendue a des blank nodes comme prédicats, du RDF généralisé, que N-Quads ne lit pas),
`te111` et `te112` (un `@vocab` relatif à un autre `@vocab` relatif), `te122` et `tpr39` (des IRI qui ont la forme d'un
mot-clé), `tpr32` (un `@type` protégé redéfini).

**Les writers.** N-Triples et N-Quads dans leur forme canonique ; Turtle et TriG avec les prédicats et objets d'un
sujet groupés, les préfixes déclarés quand leur namespace apparaît pour la première fois (un bloc de graphe TriG fermé
et rouvert autour d'un), nombres et booléens sous leur forme courte ; RDF/XML un `rdf:Description` par sujet (un
prédicat dont l'IRI ne finit pas par un nom XML ne peut pas s'écrire : le writer le dit) ; JSON-LD sous la forme
expansée aplatie. Tous en streaming : la mémoire d'un dump ne grandit pas avec la base.

## Les syntaxes propres d'OWL : la syntaxe fonctionnelle et OWL/XML

Des axiomes ne sont souvent pas écrits en RDF : Protégé enregistre les fichiers `.owl` dans trois syntaxes, RDF/XML, la
**syntaxe fonctionnelle d'OWL 2** (functional syntax : `SubClassOf(:Laptop :Computer)`, la notation d'OWL propre au
W3C [W3C OWL 2 FS 2012]) et **OWL/XML** (les mêmes axiomes en éléments XML [W3C OWL 2 XML 2012]) ; les tests d'ELK et
de HermiT sont en syntaxe fonctionnelle. Cepheus lit les deux, et écrit les deux :

```sh
cepheus load db park.ofn            # the functional syntax (.ofn), OWL/XML (.owx)
cepheus load db park.owl            # the syntax its first 4 KiB show: OWL/XML, functional, else RDF/XML
cepheus dump db --format ofn > park.ofn
cepheus dump db --format owx > park.owx
```

- **Lues comme leurs triples.** Un document dans l'une ou l'autre syntaxe devient les triples que le mapping d'OWL vers
  les graphes RDF donne à chaque axiome (OWL 2 Mapping to RDF Graphs, table 1 [W3C OWL 2 RDF 2012]), puis se charge
  comme le RDF : les mêmes faits que le fichier RDF/XML qu'aurait enregistré Protégé, les mêmes règles et le même
  reasoner dessus, les mêmes groupes reprenables. Une expression de classe s'imbrique sur 256 niveaux au plus ; une
  erreur de syntaxe nomme sa ligne et sa colonne. Un fichier `.owl` (ou `--format owl`) se lit dans la syntaxe que
  montrent ses 4 premiers Kio.
- **Écrites depuis les triples.** Un dump dans ces syntaxes relit les triples de la base comme les axiomes d'OWL (le
  mapping à l'envers, ses tables 3 à 18 : le blank node d'une restriction, une liste, un axiome annoté), puis écrit
  chacun. Une classe ou une propriété qu'aucun axiome ne déclare est déclarée par son usage ; l'en-tête (l'IRI du
  document, sa version, ses imports) est celui du document chargé quand les triples n'en tiennent pas. Un triple qui ne
  fait aucun axiome (des données RDF simples, une liste cassée) ne peut pas s'écrire dans ces syntaxes : le dump dit
  lequel, et Turtle le garde. Le label d'un blank node qui n'est pas un nom XML est renommé en OWL/XML.
- **Depuis Cesia**, la même chose avec `Load(source, "functional", db)`, `"owlxml"` ou `"owl"`, et
  `Dump("functional", db)` ou `"owlxml"` ([Load, Loads et Dump](cesia.md#les-documents-rdf--load-loads-et-dump)).

**Testé** sur les documents des autres (`tools/owl-suites.sh DIR` les télécharge, `test/owl_syntax_suite.exe DIR` les
fait tourner) :

| suite | ce qui est vérifié | réussis |
|---|---|---|
| les entrées de test d'ELK (syntaxe fonctionnelle, avec leurs taxonomies attendues) | chargées à travers la base et classifiées par le [reasoner EL](reasoner.md) : la taxonomie attendue | **69 / 71** (2 nomment `owl:topObjectProperty` et `owl:bottomObjectProperty`, que le vocabulaire n'a pas) |
| les mêmes, en dump | le dump en syntaxe fonctionnelle, puis le dump en OWL/XML, relus : les mêmes axiomes | **71 / 71** et **71 / 71** |
| les tests OWL 2 du W3C (approuvés), leurs documents en syntaxe fonctionnelle | en dump en syntaxe fonctionnelle et en OWL/XML, relus : les mêmes axiomes | **78 / 78** et **78 / 78** |
| les mêmes, prémisses à la fois en syntaxe fonctionnelle et en RDF/XML | les triples de la prémisse fonctionnelle sont ceux de la prémisse RDF/XML | **36 / 40** (les 4 autres : un défaut des données du test, vérifié par sa correction exacte) |
| le Primer OWL 2 du W3C, ses exemples dans chaque syntaxe | les exemples OWL/XML donnent les triples des fonctionnels | **54 / 57** (3 coquilles de la page elle-même) |
| le même | les exemples fonctionnels écrits en OWL/XML et relus | **57 / 57** |
| les entrées d'ELK, 20 signatures aléatoires chacune | chaque ⊥-module classifié seul donne ce que donne le tout entre les classes de la signature ; chaque axiome laissé de côté est local | **1360 / 1360** |

## Les chargements : registres, versions et imports

Chaque document chargé garde un **registre**, une chose de la base : son nom, le digest (l'empreinte) de ses octets,
les groupes qui l'ont écrit, jusqu'où chacun est allé, et son en-tête : l'IRI `owl:Ontology`, son `owl:versionIRI`,
ses `owl:imports`. Ainsi :

- **Un chargement est reprenable** : coupé (une connexion perdue, un serveur arrêté), le même document chargé à nouveau
  reprend depuis son dernier groupe ; chargé en entier, il ne l'est pas une deuxième fois (son digest le nomme).
- **Une nouvelle version** d'un document (`replaces` : le registre de son ancienne version) n'écrit que la différence,
  en retraits et en ajouts dans des groupes ; un blank node dont les triples restent les mêmes (une restriction, une
  liste) est gardé tel quel, si bien que les faits qui le nomment ne changent pas. Dans une vue Suppose d'un serveur,
  l'ancienne version est un chargement fait avant la vue : un chargement fait dans la vue n'a pas d'historique où la
  lire (une vue n'en garde pas), et sa nouvelle version est refusée (`"invalid"`) : chargez-la sans `replaces`.
- **Les imports sont gardés, jamais suivis** : un programme charge ce qu'un document importe, depuis où il le choisit ;
  un chargement n'atteint jamais le réseau.
- **Un chargement se défait** en défaisant ses groupes ([l'historique](cesia.md#lhistorique--groups-history-at-suppose-revert-et-restore)).
- **Un fait que plusieurs documents énoncent** reste tant que l'un d'eux l'énonce encore : la déclaration d'une classe
  que deux documents partagent, par exemple. Un registre note les faits que son document a trouvés déjà là en arrivant
  (`rdf/also`), et ceux que ses groupes ont écrits et qu'il n'énonce plus quand un autre document les énonce
  (`rdf/gave`) ; une nouvelle version sans le fait, ou le revert des groupes d'un chargement, ne l'enlève que quand plus
  aucun document chargé ne l'énonce. Un fait qu'un programme a écrit avant qu'un document l'énonce reste quand ce
  document cesse de l'énoncer, et de même un fait qu'un autre a écrit de nouveau après qu'une version du document l'a
  abandonné.

Les axiomes d'une base, relus depuis ses triples, donnent aussi ses **modules** : le morceau des axiomes et des règles
dont un ensemble de classes a besoin ([Module](cesia.md#module--le-morceau-dont-un-modèle-a-besoin)), pour un modèle.

## Les limites

- Les documents JSON-LD se lisent en entier (256 Mio au plus) ; les autres syntaxes en streaming.
- RDF 1.2 (les triple terms, `rdf:dirLangString`) n'est pas lu ; un `@direction` de JSON-LD est laissé, sauf si
  `rdfDirection` est donné (l'option de la bibliothèque).
- Un blank node en prédicat (le RDF généralisé de JSON-LD) n'a pas de place : un tel triple n'est pas chargé.
- Les literals d'un prédicat en plusieurs datatypes sont plusieurs propriétés : une question sur tous les demande à
  chacune.
- Les règles de schéma d'OWL 2 RL sur une ontologie de nombreuses restrictions sont lentes (la Gene Ontology : voir
  plus haut).
- Des milliers de prédicats se chargent plus lentement qu'Oxigraph ne les charge (une propriété par prédicat, chacune
  une section de chaque run : Wikidata, plus haut).
- Un chargement à la fois par base.
- Un dump en syntaxe fonctionnelle ou en OWL/XML, et un module, lisent en mémoire les triples du graphe entier pour
  trouver les axiomes (les autres syntaxes sont en streaming).
- `owl:topObjectProperty`, `owl:bottomObjectProperty` et leurs jumeaux de données n'ont pas de propriété dans le
  vocabulaire de la bibliothèque OWL : un axiome qui les nomme se charge en triples, et aucune règle ni aucun reasoner
  ne le lit.

## SPARQL

SPARQL 1.1, Query et Update, ses formats de résultats et son protocole en HTTP : [SPARQL](sparql.md). Un basic graph
pattern (un ensemble de triples à variables) est fait de questions de Cepheus sur les propriétés du mapping de cette
page, un update (une requête qui change les données) un seul groupe.

## Références

- RDF 1.1 Concepts and Abstract Syntax ; RDF 1.1 N-Triples ; N-Quads ; Turtle ; TriG ; RDF 1.1 XML Syntax
  (Recommandations du W3C, 2014). JSON-LD 1.1 et JSON-LD 1.1 Processing Algorithms and API (Recommandations du W3C,
  2020). OWL 2 Web Ontology Language : Mapping to RDF Graphs, et Profiles (Recommandations du W3C, 2012). XML 1.0
  (Fifth Edition, 2008) et Namespaces in XML 1.0 (Third Edition, 2009). RFC 3986 (les URI : section 5.2, résoudre une
  référence), RFC 3629 (UTF-8), RFC 8259 (JSON), RFC 8785 (la canonicalisation de JSON, pour `rdf:JSON`), RFC 7693
  (BLAKE2).
- OWL 2 Web Ontology Language : Structural Specification and Functional-Style Syntax [W3C OWL 2 FS 2012], XML
  Serialization [W3C OWL 2 XML 2012], Mapping to RDF Graphs [W3C OWL 2 RDF 2012], Primer (Recommandations du W3C,
  Second Edition, 2012) : les deux syntaxes et le mapping dans les deux sens
  ([références](references.md#formules-historique-et-syntaxes-dowl)).
- Les suites de tests du W3C : github.com/w3c/rdf-tests (rdf/rdf11), github.com/w3c/json-ld-api (tests/toRdf) ; les
  cas de test OWL 2 du W3C (approuvés) et les entrées de test d'ELK (github.com/liveontologies/elk-reasoner).
- Neumann, Weikum, « RDF-3X: a RISC-style engine for RDF » (PVLDB 2008) et Weiss, Karras, Bernstein, « Hexastore:
  sextuple indexing for Semantic Web data management » (PVLDB 2008) : un triple gardé dans chaque ordre dont une
  jointure a besoin, des ids pour les IRI (Cepheus : trois ordres de chaque fait, une chose par IRI).
- Motik, Nenov, Piro, Horrocks, Olteanu, « Parallel materialisation of Datalog programs in centralised, main-memory
  RDF systems » (AAAI 2014) : la matérialisation de RDFox, le modèle des règles de Cepheus.
- Oxigraph (oxigraph.org, 0.5.13), Apache Jena TDB2 (jena.apache.org, 6.3.0) : les géants mesurés.
- Guo, Pan, Heflin, « LUBM: a benchmark for OWL knowledge base systems » (Journal of Web Semantics, 2005).
- The Gene Ontology Consortium, « The Gene Ontology knowledgebase in 2023 » (Genetics, 2023) ; go.owl sous CC BY 4.0.
  Les dumps de Wikidata (dumps.wikimedia.org) sous CC0.
