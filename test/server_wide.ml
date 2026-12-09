(* A wide database (thing numbers past 2^31 - 1, docs/book/production.md "Wide thing numbers") on real servers:

   - a primary whose database was pushed past 2^31 - 1 before it started: its wide things read through the server, a
     write that makes the next one;
   - its replica (peer protocol 6) follows it: the same group, its meta file of format 2, the wide things read there;
   - a peer of protocol 5 (a server from before the wide numbers) that asks for the database's stream is refused,
     with the error version saying why: it is sent no frame it would wrap.

     server_wide.exe DIR *)

open Cepheus
open Cepheus_server
module C = Check

let bin = Filename.concat (Filename.dirname (Filename.dirname Sys.executable_name)) "bin/main.exe"
let run args = Sys.command (String.concat " " (List.map Filename.quote (bin :: args)) ^ " > /dev/null 2>&1")
let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)
let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error _ -> ""
let ( // ) = Filename.concat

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
  let l = List.find (fun l -> String.length l > 5 && String.sub l 0 5 = "id = ") (String.split_on_char '\n' (read (ca // "cluster.toml"))) in
  let l = String.trim l in
  String.sub l 6 (String.length l - 7)

let ok what = function Ok x -> x | Error (e : Client.error) -> failwith (Printf.sprintf "%s: %s %s" what e.code e.message)
let narrow = Schema.last_thing

let main dir =
  let ca = dir // "ca" in
  C.check (run [ "cluster"; "init"; "wide"; "--dir"; ca ] = 0) "cluster init";
  C.check (run [ "cluster"; "cert"; "srv2"; "--dir"; ca ] = 0) "cluster cert srv2";
  let id = cluster_id ca in
  let base = 20000 + (Unix.getpid () mod 14000) in
  let config me =
    let d = dir // me in
    Unix.mkdir d 0o700;
    Unix.mkdir (d // "run") 0o700;
    Unix.mkdir (d // "data") 0o700;
    let f = d // "cluster.toml" in
    write_file f
      (Printf.sprintf
         "[cluster]\nname = \"wide\"\nid = %S\nme = %S\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:%d\"\n[[peer]]\nname = \"srv2\"\naddress = \"127.0.0.1:%d\"\n\
          [clients]\nsocket = \"run\"\ndomains = 1\n[tls]\nca = \"%s/ca.pem\"\ncert = \"%s/%s.pem\"\nkey = \"%s/%s.key\"\n\
          [storage]\ndata = \"data\"\ncache = \"64M\"\n[[database]]\nname = \"main\"\n"
         id me base (base + 1) ca ca me ca me);
    f
  in
  let cfg1 = config "srv1" and cfg2 = config "srv2" in
  let wtext, whash = Tokens.generate () in
  let toks = Tokens.with_tokens Tokens.empty [ { Tokens.name = "w"; hash = whash; databases = [ "main", Tokens.Write ]; admin = false } ] in
  List.iter (fun c -> Tokens.save (Filename.dirname c // "tokens.toml") toks) [ cfg1; cfg2 ];
  (* the primary's database, pushed past 2^31 - 1 before the server starts *)
  let db = match open_ (dir // "srv1/data/main") with Ok db -> db | Error e -> failwith (Cepheus.message e) in
  let pk = match declare db [ prop "k" Tint ] with Ok [ p ] -> p | _ -> failwith "declare" in
  jump_next db (narrow - 1);
  let r = match write db (List.init 3 (fun i -> Add (-(i + 1), pk, Int i))) with Ok r -> r | Error e -> failwith (Cepheus.message e) in
  let es = List.init 3 (fun i -> thing r (-(i + 1))) in
  C.check (es = [ narrow - 1; narrow; narrow + 1 ] && (view db).wide) "the database pushed past 2^31 - 1: wide";
  close db;
  let sock me = dir // (me ^ "/run/.s.cepheus.7400") in
  let connect me = ok "connect" (Result.map_error (fun m -> { Client.code = "connect"; message = m }) (Client.connect (Client.Unix_socket (sock me)) wtext)) in
  let pid1 = Serve.start bin cfg1 in
  wait_socket (sock "srv1");
  let w = connect "srv1" in
  let m = ok "open main" (Client.open_db ~local:false w "main") in
  let value c e = match Client.get c m e with Ok (_, [ (p, v) ]) when p = pk -> Some v | _ -> None in
  C.check (List.for_all (fun (i, e) -> value w e = Some (Value.Int i)) (List.mapi (fun i e -> i, e) es)) "the primary serves the wide things";
  let e4 = List.assoc (-1) (ok "write" (Client.write w m [ Resolve.Add (-1, pk, Int 3) ])).things in
  C.check (e4 = narrow + 2 && value w e4 = Some (Value.Int 3)) "a write through the server makes the next number, %d" e4;
  let group me = match Client.connect (Client.Unix_socket (sock me)) wtext with
    | Error _ -> -1
    | Ok c -> Fun.protect ~finally:(fun () -> Client.close c) (fun () ->
        match Client.open_db ~local:false c "main" with
        | Ok d -> (match Client.get c d e4 with Ok (g, _) -> g | Error _ -> -1)
        | Error _ -> -1)
  in
  (* its replica, of this version *)
  C.check (run [ "replicate"; "srv1"; "--config"; cfg2 ] = 0) "cepheus replicate srv1";
  let pid2 = Serve.start bin cfg2 in
  wait_socket (sock "srv2");
  ignore (wait_for "the replica follows" (fun () -> let g = group "srv2" in g > 0 && g = group "srv1"));
  C.check (String.starts_with ~prefix:"cepheus database 2\n" (read (dir // "srv2/data/main/cepheus"))) "the replica's meta file is of format 2";
  let w2 = connect "srv2" in
  let m2 = ok "open main on the replica" (Client.open_db ~local:false w2 "main") in
  C.check (match Client.get w2 m2 e4 with Ok (_, [ (p, Value.Int 3) ]) -> p = pk | _ -> false) "the replica serves the wide things";
  Client.close w2;
  (* a peer of protocol 5 asks for the stream: refused, saying why *)
  let c2 = Result.get_ok (Config.load cfg2) in
  let p1 = List.find (fun (p : Config.peer) -> p.pname = "srv1") c2.peers in
  Replica.version_override := Some 5;
  (match Replica.connect c2 p1 with
   | Error m -> C.fail "a peer of protocol 5: not connected: %s" m
   | Ok l ->
     (match Replica.send l ~kind:Replica.k_replicate (Replica.replicate_msg ~name:"main" ~epochs:Replica.first_epochs 1); Replica.expect l Replica.k_replicate with
      | Error (code, msg) -> C.check (code = "version" && contains msg "past 2^31 - 1" && contains msg "protocol 5") "a peer of protocol 5 is refused the stream (%s: %s)" code msg
      | Ok _ -> C.fail "a peer of protocol 5 was sent the stream of a wide database"
      | exception (Replica.Broken m) -> C.fail "a peer of protocol 5: %s" m);
     Replica.close_link l);
  Replica.version_override := None;
  C.check (contains (read (dir // "srv1/serve.log")) "speaks peer protocol 5, which cannot hold them") "the primary's log says why";
  Client.close w;
  ignore (run [ "stop"; "--config"; cfg2 ]);
  ignore (Serve.wait pid2);
  ignore (run [ "stop"; "--config"; cfg1 ]);
  ignore (Serve.wait pid1)

let () =
  List.iter (fun sg -> Sys.set_signal sg (Sys.Signal_handle (fun _ -> exit 3))) [ Sys.sigterm; Sys.sigint; Sys.sighup ];
  let dir = match Sys.argv with [| _; d |] -> d | _ -> prerr_endline "server_wide.exe DIR"; exit 2 in
  C.rmrf dir;
  Unix.mkdir dir 0o700;
  (try main dir with e -> C.fail "%s" (Printexc.to_string e));
  if !C.failures = 0 then C.rmrf dir;
  C.finish "server_wide"
