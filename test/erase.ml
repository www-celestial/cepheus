(* Erase and retention on real files:

   - a person erased (Erase), with the order a cascade deletes with them: after the compaction, no byte of their
     texts in any file of the database (journal, runs, dictionary), the other facts whole, the history replayed
     from the journal without them, a fact a rule derived from them proved by cepheus/erased, the database verified;
   - an Erase a link refuses (on_delete refuse) is refused, a Delete still a Delete (nothing recorded);
   - a kill -9 during the compaction (its run written and not named, a segment written beside and not renamed, one
     renamed and not the next, the file of erasures not yet removed): the next open finishes it, nothing else lost;
   - retention: a kind kept 1 day, its things made before erased by expire, the newer kept;
   - a database written before the erasures opens, its facts whole.

   The child mode ([--kill-at N DIR]) opens DIR on a disk that kills the process at its N-th step: a rename of a file
   whose name ends with ".tmp" (the run, a segment written again), or the removal of the file of erasures. *)

open Cepheus
module C = Check

let ( // ) = Filename.concat
let root = (try Sys.getenv "CEPHEUS_TMP" with Not_found -> Filename.get_temp_dir_name ()) // "cepheus-erase"

let rec rm_rf p =
  if Sys.file_exists p then
    if Sys.is_directory p then (Array.iter (fun n -> rm_rf (p // n)) (Sys.readdir p); Unix.rmdir p) else Sys.remove p

let fresh name =
  if not (Sys.file_exists root) then Unix.mkdir root 0o755;
  let d = root // name in
  rm_rf d;
  d

let ok what = function Ok x -> x | Error e -> failwith (Printf.sprintf "%s: %s" what (Cepheus.message e))

let rec files d = if Sys.is_directory d then List.concat_map (fun n -> files (d // n)) (List.sort compare (Array.to_list (Sys.readdir d))) else [ d ]

let read f = In_channel.with_open_bin f In_channel.input_all

let contains hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  n = 0 || go 0

(* the files of [dir] that hold [s] *)
let holding dir s = List.filter (fun f -> contains (read f) s) (files dir)

let secrets = [ "Zebulon Quixotic"; "zq-old-secret@example.org"; "zq-new-secret@example.org"; "ORDER-SECRET-77" ]

type ids = { name : int; known : int; zeb : int; alice : int; order : int; contact : int }

(* a person with an old and a new mail, an order of theirs (cascade), a contact a rule says they know; texts in a run
   and in the journal; then fillers over several segments, and the Erase *)
let populate dir =
  let db = ok "open" (Cepheus.open_ dir) in
  let ps =
    ok "declare"
      (declare db
         [ prop "person/name" Ttext; prop "person/mail" Ttext; prop ~many:true "person/friend" Tlink; prop "order/of" Tlink;
           prop "order/note" Ttext; prop ~many:true "contact/known" Tlink; prop "contact/label" Ttext ])
  in
  let[@warning "-8"] [ name; mail; friend; o_of; note; known; label ] = ps in
  ok "link" (link_to db [ (o_of, "person", Cascade) ]);
  ignore
    (ok "define"
       (define db
          [ { name = "knows"; vars = 2; where = [ { e = Var 0; p = friend; v = Var 1 } ]; ranges = [];
              head = Give { e = Var 1; p = known; v = Var 0 } } ]));
  let r =
    ok "people"
      (write db
         [ Add (-1, name, Text "Alice Keeper"); Add (-1, mail, Text "alice@keep.example");
           Add (-2, name, Text "Zebulon Quixotic"); Add (-2, mail, Text "zq-old-secret@example.org");
           Add (-3, label, Text "contact one") ])
  in
  let alice = thing r (-1) and zeb = thing r (-2) and contact = thing r (-3) in
  ok "snapshot" (snapshot db);
  ignore (ok "mail" (write db [ Add (zeb, mail, Text "zq-new-secret@example.org") ]));
  let r = ok "order" (write db [ Add (-1, o_of, Link zeb); Add (-1, note, Text "ORDER-SECRET-77"); Add (zeb, friend, Link contact) ]) in
  let order = thing r (-1) in
  for i = 1 to 120 do
    ignore (ok "filler" (write db [ Add (-1, name, Text (Printf.sprintf "filler person %d" i)) ]))
  done;
  C.check (values (view db) contact known = [ Link zeb ]) "the rule derives that the contact knows the person";
  let ids = { name; known; zeb; alice; order; contact } in
  db, ids

let erase_group db ids =
  let r = ok "erase" (write db ~why:"a request to be forgotten" [ Erase (ids.zeb, "person") ]) in
  r.group

(* the facts of the others: those not of the erased things, and not a link to them (a fact derived from them leaves) *)
let facts_but ids v =
  C.F.filter (fun (e, _, x) -> e <> ids.zeb && e <> ids.order && x <> Value.Link ids.zeb && x <> Value.Link ids.order) (C.facts_of_view v)

(* the state of groups 1..n of the journal, replayed (a view of the history) *)
let history dir n =
  let id = Engine.read_meta Disk.real dir in
  let v = ref (Store.empty ()) in
  Journal.read Disk.real (dir // "journal") id (fun g -> if g.Group.n <= n then v := Resolve.replay !v g);
  !v

let test_erase () =
  Journal.segment_limit := 4000;
  let dir = fresh "erase" in
  let db, ids = populate dir in
  let before = facts_but ids (view db) in
  let n = erase_group db ids in
  let v = view db in
  C.check (get v ids.zeb = [] && get v ids.order = []) "the person and their order have no fact after the erase";
  C.check (values v ids.contact ids.known = []) "the derived fact left with its source";
  C.check (get v ids.alice <> []) "the others stay";
  C.check (Cepheus.erasures db = 2) "two erasures recorded (the person, the order of the cascade): %d" (Cepheus.erasures db);
  C.check (Sys.file_exists (dir // "erasures")) "the file of erasures is written";
  C.check (holding dir "Zebulon Quixotic" <> []) "before the compaction, the files still hold the name";
  ok "compact" (Cepheus.compact db);
  C.check (Cepheus.erasures db = 0) "nothing left to compact";
  C.check (not (Sys.file_exists (dir // "erasures"))) "the file of erasures is removed";
  List.iter (fun s -> C.check (holding dir s = []) "no file holds %S: %s" s (String.concat ", " (holding dir s))) secrets;
  C.check (holding dir "Alice Keeper" <> []) "the others' texts stay";
  C.check (C.F.equal (facts_but ids (view db)) before) "the other facts are whole";
  ignore (ok "after" (write db [ Add (-1, ids.name, Text "written after") ]));
  Cepheus.close db;
  let db = ok "reopen" (Cepheus.open_ dir) in
  let v = view db in
  C.check (get v ids.zeb = [] && get v ids.alice <> []) "reopened: the erased stays erased, the others stay";
  C.check (C.F.equal (C.F.filter (fun (e, _, _) -> e <> ids.zeb && e <> ids.order) (C.facts_of_view v)) (C.facts_of_view v))
    "reopened: no fact of the erased things";
  Cepheus.close db;
  (match Cepheus.verify dir with Ok g -> C.check (g = n + 1) "verify: every group kept (%d)" g | Error e -> C.fail "verify: %s" (Cepheus.message e));
  (* the history: the person was never there, a fact derived from them says so *)
  let h = history dir (n - 1) in
  C.check (Store.max_thing h >= ids.zeb) "the history still numbers the things";
  C.check (C.F.for_all (fun (e, _, _) -> e <> ids.zeb && e <> ids.order) (C.facts_of_view h)) "the history shows no fact of the erased";
  C.check h.erased "a replay of the rewritten history knows it lost facts";
  (match Store.word h (Link ids.zeb) with
   | Some w -> (
     match Reason.why h ids.contact ids.known w with
     | Some (By { rule = "cepheus/erased"; from = []; _ }) -> ()
     | Some _ -> C.fail "the derived fact of the history has a proof that is not cepheus/erased"
     | None -> C.fail "the derived fact is not in the history"
     | exception Failure m -> C.fail "why failed: %s" m)
   | None -> C.fail "no word for a link")

let test_refuse () =
  let dir = fresh "refuse" in
  let db = ok "open" (Cepheus.open_ dir) in
  let[@warning "-8"] [ name; of_ ] = ok "declare" (declare db [ prop "client/name" Ttext; prop "invoice/of" Tlink ]) in
  ok "link" (link_to db [ (of_, "client", Refuse) ]);
  let r = ok "write" (write db [ Add (-1, name, Text "kept client"); Add (-2, of_, Link (-1)) ]) in
  let c = thing r (-1) in
  (match write db [ Erase (c, "client") ] with
   | Error (Invalid _) -> ()
   | Ok _ -> C.fail "an Erase a link refuses was written"
   | Error e -> C.fail "refused with %s" (Cepheus.message e));
  (match write db [ Erase (c, "nokind") ] with Error (Invalid _) -> () | _ -> C.fail "an Erase of a kind with no property was not Invalid");
  (match write db [ Erase (-1, "client") ] with Error (Invalid _) -> () | _ -> C.fail "an Erase of a new thing was not Invalid");
  let r = ok "plain" (write db [ Add (-1, name, Text "deleted client") ]) in
  ignore (ok "delete" (write db [ Delete (thing r (-1), "client") ]));
  C.check (Cepheus.erasures db = 0) "a Delete records no erasure";
  Cepheus.close db

(* ---- kill -9 during the compaction ---- *)

let killing_disk at =
  let k = ref 0 in
  let step what () =
    incr k;
    if !k = at then (Printf.printf "killed before %s\n%!" what; Unix.kill (Unix.getpid ()) Sys.sigkill)
  in
  { Disk.real with
    rename = (fun a b -> if Filename.check_suffix a ".tmp" then step ("the rename of " ^ Filename.basename a) (); Disk.real.rename a b);
    remove = (fun a -> if Filename.basename a = "erasures" then step "the removal of the file of erasures" (); Disk.real.remove a) }

let child at dir =
  Journal.segment_limit := 4000;
  (* the open finds the erasures recorded and compacts them: killed in the middle *)
  match Cepheus.open_on (killing_disk at) dir with
  | Ok db -> Cepheus.close db; exit 3
  | Error e -> prerr_endline (Cepheus.message e); exit 2

let test_kill () =
  List.iter
    (fun at ->
      Journal.segment_limit := 4000;
      let dir = fresh (Printf.sprintf "kill%d" at) in
      let db, ids = populate dir in
      let before = facts_but ids (view db) in
      ignore (erase_group db ids);
      Cepheus.close db;
      let pid = Unix.create_process Sys.executable_name [| Sys.executable_name; "--kill-at"; string_of_int at; dir |] Unix.stdin Unix.stdout Unix.stderr in
      (match Unix.waitpid [] pid with
       | _, Unix.WSIGNALED s when s = Sys.sigkill -> ()
       | _, Unix.WEXITED 3 -> C.fail "kill at rename %d: the compaction ended before it" at
       | _ -> C.fail "kill at rename %d: the child ended otherwise" at);
      let db = ok "reopen after the kill" (Cepheus.open_ dir) in
      C.check (Cepheus.erasures db = 0) "kill at rename %d: the open finished the compaction" at;
      C.check (C.F.equal (facts_but ids (view db)) before) "kill at rename %d: nothing else lost" at;
      C.check (get (view db) ids.zeb = []) "kill at rename %d: the person stays erased" at;
      Cepheus.close db;
      List.iter (fun s -> C.check (holding dir s = []) "kill at rename %d: no file holds %S" at s) secrets;
      match Cepheus.verify dir with Ok _ -> () | Error e -> C.fail "kill at rename %d: verify: %s" at (Cepheus.message e))
    [ 1; 2; 3; 4 ]

(* ---- retention ---- *)

let test_keep () =
  Journal.segment_limit := 4000;
  let dir = fresh "keep" in
  let shift = ref 0 in
  let disk = { Disk.real with now = (fun () -> Disk.real.now () + !shift) } in
  let db = ok "open" (Cepheus.open_on disk dir) in
  let[@warning "-8"] [ page; at; cname ] = ok "declare" (declare db [ prop "visit/page" Ttext; prop "visit/at" Tint; prop "client/name" Ttext ]) in
  ok "keep" (keep db [ ("visit", 1) ]);
  C.check (retention (view db) = [ ("visit", 1) ]) "the retention is read back";
  (match keep db [ ("visit", -1) ] with Error (Invalid _) -> () | _ -> C.fail "a retention below 0 was taken");
  (match keep db [ ("nokind", 3) ] with Error (Invalid _) -> () | _ -> C.fail "the retention of no kind was taken");
  let olds = List.init 5 (fun i -> thing (ok "visit" (write db [ Add (-1, page, Text (Printf.sprintf "page-old-%d" i)); Add (-1, at, Int i) ])) (-1)) in
  let client = thing (ok "client" (write db [ Add (-1, cname, Text "a client kept") ])) (-1) in
  shift := 2 * 86_400_000;
  let fresh_visit = thing (ok "visit" (write db [ Add (-1, page, Text "page-new"); Add (-1, at, Int 9) ])) (-1) in
  C.check (ok "expire" (expire db) = 5) "expire erases the 5 visits made more than a day ago";
  let v = view db in
  C.check (List.for_all (fun x -> get v x = []) olds) "the old visits have no fact";
  C.check (get v fresh_visit <> [] && get v client <> []) "the new visit and the client (no retention) stay";
  ok "compact" (Cepheus.compact db);
  C.check (holding dir "page-old-" = []) "no file holds an old visit's page";
  C.check (holding dir "page-new" <> []) "the new visit's page stays";
  ok "keep none" (keep db [ ("visit", 0) ]);
  C.check (retention (view db) = []) "a retention of 0 takes it away";
  Cepheus.close db

(* ---- the disk given back ----
   1,000 things of 2,000 bytes that no coding shortens, 900 of them erased, one by one: after the compaction the files
   take the room of the 100 left, and of what is kept of each group written (its number, its time, who and why, and the
   mark that it lost changes: some 150 bytes a group with its frame), and an open changes nothing of it. *)
let test_space () =
  Journal.segment_limit := 200_000;
  let dir = fresh "space" in
  let db = ok "open" (Cepheus.open_ dir) in
  let[@warning "-8"] [ body ] = ok "declare" (declare db [ prop "note/body" Ttext ]) in
  let r = Rng.make 9 in
  let size () = List.fold_left (fun n f -> n + (Unix.stat f).st_size) 0 (files dir) in
  let things =
    List.init 1000 (fun _ -> thing (ok "note" (write db [ Add (-1, body, Text (String.init 2000 (fun _ -> Char.chr (32 + Rng.int r 95)))) ])) (-1))
  in
  ok "snapshot" (snapshot db);
  let full = size () in
  List.iteri (fun i x -> if i mod 10 <> 0 then ignore (ok "erase" (write db [ Erase (x, "note") ]))) things;
  let erased = size () in
  ok "compact" (Cepheus.compact db);
  let compacted = size () in
  Cepheus.close db;
  let db = ok "reopen" (Cepheus.open_ dir) in
  let reopened = size () in
  Cepheus.close db;
  Printf.printf "space: %d bytes of 1,000 notes, %d once 900 are erased, %d compacted, %d opened again\n%!" full erased compacted reopened;
  (* the 100 left are in the journal and in the run *)
  let left = 2 * 100 * 2000 and groups = 1902 * 150 in
  C.check (compacted < left + groups + 100_000) "the disk is given back: %d bytes for %d of notes left and 1,902 groups" compacted left;
  C.check (reopened <= compacted + 1000) "an open gives the same: %d then %d" compacted reopened;
  C.check (List.for_all (fun f -> not (Filename.check_suffix f ".tmp")) (files dir)) "no file is left half made"

(* ---- the file of erasures damaged: the journal holds every erasure, the database opens ---- *)
let test_file () =
  Journal.segment_limit := 4000;
  let dir = fresh "file" in
  let db, ids = populate dir in
  let before = facts_but ids (view db) in
  ignore (erase_group db ids);
  Cepheus.close db;
  let f = dir // "erasures" in
  let b = Bytes.of_string (read f) in
  Bytes.set b 20 (Char.chr (Char.code (Bytes.get b 20) lxor 1));
  Out_channel.with_open_bin f (fun o -> Out_channel.output_bytes o b);
  match Cepheus.open_ dir with
  | Error e -> C.fail "a damaged file of erasures keeps the database closed: %s" (Cepheus.message e)
  | Ok db ->
    C.check (Cepheus.erasures db = 0) "a damaged file of erasures: every erasure compacted at the open";
    C.check (C.F.equal (facts_but ids (view db)) before) "a damaged file of erasures: nothing else lost";
    Cepheus.close db;
    List.iter (fun s -> C.check (holding dir s = []) "a damaged file of erasures: no file holds %S" s) secrets

(* ---- a database written before: a copy made by the command of an older build, when given ---- *)

let test_old () =
  match Sys.getenv_opt "CEPHEUS_OLD_DB" with
  | None -> ()
  | Some src ->
    let dir = fresh "old" in
    ignore (Sys.command (Printf.sprintf "cp -r %s %s" (Filename.quote src) (Filename.quote dir)));
    let db = ok "open an older database" (Cepheus.open_ dir) in
    let v = view db in
    C.check (Cepheus.group v > 1) "the older database holds its groups";
    let[@warning "-8"] [ n ] = ok "declare" (declare db [ prop "person/name" Ttext ]) in
    let r = ok "write" (write db [ Add (-1, n, Text "erase me in an old database") ]) in
    ignore (ok "erase" (write db [ Erase (thing r (-1), "person") ]));
    ok "compact" (Cepheus.compact db);
    Cepheus.close db;
    C.check (holding dir "erase me in an old database" = []) "an older database erases too"

let () =
  match Array.to_list Sys.argv with
  | [ _; "--kill-at"; n; dir ] -> child (int_of_string n) dir
  | _ ->
    test_kill ();
    test_erase ();
    test_refuse ();
    test_keep ();
    test_space ();
    test_file ();
    test_old ();
    C.finish "erase"
