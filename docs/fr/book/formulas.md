# Les formules

Une **formule** calcule une valeur à partir d'autres valeurs, comme le fait une cellule de tableur : `=HT*1.2`,
`=SUM(B2:B9)`, `=IF(qty=0, "", amount/qty)`. Cepheus parle la langue des tableurs, **OpenFormula** (le standard OASIS
des formules de LibreOffice, ODF 1.3 Part 4 [OASIS 2021]) avec les fonctions plus récentes d'Excel (`LET`, `LAMBDA`,
`XLOOKUP`, `FILTER`, celles de `REGEX`), et une formule s'exécute à quatre endroits :

| Où | Ce qu'elle fait | S'écrit avec |
|---|---|---|
| Le `Where` d'une règle | une variable prend la valeur d'une formule sur chaque ligne (`Bind`), ou une ligne est gardée quand une formule est vraie (`Test`) | `formula.Bind`, `formula.Test` |
| Le `Then` d'une règle | la valeur d'une chose est une formule de toutes les valeurs de ses lignes : une médiane, un cumul | `formula.Over` |
| Le `Where` d'une question (`Find`, `Watch`) | les mêmes `Bind` et `Test`, pour une colonne calculée quand on la demande | `formula.Bind`, `formula.Test` |
| Le programme lui-même | la valeur d'une formule ici, pour l'aperçu d'une colonne | `formula.Evaluate` |

Une règle tient ce qu'elle calcule à jour à chaque écriture, comme toute règle ([règles](rules.md)) : une formule dans
une règle est une **colonne calculée** de la base, toujours exacte, lue par une question aussi vite qu'un fait. L'erreur
d'une formule ne refuse jamais une écriture : elle va dans une propriété de la règle, et la ligne ne donne rien. Les
fonctions tournent dans un **plugin** (un module chargé à la demande) à côté du moteur (`cepheus_formula`), chargé par
la première formule : un programme sans formules n'en charge rien.

## Une première formule : le total d'une commande

Une commande a des lignes ; une ligne a une quantité et un montant. La base va calculer le prix unitaire de chaque
ligne, le total de la commande hors taxes (HT) et toutes taxes comprises (TTC), et dire pourquoi une valeur est ce
qu'elle est. D'abord les kinds, et une commande de trois lignes :

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use deps/www-celestial/cepheus/cesia/cepheus/formula
use std/dict
use std/io
use std/result
use std/sys

Order = cepheus.Kind("order", {Ref: cepheus.Text(unique = true), Ht: cepheus.Money(2), Ttc: cepheus.Money(2)})
Line = cepheus.Kind("line", {Order: cepheus.Link(to = "order"), Qty: cepheus.Int(), Amount: cepheus.Money(2),
  Unit: cepheus.Money(2), Errs: cepheus.Text(many = true)})

db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Order, Line], token = sys.Env("CEPHEUS_TOKEN")))
order = result.Unwrap(cepheus.Insert(Order, {Ref: "A-17"}, db))
for l in [{Qty: 2, Amount: 60}, {Qty: 1, Amount: 12.5}, {Qty: 0, Amount: 4}]
  result.Unwrap(cepheus.Insert(Line, {Order: order, Qty: l.Qty, Amount: l.Amount}, db))
end
io.Print(cepheus.Get(Order, order, db))
```

```text
Ok({Ref: "A-17", Ht: missing, Ttc: missing})
```

**Une colonne calculée, `Bind`.** Le prix unitaire d'une ligne est son montant divisé par sa quantité : le
`=amount/qty` d'Excel, ici l'appel `formula.Call("/", [a, q])` (un opérateur s'appelle par son signe).
`formula.Bind(u, expr)` dans le `Where` de la règle donne cette valeur à la variable `u` sur chaque ligne, et la règle
l'écrit dans `Unit`. La troisième ligne a une quantité de 0 : sa division est l'erreur `#DIV/0!`, donc cette ligne ne
donne pas de `Unit`, et le code va dans la propriété `Errors` de la règle, `Errs` :

```cesia norun
C = formula.Call
unit = cepheus.Rule("line-unit", 4, (l, a, q, u) -> {Where: [[l, Line.Amount, a], [l, Line.Qty, q],
  formula.Bind(u, C("/", [a, q]))], Then: [l, Line.Unit, u], Errors: Line.Errs})
result.Unwrap(cepheus.Define([unit], db))
io.Print(cepheus.Find(4, (l, q, u, e) -> {Where: [[l, Line.Order, order], [l, Line.Qty, q], cepheus.Optional([l, Line.Unit, u]),
  cepheus.Optional([l, Line.Errs, e])], Give: {Qty: q, Unit: u, Error: e}, Sort: [q]}, db))
```

```text
Ok([{Qty: 0, Unit: missing, Error: "#DIV/0!"}, {Qty: 1, Unit: 12.5, Error: missing}, {Qty: 2, Unit: 30.0, Error: missing}])
```

**Un cumul, `Over`.** Le HT de la commande est la somme des montants de ses lignes. `formula.Over(a, f)` dans le
`Then` d'une règle donne à la chose une valeur, `f` appliquée au tableau de tous ses `a` : ici `LAMBDA(as, SUM(as))`.
Toute fonction d'un tableau y va (`MEDIAN`, `MAX`, `TEXTJOIN`, un `LAMBDA` à vous), là où le `Sum(x)` des règles n'est
qu'une somme. Le TTC est alors un `Bind` sur le HT, une règle qui lit ce qu'une autre donne :

```cesia norun
ht = cepheus.Rule("order-ht", 3, (o, l, a) -> {Where: [[l, Line.Order, o], [l, Line.Amount, a]],
  Then: [o, Order.Ht, formula.Over(a, formula.Lambda(["as"], C("SUM", [formula.Name("as")])))]})
ttc = cepheus.Rule("order-ttc", 3, (o, h, t) -> {Where: [[o, Order.Ht, h], formula.Bind(t, C("*", [h, 1.2]))],
  Then: [o, Order.Ttc, t]})
result.Unwrap(cepheus.Define([unit, ht, ttc], db))
io.Print(cepheus.Get(Order, order, db))
```

```text
Ok({Ref: "A-17", Ht: 76.5, Ttc: 91.8})
```

**Toujours à jour.** Une nouvelle ligne, et le HT et le TTC suivent dans le même groupe, avant que l'écriture ne soit
confirmée : un lecteur ne voit jamais la ligne sans son total.

```cesia norun
result.Unwrap(cepheus.Insert(Line, {Order: order, Qty: 4, Amount: 20}, db))
io.Print(cepheus.Get(Order, order, db))
```

```text
Ok({Ref: "A-17", Ht: 96.5, Ttc: 115.8})
```

**Why.** `cepheus.Why(fact, db)` donne la preuve d'un fait : la règle qui l'a donné et les faits qu'elle a lus, jusqu'aux
faits qu'un programme a écrits ([Why](cesia.md#why--la-preuve-dun-fait)). Le TTC vient du HT, le HT du montant de
chaque ligne :

```cesia norun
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
show(result.Unwrap(cepheus.Why([order, Order.Ttc, result.Unwrap(cepheus.Get(Order, order, db)).Ttc], db)), "")
```

```text
[65536, "order/Ttc", 115.8] by order-ttc
  [65536, "order/Ht", 96.5] by order-ht
    [65537, "line/Order", 65536] given
    [65537, "line/Amount", 60.0] given
    [65538, "line/Order", 65536] given
    [65538, "line/Amount", 12.5] given
    [65539, "line/Order", 65536] given
    [65539, "line/Amount", 4.0] given
    [65540, "line/Order", 65536] given
    [65540, "line/Amount", 20.0] given
```

![La preuve du TTC d'une commande, telle que Why la donne : le fait order/Ttc par la règle order-ttc, depuis order/Ht par la règle order-ht, depuis les faits line/Order et line/Amount des quatre lignes, chacun donné par un programme.](images/why-proof.svg)

## Écrire une formule

Une formule est un arbre d'appels, écrit avec quatre fonctions du package `cesia/cepheus/formula`. Chacune a à côté le
texte qu'un tableur montrerait :

| Le texte d'Excel | En Cesia | |
|---|---|---|
| `=ROUND(x, 2)` | `formula.Call("ROUND", [x, 2])` | une fonction, son nom en capitales comme OpenFormula et Excel l'écrivent |
| `=a/q`, `=-x`, `=x%` | `formula.Call("/", [a, q])`, `formula.Call("NEG", [x])`, `formula.Call("%", [x])` | un opérateur : `+ - * / ^ & = <> < <= > >=` |
| `=TODAY()` | `formula.Call("TODAY")` | une fonction sans argument |
| `=LET(t, x*2, t+1)` | `formula.Call("LET", [formula.Name("t"), formula.Call("*", [x, 2]), formula.Call("+", [formula.Name("t"), 1])])` | un nom que donne `LET` ou `LAMBDA` |
| `=LAMBDA(v, v*10)` | `formula.Lambda(["v"], formula.Call("*", [formula.Name("v"), 10]))` | une fonction à vous, pour `MAP`, `REDUCE`, `Over` |
| `={3;1;4}`, `={1,2;3,4}` | `formula.Call("ARRAY", [3, 1, 4])`, `formula.Call("ARRAY", [formula.Call("ARRAYROW", [1, 2]), formula.Call("ARRAYROW", [3, 4])])` | un tableau écrit dans la formule : une colonne, des lignes |

Un argument est une valeur du programme (un nombre, un texte, un bool), une variable de la règle ou de la question (la
valeur d'un fait), ou un autre appel. Les valeurs sont celles d'OpenFormula : des nombres, des textes, des valeurs
logiques, des erreurs et des tableaux ([OASIS 2021], section 4), chaque nombre gardant le type avec lequel il est venu :

- **Int** et **Float** comme ceux de Cesia ; un Int qui déborde devient un Float.
- **Money** est exact : money plus money est exact à la plus grande échelle (le nombre de décimales), money fois un
  Int exact, money fois un Float arrondi au plus loin de zéro à l'échelle du money (comme le `ROUND` d'Excel). Il
  revient en Float, comme `Find` le donne, et une règle l'écrit dans une propriété `Money` à l'échelle de cette
  propriété.
- **Date** est un instant (la valeur d'une propriété `Date`) ; une date plus un nombre de jours est une date, une date
  moins une date un nombre de jours. `TODAY()` est le jour de la base dans son fuseau, fixé par
  `cepheus.Locale(db, zone, language)`. L'année d'une date va de 0 à 9999 (`DATE(9999, 13, 1)` est `#NUM!`, comme
  chez Excel). Un nombre donné là où une date est attendue compte des jours depuis le 1970-01-01, là où les numéros de
  série d'Excel comptent depuis 1900 : `DAY(45000)` n'est pas celui d'Excel ; donnez une date (`DATE(2023, 3, 15)`),
  pas son numéro de série.
- **Un texte** se compare dans l'ordre de l'**Unicode Collation Algorithm** (l'ordre d'un dictionnaire, écrit par
  Unicode pour toutes les écritures [UTS #10]) sur la collation racine de CLDR [Unicode CLDR], la même pour l'anglais
  et le français (CLDR ne la change pour aucun des deux) : les lettres d'abord, puis leurs accents, donc
  `"écran" < "zoo"` et `"cote" < "coté" < "côte" < "côté"` ; sans casse, `"a" = "A"` ; un accent compte, `"é" <> "e"` ;
  une lettre et son accent écrits à part (`e` puis U+0301) sont la lettre écrite d'un bloc. Les espaces et la
  ponctuation comptent, avant les lettres. `<`, `=`, `SORT`, `MATCH` et `XLOOKUP` par ordre, `UNIQUE`, et les critères
  de `COUNTIF` et des autres le suivent. Excel range les lettres et les accents de même, mais laisse de côté les traits
  d'union et les apostrophes (« co-op » à côté de « coop »).
- **Un blanc** est une valeur absente : la valeur manquante d'un `Optional`, un argument vide.
- **Une erreur** est une valeur : `#DIV/0!`, `#VALUE!` (une valeur du mauvais type, un motif que ce moteur refuse),
  `#N/A` (pas de valeur : une recherche qui ne trouve rien, `TODAY()` sans locale), `#NUM!` (un nombre hors d'atteinte :
  `SQRT(-1)`, un taux qui ne converge pas), `#REF!`, `#NAME?`, `#NULL!`, et `#CALC!` pour une formule qui passe ses
  limites (plus bas). Une fonction qui reçoit une erreur la transmet, sauf celles faites pour en tester une
  (`IFERROR`, `IFNA`, `ISERROR`...). `AND` et `OR` s'arrêtent au premier argument qui les décide, comme `IF` :
  `AND(FALSE, 1/0)` vaut FALSE, là où Excel donne `#DIV/0!`.

Les noms sont ceux d'OpenFormula, qui sont ceux d'Excel avant 2010 : `STDEV` est le `STDEV.S` d'Excel, `STDEVP` son
`STDEV.P`, `NORMDIST` son `NORM.DIST`. Un nom qui n'est pas une fonction du langage est un `Err` de Code `"invalid"`, au
`Define`, au `Find` ou à l'`Evaluate`, tout comme un mauvais nombre d'arguments : une faute de frappe se voit quand la
règle est définie, pas quand une ligne l'atteint.

Là où OpenFormula et Excel diffèrent, une formule suit OpenFormula : `CEILING` et `FLOOR` à deux arguments arrondissent
vers $+\infty$ et vers $-\infty$, donc `CEILING(-2.5, -2)` vaut -2 et `FLOOR(-2.5, -2)` vaut -4, là où Excel donne -4
et -2. Avec un troisième argument non nul, `CEILING` arrondit en s'éloignant de zéro et `FLOOR` vers zéro :
`CEILING(-2.5, -2, 1)` vaut le -4 d'Excel.

## Où une formule s'exécute

**`Bind` et `Test` dans le `Where` d'une règle.** `formula.Bind(v, expr)` donne à la variable `v` la valeur de la
formule sur chaque ligne ; les variables que lit `expr` sont liées avant elle par des patterns (ou par un `Bind`
précédent), et `v` n'est dans aucun pattern. Un tableau donne une ligne pour chacune de ses valeurs (`SEQUENCE(3)` :
trois lignes) ; un tableau qui contient une erreur est cette erreur, une ligne (sa première erreur), et ses blancs ne
donnent pas de ligne. `formula.Test(expr)` garde les lignes où la formule est vraie (un bool, ou un nombre autre que 0) ; une
erreur ou un blanc écarte la ligne. La propriété `Errors` d'une règle, un texte à plusieurs valeurs, reçoit le code de
l'erreur de chaque ligne ; une règle sans elle écarte ces lignes sans rien dire.

**`Optional` dans le `Where` d'une règle.** `cepheus.Optional([thing, property, v])` lie `v` quand le fait est là et
le laisse blanc quand il ne l'est pas, comme le `LEFT JOIN` de SQL : `IF(ISBLANK(discount), price, price*(1-discount))`
voit alors les deux cas. Une règle tient au plus quatre `Optional` (elle s'exécute comme une variante pour chaque
sous-ensemble présent : 16 au plus).

**`Over` dans le `Then` d'une règle.** `[x, P, formula.Over(v, lambda)]` donne à chaque `x` une valeur de `P` : le
lambda appliqué au tableau de toutes les valeurs de `v` dans les lignes de `x` (un tableau vide quand il n'y en a
pas). Aucune écriture ne donne `P`, ni aucune autre règle, comme pour `Sum`.

**`Bind` et `Test` dans une question.** Dans un `Find` ou un `Watch`, `Bind` calcule une colonne quand la question est
posée :

```text
cepheus.Find(3, (i, t, x) -> {Where: [[i, Invoice.Total, t], formula.Bind(x, formula.Call("*", [t, 1.2])),
  formula.Test(formula.Call(">", [x, 100]))], Give: {I: i, X: x}, Sort: [cepheus.Desc(x)]}, db)
```

Là, une erreur laisse la variable blanche et la ligne reste ; `formula.Bind(v, expr, error = e)` donne son code à la
variable `e`.

**Ce qu'une règle refuse.** Une fonction dont la valeur bouge sans écriture (`NOW`, `RAND`, `RANDBETWEEN`,
`RANDARRAY` : le catalogue les marque d'une étoile) est refusée par `Rule` et `Watch`, dont les réponses doivent rester
vraies jusqu'à la prochaine écriture. `TODAY` n'en fait pas partie : l'**horloge** de la base est une chose dont le jour
change à chaque minuit local de son fuseau (un serveur l'écrit ; un fork à chaque `Locale`), et une règle qui lit
`TODAY()` est mise à jour à ce moment. Une règle qui lit `TODAY()` avant un `Locale` ne donne aucun fait (`#N/A` dans
ses `Errors`). Un ensemble de règles où une valeur dépend d'elle-même à travers un `Bind` (un cycle à travers une
fonction) est refusé par `Define`, qui nomme son chemin : un tel cycle pourrait calculer sans fin.

**`Evaluate`, un aperçu.** `formula.Evaluate(expr, vars = {}, db = missing)` donne la valeur d'une formule ici, dans le
programme : `vars` nomme les valeurs que lit un `Name`, `db` la base dont `TODAY()` et `TEXT` lisent le jour et la
locale, et dont les pas la bornent. Une erreur revient en `Ok({Error: code})`, un tableau en liste (ligne par ligne), une date en Float de secondes
depuis 1970.

## Un exemple par catégorie

Chaque ligne ci-dessous est une formule et sa valeur, par `Evaluate` ; le commentaire montre la formule telle qu'un
tableur l'écrit.

```cesia norun
F(expr) = io.Print(formula.Evaluate(expr))
F(C("ROUND", [C("*", [C("PI"), 2]), 3]))                           (* math     =ROUND(PI()*2, 3) *)
F(C("MEDIAN", [C("ARRAY", [3, 1, 4, 1, 5])]))                      (* stat     =MEDIAN({3;1;4;1;5}) *)
F(C("ROUND", [C("STDEV", [C("ARRAY", [2, 4, 4, 4, 5, 5, 7, 9])]), 4]))  (* stat  =ROUND(STDEV(...), 4) *)
F(C("IF", [C("AND", [C(">", [5, 3]), C("<", [2, 1])]), "both", "not both"]))  (* logic =IF(AND(5>3, 2<1), ...) *)
F(C("LET", [formula.Name("x"), 4, C("*", [formula.Name("x"), formula.Name("x")])]))  (* logic =LET(x, 4, x*x) *)
F(C("PROPER", ["ada lovelace"]))                                   (* text     =PROPER("ada lovelace") *)
F(C("TEXT", [1234.5, "#,##0.00"]))                                 (* text     =TEXT(1234.5, "#,##0.00") *)
F(C("DATEDIF", [C("DATE", [2026, 1, 15]), C("DATE", [2026, 12, 22]), "d"]))  (* date =DATEDIF(..., "d") *)
F(C("TEXT", [C("WORKDAY", [C("DATE", [2026, 12, 24]), 3]), "dddd d mmmm yyyy"]))  (* date: 3 working days on *)
F(C("XLOOKUP", ["b", C("ARRAY", ["a", "b", "c"]), C("ARRAY", [10, 20, 30])]))  (* lookup =XLOOKUP("b", ...) *)
F(C("ROUND", [C("PMT", [C("/", [0.04, 12]), 240, -200000]), 2]))   (* finance  a loan's monthly payment *)
F(C("ROUND", [C("IRR", [C("ARRAY", [-1000, 300, 400, 500])]), 4]))  (* finance =ROUND(IRR(...), 4) *)
F(C("ISERROR", [C("/", [1, 0])]))                                  (* info     =ISERROR(1/0) *)
F(C("SORT", [C("UNIQUE", [C("ARRAY", [3, 1, 3, 2])])]))            (* array    =SORT(UNIQUE({3;1;3;2})) *)
F(C("FILTER", [C("ARRAY", [5, 12, 8, 20]), C(">", [C("ARRAY", [5, 12, 8, 20]), 7])]))  (* array =FILTER(x, x>7) *)
F(C("MAP", [C("SEQUENCE", [3]), formula.Lambda(["v"], C("*", [formula.Name("v"), 10]))]))  (* =MAP(SEQUENCE(3), LAMBDA(v, v*10)) *)
F(C("/", [1, 0]))                                                  (* an error is a value *)
F(C("NOSUCH", [1]))                                                (* no such function: an Err *)
```

```text
Ok(6.283)
Ok(3.0)
Ok(2.1381)
Ok("not both")
Ok(16)
Ok("Ada Lovelace")
Ok("1,234.50")
Ok(341)
Ok("Tuesday 29 December 2026")
Ok(20)
Ok(1211.96)
Ok(0.089)
Ok(true)
Ok([1, 2, 3])
Ok([12, 8, 20])
Ok([10, 20, 30])
Ok({Error: "#DIV/0!"})
Err({Kind: "cepheus", Code: "invalid", Message: "NOSUCH is not a function"})
```

## Les expressions régulières

`REGEXTEST(text, pattern, [case])`, `REGEXEXTRACT(text, pattern, [mode], [case])` et `REGEXREPLACE(text, pattern,
replacement, [occurrence], [case])` sont celles d'Excel, avec les arguments d'Excel : `mode` 0 la première
correspondance, 1 toutes (un tableau), 2 les groupes de la première ; `case` 1 pour ignorer la casse ; `$1` dans un
remplacement le texte du groupe 1.

Ce qui diffère, c'est le moteur. Celui d'Excel est PCRE2 (Perl Compatible Regular Expressions, une bibliothèque C), qui fait du **backtracking** (du retour arrière) : il essaie
un chemin, et quand il échoue, revient en arrière et essaie le suivant, si bien que certains motifs prennent un temps
exponentiel dans le texte (`(a+)+$` sur une ligne de a : l'attaque nommée **ReDoS**, un déni de service par
expression régulière). Une formule dans une base est un texte que quiconque a le droit d'écrire une règle peut
envoyer, alors Cepheus fait correspondre chaque motif avec son unique moteur d'expressions régulières, celui qu'utilise
le `REGEX` de SPARQL : une **Pike VM** (Pike 1987, après Thompson ; Cox 2009 [Cox 2009]), qui fait avancer ensemble
toutes les correspondances possibles sur le texte, un caractère à la fois. Une correspondance prend au plus (la
longueur du texte) × (la longueur du motif) pas, quel que soit le motif. Ses motifs sont ceux de XPath (XQuery and XPath
Functions and Operators 3.1, section 5.6 [W3C F&O 2017], sur ceux de XML Schema [W3C XSD 2012]) :

| Dans un motif | Ici | Excel (PCRE2) |
|---|---|---|
| `\d \w \s`, `\D \W \S`, `.`, `[a-z]`, `[^0-9]`, `\p{L}` (une catégorie Unicode) | pareil | pareil |
| `* + ? {n,m}` et leurs formes paresseuses `*? +? ?? {n,m}?` | pareil | pareil |
| `( )` un groupe, `(?: )` un groupe qui ne capture rien, `\|` une alternative, `^ $` | pareil | pareil |
| `case` 1 : la casse ignorée | pareil | pareil |
| `\1` (une back-reference, un renvoi au texte d'un groupe), `(?= ) (?! ) (?<= ) (?<! )` (lookaround, un regard autour sans avancer), `(?<name> )` (un groupe nommé), `\b`, `\<`, et les flags écrits dans le motif, `(?i)` `(?s)` | `#VALUE!` | reconnu |

Un motif que ce moteur refuse est `#VALUE!`, comme Excel répond à un motif qu'il ne sait pas lire : un motif d'Excel
qui commence par `(?i)` s'écrit ici sans lui, avec `case` 1. Les flags `s m i x` sont ceux de SPARQL, le troisième
argument de `REGEX` ; une formule ne prend que `case`. `REGEXEXTRACT` sans correspondance donne `#N/A`, comme celui
d'Excel ; une `occurrence` négative de `REGEXREPLACE` compte depuis la dernière correspondance (-1 la dernière). Les
positions comptent des caractères (des points de code Unicode), comme toute fonction de texte ici.

```cesia norun
F(C("REGEXTEST", ["2026-12-22", "^\\d{4}-\\d{2}-\\d{2}$"]))        (* a date's shape *)
F(C("REGEXEXTRACT", ["Order A-17 and B-4", "[A-Z]-\\d+", 1]))      (* every match: an array *)
F(C("REGEXEXTRACT", ["key=value", "(\\w+)=(\\w+)", 2]))            (* the groups of the first match *)
F(C("REGEXREPLACE", ["Ada   Lovelace", "\\s+", " "]))              (* every run of spaces, one *)
F(C("REGEXEXTRACT", ["<b>one</b><b>two</b>", "<b>(?:.*?)</b>"]))   (* lazy: the first element only *)
F(C("REGEXTEST", ["ABC", "abc", 1]))                               (* case ignored *)
F(C("REGEXTEST", ["abab", "(ab)\\1"]))                             (* a back-reference: refused *)
F(C("REGEXTEST", ["abc", "a(?=b)"]))                               (* lookahead: refused *)
```

```text
Ok(true)
Ok(["A-17", "B-4"])
Ok(["key", "value"])
Ok("Ada Lovelace")
Ok("<b>one</b>")
Ok(true)
Ok({Error: "#VALUE!"})
Ok({Error: "#VALUE!"})
```

## Limites

Chaque limite arrête une formule qui coûterait trop, avec `#CALC!` (la ligne ne donne rien, le code va dans
`Errors`), ou la refuse avant qu'elle ne s'exécute :

| Limite | Valeur | Au-delà |
|---|---|---|
| Pas d'une évaluation (chaque appel, chaque cellule lue ou construite, chaque tour de la boucle d'une fonction, chaque comparaison d'un tri, chaque pas d'une correspondance de regex, chaque tranche de 64 octets de texte lu, construit ou comparé, chaque tranche de 8 octets d'un texte qu'une fonction découpe en caractères, chaque octet d'un texte mis dans l'ordre de la collation Unicode) | 1 000 000 ; une base fixe le sien, de 1 à 10 000 000 (`cepheus.FormulaSteps(db, steps)`) | `#CALC!` |
| Cellules que prend un tri (`SORT`, `MEDIAN`, `PERCENTILE`, `LARGE`, les tranches de `FREQUENCY`… : $n \log_2 n$ pas) | environ 50 000 dans les pas par défaut, 400 000 dans 10 000 000 | `#CALC!` |
| Décimales de `FIXED` et `DOLLAR` ; caractères de `BASE` et de `DEC2BIN`, `DEC2HEX`, `DEC2OCT` ; un nombre romain lu par `ARABIC` | 127 ; 255 ; 255 (ceux d'Excel) | `#VALUE!` ou `#NUM!` |
| Facteurs de `FACT` et `PERMUT`, `FACTDOUBLE` ; dénominateur de `DOLLARDE` et `DOLLARFR` | 170, 300 (au-delà, le plus grand Float) ; $10^{18}$ | `#NUM!` |
| Cellules d'un tableau | 1 000 000 | `#CALC!` |
| Imbrication des appels pendant l'évaluation (un `LAMBDA` qui s'appelle lui-même compris) | 256 | `#CALC!` |
| Imbrication d'une formule lue depuis son texte | 10 000 | refusée au `Define`, au `Find` |
| La longueur d'un texte | 32 767 caractères (celle d'Excel) | `#VALUE!` |
| Le texte d'une formule dans une question envoyée à un serveur | 65 536 octets | refusé, `"too_large"` |
| Le programme d'une expression régulière | 20 000 pas de la VM | `#VALUE!` |
| Un taux trouvé par itération (`RATE`, `IRR`, `XIRR`, `YIELD`) | 100 pas de Newton (chacun suit la pente jusqu'à la racine) jusqu'à 1e-10, puis bissection (un intervalle qui tient la racine, coupé en deux) | `#NUM!` |
| Les `Optional` d'une règle | 4 | refusé au `Define` |

**Les pas, et comment en donner plus.** Les 1 000 000 de pas par défaut font au plus 3 secondes d'un processeur, et
moins d'une seconde pour la plupart des formules : ils arrêtent une formule qui retiendrait longtemps une règle ou une
question. Une formule sur une grande colonne peut en demander plus : `cepheus.FormulaSteps(db, 5000000)` fixe les pas de
toutes les formules de la base, jusqu'à 10 000 000 (30 secondes et quelque 600 Mo de mémoire au plus). C'est un fait de
la base, comme sa `Locale` (`[clock, cepheus/steps, 5000000]`), donc une règle donne le même fait, ou le même `#CALC!`,
sur chaque serveur et dans chaque programme qui lit la base ; les règles qui calculent sont relancées quand il change.
La formule de chaque ligne a ses propres pas.

**Ce qu'un `LAMBDA` ne calcule qu'une fois.** La part de chaque ligne dans le total, `MAP(col, LAMBDA(x, x / SUM(col)))`,
coûte un seul `SUM`, pas un par ligne : un appel dans un `LAMBDA` qui ne dépend d'aucun de ses paramètres est calculé au
premier tour qui en a besoin, puis gardé pour les autres tours, si bien que 100 000 lignes passent dans la limite des pas
par défaut. Dans un `LAMBDA` placé dans un autre, ce qui ne dépend que du paramètre de l'extérieur est calculé une fois
par tour de l'extérieur. Un appel qui contient une fonction volatile (`RAND`, `RANDBETWEEN`, `RANDARRAY`, `NOW`), écrite
là ou atteinte par un nom, est refait à chaque tour : `MAP(col, LAMBDA(x, RAND()))` donne un nombre différent par ligne.

## Catalogue

387 fonctions. Après chaque nom, son nombre d'arguments (1-3 : de 1 à 3 ; 1+ : 1 ou plus, jusqu'à 255) ; une étoile, une fonction volatile, que Watch et Rule refusent.

### Mathématiques (104)

`ABS` 1, `ACOS` 1, `ACOSH` 1, `ACOT` 1, `ACOTH` 1, `ARABIC` 1, `ASIN` 1, `ASINH` 1, `ATAN` 1, `ATAN2` 2, `ATANH` 1, `BASE` 2-3, `BESSELI` 2, `BESSELJ` 2, `BESSELK` 2, `BESSELY` 2, `BIN2DEC` 1-2, `BIN2HEX` 1-2, `BIN2OCT` 1-2, `BITAND` 2, `BITLSHIFT` 2, `BITOR` 2, `BITRSHIFT` 2, `BITXOR` 2, `CEILING` 1-3, `COMBIN` 2, `COMBINA` 2, `CONVERT` 3, `COS` 1, `COSH` 1, `COT` 1, `COTH` 1, `CSC` 1, `CSCH` 1, `DEC2BIN` 1-2, `DEC2HEX` 1-2, `DEC2OCT` 1-2, `DECIMAL` 2, `DEGREES` 1, `DELTA` 1-2, `ERF` 1-2, `ERFC` 1, `EUROCONVERT` 3-5, `EVEN` 1, `EXP` 1, `FACT` 1, `FACTDOUBLE` 1, `FLOOR` 1-3, `GAMMA` 1, `GAMMALN` 1, `GCD` 1+, `GESTEP` 1-2, `HEX2BIN` 1-2, `HEX2DEC` 1-2, `HEX2OCT` 1-2, `INT` 1, `LCM` 1+, `LN` 1, `LOG` 1-2, `LOG10` 1, `MDETERM` 1, `MINVERSE` 1, `MMULT` 2, `MOD` 2, `MROUND` 2, `MULTINOMIAL` 1+, `MUNIT` 1, `OCT2BIN` 1-2, `OCT2DEC` 1-2, `OCT2HEX` 1-2, `ODD` 1, `PI` 0, `POWER` 2, `PRODUCT` 1+, `QUOTIENT` 2, `RADIANS` 1, `RAND` 0*, `RANDARRAY` 0-5*, `RANDBETWEEN` 2*, `ROMAN` 1-2, `ROUND` 1-2, `ROUNDDOWN` 1-2, `ROUNDUP` 1-2, `SEC` 1, `SECH` 1, `SEQUENCE` 1-4, `SERIESSUM` 4, `SIGN` 1, `SIN` 1, `SINH` 1, `SQRT` 1, `SQRTPI` 1, `SUBTOTAL` 2+, `SUM` 1+, `SUMIF` 2-3, `SUMIFS` 3+, `SUMPRODUCT` 1+, `SUMSQ` 1+, `SUMX2MY2` 2, `SUMX2PY2` 2, `SUMXMY2` 2, `TAN` 1, `TANH` 1, `TRUNC` 1-2

### Statistiques (88)

`AVEDEV` 1+, `AVERAGE` 1+, `AVERAGEA` 1+, `AVERAGEIF` 2-3, `AVERAGEIFS` 3+, `BETADIST` 3-6, `BETAINV` 3-5, `BINOM.DIST.RANGE` 3-4, `BINOMDIST` 4, `CHISQDIST` 2-3, `CHISQINV` 2, `CONFIDENCE` 3, `CORREL` 2, `COVAR` 2, `CRITBINOM` 3, `DEVSQ` 1+, `EXPONDIST` 2-3, `FDIST` 3-4, `FINV` 3, `FISHER` 1, `FISHERINV` 1, `FORECAST` 3, `FREQUENCY` 2, `FTEST` 2, `GAMMADIST` 3-4, `GAMMAINV` 3, `GAUSS` 1, `GEOMEAN` 1+, `GROWTH` 1-4, `HARMEAN` 1+, `HYPGEOMDIST` 4-5, `INTERCEPT` 2, `KURT` 1+, `LARGE` 2, `LEGACY.CHIDIST` 2, `LEGACY.CHIINV` 2, `LEGACY.CHITEST` 2, `LEGACY.FDIST` 3, `LEGACY.FINV` 3, `LEGACY.NORMSDIST` 1, `LEGACY.NORMSINV` 1, `LEGACY.TDIST` 3, `LINEST` 1-4, `LOGEST` 1-4, `LOGINV` 1-3, `LOGNORMDIST` 1-4, `MAX` 1+, `MAXA` 1+, `MAXIFS` 3+, `MEDIAN` 1+, `MIN` 1+, `MINA` 1+, `MINIFS` 3+, `MODE` 1+, `NEGBINOMDIST` 3, `NORMDIST` 3-4, `NORMINV` 3, `PEARSON` 2, `PERCENTILE` 2, `PERCENTRANK` 2-3, `PERMUT` 2, `PERMUTATIONA` 2, `PHI` 1, `POISSON` 2-3, `PROB` 3-4, `QUARTILE` 2, `RANK` 2-3, `RSQ` 2, `SKEW` 1+, `SKEWP` 1+, `SLOPE` 2, `SMALL` 2, `STANDARDIZE` 3, `STDEV` 1+, `STDEVA` 1+, `STDEVP` 1+, `STDEVPA` 1+, `STEYX` 2, `TINV` 2, `TREND` 1-4, `TRIMMEAN` 2, `TTEST` 4, `VAR` 1+, `VARA` 1+, `VARP` 1+, `VARPA` 1+, `WEIBULL` 4, `ZTEST` 2-3

### Logique (18)

`AND` 1+, `BYCOL` 2, `BYROW` 2, `FALSE` 0, `IF` 2-3, `IFERROR` 2, `IFNA` 2, `IFS` 2+, `LET` 3+, `MAKEARRAY` 3, `MAP` 2+, `NOT` 1, `OR` 1+, `REDUCE` 2-3, `SCAN` 2-3, `SWITCH` 3+, `TRUE` 0, `XOR` 1+

### Texte (35)

`ASC` 1, `CHAR` 1, `CLEAN` 1, `CODE` 1, `CONCAT` 1+, `CONCATENATE` 1+, `DOLLAR` 1-2, `EXACT` 2, `FIND` 2-3, `FIXED` 1-3, `JIS` 1, `LEFT` 1-2, `LEN` 1, `LOWER` 1, `MID` 3, `PROPER` 1, `REGEXEXTRACT` 2-4, `REGEXREPLACE` 3-5, `REGEXTEST` 2-3, `REPLACE` 4, `REPT` 2, `RIGHT` 1-2, `ROT13` 1, `SEARCH` 2-3, `SUBSTITUTE` 3-4, `T` 1, `TEXT` 2, `TEXTAFTER` 2-6, `TEXTBEFORE` 2-6, `TEXTJOIN` 3+, `TEXTSPLIT` 2-6, `TRIM` 1, `UNICHAR` 1, `UNICODE` 1, `UPPER` 1

### Dates et heures (23)

`DATE` 3, `DATEDIF` 3, `DATEVALUE` 1, `DAY` 1, `DAYS` 2, `DAYS360` 2-3, `EDATE` 2, `EOMONTH` 2, `HOUR` 1, `ISOWEEKNUM` 1, `MINUTE` 1, `MONTH` 1, `NETWORKDAYS` 2-4, `NOW` 0*, `SECOND` 1, `TIME` 3, `TIMEVALUE` 1, `TODAY` 0, `WEEKDAY` 1-2, `WEEKNUM` 1-2, `WORKDAY` 2-4, `YEAR` 1, `YEARFRAC` 2-3

### Recherches et tableaux (25)

`ADDRESS` 2-5, `CHOOSE` 2+, `CHOOSECOLS` 2+, `CHOOSEROWS` 2+, `DROP` 2-3, `EXPAND` 2-4, `FILTER` 2-3, `HLOOKUP` 3-4, `HSTACK` 1+, `INDEX` 1-4, `LOOKUP` 2-3, `MATCH` 2-3, `SORT` 1-4, `SORTBY` 2+, `TAKE` 2-3, `TOCOL` 1-3, `TOROW` 1-3, `TRANSPOSE` 1, `UNIQUE` 1-3, `VLOOKUP` 3-4, `VSTACK` 1+, `WRAPCOLS` 2-3, `WRAPROWS` 2-3, `XLOOKUP` 3-6, `XMATCH` 2-4

### Finance (54)

`ACCRINT` 6-8, `ACCRINTM` 4-5, `AMORLINC` 6-7, `COUPDAYBS` 3-4, `COUPDAYS` 3-4, `COUPDAYSNC` 3-4, `COUPNCD` 3-4, `COUPNUM` 3-4, `COUPPCD` 3-4, `CUMIPMT` 6, `CUMPRINC` 6, `DB` 4-5, `DDB` 4-5, `DISC` 4-5, `DOLLARDE` 2, `DOLLARFR` 2, `DURATION` 5-6, `EFFECT` 2, `FV` 3-5, `FVSCHEDULE` 2, `INTRATE` 4-5, `IPMT` 4-6, `IRR` 1-2, `ISPMT` 4, `MDURATION` 5-6, `MIRR` 3, `NOMINAL` 2, `NPER` 3-5, `NPV` 2+, `ODDFPRICE` 8-9, `ODDFYIELD` 8-9, `ODDLPRICE` 7-8, `ODDLYIELD` 7-8, `PDURATION` 3, `PMT` 3-5, `PPMT` 4-6, `PRICE` 6-7, `PRICEDISC` 4-5, `PRICEMAT` 5-6, `PV` 3-5, `RATE` 3-6, `RECEIVED` 4-5, `RRI` 3, `SLN` 3, `SYD` 4, `TBILLEQ` 3, `TBILLPRICE` 3, `TBILLYIELD` 3, `VDB` 5-7, `XIRR` 2-3, `XNPV` 3, `YIELD` 6-7, `YIELDDISC` 4-5, `YIELDMAT` 5-6

### Information (24)

`COLUMNS` 1, `COUNT` 0+, `COUNTA` 1+, `COUNTBLANK` 1, `COUNTIF` 2, `COUNTIFS` 2+, `ERROR.TYPE` 1, `ISBLANK` 1, `ISERR` 1, `ISERROR` 1, `ISEVEN` 1, `ISLOGICAL` 1, `ISNA` 1, `ISNONTEXT` 1, `ISNUMBER` 1, `ISODD` 1, `ISOMITTED` 1, `ISTEXT` 1, `N` 1, `NA` 0, `NUMBERVALUE` 1-3, `ROWS` 1, `TYPE` 1, `VALUE` 1

### Opérateurs (14)

`%` 1, `&` 2, `*` 2, `+` 2, `-` 2, `/` 2, `<` 2, `<=` 2, `<>` 2, `=` 2, `>` 2, `>=` 2, `NEG` 1, `^` 2

### Tableaux écrits dans une formule (2)

`ARRAY` 1+, `ARRAYROW` 1+

## Références

Chaque travail cité ici est dans les [références](references.md#formules-historique-et-syntaxes-dowl), avec ce que
Cepheus en a pris : [OASIS 2021], [W3C F&O 2017], [W3C XSD 2012], [Pike 1987], [Cox 2009], [Jordan 2016], [Press 2007],
[Abramowitz 1964], [Lanczos 1964], [Unicode CLDR], [UTS #10], [IANA tz].
