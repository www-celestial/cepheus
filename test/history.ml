(* The history: past views, groups read backwards, revert and restore.

   - at: on random workloads with rules (two defined at the start, one defined and one undefined along the way), on a
     disk database of small journal segments (merged now and then) and on a fork, every past group's view: its facts,
     asserted and derived, with their states, and its rules, are those of the view the database gave after that group,
     and (the disk database) of a replay of its journal from the start up to it;
   - at: before a rename, the old facts under the new name; past the cap, Too_old with the oldest group reached;
     an erased value reads missing, the view's erased set (on a fork, and on a disk database after its compaction);
   - groups: by, why's prefix, time, numbers and things against a filter of every group, page after page;
   - revert: a group's asserted changes undone, its derived facts following; a later change a conflict naming its
     group, partial leaving it; several groups at once; restore: a thing as it was at a group. *)

open Cepheus
module C = Check

let ok what = function Ok x -> x | Error e -> failwith (Printf.sprintf "%s: %s" what (Cepheus.message e))
let section s = Printf.printf "- history: %s\n%!" s

(* the facts of things (not the schema's), with their states: 1 asserted, 2 only derived *)
let states (v : Store.view) =
  C.F.fold
    (fun (e, p, x) acc ->
      let st = match Store.word v x with Some w -> Store.state v e p w | None -> 0 in
      (e, p, x, st) :: acc)
    (C.user_facts v) []
  |> List.sort compare

let rules_of (v : Store.view) = List.sort compare (List.map snd (Schema.rules v.schema))

let show l = String.concat " " (List.map (fun (e, p, x, st) -> Printf.sprintf "(%d %d %s %d)" e p (Value.to_string x) st) l)

type props = { name : int; score : int; tags : int; friend : int; known : int; big : int; best : int }

let declare_all db =
  let[@warning "-8"] [ name; score; tags; friend; known; big; best ] =
    ok "declare"
      (declare db
         [ prop "p/name" Ttext; prop "p/score" Tint; prop ~many:true "p/tags" Ttext; prop ~many:true "p/friend" Tlink;
           prop ~many:true "p/known" Tlink; prop "p/big" Tbool; prop ~many:true "p/best" Tlink ])
  in
  { name; score; tags; friend; known; big; best }

let knows ps = { name = "knows"; vars = 2; where = [ { e = Var 0; p = ps.friend; v = Var 1 } ]; ranges = []; head = Give { e = Var 1; p = ps.known; v = Var 0 } }
let big ps = { name = "big"; vars = 2; where = [ { e = Var 0; p = ps.score; v = Var 1 } ]; ranges = [ (1, Int 30, Int max_int) ]; head = Give { e = Var 0; p = ps.big; v = Val (Bool true) } }

let best ps =
  { name = "best"; vars = 2; where = [ { e = Var 0; p = ps.friend; v = Var 1 }; { e = Var 1; p = ps.big; v = Val (Bool true) } ]; ranges = [];
    head = Give { e = Var 0; p = ps.best; v = Var 1 } }

(* a random workload: [steps] writes on [db], the view after each kept by its group *)
let workload r db ps steps (seen : (int, Store.view) Hashtbl.t) =
  ignore (ok "define" (define db [ knows ps; big ps ]));
  Hashtbl.replace seen (view db).group (view db);
  let things = ref [||] in
  let pick () = !things.(Rng.int r (Array.length !things)) in
  let words = [| "red"; "blue"; "green"; "ochre" |] in
  for step = 1 to steps do
    let ops =
      if Array.length !things < 3 || Rng.int r 5 = 0 then
        [ Add (-1, ps.name, Text (Printf.sprintf "n%d" step)); Add (-1, ps.score, Int (Rng.int r 60)); Add (-1, ps.tags, Text words.(Rng.int r 4)) ]
      else
        let x = pick () in
        match Rng.int r 7 with
        | 0 -> [ Add (x, ps.score, Int (Rng.int r 60)) ]
        | 1 -> [ Add (x, ps.friend, Link (pick ())) ]
        | 2 -> (match values (view db) x ps.friend with y :: _ -> [ Retract (x, ps.friend, y) ] | [] -> [ Add (x, ps.friend, Link (pick ())) ])
        | 3 -> [ Add (x, ps.tags, Text words.(Rng.int r 4)); Add (x, ps.name, Text (Printf.sprintf "m%d" step)) ]
        | 4 -> (match values (view db) x ps.tags with t :: _ -> [ Retract (x, ps.tags, t) ] | [] -> [ Add (x, ps.tags, Text "new") ])
        | 5 -> [ Delete (x, "p") ]
        | _ -> [ Add (x, ps.score, Int (Rng.int r 60)); Add (pick (), ps.friend, Link x) ]
    in
    (match write db ~by:(Rng.int r 3) ~why:(Printf.sprintf "step %d" step) ops with
     | Ok rc -> List.iter (fun (_, e) -> things := Array.append !things [| e |]) rc.things
     | Error _ -> ());
    if step = steps / 3 then ignore (ok "define best" (define db [ best ps ]));
    if step = 2 * steps / 3 then ok "undefine big" (undefine db [ "big" ]);
    Hashtbl.replace seen (view db).group (view db)
  done

let compare_at what db (seen : (int, Store.view) Hashtbl.t) ~from ~replay =
  let newest = (view db).group in
  for n = from to newest do
    match at db n with
    | Error (`Too_old m) -> C.fail "%s: at %d: too old (%d)" what n m
    | Error (`Failed e) -> C.fail "%s: at %d: %s" what n (Cepheus.message e)
    | Ok past ->
      C.check (past.group = n) "%s: at %d: the view's group %d" what n past.group;
      (match Hashtbl.find_opt seen n with
       | Some v ->
         let a = states past and b = states v in
         C.check (a = b) "%s: at %d: the facts %s, expected %s" what n (show a) (show b);
         C.check (rules_of past = rules_of v) "%s: at %d: the rules of then" what n
       | None -> ());
      Option.iter (fun rp -> let b = states (rp n) in C.check (states past = b) "%s: at %d: as the journal replayed" what n) replay
  done

(* a fork whose history starts now: its first history request (at its own group) *)
let kept_fork () =
  let db = fork empty in
  ignore (at db (view db).group);
  db

let at_random seeds =
  section "at: every past group's view against the views it gave and a replay from the start";
  let limit = !Journal.segment_limit in
  Journal.segment_limit := 2048;
  for seed = 1 to seeds do
    let r = Rng.make seed in
    (* a fork of Empty *)
    let f = kept_fork () in
    let ps = declare_all f in
    let seen = Hashtbl.create 64 in
    workload r f ps 40 seen;
    compare_at (Printf.sprintf "seed %d: fork" seed) f seen ~from:(Resolve.empty.group) ~replay:None;
    (* a disk database, merged now and then *)
    let dir = C.tmpdir (Printf.sprintf "history-%d" seed) in
    let db = ok "open" (open_ dir) in
    let ps = declare_all db in
    let seen = Hashtbl.create 64 in
    workload r db ps 20 seen;
    ok "snapshot" (snapshot db);
    workload r db ps 20 seen;
    let id = Engine.read_meta Disk.real dir in
    let replay n =
      let v = ref (Store.empty ()) in
      Journal.read Disk.real (Filename.concat dir "journal") id (fun g -> if g.Group.n <= n then v := Resolve.replay !v g);
      !v
    in
    compare_at (Printf.sprintf "seed %d: disk" seed) db seen ~from:1 ~replay:(Some replay);
    close db;
    C.rmrf dir
  done;
  Journal.segment_limit := limit

(* a fork keeps its groups from its first history request on, not before: its plain writes keep nothing *)
let fork_lazy () =
  section "a fork's history: from its first request on";
  let db = fork empty in
  let[@warning "-8"] [ n ] = ok "declare" (declare db [ prop ~many:true "c/n" Tint ]) in
  let x = thing (ok "x" (write db [ Add (-1, n, Int 0) ])) (-1) in
  let before = (view db).group in
  for i = 1 to 3 do ignore (ok "w" (write db [ Add (x, n, Int i) ])) done;
  (* the groups kept, as a fork keeps them: none before a history request, then each *)
  let gs = match groups db any_group with Ok (gs, _) -> gs | Error _ -> [] in
  let k = History.kept_from 0 in
  List.iter (History.keep k) gs;
  C.check (k.past_n = 0) "lazy: plain fork writes keep no group (%d changes kept)" k.past_n;
  (match at db before with
   | Error (`Too_old m) -> C.check (m > before) "lazy: the history starts at the first request (group %d)" m
   | _ -> C.fail "lazy: a group before the first request reached");
  let start = (view db).group in
  ignore (ok "w" (write db [ Add (x, n, Int 9) ]));
  (match at db start with Ok v -> C.check (List.length (values v x n) = 4) "lazy: a group after the first request reached" | Error _ -> C.fail "lazy: refused after the first request")

let at_rename () =
  section "at: before a rename, the old facts under the new name";
  let db = kept_fork () in
  let[@warning "-8"] [ title ] = ok "declare" (declare db [ prop "doc/title" Ttext ]) in
  let x = thing (ok "a" (write db [ Add (-1, title, Text "first") ])) (-1) in
  let g = (view db).group in
  ok "rename" (migrate db [ Rename ("doc/title", "doc/heading") ]);
  ignore (ok "b" (write db [ Add (x, title, Text "second") ]));
  match at db g with
  | Ok past ->
    C.check (property past "doc/heading" = Some title && property past "doc/title" = None) "rename: the new name in the past view";
    C.check (values past x title = [ Text "first" ]) "rename: the old value under the new name"
  | Error _ -> C.fail "rename: at refused"

let at_cap () =
  section "at: past the cap, Too_old with the oldest group reached";
  let cap = !History.cap in
  History.cap := 10;
  let db = kept_fork () in
  let[@warning "-8"] [ n ] = ok "declare" (declare db [ prop ~many:true "c/n" Tint ]) in
  let x = thing (ok "x" (write db [ Add (-1, n, Int 0) ])) (-1) in
  let first = (view db).group in
  (* groups of 3 changes each: 10 changes undo 3 groups *)
  for i = 1 to 6 do ignore (ok "w" (write db [ Add (x, n, Int (3 * i)); Add (x, n, Int ((3 * i) + 1)); Add (x, n, Int ((3 * i) + 2)) ])) done;
  let newest = (view db).group in
  (match at db first with
   | Error (`Too_old m) -> C.check (m = newest - 3) "cap: the oldest reached is %d, expected %d" m (newest - 3)
   | Ok _ -> C.fail "cap: a view past the cap"
   | Error (`Failed e) -> C.fail "cap: %s" (Cepheus.message e));
  (match at db (newest - 3) with Ok v -> C.check (List.length (values v x n) = 1 + 9) "cap: the oldest view reached" | Error _ -> C.fail "cap: the oldest refused");
  (* a fork forgets its groups past the cap (and a quarter more) *)
  for i = 7 to 12 do ignore (ok "w" (write db [ Add (x, n, Int (3 * i)); Add (x, n, Int ((3 * i) + 1)); Add (x, n, Int ((3 * i) + 2)) ])) done;
  (match at db first with Error (`Too_old m) -> C.check (m > first) "cap: a fork forgot its oldest groups (%d)" m | _ -> C.fail "cap: a fork reached a forgotten group");
  History.cap := cap

let at_erased () =
  section "at: an erased value reads missing, the view's erased set";
  let check_db what db =
    let[@warning "-8"] [ pname; note ] = ok "declare" (declare db [ prop "person/name" Ttext; prop "note/text" Ttext ]) in
    let r = ok "w" (write db [ Add (-1, pname, Text "Zed Secret"); Add (-1, note, Text "kept note") ]) in
    let z = thing r (-1) in
    let g1 = (view db).group in
    ignore (ok "w2" (write db [ Add (z, pname, Text "Zed Newer") ]));
    let g2 = (view db).group in
    ignore (ok "erase" (write db [ Erase (z, "person") ]));
    (what, db, z, pname, note, g1, g2)
  in
  let verify (what, db, z, pname, note, g1, g2) =
    List.iter
      (fun g ->
        match at db g with
        | Ok past ->
          C.check (values past z pname = []) "%s: at %d: the erased name reads missing" what g;
          C.check (values past z note = [ Text "kept note" ]) "%s: at %d: the other kind's fact kept" what g;
          C.check past.erased "%s: at %d: erased set" what g
        | Error _ -> C.fail "%s: at %d refused" what g)
      [ g1; g2 ]
  in
  verify (check_db "fork" (kept_fork ()));
  let dir = C.tmpdir "history-erase" in
  let db = ok "open" (open_ dir) in
  let t = check_db "disk" db in
  verify t;
  ok "compact" (compact db);
  verify t;
  close db;
  let db = ok "open again" (open_ dir) in
  let what, _, z, pname, note, g1, g2 = t in
  verify (what ^ " reopened", db, z, pname, note, g1, g2);
  close db;
  C.rmrf dir

let groups_filters seeds =
  section "groups: by, why's prefix, time, numbers and things against a filter of every group";
  for seed = 1 to seeds do
    let r = Rng.make (seed + 500) in
    let run what db ~low =
      let ps = declare_all db in
      let seen = Hashtbl.create 64 in
      workload r db ps 30 seen;
      let every, next = ok "every" (groups db { any_group with limit = 1000 }) in
      let top = (view db).group in
      C.check (next = None && List.map (fun (g : Group.t) -> g.n) every = List.init (top - low + 1) (fun i -> top - i)) "%s: every group from %d, the newest first (%d)" what low (List.length every);
      for _ = 1 to 20 do
        let pick () = List.nth every (Rng.int r (List.length every)) in
        let g1 = pick () and g2 = pick () in
        let t1 = float_of_int (min g1.time g2.time) /. 1000. and t2 = float_of_int (max g1.time g2.time) /. 1000. in
        let things = match Rng.int r 3 with 0 -> [] | _ -> List.sort_uniq compare (List.filter_map (fun (c : Group.change) -> if c.e >= Schema.first_thing then Some c.e else None) (Array.to_list (pick ()).changes)) in
        let things = match things with x :: _ when Rng.bool r -> [ x ] | l -> l in
        let f =
          { by = (if Rng.bool r then Some (Rng.int r 3) else None); why_prefix = (if Rng.bool r then Some (if Rng.bool r then "step 1" else "step") else None);
            from_ = (if Rng.int r 3 = 0 then Some t1 else None); until = (if Rng.int r 3 = 0 then Some t2 else None);
            after = (if Rng.int r 3 = 0 then Some (Rng.int r 20) else None); before = (if Rng.int r 3 = 0 then Some (10 + Rng.int r 30) else None);
            things; limit = 1 + Rng.int r 5 }
        in
        let want =
          List.filter
            (fun (g : Group.t) ->
              (match f.by with Some b -> g.by = b | None -> true)
              && (match f.why_prefix with Some p -> String.starts_with ~prefix:p g.why | None -> true)
              && (match f.from_ with Some t -> float_of_int g.time >= t *. 1000. | None -> true)
              && (match f.until with Some t -> float_of_int g.time <= t *. 1000. | None -> true)
              && (match f.after with Some a -> g.n > a | None -> true)
              && (match f.before with Some b -> g.n < b | None -> true)
              && (f.things = [] || Array.exists (fun (c : Group.change) -> List.mem c.e f.things) g.changes))
            every
        in
        (* page after page, each at most the limit, from the [before] given back *)
        let rec pages before acc k =
          if k > 200 then (C.fail "%s: pages never end" what; List.rev acc)
          else
            let gs, next = ok "groups" (groups db { f with before }) in
            C.check (List.length gs <= f.limit) "%s: a page within its limit" what;
            match next with None -> List.rev_append acc gs | Some b -> pages (Some b) (List.rev_append gs acc) (k + 1)
        in
        let got = pages f.before [] 0 in
        C.check (List.map (fun (g : Group.t) -> g.n) got = List.map (fun (g : Group.t) -> g.n) want) "%s: the groups that pass (%d, expected %d)" what (List.length got) (List.length want);
        (* history: the groups of the things, their changes those things' only *)
        if things <> [] then begin
          let h, _ = ok "history" (history db things ~limit:1000 ~before:None) in
          let hw = List.filter (fun (g : Group.t) -> Array.exists (fun (c : Group.change) -> List.mem c.e things) g.changes) every in
          C.check (List.map (fun (g : Group.t) -> g.n) h = List.map (fun (g : Group.t) -> g.n) hw) "%s: history of the things" what;
          C.check (List.for_all (fun (g : Group.t) -> Array.for_all (fun (c : Group.change) -> List.mem c.e things) g.changes) h) "%s: history gives the things' changes only" what
        end
      done
    in
    run (Printf.sprintf "seed %d: fork" seed) (kept_fork ()) ~low:(Resolve.empty.group + 1);
    let dir = C.tmpdir (Printf.sprintf "history-groups-%d" seed) in
    let db = ok "open" (open_ dir) in
    run (Printf.sprintf "seed %d: disk" seed) db ~low:1;
    close db;
    C.rmrf dir
  done

(* the writes of [ops] on db, Ok or the error's text *)
let apply db ops = match write db ~why:"revert" ops with Ok _ -> Ok () | Error e -> Error (Cepheus.message e)

let revert_tests () =
  section "revert: a group's asserted changes undone, its derived facts following; a later change a conflict";
  let db = kept_fork () in
  let ps = declare_all db in
  ignore (ok "rules" (define db [ knows ps; big ps; best ps ]));
  let r = ok "people" (write db [ Add (-1, ps.name, Text "Ada"); Add (-1, ps.score, Int 10); Add (-2, ps.name, Text "Bo"); Add (-2, ps.score, Int 50) ]) in
  let a = thing r (-1) and b = thing r (-2) in
  let before = (view db).group in
  ignore (ok "g" (write db [ Add (a, ps.friend, Link b); Add (a, ps.score, Int 40); Add (a, ps.tags, Text "x"); Add (b, ps.tags, Text "y") ]));
  let g = (view db).group in
  let past = Result.get_ok (at db before) in
  let gs, _ = ok "groups" (groups db { any_group with after = Some (g - 1); before = Some (g + 1) }) in
  C.check (List.length gs = 1) "revert: the group read";
  (match revert_ops (view db) gs ~later:[] ~partial:false with
   | Ok (ops, rep) ->
     C.check (rep.reverted = 4 && rep.skipped = []) "revert: 4 facts put back (%d)" rep.reverted;
     (match apply db ops with
      | Ok () ->
        C.check (states (view db) = states past) "revert: the facts as before the group, derived ones too: %s, expected %s" (show (states (view db))) (show (states past))
      | Error m -> C.fail "revert: the write refused: %s" m)
   | Error e -> C.fail "revert: %s" (Cepheus.message e));
  (* a later change: a conflict naming its group; partial leaves it *)
  ignore (ok "g1" (write db [ Add (a, ps.score, Int 41); Add (a, ps.tags, Text "z") ]));
  let g1 = (view db).group in
  ignore (ok "g2" (write db [ Add (a, ps.score, Int 42) ]));
  let g2 = (view db).group in
  let gs, _ = ok "groups" (groups db { any_group with after = Some (g1 - 1); before = Some (g1 + 1) }) in
  let later, _ = ok "later" (history db [ a ] ~limit:100 ~before:None) in
  let later = List.filter (fun (h : Group.t) -> h.n > g1) later in
  (match revert_ops (view db) gs ~later ~partial:false with
   | Error (Conflict m) -> C.check (C.contains m (Printf.sprintf "group %d" g2)) "revert: the conflict names group %d: %s" g2 m
   | Ok _ -> C.fail "revert: a later change not seen"
   | Error e -> C.fail "revert: %s" (Cepheus.message e));
  (match revert_ops (view db) gs ~later ~partial:true with
   | Ok (ops, rep) ->
     C.check (rep.skipped = [ (a, ps.score, Int 41, g2) ] && rep.reverted = 1) "revert: partial skips the score, reverts the tag";
     (match apply db ops with
      | Ok () -> C.check (values (view db) a ps.score = [ Int 42 ] && not (List.mem (Value.Text "z") (values (view db) a ps.tags))) "revert: partial written"
      | Error m -> C.fail "revert: partial refused: %s" m)
   | Error e -> C.fail "revert: partial: %s" (Cepheus.message e));
  (* two groups at once, the newest first: the score back to what it was before both *)
  let s0 = values (view db) b ps.score in
  ignore (ok "h1" (write db [ Add (b, ps.score, Int 1) ]));
  let h1 = (view db).group in
  ignore (ok "h2" (write db [ Add (b, ps.score, Int 2) ]));
  let gs, _ = ok "groups" (groups db { any_group with after = Some (h1 - 1) }) in
  (match revert_ops (view db) gs ~later:[] ~partial:false with
   | Ok (ops, _) -> (match apply db ops with Ok () -> C.check (values (view db) b ps.score = s0) "revert: two groups at once" | Error m -> C.fail "revert: two groups: %s" m)
   | Error e -> C.fail "revert: two groups: %s" (Cepheus.message e));
  (* the schema's facts and the rules' are kept *)
  let gs, _ = ok "all" (groups db { any_group with limit = 1000 }) in
  let schema_groups = List.filter (fun (g : Group.t) -> Array.exists (fun (c : Group.change) -> c.e < Schema.first_thing) g.changes) gs in
  (match revert_ops (view db) schema_groups ~later:[] ~partial:true with
   | Ok (_, rep) -> C.check (rep.kept > 0) "revert: the schema's and the rules' facts kept (%d)" rep.kept
   | Error e -> C.fail "revert: schema: %s" (Cepheus.message e))

let restore_tests () =
  section "restore: a thing as it was at a group";
  let db = kept_fork () in
  let ps = declare_all db in
  ignore (ok "rules" (define db [ knows ps ]));
  let r = ok "a" (write db [ Add (-1, ps.name, Text "Ada"); Add (-1, ps.tags, Text "one"); Add (-1, ps.tags, Text "two"); Add (-2, ps.name, Text "Bo") ]) in
  let a = thing r (-1) and b = thing r (-2) in
  ignore (ok "f" (write db [ Add (a, ps.friend, Link b) ]));
  let n = (view db).group in
  ignore (ok "c1" (write db [ Add (a, ps.name, Text "Ada Lovelace"); Retract (a, ps.tags, Text "one"); Add (a, ps.tags, Text "three"); Retract (a, ps.friend, Link b) ]));
  ignore (ok "c2" (write db [ Add (b, ps.name, Text "Bo B") ]));
  let past = Result.get_ok (at db n) in
  let ops = restore_ops (view db) ~past [ a ] in
  (match apply db ops with
   | Ok () ->
     let mine v = List.filter (fun (e, _, _, _) -> e = a || e = b) (states v) in
     let want = List.filter (fun (e, _, _, _) -> e = a) (states past) and got = List.filter (fun (e, _, _, _) -> e = a) (states (view db)) in
     C.check (got = want) "restore: the thing's facts as then: %s, expected %s" (show got) (show want);
     C.check (values (view db) b ps.name = [ Text "Bo B" ]) "restore: another thing untouched";
     C.check (List.exists (fun (e, p, _, st) -> e = b && p = ps.known && st = 2) (mine (view db))) "restore: the derived fact back"
   | Error m -> C.fail "restore: refused: %s" m)

let () =
  let seeds = ref 6 in
  Arg.parse [ ("--seeds", Arg.Set_int seeds, "N random workloads") ] ignore "history [--seeds N]";
  at_random !seeds;
  fork_lazy ();
  at_rename ();
  at_cap ();
  at_erased ();
  groups_filters (max 1 (!seeds / 2));
  revert_tests ();
  restore_tests ();
  C.finish "history"
