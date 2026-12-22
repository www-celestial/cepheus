# Le reasoner EL

OWL 2 RL, la [bibliothèque de règles](rules.md#owl-2-rl-une-bibliothèque-de-règles), ne peut pas classifier (ranger chaque
classe sous celles qui la contiennent) les grandes ontologies (les classes et les propriétés d'un champ du savoir, et
leurs axiomes, les énoncés qui les relient) de la médecine et de la biologie : SNOMED CT, la Gene Ontology, GALEN, les
anatomies disent que *toute* maladie du cœur a un site qui est un cœur (une restriction existentielle, ∃r.C, « les
choses liées par r à une chose de C », à droite d'un axiome), et une règle ne peut pas créer le cœur dont l'axiome dit
qu'il existe. **OWL 2 EL** est le profil d'OWL (une partie du langage, taillée pour un usage) fait pour elles (OWL 2
Profiles, section 2 [W3C 2012]) : les conjonctions (A ⊓ B : à la fois A et B), les restrictions existentielles,
`owl:Thing` et `owl:Nothing`, les nominaux (la classe d'un seul individu nommé), les hiérarchies et les chaînes de
propriétés, les propriétés transitives et réflexives, les domaines et les ranges (la classe des choses qui ont une
propriété, la classe de ses valeurs), les classes disjointes. Ses problèmes de raisonnement sont polynomiaux (leur
temps croît comme une puissance fixe de la taille de l'ontologie ; Baader, Brandt et Lutz [Baader 2005]). Cepheus a
pour lui un reasoner (un moteur qui calcule ce qu'implique une ontologie), à côté des règles : le calcul
consequence-based d'ELK (qui dérive les conséquences des axiomes par des règles jusqu'à ce que rien de nouveau ne
vienne ; Kazakov, Krötzsch et Simančík [Kazakov 2014]), exécuté sur plusieurs domains (les fils d'exécution parallèles
d'OCaml 5, chacun sur son cœur de processeur) comme ELK l'exécute sur plusieurs threads [Kazakov 2011]. Il **classifie** (chaque
subsomption entre classes nommées : A ⊑ B, tout A est un B), vérifie la **cohérence** (qu'aucune contradiction ne suit
de l'ontologie), **réalise** (chaque classe de chaque individu) et donne une **justification** de chaque réponse (un
ensemble minimal d'axiomes de l'ontologie qui l'implique, c'est-à-dire dont elle découle).

L'ontologie est des données, comme pour les règles : des faits du vocabulaire d'OWL 2 RL
([le vocabulaire](rules.md#le-vocabulaire)), écrits dans des groupes, versionnés dans le journal. Le reasoner est une
règle de la bibliothèque du moteur, `dl/el`, définie comme n'importe quelle règle. Ce qu'il
trouve, ce sont des **faits dérivés** de propriétés à lui (`dl/SubClassOf`, `dl/Type`, ...), tenus à jour à chaque
groupe comme ceux des règles : une question les lit à la vitesse de n'importe quel fait, les preuves du moteur donnent
leur justification, et le replay (la relecture du journal à l'ouverture) ne raisonne jamais.

Un programme Cesia le met en marche avec `cepheus.Define(dl.El(), db)` ([depuis Cesia](#depuis-cesia)), et ses
règles peuvent lire ce qu'il trouve ([des règles au-dessus du reasoner](#des-règles-au-dessus-du-reasoner)). Cette page
dit ce que le moteur en fait.

## Une première ontologie

Une petite ontologie de médecine, dans la syntaxe fonctionnelle d'OWL (functional syntax), la forme qu'enregistre
Protégé (l'éditeur d'ontologies le plus répandu) et que lisent ELK, HermiT et Konclude :

```text
Prefix(:=<http://example.org/med#>)
Ontology(<http://example.org/med>
SubClassOf(:Heart :Organ)
SubClassOf(:Inflammation :Disease)
SubClassOf(:Endocardium ObjectSomeValuesFrom(:partOf :Heart))
EquivalentClasses(:HeartDisease ObjectIntersectionOf(:Disease ObjectSomeValuesFrom(:findingSite :Heart)))
SubClassOf(:Endocarditis :Inflammation)
SubClassOf(:Endocarditis ObjectSomeValuesFrom(:findingSite :Endocardium))
TransitiveObjectProperty(:partOf)
SubObjectPropertyOf(ObjectPropertyChain(:findingSite :partOf) :findingSite)
ClassAssertion(:Endocarditis :finding)
)
```

Dans Cepheus, ce sont des faits du vocabulaire : chaque classe une chose avec un nom, `[Heart owl/SubClassOf Organ]`,
une restriction une chose à elle (`[r owl/OnProperty partOf] [r owl/SomeValuesFrom Heart]`, puis `[Endocardium
owl/SubClassOf r]`), une intersection les valeurs de `owl/IntersectionOf`, la chaîne une chose avec `owl/ChainOf`,
`owl/First` et `owl/Second`. Une fois la règle du reasoner définie, le groupe qui la définit classifie l'ontologie :
Endocarditis est une Disease, une HeartDisease et une Inflammation (`dl/SubClassOf`), ses parents directs HeartDisease
et Inflammation (`dl/DirectSubClassOf`) ; un finding (la constatation sur un patient) écrit ensuite, de type
Endocarditis, est une Disease, une Endocarditis, une HeartDisease et une Inflammation (`dl/Type`), le plus
spécifiquement une Endocarditis (`dl/DirectType`).

- **Endocarditis ⊑ HeartDisease** (toute endocardite est une maladie du cœur) n'est dit nulle part. Le reasoner l'a
  trouvé : une endocardite a un finding site (dans SNOMED CT, le lieu où se trouve la maladie) dans un endocarde, qui
  fait partie d'un cœur ; `findingSite ∘ partOf ⊑ findingSite` fait du cœur un finding site ; et une maladie qui a un
  finding site dans un cœur est une maladie du cœur. Les règles de RL n'en voient rien : aucun fait ne dit qu'un
  endocarde existe.
- La preuve qu'en donne le moteur est une **justification** : 16 faits de l'ontologie, les axiomes de la dérivation et
  les faits des restrictions qu'ils nomment (les restrictions sur partOf et findingSite, l'intersection, la chaîne). Pas
  un axiome de plus : elle est minimale (si l'on retire l'un de ses axiomes, la subsomption, ce « tout A est un B », ne
  tient plus). Ses feuilles sont les faits affirmés ; un fait qu'une règle a dérivé viendrait avec sa propre preuve.
- Le finding écrit ensuite a été **réalisé dans son propre groupe** : ses quatre types, et son type le plus
  spécifique.

**La même ontologie à côté d'un géant.** ELK 0.6.0, par l'OWL API 5.1.20 (la bibliothèque Java par laquelle Protégé appelle les reasoners), la classifie de la
même façon : Endocarditis ⊑ Disease, HeartDisease, Inflammation ; HeartDisease ⊑ Disease ; Inflammation ⊑ Disease ;
Heart ⊑ Organ ; et le finding a les quatre mêmes types. Les 16 faits de la justification
sont six de ces axiomes : les deux d'Endocarditis, celui d'Endocardium, la définition de HeartDisease, la chaîne, et
Inflammation ⊑ Disease ; Heart ⊑ Organ et la transitivité de partOf ne servent pas. La différence est là où vit
l'ontologie : pour ELK, un objet dans la mémoire d'un programme, chargé depuis son fichier à chaque démarrage ; dans
Cepheus, des faits d'une base, classés dans le groupe qui les a changés, sa classification lue comme des faits par
n'importe quelle question et gardée dans le journal.

**La même ontologie depuis un fichier.** Un fichier d'ontologie (RDF/XML, la forme sous laquelle la plupart des
ontologies sont publiées, Turtle, N-Triples, JSON-LD) devient ces faits par le chargeur de RDF ([RDF](rdf.md) : le
chargement, sa dernière étape qui écrit les listes et les chaînes, et les règles du mapping, la traduction du RDF en
faits) ; la règle du reasoner la classifie ensuite de la même façon. La functional syntax ci-dessus se lit telle
quelle (`cepheus load med.ofn`), tout comme OWL/XML (`.owx`) et les trois formes des fichiers `.owl` qu'enregistre
Protégé. Ici les mêmes axiomes en Turtle :

```turtle
@prefix : <http://example.org/med#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
:Heart rdfs:subClassOf :Organ .
:Inflammation rdfs:subClassOf :Disease .
:Endocardium rdfs:subClassOf [ owl:onProperty :partOf ; owl:someValuesFrom :Heart ] .
:HeartDisease owl:equivalentClass [ owl:intersectionOf ( :Disease [ owl:onProperty :findingSite ; owl:someValuesFrom :Heart ] ) ] .
:Endocarditis rdfs:subClassOf :Inflammation , [ owl:onProperty :findingSite ; owl:someValuesFrom :Endocardium ] .
:partOf a owl:ObjectProperty , owl:TransitiveProperty .
:findingSite a owl:ObjectProperty ; owl:propertyChainAxiom ( :findingSite :partOf ) .
:finding a owl:NamedIndividual , :Endocarditis .
```

Un blank node (`[ owl:onProperty ... ]`, un nœud RDF sans IRI) est une expression anonyme ; une classe qui a une IRI
est nommée ; `rdf:type owl:NamedIndividual`, `owl:Class` ou `owl:ObjectProperty` déclare et n'est pas un type : le
reasoner saute les types des vocabulaires OWL, RDF et RDFS ([le vocabulaire](#le-vocabulaire)). Le fichier de la Gene
Ontology, 130 MB de RDF/XML, est classifié ainsi dans Ce que cela coûte.

## Depuis Cesia

Le package `cesia/cepheus/dl` tient le vocabulaire du reasoner et sa règle : `dl.Vocabulary`, donné à `Connect` (ou à
`Fork`) avec `owl.Vocabulary`, déclare les propriétés qu'il écrit (`dl.SubClassOf`, `dl.DirectSubClassOf`,
`dl.EquivalentClass`, `dl.Type`, `dl.DirectType`), et `cepheus.Define(dl.El(), db)` le met en marche. `dl.Inputs`, un
kind nommé `owl` de deux champs, `dl.Reflexive` et `dl.HasSelf`, est donné à côté par un programme qui écrit des
propriétés réflexives ou des restrictions sur soi (les deux entrées ci-dessous) ; `owl.Vocabulary` garde les champs
qu'il avait, pour qu'une base installée avant n'ait rien à déclarer. Voici un parc d'ordinateurs en Turtle, chargé sur
le serveur, puis classifié :

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use deps/www-celestial/cepheus/cesia/cepheus/owl
use deps/www-celestial/cepheus/cesia/cepheus/dl
use std/dict
use std/io
use std/list
use std/result
use std/sys
use std/text

Care = cepheus.Kind("care", {Warranty: cepheus.Bool(many = true), Team: cepheus.Link(many = true)})
db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [owl.Vocabulary, dl.Vocabulary, Care], token = sys.Env("CEPHEUS_TOKEN")))
park = text.Join("\n", [
  "@prefix : <https://example.org/park#> .",
  "@prefix owl: <http://www.w3.org/2002/07/owl#> .",
  "@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .",
  ":Laptop rdfs:subClassOf :Computer , [ owl:onProperty :hasPart ; owl:someValuesFrom :Battery ] .",
  ":Portable owl:equivalentClass [ owl:intersectionOf ( :Computer [ owl:onProperty :hasPart ; owl:someValuesFrom :Battery ] ) ] .",
  ":Computer rdfs:subClassOf :Equipment .",
  ":x1 a :Laptop ."])
result.Unwrap(cepheus.Load(park, "ttl", db))
result.Unwrap(cepheus.Define(dl.El(), db))
iri(t) = result.Unwrap(cepheus.IriOf(t, db))
x1 = result.Unwrap(cepheus.Thing("https://example.org/park#x1", db))
laptop = result.Unwrap(cepheus.Thing("https://example.org/park#Laptop", db))
io.Print(list.Sort([iri(r.C) for r in result.Unwrap(cepheus.Find(1, (c) -> {Where: [[laptop, dl.DirectSubClassOf, c]], Give: {C: c}}, db))]))
io.Print(list.Sort([iri(r.C) for r in result.Unwrap(cepheus.Find(1, (c) -> {Where: [[x1, dl.Type, c]], Give: {C: c}}, db))]))
```

```text
["https://example.org/park#Portable"]
["https://example.org/park#Computer", "https://example.org/park#Equipment", "https://example.org/park#Laptop", "https://example.org/park#Portable"]
```

Rien n'a dit qu'un portable (Laptop) est transportable (Portable) : un portable est un ordinateur avec une batterie, et
un transportable est exactement cela. Les faits du reasoner sont des faits : `Find`, `Get` et `Watch` les lisent, et ils
changent dans le groupe qui change un axiome ou un type. Le package donne aussi `dl.Unsatisfiable(db)` (les classes
où aucune chose ne peut être) et `dl.Consistent(db)` ; `Define(dl.El(), db)` sans `dl.Vocabulary` déclaré est un
`Err` de Code `"invalid"`.

## Le vocabulaire

Le reasoner lit les faits du [vocabulaire](rules.md#le-vocabulaire) d'OWL 2 RL, affirmés ou dérivés par
n'importe quelle règle (pour qu'une traduction de RDF par des règles, ou les règles de schéma d'OWL 2 RL, l'alimentent ;
RDF : le modèle de données du web sémantique, en triplets), et les faits des propriétés d'objets (celles qui lient deux
choses) que nomme l'ontologie (les données). Son installation déclare deux entrées de plus, qu'OWL 2 EL a et qu'OWL 2 RL n'a
pas, et les sorties du reasoner :

| propriété | sur | valeur | veut dire |
|---|---|---|---|
| `owl/Reflexive` | la description d'une propriété | `true` | ReflexiveObjectProperty |
| `owl/HasSelf` | une restriction (avec `owl/OnProperty p`) | `true` | ObjectHasSelf(p) : les choses liées à elles-mêmes par p |
| `dl/Reasoner` | owl:Thing | `"el"` | la tête de la règle du reasoner `dl/el` ; jamais un fait |
| `dl/SubClassOf` | une classe nommée A | une classe nommée B | A ⊑ B est impliqué : A ≠ B, A satisfiable (elle peut avoir un membre), B n'est pas owl:Thing (toutes sont données : une question « A est-il un B ? » est une seule recherche) |
| `dl/DirectSubClassOf` | une classe nommée | une classe nommée | la taxonomie : B est un parent direct de A (owl:Thing pour les classes les plus hautes) |
| `dl/EquivalentClass` | une classe nommée | une classe nommée | A ≡ B, dans les deux sens ; une classe A insatisfiable : `[A dl/EquivalentClass owl:Nothing]` seulement |
| `dl/Type` | un individu | une classe nommée | chaque classe nommée de l'individu (sauf owl:Thing) |
| `dl/DirectType` | un individu | une classe nommée | les plus spécifiques |

- **Une classe nommée** est une chose en position de classe qui n'est pas une expression anonyme. **Une expression
  anonyme** est une chose avec un fait de définition (`owl/IntersectionOf`, `owl/UnionOf`, `owl/OneOf`,
  `owl/ComplementOf`, `owl/OnProperty`) et aucun fait hors du vocabulaire `owl/` : pas de nom, pas d'IRI (l'identifiant
  du web sémantique, une sorte d'URL). Elle est lue comme son expression partout où elle est nommée (la restriction sur
  findingSite plus haut est ∃findingSite.Heart) ; une classe nommée avec une définition (un nom et un `owl/IntersectionOf`) lui est
  équivalente, comme le dit la traduction d'OWL en RDF.
- **Une ontologie chargée depuis RDF** ([RDF](rdf.md)) : un blank node est anonyme et une chose qui a une IRI
  (`rdf/iri`) est nommée, quels que soient leurs autres faits : les propriétés propres du chargeur (`rdf/predicate`,
  `rdf/kind`, ...) et les triples des prédicats d'OWL, de RDF et de RDFS tels que chargés
  (`rdf/http://www.w3.org/2002/07/owl#onProperty`, ... : les faits `owl/` les redisent) ne nomment rien. Un type dont
  la classe est de ces vocabulaires (`owl:Class`, `owl:NamedIndividual`, `owl:Axiom`, ...) déclare une entité et est
  sauté ; une propriété d'objets est une propriété que nomment une restriction, une chaîne ou un axiome de sa
  description (un chargement décrit chaque prédicat qu'il rencontre). Une expression que les faits `owl/` ne
  définissent pas (une restriction de données, une cardinalité : un blank node qui n'a que les triples du chargement)
  est une classe atomique repérée par ces triples, pour que la même restriction écrite deux fois soit une seule classe. `owl:ReflexiveProperty` et `owl:hasSelf true`
  deviennent `owl/Reflexive` et `owl/HasSelf` quand l'installation du reasoner les a déclarées avant que les règles du mapping soient
  définies.
- **Les classes classifiées** sont les classes nommées que nomment les axiomes de l'ontologie. Une classe que seules
  les données nomment (le type d'un individu et rien d'autre) est un type de ses individus, pas classifiée.
- **Une ontologie incohérente** (un individu dans deux classes disjointes, ⊤ ⊑ ⊥ ; ⊤ : owl:Thing, tout ; ⊥ :
  owl:Nothing, rien) a un seul fait de sortie, `[owl:Thing dl/EquivalentClass owl:Nothing]` : tout en découle, donc rien
  d'autre n'est donné ; `why` donne sa justification, et les données se lisent comme avant.
- **Les sorties sont au reasoner seul** : une écriture qui affirme ou retire un fait d'une propriété `dl/` est refusée
  (`Invalid "dl/Type is given by the reasoner dl/el only"`), et le retrait de l'un d'eux nomme le reasoner et les faits
  de sa justification, comme pour un fait dérivé d'une règle.

**Ce avec quoi il raisonne.** Tout OWL 2 EL : `owl/SubClassOf`, `owl/EquivalentClass`, `owl/DisjointWith` ; les
intersections ; les restrictions existentielles (`owl/SomeValuesFrom`), `owl/HasValue` (∃p.{a}), un one-of (une classe
donnée par la liste de ses membres) d'un seul individu ; `owl/HasSelf` ; owl:Thing, owl:Nothing ; les sous-propriétés et
les propriétés équivalentes, les chaînes (`owl/ChainOf`, aussi longues que les font les chaînes de deux du
vocabulaire), les propriétés transitives et réflexives ; les domaines et les ranges ; les types, `owl/SameAs` et
`owl/DifferentFrom` des individus, et les faits des propriétés de l'ontologie entre eux. Ce qui est hors d'EL n'est pas
écarté, mais pas raisonné complètement :

- une **union à gauche** (A ⊔ B : A ou B) se découpe (`A ⊔ B ⊑ C` est `A ⊑ C` et `B ⊑ C` ; à l'intérieur d'une
  conjonction ou d'une existentielle aussi) ;
- un **complément à droite**, `A ⊑ ¬B` (¬B : tout ce qui n'est pas B), est `A ⊓ B ⊑ ⊥` ; les membres d'une union
  disjointe sont en dessous d'elle et disjoints deux à deux ;
- toute autre expression (une union à droite, ∀ (∀r.C : les choses dont tous les r sont dans C), les cardinalités (au
  plus ou au moins n valeurs), un one-of de plusieurs individus, un complément à gauche) est une **classe atomique à
  part**, une par expression (par sa structure) : raisonnée *structurellement* (A ⊑ X ⊔ Y et X ⊔ Y ⊑ B donnent
  A ⊑ B), comme le demandent les tests d'ELK. Ce qu'EL peut en dire est dit à côté : chaque membre d'une union est en
  dessous d'elle, chaque individu d'un one-of est dedans.
- Les restrictions sur des données sont aussi des classes atomiques (pas de raisonnement sur les types de données), et
  les propriétés inverses, fonctionnelles, symétriques, asymétriques et irréflexives, les clés et les assertions
  négatives sont laissées aux règles d'OWL 2 RL, qui peuvent tourner à côté (plus bas).

Le résultat est donc **correct** (sound : chaque fait donné est impliqué) pour toute ontologie, et **complet**
(complete : chaque fait impliqué est donné) pour OWL 2 EL avec la restriction sur les ranges du profil (OWL 2 Profiles
§2.2.6), à deux limites d'ELK près : les nominaux sont raisonnés comme ELK les raisonne (un individu nommé dans une
expression de classe est une classe d'un seul élément, sans la fusion de ce que deux chemins apprennent de lui : la
règle CR6 de [Baader 2005]), et `owl:topObjectProperty` et `owl:bottomObjectProperty` sont raisonnées dans le calcul
mais le vocabulaire ne peut pas encore les nommer.

## Comment ça marche : le calcul

Chaque expression de classe de l'ontologie est internée une seule fois (rangée dans une table qui lui donne un
numéro), avec sa **polarité** : positive là où elle apparaît à droite d'un axiome (elle y est décomposée), négative à
gauche (elle y est composée). Une conjonction de n membres est n − 1 conjonctions binaires. Un **contexte** est un
concept (une classe ou une expression de classe) dont les conclusions sont gardées ensemble : chaque classe nommée,
chaque individu, owl:Thing, et chaque **filler** (la classe C de ∃r.C) vers lequel lie une existentielle à droite d'un
axiome. Ses conclusions sont ses **subsumants** (`x ⊑ k` : les classes k qui le contiennent), ses **backward links**
(des liens arrière, `y ⊑ ∃r.x` : y a un r-successeur dans x, une chose de x liée à y par r), ses **forward links** (des
liens avant, gardés seulement pour les propriétés qui sont le second lien d'une chaîne) et ses **propagations** (les
∃s.k négatives dont il a le k, qui attendent les backward links le long desquels elles passent). Les règles, pour une
conclusion dans le contexte x (celles d'ELK, [Kazakov 2014] Fig. 2 ; r ⊑* s : r est s ou l'une de ses
sous-propriétés ; ran*(r) : les ranges de r et de ses super-propriétés) :

| règle | à partir de | donne |
|---|---|---|
| R0, R⊤ | x est un contexte | x ⊑ x ; x ⊑ ⊤ quand ⊤ est employé |
| R⊑ | x ⊑ k, k ⊑ j dit par un axiome | x ⊑ j |
| R⊓− | x ⊑ a ⊓ b (positive) | x ⊑ a, x ⊑ b |
| R⊓+ | x ⊑ a, x ⊑ b, a ⊓ b négative | x ⊑ a ⊓ b |
| R∃− | x ⊑ ∃r.y (positive) | un backward link x ←r− y′ dans le contexte du filler y′ = y ⊓ ran*(r) |
| R∃+ | y′ ⊑ k, ∃s.k négative, x ←r− y′, r ⊑* s | x ⊑ ∃s.k |
| R⊥ | y′ ⊑ ⊥, x ←r− y′ | x ⊑ ⊥ |
| R∘ | x ←r1− y, y −r2→ z, r1 ∘ r2 ⊑ s (à travers les super-propriétés) | x ←s− z |
| Self | x ⊑ ∃r.Self ; x ←r− x et ∃s.Self négative, r ⊑* s | x ←r− x ; x ⊑ ∃s.Self |
| r réflexive | x est un contexte | x ←r− x |

![Trois boîtes, les contextes Endocarditis, Endocardium et Heart, chacun avec ses subsumants après la saturation : Endocarditis tient Disease, Disease ⊓ ∃findingSite.Heart, Endocarditis, HeartDisease, Inflammation, ∃findingSite.Endocardium et ∃findingSite.Heart ; Endocardium tient Endocardium et ∃partOf.Heart ; Heart tient Heart et Organ. En dessous, les backward links (liens arrière) : Endocarditis ←findingSite− Endocardium, Endocardium ←partOf− Heart, et Endocarditis ←findingSite− Heart, qu'a fait la chaîne findingSite ∘ partOf ⊑ findingSite ; Heart propage ∃findingSite.Heart en arrière le long de ce lien, puis Disease ⊓ ∃findingSite.Heart et HeartDisease suivent.](images/reasoner-contexts.svg)

**Les ranges** sont ceux du filler : une ∃r.y à droite d'un axiome lie au contexte y ⊓ ran*(r), un concept à part quand
r ou une super-propriété a un range (les sous-contextes d'ELK 0.5 font de même). C'est complet sous la restriction
d'OWL 2 EL sur les ranges et les chaînes (Baader, Brandt et Lutz [Baader 2008]) ; une propriété réflexive met ses
ranges sur ⊤.

**Sur plusieurs domains** ([Kazakov 2011]) : chaque règle lit et écrit un seul contexte, et envoie ce qu'elle dérive
pour un autre contexte dans la file de ce contexte (une liste atomique, que plusieurs domains remplissent sans lock).
Un contexte n'est travaillé que par un domain à la fois : son drapeau *actif*, posé par un compare-and-swap (une
instruction qui change un mot seulement s'il a encore la valeur attendue), le met sur une pile partagée de contextes
actifs ; un domain en prend un, vide sa file, efface le drapeau, et le reprend si une conclusion est arrivée
entre-temps. Une conclusion qu'un contexte tient déjà n'est pas envoyée : ses ensembles sont lus sans lock, et une
telle lecture ne peut se tromper que dans un sens, manquer la conclusion (une lecture périmée l'envoie alors, comme
sans la vérification). La saturation (l'application des règles jusqu'à ce que rien de nouveau ne vienne) finit quand
la pile est vide et qu'aucun domain ne travaille. Une saturation de moins de 20 000 concepts tourne sur un seul domain
(un domain coûte des millisecondes à démarrer).

**Deux économies par rapport au calcul tel qu'il est écrit**, chacune exacte :
- *Une transitivité ne compose qu'avec des liens de base* (ceux qu'aucune transitivité n'a faits). Pour `r ∘ r ⊑ r`,
  R∘ compose un backward link de n'importe quelle sorte avec les forward links qu'aucune transitivité n'a faits :
  chaque lien que fait une transitivité est un chemin de liens de base, et prolonger des chemins d'un lien de base
  atteint chaque paire. Composer des liens de n'importe quelle sorte fait chaque paire une fois par contexte entre ses
  extrémités (cubique sur une partonomie profonde, une hiérarchie de parties : un organe fait partie d'un système, qui
  fait partie du corps) ; de cette façon, une fois par lien de base qui y entre. Un lien porte un bit : fait par une
  transitivité seulement, ou non.
- *Une chaîne à travers une propriété réflexive est une inclusion.* `s1 ∘ s2 ⊑ s` avec s2 réflexive entraîne `s1 ⊑ s`
  (s1 = s1 ∘ id), et avec s1 réflexive `s2 ⊑ s` : une fois cela dit au calcul, le lien réflexif propre d'un contexte ne
  compose avec rien (chacune de ces compositions donne un lien qu'une super-propriété donne déjà).

**La taxonomie** (le §5 d'ELK) : les parents directs d'une classe sont ses subsumants stricts (ceux qui ne lui sont
pas équivalents) sous lesquels n'est aucun autre de ses subsumants stricts. Trouvés par marquage : les subsumants
stricts dans l'ordre du nombre de leurs propres subsumants, le plus grand d'abord ; chacun qui n'est pas encore marqué
est direct et marque les siens ; seuls les ensembles des directs sont parcourus. Des classes équivalentes partagent un
nœud, dont le représentant est la plus petite. Ce qu'une classe reçoit ne dépend que de ce que les passes d'avant ont
écrit : les classes sont donc coupées en tranches de 4 096 que les domains de la saturation se partagent (un seul
domain sous 20 000 classes), avec le même résultat quel que soit leur nombre.

## Dans la base

**Le top stratum.** Le reasoner tourne après les règles, dans le même groupe, comme la couche la plus haute (un
stratum est une couche de règles, calculée après celles d'en dessous) : il lit le modèle entier des règles et donne des
faits de propriétés `dl/` que rien de ce qu'il lit ne tient. Il ne lit donc jamais ce qu'il a donné : un retrait ne
peut pas laisser deux de ses faits qui ne se soutiennent que l'un l'autre (le bug du counting, le comptage des
dérivations, des [règles](rules.md#le-retrait--backwardforward)), et aucun Backward/Forward (l'algorithme des règles
qui garde les faits dérivés justes quand des faits s'en vont) n'est nécessaire pour eux : après un groupe, ses faits
sont exactement ce que l'ontologie et les données de la vue impliquent, et la frame du groupe tient la différence. Dans
cette version, des règles peuvent lire ses faits : elles tournent au-dessus de lui
([des règles au-dessus du reasoner](#des-règles-au-dessus-du-reasoner)).

**Quels groupes.** Un groupe qui change les règles (la règle du reasoner définie ou retirée) ou les axiomes de
l'ontologie (tout fait `owl/` sauf les types et les égalités d'individus) raisonne de nouveau à partir de l'ontologie :
dans le writer à threads d'une base sur le disque, c'est un **changement en arrière-plan**
([règles](rules.md#les-changements-des-règles-en-arrière-plan)) : construit sur un fork de la vue du writer, mis à jour des
groupes écrits entre-temps, installé comme un seul groupe dont la frame tient la différence des faits du reasoner ; le
writer ne l'attend jamais, chaque vue d'avant lui tient l'ancienne classification et chaque vue à partir de lui la
nouvelle (G19). Un groupe qui n'écrit que des données (des types, des égalités, des faits des propriétés de
l'ontologie) réalise les individus qu'il a touchés, à l'intérieur du groupe.

**La saturation de l'ontologie est gardée** d'un groupe à l'autre : les axiomes (et les individus que nomment les
axiomes, qui appartiennent à l'ontologie) saturés sans les données, chacun de ses contextes, gardée tant que
l'ontologie de la vue est la même : par identité d'abord (les runs, et les stamps, les marques de version, des entrées
des propriétés `owl/` : les mêmes objets), sinon par ses axiomes relus et comparés. Un nouveau processus la refait au
premier groupe qui en a besoin, jamais à l'ouverture.

**La réalisation des données groupe par groupe** (`El_abox`) : un groupe qui touche des individus réalise de nouveau
ceux qu'il a touchés, les individus qui les atteignent par les propriétés de l'ontologie (leurs types peuvent dépendre
d'eux), et lit tout ce que ceux-ci atteignent. Leurs contextes sont saturés avec les mêmes règles par-dessus les
contextes de l'ontologie, qui sont lus et jamais écrits : un lien d'un individu vers l'un d'eux (x ⊑ ∃r.F) est traité
là où il est fait, les propagations de F, son ⊥ et ses forward links lus aussitôt. Un lien vers un individu lui donne
les ranges de sa propriété, d'où qu'il vienne ; des individus égaux (`owl/SameAs`) sont un seul contexte. Les nouveaux
types des individus touchés et de ceux qui les atteignent, comparés aux faits que tient la vue, sont la différence du
groupe. Un groupe que la région (ces individus pris ensemble) ne peut pas décider seule (un type qui est une nouvelle
expression, la propriété universelle, un fait d'un individu que nomme l'ontologie) réalise de nouveau chaque individu.

**Le budget et les plafonds.** Les faits du reasoner comptent contre le budget du groupe (celui d'un changement, quand
l'ontologie a changé : [règles](rules.md#le-budget)). Sa saturation a ses propres plafonds, `El_view.caps` :
200 millions de conclusions et 600 secondes par défaut, vérifiés toutes les 4 096 conclusions sur chaque domain ;
au-delà, le groupe est refusé, `Invalid "the reasoner dl/el stopped: more than N conclusions"`, et la vue est celle
d'avant.

**Les justifications.** `why` d'un fait du reasoner donne `By { rule = "dl/el"; from }`, `from` étant les faits d'un
ensemble minimal d'axiomes de l'ontologie (une justification, [Schlobach 2003]), chacun prouvé à son tour (un fait
qu'une règle a dérivé a sa propre preuve). Trouvée comme dans [Kalyanpur 2007], en deux étapes : le
**reachability-based module** (le module par atteignabilité) du côté gauche de la conclusion (Suntisrivaraporn
[Suntisrivaraporn 2008], pour EL+, EL avec des inclusions et des chaînes de propriétés : à partir de sa signature, les
noms de classes et de propriétés qu'il emploie, chaque axiome dont la signature du côté gauche est atteinte ajoute
celle de son côté droit ; chaque justification est à l'intérieur) ; puis la **suppression par moitiés** à l'intérieur
du module, l'implication par un ensemble vérifiée par une saturation de cet ensemble seul : un bloc qui peut partir
part en entier, un bloc qui ne le peut pas est coupé en deux. Un axiome gardé ne pouvait pas partir étant donné les
autres alors présents, et reste nécessaire quand d'autres partent (l'implication est monotone : moins d'axiomes
n'impliquent jamais plus) : le résultat est minimal. Une justification de k axiomes dans un module de m coûte environ
k log₂(m / k) saturations d'au plus m axiomes. Calculée quand on la demande ; rien n'est rangé au moment de l'écriture.

## Des règles au-dessus du reasoner

Une règle peut lire les faits du reasoner : « un ordinateur déduit a une garantie ». Le moteur fait tourner les règles
d'un groupe en **strata** (des couches, chacune calculée en entier avant que la suivante ne la lise, comme pour `Not` et
les agrégats [Apt 1988]) : les règles **en dessous** du reasoner (celles qui ne lisent aucune propriété `dl/`), puis le
reasoner sur tout ce qu'elles donnent, puis les règles **au-dessus**, qui lisent ses faits ou ceux d'autres règles
au-dessus.

![Un groupe en quatre colonnes : écrit, t/model « X1 Carbon » ; les règles en dessous (x1-model) donnent owl/Type Laptop ; le reasoner dl/el donne dl/Type Laptop, Computer et Equipment, depuis les axiomes Laptop ⊑ Computer et Computer ⊑ Equipment ; les règles au-dessus (warranty) donnent care/Warranty true. Une flèche rouge des règles au-dessus vers le reasoner : la règle back, qui donnerait owl/Type depuis care/Warranty, est refusée au Define comme un cycle.](images/strata-reasoner.svg)

```cesia norun
computer = result.Unwrap(cepheus.Thing("https://example.org/park#Computer", db))
warranty = cepheus.Rule("warranty", 1, (x) -> {Where: [[x, dl.Type, computer]], Then: [x, Care.Warranty, true]})
result.Unwrap(cepheus.Define([warranty], db))
io.Print(cepheus.Get(Care, x1, db))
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
show(result.Unwrap(cepheus.Why([x1, Care.Warranty, true], db)), "")
back = cepheus.Rule("back", 1, (x) -> {Where: [[x, Care.Warranty, true]], Then: [x, owl.Type, computer]})
io.Print(cepheus.Define([warranty, back], db))
support = result.Unwrap(cepheus.Thing("https://example.org/park#it-team", db))
team = cepheus.Rule("team", 1, (x) -> {Where: [[x, dl.Type, computer]], Then: [x, Care.Team, support]})
result.Unwrap(cepheus.Define([warranty, team], db))
r = cepheus.New(1)
io.Print(cepheus.Write([cepheus.Add(r, owl.OnProperty, Care.Team), cepheus.Add(r, owl.SomeValuesFrom, computer),
  cepheus.Add(laptop, owl.SubClassOf, r)], db))
```

```text
Ok({Warranty: [true], Team: []})
[65605, "care/Warranty", true] by warranty
  [65605, "dl/Type", 65607] by dl/el
    [65605, "owl/Type", 65606] given
    [65606, "owl/SubClassOf", 65607] given
Err({Kind: "cepheus", Code: "invalid", Message: "cycle: back reads dl/Type and gives owl/Type, which the reasoner reads"})
Err({Kind: "cepheus", Code: "invalid", Message: "the axioms now name care/Team, which rule team gives from the reasoner's facts"})
```

- **Un cycle est refusé.** La règle `back` lit ce que `warranty` donne depuis les faits du reasoner, et donne un type,
  que le reasoner lit : le reasoner lirait alors ses propres conséquences à travers deux règles, et un retrait pourrait
  laisser des faits qui ne se soutiennent que l'un l'autre. `Define` la refuse avec le Code `"invalid"`, en nommant le
  cycle ; une règle au-dessus dont la propriété est une variable (elle peut donner n'importe quelle propriété) est
  refusée de la même façon.
- **Tout comme un axiome qui en ferait un.** La règle `team` donne à chaque ordinateur son équipe, un lien, depuis les
  faits du reasoner. Un axiome sur `care/Team` (une restriction `owl:onProperty` sur elle, la dernière écriture) ferait
  lire au reasoner ce que donne une règle au-dessus : le groupe est refusé, en nommant la propriété et la règle. (Une
  restriction sur une propriété de bools, comme `care/Warranty`, n'est pas un axiome que le reasoner lit : elle n'est
  pas refusée.)
- **Dans le groupe.** Un groupe qui écrit des données réalise (range dans leurs classes) les individus qu'il a touchés,
  puis fait tourner les règles au-dessus sur les changements du reasoner, dans ce groupe ; un changement des axiomes est
  classifié en arrière-plan ([dans la base](#dans-la-base)), et les règles au-dessus suivent dans le groupe qui
  l'installe. `Why` d'un fait au-dessus donne la règle, puis le fait du reasoner avec sa justification.

## Son code, un plugin

Le code du reasoner n'est pas dans chaque programme qui lie Cepheus : c'est une bibliothèque à part (`dl/`,
`Cepheus_dl`), construite en plugin, `cepheus_dl.cmxs` (un plugin OCaml : une bibliothèque partagée que le programme en
cours lie à lui-même, 426 Ko, lié en n'exportant que les symboles de son chargeur, et strippé), que le cœur charge au premier groupe qui en a besoin : le groupe qui définit
`dl/el`, un groupe suivant d'une base dont le reasoner est actif, ou `why` d'un de ses faits. Un programme qui ne
classifie jamais (un serveur dont les bases n'ont pas `dl/el`, les commandes, un programme à vous qui ne s'en sert pas)
n'en met rien en mémoire : sa mémoire et ses temps sont ceux d'un Cepheus sans reasoner
. Ouvrir une base dont le reasoner est actif ne charge
rien, lire les faits du reasoner non plus : ce sont des faits.

- **Où : dans le programme.** La commande `cepheus` porte le plugin dans son propre fichier (ses données en lecture
  seule, qu'aucun démarrage ne lit), comme elle porte [celui de SPARQL](sparql.md#le-protocole-ses-droits-et-ses-limites) :
  la seule façon dont un plugin de Cepheus vient à un programme (`Plugin`, `plugins/`). `cepheus` est le seul fichier
  à installer ; aucun fichier n'est cherché à côté, si bien qu'aucun ne peut manquer, avoir été mis là par un autre
  utilisateur, ou être d'un autre build. À sa première utilisation, le plugin devient un fichier en mémoire (sous Linux
  un memfd, scellé contre toute écriture avant d'être chargé, son descripteur gardé ouvert tant que le processus vit,
  pour que chaque plugin soit un fichier à lui pour le chargeur, quel que soit l'ordre où ils se chargent ; ailleurs un
  fichier du dossier temporaire, mode 0600, supprimé une fois chargé).
- **Vérifié avant qu'une ligne de son code ne tourne** : il est de ce build-là exactement, chaque interface avec
  laquelle il a été compilé et chaque implémentation qu'il appelle sont celles du programme (leurs CRC, des
  empreintes, comme le Dynlink d'OCaml les vérifie) ; un plugin d'un autre build, ou d'un autre OCaml, est refusé.
  Chargé une fois par processus, quels que soient les domains qui le demandent en même temps.
- **Un programme qui ne le porte pas** (la plupart des programmes à vous, les tests) : le programme démarre et marche
  comme avant. Le groupe qui a besoin du reasoner est refusé, `Invalid "the reasoner dl/el needs its plugin
  cepheus_dl, which did not load: this program does not carry it (...)"`, et la vue reste celle d'avant ; un serveur
  répond ainsi à l'écriture qui l'a demandé. Dans une base dont le reasoner est actif, chaque groupe qui écrit est un
  tel groupe (le reasoner garde ses faits exacts à chacun, son retrait compris) : un tel programme lit cette base, il
  ne l'écrit pas. `why` d'un fait du reasoner lève `Failure` avec les mêmes mots.
- **Son coût, une fois par processus** : au premier groupe qui en a besoin, 0,68 ms pour faire son fichier, le
  vérifier et le charger, et 508 Ko de mémoire en plus ; 416 Ko de plus sur le disque pour `cepheus`,
  qu'aucun démarrage ne lit.
- **Un programme qui lie la bibliothèque** `cepheus_dl` et installe le reasoner à son démarrage ne charge aucun
  plugin : les tests et les benchmarks du reasoner tournent ainsi. Un programme qui lie la bibliothèque `cepheus_plugins` porte les
  plugins comme `cepheus`.

## Ce qu'il promet, et comment c'est testé

| menace | ce qui se passe | le test |
|---|---|---|
| une ontologie qui explose | les plafonds refusent le groupe avec un `Invalid` clair ; la vue est celle d'avant | `test/el.ml` : 3 000 classes au-delà de 20 000 conclusions, et un plafond de temps de 0 s |
| une ontologie incohérente | un seul fait, `[owl:Thing dl/EquivalentClass owl:Nothing]`, sa justification par `why` ; les données se lisent comme avant | `test/el.ml` : un individu dans deux classes disjointes, puis le type retiré : de nouveau cohérente |
| l'ontologie changée pendant que des lecteurs lisent | les vues ne changent jamais : chaque vue d'avant le groupe du changement tient l'ancienne classification, chaque vue à partir de lui la nouvelle (G19) | `test/el.ml` : un thread lecteur pendant un changement de classification sur le disque voit 0 fait ou tous |
| une exécution du raisonnement qu'un crash coupe | rien d'un changement n'est dans le journal tant que son groupe n'est pas durable ; la recovery rejoue des frames et ne raisonne jamais | `test/el.ml` : kill -9 pendant le changement, 5 tours : 0 fait ou tous après chaque recovery |
| une réponse fausse | les suites, et la réalisation groupe par groupe contre une saturation de tout | les tests d'ELK à travers la base ; 2 000 ontologies et données aléatoires de 25 groupes chacune |

**Les suites de tests d'ELK** : 66 tests de classification et 5 tests de réalisation, du dépôt d'ELK (chacun une
ontologie en functional syntax, l'écriture d'OWL en forme d'appels de fonctions, et sa taxonomie attendue). Le reasoner
seul en passe 71 sur 71, sur 1, 4 et 8 domains. À travers la base, par la seule voie qui fait d'un fichier
d'axiomes des faits (chaque test lu tel quel par le lecteur de functional syntax de Cepheus, classifié par la règle),
69 : les deux autres emploient `owl:topObjectProperty` et `owl:bottomObjectProperty`, que le vocabulaire ne peut pas
nommer. (Lu à travers la conversion en RDF/XML de l'OWL API, c'était 68 : l'OWL API perd l'axiome de DisjointSelf,
`DisjointClasses(:A :A)`, dont elle tient les opérandes comme un ensemble.) Sur la même suite, à travers l'OWL API : ELK 0.6.0 67,
HermiT 1.4.5 68, Konclude 0.7.0 68, Openllet 2.6.5 63.

**Des ontologies et des données aléatoires** (`test/el.ml`) : 8 classes, 6 restrictions, 3 intersections, 3 propriétés
avec transitivité, réflexivité, ranges et deux chaînes, 10 individus avec des types, des liens, des égalités et des
différences ; 25 groupes qui affirment ou retirent chacun des axiomes et des données au hasard, le reasoner défini au
départ ou au 8e groupe. Après chaque groupe, les faits `dl/` de la vue doivent être exactement ceux que donne une
saturation de tout (l'ontologie et les données dans un seul index, les contextes des individus faits par `El_sat`, pas
par `El_abox`). 2 000 seeds (les valeurs de départ du générateur aléatoire) passent ; ce test a trouvé cinq erreurs de
la réalisation groupe par groupe avant qu'elle soit juste (un filler qu'aucune classe n'atteint, une expression que
seules les données nomment, des ranges venus de liens hors de la région, des individus égaux, un individu que nomme
l'ontologie atteint par une égalité).

## Ce qui n'est pas encore là

- **OWL 2 DL (SROIQ(D))** (OWL 2 en entier ; SROIQ(D) est sa logique de description) : un reasoner hypertableau (une
  méthode qui construit des modèles pour tester une subsomption) comme celui de HermiT (Motik, Shearer, Horrocks
  [Motik 2009] ; Glimm et al. [Glimm 2014]), avec la saturation EL comme première passe, comme le fait Konclude
  (Steigmiller, Liebig, Glimm [Steigmiller 2014]). Ses parties et leurs tailles, en OCaml : la forme normale (NNF,
  negation normal form : les négations poussées jusqu'aux noms de classes ; transformation structurelle, absorption) en
  DL-clauses, environ 2 000 lignes ; le cœur hypertableau pour ALCHIQ (∀, ∃, ≤ et ≥ avec fusion, propriétés inverses,
  anywhere pairwise blocking : arrêter de développer un nœud quand une paire de nœuds se répète n'importe où dans le
  modèle ; dependency-directed backjumping : revenir directement au choix responsable d'un conflit), 4 000 ; les
  nominaux, les chaînes de rôles (un rôle : le nom des propriétés en logique de description) par automates (les
  hiérarchies de rôles régulières de SROIQ, Horrocks, Kutz, Sattler [Horrocks 2006]) et les types de données avec
  facettes, 3 500 ; la classification par enhanced traversal (un parcours de la hiérarchie qui teste peu de paires) avec
  les subsumants connus et possibles que donnent les modèles (Glimm et al. [Glimm 2012]), les subsomptions EL prises
  comme connues, 2 000 ; le caching, les changements incrémentaux et les plafonds, 1 000 ; les justifications par la
  même suppression en boîte noire, 500 ; les tests (la suite de conformité d'OWL 2, le corpus DL d'ORE (la compétition
  des reasoners OWL) contre HermiT et Konclude avec des time-outs, du fuzzing aléatoire contre HermiT), 1 500. Environ
  14 500 lignes, cinq chantiers de la taille de celui-ci ; ALCHIQ d'abord (la plupart des ontologies du corpus DL d'ORE
  sont SHIQ ou moins), puis SROIQ(D). Ce dont le reasoner DL partirait est construit : la partie EL
  d'une ontologie DL est classifiée correctement, ses autres expressions structurellement.
- Les propriétés universelle et vide dans le vocabulaire ; les types de données ; la fusion de CR6 pour les nominaux.
- Une maintenance de la saturation de l'ontologie à la manière de B/F (le raisonnement EL incrémental sans bookkeeping,
  sans registre des dérivations, de Kazakov et Klinov [Kazakov 2013]) : un changement des axiomes sature de nouveau
  l'ontologie (en arrière-plan), les données groupe par groupe.

## Références

[W3C 2012], [Baader 2005], [Baader 2008], [Kazakov 2011], [Kazakov 2013], [Kazakov 2014], [Schlobach 2003],
[Kalyanpur 2007], [Suntisrivaraporn 2008], [Motik 2009], [Glimm 2012], [Glimm 2014], [Steigmiller 2014],
[Horrocks 2006], [Parsia 2017] : dans les [références](references.md#le-reasoner-el), avec ce que Cepheus a pris de
chacune.
