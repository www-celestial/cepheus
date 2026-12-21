(* The date and time functions (OpenFormula, ODF 1.3 Part 4, 6.10) and the day-count bases (4.11.7), category
   "date". A date is an instant (Value.Date, milliseconds since 1970 in UTC); its calendar parts are those of the
   database's zone (env.zone, cepheus.Locale), so that DAY, WEEKDAY or EOMONTH name the day a person there lives. A
   number given as a date is a count of days since 1970-01-01, its fraction the time of day (TIME gives one), with no
   zone. A function that gives a day gives its local midnight, as a Date.

   TODAY reads env.today, the day the database's clock fact holds (cepheus/today): it is no volatile function, a rule
   that reads it is computed again when the clock moves. NOW reads the system clock, and is volatile. *)

open Fx_value

let reg ?volatile name ~min ~max impl = Fx_lib.register ?volatile name ~category:"date" ~min ~max impl
let lifted name ~min ~max f = reg name ~min ~max (Lifted f)

let arg_opt args i = match List.nth_opt args i with Some Blank | None -> None | v -> v

let civil d = Zone.civil_from_days d

(* a day of a counterfactual month, as DATE reads it: months past 12 into the next years, days past the month's end
   into the next *)
let days_of y m d =
  let tm = (y * 12) + (m - 1) in
  let y' = Zone.fdiv tm 12 and m' = Zone.fmod tm 12 + 1 in
  Zone.days_from_civil y' m' 1 + (d - 1)

let day_of c v = fst (day_time c.env.zone v)

(* 0 for Sunday ... 6 for Saturday *)
let dow days = Zone.fmod (days + 4) 7

let last_of_month y m = Zone.month_days y m

let add_months days n =
  let y, m, d = civil days in
  let tm = (y * 12) + (m - 1) + n in
  let y' = Zone.fdiv tm 12 and m' = Zone.fmod tm 12 + 1 in
  Zone.days_from_civil y' m' (min d (last_of_month y' m'))

let iso_week days =
  let wd = Zone.fmod (days + 3) 7 + 1 in
  let th = days - wd + 4 in
  let y, _, _ = civil th in
  ((th - Zone.days_from_civil y 1 1) / 7) + 1

(* ---- day-count bases (4.11.7) ---- *)

let is_last_of_feb (y, m, d) = m = 2 && d = last_of_month y 2

(* procedures A (US 30/360), B (actual) and C (European 30/360): the days from d1 to d2 *)
let day_count basis d1 d2 =
  let d1, d2 = if d1 > d2 then d2, d1 else d1, d2 in
  let thirty (y1, m1, x1) (y2, m2, x2) = ((y2 * 360) + (m2 * 30) + x2) - ((y1 * 360) + (m1 * 30) + x1) in
  match basis with
  | 0 ->
    if d1 = d2 then 0
    else
      let (y1, m1, x1) as a = civil d1 and (y2, m2, x2) as b = civil d2 in
      let x1 = if x1 = 31 then 30 else x1 in
      let x2 = if x1 = 30 && x2 = 31 then 30 else x2 in
      let x2 = if is_last_of_feb a && is_last_of_feb b then 30 else x2 in
      let x1 = if is_last_of_feb a then 30 else x1 in
      thirty (y1, m1, x1) (y2, m2, x2)
  | 4 ->
    if d1 = d2 then 0
    else
      let y1, m1, x1 = civil d1 and y2, m2, x2 = civil d2 in
      thirty (y1, m1, (if x1 = 31 then 30 else x1)) (y2, m2, (if x2 = 31 then 30 else x2))
  | _ -> d2 - d1

(* procedures D (360), E (actual) and F (365): the days of a year between d1 and d2 *)
let year_days basis d1 d2 =
  match basis with
  | 0 | 2 | 4 -> 360.
  | 3 -> 365.
  | _ ->
    let d1, d2 = if d1 > d2 then d2, d1 else d1, d2 in
    let y1, m1, x1 = civil d1 and y2, m2, x2 = civil d2 in
    let a = y1 <> y2 and b = y2 <> y1 + 1 and c = m1 < m2 and d = m1 = m2 and e = x1 < x2 in
    let year_len y = if Zone.leap y then 366. else 365. in
    if (a && b) || (a && c) || (a && d && e) then (
      let s = ref 0. in
      for y = y1 to y2 do s := !s +. year_len y done;
      !s /. float_of_int (y2 - y1 + 1))
    else if a && Zone.leap y1 then 366.
    else
      (* a February 29 between them, or d2 one *)
      let feb29 = ref false in
      for y = y1 to y2 do
        if Zone.leap y then
          let f = Zone.days_from_civil y 2 29 in
          if f >= d1 && f <= d2 then feb29 := true
      done;
      if !feb29 then 366. else 365.

let basis_of = function None -> 0 | Some v -> let b = int_of v in if b < 0 || b > 4 then raise (E e_num) else b

let yearfrac basis d1 d2 = float_of_int (day_count basis d1 d2) /. year_days basis d1 d2

(* ---- work days ---- *)

(* the week's work days (Sunday first), from OpenFormula's Workdays (0 a work day) or the default Monday to Friday *)
let week_of = function
  | None -> [| false; true; true; true; true; true; false |]
  | Some v ->
    let cs = cells_of v in
    if Array.length cs <> 7 then raise (E e_value);
    Array.map (fun x -> fnum x = 0.) cs

let holidays c = function
  | None -> []
  | Some v -> List.map (fun x -> day_of c x) (List.filter (function Blank -> false | _ -> true) (Array.to_list (cells_of v)))

let networkdays c args =
  match args with
  | a :: b :: _ ->
    let d1 = day_of c a and d2 = day_of c b in
    let week = week_of (arg_opt args 3) in
    let hol = holidays c (arg_opt args 2) in
    let lo, hi, sign = if d1 <= d2 then d1, d2, 1 else d2, d1, -1 in
    if hi - lo > 10_000_000 then raise (E e_num);
    let n = ref 0 in
    for d = lo to hi do if week.(dow d) && not (List.mem d hol) then incr n done;
    int (sign * !n)
  | _ -> Err e_value

let workday c args =
  match args with
  | a :: off :: _ ->
    let d = day_of c a and off = int_of off in
    let week = week_of (arg_opt args 3) in
    if off <> 0 && not (Array.exists Fun.id week) then raise (E e_num);
    let hol = holidays c (arg_opt args 2) in
    let step = if off >= 0 then 1 else -1 in
    let d = ref d and left = ref (abs off) in
    if abs off > 10_000_000 then raise (E e_num);
    while !left > 0 do
      d := !d + step;
      if week.(dow !d) && not (List.mem !d hol) then decr left
    done;
    local_date c.env.zone !d
  | _ -> Err e_value

(* ---- DATEDIF ---- *)

let datedif d1 d2 unit =
  if d1 > d2 then raise (E e_num);
  let y1, m1, x1 = civil d1 and y2, m2, x2 = civil d2 in
  let months = ((y2 - y1) * 12) + (m2 - m1) - (if x2 < x1 then 1 else 0) in
  match String.uppercase_ascii unit with
  | "D" -> d2 - d1
  | "M" -> months
  | "Y" -> months / 12
  | "YM" -> months mod 12
  | "MD" ->
    if x2 >= x1 then x2 - x1
    else
      let py, pm = if m2 = 1 then y2 - 1, 12 else y2, m2 - 1 in
      last_of_month py pm - x1 + x2 |> max 0
  | "YD" ->
    let y = if (m2, x2) >= (m1, x1) then y2 else y2 - 1 in
    d2 - Zone.days_from_civil y m1 (min x1 (last_of_month y m1))
  | _ -> raise (E e_num)

(* ---- WEEKDAY and WEEKNUM's modes: the day a week starts (0 Sunday) and the number of that day ---- *)

let weekday_mode = function
  | 1 | 17 -> 0, 1 | 2 | 11 -> 1, 1 | 3 -> 1, 0 | 12 -> 2, 1 | 13 -> 3, 1 | 14 -> 4, 1 | 15 -> 5, 1 | 16 -> 6, 1
  | _ -> raise (E e_num)

let () =
  lifted "DATE" ~min:3 ~max:3 (fun c -> function
    | [ y; m; d ] ->
      let y = int_of y in
      let m = int_of m in
      let d = int_of d in
      let y = if y >= 0 && y < 1900 then y + 1900 else y in
      if y < 0 || y > 9999 then Err e_num else local_date c.env.zone (days_of y m d)
    | _ -> Err e_value);
  lifted "DATEDIF" ~min:3 ~max:3 (fun c -> function
    | [ a; b; u ] -> let d1 = day_of c a in let d2 = day_of c b in int (datedif d1 d2 (to_text c.env.zone u))
    | _ -> Err e_value);
  lifted "DATEVALUE" ~min:1 ~max:1 (fun c -> function
    | [ Val (Text s, _) ] -> (match number_of_text c.env.zone s with Val (Date _, _) as v -> local_date c.env.zone (day_of c v) | _ -> Err e_value)
    | _ -> Err e_value);
  let part name f = lifted name ~min:1 ~max:1 (fun c -> function [ v ] -> let d, ms = day_time c.env.zone v in int (f d ms) | _ -> Err e_value) in
  part "DAY" (fun d _ -> let _, _, x = civil d in x);
  part "MONTH" (fun d _ -> let _, m, _ = civil d in m);
  part "YEAR" (fun d _ -> let y, _, _ = civil d in y);
  part "HOUR" (fun _ ms -> ms / 3_600_000);
  part "MINUTE" (fun _ ms -> ms / 60_000 mod 60);
  part "SECOND" (fun _ ms -> (ms + 500) / 1000 mod 60);
  part "ISOWEEKNUM" (fun d _ -> iso_week d);
  lifted "DAYS" ~min:2 ~max:2 (fun c -> function [ e; s ] -> let d2 = day_of c e in let d1 = day_of c s in int (d2 - d1) | _ -> Err e_value);
  lifted "DAYS360" ~min:2 ~max:3 (fun c args ->
      let d1 = day_of c (List.hd args) and d2 = day_of c (List.nth args 1) in
      let europe = match arg_opt args 2 with Some v -> to_bool v | None -> false in
      let (y1, m1, x1) as a = civil d1 and y2, m2, x2 = civil d2 in
      if europe then
        let sign, (y1, m1, x1), (y2, m2, x2) = if d1 > d2 then -1, (y2, m2, x2), (y1, m1, x1) else 1, (y1, m1, x1), (y2, m2, x2) in
        let x1 = if x1 = 31 then 30 else x1 and x2 = if x2 = 31 then 30 else x2 in
        int (sign * (((y2 * 360) + (m2 * 30) + x2) - ((y1 * 360) + (m1 * 30) + x1)))
      else
        let x1 = if x1 = 31 then 30 else if is_last_of_feb a then 30 else x1 in
        let x2 = if x2 = 31 && x1 = 30 then 30 else x2 in
        int (((y2 * 360) + (m2 * 30) + x2) - ((y1 * 360) + (m1 * 30) + x1)));
  lifted "EDATE" ~min:2 ~max:2 (fun c -> function [ s; n ] -> let d = day_of c s in let n = int_of n in local_date c.env.zone (add_months d n) | _ -> Err e_value);
  lifted "EOMONTH" ~min:2 ~max:2 (fun c -> function
    | [ s; n ] ->
      let d = day_of c s in
      let n = int_of n in
      let y, m, _ = civil (add_months d n) in
      local_date c.env.zone (Zone.days_from_civil y m (last_of_month y m))
    | _ -> Err e_value);
  reg "NETWORKDAYS" ~min:2 ~max:4 (Strict (fun c args -> try networkdays c args with E e -> Err e));
  reg ~volatile:true "NOW" ~min:0 ~max:0 (Strict (fun _ _ -> date (Formula_hook.now_ms ())));
  lifted "TIME" ~min:3 ~max:3 (fun _ -> function
    | [ h; m; s ] ->
      let h = int_of h in
      let m = int_of m in
      let s = int_of s in
      let t = (h * 3600) + (m * 60) + s in
      if t < 0 then Err e_num else float (float_of_int (t mod 86400) /. 86400.)
    | _ -> Err e_value);
  lifted "TIMEVALUE" ~min:1 ~max:1 (fun c -> function
    | [ Val (Text s, _) ] -> (
      match number_of_text c.env.zone s with
      | Val (Date _, _) as v -> let _, ms = day_time c.env.zone v in float (float_of_int ms /. 86_400_000.)
      | Val (Float f, _) when f >= 0. && f < 1. -> float f
      | _ -> Err e_value)
    | _ -> Err e_value);
  reg "TODAY" ~min:0 ~max:0 (Strict (fun c _ -> match c.env.today with Some ms -> date ms | None -> Err e_na));
  lifted "WEEKDAY" ~min:1 ~max:2 (fun c args ->
      let d = day_of c (List.hd args) in
      let mode = match arg_opt args 1 with Some v -> int_of v | None -> 1 in
      let start, base = weekday_mode mode in
      int (Zone.fmod (dow d - start) 7 + base));
  lifted "WEEKNUM" ~min:1 ~max:2 (fun c args ->
      let d = day_of c (List.hd args) in
      let mode = match arg_opt args 1 with Some v -> int_of v | None -> 1 in
      if mode = 21 || mode = 150 then int (iso_week d)
      else if mode = 3 then Err e_num
      else
        let start, _ = weekday_mode mode in
        let y, _, _ = civil d in
        let jan1 = Zone.days_from_civil y 1 1 in
        int (((d - jan1 + Zone.fmod (dow jan1 - start) 7) / 7) + 1));
  reg "WORKDAY" ~min:2 ~max:4 (Strict (fun c args -> try workday c args with E e -> Err e));
  lifted "YEARFRAC" ~min:2 ~max:3 (fun c args ->
      let d1 = day_of c (List.hd args) and d2 = day_of c (List.nth args 1) in
      let b = basis_of (arg_opt args 2) in
      float (yearfrac b d1 d2))
