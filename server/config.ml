(* cluster.toml: what a server is, where it listens, where its data lives, which databases it holds. The same file on
   every machine of a cluster but for [me]. Read once at start; every rule is checked before anything opens. *)

type peer = { pname : string; address : string; clients : string option  (* where programs reach it (a Raft cluster) *) }

type tls = { ca : string; cert : string; key : string }

(* [sparql]: the SPARQL 1.1 Protocol over HTTP (sparql/plugin/sparql_http.ml) *)
type sparql = {
  listen : string * int;  (* host, port: plain HTTP on the loopback, HTTPS ([tls]) elsewhere *)
  public : string list;  (* databases read without a token (their reads only) *)
  max_rows : int;  (* solutions any step of a query may hold *)
  max_body : int;  (* bytes a request's body may have *)
  rate : int;  (* requests a second a token (an address without one) may send; 0: no bound *)
  service : string list;  (* the endpoints SERVICE may ask (none: SERVICE is off) *)
  max_connections : int;
}

type t = {
  file : string;  (* the configuration's path *)
  name : string;
  id : string;  (* cph-c- and 16 hex digits: every handshake checks it *)
  me : string;
  peers : peer list;
  lease : bool;
      (* a Raft cluster: the leader serves reads under its lease (thesis 6.4.1), trusting the clocks to run within 10 %
         of each other, as CockroachDB's leases trust a bounded offset ([cluster] lease, true by default); false: each
         read is confirmed by a round of heartbeats (ReadIndex, thesis 6.4) *)
  listen : (string * int) option;  (* TCP for programs: host, port *)
  socket : string option;  (* the directory of the Unix socket *)
  port : int;  (* the port that names the socket: listen's, or 7400 *)
  tls : tls option;
  data : string;
  cache : int option;  (* bytes of run pages kept in memory; None: Pages' default (1 GiB, or an eighth of the memory limit) *)
  erase_within : int;  (* seconds an erasure waits at most for a merge before its compaction (Engine.erase_within) *)
  idle_close : int;
      (* seconds a database on the disk that no program holds stays open before the server closes it (reopened at the
         next connection, as PgBouncer's server_idle_timeout closes a server connection); 0: never *)
  domains : int;  (* I/O domains *)
  max_connections : int;  (* connections open at once, the local readers' included *)
  idle_timeout : int;  (* seconds a connection may go without a whole request (from its accept); 0: no limit *)
  question_timeout : int;  (* seconds a question may take (a Find, a Watch's first answer); 0: no limit *)
  slow_ms : int;  (* a question or a write that takes this many milliseconds or more is logged (Timings); 0: none *)
  databases : string list;  (* every database: cluster.toml's less those dropped, then those added while the server ran (Catalog) *)
  memory : string list;  (* those held in memory only ([[database]] memory = true): no file, empty at each start *)
  declared : string list * string list;  (* cluster.toml's own: its databases, and those of them held in memory *)
  sparql : sparql option;
}

let default_port = 7400
let default_max_connections = 512
let default_idle_timeout = 600
let default_question_timeout = 30
let default_erase_within = 3600
let max_idle_close = 604_800
let default_slow_ms = 200
let max_slow_ms = 3_600_000

exception Bad of string

let bad fmt = Printf.ksprintf (fun m -> raise (Bad m)) fmt

let socket_name port = Printf.sprintf ".s.cepheus.%d" port

(* the longest path of a Unix socket: Linux's sun_path holds 108 bytes, its final zero included (unix(7)); a longer
   one fails in bind and connect with ENAMETOOLONG, which names no call *)
let max_socket_path = 107

let long_socket path =
  if String.length path <= max_socket_path then None
  else
    Some
      (Printf.sprintf "the Unix socket's path %s has %d bytes, and Linux allows %d: choose a shorter folder for it" path
         (String.length path) max_socket_path)
let socket_path c = Option.map (fun d -> Filename.concat d (socket_name c.port)) c.socket
let tokens_path c = Filename.concat (Filename.dirname c.file) "tokens.toml"
(* the master key of the databases' vaults: beside cluster.toml, never in the data *)
let vault_key_path c = Filename.concat (Filename.dirname c.file) "vault.key"
let database_dir c name = Filename.concat c.data name

let valid_name = Catalog.valid_name

let valid_id s =
  String.length s = 22 && String.sub s 0 6 = "cph-c-"
  && String.for_all (fun c -> (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) (String.sub s 6 16)

(* "4G", "256M", "512K" or a number of bytes *)
let size s =
  let n = String.length s in
  if n = 0 then None
  else
    let mult, digits =
      match s.[n - 1] with
      | 'K' | 'k' -> 1 lsl 10, String.sub s 0 (n - 1)
      | 'M' | 'm' -> 1 lsl 20, String.sub s 0 (n - 1)
      | 'G' | 'g' -> 1 lsl 30, String.sub s 0 (n - 1)
      | _ -> 1, s
    in
    match int_of_string_opt digits with Some k when k > 0 -> Some (k * mult) | _ -> None

let host_port what s =
  match String.rindex_opt s ':' with
  | None -> bad "%s %S: host:port was expected" what s
  | Some i -> (
    let h = String.sub s 0 i and p = String.sub s (i + 1) (String.length s - i - 1) in
    let h = if String.length h >= 2 && h.[0] = '[' && h.[String.length h - 1] = ']' then String.sub h 1 (String.length h - 2) else h in
    match int_of_string_opt p with
    | Some p when p > 0 && p < 65536 && h <> "" -> h, p
    | _ -> bad "%s %S: host:port was expected" what s)

(* where programs reach peer [p] (a Raft cluster sends them to its leader): its [clients], or its host at this
   file's [clients] port *)
let client_address c p =
  match p.clients with
  | Some a -> a
  | None -> (
    let h, _ = host_port "[[peer]] address" p.address in
    let h = if String.contains h ':' then "[" ^ h ^ "]" else h in
    Printf.sprintf "%s:%d" h c.port)

(* the first address of a host for a TCP port: where a listener binds *)
let resolve host port =
  match Unix.getaddrinfo host (string_of_int port) [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ] with
  | ai :: _ -> ai.Unix.ai_addr
  | [] -> failwith (Printf.sprintf "%s does not resolve" host)

(* A TCP connection to a host's port: each address of the host in getaddrinfo's order (RFC 6724) until one takes it,
   since a server may listen on one of them only ("localhost" gives ::1 before 127.0.0.1 on most Linux systems, and a
   server listening on 127.0.0.1 or 0.0.0.0 refuses ::1); the last one's error when none does. [setup fd] runs on each
   socket before its connect (timeouts, options); a socket that does not connect is closed. *)
let connect host port setup =
  let rec go (ai : Unix.addr_info) rest =
    let next e = match rest with ai :: rest -> go ai rest | [] -> raise e in
    match Unix.socket ~cloexec:true ai.ai_family Unix.SOCK_STREAM 0 with
    | exception (Unix.Unix_error _ as e) -> next e
    | fd -> (
      match setup fd; Unix.connect fd ai.ai_addr with
      | () -> fd
      | exception e ->
        (try Unix.close fd with Unix.Unix_error _ -> ());
        (match e with Unix.Unix_error _ -> next e | _ -> raise e))
  in
  match Unix.getaddrinfo host (string_of_int port) [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ] with
  | ai :: rest -> go ai rest
  | [] -> failwith (Printf.sprintf "%s does not resolve" host)

let default_domains () = max 1 (min 4 (Domain.recommended_domain_count () / 2))

let of_toml file (doc : (string * Toml.value) list) =
  let base = Filename.dirname file in
  let path p = if Filename.is_relative p then Filename.concat base p else p in
  let table name =
    match List.assoc_opt name doc with
    | Some (Toml.Table t) -> Some t
    | Some _ -> bad "[%s] must be a table" name
    | None -> None
  in
  let tables name =
    match List.assoc_opt name doc with
    | Some (Toml.Array l) -> List.map (function Toml.Table t -> t | _ -> bad "[[%s]] must be tables" name) l
    | Some _ -> bad "%s must be written [[%s]]" name name
    | None -> []
  in
  let known where t keys =
    List.iter (fun (k, _) -> if not (List.mem k keys) then bad "[%s] has an unknown key %s" where k) t
  in
  let str where t k =
    match List.assoc_opt k t with
    | Some (Toml.String s) -> Some s
    | Some _ -> bad "[%s] %s must be a string" where k
    | None -> None
  in
  let need where t k = match str where t k with Some s -> s | None -> bad "[%s] needs %s" where k in
  List.iter
    (fun (k, _) ->
      if not (List.mem k [ "cluster"; "peer"; "clients"; "tls"; "storage"; "log"; "database"; "sparql" ]) then bad "unknown section %s" k)
    doc;
  let cl = match table "cluster" with Some t -> t | None -> bad "[cluster] is missing" in
  known "cluster" cl [ "name"; "id"; "me"; "lease" ];
  let name = need "cluster" cl "name" and id = need "cluster" cl "id" and me = need "cluster" cl "me" in
  let lease = match List.assoc_opt "lease" cl with Some (Toml.Bool b) -> b | Some _ -> bad "[cluster] lease = true or false" | None -> true in
  if not (valid_id id) then bad "[cluster] id %S is not an id made by cepheus cluster init (cph-c- and 16 hex digits)" id;
  let peers =
    List.map
      (fun t ->
        known "peer" t [ "name"; "address"; "clients" ];
        let pname = need "peer" t "name" and address = need "peer" t "address" in
        ignore (host_port "[[peer]] address" address);
        let clients = str "peer" t "clients" in
        Option.iter (fun c -> ignore (host_port "[[peer]] clients" c)) clients;
        { pname; address; clients })
      (tables "peer")
  in
  if peers = [] then bad "[[peer]] is missing: a single machine is a cluster of one peer";
  if not (List.exists (fun p -> p.pname = me) peers) then bad "[cluster] me = %S names no [[peer]]" me;
  let names = List.map (fun p -> p.pname) peers in
  if List.length (List.sort_uniq compare names) <> List.length names then bad "two [[peer]] have the same name";
  let clients = Option.value (table "clients") ~default:[] in
  known "clients" clients [ "listen"; "socket"; "domains"; "max_connections"; "idle_timeout"; "question_timeout" ];
  let listen = Option.map (host_port "[clients] listen") (str "clients" clients "listen") in
  let socket = Option.map path (str "clients" clients "socket") in
  if listen = None && socket = None then bad "[clients] needs listen (TCP), socket (a directory for the Unix socket), or both";
  let domains =
    match List.assoc_opt "domains" clients with
    | Some (Toml.Int n) when n >= 1 && n <= 64 -> n
    | Some _ -> bad "[clients] domains must be an integer from 1 to 64"
    | None -> default_domains ()
  in
  let max_connections =
    match List.assoc_opt "max_connections" clients with
    | Some (Toml.Int n) when n >= 1 && n <= 65536 -> n
    | Some _ -> bad "[clients] max_connections must be an integer from 1 to 65536"
    | None -> default_max_connections
  in
  let idle_timeout =
    match List.assoc_opt "idle_timeout" clients with
    | Some (Toml.Int n) when n >= 0 && n <= 604_800 -> n
    | Some _ -> bad "[clients] idle_timeout must be a number of seconds from 0 (no limit) to 604800 (a week)"
    | None -> default_idle_timeout
  in
  let question_timeout =
    match List.assoc_opt "question_timeout" clients with
    | Some (Toml.Int n) when n >= 0 && n <= 604_800 -> n
    | Some _ -> bad "[clients] question_timeout must be a number of seconds from 0 (no limit) to 604800 (a week)"
    | None -> default_question_timeout
  in
  let tls =
    match table "tls" with
    | None -> None
    | Some t ->
      known "tls" t [ "ca"; "cert"; "key" ];
      Some { ca = path (need "tls" t "ca"); cert = path (need "tls" t "cert"); key = path (need "tls" t "key") }
  in
  (match listen, tls with
   | Some (h, _), None -> bad "[clients] listen = %S needs [tls]: programs reach the server over TCP with TLS only" h
   | _ -> ());
  if List.length peers > 1 && tls = None then
    bad "%d peers need [tls]: servers reach one another over TCP with mutual TLS only (a replica and its primary)" (List.length peers);
  let st = match table "storage" with Some t -> t | None -> bad "[storage] is missing" in
  known "storage" st [ "data"; "cache"; "erase_within"; "idle_close" ];
  let data = path (need "storage" st "data") in
  let cache =
    match str "storage" st "cache" with
    | None -> None
    | Some s -> ( match size s with Some n -> Some n | None -> bad "[storage] cache %S: a size such as 4G, 256M was expected" s)
  in
  let erase_within =
    match List.assoc_opt "erase_within" st with
    | Some (Toml.Int n) when n >= 0 && n <= 2_592_000 -> n
    | Some _ -> bad "[storage] erase_within must be a number of seconds from 0 (at the next second) to 2592000 (30 days)"
    | None -> default_erase_within
  in
  let idle_close =
    match List.assoc_opt "idle_close" st with
    | Some (Toml.Int n) when n >= 0 && n <= max_idle_close -> n
    | Some _ -> bad "[storage] idle_close must be a number of seconds from 0 (never) to 604800 (a week)"
    | None -> 0
  in
  let lg = Option.value (table "log") ~default:[] in
  known "log" lg [ "slow_ms" ];
  let slow_ms =
    match List.assoc_opt "slow_ms" lg with
    | Some (Toml.Int n) when n >= 0 && n <= max_slow_ms -> n
    | Some _ -> bad "[log] slow_ms must be a number of milliseconds from 0 (no log of slow questions and writes) to %d (an hour)" max_slow_ms
    | None -> default_slow_ms
  in
  let declared =
    List.map
      (fun t ->
        known "database" t [ "name"; "memory" ];
        let n = need "database" t "name" in
        if not (valid_name n) then bad "[[database]] name %S: lower-case letters, digits, '_' and '-', at most 64" n;
        let memory = match List.assoc_opt "memory" t with Some (Toml.Bool b) -> b | Some _ -> bad "[[database]] %s: memory = true or false" n | None -> false in
        n, memory)
      (tables "database")
  in
  let databases = List.map fst declared and memory = List.filter_map (fun (n, m) -> if m then Some n else None) declared in
  if databases = [] then bad "[[database]] is missing: the server holds the databases this file declares";
  if List.length (List.sort_uniq compare databases) <> List.length databases then bad "two [[database]] have the same name";
  let port = match listen with Some (_, p) -> p | None -> default_port in
  let sparql =
    match table "sparql" with
    | None -> None
    | Some t ->
      known "sparql" t [ "listen"; "public"; "max_rows"; "max_body"; "rate"; "service"; "max_connections" ];
      let listen = host_port "[sparql] listen" (need "sparql" t "listen") in
      let loopback = match fst listen with "127.0.0.1" | "::1" | "localhost" -> true | _ -> false in
      if (not loopback) && tls = None then bad "[sparql] listen = %S needs [tls]: HTTP only on the loopback, HTTPS elsewhere" (fst listen);
      let names k =
        match List.assoc_opt k t with
        | None -> []
        | Some (Toml.Array l) -> List.map (function Toml.String x -> x | _ -> bad "[sparql] %s is a list of strings" k) l
        | Some _ -> bad "[sparql] %s is a list of strings" k
      in
      let public = names "public" in
      List.iter (fun d -> if not (List.mem d databases) then bad "[sparql] public names %S, no [[database]]" d) public;
      let service = names "service" in
      List.iter (fun e -> if not (String.length e > 7 && (String.sub e 0 7 = "http://" || (String.length e > 8 && String.sub e 0 8 = "https://"))) then bad "[sparql] service %S: an http or https URL" e) service;
      let int k lo hi d = match List.assoc_opt k t with Some (Toml.Int n) when n >= lo && n <= hi -> n | Some _ -> bad "[sparql] %s must be an integer from %d to %d" k lo hi | None -> d in
      Some
        { listen; public; service; max_rows = int "max_rows" 1 1_000_000_000 1_000_000; max_body = int "max_body" 1024 (1 lsl 30) (16 lsl 20);
          rate = int "rate" 0 1_000_000 0; max_connections = int "max_connections" 1 65536 256 }
  in
  { file; name; id; me; peers; lease; listen; socket; port; tls; data; cache; erase_within; idle_close; domains; max_connections; idle_timeout;
    question_timeout; slow_ms; databases; memory; declared = databases, memory; sparql }

(* the databases the server holds: cluster.toml's less those dropped while it ran, then those added (Catalog, the
   server's DATA/databases.toml) *)
let with_catalog c (cat : Catalog.t) =
  let declared, declared_memory = c.declared in
  let dropped n = List.mem n cat.dropped in
  match List.find_opt (fun (e : Catalog.entry) -> List.mem e.name declared && List.mem e.name declared_memory <> e.memory) cat.added with
  | Some e ->
    Error
      (Printf.sprintf "database %s: %s declares it %s, and it was added while the server ran %s (%s): make them agree" e.name c.file
         (if List.mem e.name declared_memory then "with memory = true" else "on the disk")
         (if e.memory then "in memory" else "on the disk") (Catalog.path c.data))
  | None ->
    let fresh = List.filter (fun (e : Catalog.entry) -> not (List.mem e.name declared)) cat.added in
    let databases = List.filter (fun n -> not (dropped n)) declared @ List.map (fun (e : Catalog.entry) -> e.name) fresh in
    let memory = List.filter (fun n -> not (dropped n)) declared_memory @ List.filter_map (fun (e : Catalog.entry) -> if e.memory then Some e.name else None) fresh in
    Ok { c with databases; memory }

(* the databases on the disk (those that have a folder) *)
let disk_databases c = List.filter (fun n -> not (List.mem n c.memory)) c.databases

let load file =
  match Toml.parse_file file with
  | doc -> (
    match of_toml file doc with
    | exception Bad m -> Error (Printf.sprintf "%s: %s" file m)
    | c -> ( match Catalog.load c.data with Error m -> Error m | Ok cat -> with_catalog c cat))
  | exception Toml.Error (line, m) -> Error (Printf.sprintf "%s, line %d: %s" file line m)
  | exception Sys_error m -> Error m
