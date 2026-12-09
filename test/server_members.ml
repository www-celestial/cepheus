(* A Raft cluster's members changed while it runs (server/cluster.ml: one server at a time, Ongaro's thesis 4.1, the
   learners of etcd) and reads at its followers (ReadIndex, thesis 6.4), on real servers on this machine, over mutual
   TLS on loopback, each with its own data directory and ports:

   - a single server grown into a cluster without a stop: cepheus cluster init on it while a program writes (it stops
     cleanly and starts again as the leader of a cluster of one, every database kept); srv2 and srv3 made ready by
     cepheus cluster join (their cluster.toml names themselves only), then added by cepheus cluster add under the
     program's writes: each a learner that takes a copy of the databases, then a voter once it caught up;
   - reads at a follower (Client ~read:Follower): each one sees the write committed just before it at the leader, and
     the connection stays at the follower;
   - kill -9 of the leader while srv4 is being added, then its start again: the change is done or not (every member
     says the same), no two leaders in one term; srv4 a voter after (added again when it was not);
   - the leader removed (it hands its leadership over), then a follower: the members left elect, the program goes on
     writing, every write it was told is on every member left; the removed ones say so;
   - the hold-back of a wide database (thing numbers past 2^31 - 1) from a member of an older peer protocol: two real
     servers and a third that this test plays, speaking protocol 5; with [cluster] lease = false (each read at the
     leader confirmed by ReadIndex). Before the widening it is sent entries; after cepheus widen on both databases, no
     entry while the writes commit, and the leader's log says why; a change of the members is refused meanwhile.

     server_members.exe DIR [wide]   (wide: the hold-back alone) *)

open Cepheus
open Cepheus_server
module C = Check

let bin = Filename.concat (Filename.dirname (Filename.dirname Sys.executable_name)) "bin/main.exe"
let ( // ) = Filename.concat
let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)
let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error _ -> ""

let contains hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  go 0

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

let cluster_id ca =
  let l = List.find (fun l -> String.length l > 5 && String.sub l 0 5 = "id = ") (String.split_on_char '\n' (read (ca // "cluster.toml"))) in
  let l = String.trim l in
  String.sub l 6 (String.length l - 7)

let names = [| "srv1"; "srv2"; "srv3"; "srv4" |]

let main ~wide_only dir =
  Random.self_init ();
  let log = dir // "cli.log" in
  let run args = Sys.command (String.concat " " (List.map Filename.quote (bin :: args)) ^ " >> " ^ Filename.quote log ^ " 2>&1") in
  let ca = dir // "ca" in
  C.check (run [ "cluster"; "init"; "grow"; "--dir"; ca ] = 0) "cluster init grow --dir";
  Array.iter (fun n -> if n <> "srv1" then C.check (run [ "cluster"; "cert"; n; "--dir"; ca ] = 0) "cluster cert %s" n) names;
  let id = cluster_id ca in
  let base = 20000 + (Unix.getpid () mod 14000) in
  let peer_port k = base + k and client_port k = base + 10 + k in
  let address k = Printf.sprintf "127.0.0.1:%d" (peer_port k) in
  (* each server's cluster.toml names itself alone: the members come from the cluster (DATA/raft/members) *)
  let config ?(name = "grow") ?(extra = "") ?(peers = []) d me k =
    Unix.mkdir d 0o700;
    Unix.mkdir (d // "run") 0o700;
    let peers = if peers = [] then [ me, k ] else peers in
    let f = d // "cluster.toml" in
    write_file f
      (Printf.sprintf
         "[cluster]\nname = %S\nid = %S\nme = %S\n%s%s[clients]\nlisten = \"127.0.0.1:%d\"\nsocket = \"run\"\ndomains = 1\n\
          [tls]\nca = \"%s/ca.pem\"\ncert = \"%s/%s.pem\"\nkey = \"%s/%s.key\"\n[storage]\ndata = \"data\"\ncache = \"64M\"\n\
          [[database]]\nname = \"main\"\n"
         name id me extra
         (String.concat ""
            (List.map (fun (n, k) -> Printf.sprintf "[[peer]]\nname = %S\naddress = \"127.0.0.1:%d\"\nclients = \"127.0.0.1:%d\"\n" n (peer_port k) (client_port k)) peers))
         (client_port k) ca ca me ca me);
    f
  in
  let cfgs = Array.mapi (fun k n -> config (dir // n) n k) names in
  let wtext, whash = Tokens.generate () and atext, ahash = Tokens.generate () in
  let toks =
    Tokens.with_tokens Tokens.empty
      [ { Tokens.name = "w"; hash = whash; databases = [ "main", Tokens.Write ]; admin = false };
        { Tokens.name = "a"; hash = ahash; databases = []; admin = true } ]
  in
  Array.iter (fun c -> Tokens.save (Filename.dirname c // "tokens.toml") toks) cfgs;
  Unix.putenv "CEPHEUS_TOKEN" atext;
  Unix.putenv "OCAMLRUNPARAM" "o=60";
  let sock k = dir // names.(k) // "run" // (".s.cepheus." ^ string_of_int (client_port k)) in
  let tcp k = Client.Tcp ("127.0.0.1", client_port k) in
  let ca_pem = ca // "ca.pem" in
  let status k =
    match Client.connect (Client.Unix_socket (sock k)) atext with
    | Error _ -> []
    | Ok c -> Fun.protect ~finally:(fun () -> Client.close c) (fun () -> match Client.status c with Ok l -> l | Error _ -> [])
  in
  let stat k key = match List.assoc_opt key (status k) with Some v -> v | None -> "" in
  let pids = Array.make 4 0 in
  let start k = pids.(k) <- Serve.start bin cfgs.(k); wait_socket (sock k) in
  let up = Array.make 4 false in
  let leader () =
    match List.filter (fun k -> up.(k) && stat k "raft.role" = "leader" && stat k "raft.ready" = "true") [ 0; 1; 2; 3 ] with
    | [ k ] -> Some k
    | _ -> None
  in
  let await_leader what =
    let got = ref None in
    ignore (wait_for what (fun () -> got := leader (); !got <> None));
    match !got with Some k -> k | None -> failwith ("no leader: " ^ what)
  in
  if not wide_only then begin
  (* ---- a single server that a program writes to ---- *)
  start 0;
  up.(0) <- true;
  let stop_writing = Atomic.make false and told = ref [] and tm = Mutex.create () and errors = ref [] and n = Atomic.make 0 in
  let ready = Atomic.make false in
  let writer =
    Thread.create
      (fun () ->
        match Client.connect ~ca:ca_pem ~also:(List.map tcp [ 1; 2; 3 ]) (tcp 0) wtext with
        | Error m -> errors := ("connect: " ^ m) :: !errors
        | Ok c ->
          let db, p = match Client.declare c "main" [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith "declare" in
          Atomic.set ready true;
          while not (Atomic.get stop_writing) do
            let v = Atomic.fetch_and_add n 1 + 1 in
            (match Client.write c db [ Resolve.Add (-1, p, Int v) ] with
             | Ok r -> Mutex.protect tm (fun () -> told := (v, List.assoc (-1) r.things) :: !told)
             | Error e -> Mutex.protect tm (fun () -> errors := Printf.sprintf "write %d: %s %s" v e.code e.message :: !errors));
            Thread.delay 0.01
          done;
          Client.close c)
      ()
  in
  ignore (wait_for "the program writes" (fun () -> Atomic.get ready && List.length !told >= 20));
  let told_now () = Mutex.protect tm (fun () -> List.length !told) in
  (* ---- grown into a cluster of one, then three ---- *)
  C.check (run [ "cluster"; "join"; "--config"; cfgs.(0) ] <> 0) "cluster join is refused on a server that runs";
  let before = told_now () in
  C.check (run [ "cluster"; "init"; "--config"; cfgs.(0) ] = 0) "cepheus cluster init on the running single server";
  C.check (Sys.file_exists (dir // "srv1/data/raft/members")) "its members are in DATA/raft/members";
  C.check (stat 0 "raft.role" = "leader" && stat 0 "raft.members" = "srv1") "srv1 leads a cluster of one (%s)" (stat 0 "raft.members");
  ignore (wait_for "the program writes through the restart" (fun () -> told_now () > before + 20));
  let add k =
    C.check (run [ "cluster"; "join"; "--config"; cfgs.(k) ] = 0) "cluster join %s" names.(k);
    start k;
    up.(k) <- true;
    C.check (stat k "raft.members" = "") "%s waits to be added (no member yet)" names.(k);
    let l = await_leader "a leader" in
    let before = told_now () in
    C.check (run [ "cluster"; "add"; address k; "--wait"; "120"; "--config"; cfgs.(l) ] = 0) "cluster add %s, a voter once it caught up" names.(k);
    C.check (told_now () > before) "the program wrote meanwhile (%d writes)" (told_now () - before)
  in
  add 1;
  add 2;
  let members_are k s = stat k "raft.members" = s in
  ignore (wait_for "the three agree on their members" (fun () -> List.for_all (fun k -> members_are k "srv1, srv2, srv3") [ 0; 1; 2 ]));
  (* the members' view, from any of them *)
  (match Client.connect (Client.Unix_socket (sock 1)) atext with
   | Error m -> C.fail "connect srv2: %s" m
   | Ok c ->
     (match Client.cluster_status c with
      | Ok l ->
        C.check (List.for_all (fun n -> match List.assoc_opt ("member." ^ n) l with Some v -> String.starts_with ~prefix:"voter" v | None -> false) [ "srv1"; "srv2"; "srv3" ])
          "cluster status: three voters"
      | Error e -> C.fail "cluster status: %s %s" e.code e.message);
     Client.close c);
  (* ---- reads at a follower ---- *)
  let l = await_leader "a leader" in
  let f = (l + 1) mod 3 in
  (match Client.connect ~ca:ca_pem (tcp l) wtext, Client.connect ~ca:ca_pem ~read:Client.Follower (tcp f) wtext with
   | Ok w, Ok r ->
     let db, p = match Client.declare w "main" [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith "declare" in
     let rdb = match Client.open_db ~local:false r "main" with Ok d -> d | Error e -> failwith e.message in
     let seen = ref 0 in
     for i = 1 to 50 do
       match Client.write w db [ Resolve.Add (-1, p, Int (1_000_000 + i)) ] with
       | Ok rc -> (
         let e = List.assoc (-1) rc.things in
         match Client.get r rdb e with
         | Ok (g, [ (q, Value.Int v) ]) when q = p && v = 1_000_000 + i && g >= rc.group -> incr seen
         | Ok _ -> C.fail "the follower's read %d does not see the write just committed" i
         | Error e -> C.fail "the follower's read %d: %s %s" i e.code e.message)
       | Error e -> C.fail "a write at the leader: %s %s" e.code e.message
     done;
     C.check (!seen = 50) "reads at the follower %s see each write committed before them (%d of 50)" names.(f) !seen;
     C.check (r.address = tcp f) "the follower served them (the connection stayed there)";
     Client.close w;
     Client.close r
   | _ -> C.fail "connections for the follower's reads");
  (* ---- kill -9 of the leader while srv4 is added ---- *)
  C.check (run [ "cluster"; "join"; "--config"; cfgs.(3) ] = 0) "cluster join srv4";
  start 3;
  up.(3) <- true;
  let l = await_leader "a leader" in
  let outcome = ref "not answered" in
  let ac = match Client.connect (Client.Unix_socket (sock l)) atext with Ok c -> c | Error m -> failwith m in
  let adder =
    Thread.create
      (fun () -> outcome := match Client.cluster_add ac (address 3) with Ok _ -> "committed" | Error e -> e.code ^ ": " ^ e.message)
      ()
  in
  (* within the change: the leader reaches srv4 (TLS), proposes, commits *)
  Thread.delay (0.005 +. Random.float 0.03);
  Unix.kill pids.(l) Sys.sigkill;
  ignore (Serve.wait pids.(l));
  up.(l) <- false;
  Thread.join adder;
  Client.close ac;
  (* no two leaders in a term, while the others elect and the killed one starts again *)
  let leaders = Hashtbl.create 8 and sampling = Atomic.make true in
  let sampler =
    Thread.create
      (fun () ->
        while Atomic.get sampling do
          List.iter
            (fun k ->
              let s = status k in
              if List.assoc_opt "raft.role" s = Some "leader" then
                match int_of_string_opt (Option.value (List.assoc_opt "raft.term" s) ~default:"") with
                | Some term -> (
                  match Hashtbl.find_opt leaders term with
                  | Some k' when k' <> k -> C.fail "two leaders in term %d: %s and %s" term names.(k') names.(k)
                  | _ -> Hashtbl.replace leaders term k)
                | None -> ())
            [ 0; 1; 2; 3 ];
          Thread.delay 0.02
        done)
      ()
  in
  let l2 = await_leader "a new leader after the kill" in
  start l;
  up.(l) <- true;
  let agreed = ref "" in
  ignore
    (wait_for ~limit:90. "the members agree after the kill" (fun () ->
         let views = List.map (fun k -> stat k "raft.members") [ 0; 1; 2 ] in
         match views with
         | v :: rest when v <> "" && List.for_all (( = ) v) rest && (v = "srv1, srv2, srv3" || String.starts_with ~prefix:"srv1, srv2, srv3, srv4" v) ->
           agreed := v;
           true
         | _ -> false));
  Atomic.set sampling false;
  Thread.join sampler;
  C.check (Hashtbl.length leaders > 0) "the leaders seen after the kill: %d terms, one leader each" (Hashtbl.length leaders);
  let done_ = !agreed <> "srv1, srv2, srv3" in
  C.check true "the add under the kill (%s, the client: %s): %s" names.(l) !outcome (if done_ then "done" else "not done");
  ignore l2;
  if not done_ then begin
    let l = await_leader "a leader" in
    C.check (run [ "cluster"; "add"; address 3; "--wait"; "120"; "--config"; cfgs.(l) ] = 0) "srv4 added again"
  end;
  ignore
    (wait_for ~limit:120. "srv4 a voter, the four agreeing" (fun () ->
         List.for_all (fun k -> members_are k "srv1, srv2, srv3, srv4") [ 0; 1; 2; 3 ]));
  C.check true "srv4 is a voter: %s" (stat 3 "raft.members");
  (* ---- the leader removed, then a follower ---- *)
  let l = await_leader "a leader" in
  let before = told_now () in
  C.check (run [ "cluster"; "remove"; names.(l); "--config"; cfgs.(l) ] = 0) "cluster remove %s, the leader" names.(l);
  let left = List.filter (( <> ) l) [ 0; 1; 2; 3 ] in
  let expect = String.concat ", " (List.map (fun k -> names.(k)) left) in
  ignore (wait_for "the leader removed: the others elect" (fun () -> match leader () with Some k -> k <> l | None -> false));
  ignore (wait_for "the removed leader says so" (fun () -> stat l "raft.removed" <> ""));
  ignore (wait_for "the members left agree" (fun () -> List.for_all (fun k -> members_are k expect) left));
  ignore (wait_for "the program writes on" (fun () -> told_now () > before + 20));
  ignore (Sys.command (Printf.sprintf "%s stop --config %s >> %s 2>&1" (Filename.quote bin) (Filename.quote cfgs.(l)) (Filename.quote log)));
  ignore (Serve.wait pids.(l));
  up.(l) <- false;
  let l2 = await_leader "a leader" in
  let fo = List.find (fun k -> k <> l2) left in
  C.check (run [ "cluster"; "remove"; names.(fo); "--config"; cfgs.(l2) ] = 0) "cluster remove %s, a follower" names.(fo);
  let left = List.filter (( <> ) fo) left in
  let expect = String.concat ", " (List.map (fun k -> names.(k)) left) in
  ignore (wait_for "the members left agree" (fun () -> List.for_all (fun k -> members_are k expect) left));
  ignore (wait_for "the removed follower says so" (fun () -> stat fo "raft.removed" <> ""));
  let before = told_now () in
  ignore (wait_for "the program writes on" (fun () -> told_now () > before + 20));
  Atomic.set stop_writing true;
  Thread.join writer;
  (* the grow, the kill -9 and the removals cost the program time, never a write: each one it sent was told Ok *)
  C.check (!errors = []) "the program's writes all answered Ok (%d errors%s)" (List.length !errors)
    (match List.rev !errors with m :: _ -> ", the first: " ^ m | [] -> "");
  (* every write the program was told is on each member left, read there *)
  let told = Mutex.protect tm (fun () -> !told) in
  List.iter
    (fun k ->
      match Client.connect ~ca:ca_pem ~read:Client.Follower (tcp k) wtext with
      | Error m -> C.fail "connect %s: %s" names.(k) m
      | Ok r ->
        let rdb = match Client.open_db ~local:false r "main" with Ok d -> d | Error e -> failwith e.message in
        let missing = List.filter (fun (v, e) -> match Client.get r rdb e with Ok (_, [ (_, Value.Int x) ]) -> x <> v | _ -> true) told in
        C.check (missing = []) "%s holds every write the program was told (%d; %d missing)" names.(k) (List.length told) (List.length missing);
        Client.close r)
    left;
  Array.iteri
    (fun k c ->
      if up.(k) then begin
        ignore (Sys.command (Printf.sprintf "%s stop --config %s >> %s 2>&1" (Filename.quote bin) (Filename.quote c) (Filename.quote log)));
        ignore (Serve.wait pids.(k));
        up.(k) <- false
      end)
    cfgs
  end;
  (* ---- the hold-back of a wide database from a member of peer protocol 5 ---- *)
  let wd = dir // "wide" in
  Unix.mkdir wd 0o700;
  let wpeers = [ "srv1", 20; "srv2", 21; "srv3", 22 ] in
  let wcfg = Array.of_list (List.map (fun (n, k) -> config ~name:"wide" ~extra:"lease = false\n" ~peers:wpeers (wd // n) n k) wpeers) in
  Array.iter (fun c -> Tokens.save (Filename.dirname c // "tokens.toml") toks) wcfg;
  let wsock k = wd // names.(k) // "run" // (".s.cepheus." ^ string_of_int (client_port (20 + k))) in
  (* srv3 is this test, speaking peer protocol 5: it counts the Appends it is sent, with entries and without *)
  let with_entries = Atomic.make 0 and empty = Atomic.make 0 and pv = Atomic.make 0 in
  let c3 = match Config.load wcfg.(2) with Ok c -> c | Error m -> failwith m in
  let t3 = Option.get c3.tls in
  let ctx = match Tls.server_ctx ~ca:t3.ca ~cert:t3.cert ~key:t3.key ~verify_peer:true with Ok x -> x | Error m -> failwith m in
  let rep = Replica.create c3 Replica.Primary [||] in
  (* its answers go on a stream of its own to the server (Raft's streams are one way): a State to an Ask, so that the
     two real servers of a new cluster end their fresh rule (every other member answered) *)
  let links = Hashtbl.create 2 and lm = Mutex.create () in
  let answer name m =
    Mutex.protect lm (fun () ->
        let link =
          match Hashtbl.find_opt links name with
          | Some l -> Some l
          | None -> (
            match List.find_opt (fun (p : Config.peer) -> p.pname = name) c3.peers with
            | None -> None
            | Some p -> (
              match Replica.connect c3 p with
              | Error _ -> None
              | Ok l -> (
                match Replica.send l ~kind:Replica.k_raft (Buffer.create 1); Replica.expect l Replica.k_raft with
                | Ok _ -> Hashtbl.replace links name l; Some l
                | Error _ | (exception Replica.Broken _) -> Replica.close_link l; None)))
        in
        Option.iter
          (fun l ->
            let b = Buffer.create 64 in
            Cluster.put_msg b m [||];
            try Replica.send l ~kind:Replica.k_msg b with Replica.Broken _ -> Replica.close_link l; Hashtbl.remove links name)
          link)
  in
  rep.on_raft <-
    Some
      (fun name l _ ->
        Atomic.set pv l.Replica.pv;
        Replica.send l ~kind:Replica.k_raft (Buffer.create 1);
        Unix.setsockopt_float l.fd Unix.SO_RCVTIMEO 0.;
        try
          while true do
            match Replica.next_frame l with
            | k, _, r when k = Replica.k_msg -> (
              match Cluster.get_msg r with
              | Raft.Append x, _ -> Atomic.incr (if Array.length x.terms > 0 then with_entries else empty)
              | Raft.Ask, _ -> answer name (Raft.State { term = 0; last_index = 0; fresh = true })
              | _ -> ())
            | _ -> raise (Replica.Broken "not a Raft message")
          done
        with Replica.Broken _ | Codec.Short -> ());
  Replica.version_override := Some 5;
  let ls = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt ls Unix.SO_REUSEADDR true;
  Unix.bind ls (Unix.ADDR_INET (Unix.inet_addr_loopback, peer_port 22));
  Unix.listen ls 16;
  let listener = Thread.create (Replica.peer_listener rep ctx ls) () in
  let wpids = Array.make 2 0 in
  let wstart k = wpids.(k) <- Serve.start bin wcfg.(k); wait_socket (wsock k) in
  let wstat k key = match Client.connect (Client.Unix_socket (wsock k)) atext with
    | Error _ -> ""
    | Ok c -> Fun.protect ~finally:(fun () -> Client.close c) (fun () -> match Client.status c with Ok l -> Option.value (List.assoc_opt key l) ~default:"" | Error _ -> "")
  in
  let wleader () =
    let got = ref (-1) in
    ignore (wait_for "a leader of the two" (fun () -> got := (match List.filter (fun k -> wstat k "raft.role" = "leader" && wstat k "raft.ready" = "true") [ 0; 1 ] with [ k ] -> k | _ -> -1); !got >= 0));
    !got
  in
  let writes k count =
    match Client.connect ~ca:ca_pem (Client.Tcp ("127.0.0.1", client_port (20 + k))) wtext with
    | Error m -> C.fail "connect: %s" m; 0
    | Ok c ->
      let db, p = match Client.declare c "main" [ prop "k" Tint ] with Ok (db, [ p ]) -> db, p | _ -> failwith "declare" in
      let ok = ref 0 in
      for i = 1 to count do
        match Client.write c db [ Resolve.Add (-1, p, Int i) ] with
        | Ok r -> (match Client.get c db (List.assoc (-1) r.things) with Ok (_, [ (_, Value.Int x) ]) when x = i -> incr ok | _ -> ())
        | Error e -> C.fail "a write: %s %s" e.code e.message
      done;
      Client.close c;
      !ok
  in
  wstart 0;
  wstart 1;
  let wl = wleader () in
  C.check (writes wl 20 = 20) "two of three commit, read back at the leader without a lease (ReadIndex)";
  ignore (wait_for "the third member is sent entries" (fun () -> Atomic.get with_entries > 0));
  C.check (Atomic.get pv = 5) "the leader speaks peer protocol 5 to it (%d)" (Atomic.get pv);
  Array.iteri (fun k c -> ignore (run [ "stop"; "--config"; c ]); ignore (Serve.wait wpids.(k))) [| wcfg.(0); wcfg.(1) |];
  C.check (List.for_all (fun k -> run [ "widen"; wd // names.(k) // "data" // "main" ] = 0) [ 0; 1 ]) "cepheus widen on both databases";
  Atomic.set with_entries 0;
  Atomic.set empty 0;
  Atomic.set pv 0;
  wstart 0;
  wstart 1;
  let wl = wleader () in
  (* the new leader's stream to the third member opened (each Append it would send carries entries: none goes) *)
  ignore (wait_for "the leader reaches the third member again" (fun () -> Atomic.get pv = 5));
  C.check (writes wl 20 = 20) "wide: the writes commit on the two";
  Thread.delay 1.;
  C.check (Atomic.get with_entries = 0) "wide: the member of protocol 5 is sent no entry (%d Appends with entries, %d without)" (Atomic.get with_entries) (Atomic.get empty);
  C.check (contains (read (wd // names.(wl) // "serve.log")) "is sent no entry") "the leader's log says why";
  (* a change of the members while one speaks protocol 5 is refused: that server would stop at the change's entry *)
  (match Client.connect (Client.Unix_socket (wsock wl)) atext with
   | Error m -> C.fail "connect: %s" m
   | Ok c ->
     (match Client.cluster_remove c names.(1 - wl) with
      | Error e -> C.check (e.code = "version") "a change while a member speaks protocol 5: refused (%s: %s)" e.code e.message
      | Ok _ -> C.fail "a change of the members was made while a member speaks protocol 5");
     Client.close c);
  Array.iteri (fun k c -> ignore (run [ "stop"; "--config"; c ]); ignore (Serve.wait wpids.(k))) [| wcfg.(0); wcfg.(1) |];
  Mutex.protect lm (fun () -> Hashtbl.iter (fun _ l -> Replica.close_link l) links);
  Unix.shutdown ls Unix.SHUTDOWN_ALL;
  Unix.close ls;
  ignore listener;
  Replica.version_override := None

let () =
  List.iter (fun sg -> Sys.set_signal sg (Sys.Signal_handle (fun _ -> exit 3))) [ Sys.sigterm; Sys.sigint; Sys.sighup ];
  let dir, wide_only = match Sys.argv with [| _; d |] -> d, false | [| _; d; "wide" |] -> d, true | _ -> prerr_endline "server_members.exe DIR [wide]"; exit 2 in
  C.rmrf dir;
  Unix.mkdir dir 0o700;
  (try main ~wide_only dir with e -> C.fail "%s" (Printexc.to_string e));
  if !C.failures = 0 then C.rmrf dir;
  C.finish "server_members"
