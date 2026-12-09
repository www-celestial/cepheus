(* Databases added and dropped while the server runs, memory databases and their times to live (docs/book/server.md,
   "Databases added and dropped while the server runs" and "Memory databases"), on real servers:

   - a primary and its replica (mutual TLS on loopback): cepheus db add (a database on the disk, one in memory), its
     catalog DATA/databases.toml (0600); a name taken, a bad name and a token that is no admin refused; the replica
     opens what the primary adds, drops what it drops; a drop refused while another connection has the database
     open, done with force (that connection refused from then on), its folder gone; a stop and a start: the database
     dropped stays dropped, the one added is there, the memory database is empty; a name added again is a new
     database;
   - a memory database: no folder, writes and questions as any; Expire at an insert and later: the thing gone from a
     Get and a Find as soon as its time passed, swept by the server ten times a second when nothing reads (status:
     expiring), a time to live taken away by a negative Expire; Expire on a database on the disk refused;
   - a Raft cluster of three: cepheus db add through a follower (sent on to the leader), the database on every
     server, its groups the same on every one; a follower stopped and started again holds it; a drop: gone from
     every server; a memory database served by the leader.

     server_more.exe DIR *)

open Cepheus
open Cepheus_server
module C = Check

let bin = Filename.concat (Filename.dirname (Filename.dirname Sys.executable_name)) "bin/main.exe"
let run args = Sys.command (String.concat " " (List.map Filename.quote (bin :: args)) ^ " > /dev/null 2>&1")
let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)
let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error _ -> ""

let wait_for ?(limit = 60.) what f =
  let t0 = Unix.gettimeofday () in
  let rec go () = if f () then true else if Unix.gettimeofday () -. t0 > limit then (C.fail "timed out: %s" what; false) else (Thread.delay 0.02; go ()) in
  go ()

let wait_socket sock =
  ignore
    (wait_for "the server's socket" (fun () ->
         let s = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
         let ok = match Unix.connect s (Unix.ADDR_UNIX sock) with () -> true | exception Unix.Unix_error _ -> false in
         Unix.close s;
         ok))

let contains hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  go 0

let cluster_id ca =
  let l = List.find (fun l -> String.length l > 5 && String.sub l 0 5 = "id = ") (String.split_on_char '\n' (read (Filename.concat ca "cluster.toml"))) in
  let l = String.trim l in
  String.sub l 6 (String.length l - 7)

let ok what = function Ok x -> x | Error (e : Client.error) -> failwith (Printf.sprintf "%s: %s %s" what e.code e.message)
let code = function Ok _ -> "ok" | Error (e : Client.error) -> e.code

(* ---- a primary and its replica ---- *)

let primary_replica dir =
  let ca = Filename.concat dir "ca" in
  C.check (run [ "cluster"; "init"; "two"; "--dir"; ca ] = 0) "cluster init";
  C.check (run [ "cluster"; "cert"; "srv2"; "--dir"; ca ] = 0) "cluster cert srv2";
  let id = cluster_id ca in
  let base = 20000 + (Unix.getpid () mod 14000) in
  let config me =
    let d = Filename.concat dir me in
    Unix.mkdir d 0o700;
    Unix.mkdir (Filename.concat d "run") 0o700;
    let f = Filename.concat d "cluster.toml" in
    write_file f
      (Printf.sprintf
         "[cluster]\nname = \"two\"\nid = %S\nme = %S\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:%d\"\n[[peer]]\nname = \"srv2\"\naddress = \"127.0.0.1:%d\"\n\
          [clients]\nsocket = \"run\"\ndomains = 1\n[tls]\nca = \"%s/ca.pem\"\ncert = \"%s/%s.pem\"\nkey = \"%s/%s.key\"\n\
          [storage]\ndata = \"data\"\ncache = \"64M\"\n[[database]]\nname = \"main\"\n"
         id me base (base + 1) ca ca me ca me);
    f
  in
  let cfg1 = config "srv1" and cfg2 = config "srv2" in
  let data me = Filename.concat dir (me ^ "/data") in
  let wtext, whash = Tokens.generate () and atext, ahash = Tokens.generate () in
  let toks =
    Tokens.with_tokens Tokens.empty
      [ { Tokens.name = "w"; hash = whash; databases = List.map (fun d -> d, Tokens.Write) [ "main"; "t1"; "t2"; "m1" ]; admin = false };
        { Tokens.name = "a"; hash = ahash; databases = []; admin = true } ]
  in
  List.iter (fun c -> Tokens.save (Filename.concat (Filename.dirname c) "tokens.toml") toks) [ cfg1; cfg2 ];
  let sock me = Filename.concat dir (me ^ "/run/.s.cepheus.7400") in
  let connect me tok = ok "connect" (Result.map_error (fun m -> { Client.code = "connect"; message = m }) (Client.connect (Client.Unix_socket (sock me)) tok)) in
  let status me =
    match Client.connect (Client.Unix_socket (sock me)) atext with
    | Error _ -> []
    | Ok c -> Fun.protect ~finally:(fun () -> Client.close c) (fun () -> match Client.status c with Ok l -> l | Error _ -> [])
  in
  let stat me key = match List.assoc_opt key (status me) with Some v -> v | None -> "" in
  let pid1 = ref (Serve.start bin cfg1) in
  wait_socket (sock "srv1");
  let a = connect "srv1" atext in
  (* added: one on the disk, one in memory *)
  let r = Client.add_database a "t1" in
  C.check (match r with Ok l -> List.assoc_opt "index" l = Some "1" | Error _ -> false) "db add t1: index 1 (%s)" (code r);
  C.check (code (Client.add_database ~memory:true a "m1") = "ok") "db add m1 --memory";
  C.check (code (Client.add_database a "t1") = "exists") "a name taken is refused";
  C.check (code (Client.add_database a "Bad!") = "invalid") "a bad name is refused";
  C.check (code (Client.add_database a "main") = "exists") "a database of cluster.toml is taken";
  let w = connect "srv1" wtext in
  C.check (code (Client.add_database w "x") = "denied") "a token that is no admin may not add";
  (match Client.databases a with
   | Ok l -> C.check (List.map fst l = [ "db.main"; "db.t1"; "db.m1" ]) "db list: main, t1, m1 (%s)" (String.concat " " (List.map fst l))
   | Error e -> C.fail "db list: %s" e.message);
  let cat = Filename.concat (data "srv1") "databases.toml" in
  C.check ((Unix.stat cat).st_perm land 0o777 = 0o600) "databases.toml is 0600";
  C.check (contains (read cat) "name = \"t1\"" && contains (read cat) "memory = true") "databases.toml holds t1 and m1";
  C.check (Sys.file_exists (Filename.concat (data "srv1") "t1/cepheus")) "t1 has its folder";
  C.check (not (Sys.file_exists (Filename.concat (data "srv1") "m1"))) "m1 has no folder";
  (* t1 written and read *)
  let t1, pk = match Client.declare w "t1" [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith "declare t1" in
  let x = List.assoc (-1) (ok "write t1" (Client.write w t1 [ Resolve.Add (-1, pk, Int 41) ])).things in
  C.check (match Client.get w t1 x with Ok (_, [ (p, Value.Int 41) ]) -> p = pk | _ -> false) "t1 holds what was written";
  (* the memory database: times to live *)
  let m1, ps = match Client.declare w "m1" [ prop "s/user" Ttext; prop "s/n" Tint ] with Ok (db, ps) -> db, ps | _ -> failwith "declare m1" in
  let[@warning "-8"] [ puser; pn ] = ps in
  let wr ?expire ops = ok "write m1" (Client.write w m1 ?expire ops) in
  let r = wr ~expire:[ -1, 1 ] [ Resolve.Add (-1, puser, Text "ada"); Resolve.Add (-1, pn, Int 1); Resolve.Add (-2, puser, Text "bo") ] in
  let ada = List.assoc (-1) r.things and bo = List.assoc (-2) r.things in
  let facts th = match Client.get w m1 th with Ok (_, f) -> List.length f | Error _ -> -1 in
  let find_user u =
    match Client.find w m1 { Query.vars = 1; where = [ { Query.e = Var 0; p = puser; v = Val (Text u) } ]; ranges = [] } with
    | Ok (_, rows) -> List.length rows
    | Error _ -> -1
  in
  C.check (facts ada = 2 && find_user "ada" = 1) "a thing with a time to live is there before it";
  C.check (code (Client.expire w m1 bo 3600) = "ok") "Expire later";
  let cid = List.assoc (-1) (wr [ Resolve.Add (-1, puser, Text "cy") ]).things in
  C.check (code (Client.expire w m1 cid 1) = "ok" && code (Client.expire w m1 cid (-1)) = "ok") "Expire, then taken away";
  Thread.delay 1.3;
  C.check (facts ada = 0 && find_user "ada" = 0) "past its time: gone from a Get and a Find";
  C.check (facts bo = 1 && facts cid = 1) "the others stay (a time to come, one taken away)";
  (* the sweeper: nothing reads meanwhile *)
  let dy = List.assoc (-1) (wr ~expire:[ -1, 1 ] [ Resolve.Add (-1, puser, Text "dy") ]).things in
  C.check (stat "srv1" "database.m1.expiring" = "2") "status: two times to live (%s)" (stat "srv1" "database.m1.expiring");
  ignore (wait_for ~limit:10. "the sweeper" (fun () -> stat "srv1" "database.m1.expiring" = "1"));
  C.check (facts dy = 0) "swept in the background";
  C.check (code (Client.write w t1 ~expire:[ x, 10 ] []) = "invalid") "Expire on a database on the disk is refused";
  C.check (code (Client.write w m1 ~expire:[ -5, 10 ] [ Resolve.Add (-1, puser, Text "z") ]) = "invalid") "Expire of a new thing no Add makes is refused";
  (* the replica: follows what the primary adds and drops *)
  C.check (run [ "replicate"; "srv1"; "--config"; cfg2 ] = 0) "cepheus replicate srv1";
  let pid2 = Serve.start bin cfg2 in
  wait_socket (sock "srv2");
  let a2 = connect "srv2" atext in
  C.check (code (Client.add_database a2 "y") = "read_only") "a replica refuses db add";
  ignore (wait_for "the replica copies t1" (fun () -> stat "srv2" "database.t1.group" <> "" && stat "srv2" "database.t1.group" = stat "srv1" "database.t1.group"));
  C.check (stat "srv2" "database.m1.memory" = "true") "the replica holds m1 in memory";
  C.check (code (Client.add_database a "t2") = "ok") "db add t2 while the replica runs";
  ignore (wait_for "the replica opens t2" (fun () -> stat "srv2" "database.t2.group" <> "" && stat "srv2" "database.t2.group" = stat "srv1" "database.t2.group"));
  C.check true "the replica opened t2 (group %s)" (stat "srv2" "database.t2.group");
  (* a drop: refused while w has t1 open, then forced *)
  C.check (code (Client.drop_database a "t1") = "busy") "a drop is refused while another connection has the database open";
  C.check (code (Client.drop_database ~force:true a "t1") = "ok") "a drop with force";
  C.check (code (Client.get w t1 x) = "unknown_database") "the connection that had it open is refused (%s)" (code (Client.get w t1 x));
  C.check (not (Sys.file_exists (Filename.concat (data "srv1") "t1"))) "its folder is gone";
  ignore (wait_for "the replica drops t1" (fun () -> stat "srv2" "database.t1.group" = "" && not (Sys.file_exists (Filename.concat (data "srv2") "t1"))));
  C.check (contains (read cat) "[[dropped]]") "databases.toml names the drop";
  Client.close a2;
  Client.close w;
  Client.close a;
  (* a stop and a start *)
  ignore (run [ "stop"; "--config"; cfg2 ]);
  ignore (Serve.wait pid2);
  ignore (run [ "stop"; "--config"; cfg1 ]);
  ignore (Serve.wait !pid1);
  pid1 := Serve.start bin cfg1;
  wait_socket (sock "srv1");
  (* m1 holds what a database just made holds (t2: nothing was written to it) *)
  C.check (stat "srv1" "database.t1.group" = "" && stat "srv1" "database.t2.group" <> "" && stat "srv1" "database.m1.facts" = stat "srv1" "database.t2.facts")
    "after a start: t1 stays dropped, t2 is there, m1 is empty (%s facts, as t2's %s)" (stat "srv1" "database.m1.facts") (stat "srv1" "database.t2.facts");
  let a = connect "srv1" atext in
  C.check (code (Client.add_database a "t1") = "ok") "a name dropped is added again";
  let w = connect "srv1" wtext in
  C.check (match Client.open_db w "t1" with Ok db -> (match Client.get w db x with Ok (_, []) -> true | _ -> false) | Error _ -> false) "a new, empty database";
  Client.close w;
  Client.close a;
  ignore (run [ "stop"; "--config"; cfg1 ]);
  ignore (Serve.wait !pid1)

(* ---- a Raft cluster of three ---- *)

let raft dir =
  let ca = Filename.concat dir "rca" in
  C.check (run [ "cluster"; "init"; "three"; "--dir"; ca ] = 0) "cluster init (Raft)";
  List.iter (fun n -> C.check (run [ "cluster"; "cert"; n; "--dir"; ca ] = 0) "cluster cert %s" n) [ "srv2"; "srv3" ];
  let id = cluster_id ca in
  let base = 20000 + ((Unix.getpid () + 7000) mod 14000) in
  let names = [ "srv1"; "srv2"; "srv3" ] in
  let peer_port k = base + k and client_port k = base + 10 + k in
  let peers =
    String.concat ""
      (List.mapi (fun k n -> Printf.sprintf "[[peer]]\nname = %S\naddress = \"127.0.0.1:%d\"\nclients = \"127.0.0.1:%d\"\n" n (peer_port k) (client_port k)) names)
  in
  let rdir me = Filename.concat dir ("r" ^ me) in
  let config k me =
    let d = rdir me in
    Unix.mkdir d 0o700;
    Unix.mkdir (Filename.concat d "run") 0o700;
    let f = Filename.concat d "cluster.toml" in
    write_file f
      (Printf.sprintf
         "[cluster]\nname = \"three\"\nid = %S\nme = %S\n%s[clients]\nlisten = \"127.0.0.1:%d\"\nsocket = \"run\"\ndomains = 1\n\
          [tls]\nca = \"%s/ca.pem\"\ncert = \"%s/%s.pem\"\nkey = \"%s/%s.key\"\n[storage]\ndata = \"data\"\ncache = \"64M\"\n\
          [[database]]\nname = \"main\"\n"
         id me peers (client_port k) ca ca me ca me);
    f
  in
  let cfgs = Array.of_list (List.mapi config names) in
  let wtext, whash = Tokens.generate () and atext, ahash = Tokens.generate () in
  let toks =
    Tokens.with_tokens Tokens.empty
      [ { Tokens.name = "w"; hash = whash; databases = [ "main", Tokens.Write; "r1", Tokens.Write; "rm", Tokens.Write ]; admin = false };
        { Tokens.name = "a"; hash = ahash; databases = []; admin = true } ]
  in
  Array.iter (fun c -> Tokens.save (Filename.concat (Filename.dirname c) "tokens.toml") toks) cfgs;
  let sock k = Filename.concat (rdir (List.nth names k)) ("run/.s.cepheus." ^ string_of_int (client_port k)) in
  let data k = Filename.concat (rdir (List.nth names k)) "data" in
  let status k =
    match Client.connect (Client.Unix_socket (sock k)) atext with
    | Error _ -> []
    | Ok c -> Fun.protect ~finally:(fun () -> Client.close c) (fun () -> match Client.status c with Ok l -> l | Error _ -> [])
  in
  let stat k key = match List.assoc_opt key (status k) with Some v -> v | None -> "" in
  Unix.putenv "OCAMLRUNPARAM" "o=60";
  let pids = Array.map (fun c -> Serve.start bin c) cfgs in
  Array.iteri (fun k _ -> wait_socket (sock k)) cfgs;
  let alive = Array.make 3 true in
  let leader () = match List.filter (fun k -> alive.(k) && stat k "raft.role" = "leader") [ 0; 1; 2 ] with [ k ] -> Some k | _ -> None in
  let l = ref 0 in
  ignore (wait_for "a leader" (fun () -> match leader () with Some k -> l := k; true | None -> false));
  let follower = (!l + 1) mod 3 in
  let tcp k = Client.Tcp ("127.0.0.1", client_port k) in
  let cafile = Filename.concat ca "ca.pem" in
  let a = match Client.connect ~ca:cafile (tcp follower) atext with Ok c -> c | Error m -> failwith m in
  let r = Client.add_database a "r1" in
  C.check (code r = "ok") "db add r1 through a follower (%s)" (match r with Ok _ -> "ok" | Error e -> e.code ^ " " ^ e.message);
  C.check (code (Client.add_database ~memory:true a "rm") = "ok") "db add rm --memory in the Raft cluster";
  C.check (code (Client.add_database a "r1") = "exists") "a name taken is refused in the Raft cluster";
  ignore (wait_for "r1 on every server" (fun () -> List.for_all (fun k -> stat k "database.r1.group" <> "" && Sys.file_exists (Filename.concat (data k) "r1/cepheus")) [ 0; 1; 2 ]));
  let w = match Client.connect ~ca:cafile (tcp follower) wtext with Ok c -> c | Error m -> failwith m in
  let r1, pk = match Client.declare w "r1" [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | Ok _ -> failwith "declare r1" | Error e -> failwith ("declare r1: " ^ e.message) in
  for i = 1 to 20 do ignore (ok "write r1" (Client.write w r1 [ Resolve.Add (-1, pk, Int i) ])) done;
  let same db = let g = stat !l ("database." ^ db ^ ".group") in g <> "" && List.for_all (fun k -> (not alive.(k)) || stat k ("database." ^ db ^ ".group") = g) [ 0; 1; 2 ] in
  ignore (wait_for "every server holds r1's groups" (fun () -> same "r1"));
  C.check (same "r1") "the three hold the same groups of r1 (%s)" (stat !l "database.r1.group");
  (* the memory database: served by the leader *)
  let rm, ps = match Client.declare w "rm" [ prop "s/user" Ttext ] with Ok (db, ps) -> db, ps | Error e -> failwith ("declare rm: " ^ e.message) in
  let pu = List.hd ps in
  let x = List.assoc (-1) (ok "write rm" (Client.write w rm ~expire:[ -1, 1 ] [ Resolve.Add (-1, pu, Text "ada") ])).things in
  C.check (match Client.get w rm x with Ok (_, [ _ ]) -> true | _ -> false) "the leader serves the memory database";
  Thread.delay 1.3;
  C.check (match Client.get w rm x with Ok (_, []) -> true | _ -> false) "its thing past its time is gone";
  (* a follower stopped and started again: it holds r1 *)
  let f2 = (!l + 2) mod 3 in
  ignore (run [ "stop"; "--config"; cfgs.(f2) ]);
  ignore (Serve.wait pids.(f2));
  alive.(f2) <- false;
  for i = 21 to 30 do ignore (ok "write r1" (Client.write w r1 [ Resolve.Add (-1, pk, Int i) ])) done;
  pids.(f2) <- Serve.start bin cfgs.(f2);
  wait_socket (sock f2);
  alive.(f2) <- true;
  ignore (wait_for "the follower started again holds r1" (fun () -> same "r1"));
  C.check (same "r1") "a follower started again holds r1's groups";
  (* the drop *)
  C.check (code (Client.drop_database a "r1") = "busy") "a drop is refused while a connection has r1 open";
  C.check (code (Client.drop_database ~force:true a "r1") = "ok") "a drop with force in the Raft cluster";
  ignore (wait_for "r1 gone from every server" (fun () -> List.for_all (fun k -> not (Sys.file_exists (Filename.concat (data k) "r1"))) [ 0; 1; 2 ]));
  C.check (List.for_all (fun k -> stat k "database.r1.group" = "") [ 0; 1; 2 ]) "no server holds r1";
  C.check (List.for_all (fun k -> contains (read (Filename.concat (data k) "databases.toml")) "[[dropped]]") [ 0; 1; 2 ]) "every server's catalog names the drop";
  (* the writes go on in main after it *)
  let main, pm = match Client.declare w "main" [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith "declare main" in
  C.check (code (Client.write w main [ Resolve.Add (-1, pm, Int 1) ]) = "ok") "main is written after the drop";
  Client.close w;
  Client.close a;
  Array.iteri (fun k c -> ignore (run [ "stop"; "--config"; c ]); ignore (Serve.wait pids.(k))) cfgs;
  (* started again: the Raft log's entries of r1 are skipped, the catalog applied *)
  let pids = Array.map (fun c -> Serve.start bin c) cfgs in
  Array.iteri (fun k _ -> wait_socket (sock k)) cfgs;
  ignore (wait_for "a leader after the start" (fun () -> leader () <> None));
  C.check (List.for_all (fun k -> stat k "database.r1.group" = "" && stat k "database.rm.group" = "1") [ 0; 1; 2 ]) "started again: r1 stays dropped, rm is empty";
  Array.iteri (fun k c -> ignore (run [ "stop"; "--config"; c ]); ignore (Serve.wait pids.(k))) cfgs

let () =
  List.iter (fun sg -> Sys.set_signal sg (Sys.Signal_handle (fun _ -> exit 3))) [ Sys.sigterm; Sys.sigint; Sys.sighup ];
  let dir = match Sys.argv with [| _; d |] -> d | _ -> prerr_endline "server_more.exe DIR"; exit 2 in
  C.rmrf dir;
  Unix.mkdir dir 0o700;
  (try primary_replica dir with e -> C.fail "primary and replica: %s" (Printexc.to_string e));
  (try raft dir with e -> C.fail "Raft: %s" (Printexc.to_string e));
  if !C.failures = 0 then C.rmrf dir;
  C.finish "server_more"
