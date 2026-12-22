# The EL reasoner

OWL 2 RL, the [library of rules](rules.md#owl-2-rl-a-library-of-rules), cannot classify the large ontologies of
medicine and biology: SNOMED CT, the Gene Ontology, GALEN, the anatomies say that *every* heart disease has a site
that is a heart (an existential restriction on the right side of an axiom), and a rule cannot make the heart that
the axiom says exists. **OWL 2 EL** is the profile of OWL made for them (OWL 2 Profiles, section 2 [W3C 2012]):
conjunctions, existential restrictions, `owl:Thing` and `owl:Nothing`, nominals, property hierarchies and chains,
transitive and reflexive properties, domains and ranges, disjointness. Its reasoning problems are polynomial
(Baader, Brandt and Lutz [Baader 2005]). Cepheus has a reasoner for it, beside the rules: ELK's consequence-based
calculus (Kazakov, Krötzsch and Simančík [Kazakov 2014]), run on several domains as ELK runs it on several threads
[Kazakov 2011]. It **classifies** (every subsumption between named classes), checks **consistency**, **realises**
(every class of each individual) and gives a **justification** of each answer (a minimal set of the ontology's
axioms that entails it).

The ontology is data, as for the rules: facts of OWL 2 RL's vocabulary ([the vocabulary](rules.md#the-vocabulary)),
written in groups, versioned in the journal. The reasoner is a rule of the engine's library, `dl/el`, defined as any
rule. What it finds are **derived facts** of properties of its own (`dl/SubClassOf`, `dl/Type`, ...), kept up to date
at every group as the rules' are: a question reads them at the speed of any fact, the engine's proofs give their
justification, and replay never reasons.

A Cesia program turns it on with `cepheus.Define(dl.El(), db)` ([from Cesia](#from-cesia)), and its rules may read
what it finds ([rules above the reasoner](#rules-above-the-reasoner)). This page tells what the engine does with it.

## A first ontology

A small ontology of medicine, in OWL's functional syntax, the form Protégé saves and ELK, HermiT and Konclude read:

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

In Cepheus it is facts of the vocabulary: each class a thing with a label, `[Heart owl/SubClassOf Organ]`, a
restriction a thing of its own (`[r owl/OnProperty partOf] [r owl/SomeValuesFrom Heart]`, then `[Endocardium
owl/SubClassOf r]`), an intersection the values of `owl/IntersectionOf`, the chain a thing with `owl/ChainOf`,
`owl/First` and `owl/Second`. Once the reasoner's rule is defined, the group that defines it classifies the ontology:
Endocarditis is a Disease, a HeartDisease and an Inflammation (`dl/SubClassOf`), its direct parents HeartDisease and
Inflammation (`dl/DirectSubClassOf`); a finding written after, of type Endocarditis, is a Disease, an Endocarditis, a
HeartDisease and an Inflammation (`dl/Type`), most specifically an Endocarditis (`dl/DirectType`).

- **Endocarditis ⊑ HeartDisease** is told nowhere. The reasoner found it: an endocarditis has a finding site in an
  endocardium, which is part of a heart; `findingSite ∘ partOf ⊑ findingSite` makes the heart a finding site; and a
  disease with a finding site in a heart is a heart disease. RL's rules see none of it: no fact says that some
  endocardium exists.
- The engine's proof of it is a **justification**: 16 facts of the ontology, the axioms of the derivation and the
  facts of the restrictions they name (the restrictions on partOf and findingSite, the intersection, the chain). No
  axiom more: it is minimal (each of its axioms removed, the subsumption no longer holds). Its leaves are the asserted
  facts; a fact a rule derived would come with its own proof.
- The finding written after was **realised in its own group**: its four types, and its most specific one.

**The same ontology beside a giant.** ELK 0.6.0, through the OWL API 5.1.20 as Protégé runs it, classifies it the
same: Endocarditis ⊑ Disease, HeartDisease, Inflammation; HeartDisease ⊑ Disease; Inflammation ⊑ Disease; Heart ⊑
Organ; and the finding has the same four types. The 16 facts of the justification are six of these axioms: the two of Endocarditis, the one of
Endocardium, the definition of HeartDisease, the chain, and Inflammation ⊑ Disease; Heart ⊑ Organ and the
transitivity of partOf are not needed. The difference is where the ontology lives: for ELK, an object in a program's
memory, loaded from its file at each start; in Cepheus, facts of a database, classified in the group that changed
them, its classification read as facts by any question and kept in the journal.

**The same ontology from a file.** An ontology file (RDF/XML, the form most ontologies are published in, Turtle,
N-Triples, JSON-LD) becomes these facts through the RDF loader ([RDF](rdf.md): the load, its last step that writes
lists and chains, and the mapping's rules); the reasoner's rule then classifies it the same. The functional syntax
above is read as it is (`cepheus load med.ofn`), and so are OWL/XML (`.owx`) and the three forms of the `.owl` files
Protégé saves. Here the same axioms in
Turtle:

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

A blank node (`[ owl:onProperty ... ]`) is an anonymous expression; a class with an IRI is named; `rdf:type
owl:NamedIndividual`, `owl:Class` or `owl:ObjectProperty` declares and is no type: the reasoner skips the types of the
OWL, RDF and RDFS vocabularies ([the vocabulary](#the-vocabulary)). The Gene Ontology's file, 130 MB of RDF/XML, is
classified this way in What it costs.

## From Cesia

The package `cesia/cepheus/dl` holds the reasoner's vocabulary and its rule: `dl.Vocabulary`, given to `Connect` (or
`Fork`) with `owl.Vocabulary`, declares the properties it writes (`dl.SubClassOf`, `dl.DirectSubClassOf`,
`dl.EquivalentClass`, `dl.Type`, `dl.DirectType`), and `cepheus.Define(dl.El(), db)` turns it on. `dl.Inputs`, a kind
named `owl` of two fields, `dl.Reflexive` and `dl.HasSelf`, is given beside them by a program that writes reflexive
properties or self restrictions (the two inputs below); `owl.Vocabulary` keeps the fields it had, so that a
database set up before needs no declaration. Here a park of computers in Turtle, loaded at the server, then
classified:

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

Nothing told that a laptop is portable: a laptop is a computer with a battery, and a portable is exactly that. The
reasoner's facts are facts: `Find`, `Get` and `Watch` read them, and they change in the group that changes an axiom
or a type. The package also gives `dl.Unsatisfiable(db)` (the classes no thing can be in) and `dl.Consistent(db)`;
`Define(dl.El(), db)` without `dl.Vocabulary` declared is an `Err` of Code `"invalid"`.

## The vocabulary

The reasoner reads the facts of OWL 2 RL's [vocabulary](rules.md#the-vocabulary), asserted or derived by any
rule (so that a mapping of RDF by rules, or OWL 2 RL's schema rules, feed it), and the facts of the object
properties the ontology names (the data). Its setup declares two inputs more, which OWL 2 EL has and OWL 2 RL has
not, and the reasoner's outputs:

| property | on | value | means |
|---|---|---|---|
| `owl/Reflexive` | a property's description | `true` | ReflexiveObjectProperty |
| `owl/HasSelf` | a restriction (with `owl/OnProperty p`) | `true` | ObjectHasSelf(p): the things related to themselves by p |
| `dl/Reasoner` | owl:Thing | `"el"` | the head of the reasoner's rule `dl/el`; never a fact |
| `dl/SubClassOf` | a named class A | a named class B | A ⊑ B is entailed: A ≠ B, A satisfiable, B not owl:Thing (every one: a question "is A a B?" is one lookup) |
| `dl/DirectSubClassOf` | a named class | a named class | the taxonomy: B is a direct parent of A (owl:Thing for the highest classes) |
| `dl/EquivalentClass` | a named class | a named class | A ≡ B, both ways; an unsatisfiable class A: `[A dl/EquivalentClass owl:Nothing]` only |
| `dl/Type` | an individual | a named class | every named class of the individual (owl:Thing excepted) |
| `dl/DirectType` | an individual | a named class | its most specific ones |

- **A named class** is a thing in a class position that is not an anonymous expression. **An anonymous
  expression** is a thing with a defining fact (`owl/IntersectionOf`, `owl/UnionOf`, `owl/OneOf`, `owl/ComplementOf`,
  `owl/OnProperty`) and no fact outside the `owl/` vocabulary: no name, no IRI. It is read as its expression wherever
  it is named (the restriction on findingSite above is ∃findingSite.Heart); a named class with a definition (a name and an
  `owl/IntersectionOf`) is equivalent to it, as OWL's mapping to RDF says.
- **An ontology loaded from RDF** ([RDF](rdf.md)): a blank node is anonymous and a thing with an IRI
  (`rdf/iri`) named, whatever their other facts: the loader's own properties (`rdf/predicate`, `rdf/kind`, ...) and the
  triples of the OWL, RDF and RDFS predicates as loaded (`rdf/http://www.w3.org/2002/07/owl#onProperty`, ...: the `owl/`
  facts say them again) name nothing. A type whose class is of those vocabularies (`owl:Class`,
  `owl:NamedIndividual`, `owl:Axiom`, ...) declares an entity and is skipped; an object property is one that a
  restriction, a chain or an axiom of its description names (a load describes every predicate it meets). An
  expression the `owl/` facts do not define (a data restriction, a cardinality: a blank node with only the load's
  triples) is an atomic class keyed by those triples, so that the same restriction written twice is one class.
  `owl:ReflexiveProperty` and `owl:hasSelf true` become `owl/Reflexive` and `owl/HasSelf` when the reasoner's setup
  declared them before the mapping's rules were defined.
- **The classes classified** are the named classes the ontology's axioms name. A class only the data names (an
  individual's type and nothing else) is a type of its individuals, not classified.
- **An inconsistent ontology** (an individual in two disjoint classes, ⊤ ⊑ ⊥) has a single output fact,
  `[owl:Thing dl/EquivalentClass owl:Nothing]`: everything follows from it, so nothing else is given; `why` gives its
  justification, and the data reads on as before.
- **The outputs are the reasoner's alone**: a write that asserts or retracts a fact of a `dl/` property is refused
  (`Invalid "dl/Type is given by the reasoner dl/el only"`), and a retraction of one names the reasoner and the facts
  of its justification, as a rule's derived fact does.

**What it reasons with.** Everything of OWL 2 EL: `owl/SubClassOf`, `owl/EquivalentClass`, `owl/DisjointWith`;
intersections; existential restrictions (`owl/SomeValuesFrom`), `owl/HasValue` (∃p.{a}), a one-of of one individual;
`owl/HasSelf`; owl:Thing, owl:Nothing; sub-properties and equivalent properties, chains (`owl/ChainOf`, as long as
the vocabulary's chains of two make them), transitive and reflexive properties; domains and ranges; types,
`owl/SameAs` and `owl/DifferentFrom` of individuals, and the facts of the ontology's properties between them. What is
outside EL is not dropped, and not reasoned with completely:

- a **union on the left** splits (`A ⊔ B ⊑ C` is `A ⊑ C` and `B ⊑ C`; inside a conjunction or an existential too);
- a **complement on the right**, `A ⊑ ¬B`, is `A ⊓ B ⊑ ⊥`; a disjoint union's members are below it and pairwise
  disjoint;
- every other expression (a union on the right, ∀, cardinalities, a one-of of several individuals, a complement on
  the left) is an **atomic class of its own**, one an expression (by its structure): reasoned with *structurally*
  (A ⊑ X ⊔ Y and X ⊔ Y ⊑ B give A ⊑ B), as ELK's tests ask. What EL can say of it is told beside: each member of a
  union is below it, each individual of a one-of is in it.
- Data restrictions are atomic classes too (no reasoning over datatypes), and inverse, functional, symmetric,
  asymmetric and irreflexive properties, keys and negative assertions are left to the OWL 2 RL rules, which may run
  beside (below).

So the result is **sound** for any ontology (every fact given is entailed), and **complete** for OWL 2 EL with the
range restriction of the profile (OWL 2 Profiles §2.2.6), up to two limits of ELK's: nominals are reasoned as ELK
reasons them (an individual named in a class expression is a class of one element, without the merging of what two
paths learn of it: rule CR6 of [Baader 2005]), and `owl:topObjectProperty` and `owl:bottomObjectProperty` are
reasoned with in the calculus but the vocabulary cannot name them yet.

## How it works: the calculus

Each class expression of the ontology is interned once, with its **polarity**: positive where it occurs on a right
side (it is decomposed), negative on a left side (it is composed). A conjunction of n members is n − 1 binary ones. A
**context** is a concept whose conclusions are kept together: each named class, each individual, owl:Thing, and each
**filler** an existential on a right side links to. Its conclusions are its **subsumers** (`x ⊑ k`), its **backward
links** (`y ⊑ ∃r.x`: y has an r-successor in x), its **forward links** (kept only for properties that are the second
link of a chain) and its **propagations** (the negative ∃s.k whose k it has, waiting for the backward links they pass
along). The rules, for a conclusion in context x (ELK's, [Kazakov 2014] Fig. 2):

| rule | from | gives |
|---|---|---|
| R0, R⊤ | x is a context | x ⊑ x; x ⊑ ⊤ when ⊤ is used |
| R⊑ | x ⊑ k, k ⊑ j told | x ⊑ j |
| R⊓− | x ⊑ a ⊓ b (positive) | x ⊑ a, x ⊑ b |
| R⊓+ | x ⊑ a, x ⊑ b, a ⊓ b negative | x ⊑ a ⊓ b |
| R∃− | x ⊑ ∃r.y (positive) | a backward link x ←r− y′ in the filler context y′ = y ⊓ ran*(r) |
| R∃+ | y′ ⊑ k, ∃s.k negative, x ←r− y′, r ⊑* s | x ⊑ ∃s.k |
| R⊥ | y′ ⊑ ⊥, x ←r− y′ | x ⊑ ⊥ |
| R∘ | x ←r1− y, y −r2→ z, r1 ∘ r2 ⊑ s (through super-properties) | x ←s− z |
| Self | x ⊑ ∃r.Self; x ←r− x and ∃s.Self negative, r ⊑* s | x ←r− x; x ⊑ ∃s.Self |
| reflexive r | x is a context | x ←r− x |

![Three boxes, the contexts Endocarditis, Endocardium and Heart, each with its subsumers after the saturation: Endocarditis holds Disease, Disease ⊓ ∃findingSite.Heart, Endocarditis, HeartDisease, Inflammation, ∃findingSite.Endocardium and ∃findingSite.Heart; Endocardium holds Endocardium and ∃partOf.Heart; Heart holds Heart and Organ. Below, the backward links: Endocarditis ←findingSite− Endocardium, Endocardium ←partOf− Heart, and Endocarditis ←findingSite− Heart, which the chain findingSite ∘ partOf ⊑ findingSite made; Heart propagates ∃findingSite.Heart back along it, then Disease ⊓ ∃findingSite.Heart and HeartDisease follow.](images/reasoner-contexts.svg)

**Ranges** are the filler's: an ∃r.y on a right side links to the context y ⊓ ran*(r), a concept of its own when r
or a super-property has a range (ELK 0.5's sub-contexts do the same). It is complete under OWL 2 EL's restriction on
ranges and chains (Baader, Brandt and Lutz [Baader 2008]); a reflexive property puts its ranges on ⊤.

**On several domains** ([Kazakov 2011]): every rule reads and writes one context only, and sends what it derives for
another context to that context's queue (an atomic list). A context is worked on by one domain at a time: its
*active* flag, set by a compare-and-swap, puts it on a shared stack of active contexts; a domain takes one, empties
its queue, clears the flag, and takes it back if a conclusion arrived meanwhile. A conclusion a context holds already
is not sent: its sets are read without a lock, which can only miss (a stale read sends it, as without the check).
The saturation ends when the stack is empty and no domain works. A saturation of fewer than 20,000 concepts runs on
one domain (a domain costs milliseconds to start).

**Two savings over the calculus as written**, each kept exact:
- *A transitivity composes with base links only.* For `r ∘ r ⊑ r`, R∘ composes a backward link of any kind with the
  forward links that no transitivity made: every link a transitivity makes is a path of base links, and extending
  paths by one base link reaches every pair. Composing links of any kind makes each pair once per context between its
  ends (cubic on a deep partonomy); this way, once per base link into it. A link carries one bit: made by a
  transitivity only, or not.
- *A chain through a reflexive property is an inclusion.* `s1 ∘ s2 ⊑ s` with s2 reflexive holds `s1 ⊑ s`
  (s1 = s1 ∘ id), and with s1 reflexive `s2 ⊑ s`: told so, a context's own reflexive link composes with nothing (each
  such composition gives a link a super-property gives already).

**The taxonomy** (ELK's §5): a class's direct parents are its strict subsumers no other of its strict subsumers is
below. Found by marking: the strict subsumers in the order of their own subsumers' count, the largest first, each one
not marked yet is direct and marks its own; only the direct ones' sets are walked. Equivalent classes share a node,
whose representative is the smallest. Each class's entries depend only on what the passes before wrote, so the
classes are cut in chunks of 4,096 that the saturation's domains share (one domain below 20,000 classes), with the
same result on any number of them.

## In the database

**The top stratum.** The reasoner runs after the rules, in the same group: it reads the rules' whole model and
gives facts of `dl/` properties that nothing it reads holds. So it never reads what it gave: a retraction cannot leave
two of its facts that only support each other (the counting bug of [rules](rules.md#retraction-backwardforward)), and
no Backward/Forward is needed for them: after a group, its facts are exactly what the ontology and the data of the
view entail, and the group's frame holds the difference. Rules may read its facts: they run above it
([rules above the reasoner](#rules-above-the-reasoner)).

**Which groups.** A group that changes the rules (the reasoner's rule defined or removed) or the ontology's axioms
(any `owl/` fact but types and equalities of individuals) reasons again from the ontology: in the threaded writer of
a database on the disk this is a **change in the background** ([rules](rules.md#changes-of-the-rules-in-the-background)):
built on a fork of the writer's view, caught up with the groups written meanwhile, installed as one group whose frame
holds the difference of the reasoner's facts; the writer never waits for it, every view before it holds the old
classification and every view from it the new one (G19). A group that writes data only (types, equalities, facts of
the ontology's properties) realises the individuals it touched, inside the group.

**The ontology's saturation is kept** between groups: the axioms (and the individuals the axioms name, which belong
to the ontology) saturated without the data, every context of it, kept while the view's ontology is the same: by
identity first (the runs, and the stamps of the `owl/` properties' entries, the same objects), else by its axioms read
again and compared. A new process makes it again at the first group that needs it, never at open.

**The data's realisation group by group** (`El_abox`): a group that touches individuals realises again those it
touched, the individuals that reach them by the ontology's properties (their types may depend on them), and reads
everything these reach. Their contexts are saturated with the same rules over the ontology's contexts, which are read
and never written: a link from an individual into one of them (x ⊑ ∃r.F) is handled where it is made, F's
propagations, its ⊥ and its forward links read at once. A link into an individual gives it its property's ranges,
from wherever it comes; equal individuals (`owl/SameAs`) are one context. The new types of the touched individuals
and of those that reach them, against the facts the view holds, are the group's difference. A group the region
cannot decide alone (a type that is a new expression, the universal property, a fact of an individual the ontology
names) realises every individual again.

**The budget and the caps.** The reasoner's facts count against the group's budget (a change's, when the ontology
changed: [rules](rules.md#the-budget)). Its saturation has caps of its own, `El_view.caps`: 200 million conclusions
and 600 seconds by default, checked every 4,096 conclusions on each domain; past them the group is refused,
`Invalid "the reasoner dl/el stopped: more than N conclusions"`, and the view is the one before.

**Justifications.** `why` of a reasoner's fact gives `By { rule = "dl/el"; from }`, `from` the facts of a minimal set
of the ontology's axioms (a justification, [Schlobach 2003]), each proved in turn (a fact a rule derived has its own
proof). Found as in [Kalyanpur 2007], in two steps: the **reachability-based module** of the conclusion's left side
(Suntisrivaraporn [Suntisrivaraporn 2008], for EL+: from its signature, every axiom whose left side's signature is
reached adds its right side's; every justification lies inside it); then **deletion by halves** inside the module, a
set's entailment checked by a saturation of that set alone: a block that can go goes whole, one that cannot is split.
An axiom kept could not go given the others then present, and stays needed as others go (entailment is monotone): the
result is minimal. A justification of k axioms in a module of m costs about k log₂(m / k) saturations of at most m
axioms. Computed when asked; nothing is stored at write time.

## Rules above the reasoner

A rule may read the reasoner's facts: "an inferred computer has a warranty". The engine runs a group's rules in
**strata** (layers, each computed whole before the next reads it, as for `Not` and aggregates [Apt 1988]): the rules
**below** the reasoner (those that read no `dl/` property), then the reasoner over everything they give, then the
rules **above** it, which read its facts or the facts of other rules above.

![One group in four columns: written, t/model "X1 Carbon"; the rules below (x1-model) give owl/Type Laptop; the reasoner dl/el gives dl/Type Laptop, Computer and Equipment, from the axioms Laptop ⊑ Computer and Computer ⊑ Equipment; the rules above (warranty) give care/Warranty true. A red arrow from the rules above back to the reasoner: the rule back, which would give owl/Type from care/Warranty, is refused at Define as a cycle.](images/strata-reasoner.svg)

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

- **A cycle is refused.** The rule `back` reads what `warranty` gives from the reasoner's facts, and gives a type,
  which the reasoner reads: the reasoner would then read its own consequences through two rules, and a retraction
  could leave facts that only support each other. `Define` refuses it with Code `"invalid"`, naming the cycle; a rule
  above whose property is a variable (it may give any property) is refused the same way.
- **So is an axiom that would make one.** The rule `team` gives each computer its team, a link, from the reasoner's
  facts. An axiom on `care/Team` (a restriction `owl:onProperty` it, the last write) would make the reasoner read what
  a rule above gives: the group is refused, naming the property and the rule. (A restriction on a property of bools,
  as `care/Warranty`, is no axiom the reasoner reads: it is not refused.)
- **In the group.** A group that writes data realises the individuals it touched, then runs the rules above on the
  reasoner's changes, in that group; a change of the axioms is classified in the background
  ([in the database](#in-the-database)), and the rules above follow in the group that installs it. `Why` of a fact
  above gives the rule, then the reasoner's fact with its justification.

## Its code, a plugin

The reasoner's code is not in every program that links Cepheus: it is a library of its own (`dl/`, `Cepheus_dl`),
built as a plugin, `cepheus_dl.cmxs` (an OCaml plugin: a shared library the running program links to itself,
426 KB, linked with only its loader's symbols exported, and stripped), which the core loads at the first group that needs it: the group that defines `dl/el`, a later group
of a database whose reasoner is on, or `why` of one of its facts. A program that never classifies (a server whose
databases have no `dl/el`, the commands, a program of yours that does not use it) maps none of it: its memory and its
times are those of a Cepheus without the reasoner. Opening a
database whose reasoner is on loads nothing, nor does reading the reasoner's facts: they are facts.

- **Where: inside the program.** The `cepheus` command carries the plugin in its own file (its read-only data, which
  no start reads), as it carries [SPARQL's](sparql.md#the-protocol-its-rights-and-its-limits): the one way a plugin of
  Cepheus comes to a program (`Plugin`, `plugins/`). `cepheus` is the one file to install; no file is looked for
  beside it, so none can be missing, put there by another user, or of another build. At its first use the plugin
  becomes a file in memory (on Linux a memfd, sealed against any write before it is loaded, its descriptor kept open
  while the process lives, so that each plugin is its own file to the loader, whatever order they load in; elsewhere
  a file of the temporary folder, mode 0600, removed once loaded).
- **Checked before any of its code runs**: it is of this very build, every interface it was compiled against and
  every implementation it calls the program's own (their CRCs, as OCaml's Dynlink checks them); a plugin of another
  build, or of another OCaml, is refused. Loaded once a process, whatever domains ask at once.
- **A program that does not carry it** (most programs of yours, the tests): the program starts and works as before.
  The group that needs the reasoner is refused, `Invalid "the reasoner dl/el needs its plugin cepheus_dl, which did
  not load: this program does not carry it (...)"`, and the view is the one before; a server answers the write that
  asked for it so. In a database whose reasoner is on, every group that writes is such a group (the reasoner keeps its
  facts exact at each one, its removal included): such a program reads that database, it does not write it. `why` of
  a reasoner's fact raises `Failure` with the same words.
- **Its cost, once a process**: at the first group that needs it, 0.68 ms to make its file, check and load it, and
  508 KB more memory; 416 KB more on the disk for `cepheus`, which no start reads
 .
- **A program that links the library** `cepheus_dl` and installs the reasoner at its start loads no plugin: the
  reasoner's own tests and benches run so. One that links the library `cepheus_plugins` carries the plugins as
  `cepheus` does.

## What it promises, and how it is tested

| threat | what happens | the test |
|---|---|---|
| an ontology that blows up | the caps refuse the group with a clear `Invalid`; the view is the one before | `test/el.ml`: 3,000 classes past 20,000 conclusions, and a time cap of 0 s |
| an inconsistent ontology | one fact, `[owl:Thing dl/EquivalentClass owl:Nothing]`, its justification by `why`; the data reads on | `test/el.ml`: an individual in two disjoint classes, then the type retracted: consistent again |
| the ontology changed while readers read | views never change: every view before the change's group holds the old classification, every view from it the new (G19) | `test/el.ml`: a reader thread during a classification change on disk sees 0 facts or all of them |
| a reasoning run a crash cuts | nothing of a change is in the journal until its group is durable; recovery replays frames and never reasons | `test/el.ml`: kill -9 during the change, 5 rounds: 0 facts or all of them after each recovery |
| a wrong answer | the suites, and the realisation group by group against a saturation of everything | ELK's tests through the database; 2,000 random ontologies and data of 25 groups each |

**ELK's test suites**: 66 classification tests and 5 realisation tests, from the ELK repository (each an ontology in
functional syntax and its expected taxonomy). The reasoner alone passes 71 of 71, on 1, 4 and 8 domains. Through the
database, the one way a file of axioms becomes facts (each test
read by Cepheus's own functional-syntax reader as it is, classified by the rule), 69: the two others use
`owl:topObjectProperty` and `owl:bottomObjectProperty`, which the vocabulary cannot name. (Read through the OWL API's
conversion to RDF/XML, it was 68: the OWL API drops the axiom of DisjointSelf, `DisjointClasses(:A :A)`, whose
operands it holds as a set.) On the same suite, through the OWL API: ELK 0.6.0 67, HermiT 1.4.5 68, Konclude 0.7.0 68,
Openllet 2.6.5 63.

**Random ontologies and data** (`test/el.ml`): 8 classes, 6 restrictions, 3 intersections, 3 properties with
transitivity, reflexivity, ranges and two chains, 10 individuals with types, links, equalities and differences; 25
groups each asserting or retracting random axioms and data, the reasoner defined at the start or at the 8th group.
After each group the view's `dl/` facts must be exactly those a saturation of everything (the ontology and the data
in one index, the individuals' contexts made by `El_sat`, not by `El_abox`) gives. 2,000 seeds pass; this test found
five errors of the realisation group by group before it was right (a filler no class reaches, an expression the data
alone names, ranges from links outside the region, equal individuals, an individual the ontology names reached by an
equality).

## What is not here yet

- **OWL 2 DL (SROIQ(D))**: a hypertableau reasoner as HermiT's (Motik, Shearer, Horrocks [Motik 2009]; Glimm et al.
  [Glimm 2014]), with the EL saturation as its first pass as Konclude does (Steigmiller, Liebig, Glimm
  [Steigmiller 2014]). Its parts and sizes, in OCaml: the normal form (NNF, structural transformation, absorption)
  into DL-clauses, about 2,000 lines; the hypertableau core for ALCHIQ (∀, ∃, ≤ and ≥ with merging, inverse
  properties, anywhere pairwise blocking, dependency-directed backjumping), 4,000; nominals, role chains by automata
  (SROIQ's regular role hierarchies, Horrocks, Kutz, Sattler [Horrocks 2006]) and datatypes with facets, 3,500;
  classification by enhanced traversal with the known and possible subsumers the models give (Glimm et al.
  [Glimm 2012]), the EL subsumptions taken as known, 2,000; caching, incremental changes and caps, 1,000;
  justifications by the same black-box deletion, 500; tests (the OWL 2 conformance suite, ORE's DL corpus against
  HermiT and Konclude with time-outs, random fuzzing against HermiT), 1,500. About 14,500 lines, five jobs of this
  one's size; ALCHIQ first (most ontologies of ORE's DL corpus are SHIQ or less), then SROIQ(D). What the DL reasoner
  would start from is built: a DL ontology's EL part is classified soundly, its other expressions structural.
- The universal and empty properties in the vocabulary; datatypes; CR6's merging for nominals.
- B/F-like maintenance of the ontology's saturation (Kazakov and Klinov's incremental EL without bookkeeping
  [Kazakov 2013]): a change of the axioms saturates the ontology again (in the background), the data group by group.

## References

[W3C 2012], [Baader 2005], [Baader 2008], [Kazakov 2011], [Kazakov 2013], [Kazakov 2014], [Schlobach 2003],
[Kalyanpur 2007], [Suntisrivaraporn 2008], [Motik 2009], [Glimm 2012], [Glimm 2014], [Steigmiller 2014],
[Horrocks 2006], [Parsia 2017]: in [references](references.md#the-el-reasoner), with what Cepheus took from each.
