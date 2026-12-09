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

L'ontologie est des données, comme pour les règles : des faits du vocabulaire de `Cepheus.Owl`, écrits dans des
groupes, versionnés dans le journal. Le reasoner est une règle, `dl/el`, définie comme n'importe quelle règle. Ce qu'il
trouve, ce sont des **faits dérivés** de propriétés à lui (`dl/SubClassOf`, `dl/Type`, ...), tenus à jour à chaque
groupe comme ceux des règles : une question les lit à la vitesse de n'importe quel fait, `why` donne leur
justification, et le replay (la relecture du journal à l'ouverture) ne raisonne jamais.

## Une première ontologie

```ocaml
open Cepheus

let () =
  let db = fork empty in
  let d = Result.get_ok (Dl.setup db) in
  let o = d.owl in
  let[@warning "-8"] (Ok [ label; site; part_of ]) =
    declare db [ prop "med/label" Ttext; prop ~many:true "med/findingSite" Tlink; prop ~many:true "med/partOf" Tlink ]
  in
  let names = [ "Heart"; "Organ"; "Endocardium"; "Disease"; "Inflammation"; "HeartDisease"; "Endocarditis" ] in
  let r = Result.get_ok (write db (List.mapi (fun i n -> Add (-(i + 1), label, Text n)) names)) in
  let c n = thing r (-(1 + Option.get (List.find_index (( = ) n) names))) in
  (* Heart ⊑ Organ; Inflammation ⊑ Disease; Endocardium ⊑ ∃partOf.Heart;
     HeartDisease ≡ Disease ⊓ ∃findingSite.Heart; Endocarditis ⊑ Inflammation ⊓ ∃findingSite.Endocardium;
     partOf is transitive, and findingSite ∘ partOf ⊑ findingSite *)
  let _ =
    Result.get_ok
      (write db
         [ Add (c "Heart", o.sub_class_of, Link (c "Organ")); Add (c "Inflammation", o.sub_class_of, Link (c "Disease"));
           Add (-1, o.on_property, Link part_of); Add (-1, o.some_values_from, Link (c "Heart"));
           Add (c "Endocardium", o.sub_class_of, Link (-1));
           Add (-2, o.on_property, Link site); Add (-2, o.some_values_from, Link (c "Heart"));
           Add (-3, o.intersection_of, Link (c "Disease")); Add (-3, o.intersection_of, Link (-2));
           Add (c "HeartDisease", o.equivalent_class, Link (-3));
           Add (-4, o.on_property, Link site); Add (-4, o.some_values_from, Link (c "Endocardium"));
           Add (c "Endocarditis", o.sub_class_of, Link (c "Inflammation")); Add (c "Endocarditis", o.sub_class_of, Link (-4));
           Add (-5, o.property, Link part_of); Add (-5, o.transitive, Bool true);
           Add (-6, o.chain_of, Link site); Add (-6, o.first, Link site); Add (-6, o.second, Link part_of) ])
  in
  (* the reasoner on: the ontology is classified in this group *)
  ignore (Result.get_ok (define db [ Dl.el d ]));
  let v = view db in
  let name x = match values v x label with [ Text s ] -> s | _ -> if x = o.thing then "owl:Thing" else string_of_int x in
  let show p x = String.concat ", " (List.sort compare (List.map (function Link y -> name y | x -> Value.to_string x) (values v x p))) in
  Printf.printf "Endocarditis is a: %s\n" (show d.sub_class_of (c "Endocarditis"));
  Printf.printf "its direct parents: %s\n" (show d.direct_sub_class_of (c "Endocarditis"));
  (* why is Endocarditis a HeartDisease: a minimal set of the ontology's facts *)
  (match why v (c "Endocarditis") d.sub_class_of (Link (c "HeartDisease")) with
   | Some (By { rule; from; _ }) -> Printf.printf "by %s, from %d facts of the ontology\n" rule (List.length from)
   | _ -> ());
  (* a patient's finding: realised at once, as any write's derived facts *)
  let r = Result.get_ok (write db [ Add (-1, o.type_, Link (c "Endocarditis")) ]) in
  let v = view db in
  let names p x = String.concat ", " (List.sort compare (List.map (function Link y -> name y | x -> Value.to_string x) (values v x p))) in
  Printf.printf "the finding is a: %s; most specifically: %s\n" (names d.type_ (thing r (-1))) (names d.direct_type (thing r (-1)))
```

```output
Endocarditis is a: Disease, HeartDisease, Inflammation
its direct parents: HeartDisease, Inflammation
by dl/el, from 16 facts of the ontology
the finding is a: Disease, Endocarditis, HeartDisease, Inflammation; most specifically: Endocarditis
```

- **Endocarditis ⊑ HeartDisease** (toute endocardite est une maladie du cœur) n'est dit nulle part. Le reasoner l'a
  trouvé : une endocardite a un finding site (dans SNOMED CT, le lieu où se trouve la maladie) dans un endocarde, qui
  fait partie d'un cœur ; `findingSite ∘ partOf ⊑ findingSite` fait du cœur un finding site ; et une maladie qui a un
  finding site dans un cœur est une maladie du cœur. Les règles de RL n'en voient rien : aucun fait ne dit qu'un
  endocarde existe.
- `why` a donné la **justification** : 16 faits de l'ontologie, les axiomes de la dérivation et les faits des
  restrictions qu'ils nomment (les choses qui sont les restrictions -1, -2, -4, l'intersection -3, la chaîne -6). Pas un
  axiome de plus : elle est minimale (si l'on retire l'un de ses axiomes, la subsomption, ce « tout A est un B », ne
  tient plus). Ses feuilles sont les faits affirmés ; un fait qu'une règle a dérivé viendrait avec sa propre preuve.
- Le finding (la constatation sur un patient) écrit ensuite a été **réalisé dans son propre groupe** : ses quatre
  types, et son type le plus spécifique.

**La même ontologie à côté d'un géant.** Dans la syntaxe fonctionnelle d'OWL (functional syntax), la forme
qu'enregistre Protégé (l'éditeur d'ontologies le plus répandu) et que lisent ELK, HermiT et Konclude, l'ontologie
ci-dessus est ces axiomes :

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

ELK 0.6.0, par l'OWL API 5.1.20 (la bibliothèque Java par laquelle Protégé appelle les reasoners), la classifie de la
même façon : Endocarditis ⊑ Disease, HeartDisease, Inflammation ; HeartDisease ⊑ Disease ; Inflammation ⊑ Disease ;
Heart ⊑ Organ ; et le finding a les quatre mêmes types (le harness des [benchmarks](benchmarks.md#le-reasoner-el-2026-12-02),
les scripts qui font tourner les géants, a comparé les deux sorties ligne à ligne). Les 16 faits de la justification
sont six de ces axiomes : les deux d'Endocarditis, celui d'Endocardium, la définition de HeartDisease, la chaîne, et
Inflammation ⊑ Disease ; Heart ⊑ Organ et la transitivité de partOf ne servent pas. La différence est là où vit
l'ontologie : pour ELK, un objet dans la mémoire d'un programme, chargé depuis son fichier à chaque démarrage ; dans
Cepheus, des faits d'une base, classés dans le groupe qui les a changés, sa classification lue comme des faits par
n'importe quelle question et gardée dans le journal.

**La même ontologie depuis un fichier.** Un fichier d'ontologie (RDF/XML, la forme sous laquelle la plupart des
ontologies sont publiées, Turtle, N-Triples, JSON-LD) devient ces faits par [Cepheus_rdf](rdf.md) : le chargement, sa
dernière étape (`map_owl` : listes, chaînes) et les règles du mapping (la traduction du RDF en faits), puis la règle du
reasoner. Ici l'ontologie ci-dessus en Turtle :

```ocaml
open Cepheus
module R = Cepheus_rdf

let onto = {|@prefix : <http://example.org/med#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
:Heart rdfs:subClassOf :Organ .
:Inflammation rdfs:subClassOf :Disease .
:Endocardium rdfs:subClassOf [ owl:onProperty :partOf ; owl:someValuesFrom :Heart ] .
:HeartDisease owl:equivalentClass [ owl:intersectionOf ( :Disease [ owl:onProperty :findingSite ; owl:someValuesFrom :Heart ] ) ] .
:Endocarditis rdfs:subClassOf :Inflammation , [ owl:onProperty :findingSite ; owl:someValuesFrom :Endocardium ] .
:partOf a owl:ObjectProperty , owl:TransitiveProperty .
:findingSite a owl:ObjectProperty ; owl:propertyChainAxiom ( :findingSite :partOf ) .
:finding a owl:NamedIndividual , :Endocarditis .|}

let () =
  let db = fork empty in
  let vo = Result.get_ok (R.setup db) in
  let d = Result.get_ok (Dl.setup db) in
  ignore (Result.get_ok (R.load_string db vo (R.options R.Turtle) onto));
  ignore (Result.get_ok (R.map_owl db vo));
  (* the mapping's rules (lists, chains, the predicates' properties), then the reasoner *)
  ignore (Result.get_ok (define db (R.rules (view db) vo @ [ Dl.el d ])));
  let v = view db in
  let med = "http://example.org/med#" in
  let thing n = Option.get (R.thing v vo (med ^ n)) in
  let name t = match R.iri v vo t with R.Iri s -> String.sub s (String.length med) (String.length s - String.length med) | _ -> "_" in
  let show p x = String.concat ", " (List.sort compare (List.filter_map (function Link c -> Some (name c) | _ -> None) (values v x p))) in
  Printf.printf "Endocarditis is a: %s\n" (show d.sub_class_of (thing "Endocarditis"));
  Printf.printf "the finding is a: %s\n" (show d.type_ (thing "finding"))
```

```output
Endocarditis is a: Disease, HeartDisease, Inflammation
the finding is a: Disease, Endocarditis, HeartDisease, Inflammation
```

Un blank node (`[ owl:onProperty ... ]`, un nœud RDF sans IRI) est une expression anonyme ; une classe qui a une IRI
est nommée ; `rdf:type owl:NamedIndividual`, `owl:Class` ou `owl:ObjectProperty` déclare et n'est pas un type : le
reasoner saute les types des vocabulaires OWL, RDF et RDFS ([le vocabulaire](#le-vocabulaire)). Le fichier de la Gene
Ontology, 130 MB de RDF/XML, est classifié ainsi dans [Ce que cela coûte](#ce-que-cela-coûte-et-face-aux-géants).

## Le vocabulaire

Le reasoner lit les faits du vocabulaire de [`Cepheus.Owl`](rules.md#le-vocabulaire), affirmés ou dérivés par
n'importe quelle règle (pour qu'une traduction de RDF par des règles, ou les règles de schéma d'OWL 2 RL, l'alimentent ;
RDF : le modèle de données du web sémantique, en triplets), et les faits des propriétés d'objets (celles qui lient deux
choses) que nomme l'ontologie (les données). `Dl.setup` déclare deux entrées de plus, qu'OWL 2 EL a et qu'OWL 2 RL n'a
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
  du web sémantique, une sorte d'URL). Elle est lue comme son expression partout où elle est nommée (la restriction -2
  plus haut est ∃findingSite.Heart) ; une classe nommée avec une définition (un nom et un `owl/IntersectionOf`) lui est
  équivalente, comme le dit la traduction d'OWL en RDF.
- **Une ontologie chargée depuis RDF** ([Cepheus_rdf](rdf.md)) : un blank node est anonyme et une chose qui a une IRI
  (`rdf/iri`) est nommée, quels que soient leurs autres faits : les propriétés propres du chargeur (`rdf/predicate`,
  `rdf/kind`, ...) et les triples des prédicats d'OWL, de RDF et de RDFS tels que chargés
  (`rdf/http://www.w3.org/2002/07/owl#onProperty`, ... : les faits `owl/` les redisent) ne nomment rien. Un type dont
  la classe est de ces vocabulaires (`owl:Class`, `owl:NamedIndividual`, `owl:Axiom`, ...) déclare une entité et est
  sauté ; une propriété d'objets est une propriété que nomment une restriction, une chaîne ou un axiome de sa
  description (un chargement décrit chaque prédicat qu'il rencontre). Une expression que les faits `owl/` ne
  définissent pas (une restriction de données, une cardinalité : un blank node qui n'a que les triples du chargement)
  est une classe atomique repérée par ces triples, pour que la même restriction écrite deux fois soit une seule classe. `owl:ReflexiveProperty` et `owl:hasSelf true`
  deviennent `owl/Reflexive` et `owl/HasSelf` quand `Dl.setup` les a déclarées avant que les règles du mapping soient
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
cette version, aucune règle ne lit une propriété `dl/`.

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

## Son code, un plugin

Le code du reasoner n'est pas dans chaque programme qui lie Cepheus : c'est une bibliothèque à part (`dl/`,
`Cepheus_dl`), construite en plugin, `cepheus_dl.cmxs` (un plugin OCaml : une bibliothèque partagée que le programme en
cours lie à lui-même, 426 Ko, lié en n'exportant que les symboles de son chargeur, et strippé), que le cœur charge au premier groupe qui en a besoin : le groupe qui définit
`dl/el`, un groupe suivant d'une base dont le reasoner est actif, ou `why` d'un de ses faits. Un programme qui ne
classifie jamais (un serveur dont les bases n'ont pas `dl/el`, les commandes, un programme à vous qui ne s'en sert pas)
n'en met rien en mémoire : sa mémoire et ses temps sont ceux d'un Cepheus sans reasoner
([benchmarks](benchmarks.md#les-chemins-qui-existaient-avant)). Ouvrir une base dont le reasoner est actif ne charge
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
  qu'aucun démarrage ne lit ([benchmarks](benchmarks.md#les-chemins-qui-existaient-avant)).
- **Un programme à vous** qui lie la bibliothèque `cepheus_dl` (dune : `(libraries cepheus cepheus_dl)`) et appelle
  `Cepheus_dl.El_view.install ()` a le reasoner dès son démarrage et ne charge aucun plugin : les tests et les
  benchmarks du reasoner le font tourner ainsi. Un programme qui lie la bibliothèque `cepheus_plugins` porte les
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
d'ontologie des faits (chaque test converti en RDF/XML par l'OWL API dans le harness, chargé par Cepheus_rdf, classifié
par la règle), 68 : deux emploient `owl:topObjectProperty` et `owl:bottomObjectProperty`, que le vocabulaire ne peut pas
nommer, et la conversion de l'OWL API perd l'axiome de DisjointSelf (`DisjointClasses(:A :A)` : elle tient les
opérandes comme un ensemble, l'axiome n'a donc qu'une classe et ne dit rien). Sur la même suite, à travers l'OWL API (la bibliothèque Java qui lit les ontologies et appelle les
reasoners ; [mesuré par le harness](benchmarks.md#le-reasoner-el-2026-12-02), le programme de mesure) : ELK 0.6.0 67,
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

## Ce que cela coûte, et face aux géants

Mesuré le 2026-12-02 face à ELK 0.6.0 (le même calcul, en Java), Konclude 0.7.0 (tout OWL 2 DL, c'est-à-dire OWL 2 en
entier, en C++), HermiT 1.4.5 et Openllet 2.6.5, sur neuf ontologies de la médecine et de la biologie de 20 000 à
240 000 classes, chaque processus épinglé sur les 4 mêmes CPU logiques (il ne tourne que sur eux), 5 tours alternés
(l'ordre des reasoners changé à chaque tour) ; la méthode, tous les chiffres, la mémoire et les statistiques dans les
[benchmarks](benchmarks.md#le-reasoner-el-2026-12-02).

![Des barres sur une échelle logarithmique, pour neuf ontologies, du temps de classifier sur 4 threads : Cepheus, ELK 0.6.0 et Konclude 0.7.0. Cepheus est la barre la plus courte sur chacune : de 230 ms sur la Gene Ontology de 2006 à 6,9 s sur l'anatomie de SNOMED ; ELK prend de 2,5 à 24 s ; Konclude de 0,5 à 21 s là où il finit, et il a planté sur GALEN 7 et sur l'anatomie de SNOMED, et manqué de mémoire sur Uberon.](images/bench-el.svg)

- **Le calcul seul** (la classification, la lecture du fichier mise à part) : sur 4 threads, Cepheus est le plus rapide
  sur les neuf, de 2,3 à 11 fois plus rapide qu'ELK et de 1,6 à 3,7 fois plus rapide que Konclude là où Konclude
  finit ; sur un seul thread, de 1,6 à 11 fois plus rapide qu'ELK, et dans le bruit de Konclude (un écart plus petit
  que la variation d'un tour à l'autre) sur quatre des six qu'il finit, plus rapide sur le NCI Thesaurus, plus lent sur
  ChEBI lite (10,4 s contre 9,2 s). Il tient de 2 à 9 fois moins de mémoire qu'ELK et de 2 à 6 fois moins que Konclude
  (1 GB pour les 238 259 classes de ChEBI lite). Konclude a planté sur GALEN 7 et sur le modèle d'anatomie de SNOMED,
  et a manqué de mémoire sur Uberon.
- **Les mêmes réponses** : chaque classification d'ELK est la nôtre, octet pour octet, sur les neuf ontologies à chaque
  tour, et sur les 248 ontologies du corpus EL d'ORE 2015 (ORE : la compétition des reasoners OWL) ; celle de Konclude
  aussi, sauf sur GO 2026, où il trouve 14 subsomptions de plus par des propriétés inverses, hors d'EL.
- **Dans la base** : le fichier de la Gene Ontology (130 MB de RDF/XML) se charge par [Cepheus_rdf](rdf.md) en 22 s et
  est classifié dans son groupe en 4,4 s (les règles d'OWL 2 RL y prennent 630 s), les mêmes 355 356 subsomptions ;
  puis l'écriture d'un individu typé par l'une de ses classes est réalisée dans son propre groupe en **227 µs** en
  médiane.
- **Des ontologies OWL 2 DL** (un échantillon de 40 tiré du corpus DL d'ORE 2015) : correct sur toutes, la même
  classification que HermiT et Konclude sur 33, 99,2 % de leurs subsomptions trouvées sur les autres ; 1,8 s pour les
  40, là où Konclude prend 16 s et HermiT 592 s.

**Où les géants gagnent** : Konclude sur un seul thread sur ChEBI lite ; Konclude et HermiT raisonnent avec tout OWL 2
DL, et trouvent donc ce qu'EL ne peut pas voir (les 14 subsomptions de GO 2026, l'incohérence d'une ontologie de
l'échantillon DL) ; ELK raisonne de façon incrémentale quand des axiomes changent (il met à jour ses conclusions sans
tout recalculer ; [Kazakov 2013]), là où Cepheus sature de nouveau l'ontologie, en arrière-plan, quand ses axiomes
changent.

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
- **Des règles qui lisent les faits du reasoner** (une règle sur `dl/Type`) : un stratum au-dessus, refusé pour
  l'instant.
- Les propriétés universelle et vide dans le vocabulaire ; les types de données ; la fusion de CR6 pour les nominaux.
- Une maintenance de la saturation de l'ontologie à la manière de B/F (le raisonnement EL incrémental sans bookkeeping,
  sans registre des dérivations, de Kazakov et Klinov [Kazakov 2013]) : un changement des axiomes sature de nouveau
  l'ontologie (en arrière-plan), les données groupe par groupe.

## Références

[W3C 2012], [Baader 2005], [Baader 2008], [Kazakov 2011], [Kazakov 2013], [Kazakov 2014], [Schlobach 2003],
[Kalyanpur 2007], [Suntisrivaraporn 2008], [Motik 2009], [Glimm 2012], [Glimm 2014], [Steigmiller 2014],
[Horrocks 2006], [Parsia 2017] : dans les [références](references.md#le-reasoner-el), avec ce que Cepheus a pris de
chacune.
