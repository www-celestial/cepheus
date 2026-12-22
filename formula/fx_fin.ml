(* The financial functions (OpenFormula, ODF 1.3 Part 4, 6.12), category "finance".

   Every result is a Float: a Money argument is read as its number, and a Money head rounds the result (rules). A
   date argument is a local day of the database's zone, as the date functions read it (Fx_date); COUPNCD and COUPPCD
   give a Date, the local midnight of their day. The day-count bases are 4.11.7's (Fx_date.day_count and year_days);
   a basis outside 0 to 4 is #NUM!, as a frequency other than 1, 2 or 4 is (12 too for ACCRINT).

   The rates that have no closed form (RATE, IRR, XIRR, YIELD, ODDFYIELD) are found by Newton's steps from the
   guess, as Apache POI computes them (Irr, Rate; Apache License 2.0, Copyright The Apache Software Foundation; the
   method only, the code is ours), to 1e-10 in at most 100 steps; when Newton's steps do not converge, by bisection
   between the two nearest points of a fixed grid where the equation changes sign, to 1e-10 in at most 100 steps. If
   neither finds the rate, #NUM!.

   Coupon dates are the maturity moved back by whole periods of 12 / frequency months; a maturity on the last day of
   its month puts every coupon on the last day of its month (Excel's end-of-month rule). The bond formulas are
   Microsoft's (PRICE, YIELD, DURATION, ODDFPRICE, ODDLPRICE...), whose published examples they give to the last
   digit; ACCRINT sums the accrued interest of each quasi-coupon period, as OpenFormula says. VDB depreciates a
   fraction of a period by that fraction of the period's depreciation. *)

open Fx_value

let reg name ~min ~max impl = Fx_lib.register name ~category:"finance" ~min ~max impl
let lifted name ~min ~max f = reg name ~min ~max (Lifted f)
let strict name ~min ~max f = reg name ~min ~max (Strict (fun c args -> try f c args with E e -> Err e))

let arg_opt args i = match List.nth_opt args i with Some Blank | None -> None | v -> v
let nth args i = fnum (List.nth args i)
let num args i default = match arg_opt args i with Some v -> fnum v | None -> default
let flag args i default = match arg_opt args i with Some v -> to_bool v | None -> default
let fail () = raise (E e_num)
let need b = if not b then fail ()

(* a result: a number that is not finite is #NUM! *)
let result x = if Float.is_finite x then float x else Err e_num

(* ---- the solver ---- *)

let max_iter = 100
let tolerance x = 1e-10 *. Float.max 1. (Float.abs x)

(* the points where the bisection looks for a change of sign, for a rate above -1 *)
let grid = [| -0.999999; -0.99; -0.9; -0.75; -0.5; -0.25; -0.1; -0.01; 0.; 0.01; 0.05; 0.1; 0.2; 0.5; 1.; 2.; 5.; 10.; 100.; 1000.; 10000. |]

(* the root of [f], a rate above -1, near [guess]: a step each time f is computed, and [cost], the terms f sums *)
let solve c ?(cost = 0) f guess =
  let f x = steps c (1 + cost); f x in
  let ok x = x > -1. && Float.is_finite x in
  let rec newton x i =
    if i >= max_iter || not (ok x) then None
    else
      let fx = f x in
      if fx = 0. then Some x
      else
        let h = 1e-6 *. Float.max 0.01 (Float.abs x) in
        let d = (f (x +. h) -. f (x -. h)) /. (2. *. h) in
        if d = 0. || not (Float.is_finite d && Float.is_finite fx) then None
        else
          let x' = x -. (fx /. d) in
          if Float.abs (x' -. x) <= tolerance x' then if ok x' && Float.is_finite (f x') then Some x' else None else newton x' (i + 1)
  in
  match newton guess 0 with
  | Some x -> x
  | None ->
    let value x = let v = f x in if Float.is_finite v then Some v else None in
    let best = ref None in
    for i = 0 to Array.length grid - 2 do
      match value grid.(i), value grid.(i + 1) with
      | Some a, Some b when (a <= 0.) <> (b <= 0.) || a = 0. ->
        let dist = Float.abs (((grid.(i) +. grid.(i + 1)) /. 2.) -. guess) in
        (match !best with Some (d, _, _) when d <= dist -> () | _ -> best := Some (dist, grid.(i), grid.(i + 1)))
      | _ -> ()
    done;
    match !best with
    | None -> fail ()
    | Some (_, lo, hi) ->
      let flo = f lo in
      if flo = 0. then lo
      else
        let rec bisect lo hi flo i =
          let mid = (lo +. hi) /. 2. in
          if hi -. lo <= tolerance mid then mid
          else if i >= max_iter then fail ()
          else
            let fm = f mid in
            if fm = 0. then mid else if (fm < 0.) = (flo < 0.) then bisect mid hi fm (i + 1) else bisect lo mid flo (i + 1)
        in
        bisect lo hi flo 0

(* ---- time value of money (6.12.20, 6.12.36, 6.12.41...) ---- *)

(* ((1 + r)^n - 1) / r, continuous at r = 0 *)
let annuity r n = if r = 0. then n else Float.expm1 (n *. Float.log1p r) /. r
let grow r n = Float.exp (n *. Float.log1p r)
let pay_type args i = if num args i 0. <> 0. then 1. else 0.

let fv r n pmt pv t = -.((pv *. grow r n) +. (pmt *. (1. +. (r *. t)) *. annuity r n))
let pv r n pmt fv t = -.(fv +. (pmt *. (1. +. (r *. t)) *. annuity r n)) /. grow r n
let pmt r n pv fv t = -.(fv +. (pv *. grow r n)) /. ((1. +. (r *. t)) *. annuity r n)

let ipmt r per n present fut t =
  need (per >= 1. && per <= n);
  let p = pmt r n present fut t in
  if t = 1. && per = 1. then 0.
  else
    (* the interest on the balance after per - 1 payments *)
    let i = fv r (per -. 1.) p present t *. r in
    if t = 1. then i /. (1. +. r) else i

let ppmt r per n present fut t = pmt r n present fut t -. ipmt r per n present fut t

(* ---- coupons (6.12.5 to 6.12.10) ---- *)

let civil = Fx_date.civil

(* the coupon date [k] periods before [anchor] (after it when [k] is negative) *)
let coupon_date anchor freq k =
  let y, m, d = civil anchor in
  let tm = (y * 12) + (m - 1) - (k * (12 / freq)) in
  let y' = Zone.fdiv tm 12 and m' = Zone.fmod tm 12 + 1 in
  let last = Zone.month_days y' m' in
  Zone.days_from_civil y' m' (if d = Zone.month_days y m then last else min d last)

(* the number of coupon periods from the one holding [settle] to [maturity]: its start is coupon_date maturity freq k *)
let periods_to settle maturity freq =
  let ys, ms, _ = civil settle and ym, mm, _ = civil maturity in
  let k = ref (max 0 ((((ym - ys) * 12) + (mm - ms)) / (12 / freq))) in
  while coupon_date maturity freq !k > settle do incr k done;
  while !k > 0 && coupon_date maturity freq (!k - 1) <= settle do decr k done;
  !k

(* the length in days of the coupon period [q1, q2] (basis 1 its actual days) *)
let period_days basis q1 q2 freq =
  match basis with 1 -> float_of_int (q2 - q1) | 3 -> 365. /. float_of_int freq | _ -> 360. /. float_of_int freq

let days basis d1 d2 = float_of_int (Fx_date.day_count basis d1 d2)

type coupon = { n : int; pcd : int; ncd : int; e : float; a : float; dsc : float }

let coupon settle maturity freq basis =
  need (settle < maturity);
  let n = periods_to settle maturity freq in
  let pcd = coupon_date maturity freq n and ncd = coupon_date maturity freq (n - 1) in
  let e = period_days basis pcd ncd freq and a = days basis pcd settle in
  let dsc = if basis = 0 || basis = 4 then e -. a else float_of_int (ncd - settle) in
  { n; pcd; ncd; e; a; dsc }

let freq_of ?(monthly = false) v = match int_of v with (1 | 2 | 4) as f -> f | 12 when monthly -> 12 | _ -> fail ()
let basis args i = Fx_date.basis_of (arg_opt args i)
let day c v = Fx_date.day_of c v

(* the bond's price per 100 of face value at the yearly yield [y] (Microsoft's PRICE) *)
let price c (cp : coupon) ~rate ~redemption ~freq y =
  steps c cp.n;
  let f = float_of_int freq in
  let coupon = 100. *. rate /. f in
  if cp.n = 1 then ((redemption +. coupon) /. (1. +. (cp.dsc /. cp.e *. y /. f))) -. (coupon *. cp.a /. cp.e)
  else
    let base = 1. +. (y /. f) and t = cp.dsc /. cp.e in
    let s = ref 0. in
    for k = 1 to cp.n do s := !s +. (coupon /. (base ** (float_of_int (k - 1) +. t))) done;
    (redemption /. (base ** (float_of_int (cp.n - 1) +. t))) +. !s -. (coupon *. cp.a /. cp.e)

(* the Macaulay duration, in years *)
let duration c (cp : coupon) ~rate ~freq y =
  steps c cp.n;
  let f = float_of_int freq in
  let coupon = 100. *. rate /. f and base = 1. +. (y /. f) and t = cp.dsc /. cp.e in
  let num = ref 0. and den = ref 0. in
  for k = 1 to cp.n do
    let time = float_of_int (k - 1) +. t in
    let flow = coupon +. if k = cp.n then 100. else 0. in
    let v = flow /. (base ** time) in
    num := !num +. (time *. v);
    den := !den +. v
  done;
  !num /. !den /. f

(* an odd first period: the price at yield [y] (Microsoft's ODDFPRICE, its short and long first periods) *)
let odd_first c ~settle ~maturity ~issue ~first ~rate ~redemption ~freq ~basis y =
  need (maturity > first && first > settle && settle > issue);
  let f = float_of_int freq in
  let coupon = 100. *. rate /. f in
  let q j = coupon_date first freq j in
  let nc = ref 1 in
  while q !nc > issue do incr nc; step c done;
  let s_dc = ref 0. and s_a = ref 0. and at = ref 1 in
  for i = 1 to !nc do
    let lo = q i and hi = q (i - 1) in
    let nl = period_days basis lo hi freq in
    let from = max issue lo in
    s_dc := !s_dc +. (days basis from hi /. nl);
    if settle > from then s_a := !s_a +. (days basis from (min settle hi) /. nl);
    if lo <= settle && settle < hi then at := i
  done;
  let lo = q !at and hi = q (!at - 1) in
  let e = period_days basis lo hi freq in
  let t = float_of_int (!at - 1) +. (days basis settle hi /. e) in
  let n = periods_to first maturity freq in
  steps c n;
  let base = 1. +. (y /. f) in
  let s = ref 0. in
  for k = 1 to n do s := !s +. (coupon /. (base ** (float_of_int k +. t))) done;
  (redemption /. (base ** (float_of_int n +. t))) +. (coupon *. !s_dc /. (base ** t)) +. !s -. (coupon *. !s_a)

(* an odd last period: its three sums of quasi-coupon fractions (days counted, accrued, settlement to maturity) *)
let odd_last c ~settle ~maturity ~last ~freq ~basis =
  need (maturity > settle && settle > last);
  let q i = coupon_date last freq (-i) in
  let nc = ref 1 in
  while q !nc < maturity do incr nc; step c done;
  let s_dc = ref 0. and s_a = ref 0. and s_dsc = ref 0. in
  for i = 1 to !nc do
    let lo = q (i - 1) and hi = q i in
    let nl = period_days basis lo hi freq in
    s_dc := !s_dc +. (days basis lo (min maturity hi) /. nl);
    if settle > lo then s_a := !s_a +. (days basis lo (min settle hi) /. nl);
    let a = max settle lo and z = min maturity hi in
    if z > a then s_dsc := !s_dsc +. (days basis a z /. nl)
  done;
  !s_dc, !s_a, !s_dsc

(* ---- depreciation ---- *)

(* the depreciation of whole periods 1..n, declining balance at factor / life, switching to straight line when that
   is larger (unless [no_switch]) *)
let schedule c ~cost ~salvage ~life ~factor ~no_switch n =
  steps c n;
  let rate = Float.min 1. (factor /. life) in
  let deps = Array.make n 0. in
  let book = ref cost and line = ref None in
  for i = 1 to n do
    let left = Float.max 0. (!book -. salvage) in
    let ddb = Float.min (!book *. rate) left in
    let d =
      match !line with
      | Some s -> s
      | None when no_switch -> ddb
      | None ->
        let s = left /. (life -. float_of_int (i - 1)) in
        if s > ddb then (line := Some s; s) else ddb
    in
    let d = Float.min d left in
    deps.(i - 1) <- d;
    book := !book -. d
  done;
  deps

let round3 x = Float.round (x *. 1000.) /. 1000.

(* ---- arguments of sequences ---- *)

let values_of v = Array.of_list (floats [ v ])
let cells_num c v = Array.map (fun x -> texts c [ x ]; fnum x) (cells_of v)
let signs vs = need (Array.exists (fun x -> x > 0.) vs && Array.exists (fun x -> x < 0.) vs)

let () =
  (* time value of money *)
  lifted "FV" ~min:3 ~max:5 (fun _ args -> result (fv (nth args 0) (nth args 1) (nth args 2) (num args 3 0.) (pay_type args 4)));
  lifted "PV" ~min:3 ~max:5 (fun _ args -> result (pv (nth args 0) (nth args 1) (nth args 2) (num args 3 0.) (pay_type args 4)));
  lifted "PMT" ~min:3 ~max:5 (fun _ args ->
      let n = nth args 1 in
      need (n > 0.);
      result (pmt (nth args 0) n (nth args 2) (num args 3 0.) (pay_type args 4)));
  lifted "NPER" ~min:3 ~max:5 (fun _ args ->
      let r = nth args 0 and p = nth args 1 and v = nth args 2 and f = num args 3 0. and t = pay_type args 4 in
      if r = 0. then result (-.(v +. f) /. p)
      else result (Float.log (((p *. (1. +. (r *. t))) -. (f *. r)) /. ((p *. (1. +. (r *. t))) +. (v *. r))) /. Float.log1p r));
  lifted "RATE" ~min:3 ~max:6 (fun c args ->
      let n = nth args 0 and p = nth args 1 and v = nth args 2 and f = num args 3 0. and t = pay_type args 4 in
      need (n > 0.);
      result (solve c (fun r -> (v *. grow r n) +. (p *. (1. +. (r *. t)) *. annuity r n) +. f) (num args 5 0.1)));
  lifted "IPMT" ~min:4 ~max:6 (fun _ args -> result (ipmt (nth args 0) (nth args 1) (nth args 2) (nth args 3) (num args 4 0.) (pay_type args 5)));
  lifted "PPMT" ~min:4 ~max:6 (fun _ args -> result (ppmt (nth args 0) (nth args 1) (nth args 2) (nth args 3) (num args 4 0.) (pay_type args 5)));
  lifted "ISPMT" ~min:4 ~max:4 (fun _ args ->
      let n = nth args 2 in
      if n = 0. then Err e_div0 else result (nth args 3 *. nth args 0 *. ((nth args 1 /. n) -. 1.)));
  let cumulative name f =
    lifted name ~min:6 ~max:6 (fun c args ->
        let r = nth args 0 and n = nth args 1 and v = nth args 2 in
        let first = int_of (List.nth args 3) and last = int_of (List.nth args 4) and t = int_of (List.nth args 5) in
        need (r > 0. && n > 0. && v > 0. && first >= 1 && first <= last && float_of_int last <= n && (t = 0 || t = 1));
        steps c (last - first + 1);
        let s = ref 0. in
        for per = first to last do s := !s +. f r (float_of_int per) n v 0. (float_of_int t) done;
        result !s)
  in
  cumulative "CUMIPMT" ipmt;
  cumulative "CUMPRINC" ppmt;
  lifted "EFFECT" ~min:2 ~max:2 (fun _ args ->
      let r = nth args 0 and n = int_of (List.nth args 1) in
      need (r >= 0. && n >= 1);
      result (grow (r /. float_of_int n) (float_of_int n) -. 1.));
  lifted "NOMINAL" ~min:2 ~max:2 (fun _ args ->
      let r = nth args 0 and n = int_of (List.nth args 1) in
      need (r > 0. && n >= 1);
      let n = float_of_int n in
      result (n *. Float.expm1 (Float.log1p r /. n)));
  lifted "PDURATION" ~min:3 ~max:3 (fun _ args ->
      let r = nth args 0 and v = nth args 1 and f = nth args 2 in
      need (r > 0. && v > 0. && f > 0.);
      result ((Float.log f -. Float.log v) /. Float.log1p r));
  lifted "RRI" ~min:3 ~max:3 (fun _ args ->
      let n = nth args 0 and v = nth args 1 and f = nth args 2 in
      need (n > 0.);
      result (((f /. v) ** (1. /. n)) -. 1.));
  let dollar name ~de =
    lifted name ~min:2 ~max:2 (fun _ args ->
        let x = nth args 0 and d = int_of (List.nth args 1) in
        if d < 0 || d > 1_000_000_000_000_000_000 then fail () else if d = 0 then Err e_div0
        else
          (* 10 to the power of the denominator's ceil(log10): 19 steps at most, the denominator at most 10^18 *)
          let p = ref 1 in
          while !p < d do p := !p * 10 done;
          let i = Float.trunc x in
          let frac = x -. i in
          let d = float_of_int d and p = float_of_int !p in
          result (i +. if de then frac *. p /. d else frac *. d /. p))
  in
  dollar "DOLLARDE" ~de:true;
  dollar "DOLLARFR" ~de:false;
  (* cash flows *)
  strict "NPV" ~min:2 ~max:Fx_lib.many (fun _ args ->
      let r = fnum (List.hd args) in
      if r = -1. then Err e_div0
      else
        let vs = floats (List.tl args) in
        result (fst (List.fold_left (fun (s, k) v -> s +. (v /. grow r (float_of_int k)), k + 1) (0., 1) vs)));
  strict "IRR" ~min:1 ~max:2 (fun c args ->
      let vs = values_of (List.hd args) in
      signs vs;
      let npv r = let s = ref 0. in Array.iteri (fun i v -> s := !s +. (v /. grow r (float_of_int i))) vs; !s in
      result (solve c ~cost:(Array.length vs) npv (num args 1 0.1)));
  strict "MIRR" ~min:3 ~max:3 (fun _ args ->
      let vs = values_of (List.hd args) in
      let fr = nth args 1 and rr = nth args 2 in
      let n = Array.length vs in
      let neg = ref 0. and pos = ref 0. in
      Array.iteri
        (fun i v ->
          if v < 0. then neg := !neg +. (v /. grow fr (float_of_int i))
          else if v > 0. then pos := !pos +. (v *. grow rr (float_of_int (n - 1 - i))))
        vs;
      if !neg = 0. || !pos = 0. || n < 2 then Err e_div0 else result (((!pos /. -. !neg) ** (1. /. float_of_int (n - 1))) -. 1.));
  let dated c args =
    let vs = cells_num c (List.nth args 1) in
    let ds = Array.map (day c) (cells_of (List.nth args 2)) in
    need (Array.length vs = Array.length ds && Array.length vs > 0);
    Array.iter (fun d -> need (d >= ds.(0))) ds;
    vs, ds
  in
  let xnpv vs ds r =
    let s = ref 0. in
    Array.iteri (fun i v -> s := !s +. (v /. Float.exp (float_of_int (ds.(i) - ds.(0)) /. 365. *. Float.log1p r))) vs;
    !s
  in
  strict "XNPV" ~min:3 ~max:3 (fun c args ->
      let r = fnum (List.hd args) in
      need (r > -1.);
      let vs, ds = dated c args in
      result (xnpv vs ds r));
  strict "XIRR" ~min:2 ~max:3 (fun c args ->
      let vs, ds = dated c (Blank :: args) in
      signs vs;
      result (solve c ~cost:(Array.length vs) (xnpv vs ds) (num args 2 0.1)));
  strict "FVSCHEDULE" ~min:2 ~max:2 (fun _ args -> result (List.fold_left (fun p s -> p *. (1. +. s)) (nth args 0) (floats [ List.nth args 1 ])));
  (* depreciation *)
  lifted "SLN" ~min:3 ~max:3 (fun _ args -> let life = nth args 2 in if life = 0. then Err e_div0 else result ((nth args 0 -. nth args 1) /. life));
  lifted "SYD" ~min:4 ~max:4 (fun _ args ->
      let cost = nth args 0 and salvage = nth args 1 and life = nth args 2 and per = nth args 3 in
      let den = life *. (life +. 1.) in
      if den = 0. then Err e_div0 else result ((cost -. salvage) *. (life -. per +. 1.) *. 2. /. den));
  lifted "DB" ~min:4 ~max:5 (fun c args ->
      let cost = nth args 0 and salvage = nth args 1 and life = int_of (List.nth args 2) and per = int_of (List.nth args 3) in
      let month = num args 4 12. in
      need (cost > 0. && salvage >= 0. && life > 0 && per > 0 && month > 0. && month < 13.);
      let rate = round3 (1. -. ((salvage /. cost) ** (1. /. float_of_int life))) in
      let first = cost *. rate *. month /. 12. in
      if per = 1 then result first
      else
        let total = ref first and d = ref first in
        steps c (min per life);
        for _ = 2 to min per life do
          d := (cost -. !total) *. rate;
          total := !total +. !d
        done;
        if per <= life then result !d else if per = life + 1 then result ((cost -. !total) *. rate *. (12. -. month) /. 12.) else float 0.);
  lifted "DDB" ~min:4 ~max:5 (fun _ args ->
      let cost = nth args 0 and salvage = nth args 1 and life = nth args 2 and per = nth args 3 and factor = num args 4 2. in
      need (cost >= 0. && salvage >= 0. && salvage <= cost && per >= 1. && per <= life && factor > 0.);
      let rate = factor /. life in
      let old, rate = if rate >= 1. then (if per = 1. then cost else 0.), 1. else cost *. ((1. -. rate) ** (per -. 1.)), rate in
      let next = cost *. ((1. -. rate) ** per) in
      result (Float.max 0. (if next < salvage then old -. salvage else old -. next)));
  lifted "VDB" ~min:5 ~max:7 (fun c args ->
      let cost = nth args 0 and salvage = nth args 1 and life = nth args 2 and start = nth args 3 and stop = nth args 4 in
      let factor = num args 5 2. and no_switch = flag args 6 false in
      need (cost >= 0. && salvage <= cost && life > 0. && start >= 0. && start <= stop && stop <= life && factor >= 0.);
      let n = int_of_float (Float.ceil stop) in
      let deps = schedule c ~cost ~salvage ~life ~factor ~no_switch n in
      let s = ref 0. in
      Array.iteri (fun i d -> let i = float_of_int i in s := !s +. (d *. Float.max 0. (Float.min stop (i +. 1.) -. Float.max start i))) deps;
      result !s);
  lifted "AMORLINC" ~min:6 ~max:7 (fun c args ->
      let cost = nth args 0 and bought = day c (List.nth args 1) and first_end = day c (List.nth args 2) in
      let salvage = nth args 3 and per = int_of (List.nth args 4) and rate = nth args 5 and b = basis args 6 in
      need (cost > 0. && bought <= first_end && salvage >= 0. && per >= 0 && rate > 0.);
      let one = cost *. rate in
      let first = Fx_date.yearfrac b bought first_end *. rate *. cost in
      let full = Float.trunc ((cost -. salvage -. first) /. one) in
      let per = float_of_int per in
      result (if per = 0. then first else if per <= full then one else if per = full +. 1. then cost -. salvage -. (one *. full) -. first else 0.));
  (* coupons *)
  let coupons name f =
    lifted name ~min:3 ~max:4 (fun c args ->
        let settle = day c (List.nth args 0) and maturity = day c (List.nth args 1) in
        let freq = freq_of (List.nth args 2) and b = basis args 3 in
        f c (coupon settle maturity freq b))
  in
  coupons "COUPDAYBS" (fun _ cp -> result cp.a);
  coupons "COUPDAYS" (fun _ cp -> result cp.e);
  coupons "COUPDAYSNC" (fun _ cp -> result cp.dsc);
  coupons "COUPNUM" (fun _ cp -> int cp.n);
  coupons "COUPNCD" (fun c cp -> local_date c.env.zone cp.ncd);
  coupons "COUPPCD" (fun c cp -> local_date c.env.zone cp.pcd);
  lifted "ACCRINT" ~min:6 ~max:8 (fun c args ->
      let issue = day c (List.nth args 0) and first = day c (List.nth args 1) and settle = day c (List.nth args 2) in
      let rate = nth args 3 and par = nth args 4 and freq = freq_of ~monthly:true (List.nth args 5) in
      let b = basis args 6 and from_issue = flag args 7 true in
      need (issue < settle && rate > 0. && par > 0.);
      let start = if (not from_issue) && settle > first then first else issue in
      (* the quasi-coupon periods of [first]'s schedule, from the one holding [start] to [settle] *)
      let k = ref (periods_to start first freq) in
      let acc = ref 0. in
      while coupon_date first freq !k < settle do
        step c;
        let lo = coupon_date first freq !k and hi = coupon_date first freq (!k - 1) in
        let a = max start lo and z = min settle hi in
        if z > a then acc := !acc +. (days b a z /. period_days b lo hi freq);
        decr k
      done;
      result (par *. rate /. float_of_int freq *. !acc));
  lifted "ACCRINTM" ~min:4 ~max:5 (fun c args ->
      let issue = day c (List.nth args 0) and settle = day c (List.nth args 1) in
      let rate = nth args 2 and par = nth args 3 and b = basis args 4 in
      need (issue < settle && rate > 0. && par > 0.);
      result (par *. rate *. Fx_date.yearfrac b issue settle));
  (* securities sold at a discount, or paying at maturity *)
  let discounted name f =
    lifted name ~min:4 ~max:5 (fun c args ->
        let settle = day c (List.nth args 0) and maturity = day c (List.nth args 1) in
        let x = nth args 2 and y = nth args 3 and b = basis args 4 in
        need (settle < maturity && x > 0. && y > 0.);
        result (f x y (Fx_date.yearfrac b settle maturity)))
  in
  discounted "DISC" (fun price redemption t -> (redemption -. price) /. redemption /. t);
  discounted "INTRATE" (fun investment redemption t -> (redemption -. investment) /. investment /. t);
  discounted "RECEIVED" (fun investment discount t -> investment /. (1. -. (discount *. t)));
  discounted "PRICEDISC" (fun discount redemption t -> redemption *. (1. -. (discount *. t)));
  discounted "YIELDDISC" (fun price redemption t -> (redemption -. price) /. price /. t);
  let at_maturity name f =
    lifted name ~min:5 ~max:6 (fun c args ->
        let settle = day c (List.nth args 0) and maturity = day c (List.nth args 1) and issue = day c (List.nth args 2) in
        let rate = nth args 3 and x = nth args 4 and b = basis args 5 in
        need (issue <= settle && settle < maturity && rate >= 0. && x >= 0.);
        let yf = Fx_date.yearfrac b in
        result (f ~rate x ~im:(yf issue maturity) ~is:(yf issue settle) ~sm:(yf settle maturity)))
  in
  at_maturity "PRICEMAT" (fun ~rate y ~im ~is ~sm -> ((100. +. (im *. rate *. 100.)) /. (1. +. (sm *. y))) -. (is *. rate *. 100.));
  at_maturity "YIELDMAT" (fun ~rate price ~im ~is ~sm -> (((1. +. (im *. rate)) /. ((price /. 100.) +. (is *. rate))) -. 1.) /. sm);
  let tbill name f =
    lifted name ~min:3 ~max:3 (fun c args ->
        let settle = day c (List.nth args 0) and maturity = day c (List.nth args 1) and x = nth args 2 in
        need (settle < maturity && maturity <= Fx_date.add_months settle 12 && x > 0.);
        result (f x (float_of_int (maturity - settle))))
  in
  tbill "TBILLPRICE" (fun discount dsm -> let p = 100. *. (1. -. (discount *. dsm /. 360.)) in need (p > 0.); p);
  tbill "TBILLYIELD" (fun price dsm -> (100. -. price) /. price *. 360. /. dsm);
  tbill "TBILLEQ" (fun discount dsm -> 365. *. discount /. (360. -. (discount *. dsm)));
  (* coupon bonds *)
  let bond c args =
    let settle = day c (List.nth args 0) and maturity = day c (List.nth args 1) in
    let freq = freq_of (List.nth args 5) and b = basis args 6 in
    coupon settle maturity freq b, freq
  in
  lifted "PRICE" ~min:6 ~max:7 (fun c args ->
      let rate = nth args 2 and y = nth args 3 and redemption = nth args 4 in
      need (rate >= 0. && y >= 0. && redemption > 0.);
      let cp, freq = bond c args in
      result (price c cp ~rate ~redemption ~freq y));
  lifted "YIELD" ~min:6 ~max:7 (fun c args ->
      let rate = nth args 2 and pr = nth args 3 and redemption = nth args 4 in
      need (rate >= 0. && pr > 0. && redemption > 0.);
      let cp, freq = bond c args in
      let f = float_of_int freq in
      if cp.n <= 1 then
        let paid = (pr /. 100.) +. (cp.a /. cp.e *. rate /. f) in
        result (((redemption /. 100.) +. (rate /. f) -. paid) /. paid *. f *. cp.e /. cp.dsc)
      else result (f *. solve c (fun r -> price c cp ~rate ~redemption ~freq (r *. f) -. pr) (Float.max 0.01 rate /. f)));
  let durations name ~modified =
    lifted name ~min:5 ~max:6 (fun c args ->
        let settle = day c (List.nth args 0) and maturity = day c (List.nth args 1) in
        let rate = nth args 2 and y = nth args 3 and freq = freq_of (List.nth args 4) and b = basis args 5 in
        need (rate >= 0. && y >= 0.);
        let d = duration c (coupon settle maturity freq b) ~rate ~freq y in
        result (if modified then d /. (1. +. (y /. float_of_int freq)) else d))
  in
  durations "DURATION" ~modified:false;
  durations "MDURATION" ~modified:true;
  let odd_first_args c args =
    let d i = day c (List.nth args i) in
    let freq = freq_of (List.nth args 7) and b = basis args 8 in
    (d 0, d 1, d 2, d 3), nth args 4, nth args 5, nth args 6, freq, b
  in
  lifted "ODDFPRICE" ~min:8 ~max:9 (fun c args ->
      let (settle, maturity, issue, first), rate, y, redemption, freq, basis = odd_first_args c args in
      need (rate >= 0. && y >= 0. && redemption > 0.);
      result (odd_first c ~settle ~maturity ~issue ~first ~rate ~redemption ~freq ~basis y));
  lifted "ODDFYIELD" ~min:8 ~max:9 (fun c args ->
      let (settle, maturity, issue, first), rate, pr, redemption, freq, basis = odd_first_args c args in
      need (rate >= 0. && pr > 0. && redemption > 0.);
      let f = float_of_int freq in
      result (f *. solve c (fun r -> odd_first c ~settle ~maturity ~issue ~first ~rate ~redemption ~freq ~basis (r *. f) -. pr) (Float.max 0.01 rate /. f)));
  let odd_last_args c args =
    let d i = day c (List.nth args i) in
    let freq = freq_of (List.nth args 6) and basis = basis args 7 in
    let s_dc, s_a, s_dsc = odd_last c ~settle:(d 0) ~maturity:(d 1) ~last:(d 2) ~freq ~basis in
    s_dc, s_a, s_dsc, nth args 3, nth args 4, nth args 5, float_of_int freq
  in
  lifted "ODDLPRICE" ~min:7 ~max:8 (fun c args ->
      let s_dc, s_a, s_dsc, rate, y, redemption, f = odd_last_args c args in
      need (rate >= 0. && y >= 0. && redemption > 0.);
      let coupon = 100. *. rate /. f in
      result (((redemption +. (s_dc *. coupon)) /. (1. +. (s_dsc *. y /. f))) -. (s_a *. coupon)));
  lifted "ODDLYIELD" ~min:7 ~max:8 (fun c args ->
      let s_dc, s_a, s_dsc, rate, pr, redemption, f = odd_last_args c args in
      need (rate >= 0. && pr > 0. && redemption > 0.);
      let coupon = 100. *. rate /. f in
      let paid = pr +. (s_a *. coupon) in
      result ((redemption +. (s_dc *. coupon) -. paid) /. paid *. f /. s_dsc))
