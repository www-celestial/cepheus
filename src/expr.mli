(** An expression of the formula language (OpenFormula, ODF 1.3 Part 4, with Excel's LET and LAMBDA), as rules and
    questions hold it: one canonical S-expression text.

    {v
    (NAME arg ...)          a call: an operator (+ - * / ^ & = <> < <= > >= NEG %) or a function
    ((LAMBDA (y) ...) 5)    a call of an expression; (|| f arg ...) when its head is a name
    (LAMBDA (x y) body)     a function
    ?3                      variable 3 of the rule or question
    "text"                  a text (a double quote or a backslash escaped by a backslash)
    i12 f1.5 m2:1050 d<ms> #t #f @42   Int, Float, Money (scale:minor units), Date, Bools, Link
    _                       blank
    x |odd name|            a name of LET or LAMBDA
    v} *)

type t =
  | Lit of Value.t * Value.typ
  | Blank
  | Var of int
  | Name of string
  | Call of string * t list  (** a function or operator by name; [""]: the first argument is the function *)
  | Lambda of string list * t

val text : t -> string
(** The canonical text: [of_text (text e) = Ok e]. *)

val of_text : string -> (t, string) result
(** The expression of a text. An Error names the byte offset where reading stopped ("offset 5: ..."). *)

val vars : t -> int list
(** The variables an expression reads, ascending, each once. *)

val first_call : (string -> bool) -> t -> string option
(** [first_call is e]: the first function [e] calls, by its name in upper case, that [is] takes: a call's name, or a
    name that no enclosing LET or LAMBDA binds (a function passed by its name). *)
