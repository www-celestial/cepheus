(* The server's core: what a request does, with no socket and no thread of its own. The transport (Net: threads and
   sockets; the simulation: a seeded scheduler) hands it each complete frame of a connection and gives it a way to
   send; writes go to each database's writer through [submit] and are answered when their group is durable. So the
   real server and the simulation run the same code from the frame to the reply.

   Rights (G16): every request is checked against its token's rights for the database it names, at every request (a
   token removed from tokens.toml, or whose rights change, takes effect at the next request). *)

open Cepheus
module Ask = Question.Ask

type db = {
  name : string;
  index : int;
  dir : string;
  view : unit -> Store.view;  (* the newest durable state, as reads see it *)
  sessions : Sessions.t;
  more : unit -> (string * string) list;  (* the transport's lines for status (its local readers) *)
  hub : unit -> Live.hub;  (* its live questions, made at the first Watch *)
  files : Files.cell;  (* its vault, opened at the first file *)
  memory : bool;  (* held in memory only (Mem_disk): no file, no local reader, not replicated *)
  expiry : Expiry.t;  (* a memory database's times to live (Expire) *)
  gone : bool Atomic.t;  (* dropped while the server ran (cepheus db drop): its index names nothing from then on *)
  journal : unit -> Journal.t option;  (* its journal, which the history reads (History); None: none to read here *)
}

(* the databases, by index: one added while the server runs takes the next index; one dropped leaves its index empty
   (None), never given again until the server starts again, so that an index a program holds never names another
   database. A new registry each change (they are rare): a request reads the one its connection last saw *)
type registry = { arr : db option array; by_name : (string, db) Hashtbl.t }

type t = {
  server_id : string;
  cluster_id : string;
  reg : registry Atomic.t;
  tokens : Tokens.t Atomic.t;
  stopping : bool Atomic.t;
  now : unit -> int;  (* ms *)
  new_session : unit -> int;
  max_inflight : int;
  more : unit -> (string * string) list;  (* server-wide lines of the status (the commit buffer's) *)
  read_only : unit -> string option;  (* Some why: the server takes no write (a replica) *)
  lead : unit -> (string * string * string) option;
      (* a Raft cluster: None while this server leads (ready, under its lease); else the code (not_leader, no_leader),
         why, and the leader's address for programs ("" if none): neither reads nor writes are served *)
  raft : bool;  (* a member of a Raft cluster: no local reads *)
  reads : follower:bool -> (string * string * string) option;
      (* a Raft cluster: the gate of a read, as [lead]; [follower]: the connection asked for its reads at any member
         (Reads), served here once this server applied an index the leader confirmed (Cluster.read_gate) *)
  files_commit : string -> domain:int -> root:string -> (unit, string * string) result;
      (* a Raft cluster: the records of a file (and its domain's key) through the log, before its facts are written:
         Ok once a majority holds them *)
  files_erase : string -> int -> (unit, string * string) result;  (* a Raft cluster: an owner's files erased by every server *)
  members : unit -> string list;
      (* a Raft cluster: every member's address for programs, sent after Welcome's fields (its members change while it
         runs: cepheus cluster add, remove) *)
  primary : unit -> string;  (* a replica: its primary's address for programs ("" if unknown) *)
  peers : unit -> string list;  (* the cluster's other servers' addresses for programs (Wire.place) *)
  ops : conn -> string -> ((string * string) list, string * string) result option;
      (* admin operations beyond status, asked by the connection given *)
  memory_gate : db -> (string * string * string) option;
  sweep : db -> unit;  (* a memory database's things past their time to live deleted, at once (Net) *)
      (* None: a memory database is served here now; else where to (as [lead]) *)
  started : int;
  served : int Atomic.t;  (* requests of closed connections *)
  conns : (int, conn) Hashtbl.t;  (* open connections, for status and stop *)
  cm : Mutex.t;
  mutable next_conn : int;
  watches : int Atomic.t;  (* the watches of every connection *)
  view_changes : int Atomic.t;  (* the changes its connections' views hold (Views.budget) *)
  kept : int Atomic.t;  (* the cells their windows and groups keep (Live.kept) *)
  question_timeout : float;  (* seconds a question may take (cluster.toml, [clients] question_timeout); 0: no limit *)
  timed_out : int Atomic.t;  (* questions ended by their time *)
  cancelled : int Atomic.t;  (* questions ended because their connection closed *)
  timings : Timings.t;  (* the times of the questions and writes, by database, and the log of the slow ones *)
  closed_dbs : (int, string) Hashtbl.t;
      (* the databases closed because nobody held them ([storage] idle_close), by index, with their names (under cm):
         their slot of the registry is empty, and the next Open of the name or request on the index opens them again *)
  used : (int, int) Hashtbl.t;  (* the last use of each database, by index (ms): an Open, or the end of a connection that had it open (under cm) *)
  mutable wake_db : string -> (db, string * string) result;  (* a closed database opened again (Net), once however many ask *)
}

and conn = {
  srv : t;
  cid : int;
  mutable token : Tokens.token option;
  mutable seen : Tokens.t;  (* the token table the rights below come from *)
  mutable seen_reg : registry;  (* the databases the rights below are of *)
  mutable opened : int list;  (* the databases it opened (Open): a drop without force waits for none to *)
  mutable rights : Tokens.right option array;  (* by database index *)
  mutable kinds : (Schema.t * Bytes.t) option array;  (* a token's rights per kind, by property, by database index *)
  mutable session : int;
  om : Mutex.t;  (* the output and the writes in flight *)
  oc : Condition.t;  (* signalled when a write in flight ends *)
  out : Buffer.t;  (* replies not yet sent *)
  body : Buffer.t;  (* scratch: the body of the reply being coded (the reading thread only) *)
  scratch : Buffer.t;  (* scratch of the reading thread *)
  wbody : Buffer.t;  (* scratch of the write replies (under om) *)
  mutable inflight : int;  (* writes sent to a writer, not yet answered *)
  mutable requests : int;
  flush : unit -> unit;  (* sends what [out] holds; may block (the kernel's buffers are full) *)
  submit : db -> Resolve.op list -> int -> string -> ((Engine.receipt, Engine.error) result -> unit) -> unit;
      (* to the database's writer, in the order of the calls; the function is called once with the outcome, after the
         group is durable *)
  pm : Mutex.t;  (* the pushes *)
  pushes : Buffer.t;  (* the watches' messages, coded, not yet given to the output *)
  mutable watching : (int * (Live.hub * Live.sub * int)) list;  (* by the id of the Watch, with the cells it keeps *)
  mutable kept_cells : int;  (* the cells its watches keep *)
  mutable closed : bool;  (* pushes are dropped *)
  wake : unit -> unit;  (* the transport sends what [pushes] holds (it must not wait) *)
  close : unit -> unit;
      (* the transport ends the connection, from any of its threads or a hub's, without waiting: its reading wakes
         and its end runs ([ending]); called only before that end (by [broke]) *)
  failed : bool Atomic.t;  (* a thread other than the reading one failed: said at the end *)
  gone : unit -> bool;  (* the transport can send nothing more (the peer went): a long reply stops *)
  puts : (int, db * Files.put) Hashtbl.t;  (* the files being put, by the id of their Put (the reading thread only) *)
  mutable mark : int;
      (* the monotonic clock's microseconds at the end of the question just answered, among the frames of one input,
         or when the input's bytes were read (Core.input ~arrived); 0 otherwise: the next frame's [t0], so that a
         request reads the clock once, at its end (Timings) *)
  mutable t0 : int;  (* the frame being handled: its start, when [mark] gave it; 0: read the clock *)
  mutable qring : Timings.ring;
      (* the ring its questions are recorded into: database [qdb]'s of domain [qdom] (its reading thread's), looked up
         again when either changed; [||]: none yet *)
  mutable qdb : int;
  mutable qdom : int;
  mutable follower : bool;  (* Reads true (wire version 14): its reads at any member of a Raft cluster *)
  views : held Views.t;  (* the views it holds (View, version 16) *)
  feeds : (int, feed) Hashtbl.t;  (* the requests fed by Pieces (RdfLoad), by id (the reading thread only) *)
}

(* a view a connection holds (Views): the database as it was after a group (At), read only, or a fork of it (Suppose)
   whose writes stay in it; its watches on a hub of its own, made at the first *)
and held = { hdb : db; past : bool; hfrom : int; hm : Mutex.t; mutable hv : Store.view; mutable hhub : Live.hub option; mutable hsize : int }
      (* hfrom: the database's group the view starts at (its own groups, numbered after it, are in no journal);
         hsize: the changes it holds, counted in the server's view_changes *)

(* a request whose bytes come in Pieces after its first frame (RdfLoad): [push] a piece (the last without [more]),
   [stop] at the connection's end before its last (both in the reading thread) *)
and feed = { push : string -> more:bool -> unit; stop : unit -> unit }

let create ~server_id ~cluster_id ~dbs ~tokens ~now ~new_session ?(max_inflight = 1024) ?(more = fun () -> [])
    ?(read_only = fun () -> None) ?(lead = fun () -> None) ?reads ?(raft = false) ?(members = fun () -> []) ?(primary = fun () -> "") ?(peers = fun () -> []) ?(ops = fun _ _ -> None) ?(memory_gate = fun _ -> None) ?(sweep = fun _ -> ())
    ?(files_commit = fun _ ~domain:_ ~root:_ -> Ok ()) ?(files_erase = fun _ _ -> Error ("invalid", "no Raft cluster"))
    ?(question_timeout = 0.) ?(slow_ms = 0) () =
  let by_name = Hashtbl.create 8 in
  Array.iter (fun d -> Hashtbl.replace by_name d.name d) dbs;
  { server_id; cluster_id; reg = Atomic.make { arr = Array.map Option.some dbs; by_name }; tokens = Atomic.make tokens; stopping = Atomic.make false; now; new_session;
    max_inflight; more; read_only; lead; reads = (match reads with Some f -> f | None -> fun ~follower:_ -> lead ()); raft; files_commit; files_erase; members; primary; peers; ops; memory_gate; sweep; started = now (); served = Atomic.make 0; conns = Hashtbl.create 64; cm = Mutex.create (); next_conn = 1;
    watches = Atomic.make 0; view_changes = Atomic.make 0; kept = Atomic.make 0; question_timeout; timed_out = Atomic.make 0; cancelled = Atomic.make 0;
    timings = Timings.create ~slow_ms (Array.map (fun d -> d.name) dbs); closed_dbs = Hashtbl.create 8; used = Hashtbl.create 64;
    wake_db = (fun name -> Error ("unknown_database", Printf.sprintf "no database %S on this server" name)) }

let connect ?(wake = ignore) ?(close = ignore) ?(gone = fun () -> false) srv ~flush ~submit =
  Mutex.protect srv.cm (fun () ->
      let cid = srv.next_conn in
      srv.next_conn <- cid + 1;
      let c =
        { srv; cid; token = None; seen = Tokens.empty; seen_reg = Atomic.get srv.reg; opened = []; rights = [||]; kinds = [||]; session = 0; om = Mutex.create (); oc = Condition.create ();
          out = Buffer.create 4096; body = Buffer.create 4096; scratch = Buffer.create 1024; wbody = Buffer.create 256;
          inflight = 0; requests = 0; flush; submit; pm = Mutex.create (); pushes = Buffer.create 256; watching = []; kept_cells = 0;
          closed = false; wake; close; failed = Atomic.make false; gone; puts = Hashtbl.create 2; mark = 0; t0 = 0;
          qring = [||]; qdb = -1; qdom = -1; follower = false; views = Views.create (); feeds = Hashtbl.create 2 }
      in
      Hashtbl.replace srv.conns cid c;
      c)

(* the databases now, by index (None: dropped) *)
let databases srv = (Atomic.get srv.reg).arr

(* ---- the clock of each database's formulas (Formula_clock) ----
   TODAY in a rule reads its database's clock fact, which the server sets at each local midnight of the database's zone
   once one of its rules calls TODAY (the transport's ticker asks every second, Net). The time is the server's; a test
   drives it with CEPHEUS_CLOCK_FILE, a file that holds the milliseconds since 1970 to read instead (read at each
   tick: an operator's, as the server's environment is). *)
let clock_file = Sys.getenv_opt "CEPHEUS_CLOCK_FILE"

let clock_now () =
  let real () = int_of_float (Unix.gettimeofday () *. 1000.) in
  match clock_file with
  | Some f -> (try int_of_string (String.trim (In_channel.with_open_bin f In_channel.input_all)) with _ -> real ())
  | None -> real ()

(* the operations that set database [d]'s clock now, [] when it holds today's (or no rule calls TODAY): the group
   the server writes, why "clock" *)
let clock_tick (d : db) = Resolve.clock_tick (d.view ()) ~now:(clock_now ())

let clock_why = "clock"

(* database [d] added while the server runs: its index must be the next one (Net gives it) *)
let add srv (d : db) =
  let r = Atomic.get srv.reg in
  if d.index <> Array.length r.arr then invalid_arg "Core.add: not the next index";
  let by_name = Hashtbl.copy r.by_name in
  Hashtbl.replace by_name d.name d;
  Timings.add_database srv.timings d.index d.name;
  Atomic.set srv.reg { arr = Array.append r.arr [| Some d |]; by_name }

(* database [d] dropped: its index names nothing from the next request on *)
let remove srv (d : db) =
  Atomic.set d.gone true;
  let r = Atomic.get srv.reg in
  let by_name = Hashtbl.copy r.by_name in
  Hashtbl.remove by_name d.name;
  let arr = Array.copy r.arr in
  if d.index < Array.length arr then arr.(d.index) <- None;
  Atomic.set srv.reg { arr; by_name }

(* the connections that opened database [i], the asking one ([but]) left out *)
let users srv ?(but = -1) i =
  Mutex.protect srv.cm (fun () -> Hashtbl.fold (fun _ c n -> if c.cid <> but && List.mem i c.opened then n + 1 else n) srv.conns 0)

(* ---- databases closed when nobody holds them ([storage] idle_close) ---- *)

(* when database [i] was last used (ms): its last Open, or the end of the last connection that had it open; the start
   of the server for one nobody used yet *)
let last_use srv i = Mutex.protect srv.cm (fun () -> Option.value (Hashtbl.find_opt srv.used i) ~default:srv.started)

(* the index of closed database [name] *)
let closed_index srv name = Mutex.protect srv.cm (fun () -> Hashtbl.fold (fun i n acc -> if n = name then Some i else acc) srv.closed_dbs None)

(* the closed databases: (index, name) *)
let closed_databases srv = Mutex.protect srv.cm (fun () -> Hashtbl.fold (fun i n acc -> (i, n) :: acc) srv.closed_dbs [])

(* database [d] taken out of the registry to be closed, when no connection holds it: true if taken. Under cm, as an
   Open records its connection under cm and then checks that its database is still there (open_named): either the
   Open comes first and nothing is closed, or it finds the database closed and opens it again. *)
let close_db srv (d : db) =
  Mutex.protect srv.cm (fun () ->
      let held = Hashtbl.fold (fun _ c n -> if List.mem d.index c.opened then n + 1 else n) srv.conns 0 in
      let r = Atomic.get srv.reg in
      match r.arr.(d.index) with
      | Some d' when d' == d && held = 0 ->
        let by_name = Hashtbl.copy r.by_name in
        Hashtbl.remove by_name d.name;
        let arr = Array.copy r.arr in
        arr.(d.index) <- None;
        Hashtbl.replace srv.closed_dbs d.index d.name;
        Atomic.set srv.reg { arr; by_name };
        true
      | _ -> false)

(* closed database [d] opened again, at its index *)
let reopen_db srv (d : db) =
  Mutex.protect srv.cm (fun () ->
      let r = Atomic.get srv.reg in
      let by_name = Hashtbl.copy r.by_name in
      Hashtbl.replace by_name d.name d;
      let arr = Array.copy r.arr in
      arr.(d.index) <- Some d;
      Hashtbl.remove srv.closed_dbs d.index;
      Hashtbl.replace srv.used d.index (srv.now ());
      Atomic.set srv.reg { arr; by_name })

(* a watch no longer held by the connection: out of the server's counts *)
let let_go c cells = ignore (Atomic.fetch_and_add c.srv.watches (-1)); ignore (Atomic.fetch_and_add c.srv.kept (-cells)); c.kept_cells <- c.kept_cells - cells

(* the server's room for views: up to [upto] changes taken (what was, 0 when none is left), or exactly [n] or none
   ([take]); given back at a view's end ([give]) *)
let reserve srv ~upto =
  let rec go () =
    let used = Atomic.get srv.view_changes in
    let n = min upto (!Views.budget - used) in
    if n <= 0 then 0 else if Atomic.compare_and_set srv.view_changes used (used + n) then n else go ()
  in
  go ()

let take srv n = n = 0 || (let got = reserve srv ~upto:n in got = n || (ignore (Atomic.fetch_and_add srv.view_changes (-got)); false))
let give srv n = if n <> 0 then ignore (Atomic.fetch_and_add srv.view_changes (-n))
let full_message () = Printf.sprintf "the views of this server hold %d changes, their most: close a view and ask again" !Views.budget

(* a write into a Suppose view past its room (History.cap changes a view, Views.budget for all of a server's) *)
exception View_full of string

(* a view closed: its watches end, its changes given back *)
let close_view c (h : held) message =
  let hub, size = Mutex.protect h.hm (fun () -> let s = h.hsize in h.hsize <- 0; h.hhub, s) in
  give c.srv size;
  Option.iter (fun hub -> Live.stop hub "closed" message) hub

let disconnect c =
  let ws =
    Mutex.protect c.pm (fun () ->
        c.closed <- true;
        Buffer.reset c.pushes;
        let l = c.watching in
        c.watching <- [];
        List.iter (fun (_, (_, _, cells)) -> let_go c cells) l;
        l)
  in
  List.iter (fun (_, (h, s, _)) -> Live.unsubscribe h s) ws;
  List.iter (fun h -> close_view c h "the connection that held this view ended") (Views.take_all c.views);
  (* the files not finished are dropped: their chunks stored already are cited by no fact *)
  Hashtbl.reset c.puts;
  (* the RDF loads not finished stop: their groups written stay, a load sent again goes on from them *)
  let fs = Hashtbl.fold (fun _ f l -> f :: l) c.feeds [] in
  Hashtbl.reset c.feeds;
  List.iter (fun f -> f.stop ()) fs;
  Mutex.protect c.srv.cm (fun () ->
      Hashtbl.remove c.srv.conns c.cid;
      if c.opened <> [] then (let now = c.srv.now () in List.iter (fun i -> Hashtbl.replace c.srv.used i now) c.opened);
      ignore (Atomic.fetch_and_add c.srv.served c.requests))

(* ---- replies ---- *)

let send_body c ~id ~kind ~flags body = Mutex.protect c.om (fun () -> Wire.add_frame c.out ~id ~kind ~flags body)

let reply c ~id ~kind r =
  Buffer.clear c.body;
  Wire.put_reply c.body r;
  let flags = match r with Wire.Err _ -> Wire.f_error | _ -> 0 in
  send_body c ~id ~kind ~flags c.body

let err c ~id ~kind code fmt = Printf.ksprintf (fun message -> reply c ~id ~kind (Wire.Err { code; message })) fmt

(* An error of the server's own files (the disk, the vault and its key) for a program: its code and a fixed message;
   what it says (paths, the system's words) goes to the server's log only (Fault: escaped, a line a second at most),
   so that no path of the server crosses the wire *)
let own_files = "the server could not use its files (its log says why)"

let hidden c ~id ~kind m = Fault.log (Printf.sprintf "connection %d, request %d of kind %d" c.cid id kind) (Failure m); own_files

(* What a connection did not expect (a bug, memory that ran out) ends at one place in each thread that serves it: a
   request in [input], a write's reply in [write], a push in [watch], the transport's own loops. Written in the
   server's log (Fault: escaped, at most a line a second); the peer gets the code internal and nothing more (no
   exception, path or state of the server crosses the wire), on the request's id or on id 0 (the connection's); then
   the connection closes, which lets go of what it held: its writes in flight answered first, its watches and its
   unfinished files dropped, its threads ended. *)
let culprit c ~id ~kind =
  let tok = match c.token with Some t -> Fault.escape t.name | None -> "none" in
  if id = 0 then Printf.sprintf "connection %d (token %s)" c.cid tok else Printf.sprintf "connection %d (token %s), request %d of kind %d" c.cid tok id kind

let internal c ~id ~kind =
  (* when even this cannot be coded (memory), the connection closes without a word *)
  try err c ~id ~kind "internal" "the server failed (its log says why): the connection is closed" with _ -> ()

(* in the reading thread *)
let fail c ~id ~kind e = Fault.log (culprit c ~id ~kind) e; internal c ~id ~kind

(* in another thread (a write's reply, a push, the hub's): it never waits for the connection (whose reading thread may
   hold the output, sending to a slow program); the word is said at the end, by the reading thread *)
let broke c e = Fault.log (culprit c ~id:0 ~kind:0) e; Atomic.set c.failed true; c.close ()

(* the connection's end, in its reading thread, once its other threads have ended: the word a failure of one of them
   left *)
let ending c = if Atomic.get c.failed then internal c ~id:0 ~kind:0

(* a Raft cluster's refusal: the leader's address after the message, which every client's decoder from protocol 1
   on skips (Wire.put_moved), and this one's follows (Client) *)
let moved_body b (code, message, address) = Wire.put_moved b ~code ~message ~address

let not_here c ~id ~kind x = Buffer.clear c.body; moved_body c.body x; send_body c ~id ~kind ~flags:Wire.f_error c.body

(* a replica's refusal of a write: why, and its primary's address for programs after the message, as not_leader *)
let read_only c ~id ~kind =
  not_here c ~id ~kind ("read_only", Option.value (c.srv.read_only ()) ~default:"this server takes no write", c.srv.primary ())

(* the Raft gate, for a request that reads or writes *)
let leads c ~id ~kind = match c.srv.lead () with None -> true | Some x -> not_here c ~id ~kind x; false

(* the gates of a request on database [d]: Raft's, then a memory database's (Net: a replica sends its programs to
   the primary, which holds it; a Raft cluster's leader holds it, emptied when a new term begins), then its things
   past their time of expiry gone ([d.due]) *)
let here ?(read = false) c ~id ~kind d =
  (if read then (
     (* a memory database is the leader's alone: its reads go there *)
     match c.srv.reads ~follower:(c.follower && not d.memory) with None -> true | Some x -> not_here c ~id ~kind x; false)
   else leads c ~id ~kind)
  && ((not d.memory)
      ||
      match c.srv.memory_gate d with
      | None ->
        (* Redis's lazy expiry: a thing past its time is gone before anything reads or writes the database *)
        if Expiry.due d.expiry (c.srv.now ()) then c.srv.sweep d;
        true
      | Some x -> not_here c ~id ~kind x; false)

(* ---- rights ---- *)

let rights_of t reg = Array.map (function Some d -> Tokens.right t d.name | None -> None) reg.arr

(* the token's rights again when tokens.toml changed, or when a database was added or dropped: the arrays of the
   rights and of the kinds are as long as the registry the request reads ([seen_reg]) *)
let refresh_rights c =
  let cur = Atomic.get c.srv.tokens and reg = Atomic.get c.srv.reg in
  if cur != c.seen || reg != c.seen_reg then begin
    (* a change of the registry alone keeps the kinds' tables of the databases there before *)
    let same_tokens = cur == c.seen in
    c.seen <- cur;
    c.seen_reg <- reg;
    match c.token with
    | None -> ()
    | Some tok -> (
      match List.find_opt (fun (t : Tokens.token) -> t.name = tok.name && Tokens.equal_ct t.hash tok.hash) cur.tokens with
      | None -> c.token <- None; c.rights <- [||]
      | Some t ->
        c.token <- Some t;
        let rights = rights_of t reg in
        let kinds = Array.make (Array.length rights) None in
        if same_tokens then Array.blit c.kinds 0 kinds 0 (min (Array.length c.kinds) (Array.length kinds));
        c.rights <- rights;
        c.kinds <- kinds)
  end

(* the database of a request's index: a closed one ([storage] idle_close) opened again *)
let rec db_of ?(again = true) c ~id ~kind i =
  let arr = c.seen_reg.arr in
  if i < 0 || i >= Array.length arr then (err c ~id ~kind "unknown_database" "no database %d on this server" i; None)
  else
    match arr.(i) with
    | Some d when not (Atomic.get d.gone) -> Some d
    | _ when again && Atomic.get c.srv.reg != c.seen_reg -> refresh_rights c; db_of ~again:false c ~id ~kind i
    | _ -> (
      match Mutex.protect c.srv.cm (fun () -> Hashtbl.find_opt c.srv.closed_dbs i) with
      | Some name when again -> (
        match c.srv.wake_db name with
        | Ok _ -> refresh_rights c; db_of ~again:false c ~id ~kind i
        | Error (code, m) -> err c ~id ~kind code "%s" m; None)
      | _ -> err c ~id ~kind "unknown_database" "database %d was dropped" i; None)

let readable c ~id ~kind i =
  match db_of c ~id ~kind i with
  | None -> None
  | Some d when c.rights.(i) = None -> err c ~id ~kind "denied" "this token may not read %s" d.name; None
  | Some d -> if here ~read:true c ~id ~kind d then Some d else None

let writable c ~id ~kind i =
  match db_of c ~id ~kind i with
  | None -> None
  | Some _ when c.srv.read_only () <> None -> read_only c ~id ~kind; None
  | Some d -> (
    match c.rights.(i) with
    | Some (Tokens.Write | Tokens.Kinds { add = _ :: _; _ }) -> if here c ~id ~kind d then Some d else None
    | _ -> err c ~id ~kind "denied" "this token may not write %s" d.name; None)

(* ---- rights per kind ---- *)

(* May a token with rights per kind read property p: it reads p's kind, and every kind the derived facts of p can come
   from through the rules (Reason.sources; any kind, for a rule over a variable property), so that a derived fact
   tells it nothing of the facts it may not read. *)
(* an RDF dataset's property of a named graph ("rdf/P ... graph G"), read only by a right that may read G *)
let reads_graph_of r name =
  match r with
  | Tokens.Kinds { graphs = _ :: _; _ } when String.length name > 4 && String.sub name 0 4 = "rdf/" ->
    let k = let rec find i = if i + 7 > String.length name then -1 else if String.sub name i 7 = " graph " then i else find (i + 1) in find 4 in
    Tokens.reads_graph r (if k < 0 then None else Some (String.sub name (k + 7) (String.length name - k - 7)))
  | _ -> true

let reads_prop (v : Store.view) r p =
  (Schema.is_system p && p <> Schema.p_same)
  ||
  (* cepheus/same: the classes the rules make, read as any derived fact: by its sources (Reason.sources) *)
  match Schema.find v.schema p with
  | None -> false
  | Some d ->
    let reads q = Schema.is_system q || match Schema.find v.schema q with Some dq -> Tokens.reads_kind r (Tokens.kind_of dq.name) && reads_graph_of r dq.name | None -> true in
    (p = Schema.p_same || (Tokens.reads_kind r (Tokens.kind_of d.name) && reads_graph_of r d.name))
    &&
    match Reason.sources v p with
    | Some qs -> List.for_all reads qs
    | None -> let ok = ref true in for q = 0 to Schema.count v.schema - 1 do if Schema.find v.schema q <> None && not (reads q) then ok := false done; !ok

(* For a token with rights per kind, a byte a property of the schema: 1 it may read it, 2 add to it; made again only
   when the schema changes (its rules with it), so that a check costs a load a fact. *)
let kinds_table c i (v : Store.view) r =
  match c.kinds.(i) with
  | Some (s, t) when s == v.schema -> t
  | _ ->
    let t = Bytes.make (Schema.count v.schema) '\000' in
    for p = 0 to Bytes.length t - 1 do
      match Schema.find v.schema p with
      | Some d ->
        let k = Tokens.kind_of d.name in
        let r = (if reads_prop v r p then 1 else 0) lor if Tokens.adds_kind r k then 2 else 0 in
        Bytes.unsafe_set t p (Char.unsafe_chr r)
      | None -> ()
    done;
    c.kinds.(i) <- Some (v.schema, t);
    t

let bit t p b = p < Bytes.length t && Char.code (Bytes.unsafe_get t p) land b <> 0
let kind_name (v : Store.view) p = match Schema.find v.schema p with Some d -> Tokens.kind_of d.name | None -> string_of_int p

(* the kind of the first pattern of a question that the token may not read, if any: every pattern, those inside Not
   and Or too (an absence, or an alternative, of a fact of a kind is a read of that kind) *)
let unreadable t (v : Store.view) (q : Query.t) extra =
  (* a Match reads its fields: their documents, and through the scores their counts *)
  let fields = List.concat_map (function Ask.Match (_, _, fs, _) -> List.map fst fs | _ -> []) extra in
  match List.find_opt (fun p -> not (bit t p 1)) (List.map (fun (pt : Query.pattern) -> pt.p) (Ask.patterns q extra) @ fields) with
  | Some p -> Some (kind_name v p)
  | None -> None

(* What a group asks of a token's rights per kind that it lacks, if anything: the message of its first fact the
   token may not add (a fact of a property, or the declaration of a property: its name, type, many, unique, or the kind
   it links to, of the property's kind, by its name in the schema or in this group; rules are for tokens that write
   every kind). A link that names a kind also reads it (its refusal tells whether a thing is of it). A Delete of a
   thing of a kind, and a retraction of a fact of a kind some link names (it may leave a thing with none), may reach
   every kind whose links name it, and on: the token adds to each kind a cascade or a clear reaches, and reads each
   whose links refuse, or the group is denied whole. *)
let unaddable c i (v : Store.view) r ops =
  let t = kinds_table c i v r in
  let declared e =
    match Schema.find v.schema e with
    | Some d -> Some (Tokens.kind_of d.name)
    | None ->
      List.find_map (function Resolve.Add (x, p, Value.Text n) when x = e && p = Schema.p_name -> Some (Tokens.kind_of n) | _ -> None) ops
  in
  let no_add k = Some (Printf.sprintf "this token may not add to the kind %s" k) in
  let one e p =
    if not (Schema.is_system p) then
      if not (bit t p 2) then no_add (kind_name v p)
      else
        match Schema.link v.schema p with
        | Some l when not (Tokens.reads_kind r l.kind) ->
          Some (Printf.sprintf "this token may not read the kind %s, which %s links to" l.kind (Resolve.prop_name v p))
        | _ -> None
    else if p = Schema.p_rule || Schema.rule v.schema e <> None then no_add "rules"
    else match declared e with Some k when Tokens.adds_kind r k -> None | Some k -> no_add k | None -> no_add (string_of_int e)
  in
  (* the kinds a thing of kind k (by name) leaving may reach, from the schema: the first one the token lacks *)
  let reach k =
    let ix = Schema.index v.schema in
    match Schema.kind_id ix k with
    | -1 -> None
    | k0 ->
      let seen = Hashtbl.create 4 and todo = Queue.create () and miss = ref None in
      Hashtbl.add seen k0 ();
      Queue.push k0 todo;
      while !miss = None && not (Queue.is_empty todo) do
        let k = Queue.pop todo in
        Array.iter
          (fun (l, od) ->
            let lk = ix.pkind.(l) in
            let name = ix.kinds.(lk) in
            if !miss = None then
              match od with
              | Schema.Refuse ->
                if not (Tokens.reads_kind r name) then
                  miss := Some (Printf.sprintf "this token may not read the kind %s, whose links refuse the deletion of a %s" name ix.kinds.(k0))
              | Schema.Cascade | Schema.Clear ->
                if not (Tokens.adds_kind r name) then
                  miss := Some (Printf.sprintf "this token may not add to the kind %s, which a deletion of a %s reaches" name ix.kinds.(k0))
                else if not (Hashtbl.mem seen lk) then (Hashtbl.add seen lk (); Queue.push lk todo))
          ix.linkers.(k)
      done;
      !miss
  in
  let leaving p = if Schema.has_links v.schema && Schema.named (Schema.index v.schema) p then reach (kind_name v p) else None in
  List.find_map
    (fun (op : Resolve.op) ->
      match op with
      | Retract (e, p, _) -> ( match one e p with None -> leaving p | m -> m)
      | Add (e, p, _) | Expect (e, p, _) | Incr (e, p, _, None) -> one e p
      (* an Incr adds to its counter's kind and to its into's *)
      | Incr (e, p, _, Some (t, q)) -> ( match one e p with None -> one t q | k -> k)
      | Delete (_, k) | Erase (_, k) -> if not (Tokens.adds_kind r k) then no_add k else if Schema.has_links v.schema then reach k else None)
    ops

(* a question that a token with rights per kind may not read: denied, when it arrives *)
let kinds_read ?view c ~id ~kind d q extra =
  match c.rights.(d.index) with
  | Some (Tokens.Kinds _ as r) -> (
    let v = match view with Some v -> v | None -> d.view () in
    match unreadable (kinds_table c d.index v r) v q extra with
    | Some k -> err c ~id ~kind "denied" "this token may not read the kind %s of %s" k d.name; false
    | None -> true)
  | _ -> true

(* ---- reads ---- *)

(* a value straight from its index word, as Value.encode codes it: no value is built for an inline type *)
let put_word b (v : Store.view) (ty : Value.typ) w =
  match ty with
  | Tint -> Buffer.add_char b '\000'; Codec.put_int b w
  | Tbool -> Buffer.add_char b (if w <> 0 then '\003' else '\002')
  | Tdate -> Buffer.add_char b '\005'; Codec.put_int b w
  | Tmoney _ -> Buffer.add_char b '\006'; Codec.put_int b w
  | Tlink -> Buffer.add_char b '\007'; Codec.put_int b w
  | Ttext -> Buffer.add_char b '\004'; Codec.put_string b (Store.text v w)
  | Tfloat -> Value.encode b (Store.value v ty w)

let chunk = 1 lsl 20

(* A reply of items (a thing's facts, the schema's properties) whose body would pass the frame limit goes in frames of
   about a MiB, each its head and a count of its items, all but the last with the flag more, which the clients join
   (Client.join) as they join a Find's rows; one that fits goes in one frame, as every reply did before (a client of
   an earlier version reads it). [items f] gives f each item, coded; an item fits a frame by itself (a text is at most
   [max_text]). *)
let send_items c ~id ~kind ~head ~count ~size items =
  let b = c.body in
  if size + 32 <= Wire.max_frame then begin
    Buffer.clear b;
    head b;
    Codec.put_varint b count;
    items (fun (x : Buffer.t) -> Buffer.add_buffer b x);
    send_body c ~id ~kind ~flags:0 b
  end
  else begin
    let part = Buffer.create chunk and n = ref 0 in
    let frame ~more =
      Buffer.clear b;
      head b;
      Codec.put_varint b !n;
      Buffer.add_buffer b part;
      send_body c ~id ~kind ~flags:(if more then Wire.f_more else 0) b;
      Buffer.clear part;
      n := 0;
      if more then c.flush ()
    in
    items (fun x ->
        if !n > 0 && Buffer.length part + Buffer.length x > chunk then frame ~more:true;
        Buffer.add_buffer part x;
        incr n);
    frame ~more:false
  end

let get ?view c ~id ~kind d thing =
  let v = match view with Some v -> v | None -> d.view () in
  (* a token with rights per kind gets the facts of the kinds it reads, as if the thing had no other *)
  let t = match c.rights.(d.index) with Some (Tokens.Kinds _ as r) -> Some (kinds_table c d.index v r) | _ -> None in
  (* the thing read as its class's representative, as Cepheus.get reads it, for a token that may read the classes
     (cepheus/same): one that may not gets the thing's own facts, and learns no equality *)
  let thing = match t with Some t when not (bit t Schema.p_same 1) -> thing | _ -> Query.rep v thing in
  let f = c.scratch in
  Buffer.clear f;
  let n = ref 0 in
  let each g =
    Store.iter_facts v thing (fun p w ->
        match Schema.find v.schema p with
        | Some dsc when (match t with None -> true | Some t -> bit t p 1) && not (Schema.retired v.schema p) -> g p dsc.typ w
        | _ -> ())
  in
  each (fun p typ w -> incr n; Codec.put_varint f p; put_word f v typ w);
  send_items c ~id ~kind ~head:(fun b -> Codec.put_varint b v.group) ~count:!n ~size:(Buffer.length f)
    (fun k ->
      if Buffer.length f + 32 <= Wire.max_frame then k f
      else begin
        let one = Buffer.create 64 in
        each (fun p typ w -> Buffer.clear one; Codec.put_varint one p; put_word one v typ w; k one)
      end)

exception Gone

(* the rows of a frame's body at most: a row longer than that (texts of nearly 16 MiB side by side) fits no frame,
   and its question is refused *)
let max_rows = Wire.max_frame - 64

exception Row_too_large of int

let row_too_large n = raise (Row_too_large n)

(* rows coded in frames of about a MiB as the fold finds them, none held: each frame but the last has the flag more,
   and is sent before the next rows are found (the output holds a frame at most); a peer gone stops the fold *)
let stream_rows c ~id ~kind (v : Store.view) (typs : Value.typ array) rows =
  let cols = Array.length typs in
  let b = c.body and r = Buffer.create 4096 and n = ref 0 and all = ref 0 in
  let frame ~more =
    Buffer.clear b;
    Codec.put_varint b v.group;
    Codec.put_varint b cols;
    Codec.put_varint b !n;
    Buffer.add_buffer b r;
    send_body c ~id ~kind ~flags:(if more then Wire.f_more else 0) b;
    Buffer.clear r;
    n := 0
  in
  let sent () = c.flush (); if c.gone () then raise Gone in
  rows (fun (row : int array) ->
      let before = Buffer.length r in
      (* a row of a question with Optionals: the mask of its missing cells after its columns *)
      if Array.length row > cols then for j = 0 to cols - 1 do if (row.(cols) lsr j) land 1 = 1 then Value.encode r Value.missing else put_word r v typs.(j) row.(j) done
      else for j = 0 to cols - 1 do put_word r v typs.(j) row.(j) done;
      incr n;
      incr all;
      if Buffer.length r >= chunk then begin
        if Buffer.length r > max_rows then begin
          (* the rows before this one go first; then it alone, if it fits *)
          let last = Buffer.sub r before (Buffer.length r - before) in
          if before = 0 then row_too_large (String.length last);
          Buffer.truncate r before;
          decr n;
          frame ~more:true;
          sent ();
          Buffer.add_string r last;
          n := 1
        end;
        frame ~more:true;
        sent ()
      end);
  frame ~more:false;
  !all

(* rows coded in frames of about a MiB: each frame but the last has the flag more *)
let send_rows c ~id ~kind group cols (row : int -> Buffer.t -> unit) nrows =
  let b = c.body in
  let rec go i =
    Buffer.clear b;
    let rows = Buffer.create 1024 in
    let j = ref i and full = ref false in
    while !j < nrows && Buffer.length rows < chunk && not !full do
      let before = Buffer.length rows in
      row !j rows;
      if Buffer.length rows > max_rows then begin
        if !j = i then row_too_large (Buffer.length rows);
        (* this row starts the next frame *)
        Buffer.truncate rows before;
        full := true
      end
      else incr j
    done;
    Codec.put_varint b group;
    Codec.put_varint b cols;
    Codec.put_varint b (!j - i);
    Buffer.add_buffer b rows;
    let last = !j >= nrows in
    send_body c ~id ~kind ~flags:(if last then 0 else Wire.f_more) b;
    if not last then (c.flush (); go !j)
  in
  go 0

(* ---- a question's time ----
   A question has the server's question_timeout, or the time its program gives it (a Find's or a Watch's timeout, in
   ms): a shorter one always; a longer one only for an admin token, so that a token that may read cannot give itself
   more of the server's cores than the server gives every program. The time runs from the request's start; past it,
   the question ends at its next check (Query.check) and the program is told timeout. The stop looks at the
   connection too (gone: the program closed it), so that a question nobody waits for gives its domains back. *)
let question_seconds c asked_ms =
  let server = c.srv.question_timeout in
  if asked_ms <= 0 then server
  else
    let asked = float_of_int asked_ms /. 1000. in
    if server <= 0. || asked <= server then asked
    else match c.token with Some t when t.admin -> asked | _ -> server

let question_stop c asked_ms = Query.stop ~gone:c.gone (question_seconds c asked_ms)

let timed_out c ~id ~kind seconds = Atomic.incr c.srv.timed_out; err c ~id ~kind "timeout" "%s" (Query.timeout_message seconds)
let cancelled c = Atomic.incr c.srv.cancelled

let token_name c = match c.token with Some t -> t.name | None -> "none"

(* a request's start: the end of the question just before it among the frames read together, else the clock *)
let start c = if c.t0 > 0 then c.t0 else Histogram.now_us ()

(* a question answered (or ended), timed from [t0] (Timings): written in the log when it is slow, its shape made only
   then *)
let timed_question c d ~t0 ~stop ~rows ~outcome ~what (v : Store.view) q sel extra order =
  let now = Histogram.now_us () in
  let us = now - t0 in
  c.mark <- now;
  let dom = Domain.self_index () in
  let r =
    if c.qdb = d.index && c.qdom = dom then c.qring
    else begin
      let r = Timings.question_ring c.srv.timings d.index in
      c.qring <- r; c.qdb <- d.index; c.qdom <- dom;
      r
    end
  in
  if Timings.record r ~now us then
    Timings.say c.srv.timings
      (Timings.question_line ~db:d.name ~token:(token_name c) ~us ~candidates:(Query.work_of stop) ~rows ~outcome
         (what ^ " " ^ Timings.shape v q sel extra order))

(* An answer is held whole, its cells charged to a ticket (Answer), then sent: the fold on several domains when it is
   large, as fast as before. A Give without Sort past its cells, or the pool's, is asked again and coded as its rows
   come (Answer.stream, on one domain), none held: it is never refused for its size (nothing was sent of the first
   try, which ends in the fold). The work budget and the memory one end the reply too_large, a damaged page met while
   the rows are coded (a text read from its run) damaged: after the frames sent, if any. *)
let find ?view c ~id ~kind d (q : Query.t) (sel : Wire.select) extra order ~timeout =
  let t0 = start c in
  let v = match view with Some v -> v | None -> d.view () in
  let budget = Answer.work_budget q extra in
  let stop = question_stop c timeout in
  let rows = ref 0 in
  let held () =
    Answer.with_ticket (fun ticket ->
        let a = Answer.answer ~ticket ~order ~extra ~budget ~stop v q sel in
        let typs = Array.init a.cols a.typ in
        rows := a.n;
        send_rows c ~id ~kind v.group a.cols
          (fun i b ->
            for j = 0 to a.cols - 1 do
              if a.missing i j then Value.encode b Value.missing else if a.computed j then Value.encode b (a.cell i j) else put_word b v typs.(j) (a.word i j)
            done)
          a.n)
  in
  let outcome =
    match
      match sel with
      | Wire.Give give when order = Question.Top.none -> (
        match held () with
        | () -> ()
        | exception (Answer.Too_large _ as e) -> (
          match Answer.stream ~extra ~budget ~stop v q give with
          | Some (typs, rs) -> rows := stream_rows c ~id ~kind v typs rs
          | None -> raise e))
      | _ -> held ()
    with
    | () -> "ok"
    | exception Gone -> "cancelled"
    | exception Query.Cancelled -> cancelled c; "cancelled"
    | exception Query.Timeout t -> timed_out c ~id ~kind t; "timeout"
    | exception Row_too_large n ->
      err c ~id ~kind "too_large" "a row of %d bytes is over the frame limit of %d: give fewer of its texts at once" n max_rows;
      "too_large"
    | exception Query.Bad m -> err c ~id ~kind "invalid" "%s" m; "invalid"
    | exception Query.Over_budget n ->
      err c ~id ~kind "too_large" "the question passed the server's budget of %d candidates: ask a narrower one, or several" n;
      "too_large"
    | exception Answer.Too_large m -> err c ~id ~kind "too_large" "%s" m; "too_large"
    | exception Pages.Unreadable m -> err c ~id ~kind "damaged" "%s" m; "damaged"
  in
  timed_question c d ~t0 ~stop ~rows:(Some !rows) ~outcome ~what:"find" v q sel extra order

(* ---- writes ---- *)

(* What a write may hold, so that every reply about it fits a frame: a property's (or a rule's) name 255 bytes at
   most, a text [max_text] bytes at most (a Get of a thing of one such fact, its head included, is one frame), and
   new things whose receipt (a temporary id and a number each) fits a frame: past one, refused before it is applied,
   where before it was applied and its receipt could not be read. A group under 400,000 operations (40 bytes of
   receipt at most each: two new things of 10 + 10) is not counted. *)
let max_name = 255
let max_text = Wire.max_frame - 4096

let varint_size n = let rec go n k = if n < 0x80 then k else go (n lsr 7) (k + 1) in if n < 0 then 10 else go n 1

let write_bounds (v : Store.view) ops =
  let refuse code fmt = Printf.ksprintf (fun m -> Some (code, m)) fmt in
  let rec texts = function
    | [] -> None
    | Resolve.Add (_, p, Value.Text n) :: _ when p = Schema.p_name && String.length n > max_name ->
      refuse "invalid" "a name has at most %d bytes, not %d" max_name (String.length n)
    | Resolve.Add (_, _, Value.Text x) :: _ when String.length x > max_text ->
      refuse "too_large" "a text has at most %d bytes, not %d" max_text (String.length x)
    | (Resolve.Delete (_, k) | Resolve.Erase (_, k)) :: _ when String.length k > max_name ->
      refuse "invalid" "a kind's name has at most %d bytes, not %d" max_name (String.length k)
    | _ :: rest -> texts rest
  in
  match texts ops with
  | Some _ as r -> r
  | None ->
    let nops = List.length ops in
    if nops < 400_000 then None
    else begin
      let seen = Hashtbl.create 1024 and size = ref 32 in
      let see x = if x < 0 && not (Hashtbl.mem seen x) then (Hashtbl.replace seen x (); size := !size + varint_size ((2 * -x) - 1) + varint_size (v.next_e + nops * 2)) in
      List.iter
        (function
          | Resolve.Add (e, _, x) | Resolve.Retract (e, _, x) -> see e; (match x with Value.Link t -> see t | _ -> ())
          | Resolve.Expect _ | Resolve.Delete _ | Resolve.Erase _ -> ()
          | Resolve.Incr (e, _, _, into) -> see e; (match into with Some (t, _) -> see t | None -> ()))
        ops;
      if !size > Wire.max_frame then
        refuse "too_large" "a group of %d new things: its receipt would pass the frame limit of %d bytes; write them in several groups" (Hashtbl.length seen) Wire.max_frame
      else None
    end

(* the times to live of a write (Expire), from [now]: its new things by the receipt's numbers *)
let set_expiry d ~now (things : (int * int) list) expire =
  List.iter
    (fun (x, s) ->
      let x = if x < 0 then Option.value (List.assoc_opt x things) ~default:0 else x in
      if x > 0 then if s < 0 then Expiry.persist d.expiry x else Expiry.set d.expiry x (now + (s * 1000)))
    expire

let max_expire_s = 100 * 366 * 86_400

let expire_refusal d ops expire =
  let mentions x = List.exists (function Resolve.Add (e, _, _) | Resolve.Incr (e, _, _, _) -> e = x | _ -> false) ops in
  if expire = [] then None
  else if not d.memory then
    Some (Printf.sprintf "Expire is for a memory database ([[database]] memory = true, or cepheus db add --memory): %s is on the disk" d.name)
  else
    List.find_map
      (fun (x, s) ->
        if s > max_expire_s then Some (Printf.sprintf "Expire: %d seconds is more than a hundred years" s)
        else if x < 0 && not (mentions x) then Some (Printf.sprintf "Expire: the new thing %d is in none of the write's Add" x)
        else if x >= 0 && x < Schema.first_thing then Some (Printf.sprintf "Expire: #%d is no thing of the database" x)
        else None)
      expire

let write ?(report = fun r -> Wire.Receipt r) c ~id ~kind d ?(expire = []) ~serial ~floor ~by ~why ops =
  let t0 = start c in
  if Origin.has_marker why then err c ~id ~kind "invalid" "a why may not start with the server's marker"
  else
    match expire_refusal d ops expire with
    | Some m -> err c ~id ~kind "invalid" "%s" m
    | None when expire <> [] && c.rights.(d.index) <> Some Tokens.Write ->
      (* a thing's time to live deletes it in every kind: the right to write all of the database *)
      err c ~id ~kind "denied" "Expire needs a right to write all of %s" d.name
    | None when ops = [] && expire <> [] ->
      (* times to live alone: set at once, the answer the state they apply to *)
      set_expiry d ~now:(c.srv.now ()) [] expire;
      reply c ~id ~kind (Wire.Receipt { group = (d.view ()).group; things = [] })
    | None ->
    (* the state the write is checked against, read once *)
    let v = d.view () in
    match write_bounds v ops with
    | Some (code, m) -> err c ~id ~kind code "%s" m
    | None ->
    let tok = Option.get c.token in
    (* what its slow line would say of it, taken now: none of its operations is kept until its reply *)
    let shape = Timings.write_shape ops in
    let not_in_flight () = Mutex.protect c.om (fun () -> c.inflight <- c.inflight - 1; Condition.broadcast c.oc) in
    (* the reply of a write, in the thread that ends it (it may be another connection's: a write sent again while
       the first was in flight): its failure ends this connection, never the thread's; out of flight at its end
       whatever happened, so that the connection's end never waits for it in vain *)
    let answer res =
      (match
        Mutex.protect c.om (fun () ->
            let b = c.wbody in
            Buffer.clear b;
            let flags =
              match res with
              | Ok r -> Wire.put_reply b (report r); 0
              | Error e when Engine.is_not_leader e ->
                (* this server stopped leading before the commit: where to send it again *)
                moved_body b (match c.srv.lead () with Some x -> x | None -> "no_leader", Engine.lost_leadership, "");
                Wire.f_error
              | Error e ->
                let code, message = Wire.code_of_error e in
                let message = if code = "io" then hidden c ~id ~kind message else message in
                (* a refusal by the rules names its rule only, to a token that may not read every kind *)
                let message =
                  match c.rights.(d.index) with
                  | Some (Tokens.Kinds _) when code = "invalid" -> Option.value (Reason.public_message message) ~default:message
                  | _ -> message
                in
                Wire.put_reply b (Wire.Err { code; message }); Wire.f_error
            in
            Wire.add_frame c.out ~id ~kind ~flags b);
        (* its time: to its reply coded, its group durable, before it is sent *)
        let now = Histogram.now_us () in
        let us = now - t0 in
        if Timings.write c.srv.timings d.index ~now us then begin
          let group, outcome =
            match res with
            | Ok r -> r.group, "ok"
            | Error e when Engine.is_not_leader e -> 0, "not_leader"
            | Error e -> 0, fst (Wire.code_of_error e)
          in
          Timings.say c.srv.timings (Timings.write_line ~db:d.name ~token:tok.name ~us ~group ~outcome (Timings.write_text v shape))
        end;
        c.flush ()
      with
      | () -> ()
      | exception e -> broke c e);
      not_in_flight ()
    in
    let published = v.group in
    match match c.rights.(d.index) with Some (Tokens.Kinds _ as r) -> unaddable c d.index v r ops | _ -> None with
    | Some m -> err c ~id ~kind "denied" "%s of %s" m d.name
    | None ->
    (* counted in flight before the table may hand [answer] to a write that ends at once *)
    Mutex.protect c.om (fun () -> c.inflight <- c.inflight + 1);
    match Sessions.start d.sessions ~sid:c.session ~token:tok.name ~serial ~floor ~published ~now:(c.srv.now ()) ops answer with
    | exception e -> not_in_flight (); raise e
    | Sessions.Refuse (code, m) -> not_in_flight (); err c ~id ~kind code "%s" m
    | Sessions.Replay r -> not_in_flight (); reply c ~id ~kind (report r)
    | Sessions.Wait -> ()
    | Sessions.Fresh p -> (
      let o = { Origin.token = tok.name; session = c.session; serial; floor } in
      (* a hand-off that fails (the transport could not make the thread of the replies) was never taken: the write
         leaves the connection's flight and its session's, which may send it again; the request then fails *)
      (* the times to live set once the write committed, before its answer: a read after it finds them *)
      let finish res =
        (match res with Ok (r : Engine.receipt) when expire <> [] -> set_expiry d ~now:(c.srv.now ()) r.things expire | _ -> ());
        Sessions.finish d.sessions p res
      in
      match c.submit d ops by (Origin.wrap o why) finish with
      | () -> ()
      | exception e -> Sessions.abandon d.sessions p; not_in_flight (); raise e)

(* ---- files ---- *)

module Vault = Cepheus_vault.Vault

let vault_err c ~id ~kind e =
  let code, m = Files.code_of e in
  err c ~id ~kind code "%s" (if code = "io" || code = "busy" then hidden c ~id ~kind m else m)

(* the last bytes of a file came: its bytes made durable, then the group of its facts written as any write, in the
   session (a Put sent again after a broken connection is applied once: its bytes are found stored, its group
   answered again) *)
let put_end c ~id d (st : Files.put) =
  match st.meta with
  | Wire.Put p -> (
    match Vault.finish st.w with
    | Error e -> vault_err c ~id ~kind:Wire.k_put e
    | Ok (root, size) -> (
      (* a Raft cluster: the file's records on a majority before its facts (G22 on every server); this connection
         waits for it *)
      match if c.srv.raft then c.srv.files_commit d.name ~domain:p.owner ~root else Ok () with
      | Error (code, m) -> err c ~id ~kind:Wire.k_put code "%s" (if code = "io" then hidden c ~id ~kind:Wire.k_put m else m)
      | Ok () ->
        write c ~id ~kind:Wire.k_put d ~serial:p.serial ~floor:p.floor ~by:p.by ~why:p.why
          (Files.facts st.p ~name:p.name ~typ:p.typ ~owner:p.owner ~size ~root)))
  | _ -> ()

let put_feed c ~id ~more d (st : Files.put) data =
  st.bytes <- st.bytes + String.length data;
  if st.bytes > !Files.max_size then begin
    Hashtbl.remove c.puts id;
    err c ~id ~kind:Wire.k_put "too_large" "a file has at most %d bytes" !Files.max_size
  end
  else
    match Vault.feed st.w (Bytes.unsafe_of_string data) 0 (String.length data) with
    | Error e -> Hashtbl.remove c.puts id; vault_err c ~id ~kind:Wire.k_put e
    | Ok () -> if not more then (Hashtbl.remove c.puts id; put_end c ~id d st)

(* a Put: checked whole before a byte is stored (rights, the kind, the bounds, the owner) *)
let put_start c ~id ~more d (req : Wire.request) =
  let kind = Wire.k_put in
  match req with
  | Wire.Put p -> (
    let v = d.view () in
    let refuse code fmt = Printf.ksprintf (fun m -> err c ~id ~kind code "%s" m) fmt in
    if Hashtbl.mem c.puts id then refuse "invalid" "a Put on the id of a Put not finished"
    else if Hashtbl.length c.puts >= Files.max_puts then refuse "too_large" "a connection puts %d files at once at most" Files.max_puts
    else if String.length p.name > Files.max_name || String.length p.typ > Files.max_type then
      refuse "too_large" "a file's name has %d bytes at most, its type %d" Files.max_name Files.max_type
    else if Origin.has_marker p.why then refuse "invalid" "a why may not start with the server's marker"
    else if not (Config.valid_name p.kind) then refuse "invalid" "a file kind's name: lower-case letters, digits, '_' and '-'"
    else
      match Files.props_of v p.kind with
      | Error m -> refuse "invalid" "%s" m
      | Ok props -> (
        let facts = Files.facts props ~name:p.name ~typ:p.typ ~owner:p.owner ~size:0 ~root:(String.make 32 '\000') in
        match match c.rights.(d.index) with Some (Tokens.Kinds _ as r) -> unaddable c d.index v r facts | _ -> None with
        | Some k -> refuse "denied" "this token may not add to the kind %s of %s" k d.name
        | None ->
          if p.owner > 0 && Cepheus.get v p.owner = [] then refuse "invalid" "the owner %d is not a thing of %s" p.owner d.name
          else
            match Files.vault d.files with
            | Error m -> refuse "io" "the vault of %s: %s" d.name (hidden c ~id ~kind m)
            | Ok vt -> (
              match Files.writer d.files vt ~domain:p.owner ~cold:p.cold with
              | Error e -> vault_err c ~id ~kind e
              | Ok w ->
                let st = { Files.w; p = props; meta = req; bytes = 0 } in
                Hashtbl.replace c.puts id (d, st);
                put_feed c ~id ~more d st p.data)))
  | _ -> ()

(* Why (version 16): the proofs of facts of the database as it is now ([view] 0), at most [limit] nodes; for a token
   with rights per kind, a node of a property it may not read (Reason.sources' rule: its kind and every kind its
   derived facts come from) is Hidden, and nothing below it is said *)
let why ?held c ~id ~kind d ~view ~limit facts =
  if limit < 1 || limit > Wire.why_limit then err c ~id ~kind "invalid" "Why's limit is 1 to 100,000 nodes, not %d" limit
  else if view <> 0 then err c ~id ~kind "invalid" "a view is named in place of the database, not in Why's view (%d)" view
  else
    let v = match held with Some v -> v | None -> d.view () in
    let hidden =
      match c.rights.(d.index) with
      | Some (Tokens.Kinds _ as r) -> let t = kinds_table c d.index v r in fun p -> not (bit t p 1)
      | _ -> fun _ -> false
    in
    match Wire.proofs ~hidden v ~limit facts with
    | l -> reply c ~id ~kind (Wire.Proofs l)
    | exception Failure m -> err c ~id ~kind "invalid" "%s" m
    | exception Pages.Unreadable m -> err c ~id ~kind "damaged" "%s" m

(* ---- views and the history (version 16) ----
   A view is held by the connection that asked it (Views): the database as it was after a past group (History.at, on
   its journal), read only, or a fork of it now (Suppose), where writes and rules stay. Its id, named in place of the
   database, reads with the token's rights on the database, checked at each request as for the database. *)

(* the history of database [d], from its journal; None: none here (a test's database). A group's why is the
   application's, the origin the server put before it taken away (Origin) *)
let history_source d =
  match d.journal () with
  | Some j ->
    let back ~before f = Journal.read_backwards j ~before (fun (g : Group.t) -> f { g with why = Origin.why g.why }) in
    Some { History.newest = d.view (); first = Journal.first_group j; back }
  | None -> None

let idle_message () = Printf.sprintf "this view was closed: unused for %d s" (Views.idle / 1000)

(* the views of a connection unused too long, closed (at each view's request, and by the server's ticker) *)
let close_idle c = List.iter (fun h -> close_view c h (idle_message ())) (Views.take_idle c.views ~now:(clock_now ()))

let idle_views srv = List.iter close_idle (Mutex.protect srv.cm (fun () -> Hashtbl.fold (fun _ c l -> c :: l) srv.conns []))

(* a history's failure as a reply: a group out of reach is too_old, the oldest group reached named *)
let history_err c ~id ~kind d = function
  | History.Too_old m ->
    err c ~id ~kind "too_old" "the history of %s reaches back to group %d here (at most %d changes are undone)" d.name m !History.cap
  | History.Failed e -> let code, m = Wire.code_of_error (Engine.of_resolve e) in err c ~id ~kind code "%s" m
  | History.Refused (code, m) -> err c ~id ~kind code "%s" m

(* the properties a token reads in view v, for Revert and Restore: all of them but for rights per kind *)
let reads_of c d v =
  match c.rights.(d.index) with Some (Tokens.Kinds _ as r) -> let t = kinds_table c d.index v r in fun p -> bit t p 1 | _ -> fun _ -> true

(* a walk of the journal that met what it cannot read *)
let walked c ~id ~kind f =
  match f () with
  | () -> ()
  | exception Journal.Damaged m -> err c ~id ~kind "damaged" "%s" m
  | exception Disk.Io m -> err c ~id ~kind "io" "%s" (hidden c ~id ~kind m)
  | exception Resolve.Fail e -> let code, m = Wire.code_of_error (Engine.of_resolve e) in err c ~id ~kind code "%s" m
  | exception Pages.Unreadable m -> err c ~id ~kind "damaged" "%s" m

(* a held view, by its id: one not held (closed, or never given) refused *)
let held_view c ~id ~kind vid =
  close_idle c;
  match Views.find c.views ~now:(clock_now ()) vid with
  | Some h -> Some h
  | None ->
    err c ~id ~kind "closed" "view %d is not held by this connection: it was closed (Close, %d s unused, or the connection ended)" vid
      (Views.idle / 1000);
    None

(* a request's view, with the token's rights on its database now: to read it, or to write it (a Suppose view, with
   a right to write the database: a write is checked the same wherever it goes) *)
let view_of c ~id ~kind vid ~write =
  match held_view c ~id ~kind vid with
  | None -> None
  | Some h ->
    let d = h.hdb in
    let right = if d.index < Array.length c.rights then c.rights.(d.index) else None in
    if Atomic.get d.gone then (err c ~id ~kind "unknown_database" "database %s was dropped" d.name; None)
    else if right = None then (err c ~id ~kind "denied" "this token may not read %s" d.name; None)
    else if write && h.past then (err c ~id ~kind "invalid" "a past view is read-only"; None)
    else if write && not (match right with Some (Tokens.Write | Tokens.Kinds { add = _ :: _; _ }) -> true | _ -> false) then (
      err c ~id ~kind "denied" "this token may not write %s" d.name;
      None)
    else Some (d, h)

let view_state h = Mutex.protect h.hm (fun () -> h.hv)

(* a view's watches: a hub of its own, made at the first; a fork's writes are its frames *)
let view_hub h =
  Mutex.protect h.hm (fun () ->
      match h.hhub with
      | Some x -> x
      | None -> let x = Live.create h.hv ~tag:h.hv.group ~durable:h.hv.group in h.hhub <- Some x; x)

(* a view held by the connection, its [size] changes already taken from the server's room (given back when it is
   not held) *)
let hold c ~id ~kind d ~past ~from ~size v =
  let h = { hdb = d; past; hfrom = from; hm = Mutex.create (); hv = v; hhub = None; hsize = size } in
  close_idle c;
  match Views.add c.views ~now:(clock_now ()) h with
  | None -> give c.srv size; err c ~id ~kind "too_large" "a connection holds %d views at most: close one first" Views.max
  | Some vid ->
    (* the database stays open while the connection holds a view of it ([storage] idle_close) *)
    Mutex.protect c.srv.cm (fun () -> if not (List.mem d.index c.opened) then c.opened <- d.index :: c.opened);
    reply c ~id ~kind (Wire.Viewed vid)

(* operations resolved in a Suppose view at once, the database untouched: its new state's receipt; its watches see it.
   Their room taken first: View_full past History.cap changes in the view or past the server's Views.budget. Raises
   Pages.Unreadable *)
let view_resolve c h ~by ~why ops : (Engine.receipt, Engine.error) result =
  let n = List.length ops in
  let size = Mutex.protect h.hm (fun () -> h.hsize) in
  if size + n > !History.cap then
    raise (View_full (Printf.sprintf "a Suppose view holds %d changes at most: this one holds %d" !History.cap size));
  if not (take c.srv n) then raise (View_full (full_message ()));
  match Mutex.protect h.hm (fun () ->
      let v = h.hv in
      match Resolve.resolve v ~n:(v.group + 1) ~time:(Disk.real.now ()) ~by ~why ops with
      | Ok (v', g, temps) ->
        (* its derived changes counted too, once known *)
        let real = Array.length g.changes in
        give c.srv (n - real);
        h.hsize <- h.hsize + real;
        h.hv <- v';
        Ok (v', g, temps, h.hhub)
      | Error e -> give c.srv n; Error e
      | exception x -> give c.srv n; raise x) with
  | Ok (v', g, temps, hub) ->
    Option.iter (fun x -> Live.frame x ~tag:v'.group [ g ] v'; Live.durable x v'.group) hub;
    Ok { Engine.group = v'.group; things = temps }
  | Error e -> Error (Engine.of_resolve e)

(* a write in a Suppose view: resolved there at once, the database untouched *)
let view_write c ~id ~kind d h ~by ~why ops =
  if Origin.has_marker why then err c ~id ~kind "invalid" "a why may not start with the server's marker"
  else
    let v = view_state h in
    match write_bounds v ops with
    | Some (code, m) -> err c ~id ~kind code "%s" m
    | None -> (
      match match c.rights.(d.index) with Some (Tokens.Kinds _ as r) -> unaddable c d.index v r ops | _ -> None with
      | Some m -> err c ~id ~kind "denied" "%s of %s" m d.name
      | None -> (
        match view_resolve c h ~by ~why ops with
        | Ok r -> reply c ~id ~kind (Wire.Receipt r)
        | Error e -> let code, m = Wire.code_of_error e in err c ~id ~kind code "%s" m
        | exception View_full m -> err c ~id ~kind "too_large" "%s" m
        | exception Pages.Unreadable m -> err c ~id ~kind "damaged" "%s" m))

(* View: a past view (at), or a fork now with these rules and operations (Suppose) *)
let view_open c ~id ~kind d ~at ~ops ~rules =
  match at with
  | Some n -> (
    match history_source d with
    | None -> err c ~id ~kind "invalid" "%s keeps no history on this server" d.name
    | Some src ->
      (* the room of the changes it undoes taken first, what it did not use given back *)
      let room = reserve c.srv ~upto:!History.cap and used = ref 0 in
      if room = 0 then err c ~id ~kind "too_large" "%s" (full_message ())
      else
        Fun.protect ~finally:(fun () -> give c.srv (room - !used)) (fun () ->
            walked c ~id ~kind (fun () ->
                match History.at_sized ~within:room src n with
                | Ok (v, undone) -> used := undone; hold c ~id ~kind d ~past:true ~from:v.group ~size:undone v
                | Error e -> history_err c ~id ~kind d e)))
  | None -> (
    let v = Store.fork (d.view ()) in
    let from = v.group in
    let parsed = List.map (fun (name, text) -> Rules.of_text name text) rules in
    match List.find_map (function Error m -> Some m | Ok _ -> None) parsed with
    | Some m -> err c ~id ~kind "invalid" "%s" m
    | None -> (
      let rules = List.filter_map Result.to_option parsed in
      match Cepheus.define_ops v rules with
      | Error e -> let code, m = Wire.code_of_error e in err c ~id ~kind code "%s" m
      | Ok (defs, _) -> (
        (* a view's changes: those written, and those derived from them *)
        let size = ref 0 in
        let resolve v ops =
          if ops = [] then Ok v
          else match Resolve.resolve v ~n:(v.group + 1) ~time:(Disk.real.now ()) ~by:0 ~why:"suppose" ops with
            | Ok (v', g, _) -> size := !size + Array.length g.changes; Ok v'
            | Error e -> Error e
        in
        let want = List.length defs + List.length ops in
        match match write_bounds v ops with Some (code, m) -> Error (code, m) | None -> Ok () with
        | Error (code, m) -> err c ~id ~kind code "%s" m
        | Ok () when want > !History.cap -> err c ~id ~kind "too_large" "a Suppose view holds %d changes at most, not %d" !History.cap want
        | Ok () when not (take c.srv want) -> err c ~id ~kind "too_large" "%s" (full_message ())
        | Ok () -> (
          match match c.rights.(d.index) with Some (Tokens.Kinds _ as r) when ops <> [] -> unaddable c d.index v r ops | _ -> None with
          | Some m -> give c.srv want; err c ~id ~kind "denied" "%s of %s" m d.name
          | None -> (
            match Result.bind (resolve v defs) (fun v -> resolve v ops) with
            | Ok v -> give c.srv (want - !size); hold c ~id ~kind d ~past:false ~from ~size:!size v
            | Error e -> give c.srv want; let code, m = Wire.code_of_error (Engine.of_resolve e) in err c ~id ~kind code "%s" m
            | exception Pages.Unreadable m -> give c.srv want; err c ~id ~kind "damaged" "%s" m)))))

let unview c ~id ~kind vid =
  match Views.remove c.views vid with
  | Some h -> close_view c h "the view was closed"; reply c ~id ~kind Wire.Unviewed
  | None -> reply c ~id ~kind Wire.Unviewed

(* Groups' reply in one frame: each group with its number of changes and those that fit; past the frame, [before] the
   next group's, to go on from *)
let grouped (gs : Group.t list) ~changes ~before =
  let budget = Wire.max_frame - 4096 and b = Buffer.create 64 and size = ref 16 in
  let rec go acc = function
    | [] -> List.rev acc, before
    | (g : Group.t) :: rest ->
      let head = 48 + String.length g.why in
      if acc <> [] && !size + head > budget then List.rev acc, Some (g.n + 1)
      else begin
        size := !size + head;
        let given = ref [] and k = ref 0 and full = ref false in
        if changes then
          Array.iter
            (fun (ch : Group.change) ->
              if (not !full) && !k < Wire.max_changes then begin
                Buffer.clear b;
                Value.encode b ch.v;
                let n = 24 + Buffer.length b in
                if !size + n <= budget then (size := !size + n; given := ch :: !given; incr k) else full := true
              end)
            g.changes;
        go (({ g with changes = Array.of_list (List.rev !given) }, Array.length g.changes) :: acc) rest
      end
  in
  go [] gs

let groups c ~id ~kind d (f : History.filter) ~changes =
  if f.limit < 1 || f.limit > Wire.max_groups then err c ~id ~kind "invalid" "a limit of %d groups: 1 to %d" f.limit Wire.max_groups
  else
    match history_source d with
    | None -> err c ~id ~kind "invalid" "%s keeps no history on this server" d.name
    | Some src ->
      walked c ~id ~kind (fun () ->
          match History.groups src f with
          | Error e -> history_err c ~id ~kind d (Failed e)
          | Ok (gs, before) ->
            let gs =
              match changes with
              | Wire.Of_things when f.things <> [] ->
                List.map (fun (g : Group.t) -> { g with changes = Array.of_list (List.filter (fun (c : Group.change) -> List.mem c.e f.things) (Array.to_list g.changes)) }) gs
              | _ -> gs
            in
            (* a token with rights per kind reads the changes of the kinds it reads; a group with none of them is not
               said at all (its author and reason neither) *)
            let gs =
              match c.rights.(d.index) with
              | Some (Tokens.Kinds _ as r) ->
                let t = kinds_table c d.index src.newest r in
                List.filter_map
                  (fun (g : Group.t) ->
                    match List.filter (fun (ch : Group.change) -> bit t ch.p 1) (Array.to_list g.changes) with
                    | [] -> None
                    | l -> Some { g with changes = Array.of_list l })
                  gs
              | _ -> gs
            in
            let groups, before = grouped gs ~changes:(changes <> Wire.Without) ~before in
            reply c ~id ~kind (Wire.Grouped { groups; before }))

(* Revert and Restore: the operations from the history, written as a write of the session (serial 0: not sent again) *)
let revert c ~id ~kind d ~groups ~partial ~by ~why =
  if List.length groups > Wire.max_groups then err c ~id ~kind "invalid" "a revert of %d groups at most" Wire.max_groups
  else
    match history_source d with
    | None -> err c ~id ~kind "invalid" "%s keeps no history on this server" d.name
    | Some src ->
      walked c ~id ~kind (fun () ->
          match History.revert ~readable:(reads_of c d src.newest) src groups ~partial with
          | Error e -> history_err c ~id ~kind d e
          | Ok (ops, (r : History.revert_report)) ->
            let report receipt = Wire.Reverted { receipt; reverted = r.reverted; skipped = r.skipped; kept = r.kept } in
            write ~report c ~id ~kind d ~serial:0 ~floor:0 ~by ~why ops)

let restore c ~id ~kind d ~things ~group ~by ~why =
  if List.length things > Wire.max_groups then err c ~id ~kind "invalid" "a restore of %d things at most" Wire.max_groups
  else
    match history_source d with
    | None -> err c ~id ~kind "invalid" "%s keeps no history on this server" d.name
    | Some src ->
      walked c ~id ~kind (fun () ->
          match History.restore ~readable:(reads_of c d src.newest) src things group with
          | Error e -> history_err c ~id ~kind d e
          | Ok ops -> write c ~id ~kind d ~serial:0 ~floor:0 ~by ~why ops)

(* ---- RDF documents in and out (version 16): RdfLoad and RdfDump, run by the server's RDF library
   (Server_rdf.install, which the command's main calls); this library is also the client Cesia's engine links, which
   links no RDF loader: until installed, both are refused ---- *)

(* what an RDF request names: a database, or a view the connection holds (a Suppose view for a load) *)
type rdf_target = { tdb : db; tview : held option }

type rdf_handlers = {
  rdf_load : conn -> id:int -> more:bool -> rdf_target -> Wire.request -> unit;
      (* RdfLoad's first frame: it answers, or registers its feed in [c.feeds] for its Pieces *)
  rdf_dump : conn -> id:int -> rdf_target -> Wire.request -> unit;  (* RdfDump, RdfLoads and Module *)
}

let rdf : rdf_handlers option Atomic.t = Atomic.make None

(* a write the server makes for a request, waited for (an RDF load's groups): to the database's writer, the token's,
   its origin the connection's session with serial 0 (applied as asked, never answered again); Ok once durable and
   in the database's view *)
let write_wait c d ~why ops : (Engine.receipt, Engine.error) result =
  let tok = Option.get c.token in
  let o = { Origin.token = tok.name; session = c.session; serial = 0; floor = 0 } in
  let m = Mutex.create () and cv = Condition.create () and res = ref None in
  c.submit d ops 0 (Origin.wrap o why) (fun r -> Mutex.protect m (fun () -> res := Some r; Condition.signal cv));
  let r = Mutex.protect m (fun () -> while !res = None do Condition.wait cv m done; Option.get !res) in
  (match r with
   | Ok (x : Engine.receipt) ->
     let t0 = Unix.gettimeofday () in
     while (d.view ()).group < x.group && Unix.gettimeofday () -. t0 < 30. do Thread.delay 0.0005 done
   | Error _ -> ());
  r

(* an RDF request's target, with the token's rights: a load needs the right to write all of the database (it declares
   properties), a dump the right to read all of it; a view is read with its database's rights, a past one never
   written *)
let rdf_target c ~id ~kind i ~write =
  let whole d need =
    match c.rights.(d.index) with
    | Some Tokens.Write -> true
    | Some Tokens.Read when not need -> true
    | _ ->
      err c ~id ~kind "denied" "%s needs a right to %s all of %s" (if need then "an RDF load" else "reading RDF") (if need then "write" else "read") d.name;
      false
  in
  if Views.is_view i then
    match view_of c ~id ~kind i ~write with
    | Some (d, h) when whole d write -> Some { tdb = d; tview = Some h }
    | _ -> None
  else
    match if write then writable c ~id ~kind i else readable c ~id ~kind i with
    | Some d when whole d write -> Some { tdb = d; tview = None }
    | _ -> None

(* a file's bytes from [from], [len] of them (-1: to the end), in frames of a MiB with the flag more but the last;
   a failure after some frames ends the reply with an error frame *)
let load c ~id ~kind d ~thing ~prop ~from ~len =
  let v = d.view () in
  let readable_kind =
    match c.rights.(d.index) with Some (Tokens.Kinds _ as r) -> bit (kinds_table c d.index v r) prop 1 | _ -> true
  in
  if not readable_kind then err c ~id ~kind "denied" "this token may not read the kind %s of %s" (kind_name v prop) d.name
  else
    match Files.root_of v thing prop with
    | Error (code, m) -> err c ~id ~kind code "%s" m
    | Ok root -> (
      (* a replica never makes a vault key: its vault opens with its primary's (vault.key copied there) *)
      match Files.vault ~make:(c.srv.read_only () = None) d.files with
      | Error m -> err c ~id ~kind "io" "the vault of %s: %s" d.name (hidden c ~id ~kind m)
      | Ok vt -> (
        match if len >= 0 then Ok len else Result.map (fun s -> s - from) (Vault.size vt root) with
        | Error e -> vault_err c ~id ~kind e
        | Ok len ->
          let b = c.body in
          Buffer.clear b;
          let piece bytes off n =
            let o = ref off and n = ref n in
            while !n > 0 do
              let k = min !n (chunk - Buffer.length b) in
              Buffer.add_subbytes b bytes !o k;
              o := !o + k;
              n := !n - k;
              if Buffer.length b >= chunk then begin
                send_body c ~id ~kind ~flags:Wire.f_more b;
                Buffer.clear b;
                c.flush ()
              end
            done
          in
          match Vault.load vt root ~from ~len piece with
          | Ok () -> send_body c ~id ~kind ~flags:0 b
          | Error e -> vault_err c ~id ~kind e))

(* ---- live questions ---- *)

(* the pushes not yet sent, at most: a watch whose connection holds more falls behind (lagging) *)
let max_pushes = ref (8 lsl 20)

(* the pushes into the output, for the transport's sender: true when there were some *)
let move_pushes c =
  let s = Mutex.protect c.pm (fun () -> let s = Buffer.contents c.pushes in Buffer.clear c.pushes; s) in
  if s = "" then false
  else begin
    Mutex.protect c.om (fun () -> Buffer.add_string c.out s);
    true
  end

(* The watches a connection keeps at most, and the server (its connections together): a watch costs its question's
   template, shared by the watches that differ only in their constants (about 1.3 KB a watch of one template,
   measured: 200,000 of them took 253 MiB), so 65,536 of them hold about 85 MiB; 1,024 a connection, as its writes in
   flight. What their windows and groups keep (Live.kept) counts too: a connection's at most one answer's cells
   (Answer.max_cells), the server's at most Answer.pool_cells, so that a token that may read cannot make the server
   keep, watch by watch, what it may not build for one question. Past any, the Watch is too_large. *)
let max_watches = ref 1024
let max_server_watches = ref 65_536

let watch ?view ?hub c ~id ~kind d (q : Query.t) (sel : Wire.select) ~from ~extra ~order ~timeout =
  let t0 = start c in
  let tok = Option.get c.token in
  let rec columns = function
    | Wire.Give [||] -> q.vars | Give g -> Array.length g | Group (k, a) -> Array.length k + Array.length a | Over (b, _, w) -> columns b + Array.length w
  in
  let cols = columns sel in
  (* G16 at each message: the token may still read the database (the table is read again only when it changed) *)
  let seen = ref (Atomic.get c.srv.tokens) and reads = ref true in
  let allowed () =
    let cur = Atomic.get c.srv.tokens in
    if cur != !seen then begin
      seen := cur;
      reads :=
        match List.find_opt (fun (t : Tokens.token) -> t.name = tok.name && Tokens.equal_ct t.hash tok.hash) cur.tokens with
        | Some t -> (
          match Tokens.right t d.name with
          | None -> false
          | Some (Tokens.Read | Tokens.Write) -> true
          | Some (Tokens.Kinds _ as r) ->
            let v = match view with Some v -> v | None -> d.view () in
            List.for_all (fun (pt : Query.pattern) -> reads_prop v r pt.p) (Ask.patterns q extra))
        | None -> false
    end;
    !reads
  in
  (* a push, under the hub's lock (so before the connection's end has dropped its watches), mostly in the hub's
     thread: its failure (the transport cannot make the thread of the pushes, memory) ends this connection, never the
     hub *)
  (* a row that fits no frame ends the watch too_large; what the hub says of it after (lagging) is dropped *)
  let over = ref false in
  let push (m : Live.msg) =
    let ok =
      Mutex.protect c.pm (fun () ->
          if c.closed || !over then true
          else
            (* a push of several frames whole or not at all: a part of one, then the next, would be joined by the
               client into rows of neither *)
            let n0 = Buffer.length c.pushes in
            try
              match m with
              | Live.Ended e ->
                let b = Buffer.create 64 in
                let code = if allowed () then e.code else "denied" in
                Wire.put_reply b (Wire.Err { code; message = (if code = "denied" then "this token may not read " ^ d.name else e.message) });
                Wire.add_frame c.pushes ~id ~kind:Wire.k_watch ~flags:Wire.f_error b;
                true
              | _ when Buffer.length c.pushes > !max_pushes || not (allowed ()) -> false
              | Answer a -> Wire.add_push c.pushes ~id (Wire.Answer { group = a.group; cols; rows = a.rows }); true
              | Change ch -> Wire.add_push c.pushes ~id (Wire.Change { group = ch.group; cols; added = ch.added; removed = ch.removed }); true
              | Same s -> Wire.add_push c.pushes ~id (Wire.Same s.group); true
            with
            | Wire.Row_too_large n ->
              Buffer.truncate c.pushes n0;
              let b = Buffer.create 128 in
              Wire.put_reply b (Wire.Err { code = "too_large"; message = Printf.sprintf "a row of %d bytes is over the frame limit of %d: watch fewer of its texts at once" n max_rows });
              Wire.add_frame c.pushes ~id ~kind:Wire.k_watch ~flags:Wire.f_error b;
              over := true;
              false
            | e -> Buffer.truncate c.pushes n0; raise e)
    in
    c.wake ();
    ok
  in
  let emit m = match push m with ok -> ok | exception e -> broke c e; true in
  let h = match hub with Some h -> h | None -> d.hub () in
  (* under the hub's lock, its first answer made: kept, or refused before any of it is (the hub, then the pushes'
     lock, as a push takes them); the watches the hub ended are dropped from the counts first *)
  let admit s =
    let cells = Live.kept s in
    Mutex.protect c.pm (fun () ->
        let ended, live = List.partition (fun (_, (_, (s : Live.sub), _)) -> s.gone) c.watching in
        List.iter (fun (_, (_, _, n)) -> let_go c n) ended;
        c.watching <- live;
        let srv = c.srv in
        let refuse fmt = Printf.ksprintf (fun m -> raise (Answer.Too_large m)) fmt in
        if List.length live >= !max_watches then refuse "a connection keeps %d watches at most: unwatch one first" !max_watches;
        if c.kept_cells + cells > !Answer.max_cells then
          refuse "the watches of a connection keep %d cells at most (their windows' rows and their groups): unwatch one first, or watch a smaller Limit" !Answer.max_cells;
        if Atomic.fetch_and_add srv.watches 1 >= !max_server_watches then begin
          ignore (Atomic.fetch_and_add srv.watches (-1));
          refuse "the server keeps %d watches at most: unwatch one first, or watch again in a moment" !max_server_watches
        end;
        if Atomic.fetch_and_add srv.kept cells + cells > !Answer.pool_cells then begin
          ignore (Atomic.fetch_and_add srv.watches (-1));
          ignore (Atomic.fetch_and_add srv.kept (-cells));
          refuse "the watches of the server keep %d cells at most: unwatch one first, or watch again in a moment" !Answer.pool_cells
        end;
        c.kept_cells <- c.kept_cells + cells;
        c.watching <- (id, (h, s, cells)) :: c.watching)
  in
  let stop = question_stop c timeout in
  let outcome =
    match Answer.with_ticket (fun ticket -> Live.subscribe ~extra ~order ~ticket ~budget:(Answer.work_budget q extra) ~stop ~admit h q sel ~from ~emit) with
    | _ -> "ok"
    | exception Query.Cancelled -> cancelled c; "cancelled"
    | exception Query.Timeout t -> timed_out c ~id ~kind t; "timeout"
    | exception Query.Bad m -> err c ~id ~kind "invalid" "%s" m; "invalid"
    | exception Answer.Too_large m -> err c ~id ~kind "too_large" "%s" m; "too_large"
    | exception Query.Over_budget n ->
      err c ~id ~kind "too_large" "the question passed the server's budget of %d candidates: ask a narrower one, or several" n;
      "too_large"
    | exception Pages.Unreadable m -> err c ~id ~kind "damaged" "%s" m; "damaged"
    | exception Failure m -> err c ~id ~kind "stopping" "%s" m; "stopping"
  in
  timed_question c d ~t0 ~stop ~rows:None ~outcome ~what:"watch" (match view with Some v -> v | None -> d.view ()) q sel extra order

let unwatch c ~id ~kind w =
  let found = Mutex.protect c.pm (fun () ->
      let f = List.assoc_opt w c.watching in
      c.watching <- List.filter (fun (i, _) -> i <> w) c.watching;
      Option.iter (fun (_, _, cells) -> let_go c cells) f;
      f)
  in
  Option.iter (fun (h, s, _) -> Live.unsubscribe h s) found;
  reply c ~id ~kind Wire.Unwatched

(* ---- dispatch ---- *)

(* the newest version of the protocol this server speaks (a test makes it 1, to stand for an older server) *)
let speaks = ref Wire.version

let status c =
  let srv = c.srv in
  let conns, reqs = Mutex.protect srv.cm (fun () -> Hashtbl.length srv.conns, Hashtbl.fold (fun _ c n -> n + c.requests) srv.conns 0) in
  [ "server", srv.server_id; "cluster", srv.cluster_id; "uptime_ms", string_of_int (srv.now () - srv.started);
    "connections", string_of_int conns; "requests", string_of_int (reqs + Atomic.get srv.served);
    "gc_minor", string_of_int (Gc.quick_stat ()).minor_collections; "gc_major", string_of_int (Gc.quick_stat ()).major_collections;
    "stopping", string_of_bool (Atomic.get srv.stopping);
    "questions.timed_out", string_of_int (Atomic.get srv.timed_out); "questions.cancelled", string_of_int (Atomic.get srv.cancelled);
    "questions.helpers", string_of_int (Pool.alive ()); "domains", string_of_int (Atomic.get Pool.live); "domains.cap", string_of_int Pool.cap ]
  @ srv.more ()
  @ Timings.server_lines srv.timings
  @ [ "cache.capacity_bytes", string_of_int (Pages.room_pages () * Pages.size); "cache.resident_bytes", string_of_int (Pages.resident_pages () * Pages.size);
      "cache.hits", string_of_int (Atomic.get Pages.hits); "cache.misses", string_of_int (Atomic.get Pages.misses) ]
  @
  let now = Histogram.now_us () in
  List.concat_map
    (fun d ->
      let v = d.view () in
      [ "database." ^ d.name ^ ".group", string_of_int v.group; "database." ^ d.name ^ ".facts", string_of_int (Store.facts v);
        "database." ^ d.name ^ ".resent", string_of_int d.sessions.resent ]
      @ List.map (fun (k, x) -> "database." ^ d.name ^ "." ^ k, x) (d.more ())
      @ Timings.lines srv.timings d.index ~now)
    (List.filter_map Fun.id (Array.to_list (databases srv)))

type action =
  | Continue
  | Close
  | Follows of db * int  (** the connection becomes the database's follow stream (request id): the transport's work *)

(* one complete frame: [r] reads its body *)
let handle c ~id ~kind ~flags (r : Codec.reader) =
  c.requests <- c.requests + 1;
  match Wire.get_request kind r with
  | exception Codec.Short ->
    err c ~id ~kind "invalid" "a malformed request (kind %d)" kind;
    Close
  | exception Wire.Malformed m ->
    err c ~id ~kind "invalid" "a malformed request (kind %d): %s" kind m;
    Close
  | req -> (
    if Atomic.get c.srv.stopping then begin
      (* a Raft cluster's member that stops sends its programs to the leader (it handed its leadership over first) *)
      (* a single server that grows into a Raft cluster (its [lead] says so) sends them back too *)
      (match c.srv.lead () with
       | Some x -> not_here c ~id ~kind x
       | None when c.srv.raft -> not_here c ~id ~kind ("no_leader", "this server is stopping: try again", "")
       | None -> err c ~id ~kind "stopping" "the server is stopping");
      Continue
    end
    else
      match req with
      | Wire.Hello _ when c.session <> 0 ->
        (* one Hello a connection: its token, rights and session stay those of the first (its watches were checked
           against them) *)
        err c ~id ~kind "invalid" "Hello once a connection: this one has shown its token";
        Continue
      | Wire.Hello h ->
        if h.version < Wire.oldest || h.version > !speaks then
          (err c ~id ~kind "version" "protocol %d is not spoken here (%d to %d are)" h.version Wire.oldest !speaks; Close)
        else (
          let tokens = Atomic.get c.srv.tokens in
          match Tokens.check tokens h.token with
          | None -> err c ~id ~kind "auth" "unknown token"; Close
          | Some tok ->
            c.token <- Some tok;
            c.seen <- tokens;
            let reg = Atomic.get c.srv.reg in
            c.seen_reg <- reg;
            c.rights <- rights_of tok reg;
            c.kinds <- Array.make (Array.length c.rights) None;
            c.session <- (if h.session > 0 then h.session else c.srv.new_session ());
            Buffer.clear c.body;
            Wire.put_reply c.body
              (Wire.Welcome { server = c.srv.server_id; cluster = c.srv.cluster_id; session = c.session; frame = Wire.max_frame;
                              inflight = c.srv.max_inflight });
            (* its place: whether it takes writes, where they go if not, the other servers (Wire.place) *)
            let role, writes_to =
              match c.srv.read_only (), c.srv.lead () with
              | Some _, _ -> Wire.r_replica, c.srv.primary ()
              | None, Some (_, _, a) -> Wire.r_follower, a
              | None, None -> Wire.r_writes, ""
            in
            Wire.put_place c.body ~members:(c.srv.members ()) ~role ~writes_to ~peers:(c.srv.peers ());
            send_body c ~id ~kind ~flags:0 c.body;
            Continue)
      | _ when c.token = None -> err c ~id ~kind "auth" "Hello comes first"; Close
      | _ -> (
        refresh_rights c;
        match c.token, req with
        | None, _ -> err c ~id ~kind "auth" "the token was removed"; Close
        | _, Wire.Hello _ -> Continue (* answered above *)
        | _, Wire.Ping s -> reply c ~id ~kind (Wire.Pong s); Continue
        | _, Wire.Reads f ->
          (* version 14: a Raft cluster's member serves this connection's reads (ReadIndex); elsewhere nothing
             changes (a single server reads at itself, a replica's reads are its own) *)
          c.follower <- f && c.srv.raft;
          reply c ~id ~kind (Wire.Status [ "reads", (if c.follower then "follower" else "leader") ]);
          Continue
        | Some tok, Wire.Admin what ->
          if not tok.admin then err c ~id ~kind "denied" "this token is not an admin token"
          else if what = "status" then reply c ~id ~kind (Wire.Status (status c))
          else (
            match c.srv.ops c what with
            | Some (Ok l) -> reply c ~id ~kind (Wire.Status l)
            | Some (Error ((("not_leader" | "no_leader") as code), m)) ->
              (* a Raft cluster's member: the leader's address after the message, as for a write *)
              not_here c ~id ~kind (match c.srv.lead () with Some x -> x | None -> code, m, "")
            | Some (Error (code, m)) -> err c ~id ~kind code "%s" m
            | None -> err c ~id ~kind "invalid" "unknown admin operation %S" what);
          Continue
        | _, Wire.Open name ->
          (* a closed database ([storage] idle_close) is opened again, and one closed between the lookup and the
             record of this connection as well: the record is made under cm, where Core.close_db looks *)
          let rec opening tries =
            let found =
              match Hashtbl.find_opt c.seen_reg.by_name name with
              | Some d -> Some d
              | None when Atomic.get c.srv.reg != c.seen_reg -> refresh_rights c; Hashtbl.find_opt c.seen_reg.by_name name
              | None -> None
            in
          match found with
           | None when tries > 0 && closed_index c.srv name <> None -> (
             match c.srv.wake_db name with
             | Ok _ -> refresh_rights c; opening (tries - 1)
             | Error (code, m) -> err c ~id ~kind code "%s" m)
           | None when c.srv.raft && c.srv.lead () <> None ->
             (* a Raft cluster's member that does not lead: the leader answers (a database added a moment ago may
                not be open here yet) *)
             ignore (leads c ~id ~kind)
           | None -> err c ~id ~kind "unknown_database" "no database %S on this server" name
           | Some d when c.rights.(d.index) = None -> err c ~id ~kind "denied" "this token may not read %s" name
           | Some d when not (here ~read:true c ~id ~kind d) -> ()
           | Some d when
               not
                 (Mutex.protect c.srv.cm (fun () ->
                      match (Atomic.get c.srv.reg).arr.(d.index) with
                      | Some d' when d' == d ->
                        if not (List.mem d.index c.opened) then c.opened <- d.index :: c.opened;
                        Hashtbl.replace c.srv.used d.index (c.srv.now ());
                        true
                      | _ -> false)) ->
             if tries > 0 then (refresh_rights c; opening (tries - 1))
             else err c ~id ~kind "unknown_database" "database %s was closed while it was opened: open it again" name
           | Some d ->
             let v = d.view () in
             let props = ref [] and size = ref 0 in
             for p = Schema.count v.schema - 1 downto 1 do
               match Schema.find v.schema p with Some x -> props := (p, x) :: !props; size := !size + String.length x.name + 20 | None -> ()
             done;
             let one = Buffer.create 64 in
             send_items c ~id ~kind ~head:(fun b -> Codec.put_varint b d.index; Codec.put_varint b v.group) ~count:(List.length !props) ~size:!size
               (fun k -> List.iter (fun x -> Buffer.clear one; Wire.put_prop one x; k one) !props)
          in
          opening 3;
          Continue
        | _, Wire.Get g when Views.is_view g.db ->
          (match view_of c ~id ~kind g.db ~write:false with
           | None -> ()
           | Some (d, h) -> ( try get ~view:(view_state h) c ~id ~kind d g.thing with Pages.Unreadable m -> err c ~id ~kind "damaged" "%s" m));
          Continue
        | _, Wire.Find f when Views.is_view f.db ->
          (match view_of c ~id ~kind f.db ~write:false with
           | None -> ()
           | Some (d, h) ->
             let view = view_state h in
             if kinds_read ~view c ~id ~kind d f.query f.extra then find ~view c ~id ~kind d f.query f.select f.extra f.order ~timeout:f.timeout);
          Continue
        | _, Wire.Write w when Views.is_view w.db ->
          (match view_of c ~id ~kind w.db ~write:true with
           | None -> ()
           | Some _ when w.expire <> [] -> err c ~id ~kind "invalid" "a view is no memory database: Expire is for one"
           | Some (d, h) -> view_write c ~id ~kind d h ~by:w.by ~why:w.why w.ops);
          Continue
        | _, Wire.Watch w when Views.is_view w.db ->
          (match view_of c ~id ~kind w.db ~write:false with
           | None -> ()
           | Some (d, h) ->
             let view = view_state h in
             if kinds_read ~view c ~id ~kind d w.query w.wextra then
               watch ~view ~hub:(view_hub h) c ~id ~kind d w.query w.select ~from:w.from ~extra:w.wextra ~order:w.worder ~timeout:w.wtimeout);
          Continue
        | _, Wire.Why w when Views.is_view w.db ->
          (match view_of c ~id ~kind w.db ~write:false with
           | None -> ()
           | Some (d, h) -> why ~held:(view_state h) c ~id ~kind d ~view:w.view ~limit:w.limit w.facts);
          Continue
        | _, (Wire.Put { db; _ } | Wire.Load { db; _ } | Wire.Erase { db; _ } | Wire.Follow db
             | Wire.View { db; _ } | Wire.Groups { db; _ } | Wire.Revert { db; _ } | Wire.Restore { db; _ }) when Views.is_view db ->
          err c ~id ~kind "invalid" "a view's files, history and follow stream are its database's: name the database";
          Continue
        | _, Wire.View v ->
          (match readable c ~id ~kind v.db with
           | None -> ()
           | Some d when v.at = None && (v.ops <> [] || v.rules <> []) && writable c ~id ~kind v.db = None -> ignore d
           | Some d -> view_open c ~id ~kind d ~at:v.at ~ops:v.ops ~rules:v.rules);
          Continue
        | _, Wire.Unview vid -> unview c ~id ~kind vid; Continue
        | _, Wire.Groups g ->
          (match readable c ~id ~kind g.db with None -> () | Some d -> groups c ~id ~kind d g.filter ~changes:g.changes);
          Continue
        | _, Wire.Revert r ->
          (match writable c ~id ~kind r.db with
           | None -> ()
           | Some d -> revert c ~id ~kind d ~groups:r.groups ~partial:r.partial ~by:r.by ~why:r.why);
          Continue
        | _, Wire.Restore r ->
          (match writable c ~id ~kind r.db with
           | None -> ()
           | Some d -> restore c ~id ~kind d ~things:r.things ~group:r.group ~by:r.by ~why:r.why);
          Continue
        | _, Wire.Get g ->
          (match readable c ~id ~kind g.db with
           | None -> ()
           | Some d -> ( try get c ~id ~kind d g.thing with Pages.Unreadable m -> err c ~id ~kind "damaged" "%s" m));
          Continue
        | _, Wire.Find f ->
          (match readable c ~id ~kind f.db with
           | None -> ()
           | Some d -> if kinds_read c ~id ~kind d f.query f.extra then find c ~id ~kind d f.query f.select f.extra f.order ~timeout:f.timeout);
          Continue
        | _, Wire.Write w ->
          (match writable c ~id ~kind w.db with
           | None -> ()
           | Some d -> write c ~id ~kind d ~expire:w.expire ~serial:w.serial ~floor:w.floor ~by:w.by ~why:w.why w.ops);
          Continue
        | _, Wire.Watch w ->
          (match readable c ~id ~kind w.db with
           | None -> ()
           | Some d -> if kinds_read c ~id ~kind d w.query w.wextra then watch c ~id ~kind d w.query w.select ~from:w.from ~extra:w.wextra ~order:w.worder ~timeout:w.wtimeout);
          Continue
        | _, Wire.Unwatch w -> unwatch c ~id ~kind w; Continue
        | _, Wire.Why w ->
          (match readable c ~id ~kind w.db with
           | None -> ()
           | Some d -> why c ~id ~kind d ~view:w.view ~limit:w.limit w.facts);
          Continue
        | _, (Wire.Put p as req) ->
          let more = flags land Wire.f_more <> 0 in
          (match writable c ~id ~kind p.db with
           | None -> ()
           | Some d when d.memory -> err c ~id ~kind "invalid" "%s is a memory database: its files would be lost at every start; put them in a database on the disk" d.name
           | Some d -> put_start c ~id ~more d req);
          Continue
        | _, Wire.Piece data ->
          (* the pieces of a Put that was refused, or failed, are dropped *)
          (match Hashtbl.find_opt c.puts id with
           | Some (d, st) -> (
             (* G16 at each piece: a token whose right to write went meanwhile ends its put *)
             match writable c ~id ~kind:Wire.k_put d.index with
             | Some _ -> put_feed c ~id ~more:(flags land Wire.f_more <> 0) d st data
             | None -> Hashtbl.remove c.puts id)
           | None -> (match Hashtbl.find_opt c.feeds id with Some f -> f.push data ~more:(flags land Wire.f_more <> 0) | None -> ()));
          Continue
        | _, (Wire.RdfLoad { db; _ } as req) -> (
          match Atomic.get rdf with
          | None -> err c ~id ~kind "invalid" "this server loads no RDF"; Continue
          | Some h ->
            if Hashtbl.mem c.feeds id || Hashtbl.mem c.puts id then err c ~id ~kind "invalid" "an RdfLoad on the id of a request not finished"
            else (match rdf_target c ~id ~kind db ~write:true with Some t -> h.rdf_load c ~id ~more:(flags land Wire.f_more <> 0) t req | None -> ());
            Continue)
        | _, ((Wire.RdfDump { db; _ } | Wire.RdfLoads db | Wire.Module { db; _ }) as req) -> (
          match Atomic.get rdf with
          | None -> err c ~id ~kind "invalid" "this server dumps no RDF"; Continue
          | Some h -> (match rdf_target c ~id ~kind db ~write:false with Some t -> h.rdf_dump c ~id t req | None -> ()); Continue)
        | _, Wire.Erase e ->
          (* irreversible: a right to write every kind of the database *)
          (match db_of c ~id ~kind e.db with
           | None -> ()
           | Some d when c.rights.(e.db) <> Some Tokens.Write -> err c ~id ~kind "denied" "erasing an owner's files needs a right to write all of %s" d.name
           | Some _ when c.srv.read_only () <> None -> read_only c ~id ~kind
           | Some d when d.memory -> err c ~id ~kind "invalid" "%s is a memory database: it holds no file" d.name
           | Some _ when e.owner <= 0 -> err c ~id ~kind "invalid" "an erasure names an owner, a thing: the database's own key (0) is never erased"
           | Some d when c.srv.raft -> (
             (* through the log: every server erases it once committed *)
             match c.srv.files_erase d.name e.owner with
             | Ok () -> reply c ~id ~kind Wire.Erased
             | Error (code, m) -> err c ~id ~kind code "%s" (if code = "io" then hidden c ~id ~kind m else m))
           | Some d -> (
             match Files.vault d.files with
             | Error m -> err c ~id ~kind "io" "the vault of %s: %s" d.name (hidden c ~id ~kind m)
             | Ok vt -> ( match Vault.erase vt e.owner with Ok () -> reply c ~id ~kind Wire.Erased | Error x -> vault_err c ~id ~kind x)));
          Continue
        | _, Wire.Load l ->
          (match readable c ~id ~kind l.db with
           | None -> ()
           | Some d when d.memory -> err c ~id ~kind "invalid" "%s is a memory database: it holds no file" d.name
           | Some d -> load c ~id ~kind d ~thing:l.thing ~prop:l.prop ~from:l.from ~len:l.len);
          Continue
        | _, Wire.Follow i -> (
          (* a reader's right is enough (G16); a follow stream carries nothing else *)
          match readable c ~id ~kind i with
          | None -> Continue
          | Some d when c.srv.raft ->
            err c ~id ~kind "denied" "local reads of %s: not in a Raft cluster yet; this connection reads at the server" d.name;
            Continue
          | Some d when d.memory ->
            err c ~id ~kind "denied" "local reads of %s: a memory database has no file to read; this connection reads at the server" d.name;
            Continue
          | Some d when (match c.rights.(i) with Some (Tokens.Kinds _) -> true | _ -> false) ->
            err c ~id ~kind "denied" "local reads need a right to read every kind of %s: this token reads at the server" d.name;
            Continue
          | Some d ->
            if Mutex.protect c.om (fun () -> c.inflight) > 0 then (err c ~id ~kind "invalid" "Follow on a connection with writes in flight"; Close)
            else Follows (d, id))))

type input =
  | Need  (** a frame is not whole yet: read more *)
  | Full  (** the writes in flight reached the limit *)
  | Flush  (** the replies not yet sent passed [max_out]: send them, then give the rest again *)
  | Shut
  | Follow of db * int  (** the connection becomes a follow stream (Follows) *)

(* The frames a connection may send before its Hello, at most: a Hello is a version, a token (at most 256 characters
   are looked at: Tokens.check), a program's name and a session, a few hundred bytes. 4 KiB leaves a long name room,
   and a peer that has shown no token cannot make the server hold more for it than that (and its 64 KiB of buffer). *)
let max_hello = 4096

(* The replies not yet sent at which a connection stops decoding requests: they go out first (the transport sends
   them, then gives the rest again), so that requests sent together that each ask for much (a Get of a large text, a
   Find of many rows) and are never read hold a MiB of replies and one more reply, not the sum of all of them: the
   back-pressure that the writes in flight have (design 3.5), on what the server sends. The length is read without
   the output's lock: a reply appended by another thread meanwhile is seen at the next frame. *)
let max_out = 1 lsl 20

(* Every complete frame of [buf] from [off] to [stop], until the connection has its limit of writes in flight or
   [max_out] of replies not sent: the offset of the first byte not used, and why it stopped. A frame over the limit (before Hello, over [max_hello])
   closes the connection before its body is read. A request that raises what it does not expect is answered internal and closes the connection
   ([fail]): the frames of its reply sent before (a Find's first rows) end with that error, which the client takes
   as the reply's end. A connection that another of its threads failed ([broke]) reads no more requests. *)
let input c ~arrived buf off stop =
  (* the first frame's start: when its bytes were read (the monotonic clock's microseconds, Net's read for its idle
     limit); 0: it reads the clock *)
  c.mark <- arrived;
  let rec go o =
    if Atomic.get c.failed then o, Shut
    else if c.inflight >= c.srv.max_inflight then o, Full
    else if Buffer.length c.out > max_out then o, Flush
    else if stop - o < 4 then o, Need
    else
      let len = Wire.u32 buf o in
      if len > Wire.max_frame || len < 6 then begin
        err c ~id:0 ~kind:0 "too_large" "a frame of %d bytes (the limit is %d)" len Wire.max_frame;
        o, Shut
      end
      else if c.token = None && len > max_hello then begin
        err c ~id:0 ~kind:0 "too_large" "a frame of %d bytes before Hello (the limit is %d until a token is shown)" len max_hello;
        o, Shut
      end
      else if stop - o < 4 + len then o, Need
      else
        let id = Wire.u32 buf (o + 4) and kind = Bytes.get_uint8 buf (o + 8) and flags = Bytes.get_uint8 buf (o + 9) in
        c.t0 <- c.mark;
        c.mark <- 0;
        match handle c ~id ~kind ~flags (Codec.reader buf (o + Wire.header) (len - 6)) with
        | exception e -> c.t0 <- 0; fail c ~id ~kind e; o + 4 + len, Shut
        | r -> (
          c.t0 <- 0;
          (* a reply's scratch that grew past a chunk gives its memory back (a connection keeps 4 KiB of it) *)
          if Buffer.length c.body > chunk then Buffer.reset c.body;
          if Buffer.length c.scratch > chunk then Buffer.reset c.scratch;
          match r with
          | Continue -> go (o + 4 + len)
          | Close -> o + 4 + len, Shut
          | Follows (d, id) -> o + 4 + len, Follow (d, id))
  in
  go off

(* when the last frame of an input was answered: its question's end, read when it was timed (no clock read), else now *)
let answered_at c = if c.mark > 0 then c.mark else Histogram.now_us ()

(* the reading side waits here while the connection has its limit of writes in flight: it stops reading, the kernel's
   buffers fill, and the program's writes wait (back-pressure, design 3.5) *)
let wait_room c = Mutex.protect c.om (fun () -> while c.inflight >= c.srv.max_inflight do Condition.wait c.oc c.om done)

(* every write in flight answered: before a connection's resources go *)
let drain c = Mutex.protect c.om (fun () -> while c.inflight > 0 do Condition.wait c.oc c.om done)
