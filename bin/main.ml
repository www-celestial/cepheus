(* The cepheus command.

     cepheus serve --config FILE                  run the server of FILE (cluster.toml) until SIGTERM or SIGINT
     cepheus stop --config FILE                   stop it (SIGTERM to the pid its data directory's lock names) and wait
     cepheus status [--format text|prometheus] --config FILE
                                                  what it holds and does (an admin token in CEPHEUS_TOKEN): key: value
                                                  lines, or Prometheus's text format (server/prometheus.ml)
     cepheus token add NAME [--database DB=read|write|read:KIND,...;add:KIND,...]... [--admin] --config FILE
                                                  a new token, printed once; its hash goes to tokens.toml
     cepheus token list --config FILE             the tokens' names and rights (never the tokens)
     cepheus token remove NAME --config FILE      a token removed: its connections are refused at their next request
     cepheus cluster init NAME --dir DIR [--host H]...
                                                  a new cluster: its CA (DIR/ca.pem, DIR/ca.key: keep the key offline),
                                                  the certificate of its first peer srv1 (DIR/srv1.pem, .key) for the
                                                  hosts H (default 127.0.0.1 and localhost), DIR/cluster.toml
     cepheus cluster cert NAME --dir DIR [--host H]...
                                                  a certificate of the cluster's CA for NAME and its hosts
     cepheus cluster init --config FILE           the running single server grows into a Raft cluster of one (it
                                                  stops cleanly and starts again as its leader; an admin token in
                                                  CEPHEUS_TOKEN)
     cepheus cluster join --config FILE           this server (stopped, no database yet) waits to join a Raft cluster
                                                  at its next start (cepheus cluster add on the leader)
     cepheus cluster add HOST:PORT [--wait S] --config FILE
                                                  the server at that peer address joins as a learner, then a voter
                                                  once it caught up (waits for it, S seconds at most, 0: not)
     cepheus cluster remove NAME --config FILE    member NAME leaves the cluster (the leader too)
     cepheus cluster status --config FILE         the members, their roles and addresses, the change under way
     cepheus replicate PEER --config FILE         this server (stopped) becomes a replica of PEER at its next start
     cepheus promote [--force] --config FILE      the running replica becomes a primary (an admin token in
                                                  CEPHEUS_TOKEN); --force without its primary's handover
     cepheus db add NAME [--memory] --config FILE a database added to the running server (an admin token in
                                                  CEPHEUS_TOKEN), on the disk or held in memory only
     cepheus db drop NAME [--force] --config FILE a database dropped from the running server, its files removed;
                                                  refused while other connections have it open, unless --force
     cepheus db list --config FILE                the databases the running server holds
     cepheus load DIR FILE... [options]           RDF files (N-Triples, N-Quads, Turtle, TriG, RDF/XML, JSON-LD) into
                                                  a database's directory, streaming, resumable (bin/rdf_cmd.ml)
     cepheus dump DIR [--format F] [--derived]    a database's RDF out
     cepheus sparql DIR QUERY | --update U        a SPARQL 1.1 query or update on a database's directory
                                                  (sparql/plugin/sparql_cmd.ml)
     cepheus verify DIR                           a database's files checked, nothing changed; each damage named
     cepheus widen DIR                            a database no server holds switched to the wide thing numbers
                                                  (past 2^31 - 1) ahead of the need; a binary from before then
                                                  refuses it
     cepheus backup --config FILE DEST            every database of FILE's server copied while it serves, into
                                                  DEST/DATE, checked
     cepheus restore SRC DIR [--to-group N | --to-time T] [--replace]
                                                  a backup restored into DIR, up to a group or a time
   verify, backup and restore: server/ops.ml; their exit status: 0 done, 1 damage found, 2 refused or failed *)

open Cepheus_server

let die fmt = Printf.ksprintf (fun m -> prerr_endline ("cepheus: " ^ m); exit 1) fmt

let usage () =
  prerr_string
    "usage: cepheus serve|stop --config FILE\n\
    \       cepheus status [--format text|prometheus] --config FILE\n\
    \       cepheus token add NAME [--database DB=read|write|read:KIND,...;add:KIND,...]... [--admin] --config FILE\n\
    \       cepheus token list|remove [NAME] --config FILE\n\
    \       cepheus cluster init|cert NAME --dir DIR [--host H]...\n\
    \       cepheus cluster init|join|status | cluster add HOST:PORT [--wait S] | cluster remove NAME --config FILE\n\
    \       cepheus replicate PEER --config FILE\n\
    \       cepheus promote [--force] --config FILE\n\
    \       cepheus db add NAME [--memory] | db drop NAME [--force] | db list --config FILE\n\
    \       cepheus import|export DB ... --config FILE (cepheus import --help)\n\
    \       cepheus load DIR FILE... | cepheus dump DIR (RDF: cepheus load --help)\n\
    \       cepheus sparql DIR QUERY | cepheus sparql DIR --update UPDATE (cepheus sparql --help)\n\
    \       cepheus erase DIR THING KIND [--why TEXT] | cepheus compact DIR (cepheus erase --help)\n\
    \       cepheus widen DIR\n\
    \       cepheus migrate DIR rename|retype|drop|alter ... (cepheus migrate --help)\n\
    \       cepheus verify DIR\n\
    \       cepheus backup --config FILE DEST\n\
    \       cepheus restore SRC DIR [--to-group N | --to-time T] [--replace]\n\
    \       cepheus verify|backup|restore --help\n";
  exit 2

let hosts = ref []
let wait = ref 3600.
let force = ref false
let memory = ref false
let details = ref false
let format = ref "text"

(* --config FILE, --database X (repeated), --admin, --dir DIR, --host H (repeated); the rest positional *)
let parse args =
  let config = ref None and dbs = ref [] and admin = ref false and dir = ref None and pos = ref [] in
  let rec go = function
    | "--host" :: h :: r -> hosts := h :: !hosts; go r
    | "--wait" :: w :: r -> (match float_of_string_opt w with Some x when x >= 0. -> wait := x | _ -> die "--wait S: seconds, 0 or more"); go r
    | "--config" :: f :: r -> config := Some f; go r
    | "--database" :: d :: r -> dbs := d :: !dbs; go r
    | "--admin" :: r -> admin := true; go r
    | "--force" :: r -> force := true; go r
    | "--memory" :: r -> memory := true; go r
    | "--details" :: r -> details := true; go r
    | "--format" :: f :: r -> format := f; go r
    | "--dir" :: d :: r -> dir := Some d; go r
    | x :: _ when String.length x > 1 && x.[0] = '-' -> die "unknown option %s" x
    | x :: r -> pos := x :: !pos; go r
    | [] -> ()
  in
  go args;
  !config, List.rev !dbs, !admin, !dir, List.rev !pos

let config_of = function
  | None -> die "--config FILE is needed"
  | Some f -> ( match Config.load f with Ok c -> c | Error m -> die "%s" m)

let serve cfg =
  match Net.serve cfg with
  | Ok () when Atomic.get Cluster.restart ->
    (* a copy of the databases is committed (a Raft cluster's catch-up): the same command again, in this process, which
       installs it before its databases open *)
    flush_all ();
    Unix.execv Sys.executable_name Sys.argv
  | Ok () -> exit 0
  | Error m -> die "%s" m

let lock_pid cfg =
  let path = Filename.concat cfg.Config.data "cepheus.lock" in
  match In_channel.with_open_bin path In_channel.input_all with
  | s -> int_of_string_opt (String.trim s)
  | exception Sys_error _ -> None

let held cfg =
  let path = Filename.concat cfg.Config.data "cepheus.lock" in
  match Unix.openfile path [ Unix.O_RDWR; Unix.O_CLOEXEC ] 0 with
  | exception Unix.Unix_error _ -> false
  | fd ->
    let h = match Unix.lockf fd Unix.F_TEST 0 with () -> false | exception Unix.Unix_error _ -> true in
    Unix.close fd;
    h

let stop cfg =
  if not (held cfg) then die "no server runs on %s" cfg.Config.data;
  match lock_pid cfg with
  | None -> die "the lock of %s names no process" cfg.Config.data
  | Some pid ->
    (try Unix.kill pid Sys.sigterm with Unix.Unix_error (e, _, _) -> die "process %d: %s" pid (Unix.error_message e));
    let t0 = Unix.gettimeofday () in
    while held cfg do
      if Unix.gettimeofday () -. t0 > 120. then die "process %d still runs after 120 s" pid;
      Unix.sleepf 0.02
    done;
    Printf.printf "stopped (process %d, %.0f ms)\n" pid ((Unix.gettimeofday () -. t0) *. 1e3)

let client_address cfg =
  match Config.socket_path cfg, cfg.Config.listen with
  | Some p, _ -> Client.Unix_socket p
  | None, Some (h, p) -> Client.Tcp (h, p)
  | None, None -> die "the configuration names no socket and no listen address"

let status cfg =
  if not (List.mem !format [ "text"; "prometheus" ]) then die "--format %s: text or prometheus" !format;
  let token = match Sys.getenv_opt "CEPHEUS_TOKEN" with Some t -> t | None -> die "CEPHEUS_TOKEN must hold an admin token" in
  match Client.connect ~program:"cepheus status" (client_address cfg) token with
  | Error m -> die "%s" m
  | Ok c -> (
    match Client.status c with
    | Ok l when !format = "prometheus" -> print_string (Prometheus.of_status l)
    | Ok l -> List.iter (fun (k, v) -> Printf.printf "%s: %s\n" k v) l
    | Error e -> die "%s: %s" e.code e.message)

(* the replica that runs on FILE's data becomes a primary *)
let promote cfg =
  let token = match Sys.getenv_opt "CEPHEUS_TOKEN" with Some t -> t | None -> die "CEPHEUS_TOKEN must hold an admin token" in
  match Client.connect ~program:"cepheus promote" (client_address cfg) token with
  | Error m -> die "%s" m
  | Ok c -> (
    match Client.admin c (if !force then "promote --force" else "promote") with
    | Ok l -> List.iter (fun (k, v) -> Printf.printf "%s: %s\n" k v) l
    | Error e -> die "%s: %s" e.code e.message)

(* cepheus db add|drop|list: a database added to or dropped from the running server (Net, "the databases added and
   dropped while the server runs"); a Raft cluster's member sends the operation on to its leader *)
let db cfg what =
  let token = match Sys.getenv_opt "CEPHEUS_TOKEN" with Some t -> t | None -> die "CEPHEUS_TOKEN must hold an admin token" in
  match Client.connect ~program:"cepheus db" (client_address cfg) token with
  | Error m -> die "%s" m
  | Ok c -> (
    let r =
      match what with
      | [ "add"; name ] -> Client.add_database ~memory:!memory c name
      | [ "drop"; name ] -> Client.drop_database ~force:!force c name
      | [ "list" ] -> if !details then Client.database_details c else Client.databases c
      | _ -> usage ()
    in
    match r with
    | Ok l -> List.iter (fun (k, v) -> Printf.printf "%s: %s\n" k v) l
    | Error e -> die "%s: %s" e.code e.message)

(* ---- a Raft cluster's members (server/cluster.ml; an admin token in CEPHEUS_TOKEN) ---- *)

let print_lines l = List.iter (fun (k, v) -> Printf.printf "%s: %s\n" k v) l

(* a connection to FILE's server; the leader's address may be TCP: the cluster's CA, the server's own *)
let admin_connect cfg program =
  let token = match Sys.getenv_opt "CEPHEUS_TOKEN" with Some t -> t | None -> die "CEPHEUS_TOKEN must hold an admin token" in
  let ca = Option.map (fun (t : Config.tls) -> t.ca) cfg.Config.tls in
  token, ca, fun () -> Client.connect ~program ?ca ~cluster:cfg.id (client_address cfg) token

(* the member's role in the status lines ("voter, ...", "learner, ...") *)
let role_of lines name = Option.map (fun v -> List.hd (String.split_on_char ',' v)) (List.assoc_opt ("member." ^ name) lines)

let cluster cfg what =
  let ok_or_die = function Ok l -> l | Error (e : Client.error) -> die "%s: %s" e.code e.message in
  match what with
  | [ "join" ] -> (
    if held cfg then die "a server runs on %s: stop it first (cepheus stop)" cfg.data;
    match Cluster.join cfg with
    | Error m -> die "%s" m
    | Ok () ->
      let me = Option.get (Replica.peer_of cfg cfg.me) in
      Printf.printf "%s: %s waits to join a Raft cluster from its next start; start it, then on a member:\n  cepheus cluster add %s --config FILE\n"
        (Cluster.members_path cfg.data) cfg.me me.address)
  | [ "init" ] -> (
    let _, _, connect = admin_connect cfg "cepheus cluster" in
    match connect () with
    | Error m -> die "%s" m
    | Ok c ->
      print_lines (ok_or_die (Client.cluster_init c));
      Client.close c;
      (* the server stops and starts again: back once it answers as the leader of its cluster of one *)
      let t0 = Unix.gettimeofday () in
      let rec back () =
        if Unix.gettimeofday () -. t0 > 120. then die "the server did not answer as a Raft cluster's leader within 120 s: see its log";
        Unix.sleepf 0.2;
        match connect () with
        | Error _ -> back ()
        | Ok c -> (
          let r = Client.cluster_status c in
          Client.close c;
          match r with
          | Ok l when List.assoc_opt "cluster.leader" l = Some cfg.me -> print_lines l
          | _ -> back ())
      in
      back ())
  | [ "status" ] -> (
    let _, _, connect = admin_connect cfg "cepheus cluster" in
    match connect () with Error m -> die "%s" m | Ok c -> print_lines (ok_or_die (Client.cluster_status c)))
  | [ "remove"; name ] -> (
    if not (Config.valid_name name) then die "%S is not a member's name" name;
    let _, _, connect = admin_connect cfg "cepheus cluster" in
    match connect () with Error m -> die "%s" m | Ok c -> print_lines (ok_or_die (Client.cluster_remove c name)))
  | [ "add"; address ] -> (
    (match Config.host_port "HOST:PORT" address with _ -> () | exception Config.Bad m -> die "%s" m);
    let _, _, connect = admin_connect cfg "cepheus cluster" in
    match connect () with
    | Error m -> die "%s" m
    | Ok c ->
      let l = ok_or_die (Client.cluster_add c address) in
      print_lines l;
      let name = match List.assoc_opt "member" l with Some n -> n | None -> die "the leader did not name the member" in
      (* the connection is at the leader now (admin_leader): it says when the learner became a voter *)
      if !wait > 0. then begin
        let t0 = Unix.gettimeofday () in
        let rec poll last =
          if Unix.gettimeofday () -. t0 > !wait then die "%s is not a voter yet after %g s (%s): cepheus cluster status tells when it is" name !wait last;
          Unix.sleepf 0.2;
          match Client.cluster_status c with
          | Ok l when role_of l name = Some "voter" -> Printf.printf "%s: voter\n" name
          | Ok l -> poll (match List.assoc_opt ("member." ^ name) l with Some v -> v | None -> "not a member")
          | Error _ | (exception Client.Broken _) -> (
            (* a new leader meanwhile: the status from FILE's server *)
            Client.close c;
            match connect () with
            | Ok c' -> (
              let r = Client.cluster_status c' in
              Client.close c';
              match r with
              | Ok l when role_of l name = Some "voter" -> Printf.printf "%s: voter\n" name
              | _ -> poll last)
            | Error _ -> poll last)
        in
        poll "a learner"
      end)
  | _ -> usage ()

(* FILE's server, stopped, becomes a replica of PEER: at its next start it copies and follows PEER's databases. Its
   databases, if it has some, must be a prefix of PEER's (checked at each connection: never merged) *)
let replicate cfg peer =
  if Cluster.is_raft cfg then
    die "%s declares %d peers: a Raft cluster elects its leader; replicate is for a primary and its replica (2 peers)" cfg.Config.file (List.length cfg.peers);
  if peer = cfg.Config.me then die "%s is this server (me)" peer;
  if Replica.peer_of cfg peer = None then die "%s declares no [[peer]] %s" cfg.file peer;
  if held cfg then die "a server runs on %s: stop it first (cepheus stop)" cfg.data;
  (try Unix.mkdir cfg.data 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  match Replica.read_role cfg.data with
  | Error m -> die "%s" m
  | Ok role ->
    (try Replica.apply_promoted role ~dir_of:(Config.database_dir cfg) with Cepheus.Journal.Damaged m -> die "%s" m);
    Replica.write_role cfg.data (Replica.Replica_of peer);
    Printf.printf "%s: a replica of %s from its next start\n" (Replica.role_path cfg.data) peer

let tokens_of cfg =
  let f = Config.tokens_path cfg in
  match Tokens.load f with Ok t -> f, t | Error m -> die "%s" m

let token_add cfg name dbs admin =
  if not (Config.valid_name name) then die "a token's name: lower-case letters, digits, '_' and '-', at most 64";
  let file, t = tokens_of cfg in
  if List.exists (fun (k : Tokens.token) -> k.name = name) t.tokens then die "a token named %s exists: remove it first" name;
  let databases =
    List.map
      (fun d ->
        match String.split_on_char '=' d with
        | [ db; r ] -> (match Tokens.right_of_name r with Some r -> db, r | None -> die "--database %s: DB=read, DB=write or DB=read:KIND,KIND;add:KIND" d)
        | _ -> die "--database %s: DB=read, DB=write or DB=read:KIND,KIND;add:KIND" d)
      dbs
  in
  List.iter
    (fun (db, _) ->
      if Tokens.is_pattern db then (if not (Tokens.valid_pattern db) then die "--database %s: a pattern is a prefix followed by one * at its end (t-*)" db)
      else if not (List.mem db cfg.databases) then die "%s declares no database %s" cfg.file db)
    databases;
  if databases = [] && not admin then die "a token needs --database DB=read|write|read:KIND,...;add:KIND,... or --admin";
  let text, hash = Tokens.generate () in
  Tokens.save file (Tokens.with_tokens t (t.tokens @ [ { Tokens.name; hash; databases; admin } ]));
  print_endline text;
  prerr_endline ("cepheus: token " ^ name ^ " added to " ^ file ^ "; it is shown only now")

let token_list cfg =
  let _, t = tokens_of cfg in
  List.iter
    (fun (k : Tokens.token) ->
      Printf.printf "%s%s%s\n" k.name
        (String.concat "" (List.map (fun (d, r) -> Printf.sprintf " %s=%s" d (Tokens.right_name r)) k.databases))
        (if k.admin then " admin" else ""))
    t.tokens

let token_remove cfg name =
  let file, t = tokens_of cfg in
  if not (List.exists (fun (k : Tokens.token) -> k.name = name) t.tokens) then die "no token named %s" name;
  Tokens.save file (Tokens.with_tokens t (List.filter (fun (k : Tokens.token) -> k.name <> name) t.tokens));
  prerr_endline ("cepheus: token " ^ name ^ " removed")

(* subjectAltName: the peer's name, and each host as an IP address or a DNS name *)
let san name hosts =
  let one h = match Unix.inet_addr_of_string h with _ -> "IP:" ^ h | exception Failure _ -> "DNS:" ^ h in
  String.concat "," (("DNS:" ^ name) :: List.map one (List.rev hosts))

let cert dir name hosts =
  if not (Config.valid_name name) then die "a peer's name: lower-case letters, digits, '_' and '-', at most 64";
  let f x = Filename.concat dir x in
  let hosts = if hosts = [] then [ "localhost"; "127.0.0.1" ] else hosts in
  match Tls.make_cert ~ca:(f "ca.pem", f "ca.key") ~cn:name ~san:(san name hosts) ~days:825 ~key:(f (name ^ ".key")) ~cert:(f (name ^ ".pem")) () with
  | Ok () -> Printf.printf "%s\n%s\n" (f (name ^ ".pem")) (f (name ^ ".key"))
  | Error m -> die "%s" m

let cluster_init name dir =
  if not (Config.valid_name name) then die "a cluster's name: lower-case letters, digits, '_' and '-', at most 64";
  (try Unix.mkdir dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  let file = Filename.concat dir "cluster.toml" in
  if Sys.file_exists file then die "%s exists already" file;
  let id = "cph-c-" ^ Tokens.hex (Tokens.random 8) in
  let f x = Filename.concat dir x in
  (match Tls.make_cert ~cn:(name ^ " CA") ~san:"" ~days:3650 ~key:(f "ca.key") ~cert:(f "ca.pem") () with
   | Ok () -> ()
   | Error m -> die "the CA: %s" m);
  cert dir "srv1" !hosts;
  let s =
    Printf.sprintf
      "[cluster]\nname = %s\nid = %s\nme = \"srv1\"\n\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:7401\"\n\n\
       [clients]\nsocket = \"run\"\nlisten = \"127.0.0.1:7400\"\n\n[tls]\nca = \"ca.pem\"\ncert = \"srv1.pem\"\nkey = \"srv1.key\"\n\n[storage]\ndata = \"data\"\ncache = \"1G\"\n\n[[database]]\nname = \"main\"\n"
      (Toml.quote name) (Toml.quote id)
  in
  Cepheus.Disk.write_file Cepheus.Disk.real file (Bytes.of_string s);
  (try Unix.mkdir (Filename.concat dir "run") 0o750 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  Printf.printf "%s\n" file

(* ---- verify, backup, restore (server/ops.ml) ---- *)

let verify_help =
  "usage: cepheus verify DIR\n\n\
   Checks a database's files as they are, changing nothing: every frame of its journal (its CRCs, its groups\n\
   numbered), every run (as an open checks it, and every page against its CRC), each run's place in the journal,\n\
   and the records of its vault by their CRCs. DIR is a database's folder (DATA/NAME), a backup's\n\
   (DEST/DATE/NAME) or any copy. A database open in a server is checked up to the frame being written (a frame\n\
   that does not check while every byte of it is there is read again for a second, then damage).\n\n\
   Exit status: 0 whole; 1 damage found, each named on a line \"damaged: ...\"; 2 DIR holds no database, cannot\n\
   be read, or must first be recovered by its server (start it and stop it).\n"

let backup_help =
  "usage: cepheus backup --config FILE DEST\n\n\
   Copies every database of the server of FILE (cluster.toml) into DEST/DATE (local time, YYYY-MM-DDTHHMMSS)\n\
   while it serves: no stop and no token, as the server's user (who reads its data directory). Each copy holds\n\
   every group confirmed before its journal was copied, and its vault; it is checked as cepheus verify checks,\n\
   and ended after its last whole frame. The folder takes its dated name only once every copy is whole and\n\
   forced (DEST/DATE.partial until then; the next backup removes one a killed backup left, and nothing else).\n\
   DEST is this user's: one that other users may write is refused. One backup into DEST at a time. Taken on a\n\
   replica, it costs the primary nothing. Prints a line a database, then the folder.\n\n\
   Exit status: 0 done; 1 a copy has damage (kept in DEST/DATE.damaged for a look); 2 refused or failed.\n"

let restore_help =
  "usage: cepheus restore SRC DIR [--to-group N | --to-time T] [--replace]\n\n\
   Restores the database of SRC (a backup's DEST/DATE/NAME, or a stopped database) into DIR: up to group N\n\
   (--to-group), or up to the last group written at or before T (--to-time 2026-11-24T14:05[:SS] in local\n\
   time, or UTC with a final Z: exactly these digits, a day of the calendar), else to SRC's last group. DIR must be new or empty; --replace moves a database\n\
   there aside first (DIR.before-restore-DATE, -2 when taken, never removed). The copy is made in DIR.restoring, opened (its\n\
   runs checked, the groups after its newest run replayed), verified, then renamed DIR. The restored database\n\
   writes its next groups in a new epoch, so that a replica holding later groups of the old history is refused,\n\
   never followed. Stop the server of DIR first, and start it after.\n\n\
   Exit status: 0 restored; 1 SRC has damage before the group asked (DIR unchanged); 2 refused or failed (DIR\n\
   unchanged).\n"

let ops cmd args =
  let help = List.mem "--help" args || List.mem "-h" args in
  let config = ref None and to_group = ref None and to_time = ref None and replace = ref false and pos = ref [] in
  let bad m = prerr_endline ("cepheus " ^ cmd ^ ": " ^ m ^ " (cepheus " ^ cmd ^ " --help)"); exit Ops.exit_failed in
  let rec go = function
    | ("--help" | "-h") :: r -> go r
    | "--config" :: f :: r when cmd = "backup" -> config := Some f; go r
    | "--to-group" :: n :: r when cmd = "restore" ->
      (match int_of_string_opt n with Some n -> to_group := Some n | None -> bad ("--to-group " ^ n ^ ": a group number"));
      go r
    | "--to-time" :: t :: r when cmd = "restore" ->
      (match Ops.parse_time t with Some ms -> to_time := Some ms | None -> bad ("--to-time " ^ t ^ ": YYYY-MM-DDTHH:MM[:SS] (a day of the calendar, 00 to 59), or with a final Z for UTC"));
      go r
    | "--replace" :: r when cmd = "restore" -> replace := true; go r
    | x :: _ when String.length x > 1 && x.[0] = '-' -> bad ("unknown option " ^ x)
    | x :: r -> pos := x :: !pos; go r
    | [] -> ()
  in
  go args;
  if help then begin
    print_string (match cmd with "verify" -> verify_help | "backup" -> backup_help | _ -> restore_help);
    exit 0
  end;
  let code =
    try
      match cmd, List.rev !pos with
      | "verify", [ dir ] -> Ops.verify dir
      | "backup", [ dest ] -> (
        match !config with
        | None -> bad "--config FILE is needed"
        | Some f -> (match Config.load f with Ok c -> Ops.backup c dest | Error m -> bad m))
      | "restore", [ src; dir ] ->
        let target =
          match !to_group, !to_time with
          | Some _, Some _ -> bad "--to-group or --to-time, not both"
          | Some n, None -> Ops.Group n
          | None, Some t -> Ops.Time t
          | None, None -> Ops.End
        in
        Ops.restore ~target ~replace:!replace src dir
      | _ -> bad "wrong arguments"
    with
    | Ops.Refused m -> prerr_endline ("cepheus: " ^ m); Ops.exit_failed
    | Cepheus.Disk.Io m -> prerr_endline ("cepheus: " ^ m); Ops.exit_failed
    | Cepheus.Journal.Damaged m -> prerr_endline ("cepheus: damaged: " ^ m); Ops.exit_damage
    | Unix.Unix_error (e, call, p) -> prerr_endline (Printf.sprintf "cepheus: %s %s: %s" call p (Unix.error_message e)); Ops.exit_failed
  in
  exit code

(* ---- cepheus erase, cepheus compact: on a database no server holds ---- *)

let erase_help =
  "usage: cepheus erase DIR THING KIND [--why TEXT]\n\
  \       cepheus compact DIR\n\n\
   erase: the thing's facts of the kind erased, with every thing a link with on_delete cascade deletes with it\n\
   (refused when a link with on_delete refuse names it), in one group (who: 0, why: TEXT); then the compaction.\n\
   compact: the things of kinds kept so many days and made before them erased (cepheus/keep), then the erasures\n\
   recorded compacted: their facts, in every group up to the erasure's, leave the journal (its sealed segments\n\
   written again without them; each group keeps its number, time, who and why) and the runs (one run written\n\
   again, its dictionary without the texts only they held). A backup taken before still holds them. A search\n\
   index that does not read is found, and made again from the texts.\n\
   The vault key of an erased thing that owns files is destroyed at the server's next start.\n\
   A server compacts on its own: at the next merge, within an hour, or at its next start.\n"

let local cmd rest =
  let why = ref "" and pos = ref [] in
  let rec go = function
    | "--why" :: w :: r -> why := w; go r
    | ("--help" | "-h") :: _ -> print_string erase_help; exit 0
    | x :: _ when String.length x > 1 && x.[0] = '-' -> die "unknown option %s" x
    | x :: r -> pos := x :: !pos; go r
    | [] -> ()
  in
  go rest;
  let open_db dir = match Cepheus.open_ dir with Ok db -> db | Error e -> die "%s: %s" dir (Cepheus.message e) in
  let compact db = match Cepheus.compact db with Ok () -> () | Error e -> Cepheus.close db; die "the compaction: %s" (Cepheus.message e) in
  match cmd, List.rev !pos with
  | "erase", [ dir; thing; kind ] -> (
    let x = match int_of_string_opt thing with Some x -> x | None -> die "THING is a thing's id, a number: %s" thing in
    let db = open_db dir in
    match Cepheus.write db ~why:!why [ Cepheus.Erase (x, kind) ] with
    | Ok r ->
      compact db;
      Cepheus.close db;
      Printf.printf "thing %d erased (kind %s) at group %d, and compacted\n" x kind r.group
    | Error e -> Cepheus.close db; die "%s" (Cepheus.message e))
  | "compact", [ dir ] ->
    (* a search index that does not read, met by no question of this process: found here, so that the merge below makes
       it again. A page that cannot be read is the compaction's to say *)
    let db = open_db dir in
    let v = Cepheus.view db in
    if Cepheus.Schema.searches v.schema <> [] then
      (match (Cepheus.Fulltext.get ()).check v with () -> () | exception (Cepheus.Unreadable _ | Cepheus.Search_hook.Unavailable _) -> ());
    compact db;
    Cepheus.close db;
    Printf.printf "%s compacted\n" dir
  | _ -> prerr_string erase_help; exit 2

(* ---- cepheus widen: a database switched to the wide thing numbers (Engine.widen_dir), on a database no server holds.
   A database switches by itself when a group passes 2^31 - 1; the command makes the switch at a time of the
   operator's choosing (it is one way: a binary from before the wide numbers refuses the database from then on) ---- *)

let widen dir =
  match Cepheus.Engine.widen_dir Cepheus.Disk.real dir with
  | Ok true -> Printf.printf "%s: wide thing numbers (up to 2^46 - 1); its next runs are of format 12\n" dir
  | Ok false -> Printf.printf "%s: wide already\n" dir
  | Error e -> die "%s: %s" dir (Cepheus.Engine.message e)

(* ---- cepheus migrate: a change of the schema, on a database no server holds (Cepheus.migrate) ---- *)

let migrate_help =
  "usage: cepheus migrate DIR rename OLD NEW\n\
  \       cepheus migrate DIR retype NAME TYPE [--many] [--unique]\n\
  \       cepheus migrate DIR drop NAME\n\
  \       cepheus migrate DIR alter NAME [--unique] [--link KIND[:refuse|cascade|clear]] [--within NAME] [--search LANG]\n\n\
   rename: the property keeps its id and its facts, the old name stays its own (no property takes it again).\n\
   retype: a new property of TYPE (int, float, bool, text, date, money(N), link) filled in groups from the old\n\
   one's values, then given the name; a value that does not convert has none (counted). text to int, float, bool\n\
   (true, false), date (ISO 8601, as 2026-12-09 or 2026-12-09T10:30:00Z) or money (a decimal); int to float,\n\
   money, date (ms) and text; float to int (whole ones), money and text; bool, date, money and link to text.\n\
   drop: the property retired at once, its facts retracted then, in groups (they stay in the history).\n\
   alter: the property becomes unique or not, a link to KIND's things (on_delete refuse by default) or to any\n\
   thing, ordered within NAME or none, searched in LANG or not: what is not given is taken away.\n\
   Each change does nothing once done. A server makes them for its programs (Cepheus.migrate, cepheus.Change).\n"

let typ_of_name s =
  match s with
  | "int" -> Some Cepheus.Value.Tint
  | "float" -> Some Cepheus.Value.Tfloat
  | "bool" -> Some Cepheus.Value.Tbool
  | "text" -> Some Cepheus.Value.Ttext
  | "date" -> Some Cepheus.Value.Tdate
  | "link" -> Some Cepheus.Value.Tlink
  | _ -> Scanf.sscanf_opt s "money(%d)%!" (fun n -> if n >= 0 && n <= 18 then Some (Cepheus.Value.Tmoney n) else None) |> Option.join

let pow10 n = let r = ref 1 in for _ = 1 to n do r := !r * 10 done; !r

(* a decimal of [scale] digits as minor units: "12.5" with 2 is 1250 *)
let money_of_text scale s =
  match String.split_on_char '.' (String.trim s) with
  | [ w ] -> Option.map (fun w -> w * pow10 scale) (int_of_string_opt w)
  | [ w; f ] when String.length f <= scale && f <> "" && String.for_all (fun c -> c >= '0' && c <= '9') f -> (
    let neg = String.length w > 0 && w.[0] = '-' in
    match int_of_string_opt (if w = "" || w = "-" then "0" else w) with
    | Some n ->
      let frac = int_of_string f * pow10 (scale - String.length f) in
      Some ((n * pow10 scale) + if neg then -frac else frac)
    | None -> None)
  | _ -> None

(* an instant of ISO 8601 in UTC (a date alone: its midnight), as milliseconds since 1970 *)
let date_of_text s =
  let days y m d =
    (* days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's days_from_civil) *)
    let y = if m <= 2 then y - 1 else y in
    let era = (if y >= 0 then y else y - 399) / 400 in
    let yoe = y - (era * 400) in
    let doy = (((153 * (if m > 2 then m - 3 else m + 9)) + 2) / 5) + d - 1 in
    let doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy in
    (era * 146097) + doe - 719468
  in
  let ok y m d = m >= 1 && m <= 12 && d >= 1 && d <= 31 && y >= 0 in
  match Scanf.sscanf_opt (String.trim s) "%4d-%2d-%2dT%2d:%2d:%2dZ%!" (fun y m d h mi se -> y, m, d, h, mi, se) with
  | Some (y, m, d, h, mi, se) when ok y m d && h < 24 && mi < 60 && se < 61 -> Some ((((days y m d * 86400) + (h * 3600) + (mi * 60) + se)) * 1000)
  | _ -> (
    match Scanf.sscanf_opt (String.trim s) "%4d-%2d-%2d%!" (fun y m d -> y, m, d) with
    | Some (y, m, d) when ok y m d -> Some (days y m d * 86400 * 1000)
    | _ -> None)

(* the conversions of cepheus migrate retype: None, no value *)
let convert (from : Cepheus.Value.typ) (to_ : Cepheus.Value.typ) (x : Cepheus.Value.t) : Cepheus.Value.t option =
  let open Cepheus.Value in
  let text = function
    | Cepheus.Value.Text s -> Some s
    | Int n -> Some (string_of_int n)
    | Float f -> Some (Printf.sprintf "%.17g" f)
    | Bool b -> Some (string_of_bool b)
    | Date ms -> Some (string_of_int ms)
    | Money u -> (match from with Tmoney sc when sc > 0 -> Some (Printf.sprintf "%s%d.%0*d" (if u < 0 then "-" else "") (abs u / pow10 sc) sc (abs u mod pow10 sc)) | _ -> Some (string_of_int u))
    | Link e -> Some (string_of_int e)
  in
  if from = to_ then Some x
  else
    match to_, x with
    | Ttext, x -> Option.map (fun s -> Cepheus.Value.Text s) (text x)
    | Tint, Text s -> Option.map (fun n -> Cepheus.Value.Int n) (int_of_string_opt (String.trim s))
    | Tint, Float f when Float.is_integer f && Float.abs f < 4.6e18 -> Some (Int (int_of_float f))
    | Tint, Bool b -> Some (Int (if b then 1 else 0))
    | Tfloat, Text s -> Option.map (fun f -> Cepheus.Value.Float f) (float_of_string_opt (String.trim s))
    | Tfloat, Int n -> Some (Float (float_of_int n))
    | Tbool, Text s -> (match String.lowercase_ascii (String.trim s) with "true" -> Some (Bool true) | "false" -> Some (Bool false) | _ -> None)
    | Tbool, Int n -> Some (Bool (n <> 0))
    | Tdate, Text s -> Option.map (fun ms -> Cepheus.Value.Date ms) (date_of_text s)
    | Tdate, Int n -> Some (Date n)
    | Tmoney sc, Text s -> Option.map (fun u -> Cepheus.Value.Money u) (money_of_text sc s)
    | Tmoney sc, Int n when abs n < max_int / pow10 sc -> Some (Money (n * pow10 sc))
    | Tmoney sc, Float f -> let u = Float.round (f *. float_of_int (pow10 sc)) in if Float.abs u < 4.6e18 then Some (Money (int_of_float u)) else None
    | Tmoney sc, Money u -> (match from with Tmoney s0 when s0 <= sc -> Some (Money (u * pow10 (sc - s0))) | _ -> None)
    | Tlink, Int n when n > 0 -> Some (Link n)
    | _ -> None

let migrate_cmd rest =
  let many = ref false and unique = ref false and link = ref None and within = ref None and search = ref None and pos = ref [] in
  let rec go = function
    | "--many" :: r -> many := true; go r
    | "--unique" :: r -> unique := true; go r
    | "--link" :: k :: r -> link := Some k; go r
    | "--within" :: w :: r -> within := Some w; go r
    | "--search" :: l :: r -> search := Some l; go r
    | ("--help" | "-h") :: _ -> print_string migrate_help; exit 0
    | x :: _ when String.length x > 1 && x.[0] = '-' -> die "unknown option %s" x
    | x :: r -> pos := x :: !pos; go r
    | [] -> ()
  in
  go rest;
  let open_db dir = match Cepheus.open_ dir with Ok db -> db | Error e -> die "%s: %s" dir (Cepheus.message e) in
  (* what the database holds once the change is made: the change, done now or before, or nothing to do *)
  let run dir change what =
    let db = open_db dir in
    match Cepheus.migrate db [ change ] with
    | Ok () -> let m = what (Cepheus.view db) in Cepheus.close db; print_endline m
    | Error e -> Cepheus.close db; die "%s" (Cepheus.message e)
  in
  let has v n = Cepheus.property v n <> None in
  match List.rev !pos with
  | [ dir; "rename"; a; b ] ->
    run dir (Cepheus.Rename (a, b)) (fun v -> if has v b then Printf.sprintf "%s is named %s" a b else Printf.sprintf "nothing to do: no property is named %s" a)
  | [ dir; "drop"; n ] -> run dir (Cepheus.Drop n) (fun _ -> Printf.sprintf "%s is dropped" n)
  | [ dir; "retype"; n; t ] -> (
    let typ = match typ_of_name t with Some t -> t | None -> die "TYPE is int, float, bool, text, date, money(N) or link, not %s" t in
    let db = open_db dir in
    let from = match Cepheus.property (Cepheus.view db) n with Some p -> Option.map (fun (d : Cepheus.prop) -> d.typ) (Cepheus.describe (Cepheus.view db) p) | None -> None in
    let lost = ref 0 in
    let f x = match convert (Option.value from ~default:typ) typ x with Some y -> Some y | None -> incr lost; None in
    match Cepheus.migrate db [ Cepheus.Migrate ({ name = n; typ; many = !many; unique = !unique }, f) ] with
    | Ok () when from = None -> Cepheus.close db; Printf.printf "nothing to do: no property is named %s\n" n
    | Ok () ->
      Cepheus.close db;
      Printf.printf "%s is %s%s\n" n (Cepheus.Schema.a_typ !many typ) (if !lost > 0 then Printf.sprintf " (%d values did not convert: those things have none)" !lost else "")
    | Error e -> Cepheus.close db; die "%s" (Cepheus.message e))
  | [ dir; "alter"; n ] ->
    let link =
      Option.map
        (fun k ->
          match String.split_on_char ':' k with
          | [ k ] -> k, Cepheus.Refuse
          | [ k; o ] -> (k, match Cepheus.Schema.on_delete_of o with Some o -> o | None -> die "on_delete is refuse, cascade or clear, not %s" o)
          | _ -> die "--link KIND or KIND:ON_DELETE, not %s" k)
        !link
    in
    run dir (Cepheus.Alter { name = n; unique = !unique; link; within = !within; search = !search }) (fun v ->
        if has v n then Printf.sprintf "%s is altered" n else Printf.sprintf "nothing to do: no property is named %s" n)
  | _ -> prerr_string migrate_help; exit 2

(* a server this command serves loads and dumps RDF (RdfLoad, RdfDump) *)
let () = Cepheus_server_rdf.Server_rdf.install ()

let () =
  match Array.to_list Sys.argv with
  | _ :: (("erase" | "compact") as cmd) :: rest -> local cmd rest
  | [ _; "widen"; dir ] -> widen dir
  | _ :: "migrate" :: rest -> migrate_cmd rest
  | _ :: ("import" | "export" as cmd) :: rest -> Transfer_cmd.main cmd rest
  | _ :: ("load" | "dump" as cmd) :: rest -> Rdf_cmd.main cmd rest
  | _ :: "sparql" :: rest -> (
    (* SPARQL's engine, a plugin this command carries (plugins/), loaded here and by a server with [sparql] only *)
    match Sparql_hook.load (), !Sparql_hook.command with
    | Ok (), Some sparql -> sparql rest
    | Ok (), None -> die "SPARQL's engine loaded without its command"
    | Error m, _ -> die "%s" m)
  | _ :: (("verify" | "backup" | "restore") as cmd) :: rest -> ops cmd rest
  | _ :: cmd :: rest -> (
    let config, dbs, admin, dir, pos = parse rest in
    match cmd, pos with
    | "serve", [] -> serve (config_of config)
    | "stop", [] -> stop (config_of config)
    | "status", [] -> status (config_of config)
    | "promote", [] -> promote (config_of config)
    | "db", what -> db (config_of config) what
    | "replicate", [ peer ] -> replicate (config_of config) peer
    | "token", [ "add"; name ] -> token_add (config_of config) name dbs admin
    | "token", [ "list" ] -> token_list (config_of config)
    | "token", [ "remove"; name ] -> token_remove (config_of config) name
    | "cluster", [ "init"; name ] -> cluster_init name (match dir with Some d -> d | None -> die "--dir DIR is needed")
    | "cluster", (([ "init" ] | [ "join" ] | [ "status" ] | [ "add"; _ ] | [ "remove"; _ ]) as what) -> cluster (config_of config) what
    | "cluster", [ "cert"; name ] -> cert (match dir with Some d -> d | None -> die "--dir DIR is needed") name !hosts
    | _ -> usage ())
  | _ -> usage ()
