(* The function library: each function by its canonical name (OpenFormula's English upper case, or an operator), its
   category, how many arguments it takes and whether it is volatile, and how it is called:
   - Special: it evaluates its own arguments (IF, LET, AND...: the branch not taken is never evaluated);
   - Strict: its arguments evaluated, arrays as they are (SUM, MEDIAN...), every cell of them charged by the evaluator;
   - Own: as Strict, but the function charges the cells it reads itself: those that need not read their arrays whole
     (INDEX, ROWS, a lookup that stops at its match), that lift over them (ISERROR) or build what they read (TAKE);
   - Lifted: on scalars, arrays broadcast cell by cell as Excel does, the leftmost error of a cell's arguments its
     value (the operators, most of maths and text). *)

open Fx_value

type impl =
  | Special of (ctx -> scope -> Expr.t list -> v)
  | Strict of (ctx -> v list -> v)
  | Own of (ctx -> v list -> v)
  | Lifted of (ctx -> v list -> v)

(* "as many as given": Excel's 255 *)
let many = 255

let table : (string, Formula_hook.entry * impl) Hashtbl.t = Hashtbl.create 512

let register ?(volatile = false) name ~category ~min ~max impl =
  Hashtbl.replace table name ({ Formula_hook.name; category; min_args = min; max_args = max; volatile }, impl)

(* a function by its name, without case *)
let find name = match Hashtbl.find_opt table name with Some x -> Some x | None -> Hashtbl.find_opt table (String.uppercase_ascii name)

let catalog () = List.sort (fun (a : Formula_hook.entry) b -> compare a.name b.name) (Hashtbl.fold (fun _ (e, _) l -> e :: l) table [])
