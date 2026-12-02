# RDF et ontologies

Cepheus lit et écrit les fichiers dans lesquels le monde publie ses données et ses ontologies : **RDF** (le Resource
Description Framework du W3C : un dataset, un ensemble de triples `sujet prédicat objet`, chaque nom un IRI, une
adresse web) dans ses six syntaxes, N-Triples, N-Quads, Turtle, TriG, RDF/XML et JSON-LD. Un fichier se charge dans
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
5 s environ ([plus bas](#face-aux-géants)).

En OCaml, la même chose dans un fork (une ontologie et des données en texte Turtle), un type dérivé, sa preuve, une
propriété inverse, les propriétés d'un prédicat, et le dump avec les faits dérivés :

```ocaml
open Cepheus
module R = Cepheus_rdf

let onto = {|@prefix : <http://example.org/> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
:Professor rdfs:subClassOf :Person .
:advisor rdfs:range :Professor ; owl:inverseOf :advises .
:name rdfs:domain :Person .|}

let data = {|@prefix : <http://example.org/> .
:ada :name "Ada Lovelace"@en ; :advisor :babbage .
:babbage :name "Charles Babbage" .|}

let () =
  let db = fork empty in
  let vo = Result.get_ok (R.setup db) in
  Result.get_ok (R.reason db vo);
  let load s = ignore (Result.get_ok (R.load_string db vo (R.options R.Turtle) s)) in
  load onto;
  load data;
  ignore (Result.get_ok (R.map_owl db vo));
  let v = view db in
  let thing iri = Option.get (R.thing v vo ("http://example.org/" ^ iri)) in
  let name t = match R.iri v vo t with R.Iri s -> s | R.Blank b -> "_:" ^ b | R.Literal _ -> "?" in
  let types t = List.filter_map (function Link c -> Some (name c) | _ -> None) (values v t vo.o.type_) in
  Printf.printf "babbage: %s\n" (String.concat ", " (List.sort compare (types (thing "babbage"))));
  (match why v (thing "babbage") vo.o.type_ (Link (thing "Person")) with
   | Some (By b) -> Printf.printf "a Person by %s, from %d facts\n" b.rule (List.length b.from)
   | _ -> ());
  let advises = Option.get (R.property v vo ~pred:"http://example.org/advises" ~suffix:"") in
  Printf.printf "babbage advises %s\n" (String.concat ", " (List.map (function Link t -> name t | _ -> "") (values v (thing "babbage") advises)));
  List.iter (fun (sfx, p) -> Printf.printf "<name>%s is property %s\n" sfx (Option.get (describe v p)).name) (R.properties v vo "http://example.org/name");
  let w = R.writer R.Turtle print_string in
  ignore (R.dump ~derived:true v vo w)
```

```output
babbage: http://example.org/Person, http://example.org/Professor
a Person by owl/prp-dom, from 3 facts
babbage advises http://example.org/ada
<name> @en is property rdf/http://example.org/name @en
<name> ^^http://www.w3.org/2001/XMLSchema#string is property rdf/http://example.org/name ^^http://www.w3.org/2001/XMLSchema#string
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
  `Professor ⊑ Person` et par le domain (le type du sujet) de `name` ; `why` donne une preuve (`prp-dom`, à partir du
  domain, de la propriété du membre et du nom).
- `advises` n'a jamais été écrit : `owl:inverseOf` le donne.
- `name` est deux propriétés : une pour les textes en anglais, une pour les textes sans langue. Un prédicat est une
  propriété par sorte d'objet (ci-dessous).
- Le dump avec `~derived:true` contient la clôture ; sans lui, exactement les deux documents.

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
des centaines de propriétés clairsemées coûtent leurs sections à chaque run ([la tranche de Wikidata](#face-aux-géants)
plus bas). Un tag de langue doit être fait des lettres, chiffres et `-` de BCP 47 (la grammaire de RDF 1.1 ; un tag du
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
EL](reasoner.md) est déclaré, `Cepheus.Dl.setup` : ils sont alors ses entrées `owl/HasSelf` et `owl/Reflexive`), les
data ranges (`owl:onDatatype`,
`owl:withRestrictions`, un `oneOf` de literals), un `hasValue` d'un literal (aucune règle de la bibliothèque n'en
prend), une clé dont la propriété a des valeurs de plusieurs sortes ou pas encore (relancez la dernière étape après
les données : `Cepheus_rdf.map_owl`). Leurs triples sont dans la base ; seul le raisonnement les laisse.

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

## Des ontologies et des données réelles

Chargées sur ce portable (Intel i7-4720HQ, 4 cœurs, SSD SATA, 11 Go de mémoire ; d'autres jobs tournant à côté).

Chacune chargée dans une base neuve, seule (avec `--reason` : OWL 2 RL défini d'abord), comme les chargements
ci-dessous, n = 7 (la Gene Ontology : n = 3 ; avec OWL 2 RL, n = 1) ; « dérivés » compte les faits que les règles ont
ajoutés ; « non raisonné », le rapport de la dernière étape.

| ontologie | syntaxe | triples | Cepheus | avec OWL 2 RL | dérivés | Oxigraph | Jena TDB2 | non raisonné |
|---|---|---|---|---|---|---|---|---|
| schema.org (courante, https) | Turtle | 17 515 | 0,603 s [0,187, 2,442] | 1,376 s [0,793, 2,044] | 14 226 | **0,466 s** [0,277, 0,905] | 5,526 s | rien |
| FOAF | RDF/XML | 631 (635 écrits) | **0,172 s** [0,076, 2,240] | 0,385 s | 196 | 0,329 s [0,138, 0,554] | 3,727 s | rien |
| Dublin Core terms | Turtle | 700 | **0,250 s** [0,083, 0,628] | 0,520 s | 254 | 0,319 s [0,167, 0,634] | 4,277 s | rien |
| SKOS | RDF/XML | 252 (254 écrits) | 0,235 s [0,083, 0,600] | **0,195 s** | 55 | 0,244 s [0,139, 0,714] | 4,425 s | rien |
| PROV-O | Turtle | 1 146 | **0,157 s** [0,135, 0,243] | 0,187 s | 733 | 0,177 s [0,137, 0,883] | 2,715 s | rien |
| l'univ-bench de LUBM | RDF/XML | 293 (306 écrits) | **0,092 s** [0,077, 0,168] | 0,185 s | 105 | 0,167 s [0,131, 0,248] | 2,232 s | rien |
| Gene Ontology (2026-07-26) | RDF/XML, 130 Mo | 1 445 043 | **10,053 s** [6,469, 15,027] | 629,72 s (n = 1) | 2 196 023 | 11,633 s [10,343, 16,527] | 22,682 s [18,847, 24,263] | rien |

(Des triples distincts : les fichiers de FOAF, de SKOS et d'univ-bench en écrivent certains deux fois, et un triple
est un fait une seule fois.) La mémoire et le disque suivent les chargements ci-dessous : la Gene Ontology en 211 Mo et
81 Mo sur le disque, contre 1 041 Mo et 134 Mo pour Oxigraph et 2 222 Mo et 424 Mo pour Jena. Les petites ontologies
se chargent en un dixième à un cinquième de seconde dans chaque store sauf Jena, dont la JVM démarre en 2 à 4 s.

**La Gene Ontology avec OWL 2 RL : 630 s.** Ses 1,4 M de triples tiennent environ 30 000 restrictions
(`owl:someValuesFrom` sur `part_of` et les autres relations), et les règles de schéma d'OWL 2 RL comparent deux à deux
les restrictions sur une même propriété (scm-svf1 : ∃p.C ⊑ ∃p.D quand C ⊑ D), sur une hiérarchie de sous-classes que
les règles ferment aussi : la clôture tient 3 641 066 faits, dont 2 196 023 dérivés, calculés en 10,5 minutes. Le
[reasoner EL](reasoner.md) (la Gene Ontology est en OWL 2 EL) la classifie en quelques secondes par ce chargement, à
côté de ces règles ou sans elles : les mêmes 355 356 subsomptions qu'ELK ([ses
chiffres](reasoner.md#ce-que-cela-coûte-et-face-aux-géants)). (Avant que la propriété d'une restriction soit faite dès
qu'elle est nommée, le chargement prenait
7,8 s, ses restrictions laissées sans propriété jusqu'à la dernière étape, que le budget de travail refusait alors :
les 630 s sont le prix du raisonnement sur elles.)

## Face aux géants

Chaque côté charge un fichier N-Triples dans un dossier neuf, durablement, comme un utilisateur le ferait, épinglé
par `taskset` sur deux cœurs physiques (les CPU 0, 1, 4, 5), les côtés à tour de rôle, `bench/rdf.sh` : Cepheus par
`cepheus load` (sans règles), et avec OWL 2 RL (univ-bench chargé d'abord avec `--reason`, les données raisonnées
pendant le chargement : 76 000 faits dérivés à LUBM(1)) ; Oxigraph 0.5.13 par son bulk loader (`Store.bulk_load`, les
fichiers de RocksDB écrits directement) ; Apache Jena TDB2 6.3.0 par `tdb2.tdbloader` (son loader par défaut,
`-Xmx3G`). Les données : des universités à la forme de LUBM, tirées des étendues publiées de son générateur, avec ses
IRI (`bench/lubm_nt.exe` : le générateur officiel, un programme Java téléchargé, n'a pas été lancé ici) ; Wikidata 3 M, les 3 premiers millions de triples de son dump `latest-truthy.nt.bz2` (du 2 décembre 2026, ses trois côtés mesurés à nouveau après le changement du mapping, Jena avec `-Xmx1800m` dans une borne de 2,5 Go, Oxigraph dans 2 Go, Cepheus dans 1,5 Go). La médiane,
et entre crochets l'intervalle de statistiques d'ordre qui la couvre à 95 % (98,4 % à n = 7, 75 % à n = 3 : trois
tours couvrent peu) ; le pic de mémoire résidente des process du côté, et les octets sur le disque après. D'autres
jobs tournaient à côté sur la machine (une charge moyenne de 3 à 26) : les intervalles sont larges, ceux de Cepheus
le plus à LUBM(100).

| données | triples | Cepheus | Cepheus + OWL 2 RL | Oxigraph 0.5.13 | Jena TDB2 6.3.0 |
|---|---|---|---|---|---|
| LUBM(1), n = 21 | 142 009 | **0,780 s** [0,676, 1,007] | 0,840 s [0,740, 0,981] | 0,925 s [0,630, 1,281] | 6,006 s [5,096, 6,700] |
| LUBM(10), n = 7 | 1 281 238 | **5,388 s** [4,855, 13,397] | 6,014 s [4,363, 7,474] | 6,966 s [5,920, 13,241] | 19,249 s [15,611, 20,456] |
| LUBM(100), n = 3 | 12 619 077 | 124,011 s [56,614, 335,230] | 111,827 s [97,917, 250,360] | **98,012 s** [94,255, 111,853] | 337,953 s [334,927, 408,478] |
| Wikidata 3 M, n = 3 (Cepheus), 1 | 3 000 000 | 43,1 s [41,7, 43,4] | | **21,595 s** | 58,977 s |

| données | Cepheus : mémoire, disque | + OWL 2 RL | Oxigraph | Jena TDB2 |
|---|---|---|---|---|
| LUBM(1) | 81 Mo, 7,2 Mo | 135 Mo, 8,1 Mo | 140 Mo, 12,0 Mo | 523 Mo, 203,7 Mo |
| LUBM(10) | 216 Mo, 61,6 Mo | 401 Mo, 68,6 Mo | 1 107 Mo, 105,3 Mo | 2 002 Mo, 390,2 Mo |
| LUBM(100) | 1 357 Mo, 574,6 Mo | 1 537 Mo, 625,6 Mo | 2 987 Mo, 1 035,5 Mo | 4 337 Mo, 2 206,7 Mo |
| Wikidata, 3 M | 989 Mo, 676 Mo | | 1 845 Mo, 267,5 Mo | 2 263 Mo, 664,4 Mo |

![Des barres sur une échelle logarithmique du temps médian de chaque côté pour LUBM(1), LUBM(10), LUBM(100) et la tranche de Wikidata : Cepheus, Cepheus avec OWL 2 RL, Oxigraph et Jena TDB2 ; Cepheus le plus court jusqu'à LUBM(10), Oxigraph à LUBM(100) et sur Wikidata, Jena le plus long partout](images/bench-rdf.svg)

- **Où Cepheus gagne.** Jusqu'à LUBM(10), la médiane la plus courte, raisonnement compris (OWL 2 RL lui coûte 0,06 s à
  LUBM(1) et 0,63 s à LUBM(10)), bien que les intervalles chevauchent ceux d'Oxigraph ; partout, 1,7 à 5,1 fois moins
  de mémoire qu'Oxigraph et 3,2 à 9,3 fois moins que Jena, et 55 à 60 % du disque d'Oxigraph, 4 à 26 % de celui de
  Jena : un fait est gardé trois fois, compressé en frames of reference (une base et des écarts en peu de bits,
  [formats](formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun)), un IRI une fois, dans le dictionnaire des
  textes. Sa mémoire à LUBM(100) est surtout le cache de pages (1 Gio au plus par défaut,
  [opérations](operations.md#la-mémoire)) : le loader lui-même tient deux groupes et deux générations d'IRI.
- **Où Oxigraph gagne.** À LUBM(100), sa médiane : son bulk loader trie et écrit ses fichiers RocksDB une fois, à la
  fin, sans fsync en route, là où Cepheus rend durable chacun de ses 51 groupes (chacun une frame du journal, forcée,
  et un run fusionné dans les niveaux) et peut donc reprendre après un crash à n'importe quel groupe : son meilleur
  tour, 56,6 s, a battu chaque tour d'Oxigraph, et son pire (335 s) est le prix de ce travail disque à côté des autres
  jobs de la machine. Jena perd partout, ralenti par sa JVM et la construction de ses index.
- **Où Oxigraph gagne : beaucoup de prédicats.** Les 3 premiers millions de triples de Wikidata nomment 6 813
  prédicats, avec des labels en des centaines de langues : une propriété par langue d'un prédicat (et ses décimaux dans
  une) en fait 10 634 propriétés, et Cepheus les charge en 43 s, 989 Mo de mémoire, 676 Mo
  sur le disque (Oxigraph 22 s, 1 845 Mo, 268 Mo ; Jena 59 s, 2 263 Mo, 664 Mo). Oxigraph reste devant en temps et en
  disque : les runs de Cepheus sont rangés par propriété (chacune ses sections, et une rank table, la table des rangs,
  sur les choses de sa première à sa dernière), si bien que les labels d'une langue, tenus par quelques choses
  dispersées sur toute la tranche, coûtent dans chaque run une table aussi longue que les choses de la tranche ; son
  journal garde chaque texte une fois de plus, et chacun de ses 13 groupes est durable. Toutes les langues
  d'un prédicat dans une propriété faisaient 6 846 propriétés, chargées en 32 s, 717 Mo, 409 Mo, mais lisaient le label
  d'une chose dans une langue en 5 µs au lieu de 0,5 ([le mapping](#le-mapping)) : une propriété dont la table ne
  coûte que ses choses donnerait les deux, la prochaine étape, avec la mémoire ci-dessous. La tranche entière
  (15 564 651 triples, les 100 premiers Mo du dump compressé : 9 370 prédicats, 668 langues), dans une borne de 2,7 Go
  de mémoire (la machine n'a jamais eu les 4,5 Go libres que demande une borne de 3 Go à côté de ses autres jobs) :
  la borne a arrêté Cepheus après 123 s, 1,49 Go écrits (toutes les langues dans une propriété : après 104 s, 31 groupes, 7,75 millions de triples, la moitié de la tranche). Sa mémoire grandit avec ce qu'il a chargé : son pic 353 Mo à 1 million de triples, 989 Mo à 3
  millions, et à 7 millions il a dépassé la borne de 3 Go après 139 s (toutes les langues dans une propriété, mesuré de
  même : 289, 725 et 1 869 Mo), presque tout dans le tas d'OCaml (897 Mo des 989) : le cache de pages du chargement (1 Gio par défaut, comme
  celui d'un serveur, que `cepheus load` n'a pas d'option pour baisser) se remplit à mesure que les runs s'écrivent,
  son cache d'IRI en tient jusqu'à 2 millions, et les merges ajoutent leur travail par-dessus ; la borne compte aussi
  les pages des fichiers qu'il écrit. Borner un chargement par la mémoire qu'on lui donne est la prochaine étape.
- **Aucun des deux géants ne raisonne.** Oxigraph n'a pas de raisonneur ; celui de Jena (un modèle d'inférence en
  mémoire) ne matérialise pas dans TDB2 au chargement ; RDFox, le système dont Cepheus suit la matérialisation, n'a pas
  de licence gratuite pour être mesuré ici, et GraphDB Free demande une inscription pour être téléchargé : aucun des
  deux n'est mesuré (leurs chiffres publiés : [règles](rules.md#ce-que-cela-coûte-et-face-aux-géants)).

## Les menaces, chacune avec son test

| menace | ce que fait Cepheus | test |
|---|---|---|
| un fichier plus grand que la mémoire | des lecteurs en streaming (un buffer de 1 Mio), des groupes de 250 000 triples, deux à la fois, le cache des IRI en deux générations de 1 M noms ; pas encore borné pour des milliers de propriétés fois des centaines de milliers de choses (la tranche entière de Wikidata ci-dessus) | `test/rdf_unit.ml` ; LUBM(100) en 1,36 Go, surtout le cache de pages |
| une imbrication sans fin | les `[ ]` et `( )` de Turtle, les éléments de RDF/XML, le JSON imbriqués à 256 niveaux au plus | un fichier imbriqué à 10 000 niveaux (Turtle), 1 000 (RDF/XML, JSON) refusé |
| billion laughs (des entités faites d'entités) | une entité interne dont le texte contient une référence ou du balisage est refusée ; les plates (les namespaces des fichiers OWL) sont lues, 1 000 au plus, 16 Mio une fois développées | refusé ; une entité plate lue |
| XXE (une entité externe, une DTD externe) | refusées : rien n'est lu d'un fichier ou d'une URL | les deux refusées |
| un contexte JSON-LD venu du réseau | aucun loader par défaut ; la commande lit un contexte dans un fichier (`--context URL=FICHIER`) ou en HTTPS depuis une liste d'hôtes permis (`--fetch-contexts HÔTE` : curl, 1 Mio, 10 s, pas de redirection) | un contexte distant refusé sans loader |
| des IRI et des literals mal formés | une erreur avec sa ligne et sa colonne ; le groupe où elle est non écrit, ceux d'avant entiers | un IRI avec une espace en 1:17 ; une chaîne non fermée à la ligne 60 001, 60 000 triples écrits avant |
| une inondation d'IRI ou de prédicats | les choses jusqu'à 2^31 (celles du moteur) ; les prédicats fois sortes jusqu'aux 65 520 ids de propriétés : refusé avec un message avant le groupe | 70 000 prédicats refusés, rien d'écrit |
| un document JSON-LD de plusieurs gigaoctets | lu en entier (ses algorithmes demandent l'arbre) : 256 Mio au plus, sinon refusé avant la lecture | la borne dans le code |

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
- Les suites de tests du W3C : github.com/w3c/rdf-tests (rdf/rdf11), github.com/w3c/json-ld-api (tests/toRdf).
- Neumann, Weikum, « RDF-3X: a RISC-style engine for RDF » (PVLDB 2008) et Weiss, Karras, Bernstein, « Hexastore:
  sextuple indexing for Semantic Web data management » (PVLDB 2008) : un triple gardé dans chaque ordre dont une
  jointure a besoin, des ids pour les IRI (Cepheus : trois ordres de chaque fait, une chose par IRI).
- Motik, Nenov, Piro, Horrocks, Olteanu, « Parallel materialisation of Datalog programs in centralised, main-memory
  RDF systems » (AAAI 2014) : la matérialisation de RDFox, le modèle des règles de Cepheus.
- Oxigraph (oxigraph.org, 0.5.13), Apache Jena TDB2 (jena.apache.org, 6.3.0) : les géants mesurés.
- Guo, Pan, Heflin, « LUBM: a benchmark for OWL knowledge base systems » (Journal of Web Semantics, 2005).
- The Gene Ontology Consortium, « The Gene Ontology knowledgebase in 2023 » (Genetics, 2023) ; go.owl sous CC BY 4.0.
  Les dumps de Wikidata (dumps.wikimedia.org) sous CC0.
