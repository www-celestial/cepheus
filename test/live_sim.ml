(* Live questions (Live), checked against the naive evaluator: random groups (new things, one-valued fields replaced,
   tags and links added and retracted, facts a rule derives, retractions that take derived facts away) in frames of
   one to four groups, the views merged into runs at random, watches of questions that share templates (the same
   question with other constants), that project (one row a binding: Find's rows), that aggregate (counts, sums,
   minimums and maximums), with ranges, links and constants in the thing's place; frames made durable at once or
   later; watches that fall behind (their queue full), resume from their group (Same or the answer), or end with a
   large group. At every message a watch gets, its rows must be the naive answer of its question on the facts of the
   view of the message's group, as a multiset (G11 of live questions); and no message is given before its frame is
   durable. A watch of Give may have Sort (random keys, ascending or descending) and a Limit of 1 to 5 rows, or none:
   its rows, in its order, must then be the naive answer sorted and cut (its first k rows and the copies of the k-th)
   and Find's rows with the same Sort and Limit on the view of that group, and each message's rows must come in the
   order. Reports (protocol 9: Avg, Count(x), Values, Quantile, Variance, Stddev, and Trunc of a date in a zone, in a
   Give with Sort too), kept by difference, must be Find's rows on the view of the message's group, bit for bit.
   A failure prints its seed; [live_sim.exe --seed N] replays it. *)

open Cepheus
open Cepheus_server
module C = Check

let props =
  [ prop "name" Ttext; prop ~many:true "tag" Ttext; prop "score" Tint; prop "status" Ttext; prop ~many:true "friend" Tlink;
    prop "price" (Tmoney 2); prop "owner" Tlink; prop "due" Tdate; prop "rate" Tfloat ]

(* dates about Paris's and New York's changes of 2026, and the year's last half hour; finite rates *)
let dues = [| 1774744200000; 1774746000000; 1774747800000; 1792888200000; 1792890000000; 1792891800000; 1798759800000; 1793511000000; 1793514600000; 1700000000000 |]
let rates = [| 0.5; 1.25; -2.; 1e10; 3.3; 0. |]

let messages = ref 0
let sames = ref 0
let laggings = ref 0

module Top = Question.Top

let windows = ref 0
let reports = ref 0

type watch = {
  q : Query.t;
  sel : Wire.select;
  extra : Question.Ask.item list;  (* its Truncs *)
  order : Top.order;  (* Sort and Limit, or none *)
  mutable sub : Live.sub option;
  mutable rows : Value.t array list;  (* as its messages left them *)
  mutable group : int;
  mutable started : bool;
  mutable ended : string option;
  mutable full : bool;  (* the next message finds its queue full *)
}

(* the naive answer: the bindings on the facts, projected on Give, or aggregated by key *)
let expected facts (q : Query.t) (sel : Wire.select) =
  let bs = C.naive facts q in
  match sel with
  | Wire.Give g ->
    let g = if Array.length g = 0 then Array.init q.vars Fun.id else g in
    List.sort compare (List.map (fun b -> Array.map (fun x -> b.(x)) g) bs)
  | Over _ -> assert false (* a window's answer: Find's rows (check_now) *)
  | Group (keys, aggs) ->
    let tbl = Hashtbl.create 16 in
    List.iter
      (fun b ->
        let k = Array.map (fun x -> b.(x)) keys in
        Hashtbl.replace tbl k (b :: Option.value (Hashtbl.find_opt tbl k) ~default:[]))
      bs;
    let num = function Value.Int n | Money n | Date n -> n | _ -> 0 in
    let typed like n = match like with Value.Money _ -> Value.Money n | Date _ -> Date n | _ -> Int n in
    Hashtbl.fold
      (fun k l acc ->
        let a =
          Array.map
            (function
              | Wire.Count -> Value.Int (List.length l)
              | Sum x -> typed (List.hd l).(x) (List.fold_left (fun s b -> s + num b.(x)) 0 l)
              | Min x -> typed (List.hd l).(x) (List.fold_left (fun s b -> min s (num b.(x))) max_int l)
              | Max x -> typed (List.hd l).(x) (List.fold_left (fun s b -> max s (num b.(x))) min_int l)
              | _ -> assert false (* a report's: Find's rows (check_now) *))
            aggs
        in
        Array.append k a :: acc)
      tbl []
    |> List.sort compare

let rec remove_one x = function [] -> None | y :: r when y = x -> Some r | y :: r -> Option.map (fun r -> y :: r) (remove_one x r)

let hubr = ref (Live.create (Store.empty ()) ~tag:0 ~durable:0)

let run seed =
  let r = Rng.make seed in
  let db = fork empty in
  let[@warning "-8"] (Ok [ name; tag; score; status; friend; price; owner; due; rate ]) = declare db props in
  (* a rule half of the time: friends are friends both ways; else, half of the time, an owner is a thing with a name,
     and what it owns is deleted with it (a cascade, seen by the watches as the rows it takes away) *)
  if Rng.int r 2 = 0 then
    ignore
      (define db
         [ { name = "both-ways"; vars = 2; where = [ { e = Var 0; p = friend; v = Var 1 } ]; ranges = [];
             head = Give { e = Var 1; p = friend; v = Var 0 } } ])
  else if Rng.int r 2 = 0 then ignore (Result.get_ok (link_to db [ owner, "name", Cascade ]));
  let v = ref (view db) in
  let views = Hashtbl.create 256 in
  Hashtbl.replace views !v.group !v;
  let things = ref [||] in
  let pick () = if Array.length !things = 0 then Store.max_thing !v + 1 else !things.(Rng.int r (Array.length !things)) in
  let statuses = [| "unpaid"; "paid"; "late" |] and tags = [| "hot"; "cold" |] and names = [| "ada"; "bob"; "cyd"; "dee" |] in
  let hub = Live.create !v ~tag:!v.group ~durable:!v.group in
  hubr := hub;
  let durable = ref !v.group and pending = ref [] in
  let watches = ref [] in
  let facts = Hashtbl.create 64 in
  let facts_at g = match Hashtbl.find_opt facts g with Some f -> f | None -> let f = C.facts_of_view (Hashtbl.find views g) in Hashtbl.replace facts g f; f in
  (* merges into runs of this seed's own disk *)
  let mdisk = Sim_disk.disk (Sim_disk.create (Rng.make seed)) in
  mdisk.mkdir "/merge";
  let merge (v : Store.view) take =
    let w = Snapshot.merge mdisk "/merge" "0123456789abcdef" v ~take ~level:(1 + take) { Journal.segment = 1; offset = 40; next = v.group + 1 } in
    Snapshot.install mdisk "/merge" w;
    w.view
  in
  (* a report's rows: Find's on that group's view *)
  let report w = w.extra <> [] || match w.sel with Wire.Group (_, a) -> Array.exists Agg.is_new a | Give _ -> false | Over _ -> true in
  let find_rows ?(order = Top.none) w g =
    let v = Hashtbl.find views g in
    let a = Answer.answer ~order ~extra:w.extra v w.q w.sel in
    List.init a.n (fun i -> Array.init a.cols (fun j -> Answer.value v a i j))
  in
  let check_now w g what =
    let f = facts_at g in
    if report w then incr reports;
    let want = if report w then List.sort compare (find_rows w g) else expected f w.q w.sel and got = List.sort compare w.rows in
    let want, got =
      if w.order = Top.none then want, got
      else begin
        (* in the order: the oracle's rows, and Find's on the view of that group *)
        incr windows;
        let o = C.top_rows w.order want and mine = C.top_rows { w.order with limit = 0 } w.rows in
        let find = find_rows ~order:w.order w g in
        C.check (find = o) "seed %d: %s of group %d: Find gives %d rows, the oracle %d" seed what g (List.length find) (List.length o);
        o, mine
      end
    in
    if want <> got && Sys.getenv_opt "LIVE_DEBUG" <> None then begin
      let pr l = String.concat " | " (List.map (fun r -> String.concat "," (Array.to_list (Array.map Value.to_string r))) l) in
      Printf.printf "question: %s\n  got: %s\n  want: %s\n  watch group %d\n" (String.concat "; " (List.map (fun (pt : Query.pattern) ->
        let t = function Query.Var x -> "?" ^ string_of_int x | Thing e -> "#" ^ string_of_int e | Val x -> Value.to_string x in
        Printf.sprintf "[%s %d %s]" (t pt.e) pt.p (t pt.v)) w.q.where)) (pr got) (pr want) w.group;
      (match w.sub with
       | Some s -> Printf.printf "  template held: %b, count %d, subs %d, slots %s, gone %b, in by_prop %b\n" (Hashtbl.mem !hubr.Live.templates s.t.tkey) s.t.count (Hashtbl.length s.t.subs)
           (String.concat "," (List.map (fun (k, n) -> Value.to_string k ^ ":" ^ string_of_int n) (List.of_seq (Hashtbl.to_seq s.t.slots.(0))))) s.gone
           (Hashtbl.fold (fun _ l acc -> acc || List.exists (fun (t', _) -> t' == s.t) l) !hubr.Live.by_prop false)
       | None -> ())
    end;
    C.check (want = got) "seed %d: %s of group %d: %d rows, %d expected" seed what g (List.length got) (List.length want)
  in
  let emit w (m : Live.msg) =
    match m with
    | Live.Ended e ->
      if e.code = "lagging" then incr laggings;
      w.ended <- Some e.code;
      w.sub <- None;
      true
    | _ when w.full -> w.full <- false; false
    | _ -> (
      incr messages;
      match m with
      | Answer a ->
        C.check (w.order = Top.none || C.in_order w.order a.rows) "seed %d: an answer's rows out of the order" seed;
        C.check (a.group <= !durable) "seed %d: an answer of group %d given before it is durable (%d)" seed a.group !durable;
        C.check (a.group >= w.group) "seed %d: an answer of group %d after %d" seed a.group w.group;
        w.rows <- a.rows; w.group <- a.group; w.started <- true; check_now w a.group "an answer"; true
      | Change c ->
        C.check (w.order = Top.none || (C.in_order w.order c.added && C.in_order w.order c.removed)) "seed %d: a change's rows out of the order" seed;
        C.check (w.started && c.group > w.group) "seed %d: a change of group %d after %d" seed c.group w.group;
        C.check (c.group <= !durable) "seed %d: a change of group %d given before it is durable (%d)" seed c.group !durable;
        List.iter (fun x -> match remove_one x w.rows with Some rows -> w.rows <- rows | None -> C.check false "seed %d: a row removed that is not there" seed) c.removed;
        w.rows <- c.added @ w.rows;
        w.group <- c.group;
        check_now w c.group "a change";
        true
      | Same s ->
        incr sames;
        C.check (w.started && s.group >= w.group) "seed %d: same %d after %d" seed s.group w.group;
        w.group <- s.group;
        check_now w s.group "same";
        true
      | Ended _ -> true)
  in
  let subscribe w ~from =
    w.ended <- None;
    match Live.subscribe ~extra:w.extra ~order:w.order hub w.q w.sel ~from ~emit:(emit w) with
    | s -> if w.ended = None then w.sub <- Some s (* its first message may end it at once (its queue full) *)
    | exception Query.Bad m -> C.check false "seed %d: a question refused: %s" seed m
  in
  let questions () =
    let st () = Value.Text statuses.(Rng.int r 3) and who () = pick () in
    let plain (q, sel) = q, sel, [] in
    match Rng.int r 12 with
    | 9 ->
      (* a report by owner: its prices' mean, median and spread, its different statuses and their list *)
      { Query.vars = 4; where = [ { e = Var 0; p = owner; v = Var 1 }; { e = Var 0; p = price; v = Var 2 }; { e = Var 0; p = status; v = Var 3 } ]; ranges = [] },
      Wire.Group ([| 1 |], [| Count; Avg 2; Quantile (2, 0.5, false); Stddev (2, false); Variance (2, true); Distinct 3; Values 3; Quantile (3, 0.5, true) |]), []
    | 10 ->
      (* a report of days in Paris: the dues truncated, the rates' mean and spread, the prices' sum and list *)
      { vars = 4; where = [ { e = Var 0; p = due; v = Var 1 }; { e = Var 0; p = rate; v = Var 2 }; { e = Var 0; p = price; v = Var 3 } ]; ranges = [] },
      Wire.Group ([| 4 |], [| Count; Sum 3; Avg 2; Stddev (2, false); Values 3; Min 3; Quantile (1, 0.25, false) |]),
      [ Question.Ask.Trunc (4, 1, (if Rng.bool r then "day" else "hour"), "Europe/Paris") ]
    | 11 ->
      (* each thing's hour in New York, in a Give *)
      { vars = 2; where = [ { e = Var 0; p = due; v = Var 1 } ]; ranges = [] }, Wire.Give [| 0; 2 |], [ Question.Ask.Trunc (2, 1, "hour", "America/New_York") ]
    | k -> plain @@
    match k with
    | 0 -> { Query.vars = 1; where = [ { e = Var 0; p = status; v = Val (st ()) } ]; ranges = [] }, Wire.Give [||]
    | 1 ->
      { vars = 2; where = [ { e = Var 0; p = owner; v = Val (Link (who ())) }; { e = Var 0; p = status; v = Val (Text "unpaid") }; { e = Var 0; p = price; v = Var 1 } ]; ranges = [] },
      Wire.Give [| 0; 1 |]
    | 2 -> { vars = 2; where = [ { e = Var 0; p = owner; v = Val (Link (who ())) }; { e = Var 0; p = price; v = Var 1 } ]; ranges = [] }, Wire.Give [| 1 |]
    | 3 ->
      { vars = 2; where = [ { e = Var 0; p = status; v = Val (st ()) }; { e = Var 0; p = price; v = Var 1 } ]; ranges = [] },
      Wire.Group ([||], [| Count; Sum 1; Min 1; Max 1 |])
    | 4 -> { vars = 3; where = [ { e = Var 0; p = owner; v = Var 1 }; { e = Var 0; p = price; v = Var 2 } ]; ranges = [] }, Wire.Group ([| 1 |], [| Count; Sum 2; Max 2 |])
    | 5 -> { vars = 3; where = [ { e = Var 0; p = friend; v = Var 1 }; { e = Var 1; p = name; v = Var 2 } ]; ranges = [] }, Wire.Give [| 0; 2 |]
    | 6 -> { vars = 1; where = [ { e = Thing (who ()); p = friend; v = Var 0 } ]; ranges = [] }, Wire.Give [||]
    | 7 ->
      let lo = Rng.int r 50 in
      { vars = 2; where = [ { e = Var 0; p = score; v = Var 1 } ]; ranges = [ 1, Int lo, Int (lo + 30) ] }, Wire.Give [||]
    | _ -> { vars = 2; where = [ { e = Var 0; p = tag; v = Val (Text tags.(Rng.int r 2)) }; { e = Var 0; p = name; v = Var 1 } ]; ranges = [] }, Wire.Give [| 1 |]
  in
  let add_watch () =
    let q, sel, extra = questions () in
    (* Sort and Limit half of the time on a Give: random keys, a limit of 1 to 5, or none *)
    let order =
      match sel with
      | Wire.Give g when Rng.int r 2 = 0 -> C.random_order r (if Array.length g = 0 then q.vars else Array.length g)
      | _ -> Top.none
    in
    let w = { q; sel; extra; order; sub = None; rows = []; group = 0; started = false; ended = None; full = false } in
    watches := w :: !watches;
    subscribe w ~from:0
  in
  let random_ops () =
    let x = pick () in
    match Rng.int r 9 with
    | 8 -> [ Resolve.Delete (x, "name") ]
    | 0 | 1 ->
      [ Resolve.Add (-1, name, Text names.(Rng.int r 4)); Add (-1, status, Text statuses.(Rng.int r 3)); Add (-1, price, Money (Rng.int r 900));
        Add (-1, owner, Link (pick ())); Add (-1, score, Int (Rng.int r 100)); Add (-1, due, Date dues.(Rng.int r (Array.length dues)));
        Add (-1, rate, Float rates.(Rng.int r (Array.length rates))) ]
    | 2 -> [ Add (x, status, Text statuses.(Rng.int r 3)) ]
    | 3 -> [ Add (x, price, Money (Rng.int r 900)); Add (x, score, Int (Rng.int r 100)); Add (x, due, Date dues.(Rng.int r (Array.length dues))); Add (x, rate, Float rates.(Rng.int r (Array.length rates))) ]
    | 4 -> (match Cepheus.values !v x tag with t :: _ when Rng.int r 2 = 0 -> [ Retract (x, tag, t) ] | _ -> [ Add (x, tag, Text tags.(Rng.int r 2)) ])
    | 5 -> (match Cepheus.values !v x friend with f :: _ when Rng.int r 2 = 0 -> [ Retract (x, friend, f) ] | _ -> [ Add (x, friend, Link (pick ())) ])
    | 6 -> List.map (fun (p, y) -> Resolve.Retract (x, p, y)) (Cepheus.get !v x |> List.filter (fun (p, _) -> p >= Schema.first_prop))
    | _ -> [ Add (x, owner, Link (pick ())); Add (x, name, Text names.(Rng.int r 4)) ]
  in
  for _ = 1 to 6 do add_watch () done;
  let rounds = 60 + Rng.int r 60 in
  for _ = 1 to rounds do
    (* a frame of one to four groups *)
    let gs = ref [] in
    for _ = 1 to 1 + Rng.int r 4 do
      let n = !v.group + 1 in
      match Resolve.resolve !v ~n ~time:n ~by:0 ~why:"" (random_ops ()) with
      | Ok (v', g, temps) ->
        v := v';
        Hashtbl.replace views n v';
        gs := g :: !gs;
        List.iter (fun (_, e) -> things := Array.append !things [| e |]) temps
      | Error _ -> ()
    done;
    if !gs <> [] then begin
      if Sys.getenv_opt "LIVE_DEBUG" <> None then
        List.iter (fun (g : Group.t) -> Printf.printf "group %d: %s\n" g.n (String.concat "; " (Array.to_list (Array.map (fun (c : Group.change) ->
          Printf.sprintf "%d %d %d %s" (Group.code c.kind) c.e c.p (Value.to_string c.v)) g.changes)))) (List.rev !gs);
      Live.frame hub ~tag:!v.group (List.rev !gs) !v;
      pending := !v.group :: !pending
    end;
    (* durable now, or a frame or two later *)
    if Rng.int r 3 > 0 && !pending <> [] then begin
      durable := List.hd !pending;
      pending := [];
      Live.durable hub !durable;
      (* a watch that got no message of a durable frame: its rows did not change *)
      List.iter (fun w -> if w.started && w.sub <> None && w.ended = None && not w.full then check_now w !durable "no message") !watches
    end;
    (* the view on runs, as after a merge *)
    if Rng.int r 10 = 0 then begin
      let v' = if Rng.int r 2 = 0 then merge !v 0 else merge !v (Array.length !v.runs) in
      v := v';
      Hashtbl.replace views v'.group v';
      Live.rebase hub v'
    end;
    match Rng.int r 20 with
    | 0 | 1 -> add_watch ()
    | 2 -> (match !watches with w :: _ when w.sub <> None -> w.full <- true | _ -> ())
    | 3 ->
      (* a watch stops and resumes from its group *)
      (match List.filter (fun w -> w.sub <> None && w.started) !watches with
       | w :: _ ->
         Live.unsubscribe hub (Option.get w.sub);
         w.sub <- None;
         subscribe w ~from:w.group
       | [] -> ())
    | 4 when Rng.int r 4 = 0 ->
      if Sys.getenv_opt "LIVE_DEBUG" <> None then print_endline "reset";
      (* a large group: every watch asked again *)
      Live.reset hub !v ~tag:!v.group
    | _ -> ()
  done;
  (* the end: everything durable; each watch that fell behind watches again from its group *)
  durable := !v.group;
  Live.durable hub !durable;
  List.iter (fun w -> if w.sub = None then subscribe w ~from:w.group) !watches;
  (* no change since a watch's last message: its rows are the answer now *)
  List.iter (fun w -> if w.started && w.sub <> None && w.ended = None then check_now w !v.group "the end") !watches

(* Past 63 bits at a frame: a watch of a Sum that a write takes past them ends invalid, naming it (as Find refuses
   it), by an addition and by a removal, upward and downward; the watches beside it (one of the same template, other
   constants) go on; a Sum that passes them and comes back within one frame is given; a watch of one past them is
   refused; a watch whose new date's year starts before the least date (Trunc) ends invalid, the others go on *)
let past () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ status; total; due ]) = declare db [ prop "bill/status" Ttext; prop "bill/total" Tint; prop "bill/due" Tdate ] in
  let v = ref (view db) in
  let hub = Live.create !v ~tag:!v.group ~durable:max_int in
  let write ops =
    let n = !v.group + 1 in
    match Resolve.resolve !v ~n ~time:n ~by:0 ~why:"" ops with
    | Ok (v', g, temps) -> v := v'; Live.frame hub ~tag:v'.group [ g ] v'; List.map snd temps
    | Error (Resolve.Conflict m | Invalid m | Not_unique m) -> C.fail "past: a write refused: %s" m; []
  in
  let of_status st = { Query.vars = 2; where = [ { e = Var 0; p = status; v = Val (Text st) }; { e = Var 0; p = total; v = Var 1 } ]; ranges = [] } in
  let watch ?(extra = []) q sel =
    let msgs = ref [] in
    ignore (Live.subscribe ~extra hub q sel ~from:0 ~emit:(fun m -> msgs := m :: !msgs; true));
    msgs
  in
  let sums = Wire.Group ([||], [| Wire.Count; Sum 1 |]) in
  let last (m : Live.msg list ref) = match !m with x :: _ -> Some x | [] -> None in
  let rows = function Some (Live.Answer a) -> a.rows | Some (Change c) -> c.added | _ -> [] in
  let ended m = match last m with Some (Live.Ended e) -> Some (e.code, e.message) | _ -> None in
  let bill st x = [ Resolve.Add (-1, status, Text st); Add (-1, total, Int x) ] in
  let unpaid = watch (of_status "unpaid") sums and paid = watch (of_status "paid") sums and late = watch (of_status "late") sums in
  let days = watch ~extra:[ Question.Ask.Trunc (2, 1, "year", "UTC") ] { Query.vars = 2; where = [ { e = Var 0; p = due; v = Var 1 } ]; ranges = [] } (Wire.Group ([| 2 |], [| Wire.Count |])) in
  ignore (write (bill "unpaid" max_int @ [ Resolve.Add (-2, status, Text "paid"); Add (-2, total, Int 5) ]));
  C.check (rows (last unpaid) = [ [| Int 1; Int max_int |] ] && rows (last paid) = [ [| Int 1; Int 5 |] ]) "past: the sums up to the largest int";
  ignore (write (bill "unpaid" 1 @ [ Resolve.Add (-2, status, Text "paid"); Add (-2, total, Int 6) ]));
  C.check (ended unpaid = Some ("invalid", "Sum of bill/total passed the 63 bits of an Int: group by a key, or ask its Avg and Count (exact)"))
    "past: a watch of a Sum past 2^62 by an addition ends invalid, naming it: %s" (match ended unpaid with Some (_, m) -> m | None -> "not ended");
  C.check (rows (last paid) = [ [| Int 2; Int 11 |] ] && ended paid = None) "past: the watch of the same template beside it goes on";
  (match Live.subscribe hub (of_status "unpaid") sums ~from:0 ~emit:(fun _ -> true) with
   | _ -> C.fail "past: a watch of a Sum past 63 bits taken"
   | exception Query.Bad m -> C.check (String.length m > 7 && String.sub m 0 7 = "Sum of ") "past: a watch of a Sum past 63 bits refused: %s" m);
  (* past 2^62 and back within one frame (one group): given, the largest int exactly *)
  ignore (write (bill "late" max_int @ [ Resolve.Add (-2, status, Text "late"); Add (-2, total, Int max_int); Add (-3, status, Text "late"); Add (-3, total, Int (-max_int)) ]));
  C.check (rows (last late) = [ [| Int 3; Int max_int |] ] && ended late = None) "past: past 2^62 and back in one frame, given";
  (* by a removal: upward (a -1 taken away from the largest int), downward (a 1 from the least) *)
  let up = watch (of_status "up") sums and down = watch (of_status "down") sums in
  let u = write (bill "up" max_int @ [ Resolve.Add (-2, status, Text "up"); Add (-2, total, Int (-1)); Add (-3, status, Text "up"); Add (-3, total, Int 1) ]) in
  let d = write (bill "down" min_int @ [ Resolve.Add (-2, status, Text "down"); Add (-2, total, Int 1); Add (-3, status, Text "down"); Add (-3, total, Int (-1)) ]) in
  C.check (rows (last up) = [ [| Int 3; Int max_int |] ] && rows (last down) = [ [| Int 3; Int min_int |] ]) "past: the largest and the least ints, exactly";
  (match u, d with
   | [ _; um1; _ ], [ _; dp1; _ ] ->
     ignore (write [ Resolve.Retract (um1, total, Int (-1)) ]);
     ignore (write [ Resolve.Retract (dp1, total, Int 1) ]);
     C.check (match ended up, ended down with Some ("invalid", a), Some ("invalid", b) -> String.sub a 0 7 = "Sum of " && String.sub b 0 7 = "Sum of " | _ -> false)
       "past: a removal past the largest and the least ints ends the watch invalid"
   | _ -> C.fail "past: the things of the writes");
  (* Trunc at a frame: a date of 146 million years before 1970, its year before the least date *)
  ignore (write [ Resolve.Add (-1, due, Date 1_700_000_000_000) ]);
  C.check (rows (last days) <> [] && ended days = None) "past: a watch of the years of the dues";
  let others = watch (of_status "paid") sums in
  ignore (write [ Resolve.Add (-1, due, Date (-4611686018427386000)); Add (-2, status, Text "paid"); Add (-2, total, Int 1) ]);
  C.check (match ended days with Some ("invalid", m) -> String.length m > 21 && String.sub m 0 21 = "Trunc of bill/due to " | _ -> false)
    "past: a Trunc past the least date at a frame ends its watch invalid: %s" (match ended days with Some (_, m) -> m | None -> "not ended");
  C.check (rows (last others) = [ [| Int 3; Int 12 |] ] && rows (last paid) = [ [| Int 3; Int 12 |] ]) "past: the other watches of the frame go on"

let () =
  let seeds = ref 400 and one = ref None in
  Arg.parse [ "--seeds", Arg.Set_int seeds, "N"; "--seed", Arg.Int (fun s -> one := Some s), "N" ] ignore "live_sim.exe";
  past ();
  (match !one with Some s -> run s | None -> for s = 1 to !seeds do run s done);
  Printf.printf "live: %d messages checked (%d same, %d lagging; %d checks of a window against Find; %d of a report)\n" !messages !sames !laggings !windows !reports;
  C.finish "live"
