(* Criteria, as COUNTIF, SUMIF, COUNTIFS and their kin read them (OpenFormula, ODF 1.3 Part 4, 6.13.12 COUNTIF and
   6.16.62 SUMIF; Microsoft's documentation of COUNTIFS, semantics only):
   - a number or a logical given as it is matches the cells equal to it (a text cell that reads as that number too);
   - a text is an optional comparator (= <> < <= > >=) then an operand: a number compares with the numbers, TRUE or
     FALSE with the logicals, an error code with the errors, any other text with the texts, without case; with = and
     <> a text takes Excel's wildcards: * any run of characters, ? one character, ~ the next character as it is;
   - an empty text, or "=" alone, matches the blank cells and the empty texts; "<>" alone every cell not blank;
   - a blank criterion is 0, as Excel reads an empty criterion cell.
   "<>x" matches every cell that is not x: blanks, texts and numbers alike. *)

open Fx_value

type op = Eq | Ne | Lt | Le | Gt | Ge

type t =
  | Num of op * num
  | Logical of op * bool
  | Code of op * string
  | Txt of op * string  (** an ordering of texts, the operand folded *)
  | Wild of bool * tok array  (** = (false) or <> (true) a pattern *)
  | Empty  (** blank or "" *)
  | Filled  (** not blank *)

and tok = Star | One | Ch of string

let errors = [ e_null; e_div0; e_value; e_ref; e_name; e_num; e_na; e_calc ]

let test op r = match op with Eq -> r = 0 | Ne -> r <> 0 | Lt -> r < 0 | Le -> r <= 0 | Gt -> r > 0 | Ge -> r >= 0

let pattern s =
  let cs = chars (fold s) in
  let n = Array.length cs in
  let l = ref [] in
  let i = ref 0 in
  while !i < n do
    (match cs.(!i) with
     | "~" when !i + 1 < n -> incr i; l := Ch cs.(!i) :: !l
     | "*" -> l := Star :: !l
     | "?" -> l := One :: !l
     | c -> l := Ch c :: !l);
    incr i
  done;
  Array.of_list (List.rev !l)

(* the pattern against a text's characters: the usual two pointers, back to the last star on a mismatch (time at most
   the product of the lengths) *)
let wild p s =
  let t = chars (fold s) in
  let n = Array.length t and m = Array.length p in
  let i = ref 0 and j = ref 0 and star = ref (-1) and mark = ref 0 in
  let ok = ref true in
  while !ok && !i < n do
    if !j < m && (match p.(!j) with One -> true | Ch c -> c = t.(!i) | Star -> false) then (incr i; incr j)
    else if !j < m && p.(!j) = Star then (star := !j; mark := !i; incr j)
    else if !star >= 0 then (j := !star + 1; incr mark; i := !mark)
    else ok := false
  done;
  if !ok then (while !j < m && p.(!j) = Star do incr j done; !j = m) else false

let of_text s =
  let n = String.length s in
  let op, rest =
    if n >= 2 && String.sub s 0 2 = "<=" then Le, String.sub s 2 (n - 2)
    else if n >= 2 && String.sub s 0 2 = ">=" then Ge, String.sub s 2 (n - 2)
    else if n >= 2 && String.sub s 0 2 = "<>" then Ne, String.sub s 2 (n - 2)
    else if n >= 1 && s.[0] = '<' then Lt, String.sub s 1 (n - 1)
    else if n >= 1 && s.[0] = '>' then Gt, String.sub s 1 (n - 1)
    else if n >= 1 && s.[0] = '=' then Eq, String.sub s 1 (n - 1)
    else Eq, s
  in
  if rest = "" then (match op with Eq -> Empty | Ne -> Filled | _ -> Txt (op, ""))
  else
    match num_of_text rest with
    | Some x -> Num (op, x)
    | None -> (
      let u = String.uppercase_ascii (String.trim rest) in
      match u with
      | "TRUE" -> Logical (op, true)
      | "FALSE" -> Logical (op, false)
      | _ when List.mem u errors -> Code (op, u)
      | _ -> (match op with Eq -> Wild (false, pattern rest) | Ne -> Wild (true, pattern rest) | _ -> Txt (op, fold rest)))

(** The criterion a value gives. *)
let of_value = function
  | Err e -> raise (E e)
  | Blank -> Num (Eq, I 0)
  | Val ((Int _ | Float _ | Money _ | Date _), _) as v -> Num (Eq, to_num v)
  | Val (Bool b, _) -> Logical (Eq, b)
  | Val (Text s, _) -> of_text s
  | Val (Link _, _) | Arr _ | Fn _ -> raise (E e_value)

(** Whether a cell meets a criterion. *)
let matches cr cell =
  match cr, cell with
  | Empty, (Blank | Val (Text "", _)) -> true
  | Empty, _ -> false
  | Filled, Blank -> false
  | Filled, _ -> true
  | Num (op, x), Val ((Int _ | Float _ | Money _ | Date _), _) -> test op (compare_num (to_num cell) x)
  | Num (Eq, x), Val (Text s, _) -> (match num_of_text s with Some y -> compare_num y x = 0 | None -> false)
  | Num (Ne, x), Val (Text s, _) -> (match num_of_text s with Some y -> compare_num y x <> 0 | None -> true)
  | Num (Ne, _), _ -> true
  | Num _, _ -> false
  | Logical (op, b), Val (Bool x, _) -> test op (compare x b)
  | Logical (Ne, _), _ -> true
  | Logical _, _ -> false
  | Code (op, e), Err x -> test op (compare x e)
  | Code (Ne, _), _ -> true
  | Code _, _ -> false
  | Txt (op, t), Val (Text s, _) -> test op (compare (fold s) t)
  | Txt _, _ -> false
  | Wild (neg, p), Val (Text s, _) -> wild p s <> neg
  | Wild (neg, _), _ -> neg

(* ---- the functions that take ranges and criteria ---- *)

(* the cells of ranges that must have the same shape as the first; #VALUE! otherwise *)
let same_shape first others =
  let r, k = shape first in
  List.iter (fun v -> if shape v <> (r, k) then raise (E e_value)) others

(* [f] of a criterion; a criterion array gives an array of the same shape, one result a criterion *)
let each c crit f =
  match crit with
  | Arr a -> make c a.rows a.cols (Array.map (fun x -> try f (of_value x) with E e -> Err e) a.cells)
  | v -> (try f (of_value v) with E e -> Err e)

(* a cell's test charged: a step and its text's bytes; a pattern's, its text times the pattern (the two pointers'
   bound) *)
let charge c cr x =
  match cr, x with
  | Wild (_, p), Val (Text s, _) -> work c (1. +. (float_of_int (String.length s) *. float_of_int (Array.length p + 1) /. 64.))
  | _ -> read c x

(* the positions of the cells that meet every (range, criterion) pair *)
let hits c pairs =
  match pairs with
  | [] -> [||]
  | (first, _) :: _ ->
    same_shape first (List.map fst pairs);
    let n = Array.length (cells_of first) in
    let ok = Array.make n true in
    List.iter
      (fun (range, cr) ->
        let cs = cells_of range in
        Array.iteri (fun i x -> if ok.(i) then (charge c cr x; if not (matches cr x) then ok.(i) <- false)) cs)
      pairs;
    ok

(* range, criterion pairs from a list of arguments; #VALUE! when they do not pair up *)
let rec pairs = function
  | r :: c :: rest -> (r, c) :: pairs rest
  | [] -> []
  | [ _ ] -> raise (E e_value)

(* the pairs' criteria, each an array or a value: only the first criterion may be an array (Excel lifts over it) *)
let with_criteria c ps f =
  match ps with
  | [] -> raise (E e_value)
  | (r0, c0) :: rest ->
    let rest = List.map (fun (r, x) -> r, of_value x) rest in
    each c c0 (fun cr0 -> f (hits c ((r0, cr0) :: rest)))
