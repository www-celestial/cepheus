(* The statistical functions (OpenFormula, ODF 1.3 Part 4, 6.18), category "stat", with Excel's AVERAGEIFS, MAXIFS
   and MINIFS; and the matrix functions (6.5: MDETERM, MINVERSE, MMULT, MUNIT), category "math", which share the
   linear algebra of LINEST.

   The distributions rest on two functions, as Apache Commons Math 3.6 computes them (Regularized Gamma and Beta;
   Apache License 2.0, Copyright 2001-2016 The Apache Software Foundation; the method only, the code is ours):
   - the regularized incomplete gamma P(a, x): its series below a + 1, Legendre's continued fraction above it, by
     Lentz's method (Press et al., Numerical Recipes, 6.2);
   - the regularized incomplete beta I_x(a, b): its continued fraction, by Lentz's method, on the side of x where it
     converges fast (Numerical Recipes, 6.4).
   Chi-square, F, t, gamma, beta, Poisson and binomial read them. The normal distribution reads erfc, and its inverse
   is Acklam's rational approximation refined by two Halley steps (full double precision). Every other inverse is
   found by bisection on its distribution, to the last bits.

   A sample is read as SUM reads its arguments (numbers of arrays, texts and logicals left out; an argument given alone
   converted); the "A" functions (AVERAGEA, MAXA...) count an array's texts as 0 and its logicals as 0 or 1. *)

open Fx_value

let reg ?volatile ?(category = "stat") name ~min ~max impl = Fx_lib.register ?volatile name ~category ~min ~max impl
let strict ?category name ~min ~max f = reg ?category name ~min ~max (Strict (fun c args -> try f c args with E e -> Err e))
let lifted name ~min ~max f = reg name ~min ~max (Lifted f)

let arg_opt args i = match List.nth_opt args i with Some Blank | None -> None | v -> v
let flag args i default = match arg_opt args i with Some v -> to_bool v | None -> default
let num args i default = match arg_opt args i with Some v -> fnum v | None -> default

let pi = Fx_math.pi
let gammaln = Fx_math.gammaln

(* a result that is no finite number *)
let check_num x = if Float.is_finite x then x else raise (E e_num)
let fail () = raise (E e_num)

(* ---- samples ---- *)

let sample args = Array.of_list (floats args)

let sample_a args =
  let acc = ref [] in
  List.iter
    (function
      | Arr a ->
        Array.iter
          (function
            | Val ((Int _ | Float _ | Money _ | Date _), _) as v -> acc := fnum v :: !acc
            | Val (Bool b, _) -> acc := (if b then 1. else 0.) :: !acc
            | Val (Text _, _) -> acc := 0. :: !acc
            | Err e -> raise (E e)
            | _ -> ())
          a.cells
      | Blank -> ()
      | Fn _ -> raise (E e_value)
      | v -> acc := fnum v :: !acc)
    args;
  Array.of_list (List.rev !acc)

let sum a = Array.fold_left ( +. ) 0. a
let mean a = if Array.length a = 0 then raise (E e_div0) else sum a /. float_of_int (Array.length a)

let var ~pop a =
  let n = Array.length a in
  let d = if pop then n else n - 1 in
  if d <= 0 then raise (E e_div0);
  let m = mean a in
  Array.fold_left (fun s x -> s +. ((x -. m) *. (x -. m))) 0. a /. float_of_int d

let sorted c a = sorting c (Array.length a); let a = Array.copy a in Array.sort Float.compare a; a

(* the numbers of a sample with their types kept (MAX, LARGE... give a Money or a Date back) *)
let typed c args = let l = Array.of_list (numbers args) in sorting c (Array.length l); Array.stable_sort compare_num l; l

(* the pairs (x, y) where both are numbers, of two arrays of one count (#N/A otherwise) *)
let pairs ys xs = Fx_math.paired xs ys

let moments ps =
  let n = float_of_int (List.length ps) in
  if n = 0. then raise (E e_div0);
  let mx = List.fold_left (fun s (x, _) -> s +. x) 0. ps /. n and my = List.fold_left (fun s (_, y) -> s +. y) 0. ps /. n in
  let sxx = List.fold_left (fun s (x, _) -> s +. ((x -. mx) ** 2.)) 0. ps
  and syy = List.fold_left (fun s (_, y) -> s +. ((y -. my) ** 2.)) 0. ps
  and sxy = List.fold_left (fun s (x, y) -> s +. ((x -. mx) *. (y -. my))) 0. ps in
  n, mx, my, sxx, syy, sxy

(* ---- the normal distribution ---- *)

let norm_cdf x = 0.5 *. Float.erfc (-.x /. Float.sqrt 2.)
let norm_pdf x = exp (-.x *. x /. 2.) /. Float.sqrt (2. *. pi)

(* the lower tail's quantile: Acklam's approximation (relative error 1.15e-9), then two Halley steps on the tail
   where the quantile lies (no cancellation near 1) *)
let norm_inv p =
  if not (p > 0. && p < 1.) then fail ();
  let a = [| -3.969683028665376e+01; 2.209460984245205e+02; -2.759285104469687e+02; 1.383577518672690e+02; -3.066479806614716e+01; 2.506628277459239e+00 |] in
  let b = [| -5.447609879822406e+01; 1.615858368580409e+02; -1.556989798598866e+02; 6.680131188771972e+01; -1.328068155288572e+01 |] in
  let c = [| -7.784894002430293e-03; -3.223964580411365e-01; -2.400758277161838e+00; -2.549732539343734e+00; 4.374664141464968e+00; 2.938163982698783e+00 |] in
  let d = [| 7.784695709041462e-03; 3.224671290700398e-01; 2.445134137142996e+00; 3.754408661907416e+00 |] in
  let tail q =
    (* q <= 0.5: the quantile of the lower tail, negative or 0 *)
    let x =
      if q < 0.02425 then
        let r = Float.sqrt (-2. *. log q) in
        (((((((c.(0) *. r) +. c.(1)) *. r) +. c.(2)) *. r +. c.(3)) *. r +. c.(4)) *. r +. c.(5))
        /. ((((((d.(0) *. r) +. d.(1)) *. r) +. d.(2)) *. r +. d.(3)) *. r +. 1.)
      else
        let r = q -. 0.5 in
        let s = r *. r in
        (((((((a.(0) *. s) +. a.(1)) *. s) +. a.(2)) *. s +. a.(3)) *. s +. a.(4)) *. s +. a.(5)) *. r
        /. (((((((b.(0) *. s) +. b.(1)) *. s) +. b.(2)) *. s +. b.(3)) *. s +. b.(4)) *. s +. 1.)
    in
    let halley x = let e = norm_cdf x -. q in let u = e *. Float.sqrt (2. *. pi) *. exp (x *. x /. 2.) in x -. (u /. (1. +. (x *. u /. 2.))) in
    halley (halley x)
  in
  if p <= 0.5 then tail p else -.tail (1. -. p)

(* ---- the regularized incomplete gamma and beta functions ---- *)

let eps = 1e-16
let tiny = 1e-300
let max_iter = 100_000

(* P(a, x) by its series, for x < a + 1 *)
let gamma_series cx a x =
  let ap = ref a and s = ref (1. /. a) in
  let del = ref !s and i = ref 0 in
  while Float.abs !del > Float.abs !s *. eps && !i < max_iter do
    ap := !ap +. 1.;
    del := !del *. x /. !ap;
    s := !s +. !del;
    incr i
  done;
  steps cx !i;
  !s *. exp (-.x +. (a *. log x) -. gammaln a)

(* Q(a, x) by Legendre's continued fraction (Lentz), for x >= a + 1 *)
let gamma_fraction cx a x =
  let b = ref (x +. 1. -. a) in
  let c = ref (1. /. tiny) and d = ref (1. /. !b) in
  let h = ref !d and i = ref 1 and fin = ref false in
  while (not !fin) && !i < max_iter do
    let an = -.float_of_int !i *. (float_of_int !i -. a) in
    b := !b +. 2.;
    d := (an *. !d) +. !b;
    if Float.abs !d < tiny then d := tiny;
    c := !b +. (an /. !c);
    if Float.abs !c < tiny then c := tiny;
    d := 1. /. !d;
    let del = !d *. !c in
    h := !h *. del;
    if Float.abs (del -. 1.) < eps then fin := true;
    incr i
  done;
  steps cx !i;
  exp (-.x +. (a *. log x) -. gammaln a) *. !h

let gamma_p cx a x = if x <= 0. then 0. else if x < a +. 1. then gamma_series cx a x else 1. -. gamma_fraction cx a x
let gamma_q cx a x = if x <= 0. then 1. else if x < a +. 1. then 1. -. gamma_series cx a x else gamma_fraction cx a x

(* the continued fraction of I_x(a, b) (Lentz) *)
let beta_fraction cx a b x =
  let qab = a +. b and qap = a +. 1. and qam = a -. 1. in
  let c = ref 1. and d = ref (1. -. (qab *. x /. qap)) in
  if Float.abs !d < tiny then d := tiny;
  d := 1. /. !d;
  let h = ref !d and m = ref 1 and fin = ref false in
  while (not !fin) && !m < max_iter do
    let m' = float_of_int !m in
    let m2 = 2. *. m' in
    let aa = m' *. (b -. m') *. x /. ((qam +. m2) *. (a +. m2)) in
    d := 1. +. (aa *. !d);
    if Float.abs !d < tiny then d := tiny;
    c := 1. +. (aa /. !c);
    if Float.abs !c < tiny then c := tiny;
    d := 1. /. !d;
    h := !h *. !d *. !c;
    let aa = -.(a +. m') *. (qab +. m') *. x /. ((a +. m2) *. (qap +. m2)) in
    d := 1. +. (aa *. !d);
    if Float.abs !d < tiny then d := tiny;
    c := 1. +. (aa /. !c);
    if Float.abs !c < tiny then c := tiny;
    d := 1. /. !d;
    let del = !d *. !c in
    h := !h *. del;
    if Float.abs (del -. 1.) < eps then fin := true;
    incr m
  done;
  steps cx !m;
  !h

(* I_x(a, b), and its complement 1 - I_x(a, b) computed without cancellation *)
let beta_both cx x a b =
  if x <= 0. then 0., 1.
  else if x >= 1. then 1., 0.
  else
    let front = exp (gammaln (a +. b) -. gammaln a -. gammaln b +. (a *. log x) +. (b *. Float.log1p (-.x))) in
    if x < (a +. 1.) /. (a +. b +. 2.) then let v = front *. beta_fraction cx a b x /. a in v, 1. -. v
    else let w = front *. beta_fraction cx b a (1. -. x) /. b in 1. -. w, w

let beta_reg cx x a b = fst (beta_both cx x a b)

(* ---- distributions ---- *)

let t_right cx t df = let x = df /. (df +. (t *. t)) in let tail = 0.5 *. beta_reg cx x (df /. 2.) 0.5 in if t >= 0. then tail else 1. -. tail
let t_pdf t df = exp (gammaln ((df +. 1.) /. 2.) -. gammaln (df /. 2.)) /. Float.sqrt (df *. pi) *. ((1. +. (t *. t /. df)) ** (-.(df +. 1.) /. 2.))

let f_left cx x d1 d2 = if x <= 0. then 0. else beta_reg cx (d1 *. x /. ((d1 *. x) +. d2)) (d1 /. 2.) (d2 /. 2.)
let f_right cx x d1 d2 = if x <= 0. then 1. else beta_reg cx (d2 /. (d2 +. (d1 *. x))) (d2 /. 2.) (d1 /. 2.)

let f_pdf x d1 d2 =
  if x < 0. then 0.
  else
    exp
      ((d1 /. 2. *. log (d1 /. d2)) +. ((d1 /. 2. -. 1.) *. log x) -. ((d1 +. d2) /. 2. *. log (1. +. (d1 *. x /. d2)))
       -. (gammaln (d1 /. 2.) +. gammaln (d2 /. 2.) -. gammaln ((d1 +. d2) /. 2.)))

let gamma_pdf x a b =
  if x < 0. then 0. else if x = 0. then (if a = 1. then 1. /. b else if a < 1. then fail () else 0.)
  else exp (((a -. 1.) *. log x) -. (x /. b) -. (a *. log b) -. gammaln a)

let beta_pdf x a b =
  if x < 0. || x > 1. then 0.
  else exp (((a -. 1.) *. log x) +. ((b -. 1.) *. Float.log1p (-.x)) -. (gammaln a +. gammaln b -. gammaln (a +. b)))

(* the x where an increasing [f] (a distribution) reaches p, between lo and hi (hi doubled while f stays below p, when
   the support has no end), by bisection to the last bits *)
let invert cx ?(lo = 0.) ?hi f p =
  let hi =
    match hi with
    | Some h -> h
    | None ->
      let h = ref (Float.max 1. (lo +. 1.)) in
      while f !h < p do step cx; h := !h *. 2.; if !h > 1e300 then fail () done;
      !h
  in
  let lo = ref lo and hi = ref hi and i = ref 0 in
  while !i < 2200 && (let m = !lo +. ((!hi -. !lo) /. 2.) in m > !lo && m < !hi) do
    let m = !lo +. ((!hi -. !lo) /. 2.) in
    step cx;
    if f m < p then lo := m else hi := m;
    incr i
  done;
  !lo +. ((!hi -. !lo) /. 2.)

let lncomb n k = gammaln (n +. 1.) -. gammaln (k +. 1.) -. gammaln (n -. k +. 1.)

(* a binomial probability: exact counts where they fit a float *)
let binom_pmf cx k n p =
  if k < 0 || k > n then 0.
  else if p = 0. then (if k = 0 then 1. else 0.)
  else if p = 1. then (if k = n then 1. else 0.)
  else begin
    step cx;
    let ways = Fx_math.combin cx n k in
    if Float.is_finite ways && ways < 1e300 then ways *. (p ** float_of_int k) *. ((1. -. p) ** float_of_int (n - k))
    else exp (lncomb (float_of_int n) (float_of_int k) +. (float_of_int k *. log p) +. (float_of_int (n - k) *. Float.log1p (-.p)))
  end

let binom_cdf cx k n p = if k < 0 then 0. else if k >= n then 1. else if n <= 1000 then (let s = ref 0. in for i = 0 to k do s := !s +. binom_pmf cx i n p done; Float.min 1. !s) else beta_reg cx (1. -. p) (float_of_int (n - k)) (float_of_int (k + 1))

let poisson_pmf k l = if k < 0 then 0. else if l = 0. then (if k = 0 then 1. else 0.) else exp ((float_of_int k *. log l) -. l -. gammaln (float_of_int k +. 1.))
let poisson_cdf cx k l = if k < 0 then 0. else if l = 0. then 1. else gamma_q cx (float_of_int k +. 1.) l

let hyp_pmf x n m nn = if x < max 0 (n - nn + m) || x > min n m then 0. else exp (lncomb (float_of_int m) (float_of_int x) +. lncomb (float_of_int (nn - m)) (float_of_int (n - x)) -. lncomb (float_of_int nn) (float_of_int n))

(* whole-number arguments, truncated *)
let ia v = int_of v

(* ---- least squares (LINEST, LOGEST, TREND, GROWTH) ---- *)

(* the inverse of a square matrix by Gauss-Jordan with partial pivoting; None when it is singular *)
let inverse (m : float array array) =
  let n = Array.length m in
  let a = Array.init n (fun i -> Array.append (Array.copy m.(i)) (Array.init n (fun j -> if i = j then 1. else 0.))) in
  let scale = Array.fold_left (fun s r -> Array.fold_left (fun s x -> Float.max s (Float.abs x)) s r) 0. m in
  try
    for col = 0 to n - 1 do
      let piv = ref col in
      for r = col + 1 to n - 1 do if Float.abs a.(r).(col) > Float.abs a.(!piv).(col) then piv := r done;
      if Float.abs a.(!piv).(col) <= 1e-13 *. Float.max scale 1e-300 then raise Exit;
      let t = a.(col) in
      a.(col) <- a.(!piv);
      a.(!piv) <- t;
      let p = a.(col).(col) in
      Array.iteri (fun j x -> a.(col).(j) <- x /. p) a.(col);
      for r = 0 to n - 1 do
        if r <> col then
          let f = a.(r).(col) in
          if f <> 0. then Array.iteri (fun j x -> a.(r).(j) <- x -. (f *. a.(col).(j))) a.(r)
      done
    done;
    Some (Array.map (fun r -> Array.sub r n n) a)
  with Exit -> None

let det (m : float array array) =
  let n = Array.length m in
  let a = Array.map Array.copy m in
  let d = ref 1. in
  (try
     for col = 0 to n - 1 do
       let piv = ref col in
       for r = col + 1 to n - 1 do if Float.abs a.(r).(col) > Float.abs a.(!piv).(col) then piv := r done;
       if a.(!piv).(col) = 0. then (d := 0.; raise Exit);
       if !piv <> col then (let t = a.(col) in a.(col) <- a.(!piv); a.(!piv) <- t; d := -. !d);
       d := !d *. a.(col).(col);
       for r = col + 1 to n - 1 do
         let f = a.(r).(col) /. a.(col).(col) in
         for j = col to n - 1 do a.(r).(j) <- a.(r).(j) -. (f *. a.(col).(j)) done
       done
     done
   with Exit -> ());
  !d

(* an array as a matrix of numbers (#VALUE! for any other cell) *)
let matrix v =
  let r, k = shape v in
  let cs = cells_of v in
  Array.init r (fun i -> Array.init k (fun j -> match cs.((i * k) + j) with Val ((Int _ | Float _ | Money _ | Date _), _) as x -> fnum x | Err e -> raise (E e) | _ -> raise (E e_value)))

let of_matrix c (m : float array array) =
  let r = Array.length m in
  let k = if r = 0 then 0 else Array.length m.(0) in
  make c r k (Array.init (r * k) (fun i -> float m.(i / k).(i mod k)))

(* the known values: y as a vector, x as its columns (one variable each), oriented as Excel reads them: a column y
   takes x's columns as variables, a row y x's rows *)
let design ys xs =
  let ry, ky = shape ys in
  let y = Array.concat (Array.to_list (matrix ys)) in
  let n = Array.length y in
  let vars =
    match xs with
    | None -> [| Array.init n (fun i -> float_of_int (i + 1)) |]
    | Some xs ->
      let rx, kx = shape xs in
      let m = matrix xs in
      if ky = 1 && rx = ry then Array.init kx (fun j -> Array.init rx (fun i -> m.(i).(j)))
      else if ry = 1 && kx = ky then Array.init rx (fun i -> Array.copy m.(i))
      else if rx * kx = n then [| Array.concat (Array.to_list m) |]
      else raise (E e_ref)
  in
  y, vars, ry = 1 && ky > 1

(* least squares: the coefficients (one a variable, then the constant) and the statistics of Excel's LINEST *)
type fit = { coef : float array; b : float; se : float array; se_b : float; r2 : float; se_y : float; f : float; df : int; ssreg : float; ssresid : float }

let fit c y vars const =
  let n = Array.length y and k = Array.length vars in
  let p = k + if const then 1 else 0 in
  (* the normal equations, n p^2, their inverse, p^3, and the residuals, n p *)
  work c ((float_of_int n *. float_of_int p *. float_of_int (p + 1)) +. (float_of_int p ** 3.));
  let row i = Array.init p (fun j -> if j < k then vars.(j).(i) else 1.) in
  let xtx = Array.make_matrix p p 0. and xty = Array.make p 0. in
  for i = 0 to n - 1 do
    let r = row i in
    for a = 0 to p - 1 do
      xty.(a) <- xty.(a) +. (r.(a) *. y.(i));
      for b = 0 to p - 1 do xtx.(a).(b) <- xtx.(a).(b) +. (r.(a) *. r.(b)) done
    done
  done;
  match inverse xtx with
  | None -> raise (E e_num)
  | Some inv ->
    let beta = Array.init p (fun a -> Array.fold_left ( +. ) 0. (Array.mapi (fun b x -> x *. xty.(b)) inv.(a))) in
    let pred i = let r = row i in Array.fold_left ( +. ) 0. (Array.mapi (fun j x -> x *. beta.(j)) r) in
    let ybar = mean y in
    let ssresid = ref 0. and ssreg = ref 0. in
    for i = 0 to n - 1 do
      let yh = pred i in
      ssresid := !ssresid +. ((y.(i) -. yh) ** 2.);
      ssreg := !ssreg +. (if const then (yh -. ybar) ** 2. else yh *. yh)
    done;
    let df = n - p in
    let se_y = if df > 0 then Float.sqrt (!ssresid /. float_of_int df) else nan in
    let total = !ssreg +. !ssresid in
    let se a = Float.sqrt (inv.(a).(a) *. se_y *. se_y) in
    {
      coef = Array.sub beta 0 k;
      b = (if const then beta.(k) else 0.);
      se = Array.init k se;
      se_b = (if const then se k else nan);
      r2 = (if total = 0. then 1. else !ssreg /. total);
      se_y;
      f = (if df > 0 && !ssresid > 0. then !ssreg /. float_of_int k /. (!ssresid /. float_of_int df) else nan);
      df;
      ssreg = !ssreg;
      ssresid = !ssresid;
    }

let linest c ~log_y args =
  let ys = List.hd args in
  let xs = arg_opt args 1 in
  let const = flag args 2 true and stats = flag args 3 false in
  let y, vars, _ = design ys xs in
  let y = if log_y then Array.map (fun v -> if v <= 0. then raise (E e_num) else log v) y else y in
  let r = fit c y vars const in
  let k = Array.length vars in
  let out x = if log_y then exp x else x in
  let first = Array.init (k + 1) (fun j -> if j < k then out r.coef.(k - 1 - j) else out r.b) in
  let cell x = if Float.is_finite x then float x else Err e_na in
  if not stats then make c 1 (k + 1) (Array.map float first)
  else
    let na = Err e_na in
    let rows =
      [| Array.map float first;
         Array.init (k + 1) (fun j -> if j < k then cell r.se.(k - 1 - j) else cell r.se_b);
         Array.init (k + 1) (fun j -> if j = 0 then cell r.r2 else if j = 1 then cell r.se_y else na);
         Array.init (k + 1) (fun j -> if j = 0 then cell r.f else if j = 1 then int r.df else na);
         Array.init (k + 1) (fun j -> if j = 0 then cell r.ssreg else if j = 1 then cell r.ssresid else na) |]
    in
    make c 5 (k + 1) (Array.concat (Array.to_list rows))

let trend c ~log_y args =
  let ys = List.hd args in
  let xs = arg_opt args 1 in
  let const = flag args 3 true in
  let y, vars, by_row = design ys xs in
  let y = if log_y then Array.map (fun v -> if v <= 0. then raise (E e_num) else log v) y else y in
  let r = fit c y vars const in
  let k = Array.length vars in
  let at point = let v = r.b +. Array.fold_left ( +. ) 0. (Array.mapi (fun j x -> x *. r.coef.(j)) point) in float (if log_y then exp v else v) in
  match arg_opt args 2 with
  | None ->
    let n = Array.length y in
    let cells = Array.init n (fun i -> at (Array.init k (fun j -> vars.(j).(i)))) in
    let ry, ky = shape ys in
    make c ry ky cells
  | Some nx ->
    let rn, kn = shape nx in
    let m = matrix nx in
    if k = 1 then make c rn kn (Array.init (rn * kn) (fun i -> at [| m.(i / kn).(i mod kn) |]))
    else if by_row then (if rn <> k then raise (E e_ref); make c 1 kn (Array.init kn (fun j -> at (Array.init k (fun v -> m.(v).(j))))))
    else (if kn <> k then raise (E e_ref); make c rn 1 (Array.init rn (fun i -> at m.(i))))

(* ---- ranks and percentiles ---- *)

(* the p-th percentile of the sorted s *)
let percentile_of s p =
  let n = Array.length s in
  if n = 0 || p < 0. || p > 1. then fail ();
  let r = p *. float_of_int (n - 1) in
  let i = int_of_float (Float.floor r) in
  if i >= n - 1 then s.(n - 1) else s.(i) +. ((r -. float_of_int i) *. (s.(i + 1) -. s.(i)))

let percentrank c a x sig_ =
  let s = sorted c a in
  let n = Array.length s in
  if n = 0 || sig_ < 1 then fail ();
  if x < s.(0) || x > s.(n - 1) then raise (E e_na);
  let rank =
    if n = 1 then 1.
    else
      let below = Array.fold_left (fun k v -> if v < x then k + 1 else k) 0 s in
      if Array.exists (fun v -> v = x) s then float_of_int below /. float_of_int (n - 1)
      else
        (* between s.(below - 1) and s.(below) *)
        let lo = s.(below - 1) and hi = s.(below) in
        (float_of_int (below - 1) +. ((x -. lo) /. (hi -. lo))) /. float_of_int (n - 1)
  in
  let f = 10. ** float_of_int sig_ in
  Float.floor ((rank *. f) +. 1e-9) /. f

(* the cell of a number array that a k-th function picks: k an array gives an array *)
let kth c args pick =
  let data = typed c [ List.hd args ] in
  let n = Array.length data in
  let one k = let k = int_of_float (Float.ceil (fnum k)) in if k < 1 || k > n then Err e_num else of_num (pick data n k) in
  match List.nth args 1 with
  | Arr a -> make c a.rows a.cols (Array.map (fun x -> try one x with E e -> Err e) a.cells)
  | k -> one k

(* ---- the criteria functions ---- *)

let with_values c values ps f =
  Fx_criteria.same_shape values (List.map fst ps);
  let cs = cells_of values in
  Fx_criteria.with_criteria c ps (fun hits ->
      let acc = ref [] in
      Array.iteri (fun i h -> if h then match cs.(i) with Err e -> raise (E e) | Val ((Int _ | Float _ | Money _ | Date _), _) as v -> acc := to_num v :: !acc | _ -> ()) hits;
      f (List.rev !acc))

let average_of l = match l with [] -> Err e_div0 | l -> float (List.fold_left (fun s n -> s +. to_float n) 0. l /. float_of_int (List.length l))
let extreme ~max l = match l with [] -> int 0 | x :: r -> of_num (List.fold_left (fun a b -> if (compare_num b a > 0) = max && compare_num b a <> 0 then b else a) x r)

(* ---- the t-test ---- *)

let ttest c xs ys tails typ =
  if tails <> 1 && tails <> 2 then fail ();
  let p =
    match typ with
    | 1 ->
      let ps = Fx_math.paired xs ys in
      let d = Array.of_list (List.map (fun (x, y) -> x -. y) ps) in
      let n = float_of_int (Array.length d) in
      if n < 2. then raise (E e_div0);
      let t = mean d /. Float.sqrt (var ~pop:false d /. n) in
      t_right c (Float.abs t) (n -. 1.)
    | 2 | 3 ->
      let a = sample [ xs ] and b = sample [ ys ] in
      let n1 = float_of_int (Array.length a) and n2 = float_of_int (Array.length b) in
      if n1 < 2. || n2 < 2. then raise (E e_div0);
      let v1 = var ~pop:false a and v2 = var ~pop:false b in
      let t, df =
        if typ = 2 then
          let sp = (((n1 -. 1.) *. v1) +. ((n2 -. 1.) *. v2)) /. (n1 +. n2 -. 2.) in
          (mean a -. mean b) /. Float.sqrt (sp *. ((1. /. n1) +. (1. /. n2))), n1 +. n2 -. 2.
        else
          let s1 = v1 /. n1 and s2 = v2 /. n2 in
          (mean a -. mean b) /. Float.sqrt (s1 +. s2), ((s1 +. s2) ** 2.) /. (((s1 ** 2.) /. (n1 -. 1.)) +. ((s2 ** 2.) /. (n2 -. 1.)))
      in
      t_right c (Float.abs t) df
    | _ -> fail ()
  in
  float (if tails = 2 then Float.min 1. (2. *. p) else p)

let () =
  (* ---- averages and spreads ---- *)
  strict "AVERAGE" ~min:1 ~max:Fx_lib.many (fun _ args -> float (mean (sample args)));
  strict "AVERAGEA" ~min:1 ~max:Fx_lib.many (fun _ args -> float (mean (sample_a args)));
  strict "AVERAGEIF" ~min:2 ~max:3 (fun c args ->
      let range = List.hd args in
      let values = match arg_opt args 2 with Some v -> v | None -> range in
      with_values c values [ (range, List.nth args 1) ] average_of);
  strict "AVERAGEIFS" ~min:3 ~max:Fx_lib.many (fun c -> function values :: rest -> with_values c values (Fx_criteria.pairs rest) average_of | [] -> Err e_value);
  strict "MAXIFS" ~min:3 ~max:Fx_lib.many (fun c -> function values :: rest -> with_values c values (Fx_criteria.pairs rest) (extreme ~max:true) | [] -> Err e_value);
  strict "MINIFS" ~min:3 ~max:Fx_lib.many (fun c -> function values :: rest -> with_values c values (Fx_criteria.pairs rest) (extreme ~max:false) | [] -> Err e_value);
  strict "AVEDEV" ~min:1 ~max:Fx_lib.many (fun _ args -> let a = sample args in let m = mean a in float (mean (Array.map (fun x -> Float.abs (x -. m)) a)));
  strict "DEVSQ" ~min:1 ~max:Fx_lib.many (fun _ args -> let a = sample args in if a = [||] then int 0 else let m = mean a in float (sum (Array.map (fun x -> (x -. m) ** 2.) a)));
  strict "GEOMEAN" ~min:1 ~max:Fx_lib.many (fun _ args ->
      let a = sample args in
      if a = [||] || Array.exists (fun x -> x <= 0.) a then fail () else float (exp (mean (Array.map log a))));
  strict "HARMEAN" ~min:1 ~max:Fx_lib.many (fun _ args ->
      let a = sample args in
      if a = [||] || Array.exists (fun x -> x <= 0.) a then fail () else float (float_of_int (Array.length a) /. sum (Array.map (fun x -> 1. /. x) a)));
  strict "MEDIAN" ~min:1 ~max:Fx_lib.many (fun c args -> let a = sample args in if a = [||] then fail () else float (percentile_of (sorted c a) 0.5));
  strict "MODE" ~min:1 ~max:Fx_lib.many (fun c args ->
      let s = sorted c (sample args) in
      (* the smallest of the most frequent values (OpenFormula) *)
      let best = ref nan and best_n = ref 1 and i = ref 0 in
      let n = Array.length s in
      while !i < n do
        let j = ref !i in
        while !j < n && s.(!j) = s.(!i) do incr j done;
        if !j - !i > !best_n then (best := s.(!i); best_n := !j - !i);
        i := !j
      done;
      if Float.is_nan !best then Err e_na else float !best);
  strict "TRIMMEAN" ~min:2 ~max:2 (fun c args ->
      let s = sorted c (sample [ List.hd args ]) in
      let frac = fnum (List.nth args 1) in
      if frac < 0. || frac >= 1. then fail ();
      let n = Array.length s in
      if n = 0 then fail ();
      let k = int_of_float (Float.floor (float_of_int n *. frac /. 2.)) in
      float (mean (Array.sub s k (n - (2 * k)))));
  let spread name ~pop ~a ~sq = strict name ~min:1 ~max:Fx_lib.many (fun _ args -> let s = if a then sample_a args else sample args in let v = var ~pop s in float (if sq then Float.sqrt v else v)) in
  spread "STDEV" ~pop:false ~a:false ~sq:true;
  spread "STDEVA" ~pop:false ~a:true ~sq:true;
  spread "STDEVP" ~pop:true ~a:false ~sq:true;
  spread "STDEVPA" ~pop:true ~a:true ~sq:true;
  spread "VAR" ~pop:false ~a:false ~sq:false;
  spread "VARA" ~pop:false ~a:true ~sq:false;
  spread "VARP" ~pop:true ~a:false ~sq:false;
  spread "VARPA" ~pop:true ~a:true ~sq:false;
  strict "KURT" ~min:1 ~max:Fx_lib.many (fun _ args ->
      let a = sample args in
      let n = float_of_int (Array.length a) in
      if n < 4. then raise (E e_div0);
      let m = mean a and s = Float.sqrt (var ~pop:false a) in
      if s = 0. then raise (E e_div0);
      let q = sum (Array.map (fun x -> ((x -. m) /. s) ** 4.) a) in
      float ((n *. (n +. 1.) /. ((n -. 1.) *. (n -. 2.) *. (n -. 3.)) *. q) -. (3. *. ((n -. 1.) ** 2.) /. ((n -. 2.) *. (n -. 3.)))));
  strict "SKEW" ~min:1 ~max:Fx_lib.many (fun _ args ->
      let a = sample args in
      let n = float_of_int (Array.length a) in
      if n < 3. then raise (E e_div0);
      let m = mean a and s = Float.sqrt (var ~pop:false a) in
      if s = 0. then raise (E e_div0);
      float (n /. ((n -. 1.) *. (n -. 2.)) *. sum (Array.map (fun x -> ((x -. m) /. s) ** 3.) a)));
  strict "SKEWP" ~min:1 ~max:Fx_lib.many (fun _ args ->
      let a = sample args in
      let n = float_of_int (Array.length a) in
      if n < 3. then raise (E e_div0);
      let m = mean a and s = Float.sqrt (var ~pop:true a) in
      if s = 0. then raise (E e_div0);
      float (sum (Array.map (fun x -> ((x -. m) /. s) ** 3.) a) /. n));
  lifted "STANDARDIZE" ~min:3 ~max:3 (fun _ -> function
    | [ x; m; s ] -> let x = fnum x in let m = fnum m in let s = fnum s in if s <= 0. then Err e_num else float ((x -. m) /. s)
    | _ -> Err e_value);
  (* ---- extremes and order ---- *)
  strict "MAX" ~min:1 ~max:Fx_lib.many (fun _ args -> extreme ~max:true (numbers args));
  strict "MIN" ~min:1 ~max:Fx_lib.many (fun _ args -> extreme ~max:false (numbers args));
  strict "MAXA" ~min:1 ~max:Fx_lib.many (fun _ args -> let a = sample_a args in if a = [||] then int 0 else float (Array.fold_left Float.max neg_infinity a));
  strict "MINA" ~min:1 ~max:Fx_lib.many (fun _ args -> let a = sample_a args in if a = [||] then int 0 else float (Array.fold_left Float.min infinity a));
  strict "LARGE" ~min:2 ~max:2 (fun c args -> kth c args (fun d n k -> d.(n - k)));
  strict "SMALL" ~min:2 ~max:2 (fun c args -> kth c args (fun d _ k -> d.(k - 1)));
  strict "PERCENTILE" ~min:2 ~max:2 (fun c args ->
      (* sorted once, whatever the number of percentiles asked *)
      let s = sorted c (sample [ List.hd args ]) in
      lift c (function [ p ] -> float (percentile_of s (fnum p)) | _ -> Err e_value) [ List.nth args 1 ]);
  strict "QUARTILE" ~min:2 ~max:2 (fun c args ->
      let s = sorted c (sample [ List.hd args ]) in
      lift c (function [ q ] -> let q = int_of q in if q < 0 || q > 4 then Err e_num else float (percentile_of s (float_of_int q /. 4.)) | _ -> Err e_value) [ List.nth args 1 ]);
  strict "PERCENTRANK" ~min:2 ~max:3 (fun c args ->
      let a = sample [ List.hd args ] in
      let x = fnum (List.nth args 1) and s = match arg_opt args 2 with Some v -> int_of v | None -> 3 in
      float (percentrank c a x s));
  strict "RANK" ~min:2 ~max:3 (fun _ args ->
      let v = fnum (List.hd args) in
      let a = sample [ List.nth args 1 ] in
      let asc = match arg_opt args 2 with Some o -> fnum o <> 0. | None -> false in
      if not (Array.exists (fun x -> x = v) a) then Err e_na
      else int (1 + Array.fold_left (fun k x -> if (asc && x < v) || ((not asc) && x > v) then k + 1 else k) 0 a));
  strict "FREQUENCY" ~min:2 ~max:2 (fun c args ->
      let data = sample [ List.hd args ] and bins = sample [ List.nth args 1 ] in
      let nb = Array.length bins in
      (* the bins sorted, then each datum's found by halves *)
      sorting c nb;
      work c (float_of_int (Array.length data) *. Float.ceil (Float.log2 (float_of_int (nb + 1))));
      let order = Array.init nb Fun.id in
      Array.stable_sort (fun i j -> Float.compare bins.(i) bins.(j)) order;
      let counts = Array.make (nb + 1) 0 in
      Array.iter
        (fun x ->
          (* the first bin at or above x, in [lo, hi] *)
          let rec find lo hi = if lo = hi then lo else let m = (lo + hi) / 2 in if x <= bins.(order.(m)) then find lo m else find (m + 1) hi in
          let k = find 0 nb in
          let slot = if k = nb then nb else order.(k) in
          counts.(slot) <- counts.(slot) + 1)
        data;
      make c (nb + 1) 1 (Array.map int counts));
  (* ---- two samples ---- *)
  let two name f = strict name ~min:2 ~max:2 (fun _ -> function [ a; b ] -> float (check_num (f a b)) | _ -> Err e_value) in
  let correl ys xs = let n, _, _, sxx, syy, sxy = moments (pairs ys xs) in if n < 2. || sxx = 0. || syy = 0. then raise (E e_div0) else sxy /. Float.sqrt (sxx *. syy) in
  two "CORREL" correl;
  two "PEARSON" correl;
  two "RSQ" (fun ys xs -> let r = correl ys xs in r *. r);
  two "COVAR" (fun a b -> let n, _, _, _, _, sxy = moments (Fx_math.paired a b) in sxy /. n);
  two "SLOPE" (fun ys xs -> let _, _, _, sxx, _, sxy = moments (pairs ys xs) in if sxx = 0. then raise (E e_div0) else sxy /. sxx);
  two "INTERCEPT" (fun ys xs -> let _, mx, my, sxx, _, sxy = moments (pairs ys xs) in if sxx = 0. then raise (E e_div0) else my -. (sxy /. sxx *. mx));
  two "STEYX" (fun ys xs ->
      let n, _, _, sxx, syy, sxy = moments (pairs ys xs) in
      if n < 3. || sxx = 0. then raise (E e_div0) else Float.sqrt ((syy -. (sxy *. sxy /. sxx)) /. (n -. 2.)));
  strict "FORECAST" ~min:3 ~max:3 (fun c -> function
    | [ x; ys; xs ] ->
      let _, mx, my, sxx, _, sxy = moments (pairs ys xs) in
      if sxx = 0. then raise (E e_div0);
      let b = sxy /. sxx in
      lift c (function [ x ] -> float (my +. (b *. (fnum x -. mx))) | _ -> Err e_value) [ x ]
    | _ -> Err e_value);
  strict "LINEST" ~min:1 ~max:4 (fun c args -> linest c ~log_y:false args);
  strict "LOGEST" ~min:1 ~max:4 (fun c args -> linest c ~log_y:true args);
  strict "TREND" ~min:1 ~max:4 (fun c args -> trend c ~log_y:false args);
  strict "GROWTH" ~min:1 ~max:4 (fun c args -> trend c ~log_y:true args);
  (* ---- tests ---- *)
  strict "LEGACY.CHITEST" ~min:2 ~max:2 (fun c -> function
    | [ a; e ] ->
      let ra, ka = shape a and re, ke = shape e in
      if (ra, ka) <> (re, ke) then raise (E e_na);
      let ps = Fx_math.paired a e in
      let chi = List.fold_left (fun s (o, x) -> if x <= 0. then raise (E e_div0) else s +. (((o -. x) ** 2.) /. x)) 0. ps in
      let df = if ra > 1 && ka > 1 then (ra - 1) * (ka - 1) else (ra * ka) - 1 in
      if df < 1 then fail ();
      float (gamma_q c (float_of_int df /. 2.) (chi /. 2.))
    | _ -> Err e_value);
  strict "FTEST" ~min:2 ~max:2 (fun c -> function
    | [ a; b ] ->
      let a = sample [ a ] and b = sample [ b ] in
      if Array.length a < 2 || Array.length b < 2 then raise (E e_div0);
      let v1 = var ~pop:false a and v2 = var ~pop:false b in
      if v1 = 0. || v2 = 0. then raise (E e_div0);
      let d1 = float_of_int (Array.length a - 1) and d2 = float_of_int (Array.length b - 1) in
      let f = v1 /. v2 in
      float (Float.min 1. (2. *. Float.min (f_left c f d1 d2) (f_right c f d1 d2)))
    | _ -> Err e_value);
  strict "TTEST" ~min:4 ~max:4 (fun c -> function [ x; y; t; k ] -> ttest c x y (ia t) (ia k) | _ -> Err e_value);
  strict "ZTEST" ~min:2 ~max:3 (fun _ args ->
      let a = sample [ List.hd args ] in
      let mu = fnum (List.nth args 1) in
      let n = float_of_int (Array.length a) in
      let s = match arg_opt args 2 with Some v -> fnum v | None -> Float.sqrt (var ~pop:false a) in
      if s <= 0. then raise (E e_div0);
      float (1. -. norm_cdf ((mean a -. mu) /. (s /. Float.sqrt n))));
  strict "PROB" ~min:3 ~max:4 (fun _ args ->
      let ps = Fx_math.paired (List.hd args) (List.nth args 1) in
      let lo = fnum (List.nth args 2) in
      let hi = match arg_opt args 3 with Some v -> fnum v | None -> lo in
      if List.exists (fun (_, p) -> p < 0. || p > 1.) ps then fail ();
      if Float.abs (List.fold_left (fun s (_, p) -> s +. p) 0. ps -. 1.) > 1e-7 then fail ();
      float (List.fold_left (fun s (x, p) -> if x >= lo && x <= hi then s +. p else s) 0. ps));
  (* ---- the normal family ---- *)
  lifted "NORMDIST" ~min:3 ~max:4 (fun _ args ->
      let x = fnum (List.hd args) and m = fnum (List.nth args 1) and s = fnum (List.nth args 2) in
      if s <= 0. then fail ();
      let z = (x -. m) /. s in
      float (if flag args 3 true then norm_cdf z else norm_pdf z /. s));
  lifted "NORMINV" ~min:3 ~max:3 (fun _ -> function
    | [ p; m; s ] -> let p = fnum p in let m = fnum m in let s = fnum s in if s <= 0. then fail () else float (m +. (s *. norm_inv p))
    | _ -> Err e_value);
  lifted "LEGACY.NORMSDIST" ~min:1 ~max:1 (fun _ -> function [ x ] -> float (norm_cdf (fnum x)) | _ -> Err e_value);
  lifted "LEGACY.NORMSINV" ~min:1 ~max:1 (fun _ -> function [ p ] -> float (norm_inv (fnum p)) | _ -> Err e_value);
  lifted "GAUSS" ~min:1 ~max:1 (fun _ -> function [ x ] -> let x = fnum x in float (if x >= 0. then 0.5 -. (0.5 *. Float.erfc (x /. Float.sqrt 2.)) else norm_cdf x -. 0.5) | _ -> Err e_value);
  lifted "PHI" ~min:1 ~max:1 (fun _ -> function [ x ] -> float (norm_pdf (fnum x)) | _ -> Err e_value);
  lifted "LOGNORMDIST" ~min:1 ~max:4 (fun _ args ->
      let x = fnum (List.hd args) and m = num args 1 0. and s = num args 2 1. in
      let cum = flag args 3 true in
      if s <= 0. then fail ();
      if x <= 0. then (if cum then float 0. else fail ())
      else let z = (log x -. m) /. s in float (if cum then norm_cdf z else norm_pdf z /. (s *. x)));
  lifted "LOGINV" ~min:1 ~max:3 (fun _ args ->
      let p = fnum (List.hd args) and m = num args 1 0. and s = num args 2 1. in
      if s <= 0. then fail () else float (exp (m +. (s *. norm_inv p))));
  lifted "CONFIDENCE" ~min:3 ~max:3 (fun _ -> function
    | [ a; s; n ] ->
      let a = fnum a in
      let s = fnum s in
      let n = ia n in
      if a <= 0. || a >= 1. || s <= 0. || n < 1 then Err e_num else float (norm_inv (1. -. (a /. 2.)) *. s /. Float.sqrt (float_of_int n))
    | _ -> Err e_value);
  lifted "FISHER" ~min:1 ~max:1 (fun _ -> function [ r ] -> let r = fnum r in if r <= -1. || r >= 1. then Err e_num else float (0.5 *. log ((1. +. r) /. (1. -. r))) | _ -> Err e_value);
  lifted "FISHERINV" ~min:1 ~max:1 (fun _ -> function [ y ] -> float (Float.tanh (fnum y)) | _ -> Err e_value);
  (* ---- continuous distributions ---- *)
  lifted "EXPONDIST" ~min:2 ~max:3 (fun _ args ->
      let x = fnum (List.hd args) and l = fnum (List.nth args 1) in
      if x < 0. || l <= 0. then Err e_num else float (if flag args 2 true then -.Float.expm1 (-.l *. x) else l *. exp (-.l *. x)));
  lifted "WEIBULL" ~min:4 ~max:4 (fun _ -> function
    | [ x; k; l; cum ] ->
      let x = fnum x in
      let k = fnum k in
      let l = fnum l in
      if x < 0. || k <= 0. || l <= 0. then Err e_num
      else let t = (x /. l) ** k in float (if to_bool cum then -.Float.expm1 (-.t) else k /. l *. ((x /. l) ** (k -. 1.)) *. exp (-.t))
    | _ -> Err e_value);
  lifted "GAMMADIST" ~min:3 ~max:4 (fun c args ->
      let x = fnum (List.hd args) and a = fnum (List.nth args 1) and b = fnum (List.nth args 2) in
      if x < 0. || a <= 0. || b <= 0. then Err e_num else float (if flag args 3 true then gamma_p c a (x /. b) else gamma_pdf x a b));
  lifted "GAMMAINV" ~min:3 ~max:3 (fun c -> function
    | [ p; a; b ] ->
      let p = fnum p in
      let a = fnum a in
      let b = fnum b in
      if p < 0. || p >= 1. || a <= 0. || b <= 0. then Err e_num else if p = 0. then float 0. else float (b *. invert c (fun x -> gamma_p c a x) p)
    | _ -> Err e_value);
  lifted "BETADIST" ~min:3 ~max:6 (fun c args ->
      let x = fnum (List.hd args) and a = fnum (List.nth args 1) and b = fnum (List.nth args 2) in
      let lo = num args 3 0. and hi = num args 4 1. in
      if a <= 0. || b <= 0. || lo >= hi || x < lo || x > hi then Err e_num
      else let t = (x -. lo) /. (hi -. lo) in float (if flag args 5 true then beta_reg c t a b else beta_pdf t a b /. (hi -. lo)));
  lifted "BETAINV" ~min:3 ~max:5 (fun c args ->
      let p = fnum (List.hd args) and a = fnum (List.nth args 1) and b = fnum (List.nth args 2) in
      let lo = num args 3 0. and hi = num args 4 1. in
      if p < 0. || p > 1. || a <= 0. || b <= 0. || lo >= hi then Err e_num
      else float (lo +. ((hi -. lo) *. invert c ~hi:1. (fun x -> beta_reg c x a b) p)));
  let df_of v = let d = Float.trunc (fnum v) in if d < 1. || d > 1e10 then fail () else d in
  lifted "CHISQDIST" ~min:2 ~max:3 (fun c args ->
      let x = fnum (List.hd args) and k = fnum (List.nth args 1) in
      if k <= 0. then Err e_num
      else if flag args 2 true then float (gamma_p c (k /. 2.) (x /. 2.))
      else if x < 0. then float 0.
      else float (gamma_pdf x (k /. 2.) 2.));
  lifted "LEGACY.CHIDIST" ~min:2 ~max:2 (fun c -> function
    | [ x; k ] -> let x = fnum x in let k = df_of k in if x < 0. then Err e_num else float (gamma_q c (k /. 2.) (x /. 2.))
    | _ -> Err e_value);
  lifted "CHISQINV" ~min:2 ~max:2 (fun c -> function
    | [ p; k ] -> let p = fnum p in let k = fnum k in if p < 0. || p >= 1. || k <= 0. then Err e_num else if p = 0. then float 0. else float (2. *. invert c (fun x -> gamma_p c (k /. 2.) x) p)
    | _ -> Err e_value);
  lifted "LEGACY.CHIINV" ~min:2 ~max:2 (fun c -> function
    | [ p; k ] ->
      let p = fnum p in
      let k = df_of k in
      if p <= 0. || p > 1. then Err e_num else if p = 1. then float 0. else float (2. *. invert c (fun x -> -.gamma_q c (k /. 2.) x) (-.p))
    | _ -> Err e_value);
  lifted "FDIST" ~min:3 ~max:4 (fun c args ->
      let x = fnum (List.hd args) and d1 = fnum (List.nth args 1) and d2 = fnum (List.nth args 2) in
      if d1 <= 0. || d2 <= 0. then Err e_num else if flag args 3 true then float (f_left c x d1 d2) else float (f_pdf x d1 d2));
  lifted "LEGACY.FDIST" ~min:3 ~max:3 (fun c -> function
    | [ x; d1; d2 ] -> let x = fnum x in let d1 = df_of d1 in let d2 = df_of d2 in if x < 0. then Err e_num else float (f_right c x d1 d2)
    | _ -> Err e_value);
  lifted "FINV" ~min:3 ~max:3 (fun c -> function
    | [ p; d1; d2 ] ->
      let p = fnum p in
      let d1 = fnum d1 in
      let d2 = fnum d2 in
      if p < 0. || p >= 1. || d1 <= 0. || d2 <= 0. then Err e_num else if p = 0. then float 0. else float (invert c (fun x -> f_left c x d1 d2) p)
    | _ -> Err e_value);
  lifted "LEGACY.FINV" ~min:3 ~max:3 (fun c -> function
    | [ p; d1; d2 ] ->
      let p = fnum p in
      let d1 = df_of d1 in
      let d2 = df_of d2 in
      if p <= 0. || p > 1. then Err e_num else if p = 1. then float 0. else float (invert c (fun x -> -.f_right c x d1 d2) (-.p))
    | _ -> Err e_value);
  lifted "LEGACY.TDIST" ~min:3 ~max:3 (fun c -> function
    | [ x; k; t ] ->
      let x = fnum x in
      let k = df_of k in
      let t = ia t in
      if x < 0. || (t <> 1 && t <> 2) then Err e_num else float (float_of_int t *. t_right c x k)
    | _ -> Err e_value);
  lifted "TINV" ~min:2 ~max:2 (fun c -> function
    | [ p; k ] ->
      let p = fnum p in
      let k = df_of k in
      if p <= 0. || p > 1. then Err e_num else if p = 1. then float 0. else float (invert c (fun t -> -.(2. *. t_right c t k)) (-.p))
    | _ -> Err e_value);
  (* ---- discrete distributions ---- *)
  lifted "BINOMDIST" ~min:4 ~max:4 (fun c -> function
    | [ s; n; p; cum ] ->
      let s = ia s in
      let n = ia n in
      let p = fnum p in
      if s < 0 || s > n || p < 0. || p > 1. then Err e_num else float (if to_bool cum then binom_cdf c s n p else binom_pmf c s n p)
    | _ -> Err e_value);
  lifted "BINOM.DIST.RANGE" ~min:3 ~max:4 (fun c args ->
      let n = ia (List.hd args) and p = fnum (List.nth args 1) and s = ia (List.nth args 2) in
      let s2 = match arg_opt args 3 with Some v -> ia v | None -> s in
      if n < 0 || p < 0. || p > 1. || s < 0 || s > n || s2 < s || s2 > n then Err e_num
      else (steps c (s2 - s + 1); let t = ref 0. in for k = s to s2 do t := !t +. binom_pmf c k n p done; float (Float.min 1. !t)));
  lifted "CRITBINOM" ~min:3 ~max:3 (fun c -> function
    | [ n; p; a ] ->
      let n = ia n in
      let p = fnum p in
      let a = fnum a in
      if n < 0 || p < 0. || p > 1. || a < 0. || a > 1. then Err e_num
      else
        let k = ref 0 and cum = ref (binom_pmf c 0 n p) in
        while !cum < a && !k < n do step c; incr k; cum := !cum +. binom_pmf c !k n p done;
        int !k
    | _ -> Err e_value);
  lifted "HYPGEOMDIST" ~min:4 ~max:5 (fun c args ->
      let x = ia (List.hd args) and n = ia (List.nth args 1) and m = ia (List.nth args 2) and nn = ia (List.nth args 3) in
      if x < 0 || n < 0 || m < 0 || nn < 0 || n > nn || m > nn || x > min n m || x < max 0 (n - nn + m) then Err e_num
      else if flag args 4 false then (steps c (x - max 0 (n - nn + m) + 1); let t = ref 0. in for k = max 0 (n - nn + m) to x do t := !t +. hyp_pmf k n m nn done; float (Float.min 1. !t))
      else float (hyp_pmf x n m nn));
  lifted "NEGBINOMDIST" ~min:3 ~max:3 (fun _ -> function
    | [ x; r; p ] ->
      let x = ia x in
      let r = ia r in
      let p = fnum p in
      if x < 0 || r < 1 || p < 0. || p > 1. then Err e_num
      else if p = 0. then float 0.
      else if p = 1. then float (if x = 0 then 1. else 0.)
      else float (exp (lncomb (float_of_int (x + r - 1)) (float_of_int (r - 1)) +. (float_of_int r *. log p) +. (float_of_int x *. Float.log1p (-.p))))
    | _ -> Err e_value);
  lifted "POISSON" ~min:2 ~max:3 (fun c args ->
      let x = ia (List.hd args) and l = fnum (List.nth args 1) in
      if x < 0 || l < 0. then Err e_num else float (if flag args 2 true then poisson_cdf c x l else poisson_pmf x l));
  lifted "PERMUT" ~min:2 ~max:2 (fun c -> function
    | [ n; k ] ->
      let n = ia n in
      let k = ia k in
      (* a product of k factors at least 1, 2, ..., k: past 170 it passes the largest Float *)
      if n < 0 || k < 0 || k > n || k > 170 then Err e_num
      else (steps c k; let r = ref 1. in for i = n - k + 1 to n do r := !r *. float_of_int i done; float (check_num !r))
    | _ -> Err e_value);
  lifted "PERMUTATIONA" ~min:2 ~max:2 (fun _ -> function
    | [ n; k ] -> let n = ia n in let k = ia k in if n < 0 || k < 0 then Err e_num else float (check_num (float_of_int n ** float_of_int k))
    | _ -> Err e_value);
  (* ---- matrices (6.5) ---- *)
  let square v = let m = matrix v in let r, k = shape v in if r <> k || r = 0 then raise (E e_value) else m in
  (* Gauss's elimination: n^3 steps for an n x n matrix *)
  let cubed c m = let n = float_of_int (Array.length m) in work c (n *. n *. n); m in
  strict ~category:"math" "MDETERM" ~min:1 ~max:1 (fun c -> function [ a ] -> float (det (cubed c (square a))) | _ -> Err e_value);
  strict ~category:"math" "MINVERSE" ~min:1 ~max:1 (fun c -> function
    | [ a ] -> (match inverse (cubed c (square a)) with Some m -> of_matrix c m | None -> Err e_num)
    | _ -> Err e_value);
  strict ~category:"math" "MMULT" ~min:2 ~max:2 (fun c -> function
    | [ a; b ] ->
      let ma = matrix a and mb = matrix b in
      let _, ka = shape a and rb, kb = shape b in
      if ka <> rb then raise (E e_value);
      steps c (Array.length ma * ka * kb);
      of_matrix c (Array.map (fun row -> Array.init kb (fun j -> let s = ref 0. in Array.iteri (fun t x -> s := !s +. (x *. mb.(t).(j))) row; !s)) ma)
    | _ -> Err e_value);
  strict ~category:"math" "MUNIT" ~min:1 ~max:1 (fun c -> function
    | [ n ] -> let n = ia n in if n < 1 then Err e_value else build c n n (fun r k -> int (if r = k then 1 else 0))
    | _ -> Err e_value)
