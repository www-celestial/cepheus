(** Cepheus: a database of facts. Everything is a fact [(thing, property, value)]; a write is a group of facts, all
    or nothing, with who and why: the group is the event, kept for ever in the journal. A {!view} is the exact state
    after some group: it never changes, reads need no lock, and taking one is free. A fork is a temporary state
    started from a view: written to with the same functions and the same checks, never written to disk.

    {[
      let db = Result.get_ok (Cepheus.open_ "data/shop") in
      let[@warning "-8"] Ok [ name; city ] =
        Cepheus.declare db [ Cepheus.prop "client/name" Ttext; Cepheus.prop "client/city" Ttext ] in
      let r = Cepheus.write db ~by:7 ~why:"signup" [ Add (-1, name, Text "Ada Martin"); Add (-1, city, Text "Lyon") ] in
      ...
    ]}

    The guarantees and their proofs: [docs/book/guarantees.md]. *)

(** {1 Values and errors} *)

type value = Value.t =
  | Int of int
  | Float of float
  | Bool of bool
  | Text of string
  | Date of int
  | Money of int
  | Link of int

type typ = Value.typ = Tint | Tfloat | Tbool | Ttext | Tdate | Tmoney of int | Tlink

type error = Engine.error =
  | Conflict of string  (** an [Expect] did not hold *)
  | Invalid of string  (** a wrong type, an unknown thing or property, a schema rule *)
  | Not_unique of string  (** a value of a unique property is taken *)
  | Damaged of string  (** the files lost or changed durable data: the database does not open *)
  | Io of string  (** the disk failed: the database stops, reopen it to recover *)
  | Busy of string  (** the database is open in another process *)
  | Closed
  | Timeout of string  (** a question passed the time it was given ([?timeout]), or the server's [question_timeout] *)

val message : error -> string

(** {1 Databases} *)

type db
(** A database on disk, or a fork. *)

type view = Store.view
(** The state after one group. *)

val open_ : string -> (db, error) result
(** Opens the database in a directory, creating it if needed; recovers after a crash (the newest chain of runs that
    checks, then the journal). One process at a time ({!Busy} otherwise). *)

val close : db -> unit
(** Waits for the writes in flight (and a merge under way), then closes; the runs' pages leave the cache. A fork has
    nothing to close. *)

val view : db -> view
(** The newest durable state (for a fork, its newest state). *)

val group : view -> int
(** The number of the last group in a view. *)

val fork : view -> db
(** A temporary state starting at a view: reads and writes like a database, with the same checks; nothing reaches
    the journal, nothing changes for the database or its views (G8). Free to make; a fork of a fork works. *)

val empty : view
(** The empty state with only the system properties: [fork empty] is a database for a unit test. *)

(** {1 Writing} *)

type op = Resolve.op =
  | Add of int * int * value  (** [Add (thing, property, value)]; on a one-valued property, replaces the old value *)
  | Retract of int * int * value
  | Expect of int * int * value option
      (** [Expect (thing, property, Some v)]: the write fails with {!Conflict} unless the fact holds before the
          group; [None]: unless the thing has no value for the property *)
  | Incr of int * int * int * (int * int) option
      (** [Incr (thing, property, by, into)]: the thing's value of a one-valued int property (none counts 0) grows by
          [by], read at this point of the group, at the writer: groups that increment one counter never conflict
          and never skip a value, and a refused group leaves the counter as it was. A value past the ints refuses
          the group ({!Invalid}). [into = Some (thing', property')] also adds the new value as [(thing', property')],
          an int property ([thing'] may be a new thing): an invoice gets its number in the group that makes it. The
          journal keeps what it did, as an [Add]'s retraction and addition. *)
  | Delete of int * string
      (** [Delete (thing, kind)]: every fact of the thing of a property of that kind (its name before ['/']: the
          kind of [client/name] is client) that a write asserted, retracted at this point of the group, at the
          writer; then, as for any group that leaves a thing with no such fact, the links that name the kind and link
          to it follow their {!on_delete} ({!link_to}). A thing with no fact of the kind: nothing to retract. A kind
          with no property is {!Invalid}. *)
  | Erase of int * string
      (** [Erase (thing, kind)]: what [Delete (thing, kind)] does, and the thing, with every thing its cascades delete,
          erased: its facts of the kind, those of this group and of every group before it, leave the journal, the
          runs, a replica's copy and a Raft cluster's log at the next compaction ({!compact}, {!snapshot}, a merge,
          or the server's tick: [docs/book/cesia.md], "Erasing a thing"); the group keeps who, why, when, and a
          marker (thing, kind) without a value. A thing with no fact of the kind left (deleted before) is erased all
          the same: its history goes. A server erases the vault key of each erased thing that owns files. *)
(** A negative thing id, in a thing position, in a [Link] or in [Incr]'s [into], is a new thing of this group: [-1],
    [-2]... *)

type receipt = Engine.receipt = { group : int;  (** the group's number *) things : (int * int) list  (** new ids: (-k, id) *) }

val write : db -> ?by:int -> ?why:string -> op list -> (receipt, error) result
(** Writes a group, all or nothing. On a database, returns once the group is durable ({!Ok} means it survives any
    crash, G1); on a fork, at once. *)

val thing : receipt -> int -> int
(** [thing r (-1)]: the id the group gave to its new thing [-1]; a walk of [r.things] (for a large group, read the list
    once into a table). *)

(** {1 The schema} *)

type prop = Schema.prop = { name : string; typ : typ; many : bool; unique : bool }

val prop : ?many:bool -> ?unique:bool -> string -> typ -> prop

val declare : db -> prop list -> (int list, error) result
(** The property ids for these names, declaring the missing ones in one group. A name declared already with
    another type, cardinality or unique flag is {!Invalid}. *)

val property : view -> string -> int option
val describe : view -> int -> prop option

type schema_use = Schema.use = {
  properties : int;  (** the properties declared, the old ones of a change included *)
  rules : int;  (** the rules defined *)
  free : int;  (** the numbers no property and no rule holds *)
}
(** The schema's room. Properties and rules are schema things of one space, the numbers 16 to 65,535, which they
    share. A declaration ({!declare}, {!define}) that needs more numbers than are free is {!Invalid}, its message
    starting with ["schema full"]; nothing of it is written. *)

val schema_use : view -> schema_use
(** How many properties and rules the schema holds, and how many numbers are free for more. *)

(** {2 Links that name a kind: foreign keys}

    A thing is of a kind while it has a fact of one of the kind's properties that a write asserted (a fact only
    derived makes no thing of a kind). A link property that names a kind takes only things of that kind as values,
    checked on the state after each group (a thing made in the same group counts); and when a group leaves a thing
    with no fact of the kind (a {!Delete}, or retractions), each fact that links to it does what its property says:
    [Refuse] refuses the group, naming the kind, the thing, one thing that links to it and the property ({!Invalid});
    [Cascade] deletes the linking thing too, in the kind of its property (as a {!Delete}, and so on: a thing reached
    twice is followed once, so cycles end); [Clear] retracts the link. The facts these read and retract are at most
    {!work_budget} x {!rule_budget}'s budget of the group ({!Invalid} past it: nothing is done), and a group stays
    within the frame limit. No rule gives a link that names a kind. *)

type on_delete = Schema.on_delete = Refuse | Cascade | Clear

val link : view -> int -> (string * on_delete) option
(** The kind a link property names, and what its facts do when such a thing stops being of it; [None]: any thing. *)

val link_to : db -> (int * string * on_delete) list -> (unit, error) result
(** [link_to db [ (invoice_client, "client", Refuse) ]]: these link properties name these kinds, in one group (those
    that name them already are left). The writer checks every value they hold already; a property that names another
    kind, or the same with another [on_delete], is {!Invalid}. *)

(** {2 An index of two properties: within}

    A one-valued property p2 declared within a one-valued property p1 of its kind ([invoice/date] within
    [invoice/client]) has, in every run of the database (run format 10, [docs/book/formats.md]), the things of each
    value of p1 in the order of their p2 values: a key of two columns, as PostgreSQL's index on (client, date). "The 3
    latest invoices of each client" (Each and Limit 3, sorted by the date) then reads 3 rows a client, and a page of
    one client's invoices by date (Sort, Limit, After) reads its page, not the dates of every invoice. A write of p1 or
    p2 keeps it (about 1 us a fact); a write of any other property pays nothing. The pair serves a question once every
    run holds it: the runs written before the declaration hold none until a merge rewrites them ({!snapshot} rewrites
    them all); until then the questions are answered without it, with the same rows. *)

val within : db -> (int * int) list -> (unit, error) result
(** [within db [ (date, client) ]]: each p2 ordered within its p1, in one group (the fact [p2 cepheus/within p1] of
    p2's property thing; those declared already are left). {!Invalid} when p1 or p2 is no property, takes many values,
    they are not of one kind (the name before ['/']), p2 is a text or a float (its words do not keep the order of its
    values), p2 is named within two properties, or p2 is within another p1 already (a change is a migration: write
    [Retract (p2, Schema.p_within, Link p1)] first). Undeclared by that retraction: the runs' pairs are then unused,
    and gone at the next merge of each run. *)

(** {2 Search: an index of words}

    A text property declared searchable in a language ([search db [ (notes, "fr") ]]: the fact [p cepheus/search "fr"]
    of its property thing) has, in every run (run format 11) and in the delta, an index of the words of its values:
    for each word (its stem, folded), the things whose values hold it, with the word's occurrences, the
    document's length and the words' positions. A question finds the things whose values hold words with
    [Question.Match], ranked by BM25. Each write of the property analyses the thing's values; a write of any other
    property pays nothing. The index serves a question once every run holds it: runs written before the declaration
    hold none until a merge rewrites them ({!snapshot} rewrites them all); until then a Match reads the property's
    facts and analyses them, with the same rows and the same scores, slower.

    The analyzer, the index's build and the queries are a plugin, loaded by their first use ({!Search_hook}): the
    [cepheus] command carries it, as does a program that links the library [cepheus_plugins]; a program that links the
    library [cepheus_search] and calls [Cepheus_search.Search.install ()] has it from its start. In a program that has
    it neither way, a group that leaves a searchable property is refused ([Invalid], saying why), as are a Match, a
    {!snapshot} and an {!open_} whose journal needs it. *)

val search : db -> (int * string) list -> (unit, error) result
(** [search db [ (notes, "fr") ]]: each text property made searchable in its language ("fr", "en" or "simple": no
    stop word, no stemming), in one group (those declared already are left). {!Invalid} when a property is none, a
    system one or not a text, or the language is unknown, or the property is searchable in another language already
    (a change is a migration: write [Retract (p, Schema.p_search, Text lang)] first, then declare it again). *)

(** {2 Retention: a kind kept so many days}

    A kind declared kept [days] days ([keep db [ ("visit", 30) ]]: the fact [p cepheus/keep days] of each of its
    properties' things) loses, at each {!expire}, every thing of the kind made (its id given) more than [days] days ago:
    each is erased ({!Erase}) with its facts of the kind, and the compaction that follows takes them off the disk, as
    an erasure's. The age is the time of the group that made the thing (the database's clock). *)

val keep : db -> (string * int) list -> (unit, error) result
(** [keep db [ (kind, days) ]]: each kind kept [days] days (1 or more; 0 takes the retention away), in one group
    (those so already are left). {!Invalid} for a kind with no property, or fewer than 0 days. *)

val retention : view -> (string * int) list
(** The kinds kept a number of days, and the days (the fewest any property of the kind says). *)

val expire : db -> (int, error) result
(** Erases every thing of a kept kind made more than its days ago (groups of at most 1000 [Erase], by 0, why
    ["cepheus: keep KIND"]); a thing a link with [on_delete = Refuse] names is left. The number of things erased. A
    server runs it every hour; {!compact} runs it first. *)

val snippet : ?width:int -> Lang.lang -> string -> string -> string * (int * int) list
(** [snippet lang query text]: the window of at most [width] bytes of [text] (200; the whole text when it is shorter),
    cut at words, that holds the most words the query matches in the language ([Lang.of_name "en"]), and their byte
    spans in it, from its start. Raises [Search_hook.Unavailable] when the search's plugin did not load. *)

(** {2 Changing the schema: rename, migrate, drop, alter}

    The shape of the data changes while the database serves, each change idempotent: it does what the state it finds
    needs, nothing once it is done, so a program gives its changes at each start and the first to run does them
    ([docs/book/changes.md]). A change of type is filled in groups while writes go on; a second program that starts
    the same change waits for it ([Migrate.lease] seconds without a group, and it takes it over: the first was
    killed). A program whose schema is older gets a clear error ({!Invalid}): its declaration of a name renamed,
    dropped or given another type is refused, saying what became of it; a write of a retired property is refused; a
    question that names one is refused; {!get} leaves it out. *)

type change =
  | Rename of string * string
      (** [Rename ("client/name", "client/full_name")]: one group; the property keeps its id and its facts, a program
          that resolved it before reads and writes it still. The old name stays the property's (cepheus/was): no
          other property ever takes it. The kind (the name before ['/']) changes only when no link names it and the
          property is in no pair. Done when a property has the new name and had the old; nothing when neither is. *)
  | Migrate of prop * (value -> value option)
      (** [Migrate (prop "client/age" Tint, f)]: the property of that name becomes this declaration (its type, its
          cardinality, its unique flag), each of its values made by [f] ([None]: no value). A new property
          ("client/age~new") is filled in groups of [Migrate.batch] things while writes go on (a write of the old
          one meanwhile sets the thing's stamp, and the thing is converted again); the old one and the new are both
          readable until the switch, one group: the new property takes the name, the old one is retired (its facts
          retracted by the sweep, kept in the history). A link, a search and a retention of the old property carry
          to the new one when its type takes them. Refused while a rule names the property, or a property is
          ordered within it. Only the unique flag differs: one group, checked by the writer. A function that raises,
          gives a value of another type, two values to a property of one, or a taken unique value stops the change
          with {!Invalid} or {!Not_unique}: the fill stays, and a [migrate] with a mended function goes on from where
          it stopped. *)
  | Drop of string
      (** [Drop "client/fax"]: one group: the property is retired at once (no write gives it a value, no question
          names it, {!get} leaves it out; its name stays its own), then its facts are retracted by the sweep, in
          groups: they stay in the history, as every retraction's. A thing a link with [Refuse] would lose (a dropped
          property was its last fact of its kind) keeps them. Refused while a rule names it, or a property is ordered
          within it. *)
  | Alter of { name : string; unique : bool; link : (string * on_delete) option; within : string option; search : string option }
      (** The property becomes, in one group: unique or not; a link to the things of a kind with an [on_delete] (the
          writer checks every value), or to any thing; ordered within another property, by name (the pairs are
          made again at the next merges), or within none; searchable in a language, or not. *)
  | Migrate_into of { from : string; into : prop; fn : value -> value option }
      (** [Migrate_into { from = "rdf/P ^^xsd:integer"; into = prop ~many:true "rdf/P ^^xsd:double" Tfloat; fn }]: an
          attribute's change of type into another property, as RDF's predicates need (a predicate's name carries its
          datatype). The values of [from] are converted by [fn] into [into], declared by the change when missing
          (else of that type and flags, in no change; the values it holds stay, [from]'s moved beside them). The fill
          runs as a [Migrate]'s: online, in groups, restartable, a write of [from] meanwhile converted again, refused
          while a rule names [from]. After the switch, one group, [from]'s facts are retracted a batch a group (they
          stay in the history), and a value still written to it is moved to [into]; [from] stays declared, not
          retired, so a change back fills it again. Done when [from] holds no value. *)

val migrate : db -> change list -> (unit, error) result
(** Each change in order, to its end, then the sweep ({!sweep}). *)

val source : db -> Migrate.source
(** Where {!Migrate.run} and {!Migrate.start} read and write the database: for the tests and tools. *)

val sweep : db -> (int, error) result
(** The facts of the retired properties retracted, in groups of at most 1000 (by 0, why ["cepheus: sweep NAME"]): the
    number retracted. A server sweeps on its own. *)

(** {1 Rules}

    A rule derives facts from facts: for every answer of its body (a question's patterns and ranges), the fact of its
    head, or, for [Never], a refusal of the group. The writer keeps the derived facts up to date at each group, as
    facts like any other (G17): questions read them at the speed of any fact. A rule is a schema thing, defined and
    versioned in the journal like a property; [docs/book/rules.md] tells the whole of it. *)

type term = Query.term = Var of int | Thing of int | Val of value
type pattern = Query.pattern = { e : term; p : int; v : term }

type head = Rules.head = Give of pattern | Never

val every : int -> int
(** [every l]: in a rule's pattern [[c, every l, m]], "for every value m of c's l": the patterns that name m are
    written once for each of c's values of [l] (the variables only they hold fresh in each copy). A template, as the
    W3C writes OWL 2 RL's rules over lists: [[c, every intersection_of, m]; [y, type, m]] gives [[y, type, c]] when y
    has every member's type. The engine unfolds it on [l]'s facts, so a write of [l] changes the rules (it is computed
    as a rule change); no rule may give [l]. One such pattern a rule, with no Not and no aggregate. *)

val prop_var : int -> int
(** [prop_var k]: in a rule's pattern, the property as the variable [?k] (a negative number, where a property id
    goes): the W3C's form of OWL 2 RL's rules, [[c, domain, p]; [x, p, y]] gives [[x, type, c]]. Another pattern of
    the body, whose property is a constant, binds [?k] as its thing or its value; a value read under a variable
    property has that property's type, and a fact a head gives must fit its property, or the group is refused. The
    engine runs such a rule unfolded on that pattern's facts when they are few (one rule a fact, the property in
    place), and as written while a group changes them. Questions keep constant properties. *)

val absent : int -> int -> int
(** [absent k p]: in a rule's pattern, the property [p] of the rule's [k]-th Not (0 to 15). The rule's answers are
    those for which no binding of the Not's own variables (those in no pattern outside Nots) makes all of its patterns
    facts: the body [{ e = Var 0; p = ty; v = Thing invoice }; { e = Var 0; p = absent 0 paid_on; v = Var 1 }] reads
    "?0 is an invoice and has no paid_on" (?1 is the Not's own). A Not
    takes 1 to 4 patterns, their properties constants; the head's variables are outside Nots. A rule set where a
    property depends on its own absence is refused at {!define}, naming the cycle. *)

val aggregate : [ `Sum | `Count | `Min | `Max ] -> int -> int
(** [aggregate f p]: in a rule's head, the property [p] (one-valued) given, for each thing of the head, the sum, the
    count, the smallest or the largest value over the rule's answers; a thing without answers has no fact. Sum takes
    ints or money, Min and Max ints, dates or money, Count's value is [Val (Int 0)]; a sum past the ints refuses its
    group. The property is that rule's alone: no write asserts it and no other rule gives it. *)

val bind : ?error:int -> int -> Expr.t -> pattern
(** [bind x e]: in a rule's body, [?x] is the value of the expression [e] (the formula language, {!Expr}), computed
    on each answer of the patterns from the variables it reads: the patterns', the Optionals', those of the Binds before
    it. An array binds [?x] to each element in turn, one answer each; into a one-valued head, an array of 2 or more is
    [#VALUE!]. A Blank value gives no fact. An error makes the answer an error: the rule gives
    [[subject, errors, code]] to its {!errors_into} property instead of its head, or nothing without one; with
    [~error:k], [?k] holds the error's code (a Text, Blank when there is none) and [?x] is Blank, and the answer goes
    on. The head's value is converted to its property's type: an Int to a Float, an Int or a Float to Money (rounded
    half away from zero), an integral Float to an Int, anything to a Text as [TEXT(v, "General")]; anything else is
    [#VALUE!]. A rule set where a property depends on itself through a Bind is refused at {!define}, its cycle named
    ("cycle through a function: r1 → total → r2 → amount → r1"), and so is a volatile function (NOW, RAND,
    RANDBETWEEN, RANDARRAY); TODAY reads the database's clock. The library is the plugin [cepheus_formula], loaded
    by the first rule that needs it. *)

val test : Expr.t -> pattern
(** [test e]: in a rule's body, the answer holds when [e] is TRUE or a number other than 0; FALSE, 0 and Blank drop
    it; an error makes it an error, as a {!bind}'s does. *)

val optional : pattern -> pattern
(** [optional q]: in a rule's body, the pattern [q] ([[x, p, ?y]], [?x] a variable of another pattern, [?y] its own),
    its value [Blank] when [?x] has none: an order without lines still has an answer, and SUM of a Blank is 0. At most
    4 a rule. A value its property holds as an error (its rule's Errors) is that error. *)

val errors_into : int -> pattern
(** [errors_into p]: in a rule's body (at most one), the property, of many Texts, that receives the codes of its
    answers' errors ([#DIV/0!], [#VALUE!], OpenFormula's) as [[subject, p, code]], the subject its head's thing. A
    formula's error never refuses a write. A rule that reads the property another rule gives with Errors, of a thing
    whose Errors hold a code, reads that error and gives it to its own Errors. Each rule has its own Errors property,
    which no head gives. *)

val over_head : term -> int -> var:int -> Expr.t -> pattern
(** [over_head e p ~var f]: a head, [Give (over_head (Var 0) total ~var:2 f)], that gives [e] one fact of [p]: the
    function [f], a LAMBDA of one parameter, applied to the values of [?var] over the answers of the body whose head
    thing is [e] (its group), one value an answer, in ascending order, Blanks last (an absent {!optional}'s, kept):
    [(LAMBDA (xs) (MEDIAN xs))], [(LAMBDA (xs) (SUM xs))]. [?var] is a variable of the body: a pattern's, an
    Optional's or a {!bind}'s. The value is converted to [p]'s type as a Bind's head's is. [p] takes one value and
    is this rule's alone, as an {!aggregate}'s. A group without answers has no fact: with an Optional, a thing
    without its values has one answer, its value Blank ([[o, type, order]; optional [o, lines, l]; optional [l,
    amount, a]]: an order without lines sums to 0). An error in a row (a Bind's, a Test's, an error read) or in the
    function's value gives no fact, and its codes go to the rule's {!errors_into}. A group whose answers change is
    computed again whole. *)

type rule = Rules.t = {
  name : string;  (** unique among the schema's names, properties' included *)
  vars : int;
  where : pattern list;
  ranges : (int * value * value) list;
  head : head;
}

val define : db -> rule list -> (int list, error) result
(** The rule things for these rules, found by name, writing in one group the new ones and those whose definition
    changed. The writer checks each one (types, range restriction, its head's property) and derives at once what it
    gives over the whole database, under the budget. *)

val define_ops : view -> rule list -> (op list * int list, error) result
(** What {!define} writes in view [v]: the operations (none when every rule is there as it is), and the rule things,
    in order. *)

val undefine : db -> string list -> (unit, error) result
(** Removes these rules (by name) in one group: the facts that only they derived go with them. *)

(** {2 OWL 2 RL}

    The rules of the W3C's OWL 2 RL (OWL 2 Profiles, section 4.3) as a library: a vocabulary of properties
    ([owl/Type], [owl/SubClassOf], ...) and the rules over it, which a database defines as any rules. An ontology is
    then data: [Add (invoice, o.sub_class_of, Link document)]; the engine runs the rules unfolded on it. [docs/book/rules.md]
    tells the whole of it, rule by rule. *)

module Owl : sig
  type t = Owl.t = {
    type_ : int;
    same_as : int;
    different_from : int;
    sub_class_of : int;
    equivalent_class : int;
    disjoint_with : int;
    complement_of : int;
    intersection_of : int;  (** a member: [C, intersection_of, A]; C's members are its values *)
    union_of : int;
    one_of : int;
    has_key : int;
    on_property : int;  (** a restriction's property: a link to the property thing *)
    some_values_from : int;
    all_values_from : int;
    has_value : int;  (** a thing (an individual) *)
    max_cardinality : int;  (** an int: 0 or 1 in OWL 2 RL *)
    max_qualified_cardinality : int;
    on_class : int;
    property : int;  (** a description thing's property: [d, property, Link p]; d's other facts describe p *)
    domain : int;
    range : int;
    sub_property_of : int;
    equivalent_property : int;
    inverse_of : int;
    property_disjoint_with : int;
    functional : int;  (** bool, on a description *)
    inverse_functional : int;
    transitive : int;
    symmetric : int;
    asymmetric : int;
    irreflexive : int;
    chain_of : int;  (** a chain thing: [ch, chain_of, p], [ch, first, p1], [ch, second, p2]: p1 then p2 gives p *)
    first : int;
    second : int;
    source_individual : int;  (** a negative assertion: no [source assertion_property target] *)
    assertion_property : int;
    target_individual : int;
    target_value : int;  (** a text *)
    builtin : int;
    thing : int;  (** owl:Thing *)
    nothing : int;  (** owl:Nothing *)
  }

  val vocabulary : (string * typ * bool * bool) list
  (** The properties: name ([owl/Type] ...), type, many, unique. *)

  val setup : db -> (t, error) result
  (** Declares the vocabulary and makes the things owl:Thing and owl:Nothing, once (a database that has them keeps
      them): their ids. *)

  val rl : t -> rule list
  (** The rules, named [owl/<W3C name>] ([owl/cax-sco]): define them with {!define}. *)

  val description : t -> view -> int -> int option
  (** The description thing of a property ([owl/Property] links to it), if one. *)

  val all_different : t -> int list -> op list
  (** AllDifferent, written as its pairs ([owl/DifferentFrom]). *)

  val disjoint_classes : t -> int list -> op list
  (** AllDisjointClasses, as its pairs ([owl/DisjointWith]). *)

  val disjoint_properties : t -> (int * int) list -> op list
  (** AllDisjointProperties of (description thing, property) pairs, as its pairs ([owl/PropertyDisjointWith]). *)
end

(** {2 The EL reasoner}

    A reasoner for OWL 2 EL (OWL 2 Profiles, section 2), the profile of the large ontologies of medicine and biology
    (SNOMED CT, the Gene Ontology, GALEN): classification (every subsumption between named classes), consistency and
    realisation (every class of each individual), by ELK's consequence-based calculus (Kazakov, Krötzsch, Simančík,
    2014) on several domains. The ontology is the facts of {!Owl}'s vocabulary, the reasoner is a rule ({!Dl.el}),
    and what it finds are derived facts of properties of its own, kept up to date at each group as any derived fact:
    a question reads them, {!why} gives a justification. [docs/book/reasoner.md] tells the whole of it. *)

module Dl : sig
  type t = {
    owl : Owl.t;
    reasoner : int;  (** [dl/Reasoner]: the head of the reasoner's rule *)
    sub_class_of : int;  (** [[A dl/SubClassOf B]]: A ⊑ B is entailed, A and B named, A ≠ B, A satisfiable, B not owl:Thing *)
    direct_sub_class_of : int;  (** the taxonomy: B is a direct super-class of A (owl:Thing for the highest) *)
    equivalent_class : int;  (** A ≡ B, both ways; an unsatisfiable class: [[A dl/EquivalentClass owl:Nothing]] *)
    type_ : int;  (** [[x dl/Type C]]: every named class of the individual x (owl:Thing excepted) *)
    direct_type : int;  (** its most specific ones *)
    reflexive : int;  (** [owl/Reflexive], on a property's description: ReflexiveObjectProperty *)
    has_self : int;  (** [owl/HasSelf], on a restriction with [owl/OnProperty]: ObjectHasSelf *)
  }

  val vocabulary : (string * typ * bool * bool) list
  (** The properties {!setup} declares beside {!Owl.vocabulary}: name, type, many, unique. *)

  val setup : db -> (t, error) result
  (** {!Owl.setup}, and the reasoner's vocabulary declared (what is there already is kept). *)

  val el : t -> rule
  (** The reasoner's rule, [dl/el]: define it with {!define} to turn the reasoner on (the database is classified
      in the group that defines it, in the background on a database on disk), {!undefine} it to turn it off (its
      facts go). An inconsistent ontology gives only [[owl:Thing dl/EquivalentClass owl:Nothing]].

      The reasoner's code is a plugin, loaded by the first group that needs it ({!El_hook}, {!Plugin}): the [cepheus]
      command carries it, as does a program that links the library [cepheus_plugins]; a program that links the
      library [cepheus_dl] and calls [Cepheus_dl.El_view.install ()] has it from its start. In a program that has it
      neither way, or when it does not load, that group is refused ([Invalid], saying why). *)
end

type proof = Reason.proof =
  | Given of { e : int; p : int; v : value }  (** an asserted fact *)
  | By of { rule : string; e : int; p : int; v : value; from : proof list }
      (** a fact derived by [rule] from the facts of [from], each proved before it *)

val why : view -> int -> int -> value -> proof option
(** [why v thing property value]: a well-founded proof of a fact of the view, its leaves asserted facts of the view
    (G20); [None] when the triple is not a fact of the view. Computed when asked: nothing is stored at write time. A
    thing (and a thing as the value) is read as its class's representative, as {!get} reads it. In a view of the
    history replayed from a journal an erasure rewrote, a fact derived from erased facts has no proof left: its proof
    is [By { rule = "cepheus/erased"; from = []; _ }], saying so. *)

val sources : view -> int -> int list option
(** [sources v p]: the properties whose facts the derived facts of property [p] can come from through the rules,
    transitively; [None] when a rule reads a property that is a variable, so any. A reader allowed some kinds only
    learns nothing it may not read from [p]'s derived facts when it reads every kind of these. *)

val rule_budget : int ref * int ref
(** The budget of a write: its derived changes may not pass [fst + snd * its asserted changes] (100,000 + 100 x); a
    group past it is refused, naming the rule that derived the most. *)

val change_budget : int ref
(** A change of the rules or the ontology may derive this many times the facts of the database before it, beyond
    [rule_budget] (4): a change past it is refused, naming the rule that derived the most. *)

val work_budget : int ref
(** The candidates a group's rules may read (each fact a pattern of a body, of a Not or of a constraint enumerates),
    as this many times its budget of derived facts (10): a group or a change past it is refused, naming the rule whose
    pattern read the last one. *)

(** {1 Reading} *)

val same : view -> int -> int list
(** The class of a thing: the things the rules made the same as it (a rule whose head gives [cepheus/same], as
    OWL 2 RL's [owl/SameAs] and functional properties do), itself included, by id. Their facts are kept on one of
    them, the representative; {!get}, {!values}, {!things} and the questions read a thing they name as its class's
    representative. *)

val get : view -> int -> (int * value) list
(** Every fact of a thing: (property, value), by property. *)

val values : view -> int -> int -> value list
(** [values v thing property]. *)

val things : view -> int -> value -> int list
(** [things v property value]: the things that have this value (by link for a link property). *)

type query = Query.t = { vars : int; where : pattern list; ranges : (int * value * value) list }
(** Variables are numbered from 0 to [vars - 1]; [ranges] keep [lo <= x <= hi] for int, date or money variables. *)

exception Unreadable of string
(** Raised by {!get}, {!values} and {!things} when a page of one of the view's runs cannot be read from the disk, or
    does not check against its CRC (it is never served); {!find} and {!fold} return [Error (Damaged _)] instead. *)

val set_cache : int -> unit
(** The bytes of run pages kept in memory, for every database of the process (1 GiB by default). A run larger
    than the cache is read page by page as the questions need it. *)

val find : ?timeout:float -> view -> query -> (value array list, error) result
(** Every binding of the variables that makes all patterns facts of the view, each once (G11). [timeout]: the
    seconds it may take (none by default), past which it ends with [Error (Timeout _)]; looked at every 1,024
    candidates of each domain. Raises [Invalid_argument] for a timeout of 0 or less. *)

(** {2 Questions with operators, an order and pages} *)

(** The question of {!ask}: its own names, apart, so that [open Cepheus] adds only [Question] and [ask]. *)
module Question = Question

val ask : ?timeout:float -> view -> Question.t -> (value array list, error) result
(** The rows of the question, each a binding of its variables once (G11), in the order asked. [timeout]: as
    {!find}'s. *)

val fold :
  ?timeout:float -> view -> query -> init:(unit -> 'a) -> step:('a -> int array -> 'a) -> merge:('a -> 'a -> 'a) -> ('a, error) result
(** The bindings folded into an accumulator, without building values: [step] gets index words (thing ids for links,
    the value for ints, dates, money, 0/1 for booleans, dictionary numbers for texts and floats) in a buffer it may not
    keep; {!decode} turns a word back into its value. A large question runs on several domains, each with its own
    accumulator from [init ()], joined by [merge]; [step] must therefore only touch its accumulator. [timeout]: as
    {!find}'s. *)

val decode : view -> query -> int -> int -> value
(** [decode v q x w]: the value of variable [x] of [q] whose index word, as {!fold} gives it, is [w], the value {!find}
    would give: a [Text] for a dictionary number of a text variable, a [Float] for a float's, a [Link] for a thing.
    Call it in [step] or on the keys of the result, on the view the fold read. Raises [Invalid_argument] for a
    variable out of the question or a question {!fold} refuses, and {!Unreadable} when the text's page cannot be
    read. *)

(** {1 History}

    The journal keeps every group: a database as it was after a past group, its groups read by who, why, when and
    which things, and the operations that revert a group or restore a thing. SQL:2011's FOR SYSTEM_TIME AS OF, here
    from the journal read backwards: a past view is the newest one with the groups after it undone (Added and
    Retracted, Derived and Underived, Now_asserted and Now_derived the inverses of each other), the facts asserted and
    derived that a replay of the groups up to it gives, and no rule runs. A fork keeps its own groups, in memory. *)

type filter = History.filter = {
  by : int option;  (** groups written by this author *)
  why_prefix : string option;  (** whose reason starts so *)
  from_ : float option;  (** written at this time or later: seconds since 1970, as the database's clock *)
  until : float option;  (** written at this time or before *)
  after : int option;  (** numbered after this group *)
  before : int option;  (** numbered before this group *)
  things : int list;  (** that changed one of these things ([] for any) *)
  limit : int;  (** at most this many, at least 1 *)
}

val any_group : filter
(** The filter every group passes, 50 at most: [{ any_group with by = Some 7 }]. *)

type revert_report = History.revert_report = {
  reverted : int;  (** the facts the operations put back *)
  skipped : (int * int * value * int) list;
      (** with [partial]: each fact a later group changed, (thing, property, value, that group), left as it is *)
  kept : int;  (** the changes kept: the schema's, the rules', the clock's, an erasure's *)
}

val at : db -> int -> (view, [ `Too_old of int | `Failed of error ]) result
(** [at db n]: the database as it was after group [n], read only: its facts, asserted and derived, then, and its
    rules then; the schema now (a property renamed since reads its facts under its new name). An erased thing's facts
    read missing before its erasure, and the view's [erased] is set. [`Too_old m] when [n] is out of reach, [m] the
    oldest group it reaches: at most [History.cap] changes (1,000,000) are undone for a view, and a fork reaches back to
    the view it started from (or its groups past the cap, which it forgets). *)

val groups : db -> filter -> (Group.t list * int option, error) result
(** The groups that pass the filter, the newest first, whole (their changes asserted and derived); with the [before]
    to give again for the next ones when it stopped with groups left: at its limit, or past [History.cap] changes
    read in one call. *)

val history : db -> int list -> limit:int -> before:int option -> (Group.t list * int option, error) result
(** [history db things ~limit ~before]: the groups that changed these things, the newest first, each with only their
    changes; and the [before] of the next ones, as {!groups}. *)

val revert_ops : view -> Group.t list -> later:Group.t list -> partial:bool -> (op list * revert_report, error) result
(** [revert_ops v gs ~later ~partial]: the operations that undo the asserted changes of the groups [gs] on [v] (the
    newest group first), each guarded by an [Expect] of the state the group left; the derived facts follow by the
    rules. The schema's facts, the rules', the clock's and an erasure stay, counted in [kept]. A fact a later group
    changed (its value now is not the one the group left) is a {!Conflict} naming that group, found in [later], the
    groups after them that changed their things ({!history}); with [partial], it is left as it is and listed in
    [skipped]. *)

val restore_ops : view -> past:view -> int list -> op list
(** [restore_ops v ~past things]: the operations that give each thing the asserted facts it had in [past] (a view of
    {!at}): those it has now and had not retracted, those it had and has not added. The schema's facts and the
    clock's aside. *)

(** {1 Operations} *)

val snapshot : db -> (unit, error) result
(** Merges now: the changes since the last merge and every run into one run, one base (merges also run on their own,
    in the background, as changes accumulate, into the levels), so that the next open replays nothing and the base is
    the fastest to read. With erasures recorded, it is their compaction ({!compact}). *)

val compact : db -> (unit, error) result
(** {!expire}, then {!snapshot}: the erasures recorded leave the disk now. Each erased thing's facts of its kind, in
    every group up to the erasure's, leave the journal (its sealed segments are written again without them, each
    group kept: its number, time, who and why, and the erasure's marker), and the runs (one run written again, whose
    dictionary holds no text that only erased facts held). Otherwise an erasure waits for the next merge, the next
    open, or (on a server) [erase_within] seconds. A copy taken before (a backup, a file system's free blocks) still
    holds them. *)

val erasures : db -> int
(** The erasures recorded and not yet compacted. *)

val verify : string -> (int, error) result
(** Reads the whole journal of a closed database and checks every frame: the number of groups. *)

val notes : db -> string list
(** What the last open set aside: one note for each run file that did not check or has an earlier format (a torn
    tail cut is not noted). *)

(** {1 Internals, for the tests and tools} *)

val open_on : Disk.t -> string -> (db, error) result
(** [open_] on another disk (the simulated one). *)

val jump_next : db -> int -> unit
(** [jump_next db n]: the database's next thing number pushed to [n] (when larger), as if that many things had been
    made: a test of numbers near 2^31 without two billion things. While no write is under way; a fork's is unchanged. *)

module Bulk = Bulk
module Fulltext = Fulltext
module Lang = Lang
module Search_hook = Search_hook
module Codec = Codec
module Crc32c = Crc32c
module Disk = Disk
module El_hook = El_hook
module Expr = Expr
module Formula_hook = Formula_hook

(** XPath 3.1's regular expressions (F&O 3.1, section 5.6) matched by a Pike VM in time linear in the text whatever the
    pattern: SPARQL's REGEX and REPLACE, and the formula functions REGEXTEST, REGEXEXTRACT and REGEXREPLACE. *)
module Regex = Regex

(** UTF-8 decoding: [Utf8.at s i] is the code point at byte [i] and its length, or [(-1, 1)]. *)
module Utf8 = Utf8
module Plugin = Plugin
module Engine = Engine
module Group = Group
module Pack = Pack
module Pages = Pages
module Histogram = Histogram
module Journal = Journal
module Migrate = Migrate
module Pool = Pool
module Writers = Writers
module Query = Query
module Reason = Reason
module Resolve = Resolve
module Rules = Rules
module Rng = Rng
module Schema = Schema
module Sim_disk = Sim_disk
module Mem_disk = Mem_disk
module Snapshot = Snapshot
module Store = Store
module Value = Value
module Wal = Wal
module Zone = Zone

(** A database's clock of formulas: the day TODAY reads in its rules, and the zone and language its formulas print in
    (cepheus.Locale). *)
module Formula_clock = Formula_clock

(** The history's walks ({!at}, {!groups}, {!revert_ops}); [History.cap], the changes one call undoes or reads. *)
module History = History
