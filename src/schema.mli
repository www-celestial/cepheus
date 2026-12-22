(** The schema: a persistent table of properties and rules, derived from the facts about schema things. A schema
    thing, in [16, 65536), is a property (its name and type) or a rule (its name and definition). *)

type prop = { name : string; typ : Value.typ; many : bool; unique : bool }

val p_name : int  (** [cepheus/name], 1 *)
val p_type : int  (** [cepheus/type], 2: [Value.code] of the type *)
val p_many : int  (** [cepheus/many], 3 *)
val p_unique : int  (** [cepheus/unique], 4 *)
val p_rule : int  (** [cepheus/rule], 5: a rule's definition, its canonical text (Rules) *)

val p_same : int
(** [cepheus/same], 6: [x cepheus/same r], derived only, says that the thing x is the same as r, the representative of
    its class of equal things (the reasoner design, section 5.10); a rule whose head gives it makes two things one. No
    write asserts it, and no group 1 declares it: a database made before it knows it all the same. *)

val p_to : int
(** [cepheus/to], 7: on a link property, the kind its values are things of (Link(to = "client")): a text, the kind's
    name. Known to every database, as [cepheus/same]; no group 1 declares it. *)

val p_delete : int
(** [cepheus/delete], 8: on a link property that names a kind, what its facts do when the thing they link to stops
    being of that kind: "refuse" (the default), "cascade" or "clear". *)

val p_within : int
(** [cepheus/within], 9: on a property p2, the property p1 it is ordered within (Date(within = "client")): a link to
    p1's property thing. The things of each value of p1 in the order of their p2 values are then an index of the runs
    (run format 10, a section [pairs]): "the 3 latest invoices of each client" reads 3 rows a client. p1 and p2
    one-valued, of one kind, p2 an inline value (an int, a date, money, a link or a bool). Known to every database, as
    [cepheus/to]; no group 1 declares it. *)

val p_search : int
(** [cepheus/search], 10: on a text property, the language its values are searched in (Text(search = "fr")): a text,
    an analyzer's name ([Lang.of_name]). The words of its values are then an index of the runs (run format 11, a
    section [search]) and of the delta (Postings): Match finds the things whose values hold words, ranked. Known to
    every database, as [cepheus/within]; no group 1 declares it. *)

val p_erase : int
(** [cepheus/erase], 11: the property of an erasure's marker ([Group.Erased]: [{ e = thing; p = cepheus/erase; v =
    Text kind }]), a change of a group that holds no fact: no fact ever has it. Known to every database, as
    [cepheus/search]; no group 1 declares it. *)

val p_keep : int
(** [cepheus/keep], 12: on a property, the days a thing of its kind is kept (Kind(..., keep = 30)): an int, 1 or more.
    A thing of a kind whose properties keep d days, made (its id given) by a group older than d days, is erased
    ([Engine.expire]). Known to every database, as [cepheus/erase]; no group 1 declares it. *)

val p_was : int
(** [cepheus/was], 13: on a property, a name it had (many): a rename (Migrate) keeps the old name here, and so does a
    retired property its last one. Such a name is the property's for ever: a declaration of it, by a program whose
    schema is older than the database's, is refused, saying what became of it (Resolve.declare). Known to every
    database, as [cepheus/keep]; no group 1 declares it. *)

val p_migration : int
val p_outside : int
(** [cepheus/migration], 14: on a property in a change of the schema, its state ({!state}), a text: "fill FROM STAMP
    HOLDER UNTIL CURSOR" on the new property of a Migrate under way, "dropped" or "migrated Q" on a retired one (with
    " left" once its sweep left the facts a link refuses to lose). Known to every database, as [cepheus/was]. *)

val first_prop : int
(** 16: the first id of a property of the application; property ids are below {!first_thing}. *)

val first_thing : int
(** 65536: the first id of an ordinary thing. *)

val today_name : string
(** ["cepheus/today"]: the day of a database's clock, the instant its local day started (a date, one value). An
    ordinary property, declared on its first use (cepheus.Locale, a rule that calls TODAY at a server): TODAY in a rule
    reads it. *)

val locale_name : string
(** ["cepheus/locale"]: the zone and language of a database's formulas, ["Europe/Paris|fr"] (a text, one value), on
    the same thing as {!today_name}: the clock. An ordinary property, declared on its first use. *)

val steps_name : string
(** ["cepheus/steps"]: the steps one evaluation of a formula may take in the database (an int, one value;
    cepheus.FormulaSteps), {!Formula_hook.default_steps} without it. An ordinary property, declared on its first use. *)

val clock_names : string list
(** What the formulas of a database read of it: {!today_name}, {!locale_name}, {!steps_name}. *)

val today_prop : prop
(** {!today_name}'s declaration. *)

val locale_prop : prop
(** {!locale_name}'s declaration. *)

val steps_prop : prop
(** {!steps_name}'s declaration. *)

val last_thing : int
(** 2,147,483,647 (2{^31} - 1): the largest thing id of a narrow database, whose runs (format 11) a binary from
    before the wide numbers reads. A group that makes a larger number makes the database wide first (Engine: its meta
    file says so, its runs are of format 12, a binary from before refuses it at its first read). *)

val room : int
(** 65,520: the numbers properties and rules share, from {!first_prop} to {!first_thing} - 1. *)

type use = { properties : int; rules : int; free : int }
(** The schema's room: the properties and rules declared, and the numbers neither holds. *)

val full_message : use -> string -> string
(** [full_message u what]: the refusal of a declaration of [what] past the last free number, starting with
    ["schema full"]: the counts, and that properties and rules share the numbers 16 to 65,535. *)

val last_wide : int
(** The largest thing id of a wide database: 2{^46} - 1 (70,368,744,177,663), the widest the reasoner holds (it keys a
    fact by its thing and property in one int); the runs, the journal and the wire hold more. A run counts the things
    it holds in the high 31 bits of a rank word: a run holds at most 2{^31} - 1 things, whatever their numbers. *)

type t

val initial : t
(** The five system properties. *)

val find : t -> int -> prop option
val by_name : t -> string -> int option
val is_system : int -> bool
val is_prop_space : int -> bool
val count : t -> int
(** One more than the largest property id the table can hold. *)

val set : t -> int -> prop option -> t
val facts : int -> prop -> (int * int * Value.t) list
(** The facts that declare a property. *)

val rules : t -> (int * (string * string)) list
(** The rules: (rule thing, (name, definition)), by thing. *)

val has_rules : t -> bool
val rule : t -> int -> (string * string) option
val rule_by_name : t -> string -> int option

val set_rule : t -> int -> (string * string) option -> t

val rules_key : t -> int
(** A number that changes whenever the rules change (0: no rule ever): what a compiled rule set is cached by. *)

val system : prop option array

(** {1 Links that name a kind}

    A property's kind is its name before its first '/' ([client/City] is of the kind client). A thing is of a kind
    while it has a fact of one of the kind's properties that a write asserted. *)

type on_delete = Refuse | Cascade | Clear

type link = { kind : string; on_delete : on_delete }

val on_delete_name : on_delete -> string
val on_delete_of : string -> on_delete option
val kind_of : string -> string

val link : t -> int -> link option
(** The kind a link property names, if one. *)

val has_links : t -> bool
val links : t -> (int * link) list
val set_link : t -> int -> link option -> t

(** {1 Pairs: an index of two properties} *)

val within : t -> int -> int option
(** [within s p2]: the p1 that p2 is declared within, if one. *)

val has_pairs : t -> bool
val pairs : t -> (int * int) list
(** The declared pairs, (p2, p1), by p2. *)

val iter_pairs : t -> (int -> int -> unit) -> unit
(** [f p2 p1] for each declared pair, by p2. *)

val paired : t -> int -> bool
(** Is the property the p1 or the p2 of a declared pair: one test of a byte (a database with none: a length). *)

val set_within : t -> int -> int option -> t

(** {1 Search: a text property's index of words} *)

val search : t -> int -> Lang.lang option
(** [search s p]: the analyzer of p's index, if p is searchable. *)

val has_search : t -> bool
val searches : t -> (int * Lang.lang) list
val searched : t -> int -> bool
(** Is the property searchable: one test of a byte. *)

val set_search : t -> int -> Lang.lang option -> t

(** {1 Changes under way (Migrate)} *)

type state =
  | Live
  | Fill of { from : int; stamp : int }
      (** filled from the property [from] (a Migrate under way); [stamp], a property of the database's, marks each
          thing whose [from] changed since it was converted (the writer sets it to the group's number) *)
  | Retired of int option
      (** dropped (None), or the old property of a Migrate, whose name and values the property given took: it takes no
          new value, and its facts are retracted by the sweep *)

val state_of_text : string -> state option
(** The state a [cepheus/migration] text says; None for a text that is none. *)

val cursor_of_text : string -> int
(** The CURSOR of a fill's text: the last thing converted (0 or more); -1 once all were, the things with a stamp being
    converted again; -2 once a Migrate into another property has switched, its source's values, converted, being
    retracted, and those written since moved; -3 a Migrate into a property that holds values already: every value of
    the source moved, none of the property's retracted. *)

val state : t -> int -> state
val set_state : t -> int -> state -> t
val has_fills : t -> bool

val fill_of : t -> int -> (int * int) option
(** [fill_of s p]: the fill whose source is p, as (its new property, its stamp). *)

val fills : t -> (int * (int * int)) list

val fills_list : t -> (int * state) list
(** The properties being filled, with their states. *)

val retired : t -> int -> bool
(** One test of a byte. *)

val is_stamp : t -> int -> bool
(** Is the property a fill's stamp: of no kind (its facts make no thing of one). *)

val retired_message : t -> int -> string
(** What a program that names a retired property is told: what became of it, and that its schema is older than the
    database's. *)

val older : string

val sweep_why : string
(** "cepheus: sweep": the why of the sweep's groups (Migrate.sweep), the only groups that retract the facts of a
    retired property, and that hold nothing else. *)

val a_typ : bool -> Value.typ -> string
(** "an int", "a text", "many values of a date": a type in a message. *)
val retired_name : string -> string
(** The name a retired property had (its own is "N~id"). *)

val has_retired : t -> bool
val retireds : t -> (int * int option) list

type index = private {
  pkind : int array;  (** by property id: its kind's number, -1 for no property *)
  named : Bytes.t;  (** by property id: 1 when some link names its kind *)
  pto : int array;  (** by property id: the number of the kind its link names, -1 none *)
  kinds : string array;  (** by kind number: its name *)
  kind_ids : (string, int) Hashtbl.t;
  members : int array array;  (** by kind number: its properties *)
  linkers : (int * on_delete) array array;  (** by kind number: the link properties that name it *)
}

val index : t -> index
(** Made once a schema value, at its first use. *)

val kind_id : index -> string -> int
(** -1 for a kind with no property and no link naming it. *)

val named : index -> int -> bool
