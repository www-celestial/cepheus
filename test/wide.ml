(* Thing numbers past 2^31 - 1 (a wide database), on real files:

   - a database pushed near 2^31 (Cepheus.jump_next, as if two billion things had been made): a group that makes
     things up to 2^31 - 1 leaves it narrow (its meta file of format 1, its runs of format 11); the next one, past
     2^31 - 1, makes it wide: the meta file of format 2 forced before the group's frame, the runs written after of
     format 12;
   - every read finds the facts of the new things and the old ones: their facts, a value's things, a link to a new
     thing (from an old one and back), a question, a rule's derived facts; before and after the runs are written, with
     runs of both formats, then all of format 12 after a full merge;
   - a jump to 2^40 (far apart, nothing between): its runs stay small (their rank tables keep the chunks that hold a
     thing), its facts read;
   - reopened: no run set aside, the same facts, still wide; its journal verified;
   - the last number (Schema.last_wide), and a group past it refused;
   - cepheus widen (Engine.widen_dir): a narrow database switched by command, then its runs of format 12;
   - a meta file of a newer format, and a run of a newer format: the open refused, saying so, nothing changed.

   [--push DIR]: opens DIR (a database another binary made), pushes it past 2^31 - 1 with facts and a full merge,
   and closes it (test/wide.sh: the binary of main refuses it after). *)

open Cepheus
module C = Check

let ( // ) = Filename.concat
let root = (try Sys.getenv "CEPHEUS_TMP" with Not_found -> Filename.get_temp_dir_name ()) // "cepheus-wide"

let rec rm_rf p =
  if Sys.file_exists p then
    if Sys.is_directory p then (Array.iter (fun n -> rm_rf (p // n)) (Sys.readdir p); Unix.rmdir p) else Sys.remove p

let fresh name =
  if not (Sys.file_exists root) then Unix.mkdir root 0o755;
  let d = root // name in
  rm_rf d;
  d

let ok what = function Ok x -> x | Error e -> failwith (Printf.sprintf "%s: %s" what (Cepheus.message e))
let read f = In_channel.with_open_bin f In_channel.input_all

let contains hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  n = 0 || go 0

let narrow = Schema.last_thing
let section name = Printf.printf "- %s\n%!" name

(* the meta file's format: 1 or 2 *)
let meta_format dir = if String.starts_with ~prefix:"cepheus database 2\n" (read (dir // "cepheus")) then 2 else 1

(* the formats of the database's runs *)
let runs dir =
  let s = dir // "snapshots" in
  List.filter (fun n -> Filename.check_suffix n ".run") (List.sort compare (Array.to_list (Sys.readdir s)))
  |> List.map (fun n -> s // n)

let run_format f = let h = read f in Int32.to_int (String.get_int32_le h 4)
let formats dir = List.sort_uniq compare (List.map run_format (runs dir))
let bytes_of dir = List.fold_left (fun n f -> n + (Unix.stat f).Unix.st_size) 0 (runs dir)

(* every file of a directory and its bytes *)
let rec files d = if Sys.is_directory d then List.concat_map (fun n -> files (d // n)) (List.sort compare (Array.to_list (Sys.readdir d))) else [ d ]
let image d = List.map (fun f -> f, read f) (files d)

(* the files changed between two images *)
let changed a b =
  let names = List.sort_uniq compare (List.map fst a @ List.map fst b) in
  String.concat ", " (List.filter (fun f -> List.assoc_opt f a <> List.assoc_opt f b) names)

let sorted l = List.sort compare l
let facts db es = List.map (fun e -> e, sorted (get (view db) e)) es

let props db =
  let v = view db in
  let p n = Option.get (property v n) in
  p "name", p "n", p "friend", p "known_by"

let setup db =
  ignore (ok "declare" (declare db [ prop "name" Ttext; prop "n" Tint; prop ~many:true "friend" Tlink; prop ~many:true "known_by" Tlink ]));
  let _, _, friend, known_by = props db in
  (* a rule: who names x a friend is known by x *)
  ignore
    (ok "define"
       (define db
          [ { name = "known"; vars = 2; where = [ { e = Var 0; p = friend; v = Var 1 } ]; ranges = [];
              head = Give { e = Var 1; p = known_by; v = Var 0 } } ]))

(* things made by a group: their ids, in order *)
let make db ops k = let r = ok "write" (write db ops) in List.init k (fun i -> thing r (-(i + 1)))

let check_reads what db ~old ~news =
  let name, n, friend, known_by = props db in
  let v = view db in
  (* each new thing: its name and number; the old thing's link to it; its link to the old thing; the rule's facts *)
  List.iteri
    (fun i e ->
      C.check (values v e name = [ Text (Printf.sprintf "w%d" i) ]) "%s: the name of %d" what e;
      C.check (values v e n = [ Int (e - narrow) ]) "%s: the number of %d" what e;
      C.check (List.mem (Link old) (values v e friend)) "%s: %d names the old thing a friend" what e;
      C.check (List.mem (Link e) (values v old friend)) "%s: the old thing names %d a friend" what e;
      C.check (List.mem (Link old) (values v e known_by)) "%s: %d is known by the old thing (derived)" what e;
      C.check (List.mem (Link e) (values v old known_by)) "%s: the old thing is known by %d (derived)" what e;
      C.check (things v n (Int (e - narrow)) = [ e ]) "%s: the thing of number %d" what (e - narrow))
    news;
  (* a question: the things that name the old thing a friend *)
  let rows = ok "find" (find v { vars = 1; where = [ { e = Var 0; p = friend; v = Thing old } ]; ranges = [] }) in
  let got = sorted (List.map (fun r -> match r.(0) with Link e -> e | _ -> -1) rows) in
  C.check (List.for_all (fun e -> List.mem e got) news) "%s: the question finds the new things" what;
  (* the same by the value's things *)
  C.check (sorted (things v friend (Link old)) = got) "%s: the things that link to the old thing" what

(* the group of k new things numbered from [first]: their names w<i>, their numbers (e - 2^31 + 1) *)
let group db ~old ~first k ~base =
  let name, n, friend, _ = props db in
  let ops =
    List.concat
      (List.init k (fun i ->
           let t = -(i + 1) and e = first + i in
           [ Add (t, name, Text (Printf.sprintf "w%d" (base + i))); Add (t, n, Int (e - narrow)); Add (t, friend, Link old); Add (old, friend, Link t) ]))
  in
  let es = make db ops k in
  C.check (es = List.init k (fun i -> first + i)) "the new things are numbered from %d" first;
  es

let main () =
  section "a database pushed past 2^31 - 1";
  let dir = fresh "cross" in
  let db = ok "open" (open_ dir) in
  setup db;
  let name, n, friend, known_by = props db in
  let old = List.hd (make db [ Add (-1, name, Text "old"); Add (-1, n, Int (-100)) ] 1) in
  ok "snapshot" (snapshot db);
  C.check (meta_format dir = 1 && formats dir = [ 11 ]) "a new database: its meta file of format 1, its runs of format 11";
  (* up to 2^31 - 1: still narrow *)
  jump_next db (narrow - 1);
  let a = group db ~old ~first:(narrow - 1) 2 ~base:0 in
  C.check ((view db).next_e = narrow + 1 && not (view db).wide) "up to 2^31 - 1: the view is narrow";
  C.check (meta_format dir = 1) "up to 2^31 - 1: the meta file is still of format 1";
  check_reads "narrow, near the limit" db ~old ~news:a;
  (* past it: wide, the meta file switched before the frame *)
  let b = group db ~old ~first:(narrow + 1) 3 ~base:2 in
  C.check ((view db).wide && (view db).next_e = narrow + 4) "past 2^31 - 1: the view is wide";
  C.check (meta_format dir = 2) "past 2^31 - 1: the meta file is of format 2";
  let all = a @ b in
  check_reads "wide, in the journal and the delta" db ~old ~news:all;
  ok "snapshot" (snapshot db);
  C.check (List.mem 12 (formats dir)) "the run written after is of format 12 (formats %s)" (String.concat "," (List.map string_of_int (formats dir)));
  check_reads "wide, its runs of formats 11 and 12" db ~old ~news:all;
  ok "compact" (compact db);
  C.check (formats dir = [ 12 ]) "after compact, every run is of format 12";
  check_reads "wide, after compact" db ~old ~news:all;
  (* a fork: its own changes to a wide thing *)
  let f = fork (view db) in
  ignore (ok "fork write" (write f [ Add (List.nth b 1, n, Int 7) ]));
  C.check (values (view f) (List.nth b 1) n = [ Int 7 ] && values (view db) (List.nth b 1) n = [ Int (List.nth b 1 - narrow) ])
    "a fork's change to a wide thing is its own";
  (* far apart: 2^40, nothing between *)
  let far = 1 lsl 40 in
  jump_next db far;
  let c = group db ~old ~first:far 3 ~base:5 in
  ok "snapshot" (snapshot db);
  ok "compact" (compact db);
  let all = all @ c in
  check_reads "things at 2^40" db ~old ~news:all;
  C.check (bytes_of dir < 4 lsl 20) "things at 2^40: the runs take %d bytes (their rank tables in chunks)" (bytes_of dir);
  (* a retraction, and every fact of a wide thing retracted *)
  ignore (ok "retract" (write db [ Retract (List.nth c 0, n, Int (List.nth c 0 - narrow)) ]));
  let c1 = List.nth c 1 in
  ignore (ok "retract all" (write db [ Retract (c1, name, Text "w6"); Retract (c1, n, Int (c1 - narrow)); Retract (c1, friend, Link old); Retract (old, friend, Link c1) ]));
  ok "compact" (compact db);
  C.check (values (view db) (List.nth c 0) n = [] && things (view db) n (Int (List.nth c 0 - narrow)) = []) "a retracted fact of a wide thing is gone";
  C.check (get (view db) c1 = [] && not (List.mem (Link c1) (values (view db) old known_by))) "a wide thing whose facts are all retracted has none, nor the facts derived from them";
  C.check (values (view db) (List.nth c 2) name = [ Text "w7" ]) "the other wide things keep theirs";
  let before = facts db (old :: all) in
  close db;
  (* reopened *)
  let db = ok "reopen" (open_ dir) in
  C.check (notes db = []) "reopened: no run set aside (%s)" (String.concat "; " (notes db));
  C.check ((view db).wide && (view db).next_e = far + 3) "reopened: wide, its next number kept";
  C.check (facts db (old :: all) = before) "reopened: the same facts";
  (* the last number *)
  let last = Schema.last_wide in
  jump_next db (last - 1);
  let d = group db ~old ~first:(last - 1) 2 ~base:8 in
  C.check (d = [ last - 1; last ]) "the last number, %d, is made" last;
  (match write db [ Add (-1, name, Text "too far") ] with
   | Error (Invalid m) -> C.check (contains m "thing numbers end at") "past the last number: refused (%s)" m
   | Error e -> C.fail "past the last number: %s" (Cepheus.message e)
   | Ok _ -> C.fail "past the last number: a thing was made");
  ok "compact" (compact db);
  C.check (values (view db) last name = [ Text "w9" ]) "the last thing's facts after a full merge";
  close db;
  (match verify dir with Ok g -> C.check (g > 0) "its journal verified: %d groups" g | Error e -> C.fail "verify: %s" (Cepheus.message e));
  let db = ok "reopen" (open_ dir) in
  C.check (notes db = [] && values (view db) last name = [ Text "w9" ]) "reopened again: the last thing";
  (* an export of a kind, its things far apart (from one held to the next, not over every number) *)
  let px = List.hd (ok "declare" (declare db [ prop "p/x" Tint ])) in
  ignore (ok "write" (write db [ Add (old, px, Int 1); Add (far + 2, px, Int 2); Add (last, px, Int 3) ]));
  let b = Buffer.create 256 in
  let e = Cepheus_server.Transfer.export (view db) { ekind = "p"; eformat = Cepheus_server.Tabular.Jsonl; elinks = [] } (Buffer.add_string b) in
  C.check (e.things = 3 && e.efacts = 3) "an export of a wide database: 3 things, 3 facts (%d, %d)" e.things e.efacts;
  C.check (Buffer.contents b = "{\"x\":1}\n{\"x\":2}\n{\"x\":3}\n") "an export of a wide database: its rows in the order of their things (%s)" (Buffer.contents b);
  close db;

  section "cepheus widen: a narrow database switched by command";
  let dir = fresh "widen" in
  let db = ok "open" (open_ dir) in
  setup db;
  let name, n, _, _ = props db in
  let es = make db [ Add (-1, name, Text "a"); Add (-2, name, Text "b"); Add (-2, n, Int 2) ] 2 in
  ok "snapshot" (snapshot db);
  close db;
  C.check (meta_format dir = 1 && formats dir = [ 11 ]) "before: format 1, runs of format 11";
  C.check (Engine.widen_dir Disk.real dir = Ok true) "widened";
  C.check (meta_format dir = 2) "its meta file of format 2";
  C.check (Engine.widen_dir Disk.real dir = Ok false) "widened again: nothing to do";
  let db = ok "open" (open_ dir) in
  C.check ((view db).wide && (view db).next_e < 1 lsl 20) "opened: wide, its numbers small";
  C.check (Engine.widen_dir Disk.real dir |> Result.is_error) "open in another process: refused";
  let e3 = List.hd (make db [ Add (-1, name, Text "c") ] 1) in
  ok "compact" (compact db);
  C.check (formats dir = [ 12 ]) "its runs now of format 12";
  C.check (values (view db) (List.nth es 0) name = [ Text "a" ] && values (view db) (List.nth es 1) n = [ Int 2 ] && values (view db) e3 name = [ Text "c" ])
    "its facts";
  close db;
  let db = ok "reopen" (open_ dir) in
  C.check (notes db = [] && (view db).wide && values (view db) e3 name = [ Text "c" ]) "reopened: wide, its facts";
  close db;

  section "a newer format: refused, nothing changed";
  let dir = fresh "newer" in
  let db = ok "open" (open_ dir) in
  let x = List.hd (ok "declare" (declare db [ prop "x" Ttext ])) in
  ignore (ok "write" (write db [ Add (-1, x, Text "x") ]));
  ok "snapshot" (snapshot db);
  close db;
  let meta = read (dir // "cepheus") in
  let id = String.sub meta (String.length "cepheus database\n") 16 in
  Out_channel.with_open_bin (dir // "cepheus") (fun o -> output_string o ("cepheus database 3\n" ^ id ^ String.make 12 '\000'));
  let img = image dir in
  (match open_ dir with
   | Error (Invalid m) -> C.check (contains m "newer than this binary") "a meta file of format 3: refused (%s)" m
   | Error e -> C.fail "a meta file of format 3: %s" (Cepheus.message e)
   | Ok db -> close db; C.fail "a meta file of format 3: opened");
  C.check (image dir = img) "a meta file of format 3: no file changed (%s)" (changed img (image dir));
  C.check (Result.is_error (Engine.widen_dir Disk.real dir)) "a meta file of format 3: not widened";
  Out_channel.with_open_bin (dir // "cepheus") (fun o -> output_string o meta);
  let r = List.hd (runs dir) in
  let run = read r in
  let b = Bytes.of_string run in
  Bytes.set_int32_le b 4 13l;
  Out_channel.with_open_bin r (fun o -> output_bytes o b);
  let img = image dir in
  (match open_ dir with
   | Error (Invalid m) -> C.check (contains m "newer than this binary") "a run of format 13: refused (%s)" m
   | Error e -> C.fail "a run of format 13: %s" (Cepheus.message e)
   | Ok db -> close db; C.fail "a run of format 13: opened");
  C.check (image dir = img) "a run of format 13: no file changed (%s)" (changed img (image dir));
  Out_channel.with_open_bin r (fun o -> output_string o run);
  let db = ok "open" (open_ dir) in
  C.check (notes db = []) "the run back: opens";
  close db;
  rm_rf root;
  C.finish "wide"

(* a database another binary made: pushed past 2^31 - 1 *)
let push dir =
  let db = ok "open" (open_ dir) in
  let v = view db in
  C.check (not v.wide) "%s: narrow when opened" dir;
  let n = match property v "wide_n" with Some p -> p | None -> List.hd (ok "declare" (declare db [ prop "wide_n" Tint ])) in
  jump_next db (narrow - 1);
  let es = make db (List.concat (List.init 4 (fun i -> [ Add (-(i + 1), n, Int i) ]))) 4 in
  C.check (es = List.init 4 (fun i -> narrow - 1 + i)) "%s: things made from 2^31 - 2" dir;
  ok "compact" (compact db);
  C.check ((view db).wide && formats dir = [ 12 ] && meta_format dir = 2) "%s: wide, its runs of format 12" dir;
  close db;
  let db = ok "reopen" (open_ dir) in
  C.check (notes db = [] && List.for_all (fun (i, e) -> values (view db) e n = [ Int i ]) (List.mapi (fun i e -> i, e) es)) "%s: reopened, its facts" dir;
  close db;
  C.finish "wide --push"

let () =
  match Array.to_list Sys.argv with
  | [ _; "--push"; dir ] -> push dir
  | _ -> main ()
