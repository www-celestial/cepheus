(* The mathematical functions of OpenFormula (ODF 1.3 Part 4): 6.16 Mathematical, 6.17 Rounding, 6.19 Number
   Representation Conversion and 6.8 Bit Operations, the category "math" of the library. Excel's semantics where
   OpenFormula leaves a choice (Microsoft's function pages, semantics only).

   Types: a function of whole numbers gives an Int (FACT, GCD, QUOTIENT...); a rounding keeps its argument's type
   (an Int stays an Int, a Money a Money at its scale, rounded exactly on its minor units); SUM, PRODUCT and
   SUMPRODUCT compute with the language's exact operators (Fx_value: Money stays exact). The others give Floats; a
   result that is not finite is #NUM!.

   The Bessel functions are computed from their integral representations (Abramowitz and Stegun, Handbook of
   Mathematical Functions, 1964: 9.1.21 for J, 9.6.19 for I, 9.6.24 for K, 9.1.22 for Y) and power series (9.1.10,
   9.6.10); the trapezoidal rule on a periodic or doubly decaying analytic integrand converges exponentially
   (Trefethen and Weideman, "The Exponentially Convergent Trapezoidal Rule", SIAM Review 56(3), 2014). GAMMA is
   Lanczos's approximation (Lanczos, "A Precision Approximation of the Gamma Function", SIAM J. Numer. Anal. B 1, 1964;
   the coefficients for g = 7, n = 9 as Godfrey computed them). *)

open Fx_value

let reg ?volatile name ~min ~max impl = Fx_lib.register ?volatile name ~category:"math" ~min ~max impl
let lifted name ~min ~max f = reg name ~min ~max (Lifted f)

let pi = 4. *. atan 1.

(* a whole number as an Int when it is exactly one, else a Float *)
let whole f = if Float.is_integer f && Float.abs f < 9.007199254740992e15 then int (int_of_float f) else float f

let f1 name f = lifted name ~min:1 ~max:1 (fun _ -> function [ x ] -> float (f (fnum x)) | _ -> Err e_value)
let f2 name f = lifted name ~min:2 ~max:2 (fun _ -> function [ x; y ] -> let a = fnum x in let b = fnum y in float (f a b) | _ -> Err e_value)

(* 1 / f x, #DIV/0! where f x is 0 *)
let inv name f = f1 name (fun x -> let d = f x in if d = 0. then raise (E e_div0) else 1. /. d)

let arg_opt args i default = match List.nth_opt args i with Some Blank | None -> default | Some v -> v

(* the quotient rounded toward -infinity, whatever the signs *)
let floor_div a b = let q = a / b in if a mod b <> 0 && (a < 0) <> (b < 0) then q - 1 else q

(* ---- sums and products ---- *)

let sum_nums l = List.fold_left add (I 0) l

let product_nums = function [] -> I 0 | l -> List.fold_left mul (I 1) l

(* the numeric cells of two arrays of the same count, paired; the pairs where both are numbers *)
let paired a b =
  let ca = cells_of a and cb = cells_of b in
  if Array.length ca <> Array.length cb then raise (E e_na);
  let l = ref [] in
  Array.iteri
    (fun i x ->
      match x, cb.(i) with
      | Err e, _ | _, Err e -> raise (E e)
      | (Val ((Int _ | Float _ | Money _ | Date _), _) as x), (Val ((Int _ | Float _ | Money _ | Date _), _) as y) -> l := (fnum x, fnum y) :: !l
      | _ -> ())
    ca;
  List.rev !l

let sumproduct args =
  match args with
  | [] -> Err e_value
  | first :: _ -> (
    try
      let r, k = shape first in
      List.iter (fun a -> if shape a <> (r, k) then raise (E e_value)) args;
      let cols = List.map cells_of args in
      let total = ref (I 0) in
      for i = 0 to (r * k) - 1 do
        let p =
          List.fold_left
            (fun acc col ->
              match col.(i) with
              | Err e -> raise (E e)
              | Val ((Int _ | Float _ | Money _ | Date _), _) as v -> mul acc (to_num v)
              | _ -> I 0)
            (I 1) cols
        in
        total := add !total p
      done;
      of_num !total
    with E e -> Err e)

(* ---- statistics SUBTOTAL needs (the full set is Fx_stat's) ---- *)

let mean l = List.fold_left ( +. ) 0. l /. float_of_int (List.length l)

let var ~pop l =
  let n = List.length l in
  if n - (if pop then 0 else 1) <= 0 then raise (E e_div0)
  else
    let m = mean l in
    List.fold_left (fun s x -> s +. ((x -. m) *. (x -. m))) 0. l /. float_of_int (if pop then n else n - 1)

let subtotal c = function
  | code :: seq -> (
    try
      let code = int_of code in
      let code = if code > 100 then code - 100 else code in
      let nums () = numbers seq in
      let fl () = List.map to_float (nums ()) in
      match code with
      | 1 -> let l = fl () in if l = [] then Err e_div0 else float (mean l)
      | 2 | 3 -> (match Fx_lib.find (if code = 2 then "COUNT" else "COUNTA") with Some (_, Fx_lib.Strict f) -> f c seq | _ -> Err e_name)
      | 4 -> (match nums () with [] -> int 0 | n :: l -> of_num (List.fold_left (fun a b -> if compare_num b a > 0 then b else a) n l))
      | 5 -> (match nums () with [] -> int 0 | n :: l -> of_num (List.fold_left (fun a b -> if compare_num b a < 0 then b else a) n l))
      | 6 -> of_num (product_nums (nums ()))
      | 7 -> float (sqrt (var ~pop:false (fl ())))
      | 8 -> float (sqrt (var ~pop:true (fl ())))
      | 9 -> of_num (sum_nums (nums ()))
      | 10 -> float (var ~pop:false (fl ()))
      | 11 -> float (var ~pop:true (fl ()))
      | _ -> Err e_value
    with E e -> Err e)
  | [] -> Err e_value

(* ---- gamma ---- *)

let lanczos = [| 0.99999999999980993; 676.5203681218851; -1259.1392167224028; 771.32342877765313; -176.61502916214059; 12.507343278686905; -0.13857109526572012; 9.9843695780195716e-6; 1.5056327351493116e-7 |]

let rec gamma x =
  if x <= 0. && Float.is_integer x then raise (E e_num)
  else if x < 0.5 then pi /. (sin (pi *. x) *. gamma (1. -. x))
  else
    let x = x -. 1. in
    let a = ref lanczos.(0) in
    let t = x +. 7.5 in
    for i = 1 to 8 do a := !a +. (lanczos.(i) /. (x +. float_of_int i)) done;
    sqrt (2. *. pi) *. Float.pow t (x +. 0.5) *. exp (-.t) *. !a

let rec gammaln x =
  if x <= 0. then raise (E e_num)
  else if x < 0.5 then log (pi /. sin (pi *. x)) -. gammaln (1. -. x)
  else
    let x = x -. 1. in
    let a = ref lanczos.(0) in
    let t = x +. 7.5 in
    for i = 1 to 8 do a := !a +. (lanczos.(i) /. (x +. float_of_int i)) done;
    (0.5 *. log (2. *. pi)) +. ((x +. 0.5) *. log t) -. t +. log !a

(* ---- whole numbers ---- *)

let rec gcd a b = if b = 0 then a else gcd b (a mod b)

let fact c n =
  if n < 0 then raise (E e_num)
  else if n > 170 then raise (E e_num)
  else begin
    steps c n;
    let r = ref 1. in
    for i = 2 to n do r := !r *. float_of_int i done;
    !r
  end

(* n!! for n up to 300; 301!! passes the largest Float *)
let factdouble c n =
  if n < 0 || n > 300 then raise (E e_num)
  else begin
    steps c (n / 2);
    let r = ref 1. and i = ref n in
    while !i > 1 do r := !r *. float_of_int !i; i := !i - 2 done;
    if Float.is_finite !r then !r else raise (E e_num)
  end

(* past 1,100 on the smaller side the binomial passes the largest Float: its logarithm, then #NUM! *)
let combin c n k =
  if n < 0 || k < 0 || k > n then raise (E e_num)
  else if min k (n - k) > 1_100 then
    exp (gammaln (float_of_int n +. 1.) -. gammaln (float_of_int k +. 1.) -. gammaln (float_of_int (n - k) +. 1.))
  else
    let k = min k (n - k) in
    steps c k;
    let r = ref 1. in
    for i = 1 to k do r := !r *. float_of_int (n - k + i) /. float_of_int i done;
    if !r < 9e15 then Float.round !r else !r

(* ---- Bessel functions ---- *)

(* the trapezoidal rule on m points of a function of period 2 pi: its integral over a period divided by 2 pi *)
let periodic_mean c m f =
  steps c m;
  let s = ref 0. in
  for i = 0 to m - 1 do s := !s +. f (2. *. pi *. float_of_int i /. float_of_int m) done;
  !s /. float_of_int m

let points x n = let m = 64 + (2 * (int_of_float (Float.abs x) + n)) in if m > 4_000_000 then raise (E e_num) else m

(* the power series of J (sign -1) or I (sign 1): (x/2)^n sum (s x^2/4)^k / (k! (n+k)!) *)
let bessel_series c sign x n =
  let q = sign *. x *. x /. 4. in
  let ax = Float.abs x in
  let lead = if n <= 20 then Float.pow (ax /. 2.) (float_of_int n) /. fact c n else exp ((float_of_int n *. log (ax /. 2.)) -. gammaln (float_of_int (n + 1))) in
  let lead = if x < 0. && n land 1 = 1 then -.lead else lead in
  let t = ref lead in
  let s = ref !t in
  let k = ref 1 in
  while Float.abs !t > 1e-17 *. Float.abs !s && !k < 10_000 do
    t := !t *. q /. (float_of_int !k *. float_of_int (n + !k));
    s := !s +. !t;
    incr k
  done;
  steps c !k;
  !s

let bessel_j c x n =
  if n < 0 then raise (E e_num)
  else if x *. x /. 4. <= float_of_int (n + 1) then bessel_series c (-1.) x n
  else
    (* J(n, -x) = (-1)^n J(n, x); the mean of the periodic integrand needs no sign *)
    periodic_mean c (points x n) (fun t -> cos ((float_of_int n *. t) -. (x *. sin t)))

let bessel_i c x n = if n < 0 then raise (E e_num) else bessel_series c 1. x n

(* integral over [0, infinity) of a doubly decaying analytic integrand, by the trapezoidal rule of step h *)
let decaying c ?(h = 0.02) f =
  (* at most 50 / h points *)
  steps c (int_of_float (50. /. h) + 1);
  let s = ref (f 0. /. 2.) in
  let t = ref h and peak = ref (Float.abs (f 0.)) and go = ref true in
  while !go do
    let v = f !t in
    s := !s +. v;
    peak := Float.max !peak (Float.abs v);
    if (Float.abs v < 1e-18 *. !peak && !t > 1.) || !t > 50. then go := false;
    t := !t +. h
  done;
  !s *. h

let bessel_k c x n =
  if n < 0 || x <= 0. then raise (E e_num)
  else decaying c (fun t -> exp (-.(x *. cosh t)) *. cosh (float_of_int n *. t))

(* Gauss-Legendre nodes and weights on [-1, 1], by Newton's method on the Legendre polynomial *)
let gauss_legendre n =
  let xs = Array.make n 0. and ws = Array.make n 0. in
  for i = 0 to n - 1 do
    let x = ref (cos (pi *. (float_of_int i +. 0.75) /. (float_of_int n +. 0.5))) in
    let dp = ref 0. in
    for _ = 1 to 100 do
      let p0 = ref 1. and p1 = ref !x in
      for k = 2 to n do
        let p2 = ((float_of_int ((2 * k) - 1) *. !x *. !p1) -. (float_of_int (k - 1) *. !p0)) /. float_of_int k in
        p0 := !p1;
        p1 := p2
      done;
      dp := float_of_int n *. ((!x *. !p1) -. !p0) /. ((!x *. !x) -. 1.);
      x := !x -. (!p1 /. !dp)
    done;
    xs.(i) <- !x;
    ws.(i) <- 2. /. ((1. -. (!x *. !x)) *. !dp *. !dp)
  done;
  xs, ws

let gl20 = lazy (gauss_legendre 20)

(* the integral of f over [a, b], on p panels of 20-point Gauss-Legendre *)
let panels c p a b f =
  steps c (20 * p);
  let xs, ws = Lazy.force gl20 in
  let w = (b -. a) /. float_of_int p in
  let s = ref 0. in
  for j = 0 to p - 1 do
    let lo = a +. (w *. float_of_int j) in
    Array.iteri (fun i x -> s := !s +. (ws.(i) *. f (lo +. (w *. (x +. 1.) /. 2.)))) xs
  done;
  !s *. w /. 2.

let bessel_y c x n =
  if n < 0 || x <= 0. then raise (E e_num)
  else
    let nf = float_of_int n in
    let p = 4 + ((int_of_float x + n) / 2) in
    if p > 200_000 then raise (E e_num);
    let first = panels c p 0. pi (fun t -> sin ((x *. sin t) -. (nf *. t))) /. pi in
    let sign = if n land 1 = 0 then 1. else -1. in
    let g t = (exp (nf *. t) +. (sign *. exp (-.nf *. t))) *. exp (-.(x *. sinh t)) in
    (* not even in t: Gauss-Legendre panels up to where it is negligible, not the trapezoidal rule *)
    let rec reach t peak = let v = Float.abs (g t) in if (v < 1e-18 *. peak && t > 1.) || t > 50. then t else reach (t +. 0.5) (Float.max peak v) in
    let top = reach 0. (Float.abs (g 0.)) in
    let second = panels c (int_of_float (Float.ceil (top /. 0.25))) 0. top g /. pi in
    first -. second

(* ---- rounding ---- *)

type mode = Half | Up | Down

(* a Float's digits rounded at 15 significant digits, as Excel shows them, so that 2.675 * 100 is 267.5 *)
let snap y = if Float.is_finite y && y <> 0. then float_of_string (Printf.sprintf "%.15g" y) else y

let round_float mode y =
  match mode with
  | Half -> if y >= 0. then Float.floor (y +. 0.5) else -.Float.floor (-.y +. 0.5)
  | Up -> if y >= 0. then Float.ceil y else -.Float.ceil (-.y)
  | Down -> Float.trunc y

(* an Int's units rounded to a multiple of [unit] *)
let round_units mode u unit =
  if unit <= 1 then u
  else
    let q = u / unit and r = u mod unit in
    let away =
      match mode with Half -> 2 * abs r >= unit | Up -> r <> 0 | Down -> false
    in
    let q = if away then (if u >= 0 then q + 1 else q - 1) else q in
    match mul_ov q unit with Some v -> v | None -> raise (E e_num)

let round_num mode n d =
  match n with
  | I i -> if d >= 0 then I i else if -d >= 19 then I 0 else I (round_units mode i pow10.(-d))
  | M (u, s) -> if d >= s then M (u, s) else if s - d >= 19 then M (0, s) else M (round_units mode u pow10.(s - d), s)
  | D _ -> raise (E e_value)
  | F f ->
    if d > 300 || d < -300 then F f
    else
      let p = 10. ** float_of_int (abs d) in
      let y = snap (if d >= 0 then f *. p else f /. p) in
      let r = round_float mode y in
      F (if d >= 0 then r /. p else r *. p)

let rounding name mode =
  lifted name ~min:1 ~max:2 (fun _ args ->
      let x = to_num (List.hd args) in
      let d = match arg_opt args 1 Blank with Blank -> 0 | v -> int_of v in
      of_num (round_num mode x d))

(* CEILING and FLOOR (OpenFormula 6.17.1 and 6.17.3): to a multiple of |Significance| (its sign, or N's when it is
   left out), toward +infinity (CEILING) or -infinity (FLOOR); with a Mode not 0, |N| away from zero (CEILING) or
   toward it (FLOOR), N's sign then applied. A positive N with a negative Significance is #NUM!, as Excel answers. *)
let ceiling_floor name up =
  lifted name ~min:1 ~max:3 (fun _ args ->
      let n = fnum (List.hd args) in
      let s = match arg_opt args 1 Blank with Blank -> if n < 0. then -1. else 1. | v -> fnum v in
      let mode = match arg_opt args 2 Blank with Blank -> false | v -> fnum v <> 0. in
      if n > 0. && s < 0. then Err e_num
      else if n = 0. || s = 0. then int 0
      else
        let a = Float.abs s in
        let q = snap (n /. a) in
        let r =
          if mode then Float.copy_sign (if up then Float.ceil (Float.abs q) else Float.floor (Float.abs q)) q
          else if up then Float.ceil q
          else Float.floor q
        in
        float (r *. a))

let even_odd name odd =
  lifted name ~min:1 ~max:1 (fun _ -> function
    | [ x ] ->
      let f = fnum x in
      let a = Float.ceil (Float.abs f) in
      let a = if odd then (if Float.rem a 2. = 0. then a +. 1. else a) else if Float.rem a 2. = 0. then a else a +. 1. in
      whole (if f < 0. then -.a else a)
    | _ -> Err e_value)

(* ---- number representation ---- *)

let digits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"

let to_base n radix =
  if n = 0 then "0"
  else
    let b = Buffer.create 16 in
    let rec go n = if n > 0 then (go (n / radix); Buffer.add_char b digits.[n mod radix]) in
    go n;
    Buffer.contents b

let of_base s radix =
  let s = String.trim s in
  if String.length s > 64 then raise (E e_num);
  String.fold_left
    (fun acc ch ->
      let d = match ch with '0' .. '9' -> Char.code ch - 48 | 'A' .. 'Z' -> Char.code ch - 55 | 'a' .. 'z' -> Char.code ch - 87 | _ -> raise (E e_num) in
      if d >= radix then raise (E e_num);
      let v = (acc *. float_of_int radix) +. float_of_int d in
      if v > 9.007199254740992e15 then raise (E e_num);
      v)
    0. s

(* the most characters a base conversion writes, as Excel's BASE (255): more places are #NUM! *)
let max_places = 255

let pad s places = match places with None -> s | Some p -> if p < 0 || p > max_places || String.length s > p then raise (E e_num) else String.make (p - String.length s) '0' ^ s

(* the engineering bases: binary 10 bits, octal 30, hexadecimal 40, a negative number in two's complement on ten digits *)
let bits_of = function 2 -> 10 | 8 -> 30 | _ -> 40

let from_radix radix s =
  let s = match s with Val (Text t, _) -> t | v -> (match to_num v with I i -> string_of_int i | n -> Printf.sprintf "%.0f" (to_float n)) in
  if String.length s > 10 then raise (E e_num);
  let v = int_of_float (of_base s radix) in
  let bits = bits_of radix in
  if String.length s = 10 && v >= 1 lsl (bits - 1) then v - (1 lsl bits) else v

let into_radix radix v places =
  let bits = bits_of radix in
  if v < -(1 lsl (bits - 1)) || v >= 1 lsl (bits - 1) then raise (E e_num)
  else if v < 0 then to_base (v + (1 lsl bits)) radix
  else pad (to_base v radix) places

let conversion name ~from ~into =
  lifted name ~min:1 ~max:2 (fun _ args ->
      let v = if from = 10 then int_of (List.hd args) else from_radix from (List.hd args) in
      if into = 10 then int v
      else
        let places = match arg_opt args 1 Blank with Blank -> None | p -> Some (int_of p) in
        text (into_radix into v places))

let roman_values = [| 1000; 500; 100; 50; 10; 5; 1 |]
let roman_chars = [| "M"; "D"; "C"; "L"; "X"; "V"; "I" |]

(* the tokens of a form: the numerals, and each pair "s L" (L - s) where s is the classic subtractor of L (C before M
   and D, X before C and L, I before X and V) or up to [form] numerals smaller; greedy over them by value *)
let roman_tokens form =
  let toks = ref (Array.to_list (Array.mapi (fun i v -> v, roman_chars.(i)) roman_values)) in
  Array.iteri
    (fun li lv ->
      if li < 6 then
        let classic = if li mod 2 = 0 then li + 2 else li + 1 in
        for si = classic to min 6 (classic + form) do
          if si < 7 && (si mod 2 = 0 || si > classic) then toks := (lv - roman_values.(si), roman_chars.(si) ^ roman_chars.(li)) :: !toks
        done)
    roman_values;
  List.sort_uniq (fun (a, _) (b, _) -> compare b a) !toks

let roman n form =
  if n < 0 || n >= 4000 || form < 0 || form > 4 then raise (E e_value)
  else
    let toks = roman_tokens form in
    let b = Buffer.create 16 in
    let n = ref n in
    while !n > 0 do
      let v, s = List.find (fun (v, _) -> v <= !n) toks in
      Buffer.add_string b s;
      n := !n - v
    done;
    Buffer.contents b

(* a Roman numeral of 255 characters at most, as Excel's *)
let arabic s =
  let s = String.uppercase_ascii (String.trim s) in
  if String.length s > 255 then raise (E e_value);
  let neg = String.length s > 0 && s.[0] = '-' in
  let s = if neg then String.sub s 1 (String.length s - 1) else s in
  let value = function 'M' -> 1000 | 'D' -> 500 | 'C' -> 100 | 'L' -> 50 | 'X' -> 10 | 'V' -> 5 | 'I' -> 1 | _ -> raise (E e_value) in
  (* from the right: a numeral before a larger one, wherever it is, is taken off *)
  let total = ref 0 and largest = ref 0 in
  for i = String.length s - 1 downto 0 do
    let v = value s.[i] in
    if !largest > v then total := !total - v else total := !total + v;
    largest := max v !largest
  done;
  if neg then - !total else !total

(* ---- CONVERT: units in groups, each its factor to the group's base (or the temperatures, affine) ---- *)

let ft = 0.3048
let inch = 0.0254
let mile = 1609.344
let ly = 9460730472580800.
let parsec = 149597870691000. /. tan (pi /. 648000.)
let lbm = 453.59237
let lbf = 4.4482216152605
let gal = 0.003785411784
let oz = gal /. 128.
let uk_gal = 0.00454609
let hp = 550. *. ft *. lbf

(* unit, group, factor, prefixes allowed (0: none, 1: decimal, 2: decimal and binary), power of the prefix *)
let units =
  [
    "uk_acre", "area", 4046.8564224, 0, 2; "us_acre", "area", 4046. +. (13525426. /. 15499969.), 0, 2;
    "ang2", "area", 1e-20, 1, 2; "ang^2", "area", 1e-20, 1, 2; "ar", "area", 100., 1, 1; "ft2", "area", ft *. ft, 0, 2;
    "ft^2", "area", ft *. ft, 0, 2; "ha", "area", 10000., 0, 1; "in2", "area", inch *. inch, 0, 2; "in^2", "area", inch *. inch, 0, 2;
    "ly2", "area", ly *. ly, 0, 2; "ly^2", "area", ly *. ly, 0, 2; "m2", "area", 1., 1, 2; "m^2", "area", 1., 1, 2;
    "Morgen", "area", 2500., 0, 2; "mi2", "area", mile *. mile, 0, 2; "mi^2", "area", mile *. mile, 0, 2;
    "Nmi2", "area", 1852. *. 1852., 0, 2; "Nmi^2", "area", 1852. *. 1852., 0, 2;
    "Pica2", "area", (inch /. 72.) ** 2., 0, 2; "Pica^2", "area", (inch /. 72.) ** 2., 0, 2;
    "picapt2", "area", (inch /. 72.) ** 2., 0, 2; "picapt^2", "area", (inch /. 72.) ** 2., 0, 2;
    "pica2", "area", (inch /. 6.) ** 2., 0, 2; "pica^2", "area", (inch /. 6.) ** 2., 0, 2;
    "yd2", "area", 0.9144 *. 0.9144, 0, 2; "yd^2", "area", 0.9144 *. 0.9144, 0, 2;
    "ang", "distance", 1e-10, 1, 1; "ell", "distance", 45. *. inch, 0, 1; "ft", "distance", ft, 0, 1; "in", "distance", inch, 0, 1;
    "ly", "distance", ly, 1, 1; "m", "distance", 1., 1, 1; "mi", "distance", mile, 0, 1; "Nmi", "distance", 1852., 0, 1;
    "parsec", "distance", parsec, 1, 1; "pc", "distance", parsec, 1, 1; "Pica", "distance", inch /. 72., 0, 1;
    "picapt", "distance", inch /. 72., 0, 1; "pica", "distance", inch /. 6., 0, 1; "survey_mi", "distance", 6336000. /. 3937., 0, 1;
    "yd", "distance", 0.9144, 0, 1;
    "BTU", "energy", 1055.05585262, 0, 1; "btu", "energy", 1055.05585262, 0, 1; "c", "energy", 4.184, 1, 1; "cal", "energy", 4.1868, 1, 1;
    "e", "energy", 1e-7, 1, 1; "eV", "energy", 1.602176634e-19, 1, 1; "ev", "energy", 1.602176634e-19, 1, 1;
    "flb", "energy", ft *. lbf, 0, 1; "HPh", "energy", hp *. 3600., 0, 1; "hh", "energy", hp *. 3600., 0, 1; "J", "energy", 1., 1, 1;
    "Wh", "energy", 3600., 1, 1; "wh", "energy", 3600., 1, 1;
    "dyn", "force", 1e-5, 1, 1; "dy", "force", 1e-5, 1, 1; "N", "force", 1., 1, 1; "lbf", "force", lbf, 0, 1; "pond", "force", 9.80665e-3, 1, 1;
    "bit", "information", 1., 2, 1; "byte", "information", 8., 2, 1;
    "ga", "magnetism", 1e-4, 1, 1; "T", "magnetism", 1., 1, 1;
    "g", "mass", 1., 1, 1; "grain", "mass", lbm /. 7000., 0, 1; "cwt", "mass", 100. *. lbm, 0, 1; "shweight", "mass", 100. *. lbm, 0, 1;
    "uk_cwt", "mass", 112. *. lbm, 0, 1; "lcwt", "mass", 112. *. lbm, 0, 1; "hweight", "mass", 112. *. lbm, 0, 1; "lbm", "mass", lbm, 0, 1;
    "stone", "mass", 14. *. lbm, 0, 1; "ton", "mass", 2000. *. lbm, 0, 1; "ozm", "mass", lbm /. 16., 0, 1; "sg", "mass", 32.174 *. lbm, 0, 1;
    "u", "mass", 1.66053906660e-24, 1, 1; "uk_ton", "mass", 2240. *. lbm, 0, 1; "LTON", "mass", 2240. *. lbm, 0, 1; "brton", "mass", 2240. *. lbm, 0, 1;
    "HP", "power", hp, 0, 1; "h", "power", hp, 0, 1; "PS", "power", 75. *. 9.80665, 0, 1; "W", "power", 1., 1, 1; "w", "power", 1., 1, 1;
    "atm", "pressure", 101325., 1, 1; "at", "pressure", 101325., 1, 1; "mmHg", "pressure", 133.322387415, 1, 1; "Pa", "pressure", 1., 1, 1;
    "psi", "pressure", lbf /. (inch *. inch), 0, 1; "Torr", "pressure", 101325. /. 760., 0, 1;
    "admkn", "speed", 6080. *. ft /. 3600., 0, 1; "kn", "speed", 1852. /. 3600., 0, 1; "m/h", "speed", 1. /. 3600., 1, 1;
    "m/hr", "speed", 1. /. 3600., 1, 1; "m/s", "speed", 1., 1, 1; "m/sec", "speed", 1., 1, 1; "mph", "speed", mile /. 3600., 0, 1;
    "day", "time", 86400., 0, 1; "d", "time", 86400., 0, 1; "hr", "time", 3600., 0, 1; "mn", "time", 60., 0, 1; "min", "time", 60., 0, 1;
    "sec", "time", 1., 1, 1; "s", "time", 1., 1, 1; "yr", "time", 365.25 *. 86400., 0, 1;
    "ang3", "volume", 1e-30, 1, 3; "ang^3", "volume", 1e-30, 1, 3; "barrel", "volume", 42. *. gal, 0, 3; "bushel", "volume", 0.03523907016688, 0, 3;
    "cup", "volume", 8. *. oz, 0, 3; "ft3", "volume", ft ** 3., 0, 3; "ft^3", "volume", ft ** 3., 0, 3; "gal", "volume", gal, 0, 3;
    "GRT", "volume", 100. *. (ft ** 3.), 0, 3; "regton", "volume", 100. *. (ft ** 3.), 0, 3; "in3", "volume", inch ** 3., 0, 3;
    "in^3", "volume", inch ** 3., 0, 3; "l", "volume", 0.001, 1, 1; "L", "volume", 0.001, 1, 1; "lt", "volume", 0.001, 1, 1;
    "ly3", "volume", ly ** 3., 0, 3; "ly^3", "volume", ly ** 3., 0, 3; "m3", "volume", 1., 1, 3; "m^3", "volume", 1., 1, 3;
    "mi3", "volume", mile ** 3., 0, 3; "mi^3", "volume", mile ** 3., 0, 3; "MTON", "volume", 40. *. (ft ** 3.), 0, 3;
    "Nmi3", "volume", 1852. ** 3., 0, 3; "Nmi^3", "volume", 1852. ** 3., 0, 3; "oz", "volume", oz, 0, 3;
    "Pica3", "volume", (inch /. 72.) ** 3., 0, 3; "Pica^3", "volume", (inch /. 72.) ** 3., 0, 3;
    "picapt3", "volume", (inch /. 72.) ** 3., 0, 3; "picapt^3", "volume", (inch /. 72.) ** 3., 0, 3;
    "pica3", "volume", (inch /. 6.) ** 3., 0, 3; "pica^3", "volume", (inch /. 6.) ** 3., 0, 3;
    "pt", "volume", 16. *. oz, 0, 3; "us_pt", "volume", 16. *. oz, 0, 3; "qt", "volume", 32. *. oz, 0, 3; "tbs", "volume", oz /. 2., 0, 3;
    "tsp", "volume", oz /. 6., 0, 3; "tspm", "volume", 5e-6, 0, 3; "uk_gal", "volume", uk_gal, 0, 3; "uk_pt", "volume", uk_gal /. 8., 0, 3;
    "uk_qt", "volume", uk_gal /. 4., 0, 3; "yd3", "volume", 0.9144 ** 3., 0, 3; "yd^3", "volume", 0.9144 ** 3., 0, 3;
  ]

let decimal_prefixes =
  [ "Y", 1e24; "Z", 1e21; "E", 1e18; "P", 1e15; "T", 1e12; "G", 1e9; "M", 1e6; "k", 1e3; "h", 1e2; "da", 1e1; "e", 1e1; "d", 1e-1;
    "c", 1e-2; "m", 1e-3; "u", 1e-6; "n", 1e-9; "p", 1e-12; "f", 1e-15; "a", 1e-18; "z", 1e-21; "y", 1e-24 ]

let binary_prefixes = [ "Yi", 2. ** 80.; "Zi", 2. ** 70.; "Ei", 2. ** 60.; "Pi", 2. ** 50.; "Ti", 2. ** 40.; "Gi", 2. ** 30.; "Mi", 2. ** 20.; "Ki", 1024. ]

let temperatures = [ "C"; "cel"; "F"; "fah"; "K"; "kel"; "Rank"; "Reau" ]

(* the units by name *)
let units_by_name = lazy (let t = Hashtbl.create 256 in List.iter (fun ((u, _, _, _, _) as x) -> if not (Hashtbl.mem t u) then Hashtbl.add t u x) units; t)

(* a unit: its group and factor; an unprefixed name first *)
let unit_of name =
  let units = Lazy.force units_by_name in
  match Hashtbl.find_opt units name with
  | Some (_, g, f, _, _) -> Some (g, f)
  | None ->
    let with_prefixes prefixes level =
      List.find_map
        (fun (p, pv) ->
          let lp = String.length p in
          if String.length name > lp && String.sub name 0 lp = p then
            let rest = String.sub name lp (String.length name - lp) in
            match Hashtbl.find_opt units rest with
            | Some (_, g, f, al, pow) when al >= level -> Some (g, f *. (pv ** float_of_int pow))
            | _ -> None
          else None)
        prefixes
    in
    match with_prefixes binary_prefixes 2 with Some x -> Some x | None -> with_prefixes decimal_prefixes 1

(* a temperature in kelvins, and back; a prefixed kelvin is a factor *)
let to_kelvin u x = match u with "C" | "cel" -> x +. 273.15 | "F" | "fah" -> ((x -. 32.) *. 5. /. 9.) +. 273.15 | "Rank" -> x *. 5. /. 9. | "Reau" -> (x *. 5. /. 4.) +. 273.15 | _ -> x
let of_kelvin u k = match u with "C" | "cel" -> k -. 273.15 | "F" | "fah" -> ((k -. 273.15) *. 9. /. 5.) +. 32. | "Rank" -> k *. 9. /. 5. | "Reau" -> (k -. 273.15) *. 4. /. 5. | _ -> k

(* a kelvin, prefixed or not: its factor *)
let kelvin_factor u =
  if u = "K" || u = "kel" then Some 1.
  else List.find_map (fun (p, pv) -> if u = p ^ "K" || u = p ^ "kel" then Some pv else None) decimal_prefixes

let is_temp u = List.mem u temperatures || kelvin_factor u <> None

let convert x from into =
  if is_temp from || is_temp into then (
    if not (is_temp from && is_temp into) then raise (E e_na);
    let k = match kelvin_factor from with Some f -> x *. f | None -> to_kelvin from x in
    match kelvin_factor into with Some f -> k /. f | None -> of_kelvin into k)
  else
    match unit_of from, unit_of into with
    | Some (g, f), Some (h, t) when g = h -> x *. f /. t
    | _ -> raise (E e_na)

(* ---- EUROCONVERT: the euro's fixed rates (Council of the European Union), and each currency's decimals ---- *)

let euro_rates =
  [ "EUR", (1., 2); "ATS", (13.7603, 2); "BEF", (40.3399, 0); "DEM", (1.95583, 2); "ESP", (166.386, 0); "FIM", (5.94573, 2);
    "FRF", (6.55957, 2); "IEP", (0.787564, 2); "ITL", (1936.27, 0); "LUF", (40.3399, 0); "NLG", (2.20371, 2); "PTE", (200.482, 2);
    "GRD", (340.750, 2); "SIT", (239.640, 2); "MTL", (0.429300, 2); "CYP", (0.585274, 2); "SKK", (30.1260, 2); "EEK", (15.6466, 2);
    "LVL", (0.702804, 2); "LTL", (3.45280, 2); "HRK", (7.53450, 2); "BGN", (1.95583, 2) ]

let round_to d x = match round_num Half (F x) d with F f -> f | _ -> x

let euroconvert args =
  let n = fnum (List.hd args) in
  let cur i = match List.nth args i with Val (Text s, _) -> String.uppercase_ascii (String.trim s) | _ -> raise (E e_value) in
  let from = cur 1 and into = cur 2 in
  let full = match arg_opt args 3 Blank with Blank -> false | v -> to_bool v in
  let tri = match arg_opt args 4 Blank with Blank -> None | v -> let p = int_of v in if p < 3 then raise (E e_value) else Some p in
  match List.assoc_opt from euro_rates, List.assoc_opt into euro_rates with
  | Some (rf, _), Some (rt, dt) ->
    if from = into then n
    else
      let eur = n /. rf in
      let eur = match tri with Some p -> round_to p eur | None -> eur in
      let r = eur *. rt in
      if full then r else round_to dt r
  | _ -> raise (E e_value)

(* ---- the table ---- *)

let rand_state = lazy (Random.State.make_self_init ())

let () =
  lifted "ABS" ~min:1 ~max:1 (fun _ -> function
    | [ x ] -> (match to_num x with I i -> if i = min_int then float (-.float_of_int i) else int (abs i) | M (u, s) -> if u = min_int then Err e_num else money (abs u) s | n -> float (Float.abs (to_float n)))
    | _ -> Err e_value);
  f1 "ACOS" acos;
  f1 "ACOSH" (fun x -> if x < 1. then nan else Float.acosh x);
  f1 "ACOT" (fun x -> (pi /. 2.) -. atan x);
  f1 "ACOTH" (fun x -> if Float.abs x <= 1. then nan else 0.5 *. log ((x +. 1.) /. (x -. 1.)));
  f1 "ASIN" asin;
  f1 "ASINH" Float.asinh;
  f1 "ATAN" atan;
  f2 "ATAN2" (fun x y -> if x = 0. && y = 0. then raise (E e_div0) else Float.atan2 y x);
  f1 "ATANH" (fun x -> if Float.abs x >= 1. then nan else Float.atanh x);
  let bessel name f =
    lifted name ~min:2 ~max:2 (fun c -> function [ x; n ] -> let x = fnum x in let n = int_of n in float (f c x n) | _ -> Err e_value)
  in
  bessel "BESSELI" bessel_i;
  bessel "BESSELJ" bessel_j;
  bessel "BESSELK" bessel_k;
  bessel "BESSELY" bessel_y;
  lifted "COMBIN" ~min:2 ~max:2 (fun c -> function [ n; k ] -> let n = int_of n in let k = int_of k in whole (combin c n k) | _ -> Err e_value);
  lifted "COMBINA" ~min:2 ~max:2 (fun c -> function
    | [ n; k ] -> let n = int_of n in let k = int_of k in if n < 0 || k < 0 then Err e_num else if n = 0 && k = 0 then int 1 else whole (combin c (n + k - 1) k)
    | _ -> Err e_value);
  lifted "CONVERT" ~min:3 ~max:3 (fun c -> function
    (* a unit is looked up with each of the prefixes *)
    | [ x; f; t ] -> steps c 6; let n = fnum x in let f = to_text c.env.zone f in let t = to_text c.env.zone t in float (convert n f t)
    | _ -> Err e_value);
  f1 "COS" cos;
  f1 "COSH" cosh;
  inv "COT" tan;
  inv "COTH" tanh;
  inv "CSC" sin;
  inv "CSCH" sinh;
  f1 "DEGREES" (fun x -> x *. 180. /. pi);
  lifted "DELTA" ~min:1 ~max:2 (fun _ args -> let x = fnum (List.hd args) in let y = fnum (arg_opt args 1 (int 0)) in int (if x = y then 1 else 0));
  lifted "ERF" ~min:1 ~max:2 (fun _ args ->
      let lo = fnum (List.hd args) in
      match List.nth_opt args 1 with Some hi -> let hi = fnum hi in float (Float.erf hi -. Float.erf lo) | None -> float (Float.erf lo));
  f1 "ERFC" Float.erfc;
  lifted "EUROCONVERT" ~min:3 ~max:5 (fun _ args -> float (euroconvert args));
  even_odd "EVEN" false;
  even_odd "ODD" true;
  f1 "EXP" exp;
  lifted "FACT" ~min:1 ~max:1 (fun c -> function [ n ] -> whole (fact c (int_of n)) | _ -> Err e_value);
  lifted "FACTDOUBLE" ~min:1 ~max:1 (fun c -> function [ n ] -> whole (factdouble c (int_of n)) | _ -> Err e_value);
  f1 "GAMMA" gamma;
  f1 "GAMMALN" gammaln;
  reg "GCD" ~min:1 ~max:Fx_lib.many
    (Strict (fun _ args ->
         try
           let l = List.map (fun n -> let f = Float.trunc (to_float n) in if f < 0. || f > 9e15 then raise (E e_num) else int_of_float f) (numbers args) in
           int (List.fold_left gcd 0 l)
         with E e -> Err e));
  reg "LCM" ~min:1 ~max:Fx_lib.many
    (Strict (fun _ args ->
         try
           let l = List.map (fun n -> let f = Float.trunc (to_float n) in if f < 0. || f > 9e15 then raise (E e_num) else int_of_float f) (numbers args) in
           if List.mem 0 l then int 0
           else whole (List.fold_left (fun a b -> let g = gcd (int_of_float a) b in a /. float_of_int g *. float_of_int b) 1. l)
         with E e -> Err e));
  lifted "GESTEP" ~min:1 ~max:2 (fun _ args -> let x = fnum (List.hd args) in let s = fnum (arg_opt args 1 (int 0)) in int (if x >= s then 1 else 0));
  f1 "LN" (fun x -> if x <= 0. then nan else log x);
  lifted "LOG" ~min:1 ~max:2 (fun _ args ->
      let x = fnum (List.hd args) in
      let b = match arg_opt args 1 Blank with Blank -> 10. | v -> fnum v in
      (* base 10 and 2 by their own functions, exact on their powers: LOG(1000) is 3, not 2.9999999999999996 *)
      if x <= 0. || b <= 0. then Err e_num
      else if b = 1. then Err e_div0
      else if b = 10. then float (log10 x)
      else if b = 2. then float (Float.log2 x)
      else
        (* the whole number next to the quotient when it is the power: LOG(125, 5) is 3 *)
        let r = log x /. log b in
        let k = Float.round r in
        float (if Float.abs (r -. k) < 1e-9 && (Float.pow b k = x || Float.pow b (-.k) = 1. /. x) then k else r));
  f1 "LOG10" (fun x -> if x <= 0. then nan else log10 x);
  lifted "MOD" ~min:2 ~max:2 (fun _ -> function
    | [ a; b ] -> (
      let a = to_num a in
      let b = to_num b in
      match a, b with
      | _ when is_zero b -> Err e_div0
      | I x, I y -> int (x - (y * floor_div x y))
      | (I _ | M _), (I _ | M _) ->
        let s = (match a with M (_, s) -> s | _ -> 0) and t = (match b with M (_, t) -> t | _ -> 0) in
        let k = max s t in
        let x = match a with I i -> rescale i 0 k | M (u, s) -> rescale u s k | _ -> None in
        let y = match b with I i -> rescale i 0 k | M (u, t) -> rescale u t k | _ -> None in
        (match x, y with Some x, Some y -> money (x - (y * floor_div x y)) k | _ -> Err e_num)
      | _ ->
        let x = to_float a and y = to_float b in
        float (x -. (y *. Float.floor (snap (x /. y)))))
    | _ -> Err e_value);
  reg "MULTINOMIAL" ~min:1 ~max:Fx_lib.many
    (Strict (fun c args ->
         try
           let l = List.map (fun n -> let f = Float.trunc (to_float n) in if f < 0. || f > 1e15 then raise (E e_num) else int_of_float f) (numbers args) in
           let total = ref 0 and r = ref 1. in
           List.iter (fun k -> total := !total + k; if !total > 1_000_000_000_000_000 then raise (E e_num); r := !r *. combin c !total k; if not (Float.is_finite !r) then raise (E e_num)) l;
           whole !r
         with E e -> Err e));
  reg "PI" ~min:0 ~max:0 (Strict (fun _ _ -> float pi));
  lifted "POWER" ~min:2 ~max:2 (fun _ -> function [ a; b ] -> let x = to_num a in let y = to_num b in of_num (pow x y) | _ -> Err e_value);
  reg "PRODUCT" ~min:1 ~max:Fx_lib.many (Strict (fun _ args -> try of_num (product_nums (numbers args)) with E e -> Err e));
  lifted "QUOTIENT" ~min:2 ~max:2 (fun _ -> function
    | [ a; b ] -> let x = fnum a in let y = fnum b in if y = 0. then Err e_div0 else whole (Float.trunc (snap (x /. y)))
    | _ -> Err e_value);
  f1 "RADIANS" (fun x -> x *. pi /. 180.);
  reg ~volatile:true "RAND" ~min:0 ~max:0 (Strict (fun _ _ -> float (Random.State.float (Lazy.force rand_state) 1.)));
  reg ~volatile:true "RANDBETWEEN" ~min:2 ~max:2 (Lifted (fun _ -> function
    | [ a; b ] ->
      let lo = Float.ceil (fnum a) and hi = Float.floor (fnum b) in
      if lo > hi then Err e_num else whole (lo +. Float.floor (Random.State.float (Lazy.force rand_state) (hi -. lo +. 1.)))
    | _ -> Err e_value));
  inv "SEC" cos;
  inv "SECH" cosh;
  reg "SERIESSUM" ~min:4 ~max:4
    (Strict (fun _ -> function
       | [ x; n; m; coefs ] -> (
         try
           let x = fnum x and n = fnum n and m = fnum m in
           let cs = floats [ coefs ] in
           float (snd (List.fold_left (fun (i, s) a -> i + 1, s +. (a *. Float.pow x (n +. (float_of_int i *. m)))) (0, 0.) cs))
         with E e -> Err e)
       | _ -> Err e_value));
  lifted "SIGN" ~min:1 ~max:1 (fun _ -> function [ x ] -> let f = fnum x in int (if f > 0. then 1 else if f < 0. then -1 else 0) | _ -> Err e_value);
  f1 "SIN" sin;
  f1 "SINH" sinh;
  f1 "SQRT" (fun x -> if x < 0. then nan else sqrt x);
  f1 "SQRTPI" (fun x -> if x < 0. then nan else sqrt (x *. pi));
  reg "SUBTOTAL" ~min:2 ~max:Fx_lib.many (Strict subtotal);
  reg "SUM" ~min:1 ~max:Fx_lib.many (Strict (fun _ args -> try of_num (sum_nums (numbers args)) with E e -> Err e));
  reg "SUMIF" ~min:2 ~max:3
    (Strict (fun c args ->
         try
           let range = List.hd args and crit = List.nth args 1 in
           let sums = match List.nth_opt args 2 with Some s -> s | None -> range in
           Fx_criteria.same_shape range [ sums ];
           let cs = cells_of sums in
           Fx_criteria.with_criteria c [ (range, crit) ] (fun hits ->
               let t = ref (I 0) in
               Array.iteri (fun i h -> if h then match cs.(i) with Err e -> raise (E e) | Val ((Int _ | Float _ | Money _ | Date _), _) as v -> t := add !t (to_num v) | _ -> ()) hits;
               of_num !t)
         with E e -> Err e));
  reg "SUMIFS" ~min:3 ~max:Fx_lib.many
    (Strict (fun c -> function
       | sums :: rest -> (
         try
           let ps = Fx_criteria.pairs rest in
           Fx_criteria.same_shape sums (List.map fst ps);
           let cs = cells_of sums in
           Fx_criteria.with_criteria c ps (fun hits ->
               let t = ref (I 0) in
               Array.iteri (fun i h -> if h then match cs.(i) with Err e -> raise (E e) | Val ((Int _ | Float _ | Money _ | Date _), _) as v -> t := add !t (to_num v) | _ -> ()) hits;
               of_num !t)
         with E e -> Err e)
       | [] -> Err e_value));
  reg "SUMPRODUCT" ~min:1 ~max:Fx_lib.many (Strict (fun _ args -> sumproduct args));
  reg "SUMSQ" ~min:1 ~max:Fx_lib.many
    (Strict (fun _ args -> try of_num (List.fold_left (fun s n -> add s (mul n n)) (I 0) (numbers args)) with E e -> Err e));
  let pairs name f =
    reg name ~min:2 ~max:2
      (Strict (fun _ -> function [ a; b ] -> (try float (List.fold_left (fun s (x, y) -> s +. f x y) 0. (paired a b)) with E e -> Err e) | _ -> Err e_value))
  in
  pairs "SUMX2MY2" (fun x y -> (x *. x) -. (y *. y));
  pairs "SUMX2PY2" (fun x y -> (x *. x) +. (y *. y));
  pairs "SUMXMY2" (fun x y -> (x -. y) *. (x -. y));
  f1 "TAN" tan;
  f1 "TANH" tanh;
  (* 6.17 rounding *)
  ceiling_floor "CEILING" true;
  ceiling_floor "FLOOR" false;
  lifted "INT" ~min:1 ~max:1 (fun _ -> function
    | [ x ] -> (match to_num x with I i -> int i | M (u, s) -> money (Zone.fdiv u pow10.(s) * pow10.(s)) s | n -> float (Float.floor (snap (to_float n))))
    | _ -> Err e_value);
  lifted "MROUND" ~min:2 ~max:2 (fun _ -> function
    | [ a; b ] ->
      let x = fnum a and m = fnum b in
      if m = 0. then int 0
      else if (x > 0. && m < 0.) || (x < 0. && m > 0.) then Err e_num
      else float (round_float Half (snap (x /. m)) *. m)
    | _ -> Err e_value);
  rounding "ROUND" Half;
  rounding "ROUNDDOWN" Down;
  rounding "ROUNDUP" Up;
  rounding "TRUNC" Down;
  (* 6.19 number representation *)
  lifted "ARABIC" ~min:1 ~max:1 (fun c -> function [ s ] -> int (arabic (to_text c.env.zone s)) | _ -> Err e_value);
  lifted "BASE" ~min:2 ~max:3 (fun _ args ->
      let x = int_of (List.hd args) and r = int_of (List.nth args 1) in
      let minlen = match arg_opt args 2 Blank with Blank -> None | v -> Some (int_of v) in
      if x < 0 || r < 2 || r > 36 || (match minlen with Some m -> m < 0 || m > max_places | None -> false) then Err e_num
      else let s = to_base x r in text (match minlen with Some m when m > String.length s -> String.make (m - String.length s) '0' ^ s | _ -> s));
  lifted "DECIMAL" ~min:2 ~max:2 (fun c -> function
    | [ s; r ] -> let s = to_text c.env.zone s in let r = int_of r in if r < 2 || r > 36 then Err e_num else whole (of_base s r)
    | _ -> Err e_value);
  lifted "ROMAN" ~min:1 ~max:2 (fun _ args ->
      let n = int_of (List.hd args) in
      let form = match arg_opt args 1 Blank with Blank -> 0 | Val (Bool true, _) -> 0 | Val (Bool false, _) -> 4 | v -> int_of v in
      text (roman n form));
  List.iter
    (fun (name, from, into) -> conversion name ~from ~into)
    [ "BIN2DEC", 2, 10; "BIN2HEX", 2, 16; "BIN2OCT", 2, 8; "DEC2BIN", 10, 2; "DEC2HEX", 10, 16; "DEC2OCT", 10, 8; "HEX2BIN", 16, 2;
      "HEX2DEC", 16, 10; "HEX2OCT", 16, 8; "OCT2BIN", 8, 2; "OCT2DEC", 8, 10; "OCT2HEX", 8, 16 ];
  (* 6.8 bit operations: whole numbers from 0 to 2^48 - 1 *)
  let limit = 1 lsl 48 in
  let bit_arg v = let f = fnum v in if f < 0. || f >= float_of_int limit || not (Float.is_integer f) then raise (E e_num) else int_of_float f in
  let bit2 name f = lifted name ~min:2 ~max:2 (fun _ -> function [ a; b ] -> let x = bit_arg a in let y = bit_arg b in int (f x y) | _ -> Err e_value) in
  bit2 "BITAND" ( land );
  bit2 "BITOR" ( lor );
  bit2 "BITXOR" ( lxor );
  let shift name dir =
    lifted name ~min:2 ~max:2 (fun _ -> function
      | [ a; s ] ->
        let x = bit_arg a and s = dir * int_of s in
        if s >= 0 then (if x = 0 then int 0 else if s >= 48 || x >= limit lsr s then Err e_num else int (x lsl s))
        else if -s >= 63 then int 0
        else int (x lsr -s)
      | _ -> Err e_value)
  in
  shift "BITLSHIFT" 1;
  shift "BITRSHIFT" (-1)
