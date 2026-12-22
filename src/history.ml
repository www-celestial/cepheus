(* The history of a database: a view as it was after a past group, its groups read by author, reason, time and
   thing, and the operations that revert a group or restore a thing. SQL:2011's system-versioned tables answer
   FOR SYSTEM_TIME AS OF from rows kept with their periods (ISO/IEC 9075-2:2011; Kulkarni and Michels, "Temporal
   Features in SQL:2011", SIGMOD Record 41(3), 2012); here the journal is that history already: a group holds every
   change it made, asserted and derived, resolved (Group). A past view is the newest view with the groups after it
   undone, the newest first, each change by its inverse:

     Added <-> Retracted    Derived <-> Underived    Now_asserted <-> Now_derived

   so that the past view holds the facts, asserted and derived, that a replay of the groups up to it gives, and no
   rule runs. It keeps the current schema (a property renamed since reads its old facts under its new name; a
   property declared since has no facts then) and the rules of its time (rules are data: a rule thing's facts are
   undone as any). An erasure took its facts out of the history: a group that holds an erasure's marker sets the
   view's [erased], and the erased thing's facts of the kind read missing before it. At most [cap] changes are undone
   for one view, past which the oldest view it reaches is named. *)

let cap = ref 1_000_000

type filter = {
  by : int option;
  why_prefix : string option;
  from_ : float option;
  until : float option;
  after : int option;
  before : int option;
  things : int list;
  limit : int;
}

let all = { by = None; why_prefix = None; from_ = None; until = None; after = None; before = None; things = []; limit = 50 }

type revert_report = { reverted : int; skipped : (int * int * Value.t * int) list; kept : int }

(* Where the groups come from: the newest view, the first group the source holds (the view before it is the oldest
   it reaches), and the groups before a number, the newest first, until [`Stop] *)
type source = { newest : Store.view; first : int; back : before:int -> (Group.t -> [ `Go | `Stop ]) -> unit }

(* a history's failure: a group out of reach (the oldest reached), a refusal of the write it makes, or a refusal of
   the asker's (code, message): its rights short of the facts it would touch ("denied", the message naming a group or
   a thing, never a value), or a view past the room its caller gives ("too_large") *)
type error = Too_old of int | Failed of Resolve.error | Refused of string * string

(* The groups of a database with no journal (a fork), kept in memory, the newest first, from its first history request
   on ([on]; before it a write keeps nothing, as a fork kept nothing before it had a history): at most [cap] changes,
   and a quarter more before the oldest go; [oldest], the oldest view they reach *)
type kept = { mutable on : bool; mutable past : Group.t list; mutable past_n : int; mutable oldest : int }

let kept_from group = { on = false; past = []; past_n = 0; oldest = group }

(* the groups kept from now on, [now] the fork's view, if they were not yet: its history reaches back to [now] *)
let keep_from k (now : Store.view) = if not k.on then begin k.on <- true; k.oldest <- now.group end

let keep k (g : Group.t) = if k.on then begin
  k.past <- g :: k.past;
  k.past_n <- k.past_n + Array.length g.changes;
  if k.past_n > !cap + (!cap / 4) then begin
    let rec take acc n = function
      | [] -> List.rev acc, n, None
      | (x : Group.t) :: r ->
        let n' = n + Array.length x.changes in
        if n' > !cap && acc <> [] then List.rev acc, n, Some x.n else take (x :: acc) n' r
    in
    let past, n, cut = take [] 0 k.past in
    k.past <- past;
    k.past_n <- n;
    Option.iter (fun m -> k.oldest <- m) cut
  end
end

(* the source of kept groups, at [newest] (the state they lead to); read at once: later groups are not in it *)
let kept_source k (newest : Store.view) =
  keep_from k newest;
  let past = k.past in
  let back ~before g =
    let rec go = function
      | [] -> ()
      | (x : Group.t) :: r -> if x.n >= before then go r else (match g x with `Go -> go r | `Stop -> ())
    in
    go past
  in
  { newest; first = k.oldest + 1; back }

let inverse : Group.kind -> Group.kind = function
  | Added -> Retracted
  | Retracted -> Added
  | Derived -> Underived
  | Underived -> Derived
  | Now_asserted -> Now_derived
  | Now_derived -> Now_asserted
  | Erased -> Erased

(* the kind of a property: its name before '/' *)
let kind_of (s : Schema.t) p =
  match Schema.find s p with Some d -> (match String.index_opt d.name '/' with Some i -> String.sub d.name 0 i | None -> d.name) | None -> ""

(* A walk back from the newest view: the view so far, the things erased since (and their kinds), the rule things *)
type walk = {
  mutable v : Store.view;
  mutable next_e : int;
  mutable erased : bool;
  gone : (int, string) Hashtbl.t;  (* an erased thing, its kinds *)
  rules : (int, unit) Hashtbl.t;  (* the rule things, whose facts are undone as data *)
  schema : Schema.t;  (* the current schema, which the past view keeps *)
}

let start (v : Store.view) =
  let rules = Hashtbl.create 8 in
  List.iter (fun (p, _) -> Hashtbl.replace rules p ()) (Schema.rules v.schema);
  { v = Store.fork v; next_e = v.next_e; erased = v.erased; gone = Hashtbl.create 4; rules; schema = v.schema }

(* is a change undone: a data fact (not an erased one, of a property the current schema has), or a rule's; the
   schema's other facts stay as they are now *)
let undone w (c : Group.change) =
  if c.kind = Erased then false
  else if c.e < Schema.first_thing then Hashtbl.mem w.rules c.e && (c.p = Schema.p_rule || c.p = Schema.p_name)
  else
    Schema.find w.schema c.p <> None
    && not (Hashtbl.mem w.gone c.e && List.mem (kind_of w.schema c.p) (Hashtbl.find_all w.gone c.e))

(* the group [g] undone: the view as it was after group [g.n - 1] *)
let undo w (g : Group.t) =
  Array.iter
    (fun (c : Group.change) ->
      match c.kind, c.v with
      | Erased, Value.Text k ->
        w.erased <- true;
        if c.e <> 0 then Hashtbl.add w.gone c.e k
      | _ -> if Schema.is_prop_space c.e && c.p = Schema.p_rule then Hashtbl.replace w.rules c.e ())
    g.changes;
  for i = Array.length g.changes - 1 downto 0 do
    let c = g.changes.(i) in
    if undone w c then w.v <- fst (Resolve.apply_change w.v { c with kind = inverse c.kind })
  done;
  if g.count_new > 0 then w.next_e <- min w.next_e g.first_new;
  w.v <- { w.v with group = g.n - 1 }

(* The view after group [n], and the changes undone for it: Error (Too_old m) when the source does not reach it, m
   the oldest group it reaches, within [cap] changes undone; [within] fewer (a server's room for its views): past
   them, Refused too_large *)
let at_sized ?within (src : source) n =
  let v0 = src.newest in
  let room = match within with Some w -> min w !cap | None -> !cap in
  if n < 0 || n > v0.group then Error (Failed (Invalid (Printf.sprintf "no group %d: the database is at group %d" n v0.group)))
  else if n = v0.group then Ok (v0, 0)
  else begin
    let w = start v0 and undone_n = ref 0 and stopped = ref None in
    match
      src.back ~before:(v0.group + 1) (fun g ->
          if g.n <= n then `Stop
          else if g.n <> w.v.group then (stopped := Some (Failed (Invalid (Printf.sprintf "the history lacks group %d" w.v.group))); `Stop)
          else if !undone_n + Array.length g.changes > room then (
            stopped :=
              Some
                (if room < !cap then
                   Refused ("too_large", Printf.sprintf "a past view of more than %d changes undone, the room left to this server's views: close one, or ask a later group" room)
                 else Too_old g.n);
            `Stop)
          else begin
            undo w g;
            undone_n := !undone_n + Array.length g.changes;
            `Go
          end)
    with
    | exception Resolve.Fail e -> Error (Failed e)
    | () -> (
      match !stopped with
      | Some e -> Error e
      | None ->
        if w.v.group > n then Error (Too_old w.v.group)
        else Ok (Store.widened { w.v with next_e = w.next_e; erased = w.erased; group = n }, !undone_n))
  end

(* The view after group [n] (at_sized, within [cap] changes undone) *)
let at (src : source) n = Result.map fst (at_sized src n)

(* does a group pass a filter (its numbers aside) *)
let passes (f : filter) (g : Group.t) =
  (match f.by with Some b -> g.by = b | None -> true)
  && (match f.why_prefix with Some p -> String.starts_with ~prefix:p g.why | None -> true)
  && (match f.from_ with Some t -> float_of_int g.time >= t *. 1000. | None -> true)
  && (match f.until with Some t -> float_of_int g.time <= t *. 1000. | None -> true)
  && (f.things = [] || Array.exists (fun (c : Group.change) -> List.mem c.e f.things) g.changes)

(* the groups that pass, the newest first, at most [limit], [keep g] of each; and the [before] to go on from when
   the scan stopped with groups left: at the limit, or past [cap] changes read *)
let scan (src : source) (f : filter) keep =
  if f.limit < 1 then Error (Resolve.Invalid (Printf.sprintf "a limit of %d: at least 1" f.limit))
  else begin
    let before = match f.before with Some b -> min b (src.newest.group + 1) | None -> src.newest.group + 1 in
    let after = Option.value f.after ~default:0 in
    let acc = ref [] and count = ref 0 and read = ref 0 and next = ref None in
    src.back ~before (fun g ->
        if g.n <= after then `Stop
        else if !count >= f.limit || (!read > 0 && !read + Array.length g.changes > !cap) then (next := Some (g.n + 1); `Stop)
        else begin
          read := !read + Array.length g.changes;
          if passes f g then (acc := keep g :: !acc; incr count);
          `Go
        end);
    Ok (List.rev !acc, !next)
  end

let groups src f = scan src f Fun.id

let history src things ~limit ~before =
  if things = [] then Error (Resolve.Invalid "the history of no thing")
  else
    scan src { all with things; limit; before } (fun g ->
        { g with changes = Array.of_list (List.filter (fun (c : Group.change) -> List.mem c.e things) (Array.to_list g.changes)) })

(* ---- Revert and restore: operations a write makes, checked by Expect ---- *)

(* what a revert keeps: the schema's facts and the rules' (a property thing, a rule thing), the system's other
   facts (but Same), the clock and the locale of the formulas *)
let is_kept (v : Store.view) (c : Group.change) =
  c.e < Schema.first_thing
  || (Schema.is_system c.p && c.p <> Schema.p_same)
  || (match Schema.find v.schema c.p with Some d -> d.name = Schema.today_name || d.name = Schema.locale_name | None -> true)

(* the asserted values of (e, p) in a view *)
let asserted (v : Store.view) e p =
  match Schema.find v.schema p with
  | None -> []
  | Some d ->
    let l = ref [] in
    Store.iter_values_st v e p (fun w st -> if st = 1 then l := Store.value v d.typ w :: !l);
    List.rev !l

let fact_text (v : Store.view) e p x =
  let name = match Schema.find v.schema p with Some d -> d.name | None -> string_of_int p in
  Printf.sprintf "[#%d %s %s]" e name (Value.to_string x)

let revert_ops (v : Store.view) (gs : Group.t list) ~(later : Group.t list) ~partial =
  (* what the reverts so far leave: a one-valued property's value, a fact of a many-valued one asserted or not *)
  let one = Hashtbl.create 16 and many = Hashtbl.create 16 in
  let one_now e p = match Hashtbl.find_opt one (e, p) with Some x -> x | None -> (match asserted v e p with x :: _ -> Some x | [] -> None) in
  let many_now e p x = match Hashtbl.find_opt many (e, p, x) with Some b -> b | None -> List.exists (fun y -> Value.equal x y) (asserted v e p) in
  let later = List.sort (fun (a : Group.t) b -> compare a.n b.n) later in
  (* the first later group that changed (e, p) (one-valued) or the fact (e, p, x) asserted *)
  let culprit (g : Group.t) e p x =
    match
      List.find_opt
        (fun (h : Group.t) ->
          h.n > g.n
          && Array.exists
               (fun (c : Group.change) ->
                 c.e = e && c.p = p && (match x with Some x -> Value.equal c.v x | None -> true)
                 && (match c.kind with Added | Retracted | Now_asserted | Now_derived -> true | _ -> false))
               h.changes)
        later
    with
    | Some h -> h.n
    | None -> v.group
  in
  let ops = ref [] and reverted = ref 0 and skipped = ref [] and kept = ref 0 and conflict = ref None in
  let gs = List.sort (fun (a : Group.t) b -> compare b.n a.n) gs in
  (* the operations, the newest first *)
  let push l = ops := List.rev_append l !ops in
  let same a b = match a, b with Some a, Some b -> Value.equal a b | None, None -> true | _ -> false in
  let refuse (g : Group.t) e p x h =
    if partial then skipped := (e, p, x, h) :: !skipped
    else if !conflict = None then conflict := Some (Printf.sprintf "%s was changed by group %d after group %d" (fact_text v e p x) h g.n)
  in
  List.iter
    (fun (g : Group.t) ->
      (* the group's net asserted changes: each (e, p) of a one-valued property, its value before the group and after
         it; each fact of a many-valued one, asserted before it and after it *)
      let ones = Hashtbl.create 8 and manys = Hashtbl.create 8 and order = ref [] in
      Array.iter
        (fun (c : Group.change) ->
          match c.kind with
          | Derived | Underived -> ()
          | Erased -> incr kept
          | _ when is_kept v c -> incr kept
          | Added | Retracted | Now_asserted | Now_derived -> (
            let on = Group.after c.kind = 1 in
            match Schema.find v.schema c.p with
            | Some d when not d.many -> (
              let after = if on then Some c.v else None in
              match Hashtbl.find_opt ones (c.e, c.p) with
              | None ->
                order := `One (c.e, c.p) :: !order;
                Hashtbl.replace ones (c.e, c.p) ((if on then None else Some c.v), after)
              | Some (before, _) -> Hashtbl.replace ones (c.e, c.p) (before, after))
            | _ -> (
              let k = c.e, c.p, c.v in
              match Hashtbl.find_opt manys k with
              | None -> order := `Many k :: !order; Hashtbl.replace manys k (not on, on)
              | Some (before, _) -> Hashtbl.replace manys k (before, on))))
        g.changes;
      List.iter
        (function
          | `One (e, p) ->
            let before, after = Hashtbl.find ones (e, p) in
            if not (same before after) then begin
              if not (same (one_now e p) after) then
                refuse g e p (match after with Some x -> x | None -> Option.get before) (culprit g e p None)
              else begin
                incr reverted;
                (* Expect checks the database as the write finds it, once a fact (a revert before this one in the call
                   left it as it wants it); no value after the group: Expect says so, unless a rule gives (e, p) one *)
                let guard =
                  match after with
                  | _ when Hashtbl.mem one (e, p) -> []
                  | None when Store.has_value v e p -> []
                  | _ -> [ Resolve.Expect (e, p, after) ]
                in
                push (guard @ [ (match before with Some b -> Resolve.Add (e, p, b) | None -> Resolve.Retract (e, p, Option.get after)) ]);
                Hashtbl.replace one (e, p) before
              end
            end
          | `Many ((e, p, x) as k) ->
            let before, after = Hashtbl.find manys k in
            if before <> after then begin
              if many_now e p x <> after then refuse g e p x (culprit g e p (Some x))
              else begin
                incr reverted;
                let guard = if after && not (Hashtbl.mem many k) then [ Resolve.Expect (e, p, Some x) ] else [] in
                push (guard @ [ (if after then Resolve.Retract (e, p, x) else Resolve.Add (e, p, x)) ]);
                Hashtbl.replace many k before
              end
            end)
        (List.rev !order))
    gs;
  match !conflict with
  | Some m -> Error (Resolve.Conflict m)
  | None -> Ok (List.rev !ops, { reverted = !reverted; skipped = List.rev !skipped; kept = !kept })

let restore_ops (v : Store.view) ~(past : Store.view) things =
  let facts (w : Store.view) e =
    let l = ref [] in
    Store.iter_facts w e (fun p _ -> if not (List.mem p !l) then l := p :: !l);
    List.concat_map
      (fun p -> if is_kept v { Group.kind = Added; e; p; v = Value.Int 0 } then [] else List.map (fun x -> p, x) (asserted w e p))
      (List.rev !l)
  in
  List.concat_map
    (fun e ->
      if e < Schema.first_thing then []
      else begin
        let now = facts v e and was = facts past e in
        let mem (p, x) l = List.exists (fun (q, y) -> p = q && Value.equal x y) l in
        List.filter_map (fun ((p, x) as f) -> if mem f was then None else Some (Resolve.Retract (e, p, x))) now
        @ List.filter_map (fun ((p, x) as f) -> if mem f now then None else Some (Resolve.Add (e, p, x))) was
      end)
    things

(* ---- Revert and restore from a source: what a server or a program's fork writes ---- *)

(* the groups of these numbers, the newest first: Too_old when one is before the source's first group *)
let by_numbers (src : source) ns =
  let ns = List.sort_uniq compare ns in
  let newest = src.newest.group in
  match List.find_opt (fun n -> n < 1 || n > newest) ns with
  | Some n -> Error (Failed (Invalid (Printf.sprintf "no group %d: the database is at group %d" n newest)))
  | None -> (
    match List.find_opt (fun n -> n < src.first) ns with
    | Some _ -> Error (Too_old src.first)
    | None ->
      (* one walk from the newest asked down to the oldest *)
      let want = Hashtbl.create 8 in
      List.iter (fun n -> Hashtbl.replace want n ()) ns;
      let oldest = List.hd ns and acc = ref [] and read = ref 0 and stopped = ref None in
      src.back ~before:(List.fold_left max 0 ns + 1) (fun g ->
          read := !read + Array.length g.changes;
          if !read > !cap then (stopped := Some g.n; `Stop)
          else begin
            if Hashtbl.mem want g.n then acc := g :: !acc;
            if g.n <= oldest then `Stop else `Go
          end);
      if !stopped <> None then Error (Too_old (Option.get !stopped))
      else if List.length !acc = List.length ns then Ok (List.rev !acc)
      else
        let n = List.find (fun n -> not (List.exists (fun (g : Group.t) -> g.n = n) !acc)) ns in
        Error (Failed (Invalid (Printf.sprintf "the history lacks group %d" n))))

(* the groups after the oldest of [gs] (but those) that changed one of their things, at most [cap] changes read:
   where revert_ops finds who changed a fact since *)
let later_than (src : source) (gs : Group.t list) =
  let oldest = List.fold_left (fun m (g : Group.t) -> min m g.n) max_int gs in
  let things = Hashtbl.create 64 and mine = Hashtbl.create 8 in
  List.iter (fun (g : Group.t) -> Hashtbl.replace mine g.n (); Array.iter (fun (c : Group.change) -> Hashtbl.replace things c.e ()) g.changes) gs;
  let acc = ref [] and read = ref 0 in
  src.back ~before:(src.newest.group + 1) (fun g ->
      if g.n <= oldest || !read > !cap then `Stop
      else begin
        read := !read + Array.length g.changes;
        if (not (Hashtbl.mem mine g.n)) && Array.exists (fun (c : Group.change) -> Hashtbl.mem things c.e) g.changes then acc := g :: !acc;
        `Go
      end);
  !acc

(* the operations that revert the groups of these numbers, and what they do (revert_ops); [readable] the properties
   the asker may read: a group with a change of another is Denied before anything is computed *)
(* The operations of a revert, as a library above the engine adjusts them before they are written, given the view now
   and the groups reverted: RDF's loads keep a fact another loaded document states (Rdf_load sets it). As they are,
   unless one is set *)
let revert_adjust : (Store.view -> Group.t list -> Resolve.op list -> Resolve.op list) ref = ref (fun _ _ ops -> ops)

let revert ?(readable = fun _ -> true) (src : source) ns ~partial =
  if ns = [] then Error (Failed (Invalid "a revert of no group"))
  else
    match by_numbers src ns with
    | Error e -> Error e
    | Ok gs -> (
      match List.find_opt (fun (g : Group.t) -> Array.exists (fun (c : Group.change) -> not (readable c.p)) g.changes) gs with
      | Some g -> Error (Refused ("denied", Printf.sprintf "group %d changed facts this token may not read: a token that reads them reverts it" g.n))
      | None ->
        Result.map_error (fun e -> Failed e) (revert_ops src.newest gs ~later:(later_than src gs) ~partial)
        |> Result.map (fun (ops, report) -> !revert_adjust src.newest gs ops, report))

(* the operations that give these things the facts they had after group [n]; [readable] as for revert: a thing with
   a fact of another property, now or then, is Denied before the operations are computed *)
let restore ?(readable = fun _ -> true) (src : source) things n =
  let unread (v : Store.view) =
    List.find_opt (fun e -> let bad = ref false in Store.iter_facts v e (fun p _ -> if not (readable p) then bad := true); !bad) things
  in
  let denied e = Error (Refused ("denied", Printf.sprintf "#%d has facts this token may not read: a token that reads them restores it" e)) in
  if things = [] then Error (Failed (Invalid "a restore of no thing"))
  else
    match unread src.newest with
    | Some e -> denied e
    | None -> (
      match at src n with
      | Error e -> Error e
      | Ok past -> (match unread past with Some e -> denied e | None -> Ok (restore_ops src.newest ~past things)))
