(* The logical functions (OpenFormula, ODF 1.3 Part 4, 6.15) beside those of the language's core (IF, IFS, SWITCH,
   AND, OR, LET: Fx_eval): TRUE, FALSE, NOT, XOR, IFERROR and IFNA. *)

open Fx_value

let reg name ~min ~max impl = Fx_lib.register name ~category:"logic" ~min ~max impl

(* XOR: true when an odd number of its logicals are true; in an array texts and blanks are left out *)
let xor_ _ args =
  let n = ref 0 and seen = ref false in
  let one v = seen := true; if to_bool v then incr n in
  match
    List.iter
      (function
        | Arr a -> Array.iter (function Err e -> raise (E e) | Val (Text _, _) | Blank -> () | x -> one x) a.cells
        | Blank -> ()
        | v -> one v)
      args
  with
  | () -> if !seen then bool (!n land 1 = 1) else Err e_value
  | exception E e -> Err e

let () =
  reg "TRUE" ~min:0 ~max:0 (Strict (fun _ _ -> bool true));
  reg "FALSE" ~min:0 ~max:0 (Strict (fun _ _ -> bool false));
  reg "NOT" ~min:1 ~max:1 (Lifted (fun _ -> function [ x ] -> bool (not (to_bool x)) | _ -> Err e_value));
  reg "XOR" ~min:1 ~max:Fx_lib.many (Strict xor_);
  (* the value, or the alternative where it is an error (any error; IFNA: #N/A alone), cell by cell *)
  reg "IFERROR" ~min:2 ~max:2
    (Strict (fun c args -> lift_any c (function [ Err _; alt ] -> alt | [ v; _ ] -> v | _ -> Err e_value) args));
  reg "IFNA" ~min:2 ~max:2
    (Strict (fun c args -> lift_any c (function [ Err e; alt ] when e = e_na -> alt | [ v; _ ] -> v | _ -> Err e_value) args))
