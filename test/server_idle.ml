(* Databases closed when nobody holds them ([storage] idle_close, docs/book/server.md, "Databases closed when idle"), on
   a real single server with idle_close = 1:

   - a database written, its connection closed: closed after the idle time (db list: state closed), its last use and
     its size given; one a connection holds stays open; a new connection reads it back, and it is open again;
   - two connections that open a closed database at once: both served, the database opened again once;
   - twenty databases t-1 ... t-20 under one token of the pattern t-*: closed, then each read back and written again;
   - cepheus backup while a database is closed: copied, its last backup given by db list; a closed database dropped;
   - a memory database is never closed; idle_close = 0 (the default) closes nothing; idle_close = -1 refuses to start.

     server_idle.exe DIR *)

open Cepheus
open Cepheus_server
module C = Check

let bin = Filename.concat (Filename.dirname (Filename.dirname Sys.executable_name)) "bin/main.exe"
let run args = Sys.command (String.concat " " (List.map Filename.quote (bin :: args)) ^ " > /dev/null 2>&1")
let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)
let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error _ -> ""

let wait_for ?(limit = 20.) what f =
  let t0 = Unix.gettimeofday () in
  let rec go () = if f () then true else if Unix.gettimeofday () -. t0 > limit then (C.fail "timed out: %s" what; false) else (Thread.delay 0.05; go ()) in
  go ()

let wait_socket sock =
  ignore
    (wait_for "the server's socket" (fun () ->
         let s = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
         let ok = match Unix.connect s (Unix.ADDR_UNIX sock) with () -> true | exception Unix.Unix_error _ -> false in
         Unix.close s;
         ok))

let count hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i k = if i + n > h then k else if String.sub hay i n = needle then go (i + n) (k + 1) else go (i + 1) k in
  go 0 0

let ok what = function Ok x -> x | Error (e : Client.error) -> failwith (Printf.sprintf "%s: %s %s" what e.code e.message)
let code = function Ok _ -> "ok" | Error (e : Client.error) -> e.code
let prop name typ = Cepheus.prop name typ

let config_text idle =
  Printf.sprintf
    "[cluster]\nname = \"one\"\nid = \"cph-c-0123456789abcdef\"\nme = \"srv1\"\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:7401\"\n\
     [clients]\nsocket = \"run\"\ndomains = 1\n[storage]\ndata = \"data\"\ncache = \"64M\"\nidle_close = %d\n\
     [[database]]\nname = \"a\"\n[[database]]\nname = \"b\"\n"
    idle

let refused () =
  match Config.of_toml "/x/cluster.toml" (Toml.parse (config_text (-1))) with
  | _ -> C.fail "idle_close = -1 was taken"
  | exception Config.Bad m ->
    C.check (m = "[storage] idle_close must be a number of seconds from 0 (never) to 604800 (a week)") "idle_close = -1 refused: %s" m

let idle dir =
  Unix.mkdir (Filename.concat dir "run") 0o700;
  let cfg = Filename.concat dir "cluster.toml" in
  write_file cfg (config_text 1);
  let wtext, whash = Tokens.generate () and atext, ahash = Tokens.generate () in
  Tokens.save (Filename.concat dir "tokens.toml")
    (Tokens.with_tokens Tokens.empty
       [ { Tokens.name = "w"; hash = whash; databases = [ "a", Tokens.Write; "b", Tokens.Write; "m1", Tokens.Write; "t-*", Tokens.Write ]; admin = false };
         { Tokens.name = "adm"; hash = ahash; databases = []; admin = true } ]);
  let sock = Filename.concat dir "run/.s.cepheus.7400" in
  let log = Filename.concat dir "serve.log" in
  let connect tok = ok "connect" (Result.map_error (fun m -> { Client.code = "connect"; message = m }) (Client.connect (Client.Unix_socket sock) tok)) in
  let pid = ref (Serve.start bin cfg) in
  wait_socket sock;
  let adm = connect atext in
  let list () = match Client.database_details adm with Ok l -> l | Error e -> C.fail "db list: %s" e.message; [] in
  let field db f = match List.assoc_opt (Printf.sprintf "db.%s.%s" db f) (list ()) with Some v -> v | None -> "" in
  let state db = field db "state" in
  (* b written, its connection closed: closed after a second *)
  let w = connect wtext in
  let b, pk = match Client.declare w "b" [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith "declare b" in
  let x = List.assoc (-1) (ok "write b" (Client.write w b [ Resolve.Add (-1, pk, Int 41) ])).things in
  Client.close w;
  (* a held by a connection all along *)
  let wa = connect wtext in
  ignore (ok "open a" (Client.open_db ~local:false wa "a"));
  ignore (wait_for "b closed" (fun () -> state "b" = "closed"));
  C.check (field "b" "last_use" <> "" && field "b" "size" <> "" && field "b" "last_backup" = "never") "db list gives b's last use, size and last backup (%s, %s, %s)" (field "b" "last_use") (field "b" "size") (field "b" "last_backup");
  Thread.delay 1.5;
  C.check (state "a" = "open") "a, held by a connection, stays open (%s)" (state "a");
  (* opened again: its write is there *)
  let w = connect wtext in
  let b, _ = match Client.declare w "b" [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith "declare b again" in
  C.check (match Client.get w b x with Ok (_, [ (p, Value.Int 41) ]) -> p = pk | _ -> false) "b, opened again, holds its write";
  C.check (state "b" = "open") "b is open again (%s)" (state "b");
  (* a watch on it, its connection holding it: open past the idle time *)
  ignore (Client.watch w b { Query.vars = 1; where = [ { Query.e = Var 0; p = pk; v = Var 0 } ]; ranges = [] });
  Thread.delay 2.5;
  C.check (state "b" = "open") "b, watched, stays open (%s)" (state "b");
  Client.close w;
  ignore (wait_for "b closed again" (fun () -> state "b" = "closed"));
  (* two connections at once *)
  let before = count (read log) "database b opened again" in
  let both = Array.make 2 "" in
  let ts =
    Array.init 2 (fun k ->
        Thread.create
          (fun () ->
            let c = connect wtext in
            both.(k) <- code (Client.open_db ~local:false c "b");
            Thread.delay 0.2;
            Client.close c)
          ())
  in
  Array.iter Thread.join ts;
  C.check (both = [| "ok"; "ok" |]) "two connections open closed b at once (%s %s)" both.(0) both.(1);
  C.check (count (read log) "database b opened again" = before + 1) "b was opened again once (%d)" (count (read log) "database b opened again" - before);
  (* twenty databases under the pattern t-* *)
  let names = List.init 20 (fun i -> Printf.sprintf "t-%d" (i + 1)) in
  let things = Hashtbl.create 20 in
  List.iteri
    (fun i n ->
      C.check (code (Client.add_database adm n) = "ok") "db add %s" n;
      let c = connect wtext in
      let db, p = match Client.declare c n [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith ("declare " ^ n) in
      Hashtbl.replace things n (List.assoc (-1) (ok ("write " ^ n) (Client.write c db [ Resolve.Add (-1, p, Int i) ])).things);
      Client.close c)
    names;
  ignore (wait_for "the twenty closed" (fun () -> List.for_all (fun n -> state n = "closed") names));
  List.iteri
    (fun i n ->
      let c = connect wtext in
      let db, p = match Client.declare c n [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith ("declare again " ^ n) in
      let x = Hashtbl.find things n in
      C.check (match Client.get c db x with Ok (_, [ (_, Value.Int v) ]) -> v = i | _ -> false) "%s read back" n;
      C.check (code (Client.write c db [ Resolve.Add (x, p, Int (i + 100)) ]) = "ok") "%s written again" n;
      Client.close c)
    names;
  (* a backup while b is closed *)
  ignore (wait_for "b closed before the backup" (fun () -> state "b" = "closed"));
  let dest = Filename.concat dir "backups" in
  Unix.mkdir dest 0o700;
  C.check (run [ "backup"; "--config"; cfg; dest ] = 0) "cepheus backup while b is closed";
  let copies = Array.to_list (Sys.readdir dest) |> List.filter (fun n -> Sys.is_directory (Filename.concat dest n)) in
  C.check (List.exists (fun n -> Sys.file_exists (Filename.concat dest (n ^ "/b/cepheus"))) copies) "the backup holds b";
  C.check (field "b" "last_backup" <> "never" && field "b" "last_backup" <> "") "db list gives b's last backup (%s)" (field "b" "last_backup");
  (* a closed database dropped *)
  ignore (wait_for "t-20 closed" (fun () -> state "t-20" = "closed"));
  C.check (code (Client.drop_database adm "t-20") = "ok") "a closed database is dropped";
  C.check (field "t-20" "state" = "") "t-20 is gone from db list";
  C.check (not (Sys.file_exists (Filename.concat dir "data/t-20"))) "its folder is gone";
  (* a memory database is never closed *)
  C.check (code (Client.add_database ~memory:true adm "m1") = "ok") "db add m1 --memory";
  Thread.delay 2.5;
  C.check (state "m1" = "open") "a memory database stays open (%s)" (state "m1");
  Client.close wa;
  Client.close adm;
  ignore (run [ "stop"; "--config"; cfg ]);
  ignore (Serve.wait !pid);
  (* idle_close = 0: nothing closes *)
  write_file cfg (config_text 0);
  pid := Serve.start bin cfg;
  wait_socket sock;
  let adm = connect atext in
  let w = connect wtext in
  ignore (ok "open b" (Client.open_db ~local:false w "b"));
  Client.close w;
  Thread.delay 2.5;
  C.check ((match Client.database_details adm with Ok l -> List.assoc_opt "db.b.state" l | Error _ -> None) = Some "open") "idle_close = 0 keeps b open";
  Client.close adm;
  ignore (run [ "stop"; "--config"; cfg ]);
  ignore (Serve.wait !pid)

let () =
  List.iter (fun sg -> Sys.set_signal sg (Sys.Signal_handle (fun _ -> exit 3))) [ Sys.sigterm; Sys.sigint; Sys.sighup ];
  let dir = match Sys.argv with [| _; d |] -> d | _ -> prerr_endline "server_idle.exe DIR"; exit 2 in
  C.rmrf dir;
  Unix.mkdir dir 0o700;
  refused ();
  (try idle dir with e -> C.fail "idle: %s" (Printexc.to_string e));
  if !C.failures = 0 then C.rmrf dir;
  C.finish "server_idle"
