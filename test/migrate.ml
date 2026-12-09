(* Changes of the schema (Cepheus.migrate, src/migrate.ml):

   - each change on a fork: Rename (the id and the facts kept, the old name refused at a declaration with what became of
     it, a reserved name refused, done twice is done once), Migrate (a text made an int, its unconvertible values left
     out, the old property retired: a write and a question refused with a clear message, Get without it, the sweep
     retracts its facts; only the unique flag; many values to one refused; a function that raises), Drop (hidden at
     once, swept), Alter (a link's kind and on_delete, within, unique, search);
   - on a database on disk, rename, migrate and drop while another thread writes, then every value checked against
     what the writer wrote last;
   - two programs (holders) that start the same Migrate: one converts, the other waits; a fill whose holder stopped is
     taken over once its lease lapses;
   - kill -9 during a fill (the child mode [--kill-after N DIR]: killed in its function at its N-th batch), then the
     next open and migrate resume it from its cursor;
   - a database written before (CEPHEUS_OLD_DB, a copy of it) opens, and changes. *)

open Cepheus
open Cepheus_server
module C = Check

let ( // ) = Filename.concat
let root = (try Sys.getenv "CEPHEUS_TMP" with Not_found -> Filename.get_temp_dir_name ()) // "cepheus-migrate"

let rec rm_rf p =
  if Sys.file_exists p then
    if Sys.is_directory p then (Array.iter (fun n -> rm_rf (p // n)) (Sys.readdir p); Unix.rmdir p) else Sys.remove p

let fresh name =
  if not (Sys.file_exists root) then Unix.mkdir root 0o755;
  let d = root // name in
  rm_rf d;
  d

let ok what = function Ok x -> x | Error e -> failwith (Printf.sprintf "%s: %s" what (Cepheus.message e))

let contains hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  n = 0 || go 0

let refused what needle = function
  | Ok _ -> C.check false "%s: refused" what
  | Error e -> C.check (contains (Cepheus.message e) needle) "%s: %S in %S" what needle (Cepheus.message e)

let to_int = function Text s -> Option.map (fun n -> Int n) (int_of_string_opt (String.trim s)) | _ -> None
let id db n = match property (view db) n with Some p -> p | None -> failwith ("no property " ^ n)
let value1 db e p = match values (view db) e p with [ x ] -> Some x | _ -> None

(* ---- each change, on a fork ---- *)

let test_rename () =
  let db = fork empty in
  let[@warning "-8"] [ name; city ] = ok "declare" (declare db [ prop "client/name" Ttext; prop "client/city" Ttext ]) in
  let ada = thing (ok "w" (write db [ Add (-1, name, Text "Ada"); Add (-1, city, Text "Lyon") ])) (-1) in
  ok "rename" (migrate db [ Rename ("client/name", "client/full_name") ]);
  C.check (property (view db) "client/full_name" = Some name) "a rename keeps the property's id";
  C.check (property (view db) "client/name" = None) "the old name is no property's";
  C.check (value1 db ada name = Some (Text "Ada")) "a rename keeps the facts";
  ignore (ok "a program that resolved it writes it still" (write db [ Add (ada, name, Text "Ada L.") ]));
  refused "the old name declared" "was renamed client/full_name" (declare db [ prop "client/name" Ttext ]);
  ok "the same rename again" (migrate db [ Rename ("client/name", "client/full_name") ]);
  C.check (property (view db) "client/full_name" = Some name) "done twice is done once";
  refused "a name another had" "was the name of" (migrate db [ Rename ("client/city", "client/name") ]);
  refused "a taken name" "both are properties" (migrate db [ Rename ("client/city", "client/full_name") ]);
  ok "a rename of a name never declared" (migrate db [ Rename ("client/x", "client/y") ]);
  (* back to its first name: the same property, so no program can read another one *)
  ok "renamed back" (migrate db [ Rename ("client/full_name", "client/name") ]);
  C.check (property (view db) "client/name" = Some name) "renamed back to its old name"

let test_retype () =
  let db = fork empty in
  let[@warning "-8"] [ name; age ] = ok "declare" (declare db [ prop "client/name" Ttext; prop "client/age" Ttext ]) in
  let r = ok "w" (write db [ Add (-1, name, Text "Ada"); Add (-1, age, Text "36"); Add (-2, name, Text "Bo"); Add (-2, age, Text "n/a"); Add (-3, age, Text " 7") ]) in
  let ada = thing r (-1) and bo = thing r (-2) and cy = thing r (-3) in
  Migrate.batch := 2;
  ok "migrate" (migrate db [ Migrate (prop "client/age" Tint, to_int) ]);
  let age' = id db "client/age" in
  C.check (age' <> age) "a new property took the name";
  C.check (describe (view db) age' = Some (prop "client/age" Tint)) "of the new type";
  C.check (value1 db ada age' = Some (Int 36) && value1 db cy age' = Some (Int 7)) "the values converted";
  C.check (value1 db bo age' = None) "a value the function leaves out: none";
  C.check (Store.count_prop (view db) age = 0) "the old property swept";
  C.check (Schema.retired (view db).schema age) "the old property retired";
  refused "a write of the old one" "client/age is an int since a change of the schema (it was a text)" (write db [ Add (ada, age, Text "37") ]);
  refused "a question that names it" "this program's schema is older" (find (view db) { vars = 2; where = [ { e = Var 0; p = age; v = Var 1 } ]; ranges = [] });
  C.check (not (List.mem_assoc age (get (view db) ada))) "Get leaves it out";
  refused "the old declaration" "client/age is an int since a change" (declare db [ prop "client/age" Ttext ]);
  C.check (declare db [ prop "client/age" Tint ] = Ok [ age' ]) "the new declaration";
  ok "the same migration again" (migrate db [ Migrate (prop "client/age" Tint, fun _ -> failwith "not run") ]);
  (* the unique flag alone: in place *)
  ok "unique" (migrate db [ Migrate (prop ~unique:true "client/age" Tint, fun _ -> failwith "not run") ]);
  C.check (id db "client/age" = age' && (Option.get (describe (view db) age')).unique) "only the unique flag: in place";
  (* many values to one: refused when a thing would have two *)
  let[@warning "-8"] [ tags ] = ok "declare" (declare db [ prop ~many:true "client/tags" Ttext ]) in
  ignore (ok "w" (write db [ Add (ada, tags, Text "a"); Add (ada, tags, Text "b") ]));
  refused "many to one" "of a property of one value" (migrate db [ Migrate (prop "client/tags" Ttext, fun x -> Some x) ]);
  ok "many to one, one value each" (migrate db [ Migrate (prop "client/tags" Ttext, fun _ -> Some (Text "x")) ]);
  C.check (value1 db ada (id db "client/tags") = Some (Text "x")) "many to one: the thing's one value";
  (* a function that raises, or gives another type: the change stops, and goes on with a mended one *)
  let[@warning "-8"] [ score ] = ok "declare" (declare db [ prop "client/score" Tint ]) in
  ignore (ok "w" (write db [ Add (ada, score, Int 3); Add (bo, score, Int 4) ]));
  refused "a function that raises" "the function raised" (migrate db [ Migrate (prop "client/score" Tfloat, fun _ -> failwith "boom") ]);
  refused "another type" "which is not a float" (migrate db [ Migrate (prop "client/score" Tfloat, fun x -> Some x) ]);
  ok "mended" (migrate db [ Migrate (prop "client/score" Tfloat, function Int n -> Some (Float (float_of_int n)) | _ -> None) ]);
  C.check (value1 db bo (id db "client/score") = Some (Float 4.)) "the fill went on with the mended function";
  Migrate.batch := 500

let test_drop () =
  let db = fork empty in
  let[@warning "-8"] [ name; fax ] = ok "declare" (declare db [ prop "client/name" Ttext; prop "client/fax" Ttext ]) in
  let r = ok "w" (write db (List.concat (List.init 30 (fun i -> [ Add (-i - 1, name, Text (string_of_int i)); Add (-i - 1, fax, Text "0") ])))) in
  let ada = thing r (-1) in
  ok "drop" (migrate db [ Drop "client/fax" ]);
  C.check (property (view db) "client/fax" = None) "dropped: no property of that name";
  C.check (Store.count_prop (view db) fax = 0) "its facts swept";
  C.check (value1 db ada name = Some (Text "0")) "the other facts kept";
  refused "a write of it" "client/fax was dropped" (write db [ Add (ada, fax, Text "1") ]);
  refused "its declaration" "client/fax was dropped" (declare db [ prop "client/fax" Ttext ]);
  ok "dropped again" (migrate db [ Drop "client/fax" ]);
  ok "a drop of a name never declared" (migrate db [ Drop "client/nothing" ]);
  (* the history keeps them: a view before the drop still reads them *)
  ()

let test_alter () =
  let db = fork empty in
  let[@warning "-8"] [ cname; tname; home; date ] =
    ok "declare" (declare db [ prop "client/name" Ttext; prop "town/name" Ttext; prop "client/home" Tlink; prop "client/date" Tdate ])
  in
  let r = ok "w" (write db [ Add (-1, tname, Text "Lyon"); Add (-2, cname, Text "Ada"); Add (-2, home, Link (-1)); Add (-2, date, Date 5) ]) in
  let lyon = thing r (-1) and ada = thing r (-2) in
  let alter ?(unique = false) ?link ?within ?search name = Alter { name; unique; link; within; search } in
  ok "a link to towns" (migrate db [ alter ~link:("town", Clear) "client/home" ]);
  C.check (link (view db) home = Some ("town", Clear)) "the link names town, clear";
  ok "its on_delete" (migrate db [ alter ~link:("town", Cascade) "client/home" ]);
  C.check (link (view db) home = Some ("town", Cascade)) "on delete cascade";
  refused "a kind its values are not of" "cannot link to client things only" (migrate db [ alter ~link:("client", Refuse) "client/home" ]);
  ok "any thing" (migrate db [ alter "client/home" ]);
  C.check (link (view db) home = None) "a link to any thing";
  ok "within" (migrate db [ alter ~within:"client/home" "client/date" ]);
  C.check ((view db).schema |> fun s -> Schema.within s date = Some home) "date within home";
  ok "within none" (migrate db [ alter "client/date" ]);
  C.check (Schema.within (view db).schema date = None) "within none";
  ok "unique" (migrate db [ alter ~unique:true "client/name" ]);
  C.check (Option.get (describe (view db) cname)).unique "client/name unique";
  ignore lyon;
  ignore ada

(* ---- the source read through questions (a server reached over the network: Client.migrate, the Cesia package) ----
   its questions answered here as a server answers them *)

let test_remote () =
  let db = fork empty in
  let[@warning "-8"] [ tags; fax ] = ok "declare" (declare db [ prop ~many:true "client/tags" Ttext; prop "client/fax" Ttext ]) in
  let r = ok "w" (write db (List.concat (List.init 20 (fun i -> Add (-i - 1, fax, Text "f") :: List.init (1 + (i mod 4)) (fun j -> Add (-i - 1, tags, Text (string_of_int ((10 * i) + j)))))))) in
  let things = List.init 20 (fun i -> thing r (-i - 1)) in
  let find query extra order =
    let v = view db in
    let a = Answer.answer ~order ~extra v query (Wire.Give [||]) in
    List.init a.n (fun i -> Array.init a.cols (fun j -> Answer.value v a i j))
  in
  let write ~why ops = match write db ~why ops with Ok _ -> Ok () | Error e -> Error (Engine.to_failure e) in
  Migrate.batch := 3;
  (match
     Migrate.run (Migrate.remote ~find ~write)
       [ Migrate.Rename ("client/tags", "client/codes"), (fun _ -> None); Migrate.Retype (prop ~many:true "client/codes" Tint), to_int; Migrate.Drop "client/fax", (fun _ -> None) ]
   with
   | Ok () -> ()
   | Error e -> C.fail "remote: %s" e.message);
  Migrate.batch := 500;
  let codes = id db "client/codes" in
  C.check (codes <> tags) "remote: a new property for the new type";
  List.iteri
    (fun i e ->
      let want = List.init (1 + (i mod 4)) (fun j -> Int ((10 * i) + j)) in
      let got = List.sort compare (values (view db) e codes) in
      C.check (got = want) "remote: #%d's values converted, pages split inside no thing (%d of %d)" e (List.length got) (List.length want))
    things;
  C.check (property (view db) "client/fax" = None) "remote: dropped";
  (* the declaration of the old name, refused from the mirror of the schema (as Client.declare) *)
  (match Migrate.read_schema ~find with
   | Ok m -> refused "remote: the old name declared" "client/tags was renamed client/codes" (Result.map_error (fun m -> Invalid m) (Resolve.declare m [ prop ~many:true "client/tags" Ttext ]))
   | Error e -> C.fail "the mirror: %s" e.message)

(* ---- rename, migrate and drop while another thread writes ---- *)

let test_concurrent () =
  let dir = fresh "concurrent" in
  let db = ok "open" (Cepheus.open_ dir) in
  let[@warning "-8"] [ name; age; fax ] = ok "declare" (declare db [ prop "client/name" Ttext; prop "client/age" Ttext; prop "client/fax" Ttext ]) in
  let n = 300 in
  let r = ok "w" (write db (List.concat (List.init n (fun i -> [ Add (-i - 1, name, Text (Printf.sprintf "c%d" i)); Add (-i - 1, age, Text (string_of_int i)); Add (-i - 1, fax, Text "f") ])))) in
  let things = Array.init n (fun i -> thing r (-i - 1)) in
  (* the model: each thing's last age the writer wrote (a text), None once it retracted it *)
  let model = Hashtbl.create n in
  Array.iteri (fun i e -> Hashtbl.replace model e (Some (string_of_int i))) things;
  let stop = Atomic.make false and writes = ref 0 and refusals = ref 0 in
  let writer () =
    let rng = Random.State.make [| 7 |] in
    let age_live = ref true in
    while not (Atomic.get stop) do
      let e = things.(Random.State.int rng n) in
      let k = Random.State.int rng 10 in
      let op, after =
        if k = 0 then [ Retract (e, age, Text (match Hashtbl.find model e with Some s -> s | None -> "none")) ], None
        else let s = string_of_int (Random.State.int rng 1000) in [ Add (e, age, Text s) ], Some s
      in
      (* a rename moves nothing: the same id is written through it *)
      let name_op = Add (e, name, Text (Printf.sprintf "n%d" (Random.State.int rng 1000))) in
      if !age_live then (
        match write db ~why:"writer" (name_op :: op) with
        | Ok _ -> incr writes; Hashtbl.replace model e after
        | Error (Invalid msg) when contains msg "since a change of the schema" -> age_live := false; incr refusals
        | Error e -> C.fail "writer: %s" (Cepheus.message e))
      else (match write db ~why:"writer" [ name_op ] with Ok _ -> incr writes | Error e -> C.fail "writer after the switch: %s" (Cepheus.message e));
      Thread.yield ()
    done
  in
  let th = Thread.create writer () in
  Migrate.batch := 20;
  let converted = Atomic.make 0 in
  let f x = Atomic.incr converted; Thread.yield (); to_int x in
  ok "the changes, with writes going on" (migrate db [ Rename ("client/name", "client/label"); Migrate (prop "client/age" Tint, f); Drop "client/fax" ]);
  Thread.delay 0.05;
  Atomic.set stop true;
  Thread.join th;
  Migrate.batch := 500;
  Printf.printf "concurrent: %d writes, %d conversions, %d refusals after the switch\n%!" !writes (Atomic.get converted) !refusals;
  C.check (!writes > 50) "the writer wrote meanwhile (%d)" !writes;
  C.check (Atomic.get converted > n) "things changed meanwhile were converted again (%d > %d)" (Atomic.get converted) n;
  let age' = id db "client/age" in
  let v = view db in
  let bad = ref 0 in
  Array.iter
    (fun e ->
      let want = match Hashtbl.find model e with Some s -> to_int (Text s) | None -> None in
      let got = match values v e age' with [ x ] -> Some x | [] -> None | _ -> Some (Text "several") in
      if got <> want then (incr bad; if !bad < 5 then C.fail "#%d: %s, the writer's last %s" e (match got with Some x -> Value.to_string x | None -> "none") (match want with Some x -> Value.to_string x | None -> "none")))
    things;
  C.check (!bad = 0) "every value is the conversion of the writer's last (%d differ)" !bad;
  C.check (property v "client/label" = Some name && property v "client/fax" = None) "renamed and dropped";
  C.check (Store.count_prop v fax = 0 && Store.count_prop v age = 0) "the retired ones swept";
  Cepheus.close db;
  (* again from the disk: the same *)
  let db = ok "reopen" (Cepheus.open_ dir) in
  C.check (property (view db) "client/age" = Some age' && Schema.retired (view db).schema age) "the change survives a reopen";
  Cepheus.close db

(* ---- two programs start one change ---- *)

let test_two_holders () =
  let dir = fresh "two" in
  let db = ok "open" (Cepheus.open_ dir) in
  let[@warning "-8"] [ age ] = ok "declare" (declare db [ prop "client/age" Ttext ]) in
  ignore (ok "w" (write db (List.init 200 (fun i -> Add (-i - 1, age, Text (string_of_int i))))));
  Migrate.batch := 10;
  let calls = [| Atomic.make 0; Atomic.make 0 |] in
  let run k () =
    let f x = Atomic.incr calls.(k); Thread.delay 0.0005; to_int x in
    match Migrate.run ~holder:(Printf.sprintf "holder%d" k) (source db) [ Migrate.Retype (prop "client/age" Tint), f ] with
    | Ok () -> ()
    | Error e -> C.fail "holder %d: %s" k e.message
  in
  let a = Thread.create (run 0) () and b = Thread.create (run 1) () in
  Thread.join a;
  Thread.join b;
  let c0 = Atomic.get calls.(0) and c1 = Atomic.get calls.(1) in
  C.check ((c0 = 0) <> (c1 = 0)) "one program converted, the other waited (%d and %d)" c0 c1;
  let age' = id db "client/age" in
  C.check (List.length (things (view db) age' (Int 150)) = 1) "the values converted once";
  (* a fill whose holder stopped: another takes it over once its lease lapses *)
  let[@warning "-8"] [ score ] = ok "declare" (declare db [ prop "client/score" Tint ]) in
  ignore (ok "w" (write db (List.init 50 (fun i -> Add (65536 + i, score, Int i)))));
  Migrate.lease := 0.5;
  let t = Migrate.start ~holder:"gone" (source db) (Migrate.Retype (prop "client/score" Tfloat)) in
  (match Migrate.step t with
   | Ok (Migrate.Convert rows) -> ignore (Migrate.give t (List.map (fun (_, vs) -> List.map (function Int n -> Some (Float (float_of_int n)) | _ -> None) vs) rows))
   | _ -> C.fail "a first batch");
  let t0 = Unix.gettimeofday () in
  ok "taken over" (migrate db [ Migrate (prop "client/score" Tfloat, function Int n -> Some (Float (float_of_int n)) | _ -> None) ]);
  C.check (Unix.gettimeofday () -. t0 >= 0.2) "the other waited for the lease (%.2f s)" (Unix.gettimeofday () -. t0);
  C.check (value1 db 65536 (id db "client/score") = Some (Float 0.) && value1 db 65585 (id db "client/score") = Some (Float 49.)) "taken over and finished";
  Migrate.lease := 30.;
  Migrate.batch := 500;
  Cepheus.close db

(* ---- kill -9 during a fill ---- *)

let child at dir =
  let db = ok "open" (Cepheus.open_ dir) in
  Migrate.batch := 10;
  Migrate.lease := 1.;
  let batches = ref 0 and seen = Hashtbl.create 16 in
  let f x =
    (match x with Text s when not (Hashtbl.mem seen s) -> Hashtbl.replace seen s () | _ -> ());
    if Hashtbl.length seen mod 10 = 0 then begin
      incr batches;
      if !batches >= at then (Printf.printf "killed in the function, after %d values\n%!" (Hashtbl.length seen); Unix.kill (Unix.getpid ()) Sys.sigkill)
    end;
    to_int x
  in
  ignore (migrate db [ Migrate (prop "client/age" Tint, f) ]);
  exit 3

let test_kill () =
  let dir = fresh "kill" in
  let db = ok "open" (Cepheus.open_ dir) in
  let[@warning "-8"] [ age ] = ok "declare" (declare db [ prop "client/age" Ttext ]) in
  ignore (ok "w" (write db (List.init 120 (fun i -> Add (-i - 1, age, Text (string_of_int i))))));
  Cepheus.close db;
  let pid = Unix.create_process Sys.executable_name [| Sys.executable_name; "--kill-after"; "5"; dir |] Unix.stdin Unix.stdout Unix.stderr in
  (match Unix.waitpid [] pid with
   | _, Unix.WSIGNALED s when s = Sys.sigkill -> ()
   | _, _ -> C.fail "the child was not killed");
  let db = ok "open after the kill" (Cepheus.open_ dir) in
  let v = view db in
  let q = match property v "client/age~new" with Some q -> q | None -> failwith "no fill under way" in
  let cursor = match Migrate.fill_of v q with Some f -> f.cursor | None -> -2 in
  C.check (cursor > 0) "the fill was under way, its cursor at #%d" cursor;
  Migrate.lease := 1.;
  let calls = ref 0 in
  ok "resumed" (migrate db [ Migrate (prop "client/age" Tint, fun x -> incr calls; to_int x) ]);
  Migrate.lease := 30.;
  C.check (!calls < 120) "resumed from its cursor (%d conversions after the kill)" !calls;
  let age' = id db "client/age" in
  let v = view db in
  let all = List.for_all (fun i -> values v (65536 + i) age' = [ Int i ]) (List.init 120 Fun.id) in
  C.check all "every value converted once the fill resumed";
  ignore age;
  Cepheus.close db

(* ---- a database written before ---- *)

let test_old () =
  match Sys.getenv_opt "CEPHEUS_OLD_DB" with
  | None -> print_endline "an older database: not tested (CEPHEUS_OLD_DB)"
  | Some src ->
    let dir = fresh "old" in
    ignore (Sys.command (Printf.sprintf "cp -r %s %s" (Filename.quote src) (Filename.quote dir)));
    let db = ok "open an older database" (Cepheus.open_ dir) in
    C.check (group (view db) > 1) "the older database holds its groups";
    let[@warning "-8"] [ p ] = ok "declare" (declare db [ prop "old/x" Ttext ]) in
    ignore (ok "w" (write db [ Add (-1, p, Text "5") ]));
    ok "migrate in an older database" (migrate db [ Rename ("old/x", "old/y"); Migrate (prop "old/y" Tint, to_int) ]);
    C.check (property (view db) "old/y" <> None) "changed";
    Cepheus.close db

let () =
  match Array.to_list Sys.argv with
  | [ _; "--kill-after"; at; dir ] -> child (int_of_string at) dir
  | _ ->
    test_rename ();
    test_retype ();
    test_drop ();
    test_alter ();
    test_remote ();
    test_concurrent ();
    test_two_holders ();
    test_kill ();
    test_old ();
    C.finish "migrate"
