# Documentation de Cepheus

Lisez les pages dans cet ordre pour apprendre Cepheus ; allez aux pages de référence quand il vous faut une réponse
exacte.

**Commencer**
- [Démarrage rapide](quickstart.md) : construire Cepheus, lancer un serveur, et faire tourner un premier programme
  Cesia qui écrit et pose une question, en une dizaine de minutes.
- [Les bases](basics.md) : les choses les plus simples une à une, en Cesia sur un fork sans serveur : un kind et ses
  champs, `Insert`, `Get`, `Update`, `Delete`, `Find` avec un `Where`, un lien entre deux kinds, `Write` pour plusieurs
  à la fois, puis la seule ligne qui change pour un serveur.
- [En production](production.md) : un service systemd, une sauvegarde chaque nuit et un exercice de restauration, ce
  qu'il faut surveiller dans le status et le log (les temps des questions et des écritures, les lentes, Prometheus), les mises à jour, et que faire après une panne ou une coupure de
  courant.
- [Une vraie application](app.md) : des factures et des clients en Cesia, pas à pas, de `cesia new` jusqu'à la
  production : des listes par pages, une recherche pendant la frappe, un tableau de bord en direct, des utilisateurs
  dont un comptable avec un token qui ne lit que les factures, une règle et une contrainte, l'export CSV et des tests
  dans Firefox.
- [Changer ses données](changes.md) : renommer un champ, changer son type, l'abandonner, ou modifier un lien,
  pendant que la base sert, depuis Cesia et la ligne de commande ; ce que voit un programme qui a encore
  l'ancien schéma.
- [Tutoriels](tutorials.md) : des problèmes d'entreprise résolus pas à pas : des numéros de
  facture sans trou, une file de jobs où chaque job est pris une seule fois, des données de test qui ne laissent rien,
  des pages qui ne sautent jamais une ligne, les clients sans facture cette année, `In` et `Or`, un stock qui ne
  descend jamais sous zéro, les factures payées en retard et des ranges de floats, les clients avec leur téléphone
  s'ils en ont un, un client qui a des factures gardé, un rapport mensuel dans le fuseau horaire de l'entreprise, la
  médiane des délais de paiement et les produits de chaque facture.

**Apprendre**
1. [Concepts](concepts.md) : les faits et le modèle entity–attribute–value, le schéma, les groupes (les transactions),
   les vues, l'isolation exactement, les questions, les forks, les bases de données.
2. [Le serveur](server.md) : `cepheus serve`, cluster.toml, les tokens et les droits, le wire protocol, les sessions
   (une écriture appliquée une seule fois, G14), les lectures locales dans la mémoire même du programme
   (linearizable, G15), les droits (G16), une replica, un cluster de trois avec Raft.
3. [Cepheus depuis Cesia](cesia.md) : l'API, un package natif de Cesia : `Connect`, les kinds et leurs valeurs,
   `Insert`, `Get`, `Update`, `Write` avec `Expect` et `Incr`, les questions avec `Find`, les règles, les fichiers,
   supprimer et effacer, les changements de schéma, les forks pour les tests, les lectures locales, beaucoup de fibers
   sur une seule connexion, des kinds déclarés sur une base qui tourne, la preuve d'un fait (`Why`), l'historique (les
   vues passées, `Revert`, `Restore`), les documents RDF et les modules, ses erreurs.
4. [Tester](testing.md) : les forks pour les tests d'une application.
5. [Règles](rules.md) : les règles Datalog tenues par le writer — les faits dérivés, la semi-naive evaluation,
   Backward/Forward pour les retraits, les contraintes, le budget, OWL 2 RL, les règles avec des formules (`Bind`,
   `Test`, `Over`).
6. [Le reasoner EL](reasoner.md) : OWL 2 EL, le profil (la partie d'OWL) des ontologies médicales, par le calcul
   consequence-based d'ELK (qui dérive les conséquences des axiomes jusqu'à ce que rien de nouveau ne vienne) sur
   plusieurs domains — la classification (chaque « tout A est un B » entre les classes), la cohérence, la réalisation
   (chaque classe de chaque individu), une justification (un ensemble minimal d'axiomes qui l'implique) pour chaque
   réponse, tenues à jour à chaque groupe comme des faits dérivés ; depuis Cesia, et des règles qui lisent ses faits.
7. [Le vault de fichiers](vault.md) : des fichiers gardés dans la base de données : des chunks (des morceaux)
   découpés selon leur contenu (FastCDC), nommés par un BLAKE2b à clé et stockés une seule fois, compressés (LZ4 pour
   les fichiers tièdes, Zstandard pour les froids), scellés (AEGIS-256) sous la clé de leur propriétaire, lus par
   plages et vérifiés à chaque lecture ; l'effacement d'un propriétaire ; ce qui manque à une copie, grâce aux Merkle
   trees (des arbres de hachages).
8. [RDF et ontologies](rdf.md) : les fichiers que le monde publie (N-Triples, N-Quads, Turtle, TriG, RDF/XML, JSON-LD)
   chargés en streaming et de façon reprenable, une ontologie raisonnée par OWL 2 RL, une base réécrite en RDF ; le
   mapping exact et les suites de tests du W3C ; la syntaxe fonctionnelle et OWL/XML de Protégé, lues et écrites ; les
   modules.
9. [SPARQL](sparql.md) : SPARQL 1.1 Query et Update sur le RDF d'une base, un seul moteur et un seul store (un basic
   graph pattern, ce sont des questions de Cepheus, un update un seul groupe), depuis Cesia, la ligne de commande et
   HTTP ; les suites du W3C fonctionnalité par fonctionnalité, les droits et les limites.
10. [Les formules](formulas.md) : la langue des tableurs dans les questions et les règles, les 387 fonctions
   d'OpenFormula et d'Excel : un total qui suit ses lignes, une erreur gardée à côté de sa ligne, une expression
   régulière qui ne revient jamais en arrière ; le catalogue.

**Référence**
- [Erreurs](errors.md) : chaque message, d'où il vient, ce qu'il veut dire, ce qu'il faut faire.
- [Limites et valeurs par défaut](limits.md) : chaque borne et chaque valeur par défaut, et l'endroit où elle est fixée.
- [Garanties](guarantees.md) : G1 à G25 (G14 à G16 celles du serveur, G17 à G20 celles des règles, G21 celle des
  questions vivantes, G22 à G24 celles du vault, G25 l'effacement des faits), sous quelles pannes, et leurs conditions
  exactes.
- [Exploitation](operations.md) : les fichiers, l'ouverture et la recovery, les dommages et les erreurs du disque, la
  sauvegarde, la vérification, la mémoire, l'espace disque, les outils.
- [Sous le capot](architecture.md) : comment le moteur est construit : le journal et le group commit, la recovery, les
  runs et leurs merges, le cache, un seul writer, comment une question reçoit sa réponse.
- [Références](references.md) : chaque travail cité, avec ce que Cepheus en a pris.
- [Glossaire](glossary.md) : chaque terme, en mots simples, avec sa page.

Chaque programme Cesia montré dans ces pages, sauf celui du démarrage rapide, est exécuté par `test/cesia.sh`, contre un
serveur de test ou sur un fork, et sa sortie est comparée à celle montrée en dessous.
