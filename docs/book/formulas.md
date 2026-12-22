# Formulas

A **formula** computes a value from other values, as a cell of a spreadsheet does: `=HT*1.2`, `=SUM(B2:B9)`,
`=IF(qty=0, "", amount/qty)`. Cepheus speaks the language of spreadsheets, **OpenFormula** (the OASIS standard of
LibreOffice's formulas, ODF 1.3 Part 4 [OASIS 2021]) with Excel's later functions (`LET`, `LAMBDA`, `XLOOKUP`,
`FILTER`, the `REGEX` ones), and a formula runs in four places:

| Where | What it does | Written with |
|---|---|---|
| A rule's `Where` | a variable takes a formula's value on each row (`Bind`), or a row is kept when a formula is true (`Test`) | `formula.Bind`, `formula.Test` |
| A rule's `Then` | a thing's value is a formula of all its rows' values: a median, a rollup | `formula.Over` |
| A question's `Where` (`Find`, `Watch`) | the same `Bind` and `Test`, for a column computed when asked | `formula.Bind`, `formula.Test` |
| The program itself | a formula's value here, for a preview of a column | `formula.Evaluate` |

A rule keeps what it computes up to date at every write, as any rule does ([rules](rules.md)): a formula in a rule is
a **computed column** of the database, always exact, read by a question as fast as a fact. A formula's error never
refuses a write: it goes to a property of the rule's, and the row gives nothing. The functions run in a **plugin** (a
module loaded on demand) beside the engine (`cepheus_formula`), loaded by the first formula: a program without formulas maps none of it.

## A first formula: an order's total

An order has lines; a line has a quantity and an amount. The database will compute each line's unit price, the
order's total before tax (HT, *hors taxes*) and with tax (TTC, *toutes taxes comprises*), and say why a value is
what it is. First the kinds, and an order of three lines:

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

**A computed column, `Bind`.** A line's unit price is its amount divided by its quantity: Excel's `=amount/qty`,
here the call `formula.Call("/", [a, q])` (an operator is called by its sign). `formula.Bind(u, expr)` in the rule's
`Where` gives the variable `u` that value on each row, and the rule writes it into `Unit`. The third line has a
quantity of 0: its division is the error `#DIV/0!`, so that row gives no `Unit`, and the code goes to the rule's
`Errors` property, `Errs`:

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

**A rollup, `Over`.** The order's HT is the sum of its lines' amounts. `formula.Over(a, f)` in a rule's `Then` gives
the thing one value, `f` applied to the array of all its `a`: here `LAMBDA(as, SUM(as))`. Any function of an array
fits there (`MEDIAN`, `MAX`, `TEXTJOIN`, a `LAMBDA` of your own), where the rules' own `Sum(x)` is only a sum. The TTC
is then a `Bind` on the HT, a rule reading what another one gives:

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

**Always up to date.** A new line, and the HT and the TTC follow in the same group, before the write is answered: a
reader never sees the line without its total.

```cesia norun
result.Unwrap(cepheus.Insert(Line, {Order: order, Qty: 4, Amount: 20}, db))
io.Print(cepheus.Get(Order, order, db))
```

```text
Ok({Ref: "A-17", Ht: 96.5, Ttc: 115.8})
```

**Why.** `cepheus.Why(fact, db)` gives the proof of a fact: the rule that gave it and the facts it read, down to the
facts a program wrote ([Why](cesia.md#why-the-proof-of-a-fact)). The TTC comes from the HT, the HT from every line's
amount:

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

![The proof of an order's TTC, as Why gives it: the fact order/Ttc by the rule order-ttc, from order/Ht by the rule order-ht, from the four lines' line/Order and line/Amount facts, each given by a program.](images/why-proof.svg)

## Writing a formula

A formula is a tree of calls, written with four functions of the package `cesia/cepheus/formula`. Each one has the
text a spreadsheet would show beside it:

| Excel's text | In Cesia | |
|---|---|---|
| `=ROUND(x, 2)` | `formula.Call("ROUND", [x, 2])` | a function, its name in capitals as OpenFormula and Excel write it |
| `=a/q`, `=-x`, `=x%` | `formula.Call("/", [a, q])`, `formula.Call("NEG", [x])`, `formula.Call("%", [x])` | an operator: `+ - * / ^ & = <> < <= > >=` |
| `=TODAY()` | `formula.Call("TODAY")` | a function of no argument |
| `=LET(t, x*2, t+1)` | `formula.Call("LET", [formula.Name("t"), formula.Call("*", [x, 2]), formula.Call("+", [formula.Name("t"), 1])])` | a name that `LET` or `LAMBDA` gives |
| `=LAMBDA(v, v*10)` | `formula.Lambda(["v"], formula.Call("*", [formula.Name("v"), 10]))` | a function of your own, for `MAP`, `REDUCE`, `Over` |
| `={3;1;4}`, `={1,2;3,4}` | `formula.Call("ARRAY", [3, 1, 4])`, `formula.Call("ARRAY", [formula.Call("ARRAYROW", [1, 2]), formula.Call("ARRAYROW", [3, 4])])` | an array written in the formula: a column, rows |

An argument is a value of the program (a number, a text, a bool), a variable of the rule or the question (a fact's
value), or another call. The values are OpenFormula's: numbers, texts, logical values, errors and arrays
([OASIS 2021], section 4), each number keeping the type it came with:

- **Int** and **Float** as Cesia's; an Int that overflows becomes a Float.
- **Money** is exact: money plus money is exact at the larger scale, money times an Int exact, money times a Float
  rounded half away from zero at the money's scale (as Excel's `ROUND`). It comes back as a Float, as `Find` gives it,
  and a rule writes it into a `Money` property at that property's scale.
- **Date** is an instant (a `Date` property's value); a date plus a number of days is a date, a date minus a date a
  number of days. `TODAY()` is the database's day in its zone, set by `cepheus.Locale(db, zone, language)`. A date's
  year is 0 to 9999 (`DATE(9999, 13, 1)` is `#NUM!`, as Excel's). A number given where a date is asked counts days
  from 1970-01-01, where Excel's serial numbers count from 1900: `DAY(45000)` is not Excel's; give a date
  (`DATE(2023, 3, 15)`), not its serial number.
- **A text** compares in the order of the **Unicode Collation Algorithm** (a dictionary's order, written down by
  Unicode for every script [UTS #10]) on the root collation of CLDR [Unicode CLDR], the same for English and French
  (CLDR changes it for neither): letters first, then their accents, so `"écran" < "zoo"` and
  `"cote" < "coté" < "côte" < "côté"`; without case, `"a" = "A"`; an accent counts, `"é" <> "e"`; a letter and its
  accent written apart (`e` then U+0301) are the letter written whole. Spaces and punctuation count, before the
  letters. `<`, `=`, `SORT`, `MATCH` and `XLOOKUP` by order, `UNIQUE`, and the criteria of `COUNTIF` and the others
  follow it. Excel orders letters and accents the same, but leaves out hyphens and apostrophes ("co-op" beside
  "coop").
- **A blank** is a value that is not there: an `Optional`'s missing value, an empty argument.
- **An error** is a value: `#DIV/0!`, `#VALUE!` (a value of the wrong type, a pattern this engine refuses), `#N/A` (no
  value: a lookup that finds nothing, `TODAY()` without a locale), `#NUM!` (a number out of reach: `SQRT(-1)`, a rate
  that does not converge), `#REF!`, `#NAME?`, `#NULL!`, and `#CALC!` for a formula past its limits (below). A function
  that receives an error gives it on, but those made to test one (`IFERROR`, `IFNA`, `ISERROR`...). `AND` and `OR`
  stop at the first argument that decides them, as `IF` does: `AND(FALSE, 1/0)` is FALSE, where Excel gives
  `#DIV/0!`.

The names are OpenFormula's, which are those of Excel before 2010: `STDEV` is Excel's `STDEV.S`, `STDEVP` its
`STDEV.P`, `NORMDIST` its `NORM.DIST`. A name that is no function of the language is an `Err` of Code `"invalid"`, at
`Define`, `Find` or `Evaluate`, as is a wrong number of arguments: a typo is found when the rule is defined, not when
a row reaches it.

Where OpenFormula and Excel differ, a formula follows OpenFormula: `CEILING` and `FLOOR` of two arguments round toward
$+\infty$ and $-\infty$, so `CEILING(-2.5, -2)` is -2 and `FLOOR(-2.5, -2)` is -4, where Excel gives -4 and -2. With a
third argument not 0, `CEILING` rounds away from zero and `FLOOR` toward it: `CEILING(-2.5, -2, 1)` is Excel's -4.

## Where a formula runs

**`Bind` and `Test` in a rule's `Where`.** `formula.Bind(v, expr)` gives the variable `v` the formula's value on each
row; the variables `expr` reads are bound by patterns before it (or by an earlier `Bind`), and `v` is in no pattern.
An array gives a row for each of its values (`SEQUENCE(3)`: three rows); one that holds an error is that error, one
row (its first error), and its blanks give no row. `formula.Test(expr)` keeps the rows where the formula is true (a
bool, or a number not 0); an error or a blank drops the row. A rule's `Errors` property, a text of many values,
receives the code of each row's error; a rule without one drops those rows silently.

**`Optional` in a rule's `Where`.** `cepheus.Optional([thing, property, v])` binds `v` when the fact is there and
leaves it blank when it is not, as SQL's `LEFT JOIN`: `IF(ISBLANK(discount), price, price*(1-discount))` then sees
both cases. A rule holds at most four `Optional`s (it runs as one variant for each subset of them present: 16 at
most).

**`Over` in a rule's `Then`.** `[x, P, formula.Over(v, lambda)]` gives each `x` one value of `P`: the lambda applied
to the array of all the values of `v` in the rows of `x` (an empty array when there are none). No write gives `P`, and
no other rule, as for `Sum`.

**`Bind` and `Test` in a question.** In a `Find` or a `Watch`, `Bind` computes a column when the question is asked:

```text
cepheus.Find(3, (i, t, x) -> {Where: [[i, Invoice.Total, t], formula.Bind(x, formula.Call("*", [t, 1.2])),
  formula.Test(formula.Call(">", [x, 100]))], Give: {I: i, X: x}, Sort: [cepheus.Desc(x)]}, db)
```

There an error leaves the variable blank and the row stays; `formula.Bind(v, expr, error = e)` gives the variable
`e` its code.

**What a rule refuses.** A function whose value moves without a write (`NOW`, `RAND`, `RANDBETWEEN`, `RANDARRAY`: the
catalog marks them with a star) is refused by `Rule` and `Watch`, whose answers must stay true until the next write.
`TODAY` is not one of them: the database's **clock** is a thing whose day moves at each local midnight of its zone
(a server writes it; a fork at each `Locale`), and a rule that reads `TODAY()` is updated then. A rule that reads
`TODAY()` before a `Locale` gives no fact (`#N/A` in its `Errors`). A set of rules where a value depends on itself
through a `Bind` (a cycle through a function) is refused by `Define`, naming its path: such a cycle could compute
forever.

**`Evaluate`, a preview.** `formula.Evaluate(expr, vars = {}, db = missing)` gives a formula's value here, in the
program: `vars` names the values a `Name` reads, `db` the database whose day and locale `TODAY()` and `TEXT` read,
and whose steps bound it. An error comes back as `Ok({Error: code})`, an array as a list (row by row), a date as a Float of seconds since 1970.

## One example a category

Each line below is a formula and its value, from `Evaluate`; the comment shows the formula as a spreadsheet writes it.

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

## Regular expressions

`REGEXTEST(text, pattern, [case])`, `REGEXEXTRACT(text, pattern, [mode], [case])` and `REGEXREPLACE(text, pattern,
replacement, [occurrence], [case])` are Excel's, with Excel's arguments: `mode` 0 the first match, 1 every match (an
array), 2 the groups of the first match; `case` 1 to ignore case; `$1` in a replacement the text of group 1.

What differs is the engine. Excel's is PCRE2 (Perl Compatible Regular Expressions, a C library), which **backtracks**: it tries one way, and when it fails goes back and
tries the next, so some patterns take a time exponential in the text (`(a+)+$` on a line of a's: the attack named
**ReDoS**, a regular-expression denial of service). A formula in a database is text that anyone with a right to
write a rule may send, so Cepheus matches every pattern with its one regex engine, the one SPARQL's `REGEX` uses: a
**Pike VM** (Pike 1987, after Thompson; Cox 2009 [Cox 2009]), which advances every possible match together over the
text, one character at a time. A match takes at most (the text's length) × (the pattern's length) steps, whatever the
pattern. Its patterns are XPath's (XQuery and XPath Functions and Operators 3.1, section 5.6 [W3C F&O 2017], on XML
Schema's [W3C XSD 2012]):

| In a pattern | Here | Excel (PCRE2) |
|---|---|---|
| `\d \w \s`, `\D \W \S`, `.`, `[a-z]`, `[^0-9]`, `\p{L}` (a Unicode category) | the same | the same |
| `* + ? {n,m}` and their lazy forms `*? +? ?? {n,m}?` | the same | the same |
| `( )` a group, `(?: )` a group that captures nothing, `\|` an alternative, `^ $` | the same | the same |
| `case` 1: case ignored | the same | the same |
| `\1` (a back-reference: the text a group matched, asked again), `(?= ) (?! ) (?<= ) (?<! )` (lookaround: a look ahead or behind that does not move), `(?<name> )` (a named group), `\b`, `\<`, and flags written in the pattern, `(?i)` `(?s)` | `#VALUE!` | matched |

A pattern this engine refuses is `#VALUE!`, as Excel answers a pattern it cannot read: an Excel pattern that starts
with `(?i)` is written here without it, with `case` 1. The flags `s m i x` are SPARQL's, `REGEX`'s third argument; a
formula takes `case` alone. `REGEXEXTRACT` with no match is `#N/A`, as Excel's; a negative `occurrence` of
`REGEXREPLACE` counts from the last match (-1 the last). Positions count characters (Unicode code points), as every
text function here does.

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

## Limits

Each limit stops a formula that would cost too much, with `#CALC!` (the row gives nothing, the code goes to
`Errors`), or refuses it before it runs:

| Limit | Value | Past it |
|---|---|---|
| Steps of one evaluation (each call, each cell read or built, each turn of a function's loop, each comparison of a sort, each step of a regex match, each 64 bytes of text read, built or compared, each 8 bytes of a text a function takes apart into characters, each byte of a text put in the order of the Unicode collation) | 1,000,000; a database sets its own, 1 to 10,000,000 (`cepheus.FormulaSteps(db, steps)`) | `#CALC!` |
| Cells a sort takes (`SORT`, `MEDIAN`, `PERCENTILE`, `LARGE`, `FREQUENCY`'s bins…: $n \log_2 n$ steps) | about 50,000 within the default steps, 400,000 within 10,000,000 | `#CALC!` |
| Decimals of `FIXED` and `DOLLAR`; characters of `BASE` and `DEC2BIN`, `DEC2HEX`, `DEC2OCT`; a Roman numeral read by `ARABIC` | 127; 255; 255 (Excel's) | `#VALUE!` or `#NUM!` |
| `FACT` and `PERMUT`'s factors, `FACTDOUBLE`; `DOLLARDE` and `DOLLARFR`'s denominator | 170, 300 (past them the largest Float); $10^{18}$ | `#NUM!` |
| Cells of one array | 1,000,000 | `#CALC!` |
| Nesting of calls while evaluating (a `LAMBDA` calling itself included) | 256 | `#CALC!` |
| Nesting of a formula read from its text | 10,000 | refused at `Define`, `Find` |
| A text's length | 32,767 characters (Excel's) | `#VALUE!` |
| A formula's text in a question sent to a server | 65,536 bytes | refused, `"too_large"` |
| A regular expression's program | 20,000 steps of the VM | `#VALUE!` |
| A rate found by iteration (`RATE`, `IRR`, `XIRR`, `YIELD`) | 100 Newton steps (each follows the slope down to the root) to 1e-10, then bisection (an interval that holds the root, halved) | `#NUM!` |
| `Optional`s in one rule | 4 | refused at `Define` |

**The steps, and how to give more.** The 1,000,000 steps of the default are at most 3 seconds of one processor, and
under one second for most formulas: they stop a formula that would hold a rule or a question for long. A formula over a
large column may need more: `cepheus.FormulaSteps(db, 5000000)` sets the steps of every formula of the database, up to
10,000,000 (30 seconds and some 600 MB of memory at most). It is a fact of the database, as its `Locale` is
(`[clock, cepheus/steps, 5000000]`), so a rule gives the same fact, or the same `#CALC!`, at every server and in every
program that reads the database; the rules that compute are run again when it changes. Each row's formula has its own
steps.

**What a `LAMBDA` computes once.** Each row's share of the total, `MAP(col, LAMBDA(x, x / SUM(col)))`, costs one `SUM`,
not one a row: a call inside a `LAMBDA` that depends on none of its parameters is computed at the first turn that needs
it, and kept for the other turns, so 100,000 rows pass within the default steps. In a `LAMBDA` inside another, what
depends on the outer one's parameter alone is computed once a turn of the outer one. A call that holds a volatile
function (`RAND`, `RANDBETWEEN`, `RANDARRAY`, `NOW`), written there or reached through a name, is made again at each turn:
`MAP(col, LAMBDA(x, RAND()))` gives a different number a row.

## Catalog

387 functions. After each name, its number of arguments (1-3: from 1 to 3; 1+: 1 or more, up to 255); a star, a volatile function, which Watch and Rule refuse.

### Maths (104)

`ABS` 1, `ACOS` 1, `ACOSH` 1, `ACOT` 1, `ACOTH` 1, `ARABIC` 1, `ASIN` 1, `ASINH` 1, `ATAN` 1, `ATAN2` 2, `ATANH` 1, `BASE` 2-3, `BESSELI` 2, `BESSELJ` 2, `BESSELK` 2, `BESSELY` 2, `BIN2DEC` 1-2, `BIN2HEX` 1-2, `BIN2OCT` 1-2, `BITAND` 2, `BITLSHIFT` 2, `BITOR` 2, `BITRSHIFT` 2, `BITXOR` 2, `CEILING` 1-3, `COMBIN` 2, `COMBINA` 2, `CONVERT` 3, `COS` 1, `COSH` 1, `COT` 1, `COTH` 1, `CSC` 1, `CSCH` 1, `DEC2BIN` 1-2, `DEC2HEX` 1-2, `DEC2OCT` 1-2, `DECIMAL` 2, `DEGREES` 1, `DELTA` 1-2, `ERF` 1-2, `ERFC` 1, `EUROCONVERT` 3-5, `EVEN` 1, `EXP` 1, `FACT` 1, `FACTDOUBLE` 1, `FLOOR` 1-3, `GAMMA` 1, `GAMMALN` 1, `GCD` 1+, `GESTEP` 1-2, `HEX2BIN` 1-2, `HEX2DEC` 1-2, `HEX2OCT` 1-2, `INT` 1, `LCM` 1+, `LN` 1, `LOG` 1-2, `LOG10` 1, `MDETERM` 1, `MINVERSE` 1, `MMULT` 2, `MOD` 2, `MROUND` 2, `MULTINOMIAL` 1+, `MUNIT` 1, `OCT2BIN` 1-2, `OCT2DEC` 1-2, `OCT2HEX` 1-2, `ODD` 1, `PI` 0, `POWER` 2, `PRODUCT` 1+, `QUOTIENT` 2, `RADIANS` 1, `RAND` 0*, `RANDARRAY` 0-5*, `RANDBETWEEN` 2*, `ROMAN` 1-2, `ROUND` 1-2, `ROUNDDOWN` 1-2, `ROUNDUP` 1-2, `SEC` 1, `SECH` 1, `SEQUENCE` 1-4, `SERIESSUM` 4, `SIGN` 1, `SIN` 1, `SINH` 1, `SQRT` 1, `SQRTPI` 1, `SUBTOTAL` 2+, `SUM` 1+, `SUMIF` 2-3, `SUMIFS` 3+, `SUMPRODUCT` 1+, `SUMSQ` 1+, `SUMX2MY2` 2, `SUMX2PY2` 2, `SUMXMY2` 2, `TAN` 1, `TANH` 1, `TRUNC` 1-2

### Statistics (88)

`AVEDEV` 1+, `AVERAGE` 1+, `AVERAGEA` 1+, `AVERAGEIF` 2-3, `AVERAGEIFS` 3+, `BETADIST` 3-6, `BETAINV` 3-5, `BINOM.DIST.RANGE` 3-4, `BINOMDIST` 4, `CHISQDIST` 2-3, `CHISQINV` 2, `CONFIDENCE` 3, `CORREL` 2, `COVAR` 2, `CRITBINOM` 3, `DEVSQ` 1+, `EXPONDIST` 2-3, `FDIST` 3-4, `FINV` 3, `FISHER` 1, `FISHERINV` 1, `FORECAST` 3, `FREQUENCY` 2, `FTEST` 2, `GAMMADIST` 3-4, `GAMMAINV` 3, `GAUSS` 1, `GEOMEAN` 1+, `GROWTH` 1-4, `HARMEAN` 1+, `HYPGEOMDIST` 4-5, `INTERCEPT` 2, `KURT` 1+, `LARGE` 2, `LEGACY.CHIDIST` 2, `LEGACY.CHIINV` 2, `LEGACY.CHITEST` 2, `LEGACY.FDIST` 3, `LEGACY.FINV` 3, `LEGACY.NORMSDIST` 1, `LEGACY.NORMSINV` 1, `LEGACY.TDIST` 3, `LINEST` 1-4, `LOGEST` 1-4, `LOGINV` 1-3, `LOGNORMDIST` 1-4, `MAX` 1+, `MAXA` 1+, `MAXIFS` 3+, `MEDIAN` 1+, `MIN` 1+, `MINA` 1+, `MINIFS` 3+, `MODE` 1+, `NEGBINOMDIST` 3, `NORMDIST` 3-4, `NORMINV` 3, `PEARSON` 2, `PERCENTILE` 2, `PERCENTRANK` 2-3, `PERMUT` 2, `PERMUTATIONA` 2, `PHI` 1, `POISSON` 2-3, `PROB` 3-4, `QUARTILE` 2, `RANK` 2-3, `RSQ` 2, `SKEW` 1+, `SKEWP` 1+, `SLOPE` 2, `SMALL` 2, `STANDARDIZE` 3, `STDEV` 1+, `STDEVA` 1+, `STDEVP` 1+, `STDEVPA` 1+, `STEYX` 2, `TINV` 2, `TREND` 1-4, `TRIMMEAN` 2, `TTEST` 4, `VAR` 1+, `VARA` 1+, `VARP` 1+, `VARPA` 1+, `WEIBULL` 4, `ZTEST` 2-3

### Logic (18)

`AND` 1+, `BYCOL` 2, `BYROW` 2, `FALSE` 0, `IF` 2-3, `IFERROR` 2, `IFNA` 2, `IFS` 2+, `LET` 3+, `MAKEARRAY` 3, `MAP` 2+, `NOT` 1, `OR` 1+, `REDUCE` 2-3, `SCAN` 2-3, `SWITCH` 3+, `TRUE` 0, `XOR` 1+

### Text (35)

`ASC` 1, `CHAR` 1, `CLEAN` 1, `CODE` 1, `CONCAT` 1+, `CONCATENATE` 1+, `DOLLAR` 1-2, `EXACT` 2, `FIND` 2-3, `FIXED` 1-3, `JIS` 1, `LEFT` 1-2, `LEN` 1, `LOWER` 1, `MID` 3, `PROPER` 1, `REGEXEXTRACT` 2-4, `REGEXREPLACE` 3-5, `REGEXTEST` 2-3, `REPLACE` 4, `REPT` 2, `RIGHT` 1-2, `ROT13` 1, `SEARCH` 2-3, `SUBSTITUTE` 3-4, `T` 1, `TEXT` 2, `TEXTAFTER` 2-6, `TEXTBEFORE` 2-6, `TEXTJOIN` 3+, `TEXTSPLIT` 2-6, `TRIM` 1, `UNICHAR` 1, `UNICODE` 1, `UPPER` 1

### Dates and times (23)

`DATE` 3, `DATEDIF` 3, `DATEVALUE` 1, `DAY` 1, `DAYS` 2, `DAYS360` 2-3, `EDATE` 2, `EOMONTH` 2, `HOUR` 1, `ISOWEEKNUM` 1, `MINUTE` 1, `MONTH` 1, `NETWORKDAYS` 2-4, `NOW` 0*, `SECOND` 1, `TIME` 3, `TIMEVALUE` 1, `TODAY` 0, `WEEKDAY` 1-2, `WEEKNUM` 1-2, `WORKDAY` 2-4, `YEAR` 1, `YEARFRAC` 2-3

### Lookups and arrays (25)

`ADDRESS` 2-5, `CHOOSE` 2+, `CHOOSECOLS` 2+, `CHOOSEROWS` 2+, `DROP` 2-3, `EXPAND` 2-4, `FILTER` 2-3, `HLOOKUP` 3-4, `HSTACK` 1+, `INDEX` 1-4, `LOOKUP` 2-3, `MATCH` 2-3, `SORT` 1-4, `SORTBY` 2+, `TAKE` 2-3, `TOCOL` 1-3, `TOROW` 1-3, `TRANSPOSE` 1, `UNIQUE` 1-3, `VLOOKUP` 3-4, `VSTACK` 1+, `WRAPCOLS` 2-3, `WRAPROWS` 2-3, `XLOOKUP` 3-6, `XMATCH` 2-4

### Finance (54)

`ACCRINT` 6-8, `ACCRINTM` 4-5, `AMORLINC` 6-7, `COUPDAYBS` 3-4, `COUPDAYS` 3-4, `COUPDAYSNC` 3-4, `COUPNCD` 3-4, `COUPNUM` 3-4, `COUPPCD` 3-4, `CUMIPMT` 6, `CUMPRINC` 6, `DB` 4-5, `DDB` 4-5, `DISC` 4-5, `DOLLARDE` 2, `DOLLARFR` 2, `DURATION` 5-6, `EFFECT` 2, `FV` 3-5, `FVSCHEDULE` 2, `INTRATE` 4-5, `IPMT` 4-6, `IRR` 1-2, `ISPMT` 4, `MDURATION` 5-6, `MIRR` 3, `NOMINAL` 2, `NPER` 3-5, `NPV` 2+, `ODDFPRICE` 8-9, `ODDFYIELD` 8-9, `ODDLPRICE` 7-8, `ODDLYIELD` 7-8, `PDURATION` 3, `PMT` 3-5, `PPMT` 4-6, `PRICE` 6-7, `PRICEDISC` 4-5, `PRICEMAT` 5-6, `PV` 3-5, `RATE` 3-6, `RECEIVED` 4-5, `RRI` 3, `SLN` 3, `SYD` 4, `TBILLEQ` 3, `TBILLPRICE` 3, `TBILLYIELD` 3, `VDB` 5-7, `XIRR` 2-3, `XNPV` 3, `YIELD` 6-7, `YIELDDISC` 4-5, `YIELDMAT` 5-6

### Information (24)

`COLUMNS` 1, `COUNT` 0+, `COUNTA` 1+, `COUNTBLANK` 1, `COUNTIF` 2, `COUNTIFS` 2+, `ERROR.TYPE` 1, `ISBLANK` 1, `ISERR` 1, `ISERROR` 1, `ISEVEN` 1, `ISLOGICAL` 1, `ISNA` 1, `ISNONTEXT` 1, `ISNUMBER` 1, `ISODD` 1, `ISOMITTED` 1, `ISTEXT` 1, `N` 1, `NA` 0, `NUMBERVALUE` 1-3, `ROWS` 1, `TYPE` 1, `VALUE` 1

### Operators (14)

`%` 1, `&` 2, `*` 2, `+` 2, `-` 2, `/` 2, `<` 2, `<=` 2, `<>` 2, `=` 2, `>` 2, `>=` 2, `NEG` 1, `^` 2

### Arrays written in a formula (2)

`ARRAY` 1+, `ARRAYROW` 1+

## References

Every work cited here is in [references](references.md#formulas-the-history-and-owls-syntaxes), with what Cepheus
took from it: [OASIS 2021], [W3C F&O 2017], [W3C XSD 2012], [Pike 1987], [Cox 2009], [Jordan 2016], [Press 2007],
[Abramowitz 1964], [Lanczos 1964], [Unicode CLDR], [UTS #10], [IANA tz].
