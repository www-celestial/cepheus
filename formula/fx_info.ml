(* The information functions (OpenFormula, ODF 1.3 Part 4, 6.13), those that read no sheet: the counts (COUNT,
   COUNTA, COUNTBLANK, COUNTIF, COUNTIFS), the IS functions, ERROR.TYPE, TYPE, N, VALUE, NUMBERVALUE, ROWS and COLUMNS
   (of an array), and Excel's ISOMITTED for LAMBDA's parameters. CELL, INFO, ISFORMULA, FORMULA, ISREF, SHEET, SHEETS,
   AREAS, ROW and COLUMN read a sheet, which a database has not. *)

open Fx_value

let reg ?volatile name ~min ~max impl = Fx_lib.register ?volatile name ~category:"info" ~min ~max impl

let is_number = function Val ((Int _ | Float _ | Money _ | Date _), _) -> true | _ -> false

(* an IS function: its argument any value, errors included, arrays cell by cell *)
let is name f = reg name ~min:1 ~max:1 (Strict (fun c args -> lift_any c (function [ x ] -> bool (f x) | _ -> Err e_value) args))

(* the cells of the arguments, an array's cells each, a value given alone one cell (flagged) *)
let each_cell args f = List.iter (function Arr a -> Array.iter (fun x -> f false x) a.cells | v -> f true v) args

let count _ args =
  let n = ref 0 in
  each_cell args (fun alone x ->
      match x with
      | Val ((Int _ | Float _ | Money _ | Date _), _) -> incr n
      | Val (Bool _, _) when alone -> incr n
      | Val (Text s, _) when alone && num_of_text s <> None -> incr n
      | _ -> ());
  int !n

let counta _ args =
  let n = ref 0 in
  each_cell args (fun _ x -> match x with Blank -> () | _ -> incr n);
  int !n

let countblank _ args =
  let n = ref 0 in
  each_cell args (fun _ x -> match x with Blank | Val (Text "", _) -> incr n | _ -> ());
  int !n

let error_code = function
  | "#NULL!" -> 1 | "#DIV/0!" -> 2 | "#VALUE!" -> 3 | "#REF!" -> 4 | "#NAME?" -> 5 | "#NUM!" -> 6 | "#N/A" -> 7
  | "#CALC!" -> 14 | _ -> 0

(* a text as a number, a date or a time (OpenFormula 6.3.7: "Conversion from Text to Number"): a number, a percent,
   an ISO date YYYY-MM-DD (its local midnight in the zone), a date and a time, or a time alone HH:MM[:SS] (a fraction of
   a day) *)
let value_of_text zone s =
  let s = String.trim s in
  match num_of_text s with
  | Some n -> of_num n
  | None -> (
    let time t =
      match List.map int_of_string_opt (String.split_on_char ':' t) with
      | [ Some h; Some m ] when h >= 0 && h < 24 && m >= 0 && m < 60 -> Some ((h * 3600) + (m * 60))
      | [ Some h; Some m; Some sec ] when h >= 0 && h < 24 && m >= 0 && m < 60 && sec >= 0 && sec < 60 -> Some ((h * 3600) + (m * 60) + sec)
      | _ -> None
    in
    let day d =
      match String.split_on_char '-' d with
      | [ y; m; dd ] when String.length y = 4 && String.length m = 2 && String.length dd = 2 -> (
        match int_of_string_opt y, int_of_string_opt m, int_of_string_opt dd with
        | Some y, Some m, Some dd when m >= 1 && m <= 12 && dd >= 1 && dd <= Zone.month_days y m -> Some (Zone.days_from_civil y m dd)
        | _ -> None)
      | _ -> None
    in
    let local days secs =
      let l = (days * 86400) + secs in
      date (1000 * (l - Zone.offset zone (l - Zone.offset zone l)))
    in
    match String.index_opt s ' ', String.index_opt s 'T' with
    | Some i, _ | None, Some i -> (
      match day (String.sub s 0 i), time (String.sub s (i + 1) (String.length s - i - 1)) with
      | Some d, Some t -> local d t
      | _ -> Err e_value)
    | None, None -> (
      match day s, time s with
      | Some d, _ -> local d 0
      | None, Some t -> float (float_of_int t /. 86400.)
      | None, None -> Err e_value))

let numbervalue _ = function
  | t :: rest -> (
    let s = match t with Val (Text s, _) -> s | Val ((Int _ | Float _ | Money _), _) -> "" | _ -> "\000" in
    match t with
    | Val ((Int _ | Float _ | Money _), _) -> t
    | _ when s = "\000" -> Err e_value
    | _ -> (
      let sep k d = match List.nth_opt rest k with Some (Val (Text x, _)) when x <> "" -> String.make 1 x.[0] | Some _ -> raise (E e_value) | None -> d in
      let dec = sep 0 "." and grp = sep 1 "," in
      if dec = grp then Err e_value
      else
        let b = Buffer.create (String.length s) in
        let pct = ref 0 in
        String.iter
          (fun ch ->
            let x = String.make 1 ch in
            if ch = ' ' || ch = '\t' || x = grp then ()
            else if ch = '%' then incr pct
            else if x = dec then Buffer.add_char b '.'
            else Buffer.add_char b ch)
          s;
        let body = Buffer.contents b in
        if body = "" then int 0
        else
          match float_of_string_opt body with
          | Some f when Float.is_finite f && String.for_all (fun ch -> (ch >= '0' && ch <= '9') || ch = '.' || ch = '-' || ch = '+' || ch = 'e' || ch = 'E') body ->
            float (f /. (100. ** float_of_int !pct))
          | _ -> Err e_value))
  | [] -> Err e_value

let () =
  reg "COUNT" ~min:0 ~max:Fx_lib.many (Strict count);
  reg "COUNTA" ~min:1 ~max:Fx_lib.many (Strict counta);
  reg "COUNTBLANK" ~min:1 ~max:1 (Strict countblank);
  reg "COUNTIF" ~min:2 ~max:2
    (Strict
       (fun c -> function
         | [ range; crit ] -> (
           try Fx_criteria.with_criteria c [ (range, crit) ] (fun hits -> int (Array.fold_left (fun n b -> if b then n + 1 else n) 0 hits))
           with E e -> Err e)
         | _ -> Err e_value));
  reg "COUNTIFS" ~min:2 ~max:Fx_lib.many
    (Strict
       (fun c args ->
         try Fx_criteria.with_criteria c (Fx_criteria.pairs args) (fun hits -> int (Array.fold_left (fun n b -> if b then n + 1 else n) 0 hits))
         with E e -> Err e));
  is "ISBLANK" (function Blank -> true | _ -> false);
  is "ISERR" (function Err e -> e <> e_na | _ -> false);
  is "ISERROR" (function Err _ -> true | _ -> false);
  is "ISNA" (function Err e -> e = e_na | _ -> false);
  is "ISLOGICAL" (function Val (Bool _, _) -> true | _ -> false);
  is "ISNUMBER" is_number;
  is "ISTEXT" (function Val (Text _, _) -> true | _ -> false);
  is "ISNONTEXT" (function Val (Text _, _) -> false | _ -> true);
  let parity name odd =
    reg name ~min:1 ~max:1 (Lifted (fun _ -> function [ x ] -> bool ((abs (int_of x) land 1 = 1) = odd) | _ -> Err e_value))
  in
  parity "ISEVEN" false;
  parity "ISODD" true;
  reg "ERROR.TYPE" ~min:1 ~max:1
    (Strict (fun c args -> lift_any c (function [ Err e ] -> int (error_code e) | _ -> Err e_na) args));
  reg "TYPE" ~min:1 ~max:1
    (Strict
       (fun _ -> function
         | [ x ] -> int (match x with Val ((Int _ | Float _ | Money _ | Date _), _) | Blank -> 1 | Val (Text _, _) -> 2 | Val (Bool _, _) -> 4 | Err _ -> 16 | Arr _ -> 64 | Fn _ | Val (Link _, _) -> 128)
         | _ -> Err e_value));
  reg "N" ~min:1 ~max:1
    (Strict
       (fun _ -> function
         | [ x ] -> (
           let x = match x with Arr a when Array.length a.cells > 0 -> a.cells.(0) | x -> x in
           match x with
           | Val ((Int _ | Float _ | Money _ | Date _), _) -> x
           | Val (Bool b, _) -> int (if b then 1 else 0)
           | Err e -> Err e
           | _ -> int 0)
         | _ -> Err e_value));
  reg "VALUE" ~min:1 ~max:1
    (Lifted
       (fun c -> function
         | [ (Val ((Int _ | Float _ | Money _ | Date _), _) as x) ] -> x
         | [ Val (Text s, _) ] -> value_of_text c.env.zone s
         | [ Blank ] -> int 0
         | _ -> Err e_value));
  reg "NUMBERVALUE" ~min:1 ~max:3 (Lifted numbervalue);
  reg "ROWS" ~min:1 ~max:1 (Strict (fun _ -> function [ x ] -> int (fst (shape x)) | _ -> Err e_value));
  reg "COLUMNS" ~min:1 ~max:1 (Strict (fun _ -> function [ x ] -> int (snd (shape x)) | _ -> Err e_value));
  (* whether a LAMBDA's parameter was left out of its call *)
  reg "ISOMITTED" ~min:1 ~max:1
    (Special
       (fun _ sc -> function
         | [ Expr.Name n ] -> (match lookup sc n with Some b -> bool b.omitted | None -> Err e_name)
         | _ -> bool false))
