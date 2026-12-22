(* The lookup functions (OpenFormula, ODF 1.3 Part 4, 6.14) that read no sheet (ADDRESS, CHOOSE, HLOOKUP, INDEX,
   LOOKUP, MATCH, VLOOKUP; GETPIVOTDATA, INDIRECT, MULTIPLE.OPERATIONS and OFFSET read one), TRANSPOSE (6.5), and
   Excel's dynamic arrays (Microsoft's pages, semantics only): XLOOKUP, XMATCH, FILTER, SORT, SORTBY, UNIQUE,
   CHOOSECOLS, CHOOSEROWS, TAKE, DROP, VSTACK, HSTACK, TOCOL, TOROW, WRAPCOLS, WRAPROWS and EXPAND (category
   "lookup"); SEQUENCE and RANDARRAY ("math"); MAP, REDUCE, SCAN, BYROW, BYCOL and MAKEARRAY, which call a LAMBDA
   ("logic").

   Values compare as OpenFormula's operators do (numbers, then texts without case, then logicals); an exact match of a
   text may hold Excel's wildcards (the star, the question mark, the tilde) in MATCH 0, VLOOKUP and HLOOKUP FALSE and
   XLOOKUP's match mode 2. SORT is stable, UNIQUE keeps the first occurrence's order, a FILTER that keeps nothing is
   #CALC!. *)

open Fx_value

let reg ?volatile ?(category = "lookup") name ~min ~max impl = Fx_lib.register ?volatile name ~category ~min ~max impl
let strict ?volatile ?category name ~min ~max f = reg ?volatile ?category name ~min ~max (Strict (fun c args -> try f c args with E e -> Err e))

(* a function that charges the cells it reads itself (Fx_lib.Own) *)
let own ?volatile ?category name ~min ~max f = reg ?volatile ?category name ~min ~max (Own (fun c args -> try f c args with E e -> Err e))

let arg_opt args i = match List.nth_opt args i with Some Blank | None -> None | v -> v
let int_arg args i default = match arg_opt args i with Some v -> int_of v | None -> default

let as_arr = function Arr a -> a | v -> { rows = 1; cols = 1; cells = [| v |] }
let at (a : arr) r k = a.cells.((r * a.cols) + k)

(* a value as one of the result's cells: an array inside an array is #CALC! *)
let cell_of = function Arr _ | Fn _ -> Err e_calc | v -> v

(* the cells of a row or a column, and whether it is a row; #VALUE! for a table *)
let vector v =
  let a = as_arr v in
  if a.rows = 1 then a.cells, true else if a.cols = 1 then a.cells, false else raise (E e_value)

(* ---- matching ---- *)

(* the order of two cells of a kind (None when their kinds differ, as a lookup skips them) *)
let order c (a : probe) (b : probe) =
  match a.cell, b.cell with
  | (Err _ | Blank | Arr _ | Fn _), _ | _, (Err _ | Blank | Arr _ | Fn _) -> None
  | x, y -> if rank x <> rank y then None else Some (compare_probes c a b)

let wild_of c v =
  texts c [ v ];
  match v with
  | Val (Text s, _) when String.exists (fun ch -> ch = '*' || ch = '?' || ch = '~') s -> Some (Fx_criteria.pattern c s)
  | _ -> None

(* the cells a lookup reads: how many, and the k-th; no copy of a table's column is made for each value looked up *)
type keys = int * (int -> v)

let keys_of cells : keys = Array.length cells, Array.get cells

(* the position of the value in cells, by mode: 0 exact, -1 exact or the next smaller, 1 exact or the next larger, 2
   exact with wildcards; from the first or from the last. Each cell read is a step, and its comparison charged (the
   value looked up is a probe: its text is collated once). *)
let find c ((n, get) : keys) x ~mode ~from_last =
  let idx k = if from_last then n - 1 - k else k in
  let pat = if mode = 2 then wild_of c x else None in
  let x = probe x in
  let equals v =
    match pat, v with
    | Some p, Val (Text s, _) -> Fx_criteria.charge_wild c p s; Fx_criteria.wild p s
    | Some _, _ -> false
    | None, _ -> order c (probe v) x = Some 0
  in
  let exact = ref None in
  let k = ref 0 in
  while !exact = None && !k < n do
    let i = idx !k in
    step c;
    if equals (get i) then exact := Some i;
    incr k
  done;
  match !exact with
  | Some i -> Some i
  | None when mode = 0 || mode = 2 -> None
  | None ->
    let best = ref None in
    for k = 0 to n - 1 do
      let i = idx k in
      step c;
      let v = probe (get i) in
      match order c v x with
      | Some r when (mode = -1 && r < 0) || (mode = 1 && r > 0) -> (
        match !best with
        | None -> best := Some (i, v)
        | Some (_, w) -> (match order c v w with Some r' when (mode = -1 && r' > 0) || (mode = 1 && r' < 0) -> best := Some (i, v) | _ -> ()))
      | _ -> ()
    done;
    Option.map fst !best

(* the approximate match of sorted cells (MATCH 1 and -1, VLOOKUP and HLOOKUP TRUE, LOOKUP): the last cell not past
   the value, scanning until one is past it *)
let approximate c ((n, get) : keys) x ~descending =
  let x = probe x in
  let last = ref None and stop = ref false and i = ref 0 in
  while (not !stop) && !i < n do
    step c;
    (match order c (probe (get !i)) x with
     | Some r -> if (if descending then r >= 0 else r <= 0) then last := Some !i else stop := true
     | None -> ());
    incr i
  done;
  !last

let xmatch_mode v = match v with None -> 0 | Some v -> (match int_of v with (0 | -1 | 1 | 2) as m -> m | _ -> raise (E e_value))
let search_mode v = match v with None -> 1 | Some v -> (match int_of v with (1 | -1 | 2 | -2) as m -> m | _ -> raise (E e_value))

(* ---- sorting ---- *)

(* a total order for SORT: numbers, texts, logicals, errors; blanks last *)
let sort_rank = function Val ((Int _ | Float _ | Money _ | Date _), _) -> 0 | Val (Text _, _) -> 1 | Val (Bool _, _) -> 2 | Err _ -> 3 | _ -> 4

let sort_cmp c (a : probe) (b : probe) =
  let ra = sort_rank a.cell and rb = sort_rank b.cell in
  if ra <> rb then compare ra rb
  else match a.cell, b.cell with Err _, Err _ -> 0 | Blank, _ -> 0 | _ -> (try compare_probes c a b with E _ -> 0)

(* the rows (or columns) of an array, as arrays of cells *)
let lines (a : arr) ~by_col = if by_col then Array.init a.cols (fun k -> Array.init a.rows (fun r -> at a r k)) else Array.init a.rows (fun r -> Array.sub a.cells (r * a.cols) a.cols)

let of_lines c ls ~by_col ~width =
  let n = Array.length ls in
  if by_col then build c width n (fun r k -> ls.(k).(r)) else build c n width (fun r k -> ls.(r).(k))

(* sorted by keys: a comparison is a step, and its texts' (each cell's text collated once at most) *)
let sort_lines c ls keys =
  let n = Array.length ls in
  steps c (n * List.length keys);
  let columns = List.map (fun (key, desc) -> Array.map (fun l -> probe (key l)) ls, desc) keys in
  let cmp i j =
    let rec go = function
      | [] -> 0
      | (col, desc) :: rest -> (
        step c;
        let a = col.(i) and b = col.(j) in
        let r = sort_cmp c a b in
        let r = if desc && sort_rank a.cell < 4 && sort_rank b.cell < 4 then -r else r in
        match r with 0 -> go rest | r -> r)
    in
    go columns
  in
  let places = Array.init n Fun.id in
  Array.stable_sort cmp places;
  Array.map (fun i -> ls.(i)) places

(* ---- LAMBDA's helpers ---- *)

let apply c f args = match f with Fn _ -> Fx_eval.apply c f args | Err e -> Err e | _ -> Err e_value
let fn_last args = match List.rev args with f :: rest -> f, List.rev rest | [] -> raise (E e_value)

let () =
  (* ---- OpenFormula's lookups ---- *)
  own "ADDRESS" ~min:2 ~max:5 (fun c args ->
      let row = int_of (List.hd args) and col = int_of (List.nth args 1) in
      let abs_ = int_arg args 2 1 in
      let a1 = match arg_opt args 3 with Some v -> to_bool v | None -> true in
      if row < 1 || col < 1 || abs_ < 1 || abs_ > 4 then raise (E e_value);
      let letters k = let rec go k acc = if k = 0 then acc else go ((k - 1) / 26) (String.make 1 (Char.chr (65 + ((k - 1) mod 26))) ^ acc) in go k "" in
      let abs_row = abs_ = 1 || abs_ = 2 and abs_col = abs_ = 1 || abs_ = 3 in
      let r =
        if a1 then (if abs_col then "$" else "") ^ letters col ^ (if abs_row then "$" else "") ^ string_of_int row
        else (if abs_row then "R" ^ string_of_int row else "R[" ^ string_of_int row ^ "]") ^ if abs_col then "C" ^ string_of_int col else "C[" ^ string_of_int col ^ "]"
      in
      match arg_opt args 4 with
      | None -> text r
      | Some s ->
        let s = to_text c.env.zone s in
        let plain = s <> "" && String.for_all (fun ch -> (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch = '_') s in
        let s = if plain then s else "'" ^ String.concat "''" (String.split_on_char '\'' s) ^ "'" in
        text (s ^ (if a1 then "." else "!") ^ r));
  reg "CHOOSE" ~min:2 ~max:Fx_lib.many
    (Special
       (fun c sc -> function
         | i :: values -> (
           let n = List.length values in
           let pick k = if k < 1 || k > n then Err e_value else c.eval c sc (List.nth values (k - 1)) in
           match c.eval c sc i with
           | Err e -> Err e
           | Arr a ->
             steps c (Array.length a.cells);
             let vs = List.map (c.eval c sc) values in
             lift c (function [ k ] -> let k = int_of k in if k < 1 || k > n then Err e_value else cell_of (List.nth vs (k - 1)) | _ -> Err e_value) [ Arr a ]
           | v -> (match whole_of c v with k -> pick k | exception E e -> Err e))
         | [] -> Err e_value));
  let table_lookup name ~vertical =
    own name ~min:3 ~max:4 (fun c args ->
        let t = as_arr (List.nth args 1) in
        let approx = match arg_opt args 3 with Some v -> to_bool v | None -> true in
        lift c
          (function
            | [ x; k ] ->
              let k = int_of k in
              let keys = if vertical then t.rows, fun r -> at t r 0 else t.cols, fun j -> at t 0 j in
              if k < 1 then Err e_value
              else if k > (if vertical then t.cols else t.rows) then Err e_ref
              else (
                match if approx then approximate c keys x ~descending:false else find c keys x ~mode:2 ~from_last:false with
                | Some i -> if vertical then at t i (k - 1) else at t (k - 1) i
                | None -> Err e_na)
            | _ -> Err e_value)
          [ List.hd args; List.nth args 2 ])
  in
  table_lookup "VLOOKUP" ~vertical:true;
  table_lookup "HLOOKUP" ~vertical:false;
  own "INDEX" ~min:1 ~max:4 (fun c args ->
      let a = as_arr (List.hd args) in
      let r = int_arg args 1 0 and k = int_arg args 2 0 in
      if int_arg args 3 1 <> 1 then raise (E e_ref);
      let r, k = if (a.rows = 1 && arg_opt args 2 = None) then 1, r else r, k in
      let r, k = if a.cols = 1 && k = 0 && arg_opt args 2 = None then r, 1 else r, k in
      if r < 0 || k < 0 || r > a.rows || k > a.cols then Err e_ref
      else if r = 0 && k = 0 then Arr a
      else if r = 0 then build c a.rows 1 (fun i _ -> at a i (k - 1))
      else if k = 0 then build c 1 a.cols (fun _ j -> at a (r - 1) j)
      else at a (r - 1) (k - 1));
  own "LOOKUP" ~min:2 ~max:3 (fun c args ->
      let s = as_arr (List.nth args 1) in
      let keys, (results, result) =
        match arg_opt args 2 with
        | Some r -> keys_of (fst (vector (Arr s))), keys_of (fst (vector r))
        | None ->
          if s.cols > s.rows then (s.cols, fun j -> at s 0 j), (s.cols, fun j -> at s (s.rows - 1) j)
          else (s.rows, fun i -> at s i 0), (s.rows, fun i -> at s i (s.cols - 1))
      in
      lift c
        (function
          | [ x ] -> (match approximate c keys x ~descending:false with Some i when i < results -> result i | Some _ -> Err e_na | None -> Err e_na)
          | _ -> Err e_value)
        [ List.hd args ]);
  own "MATCH" ~min:2 ~max:3 (fun c args ->
      let cells = keys_of (fst (vector (List.nth args 1))) in
      let t = match arg_opt args 2 with Some v -> (let f = fnum v in if f > 0. then 1 else if f < 0. then -1 else 0) | None -> 1 in
      lift c
        (function
          | [ x ] -> (
            match if t = 0 then find c cells x ~mode:2 ~from_last:false else approximate c cells x ~descending:(t < 0) with
            | Some i -> int (i + 1)
            | None -> Err e_na)
          | _ -> Err e_value)
        [ List.hd args ]);
  own "TRANSPOSE" ~min:1 ~max:1 (fun c -> function [ v ] -> let a = as_arr v in build c a.cols a.rows (fun r k -> at a k r) | _ -> Err e_value);
  (* ---- XLOOKUP and XMATCH ---- *)
  own "XLOOKUP" ~min:3 ~max:6 (fun c args ->
      let keys, is_row = vector (List.nth args 1) in
      let ret = as_arr (List.nth args 2) in
      let n = Array.length keys in
      if (is_row && ret.cols <> n) || ((not is_row) && ret.rows <> n) then raise (E e_value);
      let mode = xmatch_mode (arg_opt args 4) and sm = search_mode (arg_opt args 5) in
      let not_found = match List.nth_opt args 3 with Some Blank | None -> None | Some v -> Some v in
      let one x =
        match find c (keys_of keys) x ~mode ~from_last:(sm = -1) with
        | Some i ->
          if is_row then (if ret.rows = 1 then at ret 0 i else build c ret.rows 1 (fun r _ -> at ret r i))
          else if ret.cols = 1 then at ret i 0
          else build c 1 ret.cols (fun _ k -> at ret i k)
        | None -> (match not_found with Some v -> v | None -> Err e_na)
      in
      match List.hd args with
      | Arr a -> make c a.rows a.cols (Array.map (fun x -> cell_of (try one x with E e -> Err e)) a.cells)
      | x -> one x);
  own "XMATCH" ~min:2 ~max:4 (fun c args ->
      let keys = keys_of (fst (vector (List.nth args 1))) in
      let mode = xmatch_mode (arg_opt args 2) and sm = search_mode (arg_opt args 3) in
      lift c (function [ x ] -> (match find c keys x ~mode ~from_last:(sm = -1) with Some i -> int (i + 1) | None -> Err e_na) | _ -> Err e_value) [ List.hd args ]);
  (* ---- dynamic arrays ---- *)
  strict "FILTER" ~min:2 ~max:3 (fun c args ->
      let a = as_arr (List.hd args) in
      let inc = as_arr (List.nth args 1) in
      let keep x = match x with Err e -> raise (E e) | Blank -> false | x -> truth c x in
      (* a column of a test a row keeps rows; a row of a test a column keeps columns *)
      let by_col = if inc.cols = 1 && inc.rows = a.rows then false else if inc.rows = 1 && inc.cols = a.cols then true else raise (E e_value) in
      let ls = lines a ~by_col in
      let kept = List.filter_map (fun i -> if keep inc.cells.(i) then Some ls.(i) else None) (List.init (Array.length ls) Fun.id) in
      match kept with
      | [] -> (match List.nth_opt args 2 with Some v -> v | None -> Err e_calc)
      | ks -> of_lines c (Array.of_list ks) ~by_col ~width:(if by_col then a.rows else a.cols));
  strict "SORT" ~min:1 ~max:4 (fun c args ->
      let a = as_arr (List.hd args) in
      let by_col = match arg_opt args 3 with Some v -> to_bool v | None -> false in
      let idx = match arg_opt args 1 with Some v -> Array.to_list (Array.map (whole_of c) (cells_of v)) | None -> [ 1 ] in
      let ord = match arg_opt args 2 with Some v -> Array.to_list (Array.map (whole_of c) (cells_of v)) | None -> [ 1 ] in
      let width = if by_col then a.rows else a.cols in
      let keys =
        List.mapi
          (fun i k ->
            if k < 1 || k > width then raise (E e_value);
            let o = match List.nth_opt ord i with Some o -> o | None -> (match ord with [ o ] -> o | _ -> 1) in
            if o <> 1 && o <> -1 then raise (E e_value);
            (fun (l : v array) -> l.(k - 1)), o = -1)
          idx
      in
      of_lines c (sort_lines c (lines a ~by_col) keys) ~by_col ~width);
  strict "SORTBY" ~min:2 ~max:Fx_lib.many (fun c args ->
      let a = as_arr (List.hd args) in
      (* by arrays and their orders, in pairs; the last order may be left out (ascending) *)
      let rec keys = function
        | [] -> []
        | [ by ] -> [ (by, false) ]
        | by :: o :: rest ->
          let o = match o with Blank -> 1 | o -> int_of o in
          if o <> 1 && o <> -1 then raise (E e_value);
          (by, o = -1) :: keys rest
      in
      let ks = keys (List.tl args) in
      let by_col =
        match ks with
        | (by, _) :: _ -> let b = as_arr by in if b.cols = 1 && b.rows = a.rows then false else if b.rows = 1 && b.cols = a.cols then true else raise (E e_value)
        | [] -> false
      in
      let n = if by_col then a.cols else a.rows in
      let ks = List.map (fun (by, d) -> let cs = cells_of by in if Array.length cs <> n then raise (E e_value); cs, d) ks in
      let ls = Array.mapi (fun i l -> Array.append [| int i |] l) (lines a ~by_col) in
      let keys = List.map (fun (cs, d) -> (fun (l : v array) -> match l.(0) with Val (Int i, _) -> cs.(i) | _ -> Blank), d) ks in
      let sorted = Array.map (fun l -> Array.sub l 1 (Array.length l - 1)) (sort_lines c ls keys) in
      of_lines c sorted ~by_col ~width:(if by_col then a.rows else a.cols));
  strict "UNIQUE" ~min:1 ~max:3 (fun c args ->
      let a = as_arr (List.hd args) in
      let by_col = match arg_opt args 1 with Some v -> to_bool v | None -> false in
      let once = match arg_opt args 2 with Some v -> to_bool v | None -> false in
      let ls = lines a ~by_col in
      (* a line's key: its cells as a comparison sees them (numbers by value, texts without case) *)
      let key l =
        String.concat "\000"
          (Array.to_list
             (Array.map
                (function
                  | Val ((Int _ | Float _ | Money _ | Date _), _) as v -> "n" ^ Printf.sprintf "%h" (fnum v)
                  | Val (Text s, _) -> "t" ^ text_key c s
                  | Val (Bool b, _) -> if b then "b1" else "b0"
                  | Err e -> "e" ^ e
                  | _ -> "_")
                l))
      in
      let n = Array.length ls in
      let keys = Array.map key ls in
      let counts = Hashtbl.create (max 16 n) and firsts = ref [] in
      Array.iteri (fun i k -> match Hashtbl.find_opt counts k with Some m -> Hashtbl.replace counts k (m + 1) | None -> Hashtbl.replace counts k 1; firsts := i :: !firsts) keys;
      let firsts = List.rev !firsts in
      let kept = if once then List.filter (fun i -> Hashtbl.find counts keys.(i) = 1) firsts else firsts in
      match kept with
      | [] -> Err e_calc
      | ks -> of_lines c (Array.of_list (List.map (fun i -> ls.(i)) ks)) ~by_col ~width:(if by_col then a.rows else a.cols));
  own "CHOOSECOLS" ~min:2 ~max:Fx_lib.many (fun c args ->
      let a = as_arr (List.hd args) in
      scan c (List.tl args);
      let ks = List.concat_map (fun v -> Array.to_list (Array.map (whole_of c) (cells_of v))) (List.tl args) in
      let ks = List.map (fun k -> if k = 0 || abs k > a.cols then raise (E e_value) else if k > 0 then k - 1 else a.cols + k) ks in
      let ks = Array.of_list ks in
      build c a.rows (Array.length ks) (fun r j -> at a r ks.(j)));
  own "CHOOSEROWS" ~min:2 ~max:Fx_lib.many (fun c args ->
      let a = as_arr (List.hd args) in
      scan c (List.tl args);
      let ks = List.concat_map (fun v -> Array.to_list (Array.map (whole_of c) (cells_of v))) (List.tl args) in
      let ks = Array.of_list (List.map (fun k -> if k = 0 || abs k > a.rows then raise (E e_value) else if k > 0 then k - 1 else a.rows + k) ks) in
      build c (Array.length ks) a.cols (fun i k -> at a ks.(i) k));
  (* TAKE keeps n rows (from the end when negative), DROP leaves them out *)
  let span ~take total n = match n with None -> 0, total | Some n -> let m = min (abs n) total in if take then (if n >= 0 then 0, m else total - m, m) else if n >= 0 then m, total - m else 0, total - m in
  let take_drop name ~take =
    own name ~min:2 ~max:3 (fun c args ->
        let a = as_arr (List.hd args) in
        let rn = Option.map int_of (arg_opt args 1) and kn = Option.map int_of (arg_opt args 2) in
        if take && (rn = Some 0 || kn = Some 0) then raise (E e_calc);
        let r0, rs = span ~take a.rows rn and k0, ks = span ~take a.cols kn in
        if rs <= 0 || ks <= 0 then Err e_calc else build c rs ks (fun r k -> at a (r0 + r) (k0 + k)))
  in
  take_drop "TAKE" ~take:true;
  take_drop "DROP" ~take:false;
  strict "VSTACK" ~min:1 ~max:Fx_lib.many (fun c args ->
      let arrs = List.map as_arr args in
      let cols = List.fold_left (fun m (a : arr) -> max m a.cols) 0 arrs in
      let rows = Array.of_list (List.concat_map (fun (a : arr) -> List.init a.rows (fun r -> Array.init cols (fun k -> if k < a.cols then at a r k else Err e_na))) arrs) in
      build c (Array.length rows) cols (fun r k -> rows.(r).(k)));
  strict "HSTACK" ~min:1 ~max:Fx_lib.many (fun c args ->
      let arrs = List.map as_arr args in
      let rows = List.fold_left (fun m (a : arr) -> max m a.rows) 0 arrs in
      let cols = Array.of_list (List.concat_map (fun (a : arr) -> List.init a.cols (fun k -> Array.init rows (fun r -> if r < a.rows then at a r k else Err e_na))) arrs) in
      build c rows (Array.length cols) (fun r k -> cols.(k).(r)));
  let flatten name ~col =
    strict name ~min:1 ~max:3 (fun c args ->
        let a = as_arr (List.hd args) in
        let ignore = int_arg args 1 0 in
        if ignore < 0 || ignore > 3 then raise (E e_value);
        let by_col = match arg_opt args 2 with Some v -> to_bool v | None -> false in
        let order = if by_col then List.init (a.rows * a.cols) (fun i -> at a (i mod a.rows) (i / a.rows)) else Array.to_list a.cells in
        let kept = List.filter (function Blank -> ignore land 1 = 0 | Err _ -> ignore land 2 = 0 | _ -> true) order in
        let kept = Array.of_list kept in
        let n = Array.length kept in
        if n = 0 then Err e_calc else if col then make c n 1 kept else make c 1 n kept)
  in
  flatten "TOCOL" ~col:true;
  flatten "TOROW" ~col:false;
  let wrap name ~rows =
    own name ~min:2 ~max:3 (fun c args ->
        let cells, _ = vector (List.hd args) in
        let w = int_of (List.nth args 1) in
        if w < 1 then raise (E e_num);
        let pad = match List.nth_opt args 2 with Some Blank | None -> Err e_na | Some v -> v in
        let n = Array.length cells in
        let groups = (n + w - 1) / w in
        let get g i = let p = (g * w) + i in if p < n then cells.(p) else pad in
        if rows then build c groups w (fun r k -> get r k) else build c w groups (fun r k -> get k r))
  in
  wrap "WRAPROWS" ~rows:true;
  wrap "WRAPCOLS" ~rows:false;
  own "EXPAND" ~min:2 ~max:4 (fun c args ->
      let a = as_arr (List.hd args) in
      let rows = int_arg args 1 a.rows and cols = int_arg args 2 a.cols in
      if rows < a.rows || cols < a.cols then raise (E e_value);
      let pad = match List.nth_opt args 3 with Some Blank | None -> Err e_na | Some v -> v in
      build c rows cols (fun r k -> if r < a.rows && k < a.cols then at a r k else pad));
  (* ---- numbers in arrays ---- *)
  own ~category:"math" "SEQUENCE" ~min:1 ~max:4 (fun c args ->
      let rows = int_arg args 0 1 and cols = int_arg args 1 1 in
      let start = match arg_opt args 2 with Some v -> to_num v | None -> I 1 in
      let st = match arg_opt args 3 with Some v -> to_num v | None -> I 1 in
      if rows < 1 || cols < 1 then Err e_calc
      else build c rows cols (fun r k -> of_num (add start (mul st (I ((r * cols) + k))))));
  own ~volatile:true ~category:"math" "RANDARRAY" ~min:0 ~max:5 (fun c args ->
      let rows = int_arg args 0 1 and cols = int_arg args 1 1 in
      let lo = match arg_opt args 2 with Some v -> fnum v | None -> 0. and hi = match arg_opt args 3 with Some v -> fnum v | None -> 1. in
      let whole = match arg_opt args 4 with Some v -> to_bool v | None -> false in
      if rows < 1 || cols < 1 then Err e_calc
      else if lo > hi then Err e_value
      else if not (cells_ok rows cols) then raise Calc
      else
        let st = Lazy.force Fx_math.rand_state in
        if whole then (
          let lo = Float.ceil lo and hi = Float.floor hi in
          if lo > hi then Err e_value else build c rows cols (fun _ _ -> float (lo +. Float.floor (Random.State.float st (hi -. lo +. 1.)))))
        else build c rows cols (fun _ _ -> float (lo +. Random.State.float st (hi -. lo))));
  (* ---- LAMBDA's helpers ---- *)
  own ~category:"logic" "MAP" ~min:2 ~max:Fx_lib.many (fun c args ->
      let f, arrays = fn_last args in
      let arrs = List.map as_arr arrays in
      let a0 = List.hd arrs in
      if List.exists (fun (a : arr) -> a.rows <> a0.rows || a.cols <> a0.cols) arrs then raise (E e_value);
      build c a0.rows a0.cols (fun r k -> cell_of (apply c f (List.map (fun a -> at a r k) arrs))));
  strict ~category:"logic" "REDUCE" ~min:2 ~max:3 (fun c args ->
      let f, rest = fn_last args in
      let init, a = match rest with [ a ] -> Blank, a | [ i; a ] -> i, a | _ -> raise (E e_value) in
      Array.fold_left (fun acc x -> apply c f [ acc; x ]) init (cells_of a));
  strict ~category:"logic" "SCAN" ~min:2 ~max:3 (fun c args ->
      let f, rest = fn_last args in
      let init, a = match rest with [ a ] -> Blank, a | [ i; a ] -> i, a | _ -> raise (E e_value) in
      let a = as_arr a in
      let acc = ref init in
      make c a.rows a.cols (Array.map (fun x -> acc := apply c f [ !acc; x ]; cell_of !acc) a.cells));
  let by name ~by_col =
    own ~category:"logic" name ~min:2 ~max:2 (fun c -> function
      | [ a; f ] ->
        let a = as_arr a in
        steps c (Array.length a.cells);
        let ls = lines a ~by_col in
        let one l = cell_of (apply c f [ (if by_col then Arr { rows = Array.length l; cols = 1; cells = l } else Arr { rows = 1; cols = Array.length l; cells = l }) ]) in
        let out = Array.map one ls in
        if by_col then make c 1 (Array.length out) out else make c (Array.length out) 1 out
      | _ -> Err e_value)
  in
  by "BYROW" ~by_col:false;
  by "BYCOL" ~by_col:true;
  own ~category:"logic" "MAKEARRAY" ~min:3 ~max:3 (fun c -> function
    | [ r; k; f ] ->
      let r = int_of r in
      let k = int_of k in
      if r < 1 || k < 1 then Err e_value else build c r k (fun i j -> cell_of (apply c f [ int (i + 1); int (j + 1) ]))
    | _ -> Err e_value)
