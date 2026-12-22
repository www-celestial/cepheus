(* A database's clock of formulas: the day TODAY reads in its rules, and the zone and language its formulas print
   in. Both are facts of one thing, the clock: [clock cepheus/locale "zone|language"] (cepheus.Locale) and [clock
   cepheus/today day], the instant its local day started in its zone (Schema.today_prop). A rule is a function of
   facts, so TODAY reads a fact, which moves once a local day: the server writes it at each local midnight of the
   database's zone once a rule uses TODAY (its ticker, Resolve.clock_tick), a fork when a program writes it (Locale, or
   the fact itself). Without a clock, the zone is UTC, the language "en", and TODAY is #N/A.

   The clock is the thing that holds cepheus/locale (the smallest one, should two), else the one that holds
   cepheus/today: a fork's program may write the day alone. *)

type t = {
  thing : int;  (** the clock thing, -1 none *)
  zone : string;  (** an IANA name, "UTC" by default *)
  language : string;  (** "en" or "fr" *)
  today : int option;  (** the instant (ms) the clock's day started; None: no clock day *)
}

(** No clock: UTC, "en", no day. *)
let none = { thing = -1; zone = "UTC"; language = "en"; today = None }

(** The languages a database's formulas print in: the formula library's (Fx_names). *)
let languages = [ "en"; "fr" ]

(** The zone and the language of a cepheus/locale value, "zone|language", read leniently: a part missing or unknown is
    the default's (UTC, "en"). *)
let parse_locale s =
  match String.split_on_char '|' s with
  | [ z; l ] -> (if Zone.valid_name z then z else "UTC"), if List.mem l languages then l else "en"
  | z :: _ when Zone.valid_name z -> z, "en"
  | _ -> "UTC", "en"

(** The cepheus/locale value of a zone and a language. *)
let locale_text ~zone ~language = zone ^ "|" ^ language

(** The clock of a view. *)
let read (v : Store.view) =
  let smallest p =
    match p with
    | None -> -1
    | Some p -> let m = ref (-1) in Store.iter_prop v p (fun e _ -> if !m < 0 || e < !m then m := e); !m
  in
  let pl = Schema.by_name v.schema Schema.locale_name and pt = Schema.by_name v.schema Schema.today_name in
  let thing = match smallest pl with -1 -> smallest pt | x -> x in
  if thing < 0 then none
  else begin
    let zone, language =
      match pl with
      | Some p -> (let l = ref None in Store.iter_values v thing p (fun w -> l := Some w); match !l with Some w -> (match Store.value v Value.Ttext w with Value.Text s -> parse_locale s | _ -> "UTC", "en") | None -> "UTC", "en")
      | None -> "UTC", "en"
    in
    let today =
      match pt with
      | Some p -> let d = ref None in Store.iter_values v thing p (fun w -> match Store.value v Value.Tdate w with Value.Date ms -> d := Some ms | _ -> ()); !d
      | None -> None
    in
    { thing; zone; language; today }
  end

(** The steps one evaluation of a formula may take in a database (cepheus.FormulaSteps): the value of cepheus/steps on the
    thing that holds it (the smallest, should two), 1,000,000 without one. A value out of bounds, which only a program
    that writes the fact itself gives, is read as the nearest bound. *)
let steps (v : Store.view) =
  match Schema.by_name v.schema Schema.steps_name with
  | None -> Formula_hook.default_steps
  | Some p ->
    let at = ref (-1) and n = ref Formula_hook.default_steps in
    Store.iter_prop v p (fun e w ->
        if !at < 0 || e < !at then match Store.value v Value.Tint w with Value.Int k -> at := e; n := max 1 (min Formula_hook.max_steps k) | _ -> ());
    !n

(** Is a number of steps one a database takes. *)
let check_steps n =
  if n >= 1 && n <= Formula_hook.max_steps then Ok ()
  else Error (Printf.sprintf "the steps of a formula are 1 to %d, not %d" Formula_hook.max_steps n)

(** The zone of a name: UTC for one the system's zone database does not hold (a database moved to a machine without
    it). *)
let zone_of name = match Zone.find name with z -> z | exception Zone.Bad _ -> Zone.utc

(** The instant the local day of [now] (ms) started in the zone. *)
let day_of zone now = Zone.trunc (zone_of zone) Zone.Day now

(** The facts that set a clock [c] (read as {!read} does): its locale when given, and its day at [now] in its zone,
    on its thing (a new one, -1, when it has none), the two properties' ids given; [] when it holds them already. *)
let facts ?locale (c : t) ~has_locale ~today_p ~locale_p ~now =
  let zone, language = match locale with Some (z, l) -> z, l | None -> c.zone, c.language in
  let day = day_of zone now in
  let x = if c.thing >= 0 then c.thing else -1 in
  let loc =
    match locale with
    | Some _ when (not has_locale) || zone <> c.zone || language <> c.language -> [ x, locale_p, Value.Text (locale_text ~zone ~language) ]
    | _ -> []
  in
  let td = if c.today <> Some day then [ x, today_p, Value.Date day ] else [] in
  loc @ td

(** Is a locale one a clock takes: a zone of the system's zone database, a language of {!languages}. *)
let check_locale (zone, language) =
  match Zone.find zone with
  | exception Zone.Bad m -> Error m
  | _ ->
    if List.mem language languages then Ok ()
    else Error (Printf.sprintf "the language of a database's formulas is %s, not %S" (String.concat " or " (List.map (Printf.sprintf "%S") languages)) language)
