(* The formula language's library (docs/book/formulas.md): the plugin cepheus_formula.cmxs that the core maps at the
   first formula (src/formula_hook.ml). A program that links this library has it from its start. *)

module Fx_value = Fx_value
module Fx_lib = Fx_lib
module Fx_eval = Fx_eval
module Fx_collate = Fx_collate

let impl = { Formula_hook.check = Fx_eval.check; eval = Fx_eval.eval_env; eval_over = Fx_eval.eval_over; catalog = Fx_lib.catalog }

(** Installs the library in the core (done when this library starts). *)
let install () = Formula_hook.install impl

let () = install ()
