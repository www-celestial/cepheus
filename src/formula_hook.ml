(* The formula language's place in the core. Its function library and evaluator (the library cepheus_formula, in
   formula/) are a plugin, loaded at their first use the one way every plugin of Cepheus comes (Plugin.ensure, as
   El_hook's reasoner): a program that never evaluates a formula maps none of its code. A program that links
   cepheus_formula itself (its tests) has it installed when it starts.

   An expression (Expr) is evaluated in an environment: the values of its variables (a rule's or a question's row),
   the day TODAY reads, the zone of calendar days and the language of names. Its outcome is a value and its type, the
   values of an array (row by row), blank, or an error code of OpenFormula (ODF 1.3 Part 4, section 5.13):
   #NULL! #DIV/0! #VALUE! #REF! #NAME? #NUM! #N/A #CALC!. An error is a value of the language, never an exception. *)

type outcome =
  | Value of Value.t * Value.typ
  | Values of (Value.t * Value.typ) list  (** an array's cells, row by row, the blank ones left out *)
  | Blank
  | Error of string  (** "#DIV/0!" ... *)

type env = {
  var : int -> (Value.t * Value.typ) option;  (** variable i's value; None: blank *)
  today : int option;  (** TODAY's day, its local midnight in milliseconds since 1970; None: TODAY is #N/A *)
  zone : Zone.t;  (** the zone of calendar days *)
  language : string;  (** "en" or "fr": names of days and months, separators *)
}

(** A function of the library. [max_args] is 255 for "as many as given". *)
type entry = { name : string; category : string; min_args : int; max_args : int; volatile : bool }

(** The steps one evaluation may take (the cost model: Fx_value, formula/): 1,000,000 by default, at most 3 s of one
    processor, under 1 s for most formulas; a database sets its own (cepheus.FormulaSteps, Formula_clock.steps), up to
    10,000,000: at most 30 s, and some 600 MB of cells. *)
let default_steps = 1_000_000
let max_steps = 10_000_000

(* what the plugin gives the core *)
type impl = {
  check : Expr.t -> (unit, string) result;
  eval : steps:int -> env -> Expr.t -> outcome;
  eval_over : steps:int -> env -> (Value.t * Value.typ) option array -> Expr.t -> outcome;
  catalog : unit -> entry list;
}

(** The system clock in milliseconds since 1970, for NOW (read through the core, so that the plugin binds to nothing
    but the core). *)
let now_ms () = int_of_float (Unix.gettimeofday () *. 1000.)

let impl : impl option Atomic.t = Atomic.make None
let install i = Atomic.set impl (Some i)

(* an expression the library could not evaluate: its plugin missing or refused *)
exception Refused of string

let name = "cepheus_formula"

let load_seconds = ref 0.

let refusal e = "formulas need the plugin " ^ name ^ ", which did not load: " ^ e

(* the library, its plugin loaded at the first call (once, whatever domain or thread asks: Plugin.ensure) *)
let get () =
  match Atomic.get impl with
  | Some i -> i
  | None -> (
    match Plugin.ensure name with
    | Ok (), s -> (
      load_seconds := s;
      match Atomic.get impl with Some i -> i | None -> raise (Refused (refusal "it loaded but gave no library")))
    | Error Plugin.Not_carried, _ ->
      raise
        (Refused
           (refusal
              "this program does not carry it (the cepheus command does; an OCaml program links the library cepheus_plugins to carry it, or cepheus_formula)"))
    | Error e, _ -> raise (Refused (refusal (Plugin.message e))))

(** Whether an expression names only known functions, each with a number of arguments it takes, and LET, LAMBDA
    and their names in their places. *)
let check e = (get ()).check e

(** The outcome of an expression in an environment. Past [steps] (1,000,000), 1,000,000 cells of an array or a depth of
    256 the outcome is #CALC!; a text past 32,767 bytes is #VALUE!. *)
let eval ?(steps = default_steps) env e = (get ()).eval ~steps env e

(** The outcome of a function (an expression whose value is one, as LAMBDA's) applied to a column array of values
    (None: a blank cell): a group's values, for an Over head. *)
let eval_over ?(steps = default_steps) env cells e = (get ()).eval_over ~steps env cells e

(** Every function of the library. *)
let catalog () = (get ()).catalog ()
