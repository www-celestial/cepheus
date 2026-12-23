(* A Raft cluster's server (design 8.2; docs/book/server.md, "A cluster of three"): the threads and the wire around
   the pure Raft of server/raft.ml, its log on the disk (server/raftlog.ml), and the databases as its state machine.

   One log for the cluster (design choice 9): an entry is the no-op of a new term, or a frame of a database's journal,
   whole, marked with the database's id. A leader's database proposes each frame it writes (Engine.propose: the
   syncer waits for the commit) and writes it into its journal once committed, without an fsync (the Raft log holds
   it forced); every other committed frame is applied (Engine.Apply) by one thread, in the log's order, on every
   server. So a journal holds committed frames only, and nothing is ever taken back from a journal, a run or a view.

   Threads: a ticker (timeouts, heartbeats, every 10 ms), a disk thread (rounds of entries: one write and one fsync
   for every entry that came meanwhile; truncations), an apply thread, a sender a peer (one connection to it, mutual
   TLS, Raft's messages one way), a reader a connection from a peer. The core runs under one lock; effects are carried
   out in the order Raft gives them: the term and vote forced before any message after them leaves.

   A database's checkpoint each second forces its journal; the log's whole segments before what every journal holds
   forced and every peer holds (the floor: Raft) are removed. A peer the leader can no longer send entries to (they
   are before its log's start) takes a copy of the databases (server/catchup.ml), then starts again on it. *)

open Cepheus

let log fmt = Printf.ksprintf (fun s -> prerr_endline ("cepheus: " ^ s)) fmt

(* ---- the membership ----
   Who the cluster's servers are: cluster.toml's [[peer]] at first (every one a voter), then each change made while it
   runs (cepheus cluster add, remove: one server at a time, Ongaro's thesis 4.1), an entry of the log (kind 6, below)
   that holds the whole new list. The newest committed one is kept in DATA/raft/members (written when it is applied,
   forced, renamed over), which wins over cluster.toml's [[peer]] from then on; the entries after it in the log are
   read again at each start. A server waiting to join (cepheus cluster join) holds an empty list there; a single
   server grown into a cluster (cepheus cluster init) holds itself. *)

type member = { mname : string; maddress : string; mclients : string option; learner : bool }

let members_path data = Filename.concat (Filename.concat data "raft") "members"
let members_magic = "cepheus raft members\n"
let max_members = 64

let put_members b (ms : member list) =
  Codec.put_varint b (List.length ms);
  List.iter
    (fun m ->
      Codec.put_string b m.mname;
      Codec.put_string b m.maddress;
      Codec.put_string b (Option.value m.mclients ~default:"");
      Codec.put_varint b (if m.learner then 1 else 0))
    ms

(* a list of members, each checked as cluster.toml's [[peer]] are (a name, host:port addresses, no name twice) *)
let get_members (r : Codec.reader) =
  let n = Codec.get_varint r in
  if n > max_members then raise Codec.Short;
  let ms =
    List.init n (fun _ ->
        let mname = Codec.get_string r in
        let maddress = Codec.get_string r in
        let c = Codec.get_string r in
        let learner = match Codec.get_varint r with 0 -> false | 1 -> true | _ -> raise Codec.Short in
        if not (Config.valid_name mname) then raise Codec.Short;
        (try ignore (Config.host_port "a member's address" maddress); if c <> "" then ignore (Config.host_port "a member's address" c)
         with Config.Bad _ -> raise Codec.Short);
        { mname; maddress; mclients = (if c = "" then None else Some c); learner })
  in
  if List.length (List.sort_uniq compare (List.map (fun m -> m.mname) ms)) <> n then raise Codec.Short;
  ms

let encode_members_file ~index ms =
  let b = Buffer.create 256 in
  Buffer.add_string b members_magic;
  Buffer.add_int64_le b (Int64.of_int index);
  put_members b ms;
  Buffer.add_int32_le b (Int32.of_int (Crc32c.string (Buffer.contents b)));
  Buffer.to_bytes b

let decode_members_file b =
  let n = Bytes.length b and m = String.length members_magic in
  if n < m + 8 + 1 + 4 || Bytes.sub_string b 0 m <> members_magic
     || Int32.to_int (Bytes.get_int32_le b (n - 4)) land 0xFFFFFFFF <> Crc32c.bytes b 0 (n - 4)
  then None
  else
    match
      let index = Int64.to_int (Bytes.get_int64_le b m) in
      let r = Codec.reader b (m + 8) (n - 4 - m - 8) in
      let ms = get_members r in
      if r.pos <> r.stop || index < 0 then None else Some (index, ms)
    with
    | x -> x
    | exception Codec.Short -> None

(* DATA/raft/members: None when there is none; Error when it does not check (the start is refused: the server cannot
   know who votes) *)
let read_members data =
  let p = members_path data in
  match In_channel.with_open_bin p In_channel.input_all with
  | exception Sys_error _ -> Ok None
  | s -> (
    match decode_members_file (Bytes.of_string s) with
    | Some x -> Ok (Some x)
    | None -> Error (Printf.sprintf "%s does not check: the server cannot know its cluster's members (restore it from a backup of the folder, or join the server again)" p))

let write_members data ~index ms =
  let dir = Filename.concat data "raft" in
  (try Unix.mkdir dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  let p = members_path data in
  Disk.write_file Disk.real p (encode_members_file ~index ms);
  try Unix.chmod p 0o600 with Unix.Unix_error _ -> ()

(* cluster.toml's [[peer]], every one a voter *)
let members_of_config (cfg : Config.t) =
  List.map (fun (p : Config.peer) -> { mname = p.pname; maddress = p.address; mclients = p.clients; learner = false }) cfg.peers

let peer_of_member m = { Config.pname = m.mname; address = m.maddress; clients = m.mclients }

let describe_members ms =
  String.concat ", " (List.map (fun m -> m.mname ^ if m.learner then " (learner)" else "") ms)

(* a cluster of 3 or more [[peer]] runs Raft, and so does a server whose DATA/raft/members says it is a member (or
   waits to join); else 1 is a single server, 2 a primary and its replica *)
let is_raft (cfg : Config.t) = List.length cfg.peers >= 3 || Sys.file_exists (members_path cfg.data)

(* times, in ms (tests make them small) *)
let election_ms = ref 500
let heartbeat_ms = ref 50
let tick_ms = 10

(* a peer silent this long no longer holds the log's start back: it takes a copy of the databases when it comes back
   (5 minutes: a restart, a reboot, an upgrade fit; a dead machine does not make the log grow without end) *)
let floor_ms = ref 300_000

(* set once a copy of the databases is committed here: the server stops, and bin/main.ml starts it again (exec) *)
let restart = Atomic.make false

(* a group of a Raft cluster is at most this long (the journal's own bound: 256 MiB); a frame longer than [piece]
   goes through the log in pieces (below) *)
let frame_limit = Journal.max_body
let piece = 1 lsl 20

let now () = Fdpass.monotonic_ms ()

(* a database's id in a Raft cluster: the same on every server, from the cluster's id and the database's name *)
let database_id cluster name = String.sub (Digest.BLAKE128.to_hex (Digest.BLAKE128.string (cluster ^ "\000" ^ name))) 0 16

(* ---- entries ----
   An entry is the no-op of a new term (empty), a frame (1, a database's id, its journal's frame whole), or a piece of
   a frame longer than [piece] (2, the database's id, the frame's length, the piece's offset in it, its bytes). A
   frame's pieces are proposed at once, in order, as entries that follow each other among that database's: the frame
   is applied whole, on every server, when the entry of its last piece is (read back from the log then), and never
   if its sequence is broken: an entry of a newer term (the leader changed: its frame was not proposed whole), or a
   frame or a first piece of the same database, ends a sequence that is not whole. Every server decides it from the
   committed log alone, so all decide alike.

   The vault's files (Files, Vault): records (3, a database's id, the keys of domains sealed by the master key, the
   sealed records of a file), proposed before the facts that cite the file, and an erasure (4, the id, the domain).
   Every server applies them to its vault in the log's order, forced, before the next entry: a fact never names a
   file whose records the server lacks (G22). The records are the same bytes everywhere (a record's nonce is its
   name), and the keys open only under the master key the cluster's servers share (vault.key). *)

type entry =
  | Noop
  | Frame of string * Bytes.t  (* a database's id, its journal's frame whole *)
  | Piece of { pid : string; total : int; off : int; data : Bytes.t }
  | Records of { rid : string; keys : string list; records : Bytes.t list }
  | Erase of { eid : string; domain : int }
  | Catalog of catalog
  | Members of member list  (* 6: the new configuration, whole (its learners marked) *)

(* a database added or dropped while the cluster runs (5: 1 add or 2 drop, memory 0 or 1, its name): applied by every
   server in the log's order (Net: opened or closed and removed, DATA/databases.toml written), as etcd adds a range
   and CockroachDB splits one through their logs. A database added takes the id [added_id] of its name and its
   entry's index: the same on every server, and never an id of a database of that name dropped before (whose
   frames an older part of the log may hold) *)
and catalog = Add of { cname : string; cmemory : bool } | Drop of string

let added_id cluster name index = database_id cluster (name ^ "\000" ^ string_of_int index)

let encode_catalog c =
  let b = Buffer.create 32 in
  Buffer.add_char b '\005';
  (match c with
   | Add { cname; cmemory } -> Buffer.add_char b '\001'; Buffer.add_char b (if cmemory then '\001' else '\000'); Codec.put_string b cname
   | Drop n -> Buffer.add_char b '\002'; Buffer.add_char b '\000'; Codec.put_string b n);
  Buffer.to_bytes b

let encode_members ms =
  let b = Buffer.create 128 in
  Buffer.add_char b '\006';
  put_members b ms;
  Buffer.to_bytes b

let encode_frame id frame =
  let b = Bytes.create (17 + Bytes.length frame) in
  Bytes.set b 0 '\001';
  Bytes.blit_string id 0 b 1 16;
  Bytes.blit frame 0 b 17 (Bytes.length frame);
  b

let piece_head = 33

let encode_piece id ~total ~off frame len =
  let b = Bytes.create (piece_head + len) in
  Bytes.set b 0 '\002';
  Bytes.blit_string id 0 b 1 16;
  Bytes.set_int64_le b 17 (Int64.of_int total);
  Bytes.set_int64_le b 25 (Int64.of_int off);
  Bytes.blit frame off b piece_head len;
  b

let encode_records id ~keys records =
  let b = Buffer.create (64 + List.fold_left (fun a r -> a + Bytes.length r + 4) 0 records) in
  Buffer.add_char b '\003';
  Buffer.add_string b id;
  Codec.put_varint b (List.length keys);
  List.iter (Buffer.add_string b) keys;
  Codec.put_varint b (List.length records);
  List.iter (fun r -> Codec.put_varint b (Bytes.length r); Buffer.add_bytes b r) records;
  Buffer.to_bytes b

let encode_erase id domain =
  let b = Buffer.create 32 in
  Buffer.add_char b '\004';
  Buffer.add_string b id;
  Codec.put_varint b domain;
  Buffer.to_bytes b

(* a key entry of the vault's keys file: 112 bytes (Vault) *)
let key_bytes = 112

(* a journal frame's header and trailer (Journal: 28 and 16 bytes); the longest frame a piece may say it belongs to *)
let frame_head = 28
let max_total = frame_limit + frame_head + 16

let decode_entry d =
  let n = Bytes.length d in
  if n = 0 then Some Noop
  else if n > 17 && Bytes.get d 0 = '\001' then Some (Frame (Bytes.sub_string d 1 16, Bytes.sub d 17 (n - 17)))
  else if n > piece_head && Bytes.get d 0 = '\002' then begin
    let total = Int64.to_int (Bytes.get_int64_le d 17) and off = Int64.to_int (Bytes.get_int64_le d 25) in
    if total < 1 || total > max_total || off < 0 || off > total - (n - piece_head) then None
    else Some (Piece { pid = Bytes.sub_string d 1 16; total; off; data = Bytes.sub d piece_head (n - piece_head) })
  end
  else if n > 1 && Bytes.get d 0 = '\006' then begin
    let r = Codec.reader d 1 (n - 1) in
    match get_members r with
    | ms when r.pos = r.stop -> Some (Members ms)
    | _ -> None
    | exception Codec.Short -> None
  end
  else if n > 3 && Bytes.get d 0 = '\005' then begin
    let r = Codec.reader d 3 (n - 3) in
    match Bytes.get d 1, Bytes.get d 2, Codec.get_string r with
    | '\001', m, cname when r.pos = r.stop && (m = '\000' || m = '\001') && Config.valid_name cname -> Some (Catalog (Add { cname; cmemory = m = '\001' }))
    | '\002', '\000', name when r.pos = r.stop && Config.valid_name name -> Some (Catalog (Drop name))
    | _ -> None
    | exception Codec.Short -> None
  end
  else if n > 17 && (Bytes.get d 0 = '\003' || Bytes.get d 0 = '\004') then begin
    let id = Bytes.sub_string d 1 16 in
    let r = Codec.reader d 17 (n - 17) in
    match
      if Bytes.get d 0 = '\004' then Erase { eid = id; domain = Codec.get_varint r }
      else begin
        let nk = Codec.get_varint r in
        if nk > (r.stop - r.pos) / key_bytes then raise Codec.Short;
        let keys = List.init nk (fun _ -> let k = Bytes.sub_string r.buf r.pos key_bytes in r.pos <- r.pos + key_bytes; k) in
        let nr = Codec.get_varint r in
        if nr > r.stop - r.pos then raise Codec.Short;
        let records =
          List.init nr (fun _ ->
              let len = Codec.get_varint r in
              if len > r.stop - r.pos then raise Codec.Short;
              let x = Bytes.sub r.buf r.pos len in
              r.pos <- r.pos + len;
              x)
        in
        Records { rid = id; keys; records }
      end
    with
    | e when r.pos = r.stop -> Some e
    | _ -> None
    | exception Codec.Short -> None
  end
  else None

(* the sequences of pieces not whole yet, by database: from the entry of the first piece, of its term *)
type seq = { sfirst : int; sterm : int; stotal : int; mutable snext : int }

(* entry [i] of term [tm] seen, in the log's order: Some the sequence it makes whole *)
let track (open_ : (string, seq) Hashtbl.t) i tm (e : entry) =
  Hashtbl.filter_map_inplace (fun _ q -> if q.sterm < tm then None else Some q) open_;
  match e with
  | Noop | Records _ | Erase _ | Catalog _ | Members _ -> None
  | Frame (id, _) -> Hashtbl.remove open_ id; None
  | Piece p ->
    let len = Bytes.length p.data in
    if p.off = 0 then begin
      let q = { sfirst = i; sterm = tm; stotal = p.total; snext = len } in
      if len = p.total then (Hashtbl.remove open_ p.pid; Some q) else (Hashtbl.replace open_ p.pid q; None)
    end
    else (
      match Hashtbl.find_opt open_ p.pid with
      | Some q when q.sterm = tm && q.snext = p.off && q.stotal = p.total ->
        q.snext <- q.snext + len;
        if q.snext = q.stotal then (Hashtbl.remove open_ p.pid; Some q) else None
      | _ -> Hashtbl.remove open_ p.pid; None)

(* the first entry a sequence not whole needs (max_int: none): the log is not cut, and no copy is made, past it *)
let open_first open_ = Hashtbl.fold (fun _ q m -> min m q.sfirst) open_ max_int

(* the frame of the pieces in entries [from, upto], of [total] bytes. [pend]: the entries given to the disk and not
   written yet, which come first (the disk may still hold older ones there, that a truncation queued will remove);
   [get]: an entry, wherever it is *)
let assemble rlog ~pend ~get ~from ~upto ~total =
  let b = Bytes.create total in
  let have = ref from in
  let put i d =
    if i = !have then
      match decode_entry (match pend i with Some (_, d') -> d' | None -> d) with
      | Some (Piece p) -> Bytes.blit p.data 0 b p.off (Bytes.length p.data); incr have
      | _ -> raise (Raftlog.Damaged (Printf.sprintf "entry %d is not the piece of a frame its sequence says" i))
  in
  (* the older ones by rounds, each round read once; those the log does not hold yet by [get] *)
  Raftlog.iter rlog ~from ~upto (fun i _ d -> put i d);
  while !have <= upto do
    match get !have with
    | Some (_, d) -> put !have d
    | None -> raise (Raftlog.Damaged (Printf.sprintf "the log lacks entry %d, a piece of a frame" !have))
  done;
  b

(* ---- messages ---- *)

let put_msg b (m : Raft.msg) data =
  let v = Codec.put_varint b and bool x = Codec.put_varint b (if x then 1 else 0) in
  match m with
  | Pre_vote x -> Buffer.add_uint8 b 1; v x.term; v x.last_index; v x.last_term
  | Pre_vote_reply x -> Buffer.add_uint8 b 2; v x.term; bool x.granted
  | Vote x -> Buffer.add_uint8 b 3; v x.term; v x.last_index; v x.last_term
  | Vote_reply x -> Buffer.add_uint8 b 4; v x.term; bool x.granted
  | Append x ->
    Buffer.add_uint8 b 5; v x.term; v x.seq; v x.prev_index; v x.prev_term; v x.commit; v x.floor;
    v (Array.length x.terms);
    Array.iteri (fun k tm -> v tm; v (Bytes.length data.(k)); Buffer.add_bytes b data.(k)) x.terms
  | Append_reply x -> Buffer.add_uint8 b 6; v x.term; v x.seq; bool x.ok; v x.index
  | Snap x -> Buffer.add_uint8 b 7; v x.term; v x.seq; v x.index; v x.index_term; v x.commit; v x.floor
  | Ask -> Buffer.add_uint8 b 8
  | State x -> Buffer.add_uint8 b 9; v x.term; v x.last_index; bool x.fresh
  | Timeout_now x -> Buffer.add_uint8 b 10; v x.term
  | Vote_now x -> Buffer.add_uint8 b 11; v x.term; v x.last_index; v x.last_term
  | Fetch_entries x -> Buffer.add_uint8 b 12; v x.from
  | Entries x ->
    Buffer.add_uint8 b 13; v x.prev_index; v x.prev_term; v x.commit;
    v (Array.length x.terms);
    Array.iteri (fun k tm -> v tm; v (Bytes.length data.(k)); Buffer.add_bytes b data.(k)) x.terms
  | Read_index x -> Buffer.add_uint8 b 14; v x.ctx
  | Read_index_reply x -> Buffer.add_uint8 b 15; v x.ctx; v x.index; bool x.ok

let max_entries = 1 lsl 20

(* a message from a peer, checked as it is decoded (Codec.Short when it does not decode) *)
let get_msg (r : Codec.reader) : Raft.msg * Bytes.t array =
  let v () = Codec.get_varint r in
  let bool () = match v () with 0 -> false | 1 -> true | _ -> raise Codec.Short in
  if r.pos >= r.stop then raise Codec.Short;
  let tag = Bytes.get_uint8 r.buf r.pos in
  r.pos <- r.pos + 1;
  match tag with
  | 1 -> let term = v () in let last_index = v () in let last_term = v () in Pre_vote { term; last_index; last_term }, [||]
  | 2 -> let term = v () in let granted = bool () in Pre_vote_reply { term; granted }, [||]
  | 3 -> let term = v () in let last_index = v () in let last_term = v () in Vote { term; last_index; last_term }, [||]
  | 4 -> let term = v () in let granted = bool () in Vote_reply { term; granted }, [||]
  | 5 ->
    let term = v () in
    let seq = v () in
    let prev_index = v () in
    let prev_term = v () in
    let commit = v () in
    let floor = v () in
    let n = v () in
    if n > max_entries || n > r.stop - r.pos then raise Codec.Short;
    let terms = Array.make n 0 and data = Array.make n Bytes.empty in
    for k = 0 to n - 1 do
      terms.(k) <- v ();
      let len = v () in
      if len > r.stop - r.pos then raise Codec.Short;
      data.(k) <- Bytes.sub r.buf r.pos len;
      r.pos <- r.pos + len
    done;
    Append { term; seq; prev_index; prev_term; terms; sizes = Array.map Bytes.length data; commit; floor }, data
  | 6 -> let term = v () in let seq = v () in let ok = bool () in let index = v () in Append_reply { term; seq; ok; index }, [||]
  | 7 ->
    let term = v () in
    let seq = v () in
    let index = v () in
    let index_term = v () in
    let commit = v () in
    let floor = v () in
    Snap { term; seq; index; index_term; commit; floor }, [||]
  | 8 -> Ask, [||]
  | 9 -> let term = v () in let last_index = v () in let fresh = bool () in State { term; last_index; fresh }, [||]
  | 10 -> let term = v () in Timeout_now { term }, [||]
  | 12 -> let from = v () in Fetch_entries { from }, [||]
  | 13 ->
    let prev_index = v () in
    let prev_term = v () in
    let commit = v () in
    let n = v () in
    if n > max_entries || n > r.stop - r.pos then raise Codec.Short;
    let terms = Array.make n 0 and data = Array.make n Bytes.empty in
    for k = 0 to n - 1 do
      terms.(k) <- v ();
      let len = v () in
      if len > r.stop - r.pos then raise Codec.Short;
      data.(k) <- Bytes.sub r.buf r.pos len;
      r.pos <- r.pos + len
    done;
    Entries { prev_index; prev_term; terms; sizes = Array.map Bytes.length data; commit }, data
  | 11 -> let term = v () in let last_index = v () in let last_term = v () in Vote_now { term; last_index; last_term }, [||]
  | 14 -> let ctx = v () in Read_index { ctx }, [||]
  | 15 -> let ctx = v () in let index = v () in let ok = bool () in Read_index_reply { ctx; index; ok }, [||]
  | _ -> raise Codec.Short

(* ---- the node ---- *)

type db = { name : string; id : string; live : Engine.live; files : Files.cell }

type op =
  | Put of { gen : int; first : int; entries : (int * Bytes.t) list; commit : int }
      (* [commit]: the commit index when the entries were given, the round's hint: it covers only entries that no
         truncation can remove (the commit index of a later moment may name entries that replaced these) *)
  | Trunc of { gen : int; at : int; prev_term : int }

type out = {
  oname : string;  (* the peer's name: its address is looked up at each connection (Raft.t's members may move) *)
  oq : (Raft.msg * float) Queue.t;
  om : Mutex.t;
  oc : Condition.t;
  mutable link : Replica.link option;
  mutable thread : Thread.t option;
  mutable spoke : int;  (* the peer protocol of the newest link to it (0: not reached since this server started) *)
}

type t = {
  cfg : Config.t;
  mutable names : string array;  (* the servers this one knows, by Raft's index (its slots; under [m]) *)
  ids : (string, int) Hashtbl.t;  (* the reverse *)
  info : (string, Config.peer) Hashtbl.t;  (* their addresses (cluster.toml's, the members', those peers told) *)
  me : int;
  lease : bool;  (* [cluster] lease: reads on the leader under its lease, read indexes answered from it *)
  mutable mbase : int * member list;  (* the configuration before the log's entries: DATA/raft/members or cluster.toml *)
  mutable mlog : (int * member list) list;  (* those of the log's entries, newest first (the core's, with addresses) *)
  mutable applied_members : int * member list;  (* the newest applied: DATA/raft/members *)
  mutable left_out : bool;  (* a configuration applied left this server out, after one that named it (DATA/raft/removed) *)
  rwait : (int, (int, unit) result option ref) Hashtbl.t;  (* reads waiting for their index, by context *)
  mutable rctx : int;
  mutable reading : int;  (* the reads waiting (for their index, or for the apply to reach it) *)
  m : Mutex.t;  (* the core *)
  core : Raft.t;
  rlog : Raftlog.t;
  dbs : (string, db) Hashtbl.t;  (* by id: the apply thread's (a database added or dropped there) *)
  db_list : db list Atomic.t;
  retired : (string, unit) Hashtbl.t;  (* the ids of the databases dropped: their entries still in the log skipped *)
  term_a : int Atomic.t;  (* the term, read without the core's lock (a memory database's gate: Net) *)
  mutable on_catalog : index:int -> catalog -> (bool, string) result;
      (* a committed catalog entry applied (Net): the database opened or closed and removed here; Ok false: the
         server stops meanwhile (the entry is applied again at its next start) *)
  (* proposals waiting for their commit: by index, with the term they were proposed in *)
  waiters : (int, int * (unit, Engine.error) result option ref) Hashtbl.t;
  wc : Condition.t;
  (* the disk *)
  dq : op Queue.t;
  dm : Mutex.t;
  dc : Condition.t;
  pend : (int, int * Bytes.t) Hashtbl.t;  (* entries given to the disk, not yet in the log: for the senders *)
  pm : Mutex.t;
  (* the state machine *)
  applied : int Atomic.t;
  ac : Condition.t;  (* the apply thread waits under m *)
  serve_until : int Atomic.t;  (* reads and writes served here until this time (ms): the lease of a ready leader *)
  mutable outs : out option array;  (* by slot, made when a message first goes there *)
  stopping : bool Atomic.t;
  mutable threads : Thread.t list;
  mutable failed : string option;  (* the disk failed, or a frame did not apply: the server stops *)
  streams : (string, Replica.link list) Hashtbl.t;  (* the peers' connections to this server, by name *)
  sm : Mutex.t;
  mutable damage : string option;
  seqs : (string, seq) Hashtbl.t;  (* the apply thread's sequences of pieces not whole *)
  mutable redo : int list;  (* the vault entries up to the applied index at the start: applied again first *)
  stable : int Atomic.t;
      (* the newest applied index with no sequence of pieces open after it: a copy is made there, and the log is cut
         behind it, never inside a frame's pieces (an applied index and the sequences read apart could be of two
         moments: the apply thread advances one after the other) *)
  fetching : bool Atomic.t;  (* a copy of the databases is being taken from a peer *)
  mutable fetch_after : float;  (* the next try after a refused or broken one (under sm) *)
  mutable fetch_wait : float;
  mutable fetch_note : string;  (* what the last try did, for cepheus status *)
  mutable files_note : string;  (* a vault entry this server cannot apply yet, for cepheus status *)
}

let fail t m =
  Mutex.protect t.sm (fun () -> if t.failed = None then (t.failed <- Some m; log "%s" m))

let state t =
  let c = t.core in
  { Raftlog.term = c.term; vote = (if c.vote >= 0 then t.names.(c.vote) else ""); repair = c.repair }

let disk_push t op = Mutex.protect t.dm (fun () -> Queue.push op t.dq; Condition.signal t.dc)

(* ---- the servers, by slot (under [t.m]) ---- *)

(* the slot of server [name]: Raft's index for it, given once and kept while the process runs *)
let slot t name =
  match Hashtbl.find_opt t.ids name with
  | Some k -> k
  | None ->
    let k = Array.length t.names in
    t.names <- Array.append t.names [| name |];
    Hashtbl.replace t.ids name k;
    t.outs <- Array.append t.outs [| None |];
    k

(* an address learned: one known already is kept (cluster.toml's, or a configuration's) *)
let learn t (m : member) = if m.mname <> t.cfg.me && not (Hashtbl.mem t.info m.mname) then Hashtbl.replace t.info m.mname (peer_of_member m)

let peer_info t name = Hashtbl.find_opt t.info name

let conf_of t (ms : member list) =
  { Raft.voters = List.filter_map (fun m -> if m.learner then None else Some (slot t m.mname)) ms;
    learners = List.filter_map (fun m -> if m.learner then Some (slot t m.mname) else None) ms }

(* the configuration in force: the newest of the log, or the one before it *)
let latest t = match t.mlog with (_, ms) :: _ -> ms | [] -> snd t.mbase

(* the configuration at index [i] *)
let members_at t i = match List.find_opt (fun (j, _) -> j <= i) t.mlog with Some (_, ms) -> ms | None -> snd t.mbase

(* the configuration of entry [index] stored: in force from now on, here and in the core; a member's address is that
   of the newest configuration that names it *)
let set_members t index ms =
  List.iter (fun m -> if m.mname <> t.cfg.me then Hashtbl.replace t.info m.mname (peer_of_member m)) ms;
  t.mlog <- (index, ms) :: List.filter (fun (j, _) -> j < index) t.mlog;
  Raft.set_conf t.core (now ()) index (conf_of t ms)

(* this server waits to join: no configuration names it yet *)
let joining t = not (List.exists (fun m -> m.mname = t.cfg.me) (latest t)) && fst t.mbase = 0 && snd t.mbase = [] && t.mlog = []

(* a configuration was committed and applied that leaves this server out, after one that named it *)
let removed t = t.left_out

let removed_path data = Filename.concat (Filename.concat data "raft") "removed"

(* a peer this server takes a Raft stream or a copy from: one some configuration or cluster.toml names (any of the
   cluster's CA while it waits to join: it knows no one yet) *)
let known t name = name <> t.cfg.me && Mutex.protect t.m (fun () -> Hashtbl.mem t.info name || joining t)

(* the sender of a peer, made when a message first goes there (its thread: [send_loop], below) *)
let spawn_sender : (t -> int -> out -> unit) ref = ref (fun _ _ _ -> ())

let out_for t k =
  match t.outs.(k) with
  | Some o -> Some o
  | None when k = t.me || Atomic.get t.stopping || not (Hashtbl.mem t.info t.names.(k)) -> None
  | None ->
    let o = { oname = t.names.(k); oq = Queue.create (); om = Mutex.create (); oc = Condition.create (); link = None; thread = None; spoke = 0 } in
    t.outs.(k) <- Some o;
    !spawn_sender t k o;
    Some o

(* under [t.m]: the peer protocol server [name] spoke at this server's newest link to it (0: not reached yet) *)
let spoke t name = match Hashtbl.find_opt t.ids name with Some k -> (match t.outs.(k) with Some o -> o.spoke | None -> 0) | None -> 0

(* a read's outcome *)
let resolve_read t ctx x =
  match Hashtbl.find_opt t.rwait ctx with
  | Some r -> r := Some x; Hashtbl.remove t.rwait ctx; Condition.broadcast t.wc
  | None -> ()

(* the proposals up to index [upto] resolved: committed if the committed entry there is theirs (the same term: two
   leaders never share a term), else replaced by another leader's (Error: applied once or not at all) *)
let resolve_waiters t upto =
  let hit = ref false in
  Hashtbl.filter_map_inplace
    (fun i (tm, r) ->
      if i <= upto then begin
        r := Some (if i <= t.core.commit && Raft.term_at t.core i = tm then Ok () else Error Engine.not_leader);
        hit := true;
        None
      end
      else Some (tm, r))
    t.waiters;
  if !hit then Condition.broadcast t.wc

let ready_locked t = Raft.ready t.core && Atomic.get t.applied >= t.core.noop

(* under [t.m]: until when this server serves (a ready leader's lease), for [lead]'s fast path *)
let refresh t =
  Atomic.set t.serve_until (if not (ready_locked t) then 0 else if t.lease then Raft.lease_until t.core (now ()) else max_int);
  Atomic.set t.term_a t.core.term

(* carries out Raft's effects, in order, under [t.m]; [msg]: the terms and bytes of the Append just received *)
let rec run ?(msg = ([||], [||])) t =
  run_effects ~msg t;
  refresh t

and run_effects ~msg t =
  List.iter
    (fun (e : Raft.action) ->
      match e with
      | Save -> (
        match Raftlog.save_state t.rlog (state t) with
        | () -> ()
        | exception Disk.Io m -> fail t ("the Raft state could not be written: " ^ m))
      | Truncate i ->
        t.mlog <- List.filter (fun (j, _) -> j < i) t.mlog;
        Mutex.protect t.pm (fun () -> Hashtbl.filter_map_inplace (fun j x -> if j >= i then None else Some x) t.pend);
        disk_push t (Trunc { gen = t.core.gen; at = i; prev_term = Raft.term_at t.core (i - 1) })
      | Store { first; skip; count } ->
        let terms, data = msg in
        let entries = List.init count (fun k -> terms.(skip + k), data.(skip + k)) in
        Mutex.protect t.pm (fun () -> List.iteri (fun k x -> Hashtbl.replace t.pend (first + k) x) entries);
        disk_push t (Put { gen = t.core.gen; first; entries; commit = t.core.commit });
        (* a configuration is in force once in the log (thesis 4.1) *)
        List.iteri (fun k (_, d) -> match decode_entry d with Some (Members ms) -> set_members t (first + k) ms | _ -> ()) entries
      | Send (k, m) -> (
        match out_for t k with
        | None -> ()
        | Some o ->
          Mutex.protect o.om (fun () ->
              (* a peer that does not take its messages: the oldest go (Raft sends again what matters) *)
              if Queue.length o.oq >= 4096 then Queue.clear o.oq;
              Queue.push (m, Unix.gettimeofday ()) o.oq;
              Condition.signal o.oc))
      | Read_ready { ctx; index } -> resolve_read t ctx (Ok index)
      | Read_failed ctx -> resolve_read t ctx (Error ())
      | Commit i ->
        resolve_waiters t i;
        Condition.broadcast t.ac
      | Lead ->
        (* the no-op of this term: stored (and read by the senders) as any entry *)
        let x = t.core.term, Bytes.empty in
        Mutex.protect t.pm (fun () -> Hashtbl.replace t.pend t.core.noop x);
        disk_push t (Put { gen = t.core.gen; first = t.core.noop; entries = [ x ]; commit = t.core.commit });
        log "leader of term %d (its first entry is %d)" t.core.term t.core.noop
      | Unlead ->
        (* every proposal resolved: those committed with their own entry, the others not *)
        resolve_waiters t max_int;
        log "no longer the leader (term %d)" t.core.term
      | Fetch k -> start_fetch t k)
    (Raft.drain t.core)

(* a copy of the databases from peer k (it leads), unless one is under way or the last one failed lately; on its
   commit the server stops and starts again on it *)
and start_fetch t k =
  let go = Mutex.protect t.sm (fun () -> Unix.gettimeofday () >= t.fetch_after) && Atomic.compare_and_set t.fetching false true in
  if go then begin
    match peer_info t t.names.(k) with
    | None -> Atomic.set t.fetching false
    | Some peer ->
    log "Raft: this server's log ends before %s's log start: it takes a copy of the databases from it" peer.pname;
    ignore
      (Thread.create
         (fun () ->
           let outcome =
             try
             match Replica.connect t.cfg peer with
             | Error m -> Catchup.Refused (Printf.sprintf "the copy from %s: %s" peer.pname m)
             | Ok l when l.pv < 3 -> Replica.close_link l; Catchup.Refused (peer.pname ^ " speaks peer protocol 2, which has no copy: upgrade it")
             | Ok l ->
               Fun.protect ~finally:(fun () -> Replica.close_link l) (fun () ->
                   Replica.timeouts l.fd 30.0;
                   let id_of name = database_id t.cfg.id name in
                   let published name =
                     match List.find_opt (fun d -> d.name = name) (Atomic.get t.db_list) with Some d -> (Atomic.get d.live.e.published).group | None -> 0
                   in
                   let decide x term = Mutex.protect t.m (fun () -> let r = Raft.install t.core ~index:x ~term in run t; r) in
                   Catchup.fetch t.cfg ~source:peer.pname ~id_of ~published ~decide ~send:(fun b -> Replica.send l ~kind:Replica.k_copy b)
                     ~next:(fun () -> Replica.next_frame l))
             with e -> Catchup.Refused (Printf.sprintf "the copy from %s failed: %s" peer.pname (Printexc.to_string e))
           in
           let note m = Mutex.protect t.sm (fun () -> t.fetch_note <- m) in
           (match outcome with
            | Catchup.Installed x ->
              note (Printf.sprintf "a copy at index %d from %s, installed at the restart" x peer.pname);
              log "Raft: the copy of %s's databases at index %d is whole and checked: this server starts again on it" peer.pname x;
              Atomic.set restart true;
              Unix.kill (Unix.getpid ()) Sys.sigterm
            | Catchup.Dropped x ->
              note (Printf.sprintf "a copy at index %d from %s, not needed (this log holds its entry)" x peer.pname);
              log "Raft: the copy of %s's databases at index %d is not needed: this log holds its entry" peer.pname x
            | Catchup.Refused m when Mutex.protect t.m (fun () -> t.core.inert) ->
              (* decided, then not committed (the disk failed meanwhile): the server starts again as it was *)
              note m;
              log "Raft: %s; this server starts again" m;
              Atomic.set restart true;
              Unix.kill (Unix.getpid ()) Sys.sigterm
            | Catchup.Refused m ->
              note m;
              log "Raft: %s" m;
              Mutex.protect t.sm (fun () ->
                  t.fetch_wait <- min 30. (max 1. (2. *. t.fetch_wait));
                  t.fetch_after <- Unix.gettimeofday () +. t.fetch_wait));
           (match outcome with Catchup.Refused _ -> () | _ -> Mutex.protect t.sm (fun () -> t.fetch_wait <- 0.));
           Atomic.set t.fetching false)
         ())
  end

let entry t i =
  match Mutex.protect t.pm (fun () -> Hashtbl.find_opt t.pend i) with
  | Some x -> Some x
  | None -> Raftlog.read t.rlog i

(* ---- the disk thread ---- *)

let disk_loop t () =
  let go = ref true in
  while !go do
    let ops =
      Mutex.protect t.dm (fun () ->
          while Queue.is_empty t.dq && not (Atomic.get t.stopping) do Condition.wait t.dc t.dm done;
          let l = List.of_seq (Queue.to_seq t.dq) in
          Queue.clear t.dq;
          l)
    in
    if ops = [] then go := false
    else
      (* consecutive puts of one generation: one round, of 8 MiB at most (a frame's pieces are not one round of
         its whole size: the round is encoded in memory) *)
      let bytes = List.fold_left (fun n (_, d) -> n + Bytes.length d) 0 in
      let rec merge acc = function
        | Put a :: Put b :: rest when a.gen = b.gen && b.first = a.first + List.length a.entries && bytes a.entries + bytes b.entries <= 8 lsl 20 ->
          merge acc (Put { a with entries = a.entries @ b.entries; commit = max a.commit b.commit } :: rest)
        | x :: rest -> merge (x :: acc) rest
        | [] -> List.rev acc
      in
      List.iter
        (fun op ->
          if t.failed = None then
            match op with
            | Put { gen; first; entries; commit } -> (
              match Raftlog.append t.rlog ~first ~commit entries with
              | () ->
                let last = first + List.length entries - 1 in
                Mutex.protect t.pm (fun () ->
                    List.iteri
                      (fun k (_, d) -> match Hashtbl.find_opt t.pend (first + k) with Some (_, d') when d' == d -> Hashtbl.remove t.pend (first + k) | _ -> ())
                      entries);
                Mutex.protect t.m (fun () -> Raft.persisted t.core ~gen last; run t)
              | exception Disk.Io m -> fail t ("the Raft log could not be written: " ^ m)
              | exception Invalid_argument m -> fail t ("the Raft log: " ^ m))
            | Trunc { at; prev_term; _ } -> (
              match Raftlog.truncate t.rlog at ~prev_term with
              | () -> ()
              | exception (Disk.Io m | Raftlog.Damaged m) -> fail t ("the Raft log could not be cut: " ^ m)))
        (merge [] ops)
  done

(* ---- the senders ---- *)

let close_out o = Option.iter Replica.close_link o.link; o.link <- None

(* what a Raft stream begins with (peer protocol 7): the sender's newest configuration, with itself, so that a server
   that does not know it yet (one that waits to join, one that missed a change) can answer it *)
let stream_hello t =
  let b = Buffer.create 128 in
  Mutex.protect t.m (fun () ->
      let ms = latest t in
      let me =
        match List.find_opt (fun (p : Config.peer) -> p.pname = t.cfg.me) t.cfg.peers, List.find_opt (fun m -> m.mname = t.cfg.me) ms with
        | _, Some _ -> []
        | Some p, None -> [ { mname = p.pname; maddress = p.address; mclients = Some (Config.client_address t.cfg p); learner = true } ]
        | None, None -> []
      in
      put_members b (me @ ms));
  b

let open_out t k o =
  match Mutex.protect t.m (fun () -> peer_info t o.oname) with
  | None -> Error "no address is known for it"
  | Some peer ->
  match Replica.connect t.cfg peer with
  | Error m -> Error m
  | Ok l -> (
    match Replica.send l ~kind:Replica.k_raft (if l.pv >= 7 then stream_hello t else Buffer.create 1); Replica.expect l Replica.k_raft with
    | Ok _ -> Replica.timeouts l.fd 5.0; Ok l
    | Error (c, m) -> Replica.close_link l; Error (c ^ ": " ^ m)
    | exception (Replica.Broken m) -> Replica.close_link l; Error m
    | exception Codec.Short -> Replica.close_link l; Error "a bad reply"
    | exception e -> Replica.close_link l; ignore k; Error (Printexc.to_string e))

(* an Append's entries' bytes, if the log still holds them as the message says (a follower's log may have been cut) *)
let append_data t (m : Raft.msg) =
  match m with
  | Append { prev_index; terms; _ } | Entries { prev_index; terms; _ } -> (
    match
      Array.mapi
        (fun j tm ->
          match entry t (prev_index + 1 + j) with
          | Some (tm', d) when tm' = tm -> d
          | _ -> raise Exit)
        terms
    with
    | d -> Some d
    | exception Exit -> None
    | exception Raftlog.Damaged m -> fail t m; None)
  | _ -> Some [||]

(* a database of this server is wide (thing numbers past 2^31 - 1): a peer of an older protocol is sent no entry *)
let wide_any t = List.exists (fun (d : db) -> d.live.e.meta_wide) (Atomic.get t.db_list)

let send_loop t k o () =
  let said = ref "" and pause = ref 0.05 and held = ref false in
  while not (Atomic.get t.stopping) do
    let next =
      Mutex.protect o.om (fun () ->
          while Queue.is_empty o.oq && not (Atomic.get t.stopping) do Condition.wait o.oc o.om done;
          Queue.take_opt o.oq)
    in
    match next with
    | None -> ()
    | Some (m, at) ->
      (* a message older than an election timeout is stale: dropped *)
      if Unix.gettimeofday () -. at < float !election_ms /. 1000. then begin
        (match o.link with
         | Some _ -> ()
         | None -> (
           match open_out t k o with
           | Ok l ->
             o.link <- Some l;
             o.spoke <- l.pv;
             pause := 0.05;
             if !said <> "" then (log "Raft: %s reached again" o.oname; said := "")
           | Error e ->
             if e <> !said then (said := e; log "Raft: %s unreachable: %s" o.oname e);
             Mutex.protect t.m (fun () -> Raft.unreachable t.core k);
             Mutex.protect o.om (fun () -> Queue.clear o.oq);
             Thread.delay !pause;
             pause := min 1.0 (!pause *. 2.)));
        match o.link, append_data t m with
        | Some l, _ when l.pv < 3 && (match m with Raft.Ask | State _ | Timeout_now _ | Fetch_entries _ | Entries _ -> true | _ -> false) -> ()
          (* protocol 2 has none of them *)
        | Some l, _ when l.pv < 7 && (match m with Raft.Read_index _ | Read_index_reply _ -> true | _ -> false) -> ()
          (* nor protocol 6 reads by index: the read waits, then gives up (no_leader) *)
        | Some l, Some data when l.pv < 6 && Array.length data > 0 && wide_any t ->
          (* the log holds a wide database's frames (its meta file written before their proposal): held back *)
          if not !held then begin
            held := true;
            log "Raft: a database of this cluster has thing numbers past 2^31 - 1 (wide): %s speaks peer protocol %d, which cannot hold them, and is sent no entry; upgrade it" o.oname l.pv
          end
        | Some l, Some data -> (
          let b = Buffer.create 256 in
          (* a peer of protocol 2 has no Snap: the probe at the leader's start is an Append there *)
          let m =
            match m with
            | Raft.Snap x when l.pv < 3 ->
              Raft.Append { term = x.term; seq = x.seq; prev_index = x.index; prev_term = x.index_term; terms = [||]; sizes = [||]; commit = x.commit; floor = x.floor }
            | Raft.Vote_now x when l.pv < 3 -> Raft.Vote { term = x.term; last_index = x.last_index; last_term = x.last_term }
            | m -> m
          in
          put_msg b m data;
          match Replica.send l ~kind:Replica.k_msg b with
          | () -> ()
          | exception Replica.Broken e ->
            close_out o;
            if e <> !said then (said := e; log "Raft: the connection to %s broke: %s" o.oname e);
            Mutex.protect t.m (fun () -> Raft.unreachable t.core k))
        | _ -> ()
      end
  done;
  close_out o

(* ---- a peer's stream to this server ---- *)

let () = spawn_sender := fun t k o -> o.thread <- Some (Thread.create (send_loop t k o) ())

(* [hello]: what the stream began with (peer protocol 7: the sender's configuration, its addresses learned) *)
let serve_stream t name (l : Replica.link) (hello : Codec.reader) =
  if not (known t name) then Replica.send_err l "denied" "not a peer of this cluster"
  else
  let k =
    Mutex.protect t.m (fun () ->
        (if l.pv >= 7 && hello.pos < hello.stop then match get_members hello with ms -> List.iter (learn t) ms | exception Codec.Short -> ());
        slot t name)
  in
  begin
    (* a peer keeps two streams at most: an older one goes (a reconnection) *)
    Mutex.protect t.sm (fun () ->
        let old = Option.value (Hashtbl.find_opt t.streams name) ~default:[] in
        (match old with _ :: _ :: _ -> List.iter Replica.shut (List.tl old) | _ -> ());
        Hashtbl.replace t.streams name (l :: (match old with x :: _ -> [ x ] | [] -> [])));
    Replica.send l ~kind:Replica.k_raft (Buffer.create 1);
    (* the stream lives as long as the peer: no read timeout, TCP's keepalive for a vanished peer *)
    Unix.setsockopt_float l.fd Unix.SO_RCVTIMEO 0.;
    Unix.setsockopt l.fd Unix.SO_KEEPALIVE true;
    (try
       while not (Atomic.get t.stopping) do
         match Replica.next_frame l with
         | kind, _, r when kind = Replica.k_msg ->
           let m, data = get_msg r in
           if r.pos <> r.stop then raise Codec.Short;
           let terms = match m with Append x -> x.terms | Entries x -> x.terms | _ -> [||] in
           Mutex.protect t.m (fun () -> Raft.receive t.core (now ()) k m; run ~msg:(terms, data) t)
         | _ -> raise (Replica.Broken "a frame that is not a Raft message")
       done
     with
     | Replica.Broken _ -> ()
     | Codec.Short -> log "Raft: %s sent a message that does not decode: its stream is closed" name);
    Mutex.protect t.sm (fun () ->
        Hashtbl.replace t.streams name (List.filter (fun x -> x != l) (Option.value (Hashtbl.find_opt t.streams name) ~default:[])))
  end

(* ---- a peer's copy of the databases (server/catchup.ml) ---- *)

(* the databases at this server's applied index, for the peer [name]; that index pinned in the core meanwhile, so
   that the entries after it stay for the peer *)
let serve_copy t name (l : Replica.link) =
  if not (known t name) then Replica.send_err l "denied" "not a peer of this cluster"
  else begin
    let x = ref 0 in
    let pin () = Raft.pin t.core ~index:!x ~until:(now () + !Catchup.pin_ms) in
    let start () =
      Mutex.protect t.m (fun () ->
          (* never inside a frame's pieces: the copy's follower would lack its first ones *)
          x := Atomic.get t.stable;
          pin ();
          !x, Raft.term_at t.core !x)
    in
    Replica.timeouts l.fd 30.0;
    log "Raft: %s takes a copy of the databases" name;
    (try
       (* the configuration at X, as the follower's DATA/raft/members (peer protocol 7) *)
       let members = if l.pv >= 7 then Some (fun x -> Mutex.protect t.m (fun () -> encode_members_file ~index:x (members_at t x))) else None in
       Catchup.serve ~catalog:(Catalog.path t.cfg.data) ?members ~dbs:(List.map (fun d -> d.name, d.live.e.dir) (Atomic.get t.db_list)) ~start ~renew:(fun () -> Mutex.protect t.m pin)
         ~send:(fun b -> Replica.send l ~kind:Replica.k_copy b) ~error:(Replica.send_err l) ()
     with Replica.Broken m -> log "Raft: the copy for %s stopped: %s" name m)
  end

(* ---- the ticker ---- *)

let tick_loop t () =
  while not (Atomic.get t.stopping) do
    Thread.delay (float tick_ms /. 1000.);
    Mutex.protect t.m (fun () ->
        Raft.tick t.core (now ()); run t;
        (* the reads waiting see their time pass (Condition has no timed wait) *)
        if t.reading > 0 then Condition.broadcast t.wc)
  done

(* ---- the state machine ---- *)

(* a whole frame's first group, count and body length, if its header, body and trailer check (Journal.frame_parts's
   rule), its body moved to the start of the same bytes: a frame of 100 MiB is not copied once more *)
let frame_in_place b =
  let n = Bytes.length b in
  let u32 o = Int32.to_int (Bytes.get_int32_le b o) land 0xFFFFFFFF in
  if n < frame_head + 16 || u32 0 <> 0x46485043 || u32 24 <> Crc32c.bytes b 0 24 then None
  else
    let len = u32 4 in
    if len <> n - frame_head - 16 || u32 20 <> Crc32c.bytes b frame_head len then None
    else if u32 (frame_head + len) <> len || u32 (frame_head + len + 4) <> u32 20 || u32 (frame_head + len + 8) <> u32 24 || u32 (frame_head + len + 12) <> 0x54485043 then None
    else
      let first = Int64.to_int (Bytes.get_int64_le b 8) and count = u32 16 in
      if first < 1 || count < 1 then None else (Bytes.blit b frame_head b 0 len; Some (first, count, b, len))

(* the frame of a committed entry into its database (another leader's, or this one's of an earlier term); a frame
   whose bytes are this call's own ([own_bytes]) is checked in place *)
let apply_frame ?(own_bytes = false) t id frame =
  match Hashtbl.find_opt t.dbs id with
  | None when Hashtbl.mem t.retired id -> Ok ()
  | None -> Error (Printf.sprintf "a committed frame of database id %s, which this server's cluster.toml does not hold" id)
  | Some d -> (
    match if own_bytes then frame_in_place frame else Option.map (fun (f, c, b) -> f, c, b, Bytes.length b) (Journal.frame_parts frame) with
    | None -> Error (Printf.sprintf "database %s: a committed frame that does not check" d.name)
    | Some (first, count, body, len) -> (
      let r = Engine.request ([], 0, "") in
      if not (Engine.submit d.live (Engine.Apply (r, { first; count; body; len }))) then Error "the database is closed"
      else begin
        Mutex.lock r.rm;
        while r.res = None do Condition.wait r.rc r.rm done;
        Mutex.unlock r.rm;
        match Option.get r.res with Ok _ -> Files.caught_up d.files; Ok () | Error e -> Error (Printf.sprintf "database %s: a committed frame did not apply: %s" d.name (Engine.message e))
      end))

(* a frame this leader proposed in its term: its syncer writes it; the log may be cut past it only once it is in the
   journal. [head]: the frame's first bytes (its header: the first group at 8, the count at 16) *)
let await_own t id head =
  match Hashtbl.find_opt t.dbs id with
  | Some d when Bytes.length head >= frame_head ->
    let last = Int64.to_int (Bytes.get_int64_le head 8) + (Int32.to_int (Bytes.get_int32_le head 16) land 0xFFFFFFFF) - 1 in
    while (Atomic.get d.live.e.published).group < last && d.live.e.stopped = None && not (Atomic.get t.stopping) do
      Thread.delay 0.0005
    done;
    Files.caught_up d.files
  | _ -> ()

(* a vault entry into its database's vault, forced. A vault this server cannot open with the cluster's key (vault.key
   missing, or another one) or whose key does not open the entry's: tried again every 2 s, said in the log once a
   minute and in cepheus status, the entries after it waiting (the operator copies the leader's vault.key). [Ok
   false]: the server stops meanwhile (the entry is applied again at the next start) *)
let vault_retry = ref 2.0

let apply_vault t id what (f : Files.cell -> Cepheus_vault.Vault.t -> (unit, Cepheus_vault.Vault.error) result) =
  match Hashtbl.find_opt t.dbs id with
  | None when Hashtbl.mem t.retired id -> Ok true
  | None -> Error (Printf.sprintf "a committed vault entry of database id %s, which this server's cluster.toml does not hold" id)
  | Some d ->
    let said = ref neg_infinity in
    let rec go () =
      match Files.vault ~make:false d.files with
      | Ok v -> (
        match f d.files v with
        | Ok () -> Mutex.protect t.sm (fun () -> t.files_note <- ""); Ok true
        | Error (Cepheus_vault.Vault.Invalid m) -> wait m
        | Error e -> Error (Printf.sprintf "database %s: the vault could not take %s: %s" d.name what (Cepheus_vault.Vault.message e)))
      | Error m -> wait m
    and wait m =
      let note = Printf.sprintf "database %s: the vault cannot take %s yet: %s" d.name what m in
      Mutex.protect t.sm (fun () -> t.files_note <- note);
      let now = Unix.gettimeofday () in
      if now -. !said >= 60. then (said := now; log "Raft: %s; trying again every %.0f s" note !vault_retry);
      if Atomic.get t.stopping then Ok false
      else (Thread.delay !vault_retry; if Atomic.get t.stopping then Ok false else go ())
    in
    go ()

let apply_records t ~rid ~keys ~records =
  apply_vault t rid "a file's records" (fun files v ->
      let ( let* ) = Result.bind in
      let* () = if keys = [] then Ok () else Files.take_keys files v keys in
      let* () = List.fold_left (fun acc r -> let* () = acc in Cepheus_vault.Vault.add_raw v r) (Ok ()) records in
      Cepheus_vault.Vault.sync v)

let apply_erase t ~eid ~domain = apply_vault t eid (Printf.sprintf "the erasure of owner %d" domain) (fun _ v -> Cepheus_vault.Vault.erase v domain)

(* a committed configuration: DATA/raft/members written (forced) before the apply goes past it, so that a log cut
   behind it never loses it *)
let apply_members t i ms =
  match write_members t.cfg.data ~index:i ms with
  | exception (Disk.Io m | Unix.Unix_error (_, _, m) | Sys_error m) -> fail t ("the cluster's members could not be written: " ^ m)
  | () ->
    let mine l = List.exists (fun m -> m.mname = t.cfg.me) l in
    let was_member = Mutex.protect t.m (fun () -> mine (snd t.applied_members)) in
    Mutex.protect t.m (fun () -> t.applied_members <- (i, ms));
    log "Raft: the cluster's members at index %d: %s" i (describe_members ms);
    (* left out: said in DATA/raft/removed, so that it still says so after a restart *)
    (try
       if mine ms then (if t.left_out then (Unix.unlink (removed_path t.cfg.data); t.left_out <- false))
       else if was_member then begin
         Replica.write_private (removed_path t.cfg.data) (string_of_int i);
         t.left_out <- true;
         log "Raft: this server is no longer a member of the cluster (index %d): it serves nothing; stop it" i
       end
     with Unix.Unix_error _ | Sys_error _ -> ())

let apply_loop t () =
  (* the vault entries up to the point the apply starts from: applied again (they may not have been before a crash:
     the commit hint passes what was applied) *)
  List.iter
    (fun i ->
      if t.failed = None && not (Atomic.get t.stopping) then
        match Option.map (fun (_, d) -> decode_entry d) (entry t i) with
        | Some (Some (Records { rid; keys; records })) -> (match apply_records t ~rid ~keys ~records with Error m -> fail t m | Ok _ -> ())
        | Some (Some (Erase { eid; domain })) -> (match apply_erase t ~eid ~domain with Error m -> fail t m | Ok _ -> ())
        | _ -> ()
        | exception Raftlog.Damaged m -> fail t m)
    t.redo;
  t.redo <- [];
  while not (Atomic.get t.stopping) && t.failed = None do
    let upto =
      Mutex.protect t.m (fun () ->
          while t.core.commit <= Atomic.get t.applied && not (Atomic.get t.stopping) do Condition.wait t.ac t.m done;
          t.core.commit)
    in
    let i = ref (Atomic.get t.applied + 1) in
    let stopped = ref false in
    while !i <= upto && t.failed = None && (not !stopped) && not (Atomic.get t.stopping) do
      (match entry t !i with
       | None -> fail t (Printf.sprintf "the Raft log lacks committed entry %d" !i)
       | Some (term, d) -> (
         let own () = Mutex.protect t.m (fun () -> t.core.role = Raft.Leader && term = t.core.term) in
         match decode_entry d with
         | None -> fail t (Printf.sprintf "committed entry %d is of an unknown kind" !i)
         | Some e -> (
           let whole = track t.seqs !i term e in
           match e, whole with
           | Noop, _ -> ()
           | Records { rid; keys; records }, _ -> (
             match apply_records t ~rid ~keys ~records with Ok true -> () | Ok false -> stopped := true | Error m -> fail t m)
           | Erase { eid; domain }, _ -> (
             match apply_erase t ~eid ~domain with Ok true -> () | Ok false -> stopped := true | Error m -> fail t m)
           | Catalog c, _ -> ( match t.on_catalog ~index:!i c with Ok true -> () | Ok false -> stopped := true | Error m -> fail t m)
           | Members ms, _ -> apply_members t !i ms
           | Frame (id, frame), _ -> if own () then await_own t id frame else (match apply_frame t id frame with Ok () -> () | Error m -> fail t m)
           | Piece _, None -> ()
           | Piece p, Some q ->
             if own () then (match entry t q.sfirst with Some (_, d0) -> await_own t p.pid (Bytes.sub d0 piece_head (min frame_head (Bytes.length d0 - piece_head))) | None -> ())
             else
               match assemble t.rlog ~pend:(fun j -> Mutex.protect t.pm (fun () -> Hashtbl.find_opt t.pend j)) ~get:(entry t) ~from:q.sfirst ~upto:!i ~total:q.stotal with
               | frame -> (match apply_frame ~own_bytes:true t p.pid frame with Ok () -> () | Error m -> fail t m)
               | exception Raftlog.Damaged m -> fail t m))
       | exception Raftlog.Damaged m -> fail t m);
      if t.failed = None && not !stopped then begin
        Atomic.set t.applied !i;
        if Hashtbl.length t.seqs = 0 then Atomic.set t.stable !i
      end;
      incr i
    done;
    Mutex.protect t.m (fun () -> refresh t; Condition.broadcast t.wc);
    (* an entry left for the next start (the server stops): no busy loop meanwhile *)
    if !stopped then Thread.delay 0.05
  done

(* ---- what the server asks ---- *)

(* None: this server serves reads and writes now (the leader, ready, under its lease); else the code, why, and the
   leader's address for programs ("" if none is known) *)
let lead t () =
  if now () < Atomic.get t.serve_until then None
  else
  Mutex.protect t.m (fun () ->
      let c = t.core in
      let address name = match peer_info t name with Some p -> Config.client_address t.cfg p | None -> "" in
      if removed t then
        (* left out of the cluster: its programs go to a member *)
        let other = List.find_opt (fun m -> not m.learner) (snd t.applied_members) in
        Some ("not_leader", "this server is no longer a member of its cluster (cepheus cluster remove): ask a member",
              match other with Some m -> address m.mname | None -> "")
      else if c.role = Raft.Leader then
        if ready_locked t && ((not t.lease) || now () < Raft.lease_until c (now ())) then None
        else Some ("no_leader", "the leader is not ready yet (its first entry is being committed, or a majority did not answer lately): try again", "")
      else if c.leader >= 0 then begin
        let name = t.names.(c.leader) in
        let a = address name in
        Some ("not_leader", Printf.sprintf "this server follows the leader %s, at %s: ask it" name a, a)
      end
      else Some ("no_leader", "no leader now (an election is under way): try again", ""))

(* ---- reads on any member (ReadIndex, Ongaro's thesis 6.4) ---- *)

(* Ok once this server applied up to an index the leader confirmed after the call began (every write committed
   before it is then here); Error (code, why, address) when no leader confirmed one within two election timeouts *)
let read_barrier t =
  let deadline = now () + (2 * !election_ms) in
  let fail_ () =
    Mutex.protect t.m (fun () ->
        let c = t.core in
        if c.role <> Raft.Leader && c.leader >= 0 then
          let name = t.names.(c.leader) in
          let a = match peer_info t name with Some p -> Config.client_address t.cfg p | None -> "" in
          Error ("no_leader", Printf.sprintf "the leader %s did not confirm a read index in time: try again" name, a)
        else Error ("no_leader", "no leader confirmed a read index in time (an election may be under way): try again", ""))
  in
  Mutex.protect t.m (fun () -> t.reading <- t.reading + 1);
  Fun.protect ~finally:(fun () -> Mutex.protect t.m (fun () -> t.reading <- t.reading - 1)) (fun () ->
  let index =
    Mutex.protect t.m (fun () ->
        t.rctx <- t.rctx + 1;
        let ctx = t.rctx and r = ref None in
        Hashtbl.replace t.rwait ctx r;
        Raft.read_index t.core (now ()) ~ctx;
        run t;
        while !r = None && now () < deadline && not (Atomic.get t.stopping) do Condition.wait t.wc t.m done;
        Hashtbl.remove t.rwait ctx;
        !r)
  in
  match index with
  | Some (Ok i) ->
    Mutex.protect t.m (fun () ->
        while Atomic.get t.applied < i && now () < deadline && t.failed = None && not (Atomic.get t.stopping) do Condition.wait t.wc t.m done);
    if Atomic.get t.applied >= i then Ok () else fail_ ()
  | Some (Error ()) | None -> fail_ ())

(* the gate of a read (a question, a Get, an Open, a Watch, a Load): on the leader its lease ([lease]), or a read
   index it confirms ([lease] false); on any other member when the connection asked for it ([follower]: Reads), a
   read index from the leader; else as a write's *)
let read_gate t ~follower =
  match lead t () with
  | None when t.lease -> None
  | None -> ( match read_barrier t with Ok () -> None | Error x -> Some x)
  | Some (code, _, _) as x when follower && (not (removed t)) && not (Mutex.protect t.m (fun () -> joining t)) -> (
    (* a leader of peer protocol 6 or older gives no read index: the read goes to it (not_leader, its address) *)
    let old = code = "not_leader" && Mutex.protect t.m (fun () -> let c = t.core in c.leader >= 0 && (let v = spoke t t.names.(c.leader) in v > 0 && v < 7)) in
    if old then x else match read_barrier t with Ok () -> None | Error x -> Some x)
  | x -> x

(* a database's frame, proposed (in pieces past [piece]): Ok once committed, its last piece with it (the syncer then
   writes and publishes it) *)
let rec propose t id _first _count frame =
  let n = Bytes.length frame in
  let entries =
    if 17 + n <= piece then [ encode_frame id frame ]
    else List.init ((n + piece - 1) / piece) (fun k -> encode_piece id ~total:n ~off:(k * piece) frame (min piece (n - (k * piece))))
  in
  propose_all t entries

(* entries proposed at once, under the core's lock (they follow each other in the log, in this term): Ok once the
   last one is committed *)
and propose_all t entries = Result.map ignore (propose_at t entries)

(* the same, Ok with the last entry's index *)
and propose_at ?members t entries =
  Mutex.protect t.m (fun () ->
      if t.failed <> None || not (ready_locked t) then Error Engine.not_leader
      else if members <> None && not (Raft.conf_committed t.core) then Error (Engine.Busy "a change of the cluster's members is not committed yet: try again once it is")
      else
        let last =
          List.fold_left
            (fun last data ->
              match last with
              | None -> None
              | Some _ -> (
                match Raft.propose t.core (now ()) (Bytes.length data) with
                | None -> None
                | Some i ->
                  Mutex.protect t.pm (fun () -> Hashtbl.replace t.pend i (t.core.term, data));
                  disk_push t (Put { gen = t.core.gen; first = i; entries = [ t.core.term, data ]; commit = t.core.commit });
                  (* a configuration: in force from its proposal (thesis 4.1) *)
                  Option.iter (fun ms -> set_members t i ms) members;
                  Some i))
            (Some 0) entries
        in
        match last with
        | None | Some 0 -> run t; Error Engine.not_leader
        | Some i ->
          let r = ref None in
          Hashtbl.replace t.waiters i (t.core.term, r);
          run t;
          while !r = None do Condition.wait t.wc t.m done;
          Result.map (fun () -> i) (Option.get !r))

(* ---- the vault's files ---- *)

(* the records of the file of [root] and its domain's key, through the log, before the facts that cite it: Ok once a
   majority holds them (entries of about a MiB, at most 16 MiB of them proposed before their commit) *)
let files_commit t name ~domain ~root =
  match List.find_opt (fun d -> d.name = name) (Atomic.get t.db_list) with
  | None -> Error ("invalid", "no such database")
  | Some d -> (
    match Files.vault d.files with
    | Error m -> Error ("io", m)
    | Ok v -> (
      match Cepheus_vault.Vault.tree v root with
      | Error e -> Error (Files.code_of e)
      | Ok names -> (
        let keys = match Cepheus_vault.Vault.domain_entry v domain with Some e -> [ e ] | None -> [] in
        let entries = ref [] and cur = ref [] and size = ref 0 and keys_left = ref keys and failed = ref None in
        let close () =
          if !cur <> [] || !keys_left <> [] then begin
            entries := encode_records d.id ~keys:!keys_left (List.rev !cur) :: !entries;
            keys_left := [];
            cur := [];
            size := 0
          end
        in
        let flush () =
          close ();
          if !entries <> [] && !failed = None then
            (match propose_all t (List.rev !entries) with Ok () -> () | Error e -> failed := Some e);
          entries := []
        in
        let in_flight = ref 0 in
        List.iter
          (fun name ->
            if !failed = None then
              match Cepheus_vault.Vault.raw v name with
              | Error e -> failed := Some (Engine.Damaged (Cepheus_vault.Vault.message e))
              | Ok r ->
                cur := r :: !cur;
                size := !size + Bytes.length r;
                in_flight := !in_flight + Bytes.length r;
                if !size >= piece then close ();
                if !in_flight >= 16 * piece then (flush (); in_flight := 0))
          names;
        flush ();
        match !failed with
        | None -> Ok ()
        | Some e -> Error (Wire.code_of_error e))))

(* an owner's files erased: through the log, applied by every server (this one too) once committed *)
let files_erase t name domain =
  match List.find_opt (fun d -> d.name = name) (Atomic.get t.db_list) with
  | None -> Error ("invalid", "no such database")
  | Some d -> (
    match propose_at t [ encode_erase d.id domain ] with
    | Error e -> Error (Wire.code_of_error e)
    | Ok i ->
      (* answered once this server's vault erased it too (the apply thread): a Load after the answer finds it erased *)
      Mutex.protect t.m (fun () ->
          while Atomic.get t.applied < i && t.failed = None && not (Atomic.get t.stopping) do Condition.wait t.wc t.m done);
      if Atomic.get t.applied >= i then Ok () else Error ("no_leader", "the server stops: the erasure is committed, applied at its next start"))

(* ---- the databases added and dropped (entries of kind 5) ---- *)

(* a database of this cluster opened here (the apply thread, at a catalog entry): its frames are applied from here on,
   and its writer proposes them *)
let add_db t (d : db) =
  Hashtbl.replace t.dbs d.id d;
  d.live.propose <- propose t d.id;
  Atomic.set t.db_list (List.filter (fun x -> x.id <> d.id) (Atomic.get t.db_list) @ [ d ])

let remove_db t id =
  Hashtbl.replace t.retired id ();
  Hashtbl.remove t.dbs id;
  Atomic.set t.db_list (List.filter (fun x -> x.id <> id) (Atomic.get t.db_list))

let term t = Atomic.get t.term_a

(* a change of the databases through the log: Ok once committed and applied here (the leader answers its program
   then: an Open after the answer finds the database) *)
let propose_catalog t c =
  match propose_at t [ encode_catalog c ] with
  | Error e -> Error (Wire.code_of_error e)
  | Ok i ->
    Mutex.protect t.m (fun () ->
        while Atomic.get t.applied < i && t.failed = None && not (Atomic.get t.stopping) do Condition.wait t.wc t.m done);
    if Atomic.get t.applied >= i then Ok i else Error ("no_leader", "the server stops: the change is committed, applied at its next start")

(* ---- start, recovery, stop ---- *)

(* a database's frames the log holds for recovery (Engine.open_ ~raft): those known committed (up to the log's commit
   hint, or within the newest run's groups) written again, and the journal cut where the others begin; [last]: the newest
   group of the whole log; [erased]: the things that the others erase (Files.ready) *)
let frames_for ?(last = ref 0) ?(erased = Hashtbl.create 1) rlog ~hint id ~snapshot =
  let copy = ref [] and cut = ref None in
  let seqs = Hashtbl.create 4 and parts = ref [] in
  let frame i frame =
    match Journal.frame_parts frame with
    | Some (first, count, body) ->
      last := max !last (first + count - 1);
      if !cut = None then if i <= hint || first + count - 1 <= snapshot then copy := frame :: !copy else cut := Some first;
      if !cut <> None then begin
        let r = Codec.reader body 0 (Bytes.length body) in
        try for _ = 1 to count do List.iter (fun (_, x, _) -> Hashtbl.replace erased x ()) (Engine.markers (Group.decode r)) done
        with Codec.Short -> raise (Raftlog.Damaged (Printf.sprintf "entry %d holds a frame that does not decode" i))
      end
    | None when !cut <> None -> ()
    | None -> raise (Raftlog.Damaged (Printf.sprintf "entry %d holds a frame that does not check" i))
  in
  Raftlog.iter rlog ~from:1 (fun i tm d ->
      match decode_entry d with
      | Some e -> (
        let whole = track seqs i tm e in
        (* this database's pieces kept while their sequence is open *)
        match e, whole with
        | Frame (x, f), _ when x = id -> parts := []; frame i f
        | Piece p, Some q when p.pid = id ->
          let b = Bytes.create q.stotal in
          List.iter (fun d -> match decode_entry d with Some (Piece p) -> Bytes.blit p.data 0 b p.off (Bytes.length p.data) | _ -> ()) (d :: !parts);
          parts := [];
          frame i b
        | Piece p, None when p.pid = id && Hashtbl.mem seqs id -> parts := if p.off = 0 then [ d ] else d :: !parts
        | _ -> if not (Hashtbl.mem seqs id) then parts := [])
      | None -> ());
  List.rev !copy, !cut

type opened = { rlog : Raftlog.t; rec_ : Raftlog.recovered; members : (int * member list) option  (* DATA/raft/members *) }

(* the catalog entries of a recovered log up to its commit hint, in order (index, change): applied to DATA/databases.toml
   before the databases open, since a crash may have come between their commit and their apply here (Net) *)
let catalog_entries (o : opened) =
  let l = ref [] in
  Raftlog.iter o.rlog ~from:1 ~upto:o.rec_.commit (fun i _ d -> match decode_entry d with Some (Catalog c) -> l := (i, c) :: !l | _ -> ());
  List.rev !l

(* the Raft log and state of a data directory, recovered (before the databases open) *)
let recover (cfg : Config.t) =
  let dir = Filename.concat cfg.data "raft" in
  let secure p = try Unix.chmod p (if Sys.is_directory p then 0o700 else 0o600) with Unix.Unix_error _ | Sys_error _ -> () in
  match
    (* a copy of the databases taken from a peer: installed before anything reads the log or the databases *)
    if Sys.file_exists dir then Catchup.at_start cfg else Ok ()
  with
  | Error m -> Error m
  | Ok () ->
  match read_members cfg.data with
  | Error m -> Error m
  | Ok members ->
  match Raftlog.open_ ~secure Disk.real dir ~cluster:cfg.id with
  | rlog, rec_ ->
    Option.iter (fun m -> log "%s" m) rec_.damage;
    Ok { rlog; rec_; members }
  | exception Raftlog.Damaged m -> Error m
  | exception Disk.Io m -> Error m

let create ?(retired = []) (cfg : Config.t) (o : opened) (dbs : db list) =
  (* the configuration before the log's entries: DATA/raft/members, else cluster.toml's [[peer]] *)
  let base = match o.members with Some x -> x | None -> 0, members_of_config cfg in
  let r = o.rec_ in
  (* the slots: cluster.toml's peers first (their indexes as before), then the members it does not name *)
  let names =
    List.fold_left (fun l n -> if n = "" || List.mem n l then l else l @ [ n ])
      (List.map (fun (p : Config.peer) -> p.pname) cfg.peers)
      (List.map (fun m -> m.mname) (snd base) @ [ cfg.me; r.st.vote ])
  in
  let names = Array.of_list names in
  let me = Option.get (Array.find_index (( = ) cfg.me) names) in
  let vote = match Array.find_index (( = ) r.st.vote) names with Some k when r.st.vote <> "" -> k | _ -> -1 in
  let ids = Hashtbl.create 8 in
  Array.iteri (fun k n -> Hashtbl.replace ids n k) names;
  let slot_of n = Hashtbl.find ids n in
  let conf =
    { Raft.voters = List.filter_map (fun m -> if m.learner then None else Some (slot_of m.mname)) (snd base);
      learners = List.filter_map (fun m -> if m.learner then Some (slot_of m.mname) else None) (snd base) }
  in
  let rng = Rng.make (Int64.to_int (String.get_int64_le (Tokens.random 8) 0)) in
  let core =
    Raft.make ~conf ~conf_index:(fst base) ~lease:cfg.lease ~me ~n:(Array.length names) ~election_ms:!election_ms ~heartbeat_ms:!heartbeat_ms
      ~floor_ms:!floor_ms ~rng ~now:(now ()) ~term:r.st.term ~vote ~repair:r.st.repair ~fresh:r.fresh ~start:r.start ~prev_term:r.prev_term
      ~terms:r.terms ~sizes:r.sizes ~commit:r.commit ()
  in
  let info = Hashtbl.create 8 in
  List.iter (fun (p : Config.peer) -> if p.pname <> cfg.me then Hashtbl.replace info p.pname p) cfg.peers;
  List.iter (fun m -> if m.mname <> cfg.me then Hashtbl.replace info m.mname (peer_of_member m)) (snd base);
  let t =
    { cfg; names; ids; info; me; lease = cfg.lease; mbase = base; mlog = []; applied_members = base;
      left_out = Sys.file_exists (removed_path cfg.data); rwait = Hashtbl.create 16; rctx = 0; reading = 0;
      m = Mutex.create (); core; rlog = o.rlog; dbs = Hashtbl.create 8; db_list = Atomic.make dbs; retired = (let h = Hashtbl.create 8 in List.iter (fun i -> Hashtbl.replace h i ()) retired; h); term_a = Atomic.make 0;
      on_catalog = (fun ~index:_ _ -> Error "no catalog here"); waiters = Hashtbl.create 64;
      wc = Condition.create (); dq = Queue.create (); dm = Mutex.create (); dc = Condition.create (); pend = Hashtbl.create 64;
      pm = Mutex.create (); applied = Atomic.make (core.start - 1); ac = Condition.create ();
      serve_until = Atomic.make 0;
      outs = Array.make (Array.length names) None;
      stopping = Atomic.make false; threads = []; failed = None; streams = Hashtbl.create 4; sm = Mutex.create (); damage = r.damage;
      seqs = Hashtbl.create 4; redo = []; stable = Atomic.make 0;
      fetching = Atomic.make false; fetch_after = 0.; fetch_wait = 0.; fetch_note = ""; files_note = "" }
  in
  List.iter (fun d -> Hashtbl.replace t.dbs d.id d; d.live.propose <- propose t d.id) dbs;
  (* entries the recovery copied into the journals (up to the hint) are applied; the rest waits for the commit *)
  Atomic.set t.applied (max (core.start - 1) (min core.commit (Raftlog.next o.rlog - 1)));
  let applied = Atomic.get t.applied in
  (* the sequences of pieces open at that point, which the apply thread goes on with; the configurations of the log
     after DATA/raft/members's, in force (committed or not: thesis 4.1) *)
  Raftlog.iter o.rlog ~from:core.start (fun i tm d ->
      if i <= applied then begin
        match decode_entry d with
        | Some ((Records _ | Erase _) as e) -> ignore (track t.seqs i tm e); t.redo <- i :: t.redo
        | Some (Members ms as e) when i > fst base -> ignore (track t.seqs i tm e); set_members t i ms
        | Some e -> ignore (track t.seqs i tm e)
        | None -> ()
      end
      else if i > fst base && Bytes.length d > 0 && Bytes.get d 0 = '\006' then
        match decode_entry d with Some (Members ms) -> set_members t i ms | _ -> ());
  t.redo <- List.rev t.redo;
  Atomic.set t.stable (min (Atomic.get t.applied) (open_first t.seqs - 1));
  (* a configuration applied before a crash that did not write it: written now *)
  (match List.find_opt (fun (j, _) -> j <= applied) t.mlog with
   | Some (j, ms) when j > fst base -> apply_members t j ms
   | _ -> ());
  t

(* ---- the membership changes (cepheus cluster add, remove), on the leader ---- *)

(* the configuration [ms] proposed: Ok with its index once committed and applied here. One change at a time: refused
   while the newest is not committed (busy) *)
let propose_members t ms =
  let pending = Mutex.protect t.m (fun () -> if Raft.conf_committed t.core then None else Some (fst (List.hd t.mlog))) in
  (* a server of peer protocol 6 or older stops at an entry of a kind it does not know: every member the change keeps
     must speak 7 (one not reached since this server started is taken: a lost machine must stay removable) *)
  let old = Mutex.protect t.m (fun () -> List.find_map (fun m -> match spoke t m.mname with v when v > 0 && v < 7 -> Some (m.mname, v) | _ -> None) ms) in
  match pending, old with
  | Some i, _ -> Error ("busy", Printf.sprintf "a change of the cluster's members (index %d) is not committed yet: try again once it is" i)
  | None, Some (name, v) ->
    Error ("version", Printf.sprintf "%s speaks peer protocol %d, which has no change of members (it would stop at its entry): upgrade every member first" name v)
  | None, None -> (
    match propose_at ~members:ms t [ encode_members ms ] with
    | Error e -> Error (Wire.code_of_error e)
    | Ok i ->
      Mutex.protect t.m (fun () ->
          while Atomic.get t.applied < i && t.failed = None && not (Atomic.get t.stopping) do Condition.wait t.wc t.m done);
      if Atomic.get t.applied >= i then Ok i else Error ("no_leader", "the server stops: the change is committed, applied at its next start"))

(* the leader promotes a learner once it caught up (Raft.caught_up), one at a time *)
let promote_loop t () =
  while not (Atomic.get t.stopping) do
    Thread.delay 0.05;
    let ready =
      Mutex.protect t.m (fun () ->
          if ready_locked t && Raft.conf_committed t.core then
            match Raft.caught_up t.core (now ()) with
            | k :: _ -> Some (t.names.(k), latest t)
            | [] -> None
          else None)
    in
    match ready with
    | None -> ()
    | Some (name, ms) -> (
      let ms' = List.map (fun m -> if m.mname = name then { m with learner = false } else m) ms in
      match propose_members t ms' with
      | Ok i -> log "Raft: %s caught up with the log: a voter from index %d" name i
      | Error (_, m) -> log "Raft: %s caught up, its promotion is put off: %s" name m)
  done

let leads_now t = Mutex.protect t.m (fun () -> t.core.role = Raft.Leader && ready_locked t)

(* the server at [address] (its peer port) joins as a learner, promoted by itself once it caught up: Ok once the
   change is committed. Its name is its certificate's; it must speak peer protocol 7 and wait to join (cepheus
   cluster join) *)
let add_member t address =
  match Config.host_port "the address" address with
  | exception Config.Bad m -> Error ("invalid", m)
  | _ when not (leads_now t) -> Error ("not_leader", "only the leader changes the cluster's members")
  | _ -> (
    match Replica.connect ~any_name:true t.cfg { Config.pname = ""; address; clients = None } with
    | Error m -> Error ("unreachable", Printf.sprintf "%s: %s" address m)
    | Ok l -> (
      let name = Tls.peer_name l.tls and pv = l.pv and hello = l.hello in
      Replica.close_link l;
      let clients, raft = match hello with Some (c, r) -> c, r | None -> "", false in
      let ms = Mutex.protect t.m (fun () -> latest t) in
      if pv < 7 then Error ("version", Printf.sprintf "%s at %s speaks peer protocol %d: a member added while the cluster runs needs 7 (upgrade it)" name address pv)
      else if name = t.cfg.me || List.exists (fun m -> m.mname = name) ms then
        Error ("exists", Printf.sprintf "%s is a member already (cepheus cluster status)" name)
      else if not raft then
        Error ("invalid", Printf.sprintf "%s at %s does not wait to join a cluster (it runs alone, or as a primary or a replica): stop it, run cepheus cluster join --config FILE there, start it" name address)
      else
        let m = { mname = name; maddress = address; mclients = (if clients = "" then None else Some clients); learner = true } in
        match propose_members t (ms @ [ m ]) with
        | Error e -> Error e
        | Ok i ->
          log "Raft: %s (%s) joins the cluster as a learner (index %d)" name address i;
          Ok [ "member", name; "address", address; "clients", clients; "role", "learner (a voter once it caught up)"; "raft.index", string_of_int i ]))

(* member [name] leaves the cluster: Ok once the change is committed. The leader itself too: it steps down then *)
let remove_member t name =
  if not (leads_now t) then Error ("not_leader", "only the leader changes the cluster's members")
  else
    let ms = Mutex.protect t.m (fun () -> latest t) in
    match List.find_opt (fun m -> m.mname = name) ms with
    | None -> Error ("unknown", Printf.sprintf "%s is no member of the cluster (cepheus cluster status)" name)
    | Some m when (not m.learner) && List.for_all (fun x -> x.learner || x.mname = name) ms ->
      Error ("invalid", Printf.sprintf "%s is the cluster's last voter: add another first" name)
    | Some _ -> (
      match propose_members t (List.filter (fun m -> m.mname <> name) ms) with
      | Error e -> Error e
      | Ok i ->
        log "Raft: %s left the cluster (index %d)" name i;
        Ok ([ "member", name; "removed", "true"; "raft.index", string_of_int i ]
            @ if name = t.cfg.me then [ "leader", "this server leaves: it hands its leadership over and serves nothing; stop it" ] else []))

(* cepheus cluster status: the members (from this server's view; the leader adds how far each holds the log) *)
let members_lines t =
  Mutex.protect t.m (fun () ->
      let c = t.core in
      let ms = latest t in
      let committed = Raft.conf_committed c in
      let leader = if c.leader >= 0 then t.names.(c.leader) else "none" in
      [ "cluster.id", t.cfg.id; "cluster.me", t.cfg.me; "cluster.leader", leader; "cluster.term", string_of_int c.term;
        "cluster.commit", string_of_int c.commit;
        "cluster.voters", string_of_int (List.length (List.filter (fun m -> not m.learner) ms));
        "cluster.learners", string_of_int (List.length (List.filter (fun m -> m.learner) ms));
        "cluster.change", (match t.mlog with (i, _) :: _ when not committed -> Printf.sprintf "index %d, not committed yet" i | _ -> "none") ]
      @ (if removed t then [ "cluster.removed", "this server is no longer a member: stop it" ] else [])
      @ (if joining t then [ "cluster.joining", "this server waits to be added (cepheus cluster add on the leader)" ] else [])
      @ List.map
          (fun m ->
            let role = if m.learner then "learner" else "voter" in
            let k = Hashtbl.find_opt t.ids m.mname in
            let where =
              if m.mname = t.cfg.me then ""
              else match k with
                | Some k when c.role = Raft.Leader ->
                  let p = c.peers.(k) in
                  Printf.sprintf ", match %d of %d%s" p.matched (Raft.last_index c) (if p.probing then ", probing" else "")
                | _ -> ""
            in
            ( "member." ^ m.mname,
              Printf.sprintf "%s%s, peer %s%s%s" role (if m.mname = leader then ", leader" else "") m.maddress
                (match m.mclients with Some a -> ", clients " ^ a | None -> "") where ))
          ms)

let start t =
  let th f = Thread.create f () in
  t.threads <- [ th (disk_loop t); th (apply_loop t); th (tick_loop t); th (promote_loop t) ]

(* the members' addresses for programs (Wire.place), this server's left out with [others] *)
let member_addresses t ~others =
  Mutex.protect t.m (fun () ->
      List.filter_map
        (fun m ->
          if others && m.mname = t.cfg.me then None
          else
            match List.find_opt (fun (p : Config.peer) -> p.pname = m.mname) t.cfg.peers with
            | Some p when m.mname = t.cfg.me -> Some (Config.client_address t.cfg p)
            | _ -> Some (Config.client_address t.cfg (peer_of_member m)))
        (latest t))

let describe t =
  Mutex.protect t.m (fun () ->
      match latest t with
      | [] -> "none yet: this server waits to be added (cepheus cluster add on the leader)"
      | ms -> describe_members ms)

(* ---- a single server grown into a cluster, a server made ready to join ---- *)

(* cepheus cluster init, asked of a running single server: done once it stopped cleanly (Net) *)
let grow_asked = Atomic.make false

(* the server stopped cleanly (its commit buffer emptied into the journals): its databases on the disk kept with their
   own ids in DATA/databases.toml (Catalog: the ids a Raft cluster's servers check), a Raft log that starts at index 2
   (entry 1, before it, is the databases as they are: a server added later takes a copy of them, Catchup), then
   DATA/raft/members naming this server alone, a voter: the commit point (a crash before it leaves a single server,
   which is_raft tells) *)
let grow (cfg : Config.t) (dbs : (string * bool * string) list) =
  (* a Raft member's journals take no commit buffer: it must be empty (every journal forced at the stop) *)
  match List.find_opt (fun n -> Sys.file_exists (Filename.concat cfg.data n)) (Array.to_list Wal.names) with
  | Some n -> Error (Printf.sprintf "the commit buffer %s was not emptied at the stop: start the server again and retry" (Filename.concat cfg.data n))
  | None ->
  match Catalog.load cfg.data with
  | Error m -> Error m
  | Ok cat -> (
    match List.find_opt (fun (p : Config.peer) -> p.pname = cfg.me) cfg.peers with
    | None -> Error "[cluster] me names no [[peer]]"
    | Some me -> (
      let secure p = try Unix.chmod p (if Sys.is_directory p then 0o700 else 0o600) with Unix.Unix_error _ | Sys_error _ -> () in
      match
        let cat = List.fold_left (fun cat (name, memory, id) -> if memory then cat else Catalog.add cat { Catalog.name; memory = false; id }) cat dbs in
        Catalog.save cfg.data cat;
        let dir = Filename.concat cfg.data "raft" in
        (try Unix.mkdir dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
        Raftlog.install ~secure Disk.real dir ~cluster:cfg.id ~first:2 ~prev_term:0;
        write_members cfg.data ~index:1 [ { mname = me.pname; maddress = me.address; mclients = Some (Config.client_address cfg me); learner = false } ]
      with
      | () -> Ok ()
      | exception (Disk.Io m | Sys_error m | Failure m) -> Error m
      | exception Unix.Unix_error (e, call, p) -> Error (Printf.sprintf "%s %s: %s" call p (Unix.error_message e))))

(* cepheus cluster join, on a stopped server: DATA/raft/members with no member, so that it starts as a Raft server
   that waits to be added (cepheus cluster add on the leader), and takes the cluster's databases then *)
let join (cfg : Config.t) =
  let raft = Filename.concat cfg.data "raft" in
  if cfg.tls = None then Error (Printf.sprintf "a Raft cluster's servers reach one another over mutual TLS: %s needs [tls] (cepheus cluster cert)" cfg.file)
  else if Sys.file_exists (members_path cfg.data) then
    Error (Printf.sprintf "%s exists: this server is, or waits to be, a member of a cluster already (cepheus cluster status)" (members_path cfg.data))
  else if Sys.file_exists raft && Array.exists (fun f -> String.length f > 4 && String.sub f 0 4 = "log.") (Sys.readdir raft) then
    Error (Printf.sprintf "%s holds a Raft log: this server was a member of a cluster; a server joins with an empty data folder" raft)
  else
    match List.find_opt (fun n -> Sys.file_exists (Config.database_dir cfg n)) (Config.disk_databases cfg) with
    | Some n ->
      Error (Printf.sprintf "database %s is in %s: a server joins a cluster with no database of its own (it takes the cluster's); move it away first" n (Config.database_dir cfg n))
    | None -> (
      match (try Unix.mkdir cfg.data 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ()); write_members cfg.data ~index:0 [] with
      | () -> Ok ()
      | exception (Disk.Io m | Sys_error m) -> Error m
      | exception Unix.Unix_error (e, call, p) -> Error (Printf.sprintf "%s %s: %s" call p (Unix.error_message e)))

(* every second: each journal forced, then the log's segments that every journal holds forced (and every peer
   holds, on a leader) removed *)
let checkpoint t =
  if t.failed = None then begin
    let a = Atomic.get t.applied in
    match List.iter (fun d -> Journal.checkpoint d.live.e.journal) (Atomic.get t.db_list) with
    | exception Disk.Io m -> fail t ("a journal could not be forced: " ^ m)
    | () ->
      let upto =
        Mutex.protect t.m (fun () ->
            let c = t.core in
            min (min (a + 1) (Atomic.get t.stable + 1)) (min (c.commit + 1) (min (c.persisted + 1) (Raft.floor c (now ()) + 1))))
      in
      match Raftlog.cut_before t.rlog upto with
      | () -> Mutex.protect t.m (fun () -> Raft.compact t.core (min upto (Raftlog.first t.rlog)))
      | exception Disk.Io m -> fail t ("the Raft log's start could not be cut: " ^ m)
  end

let failed t = Mutex.protect t.sm (fun () -> t.failed)

(* a clean stop of the leader: leadership handed over (thesis 3.10) to the most up-to-date follower, writes paused
   meanwhile (a program's library sends them again to the new leader: G14), reads too (the lease given up before
   anything leaves); at most two election timeouts, then the stop goes on whatever happened. Nothing on a follower *)
let hand_over t =
  let handing =
    Mutex.protect t.m (fun () ->
        (* the lease's fast path closed first: no read is served from here on (Raft.lease_until) *)
        Atomic.set t.serve_until 0;
        let h = Raft.hand_over t.core (now ()) in
        run t;
        h)
  in
  if handing then begin
    let t0 = now () in
    let target = match t.core.handing with Some (k, _) -> t.names.(k) | None -> "?" in
    log "Raft: handing leadership over to %s before stopping" target;
    (* when the peer held the whole log (Timeout_now sent from then on): what a slow handover waited for *)
    let full = ref (-1) in
    while
      Mutex.protect t.m (fun () ->
          (match t.core.handing with
           | Some (k, _) when !full < 0 && t.core.peers.(k).matched >= Raft.last_index t.core -> full := now () - t0
           | _ -> ());
          t.core.role = Raft.Leader && t.core.handing <> None)
      && now () - t0 < 2 * !election_ms
    do Thread.delay 0.002 done;
    let ms = now () - t0 in
    Mutex.protect t.m (fun () ->
        if t.core.role = Raft.Leader then log "Raft: the handover did not end within %d ms: stopping as the leader" ms
        else log "Raft: leadership handed over (term %d) in %d ms (%s held the whole log at %d ms)" t.core.term ms target !full)
  end

let stop t =
  Atomic.set t.stopping true;
  Mutex.protect t.m (fun () ->
      Hashtbl.iter (fun _ (_, r) -> if !r = None then r := Some (Error Engine.not_leader)) t.waiters;
      Hashtbl.reset t.waiters;
      Condition.broadcast t.wc;
      Condition.broadcast t.ac);
  Mutex.protect t.dm (fun () -> Condition.broadcast t.dc);
  let outs = Mutex.protect t.m (fun () -> List.filter_map Fun.id (Array.to_list t.outs)) in
  List.iter (fun o -> Mutex.protect o.om (fun () -> Condition.broadcast o.oc); Option.iter Replica.shut o.link) outs;
  Mutex.protect t.sm (fun () -> Hashtbl.iter (fun _ ls -> List.iter Replica.shut ls) t.streams);
  List.iter Thread.join t.threads;
  List.iter (fun o -> Option.iter Thread.join o.thread) outs;
  Raftlog.close t.rlog

(* what cepheus status says *)
let status t =
  Mutex.protect t.m (fun () ->
      let c = t.core in
      let role = match c.role with Raft.Leader -> "leader" | Follower -> "follower" | Pre_candidate -> "pre-candidate" | Candidate -> "candidate" in
      [ "raft.role", role; "raft.term", string_of_int c.term; "raft.leader", (if c.leader >= 0 then t.names.(c.leader) else "none");
        "raft.ready", string_of_bool (ready_locked t);
        "raft.commit", string_of_int c.commit; "raft.applied", string_of_int (Atomic.get t.applied);
        "raft.log", Printf.sprintf "%d to %d" c.start (Raft.last_index c); "raft.forced", string_of_int c.persisted ]
      @ (if c.repair > 0 then [ "raft.repair", Printf.sprintf "damaged log: no vote until entries up to %d come from a leader" c.repair ] else [])
      @ (match Mutex.protect t.sm (fun () -> t.files_note) with "" -> [] | m -> [ "raft.files", m ])
      @ (if Atomic.get t.fetching then [ "raft.copy", Printf.sprintf "taking a copy of the databases (%d bytes so far)" (Atomic.get Catchup.received) ]
         else match Mutex.protect t.sm (fun () -> t.fetch_note) with "" -> [] | m -> [ "raft.copy", m ])
      @ (match t.failed with Some m -> [ "raft.failed", m ] | None -> [])
      @ [ "raft.members", describe_members (latest t) ]
      @ (if removed t then [ "raft.removed", "no longer a member of the cluster" ] else [])
      @
      if c.role = Raft.Leader then
        List.map
          (fun k ->
            let p = c.peers.(k) in
            ( "raft.peer." ^ t.names.(k),
              Printf.sprintf "match %d, next %d%s%s" p.matched p.next (if p.probing then ", probing" else "")
                (if Raft.voter c k then "" else ", learner") ))
          (Raft.others c)
      else [])
