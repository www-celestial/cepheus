(* The server process: listeners, I/O domains, a thread a connection, start and stop (design 2.1, 2.3).

   OCaml 5 threads of one domain share its runtime lock, which a system call releases and decoding, reading the
   store and coding do not: the connections are spread over k I/O domains (round robin), each with its own lock, so
   k requests run at once on k cores. A view is a persistent value: reads take no lock between them. Each database
   keeps its writer and syncer in their own domain (Engine.start). *)

open Cepheus

(* never raises: a standard error that cannot be written (its reader gone) must not end the thread that logs (the
   accepting one, the ticker) *)
let log fmt = Printf.ksprintf (fun s -> try prerr_endline ("cepheus: " ^ s) with Sys_error _ -> ()) fmt

type database = {
  core : Core.db;
  mutable live : Engine.live;
  mutable follow : Follow.t;
  mutable watch : Watch.t;  (* its live questions over the wire *)
  mutable page : Unix.file_descr option;
      (* the visibility page, read-only: what every local reader is passed (never closed); none on a replica *)
  mutable checkpointed : int;
  replica : bool ref;  (* its groups come from a primary (Replica): its session table follows them *)
  mutable mem : Mem_disk.t option;  (* a memory database's files *)
  mutable term : int;  (* a Raft cluster's memory database: the term whose leader holds it (-1: none yet) *)
  rm : Mutex.t;  (* its emptying (a memory database of a Raft cluster: a new term) *)
}

(* the databases, by index (None: dropped while the server ran): Core's registry's, with the server's own parts *)
type registry = database option array Atomic.t

let database_at (reg : registry) i = match (Atomic.get reg).(i) with Some d -> d | None -> failwith "a dropped database"
let databases (reg : registry) = List.filter_map Fun.id (Array.to_list (Atomic.get reg))

(* ---- one connection ---- *)

(* The writes of a connection wait in order: one database's writer answers them in the order they were sent, so the
   oldest is always the next to end; a write to another database at the head may hold a later reply a little, never
   lose it. Engine.deliver signals [wc] under [wm]. *)
type waiter = { wm : Mutex.t; wc : Condition.t; q : (Engine.req * ((Engine.receipt, Engine.error) result -> unit)) Queue.t;
                mutable thread : Thread.t option; mutable closing : bool }

let rec write_all fd b o n =
  if n > 0 then
    let k = Unix.write fd b o n in
    write_all fd b (o + k) (n - k)

(* a reply that fails ends its connection there (Core.write), and Sessions.finish answers its waiters whatever its
   table does: what [k] still raises is logged, and the thread goes on to the next write *)
let wait_loop w () =
  let go = ref true in
  while !go do
    Mutex.lock w.wm;
    while (Queue.is_empty w.q && not w.closing) || match Queue.peek_opt w.q with Some (r, _) -> r.res = None | None -> false do
      Condition.wait w.wc w.wm
    done;
    match Queue.take_opt w.q with
    | None -> Mutex.unlock w.wm; go := false
    | Some (r, k) ->
      Mutex.unlock w.wm;
      (try k (Option.get r.res) with e -> Fault.log "a write's reply" e)
  done

(* the sockets of the open connections, shut down at stop so that their threads wake from their reads *)
type sockets = { sm : Mutex.t; open_ : (Unix.file_descr, unit) Hashtbl.t }

(* how a connection's bytes travel: the socket itself (Unix socket), or TLS over it (TCP) *)
type io = { read : Bytes.t -> int -> int -> int; write : Bytes.t -> int -> int -> unit; bye : unit -> unit }

(* The idle limit (cluster.toml, [clients] idle_timeout): a connection must send a whole request within [idle]
   seconds of its previous request, and take what the server sends within [idle] seconds; otherwise it is closed. 0:
   no limit. Before its Hello it has [hello_s] from its accept (or its idle limit, when that is shorter) for its TLS
   handshake and its Hello, whatever its idle limit: a program's client gives up after 5 s (Client.handshake_timeout),
   so twice that turns away no program. The socket's timeouts wake a blocked read or write at least that often
   (SO_RCVTIMEO, SO_SNDTIMEO: socket(7)), and the clock is checked after every read, inside the TLS handshake's loop
   and inside a TLS record's too (Tls.handshake, Tls.read: [waiting]): bytes that trickle in, each within the socket's
   timeout, without making a request do not keep a connection (Slowloris: R. Hansen, 2009). On the monotonic clock
   (Histogram.now_us), which a change of the wall clock does not move: its read after each read is also the start of
   the first request of those bytes (Core.input ~arrived, Timings), and a question's end gives the time of the last
   request, so that timing a request reads the clock no more often than the idle limit did. *)
let hello_s = ref 10.0

(* seconds in microseconds *)
let us s = int_of_float (s *. 1e6)

(* 0.: no timeout *)
let timeouts fd secs =
  Unix.setsockopt_float fd Unix.SO_RCVTIMEO secs;
  Unix.setsockopt_float fd Unix.SO_SNDTIMEO secs

exception Idle of string

let plain fd = { read = Unix.read fd; write = write_all fd; bye = ignore }

let over_tls (t : Tls.t) ~waiting = { read = Tls.read ~waiting t; write = Tls.write t; bye = (fun () -> Tls.close t) }

(* ---- connections that have shown no token yet ----
   A new connection when the server holds max_connections takes the slot of the oldest connection that has shown no
   token (shut down), rather than being refused while such a one holds a slot; one that has shown its token is never
   taken. So peers that open connections and send nothing cannot keep out the programs that show a token: a program
   shows it within milliseconds of its accept, and a flood would have to open max_connections connections within
   that time to take its slot. Keyed by the socket: an entry leaves the table, under its lock, before its socket is
   closed, so a socket shut down here is never one the system gave since to another connection. *)
type unshown = { um : Mutex.t; since : (Unix.file_descr, float) Hashtbl.t }

let unshown = { um = Mutex.create (); since = Hashtbl.create 64 }
let shown fd = Mutex.protect unshown.um (fun () -> Hashtbl.remove unshown.since fd)
let note_unshown fd = Mutex.protect unshown.um (fun () -> Hashtbl.replace unshown.since fd (Unix.gettimeofday ()))

(* the oldest connection that has shown no token, shut down: false when there is none *)
let take_oldest () =
  Mutex.protect unshown.um (fun () ->
      match Hashtbl.fold (fun fd t acc -> match acc with Some (_, t') when t' <= t -> acc | _ -> Some (fd, t)) unshown.since None with
      | None -> false
      | Some (fd, _) ->
        Hashtbl.remove unshown.since fd;
        (try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ());
        true)

(* ---- a follow stream (a local reader, over the Unix socket: Follow) ----
   The connection's thread sends the database's events; another thread waits for the connection's end (the program
   closed it, or the server stops and shuts every socket down). Each run is passed as a descriptor opened for this
   reader alone (its own file offset), and the server's copy closed once sent. *)

let open_ro path = Unix.openfile path [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0

(* the runs' files, opened now, in order; a run a merge removed meanwhile fails (the reader connects again) *)
let run_files (runs : Follow.run list) =
  let opened = ref [] in
  match
    List.iter
      (fun (r : Follow.run) ->
        let fd =
          match r.tmp with
          | Some tmp -> ( try open_ro tmp with Unix.Unix_error (Unix.ENOENT, _, _) -> open_ro r.path)
          | None -> open_ro r.path
        in
        opened := fd :: !opened)
      runs
  with
  | () -> Ok (List.rev !opened)
  | exception Unix.Unix_error (e, _, p) -> List.iter Unix.close !opened; Error (p ^ ": " ^ Unix.error_message e)

let close_all = List.iter (fun fd -> try Unix.close fd with Unix.Unix_error _ -> ())

(* one wire frame, the descriptors riding on its first byte *)
let send_frame fd ~id ~kind ~flags body fds =
  let f = Buffer.create (Buffer.length body + Wire.header) in
  Wire.add_frame f ~id ~kind ~flags body;
  let b = Buffer.to_bytes f in
  Fdpass.send fd b 0 (Bytes.length b) fds

let piece = 1 lsl 20

let send_event fd = function
  | Follow.Frame f ->
    (* the head and the body's first piece, then pieces of the flag more: the last one without it *)
    let n = Buffer.length f.body in
    let b = Buffer.create (min n piece + 32) in
    Wire.put_frame_head b ~vseq:f.vseq ~first:f.first ~count:f.count;
    let k = min n piece in
    Buffer.add_string b (Buffer.sub f.body 0 k);
    send_frame fd ~id:0 ~kind:Wire.k_frame ~flags:(if k < n then Wire.f_more else 0) b [];
    let o = ref k in
    while !o < n do
      let k = min (n - !o) piece in
      let c = Buffer.create k in
      Buffer.add_string c (Buffer.sub f.body !o k);
      o := !o + k;
      send_frame fd ~id:0 ~kind:Wire.k_frame ~flags:(if !o < n then Wire.f_more else 0) c []
    done
  | Follow.Durable v ->
    let b = Buffer.create 16 in
    Codec.put_varint b v;
    send_frame fd ~id:0 ~kind:Wire.k_durable ~flags:0 b []
  | Follow.Runs r -> (
    match run_files r.runs with
    | Error m -> failwith ("a run to pass: " ^ m)
    | Ok fds ->
      let b = Buffer.create 64 in
      Wire.put_runs_push b ~vseq:r.vseq (List.map (fun (x : Follow.run) -> x.lo, x.hi) r.runs);
      Fun.protect ~finally:(fun () -> close_all fds) (fun () -> send_frame fd ~id:0 ~kind:Wire.k_runs ~flags:0 b fds))

(* The stream checks its token's rights before each batch of events, and every second, as a request would (G16): a
   token removed, or no longer allowed to read the database, ends it (the reader then reads through the server, and
   is refused). *)
let follow_stream (c : Core.conn) (d : database) fd ~id ~stopping =
  let fol = d.follow in
  let gone = Atomic.make false in
  let watcher =
    Thread.create
      (fun () ->
        let b = Bytes.create 64 in
        let rec go () =
          match Unix.read fd b 0 64 with
          | 0 -> ()
          | _ -> go ()
          | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINTR), _, _) -> if not (Atomic.get stopping) then go ()
          | exception Unix.Unix_error _ -> ()
        in
        go ();
        Atomic.set gone true;
        Follow.wake fol)
      ()
  in
  let allowed () = Core.refresh_rights c; c.token <> None && (not (Atomic.get d.core.gone)) && c.rights.(d.core.index) <> None in
  (* the stream ends when the program closes it, the server stops, or the token no longer may read (G16: the ticker
     wakes the stream every second, as the token file is read again) *)
  let stop () = Atomic.get gone || Atomic.get stopping || not (allowed ()) in
  (* registered, then the page's and the runs' files opened: a merge may remove a run between the two, then again *)
  let rec start tries =
    let f, vseq, vis = Follow.register fol in
    let runs = Follow.names fol.sdir vis.runs in
    match run_files runs with
    | Ok fds -> Ok (f, vseq, vis, runs, fds)
    | Error m -> Follow.unregister fol f; if tries > 0 && not (stop ()) then start (tries - 1) else Error m
  in
  (* the watcher wakes from its read and ends, whatever ends the stream (what it did not expect goes on to the
     connection's end: serve_conn) *)
  Fun.protect ~finally:(fun () -> (try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ()); Thread.join watcher) @@ fun () ->
  match start 8 with
  | Error m ->
    let b = Buffer.create 64 in
    log "database %s: its files could not be passed to a local reader: %s" d.core.name m;
    Wire.put_reply b (Wire.Err { code = "busy"; message = "the database's files could not be passed (the server's log says why)" });
    (try send_frame fd ~id ~kind:Wire.k_follow ~flags:Wire.f_error b [] with Unix.Unix_error _ -> ())
  | Ok (f, vseq, vis, runs, fds) ->
    Fun.protect ~finally:(fun () -> Follow.unregister fol f) @@ fun () ->
     (try
        let b = Buffer.create 256 in
        Wire.put_reply b (Wire.Start { id = d.live.e.id; vseq; runs = List.map (fun (r : Follow.run) -> r.lo, r.hi) runs });
        (* the page's descriptor is passed, never closed here (its lock); the runs' copies are closed once sent *)
        Fun.protect ~finally:(fun () -> close_all fds) (fun () -> send_frame fd ~id ~kind:Wire.k_follow ~flags:0 b (Option.get d.page :: fds));
        (* the groups after the newest run, up to the state visible under the number; then the number *)
        Follow.catch_up Disk.real d.live.e vis (send_event fd);
        send_event fd (Follow.Frame { vseq; first = vis.group + 1; count = 0; body = Buffer.create 0 });
        let rec loop () =
          match Follow.take ~stop fol f with
          | [] -> ()
          | evs -> if not (stop ()) then (List.iter (send_event fd) evs; loop ())
        in
        loop ()
      with Unix.Unix_error _ | Failure _ | Journal.Damaged _ -> ())

(* ---- the reading buffers ----
   A connection reads into a buffer of 64 KiB, grown to the frame begun when that is longer (16 MiB at most, and only
   once a token was shown: Core.max_hello). What the grown buffers hold beyond their 64 KiB is bounded server-wide:
   a connection waits for room before it grows its own, and its buffer shrinks back once the long frame is used, so
   that many connections that each begin a long frame make the server hold [max_reading] more at most, not
   max_connections times 16 MiB (8 GiB at the default 512). 64 MiB is four frames of the largest size read at once;
   a connection that waits holds nothing but its 64 KiB. *)
let base = 65536
let max_reading = ref (64 lsl 20)

type reading = { rm : Mutex.t; rc : Condition.t; mutable held : int; mutable closing : bool }

let reading = { rm = Mutex.create (); rc = Condition.create (); held = 0; closing = false }

(* room for [n] bytes more; false when the server stops meanwhile *)
let take_room n =
  Mutex.protect reading.rm (fun () ->
      while reading.held > 0 && reading.held + n > !max_reading && not reading.closing do Condition.wait reading.rc reading.rm done;
      if reading.closing then false else (reading.held <- reading.held + n; true))

let give_room n = if n > 0 then Mutex.protect reading.rm (fun () -> reading.held <- reading.held - n; Condition.broadcast reading.rc)

(* at stop: the connections that wait for room end *)
let stop_reading () = Mutex.protect reading.rm (fun () -> reading.closing <- true; Condition.broadcast reading.rc)

(* a connection: its socket is closed here, whatever ends it (its TLS handshake failing, its end, what nothing else
   expected: the thread's end logs that, io_domain) *)
let rec connection (srv : Core.t) (dbs : registry) socks ~idle tls fd =
  Mutex.protect socks.sm (fun () -> Hashtbl.replace socks.open_ fd ());
  Fun.protect ~finally:(fun () ->
      shown fd;
      Mutex.protect socks.sm (fun () -> Hashtbl.remove socks.open_ fd);
      try Unix.close fd with Unix.Unix_error _ -> ())
  @@ fun () ->
  let t0 = Histogram.now_us () in
  let before = if idle > 0 then Float.min !hello_s (float idle) else !hello_s in
  (try timeouts fd before with Unix.Unix_error _ -> ());
  match tls with
  | None -> serve_conn srv dbs ~idle ~t0 ~before fd (fun ~waiting:_ -> plain fd)
  | Some ctx -> (
    (* the handshake in the connection's own thread: its computation (milliseconds) without the runtime lock; a
       peer silent, or slow, past the time before Hello in the middle of it makes it fail, and the connection closes *)
    let waiting () = if Histogram.now_us () - t0 >= us before then failwith (Printf.sprintf "the TLS handshake took more than %g s" before) in
    match Tls.handshake ~waiting ctx fd ~server:true ~host:"" with
    | Ok t -> serve_conn ~tls:t srv dbs ~idle ~t0 ~before fd (over_tls t)
    | Error _ -> ())

and serve_conn ?tls (srv : Core.t) (dbs : registry) ~idle ~t0 ~before fd make_io =
  (* the time of the accept, then of each whole request answered, and of the last read; whether a token was shown *)
  let last = ref t0 and arrived = ref t0 and authed = ref false in
  (* the clock: before Hello, [before] from the accept; then the idle limit from the last request *)
  let over () =
    let now = Histogram.now_us () in
    arrived := now;
    if not !authed then (if now - t0 >= us before then raise (Idle (Printf.sprintf "no Hello within %g s of the connection: it is closed" before)))
    else if idle > 0 && now - !last >= idle * 1_000_000 then raise (Idle (Printf.sprintf "no request for %d s (idle_timeout): the connection is closed" idle))
  in
  let io = make_io ~waiting:over in
  let dead = ref false in
  let scratch = Bytes.create 65536 in
  let c_ref = ref None in
  (* the replies sent in their order: the reading thread and the writes' thread both flush, under the output's lock
     (held through the system calls: the other waits, as it would for the socket); in pieces of 64 KiB, so that no
     copy of the output is kept, and an output that grew past a chunk gives its memory back *)
  let flush () =
    match !c_ref with
    | None -> ()
    | Some (c : Core.conn) ->
      Mutex.protect c.om (fun () ->
          let n = Buffer.length c.out in
          if n > 0 then begin
            if not !dead then begin
              let o = ref 0 in
              try
                while !o < n do
                  let k = min (n - !o) (Bytes.length scratch) in
                  Buffer.blit c.out !o scratch 0 k;
                  io.write scratch 0 k;
                  o := !o + k
                done
              with Unix.Unix_error _ | Failure _ -> dead := true
            end;
            if n > Core.chunk then Buffer.reset c.out else Buffer.clear c.out
          end)
  in
  (* the connection ended from another thread (Core.broke): its reading side shut down, so that the reading thread
     wakes and runs the end below, which still sends *)
  let close () = try Unix.shutdown fd Unix.SHUTDOWN_RECEIVE with Unix.Unix_error _ -> () in
  let w = { wm = Mutex.create (); wc = Condition.create (); q = Queue.create (); thread = None; closing = false } in
  let submit (d : Core.db) ops by why k =
    (* a database dropped since the request was checked: its writer is stopped, the write answered closed *)
    let live = match (Atomic.get dbs).(d.index) with Some x -> Some x.live | None -> None in
    let r = { Engine.w = (ops, by, why); res = None; rm = w.wm; rc = w.wc } in
    (* the thread of the replies made before the write is queued: when it cannot be (the system's limit), nothing was
       taken (Core.write undoes the rest) *)
    Mutex.protect w.wm (fun () ->
        if w.thread = None then w.thread <- Some (Thread.create (wait_loop w) ());
        Queue.push (r, k) w.q;
        Condition.broadcast w.wc);
    if not (match live with Some live -> Engine.submit live (Engine.Write r) | None -> false) then Engine.deliver r (Error Engine.Closed)
  in
  (* the watches' pushes: a thread of the connection's sends them as they come, made at the first; the hubs only append
     to the connection's pushes and wake it, so that a slow program never holds a hub *)
  let pusher = ref None and pm = Mutex.create () and pc = Condition.create () and pending = ref false and ending = ref false in
  let push_loop () =
    let go = ref true in
    while !go do
      Mutex.lock pm;
      while (not !pending) && not !ending do Condition.wait pc pm done;
      pending := false;
      let stop = !ending in
      Mutex.unlock pm;
      (match !c_ref with Some c -> (match if Core.move_pushes c then flush () with () -> () | exception e -> Core.broke c e) | None -> ());
      if stop then go := false
    done
  in
  (* the thread of the pushes not made (the system's limit) raises: the push fails (Core.watch) *)
  let wake () =
    Mutex.protect pm (fun () ->
        pending := true;
        if !pusher = None && not !ending then pusher := Some (Thread.create push_loop ());
        Condition.signal pc)
  in
  (* the program can take nothing more: its output failed, or it closed its side (a question it asked then stops) *)
  let c = Core.connect ~wake ~close ~gone:(fun () -> !dead || Fdpass.peer_closed fd) srv ~flush ~submit in
  c_ref := Some c;
  let buf = ref (Bytes.create base) and have = ref 0 in
  let go = ref true in
  let read_or_idle b o n =
    let rec go () =
      match io.read b o n with
      | k -> k
      | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> over (); go ()
    in
    go ()
  in
  (* the end runs whatever ended the loop: the peer, the idle limit, a request (Core.input answered it), another
     thread's failure (Core.broke), or what the loop did not expect (said with request id 0) *)
  Fun.protect ~finally:(fun () ->
      (* the writes in flight are answered (or fail to send) before the connection goes; its watches end; then the
         last word, once no other thread of the connection runs *)
      Core.drain c;
      Core.disconnect c;
      Mutex.protect pm (fun () -> ending := true; Condition.signal pc);
      Option.iter Thread.join (Mutex.protect pm (fun () -> !pusher));
      Mutex.protect w.wm (fun () -> w.closing <- true; Condition.broadcast w.wc);
      Option.iter Thread.join w.thread;
      Core.ending c;
      flush ();
      give_room (Bytes.length !buf - base);
      try io.bye () with Unix.Unix_error _ | Failure _ -> ())
  @@ fun () ->
  try
     while !go do
       (* the frames already here first; a read only when a frame is not whole *)
       let requests = c.requests in
       let used, why = Core.input c ~arrived:!arrived !buf 0 !have in
       if c.requests > requests then last := Core.answered_at c;
       if (not !authed) && c.token <> None then begin
         (* a token shown: the idle limit from now on, and the connection is never taken for a new one *)
         authed := true;
         shown fd;
         (try timeouts fd (if idle > 0 then float idle else 0.) with Unix.Unix_error _ -> ())
       end;
       Bytes.blit !buf used !buf 0 (!have - used);
       have := !have - used;
       (* a long frame used: the buffer back to its size, its room given back *)
       if Bytes.length !buf > base && !have <= base then begin
         let b = Bytes.create base in
         Bytes.blit !buf 0 b 0 !have;
         give_room (Bytes.length !buf - base);
         buf := b
       end;
       flush ();
       match why with
       | Core.Shut -> go := false
       | _ when !dead -> go := false
       | Core.Follow (d, id) ->
         (* local reads: over the Unix socket only (a descriptor cannot cross machines) *)
         if tls <> None then begin
           Core.err c ~id ~kind:Wire.k_follow "denied" "local reads are for programs on the server's machine, over its Unix socket";
           flush ()
         end
         else if (match (Atomic.get dbs).(d.index) with Some x -> x.page = None | None -> true) then begin
           (* a replica's state is behind its primary's: a local read there would not see every confirmed write *)
           Core.err c ~id ~kind:Wire.k_follow "denied" "this server is a replica: its reads go through the socket";
           flush ()
         end
         else follow_stream c (database_at dbs d.index) fd ~id ~stopping:srv.stopping;
         go := false
       | Core.Full -> Core.wait_room c
       | Core.Flush -> ()  (* the output was sent above: the frames left are given again *)
       | Core.Need ->
         (* room for the frame begun: its length is known once its first 4 bytes are here *)
         if !have >= 4 then begin
           let need = 4 + Wire.u32 !buf 0 in
           if need > Bytes.length !buf then begin
             if not (take_room (need - Bytes.length !buf)) then raise Exit;
             let b = Bytes.create need in
             Bytes.blit !buf 0 b 0 !have;
             buf := b
           end
         end;
         let k = read_or_idle !buf !have (Bytes.length !buf - !have) in
         if k = 0 then go := false
         else begin
           have := !have + k;
           (* bytes that trickle in without a whole request do not keep the connection *)
           over ()
         end
     done
   with
   | Idle m ->
     Core.err c ~id:0 ~kind:0 "idle" "%s" m;
     flush ()
   | Unix.Unix_error _ | Failure _ | Exit -> ()
   | e -> Core.fail c ~id:0 ~kind:0 e

(* ---- I/O domains ---- *)

type iod = { m : Mutex.t; cv : Condition.t; fds : (Unix.file_descr * Tls.ctx option) Queue.t; mutable stop : bool; mutable nconn : int }

(* a thread a connection, in this domain; at stop, the domain ends once its connections have; [opened] counts the
   connections of the server, from their accept to their close *)
let io_domain srv dbs socks ~idle ~opened (io : iod) () =
  let go = ref true in
  while !go do
    Mutex.lock io.m;
    while Queue.is_empty io.fds && not io.stop do Condition.wait io.cv io.m done;
    let fd = Queue.take_opt io.fds in
    if fd <> None then io.nconn <- io.nconn + 1;
    Mutex.unlock io.m;
    match fd with
    | Some (fd, tls) -> (
      let ended () =
        Atomic.decr opened;
        Mutex.protect io.m (fun () -> io.nconn <- io.nconn - 1; Condition.broadcast io.cv)
      in
      (* the thread's end: what no catch of the connection expected (its socket is closed already) is logged *)
      let run () =
        (match connection srv dbs socks ~idle tls fd with () -> () | exception e -> Fault.log "a connection's thread" e);
        ended ()
      in
      match Thread.create run () with
      | _ -> ()
      | exception e ->
        (* no thread for it (the system's limit): closed at once; its program may connect again *)
        Fault.log "a connection's start" e;
        (try Unix.close fd with Unix.Unix_error _ -> ());
        ended ())
    | None -> go := false
  done;
  Mutex.protect io.m (fun () -> while io.nconn > 0 do Condition.wait io.cv io.m done)

(* ---- the data directory ---- *)

let lock_data dir =
  (* a new data directory's name is forced into its parent: a power loss must not take it with its databases *)
  (match Unix.mkdir dir 0o700 with
   | () -> Disk.real.sync_dir (Filename.dirname dir)
   | exception Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  (* one made by hand, or by a mkdir under the usual umask, lets others in: its files hold the facts in the clear (an
     earlier version made them 0644), so it is made the server's alone, and the log says so; one it cannot change
     (another owner) is refused *)
  match
    let st = Unix.stat dir in
    if st.st_perm land 0o077 <> 0 then begin
      Unix.chmod dir (st.st_perm land 0o700);
      log "%s let its group or others in (mode %o): made %o, the server's alone" dir st.st_perm (st.st_perm land 0o700)
    end
  with
  | exception Unix.Unix_error (e, _, _) ->
    Error (Printf.sprintf "%s lets its group or others in and could not be made the server's alone (%s): chmod 700 it" dir (Unix.error_message e))
  | () ->
  let path = Filename.concat dir "cepheus.lock" in
  let fd = Unix.openfile path [ Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC ] 0o600 in
  match Unix.lockf fd Unix.F_TLOCK 0 with
  | () ->
    Unix.ftruncate fd 0;
    let pid = string_of_int (Unix.getpid ()) ^ "\n" in
    ignore (Unix.write_substring fd pid 0 (String.length pid));
    Ok fd
  | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EACCES), _, _) ->
    Unix.close fd;
    Error (Printf.sprintf "%s is held by another server (its pid is in %s)" dir path)

(* the server's id, made at its first start and kept in the data directory *)
let server_id dir =
  let path = Filename.concat dir "cepheus.server" in
  if Sys.file_exists path then String.trim (In_channel.with_open_bin path In_channel.input_all)
  else begin
    let id = "cph-s-" ^ Tokens.hex (Tokens.random 8) in
    Disk.write_file Disk.real path (Bytes.of_string (id ^ "\n"));
    id
  end

(* ---- listeners ---- *)

let unix_listener path =
  Option.iter failwith (Config.long_socket path);
  if Sys.file_exists path then begin
    (* a socket left by a server that died: removed; one a live server answers on: refused *)
    let s = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
    let alive = match Unix.connect s (Unix.ADDR_UNIX path) with () -> true | exception Unix.Unix_error _ -> false in
    Unix.close s;
    if alive then failwith (Printf.sprintf "a server already listens on %s" path);
    Unix.unlink path
  end;
  let s = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  Unix.bind s (Unix.ADDR_UNIX path);
  (* connecting needs the right to write the socket (unix(7)): its owner and its group, whatever the umask made it, so
     that the directory's group is the gate (production.md); the token is still needed *)
  Unix.chmod path 0o660;
  Unix.listen s 256;
  s

let tcp_listener host port =
  let addr = Config.resolve host port in
  let s = Unix.socket ~cloexec:true (Unix.domain_of_sockaddr addr) Unix.SOCK_STREAM 0 in
  Unix.setsockopt s Unix.SO_REUSEADDR true;
  Unix.bind s addr;
  Unix.listen s 256;
  s

(* systemd's readiness: one datagram on $NOTIFY_SOCKET (sd_notify(3)) *)
let notify msg =
  match Sys.getenv_opt "NOTIFY_SOCKET" with
  | None | Some "" -> ()
  | Some p ->
    let p = if p.[0] = '@' then "\000" ^ String.sub p 1 (String.length p - 1) else p in
    (try
       let s = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_DGRAM 0 in
       ignore (Unix.sendto_substring s msg 0 (String.length msg) [] (Unix.ADDR_UNIX p));
       Unix.close s
     with Unix.Unix_error _ -> ())

(* ---- the server ---- *)

let file_stamp path = match Unix.stat path with st -> Some (st.st_mtime, st.st_size, st.st_ino) | exception Unix.Unix_error _ -> None

(* An erasure's hooks (Engine.on_erase, on_compacted): the vault key of each erased thing that owns files destroyed (its
   files unreadable wherever their records went, as Wire.Erase does), on every server that applies the group; after a
   compaction, the commit buffer's rounds and the Raft log's older segments that hold the erased facts' frames leave
   at their next switch (Wal.purge, Raftlog.rotate: the old segments are cut once every member holds what follows) *)
let erase_keys name dir files things =
  if Sys.file_exists (Filename.concat dir "vault") then
    match Files.vault ~make:false files with
    | Error m -> log "database %s: the vault keys of erased things were not erased: %s" name m
    | Ok vt ->
      List.iter
        (fun (x, _) ->
          if Cepheus_vault.Vault.domain_entry vt x <> None then
            match Cepheus_vault.Vault.erase vt x with
            | Ok () -> ()
            | Error e -> log "database %s: the vault key of erased thing %d was not erased: %s" name x (Cepheus_vault.Vault.message e))
        (List.sort_uniq compare things)

(* A memory database's engine (Mem_disk: its journal keeps no history, Engine ~forget), its follow stream (no local
   reader: its number in memory) and its live questions *)
let memory_engine dir =
  let md = Mem_disk.with_dir dir in
  match Engine.open_ ~forget:true (Mem_disk.disk md) dir with
  | Error e -> Error (Engine.message e)
  | Ok e ->
    let follow = Follow.create e (Follow.memory_word ()) and watch = Watch.create e in
    let hooks = { Engine.before = (fun b -> Follow.before follow b; Watch.before watch b); after = (fun () -> Follow.after follow; Watch.after watch) } in
    Ok (md, Engine.start ~follow:hooks e, follow, watch)

let memory_lines (d : database) =
  let e = d.live.e in
  [ "memory", "true"; "memory_bytes", string_of_int (match d.mem with Some m -> Mem_disk.bytes m | None -> 0);
    "expiring", string_of_int (Expiry.size d.core.expiry);
    "merges", string_of_int (Atomic.get e.merged_runs); "merge_us_sum", string_of_int (Atomic.get e.merged_us);
    "merge_bytes", string_of_int (Atomic.get e.merged_bytes) ]

let open_memory (cfg : Config.t) i name =
  let dir = Config.database_dir cfg name in
  match memory_engine dir with
  | Error m -> Error (Printf.sprintf "database %s: %s" name m)
  | Ok (md, live, follow, watch) ->
    let sessions = Sessions.create () in
    let rec d =
      { core =
          { Core.name; index = i; dir; view = (fun () -> Follow.view d.follow); sessions; more = (fun () -> Follow.status d.follow @ Watch.status d.watch @ memory_lines d);
            hub = (fun () -> Watch.hub d.watch);
            files = Files.cell ~master:(fun () -> Error "a memory database holds no file") (Filename.concat dir "vault");
            memory = true; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> Some d.live.e.journal) };
        live; follow; watch; page = None; checkpointed = 0; replica = ref false; mem = Some md; term = -1; rm = Mutex.create () }
    in
    Ok (d, ref (fun () -> []))

(* A memory database emptied (a Raft cluster's new leader holds it empty, as a restart does): a new engine in its
   place; its watches end, a write in flight on the old one is answered closed *)
let empty_memory (d : database) =
  match memory_engine d.core.dir with
  | Error m -> log "database %s: the memory database could not be emptied: %s" d.core.name m
  | Ok (md, live, follow, watch) ->
    let old_live = d.live and old_watch = d.watch and old_follow = d.follow in
    d.live <- live;
    d.follow <- follow;
    d.watch <- watch;
    d.mem <- Some md;
    Sessions.clear d.core.sessions;
    Expiry.clear d.core.expiry;
    Watch.stop old_watch "moved" (Printf.sprintf "the memory database %s was emptied: a new leader holds it" d.core.name);
    Follow.wake old_follow;
    Engine.stop old_live

(* ---- a memory database's things past their time to live (Expiry) ----
   Swept by a read that finds one (Core: Redis's lazy expiry) and by the server's sweeper ten times a second (Redis's
   active expiry, at its default hz): each thing deleted in each kind it has facts in (Resolve.Delete, its links doing
   what their on_delete says), a thousand at most a group, whose why is "cepheus: expire". A thing a link refuses to
   lose (on_delete refuse) keeps its facts and loses its time to live (the log says so). *)
let sweep_batch = 1000
let expire_why = "cepheus: expire"

let deletes (v : Store.view) x =
  let ix = Schema.index v.schema in
  let ks = ref [] in
  Store.iter_facts v x (fun p _ ->
      if p < Array.length ix.pkind then
        let k = ix.pkind.(p) in
        if k >= 0 && not (List.mem k !ks) then ks := k :: !ks);
  List.rev_map (fun k -> Resolve.Delete (x, ix.kinds.(k))) !ks

let sweep_memory (d : database) =
  Mutex.protect d.rm (fun () ->
      let x = d.core.expiry in
      let rec go () =
        match Expiry.past ~limit:sweep_batch x (Disk.real.now ()) with
        | [] -> ()
        | things -> (
          let live = d.live in
          let ops = List.concat_map (deletes (Atomic.get live.e.published)) things in
          match if ops = [] then Ok () else Result.map ignore (Engine.write live ops 0 expire_why) with
          | Ok () -> Expiry.forget x things; if List.length things = sweep_batch then go ()
          | Error (Engine.Invalid _) ->
            List.iter
              (fun t ->
                match deletes (Atomic.get live.e.published) t with
                | [] -> ()
                | ops -> (
                  match Engine.write live ops 0 expire_why with
                  | Ok _ -> ()
                  | Error e -> log "database %s: #%d is past its time to live and kept: %s" d.core.name t (Engine.message e)))
              things;
            Expiry.forget x things
          | Error e -> log "database %s: the things past their time to live were not deleted: %s" d.core.name (Engine.message e))
      in
      go ())

(* One database opened, [i] its index: on the disk (its journal shared with the commit buffer [wal] or the Raft log),
   or in memory. [raft_id]: its id in a Raft cluster; [fresh]: added while the server runs, so that the Raft log holds
   no frame of it yet. *)
let open_one ?(replica = None) ?raft ?(fresh = false) ?id (cfg : Config.t) wal ~raft_id i name =
  if List.mem name cfg.memory then open_memory cfg i name
  else
    let compacted () =
      Wal.purge wal;
      match raft with Some (o : Cluster.opened) -> (try Raftlog.rotate o.rlog with Disk.Io m -> log "the Raft log could not start a segment: %s" m) | None -> ()
    in
    let dir = Config.database_dir cfg name in
    (* a replica's database not copied yet takes its primary's id, and stays empty until its groups come *)
    let made =
      match replica, id with
      | _, Some x -> Ok (fun _ -> x)  (* added while the server runs: the id its catalog's entry gives *)
      | Some p, None when not (Sys.file_exists (Filename.concat dir "cepheus")) -> (
        match Replica.primary_id cfg p name with
        | Ok id -> Ok (fun _ -> id)
        | Error m -> Error (Printf.sprintf "database %s: not copied here yet, and its primary does not give it: %s" name m))
      | _, None -> Ok (if raft <> None then fun _ -> raft_id else Engine.random_id)
    in
    match made with
    | Error m -> Error m
    | Ok id_source ->
    let opened =
      match raft with
      | None -> Engine.open_ ~id_source ~buffer:(Wal.frames wal) ~bootstrap:(replica = None) ~on_compacted:compacted Disk.real dir
      | Some (o : Cluster.opened) ->
        (* a Raft cluster's: the same id and first group on every server; its journal written again from the Raft log *)
        let frames = if fresh then fun _ _ -> [], None else fun id g -> Cluster.frames_for o.rlog ~hint:o.rec_.commit id ~snapshot:g in
        Engine.open_ ~id_source ~raft:frames ~bootstrap_time:0 ~on_compacted:compacted Disk.real dir
    in
    match opened with
    | Error e -> Error (Printf.sprintf "database %s: %s" name (Engine.message e))
    | Ok e when raft <> None && e.id <> raft_id ->
      Engine.close e;
      Error (Printf.sprintf "database %s was not made by this Raft cluster (its id is not the cluster's): a cluster of three starts from empty data directories" name)
    | Ok e ->
      (* what the open set aside (a run that does not check: its groups come back from the journal) *)
      List.iter (log "database %s: %s" name) e.notes;
      let sessions =
        try Ok (Sessions.load Disk.real dir e.id)
        with Journal.Damaged m -> Engine.close e; Error (Printf.sprintf "database %s: %s" name m)
      in
      match sessions with
      | Error m -> Error m
      | Ok sessions -> (
        (* a replica serves no local reader: its visibility number lives in memory until a promotion *)
        match if replica = None && raft = None then (let w, p = Follow.open_page (Follow.page_path e.id) in w, Some p) else Follow.memory_word (), None with
        | exception Unix.Unix_error (err, _, p) ->
          Engine.close e;
          Error (Printf.sprintf "database %s: %s: %s" name p (Unix.error_message err))
        | exception Failure m -> Engine.close e; Error (Printf.sprintf "database %s: %s" name m)
        | word, page ->
          (* the follow stream and the live questions first: the writer calls them from its first frame *)
          let follow = Follow.create e word in
          let watch = Watch.create e in
          (* a replica's and a Raft member's session tables follow the groups they apply *)
          let is_replica = ref (replica <> None || raft <> None) in
          let s_before, s_after = Replica.session_hooks sessions e in
          let hooks =
            { Engine.before = (fun b -> Follow.before follow b; Watch.before watch b; if !is_replica then s_before b);
              after = (fun () -> Follow.after follow; Watch.after watch; if !is_replica then s_after ()) }
          in
          let live = Engine.start ~follow:hooks ~replica:(replica <> None) ~raft:(raft <> None) e in
          let lines = ref (fun () -> []) in
          let core =
            { Core.name; index = i; dir; view = (fun () -> Follow.view follow); sessions;
              more = (fun () -> Follow.status follow @ Watch.status watch @ !lines () @ Space.database_lines dir e);
              hub = (fun () -> Watch.hub watch);
              files =
                Files.cell ~master:(fun () -> Files.master_file (Config.vault_key_path cfg))
                  ~existing:(fun () -> Files.master_file ~make:false (Config.vault_key_path cfg)) (Filename.concat dir "vault");
              memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> Some e.journal) }
          in
          (* the vault keys of erased things: those a crash left before their erase too (each erased once) *)
          e.on_erase <- erase_keys name dir core.files;
          erase_keys name dir core.files (List.map (fun (_, x, k) -> x, k) e.erasures);
          Ok ({ core; live; follow; watch; page; checkpointed = (Atomic.get e.published).group; replica = is_replica; mem = None; term = -1;
                rm = Mutex.create () }, lines))

(* every database of [cfg] (its catalog applied), in parallel, a domain each, at most [domains] at once *)
let open_databases ?(replica = None) ?raft ~raft_id (cfg : Config.t) wal =
  let names = Array.of_list cfg.databases in
  let res = Array.make (Array.length names) (Error "not opened") in
  let i = ref 0 in
  (* a fault nobody expected names its database, rather than end the server with an exception alone *)
  let open_or_say j =
    match open_one ~replica ?raft cfg wal ~raft_id:(raft_id names.(j)) j names.(j) with
    | r -> r
    | exception e -> Error (Printf.sprintf "database %s: its open failed: %s" names.(j) (Printexc.to_string e))
  in
  while !i < Array.length names do
    let batch = List.init (min cfg.domains (Array.length names - !i)) (fun j -> !i + j) in
    let ds = List.map (fun j -> j, Pool.spawn (fun () -> open_or_say j)) batch in
    List.iter (fun (j, d) -> res.(j) <- Domain.join d) ds;
    i := !i + List.length batch
  done;
  let errs = Array.to_list res |> List.filter_map (function Error m -> Some m | Ok _ -> None) in
  if errs <> [] then begin
    Array.iter (function Ok (d, _) -> Engine.stop d.live | Error _ -> ()) res;
    Error (String.concat "; " errs)
  end
  else Ok (Array.map (function Ok d -> d | Error _ -> assert false) res)

(* ---- the databases added and dropped while the server runs ----
   cepheus db add NAME [--memory], cepheus db drop NAME [--force], cepheus db list (Wire's Admin "db add NAME
   [memory]", "db drop NAME [force]", "db list"; an admin token). As PostgreSQL's CREATE DATABASE and DROP DATABASE
   [WITH (FORCE)]: each change is written into the server's catalog (Catalog: DATA/databases.toml, its commit point)
   before anything sees it; a drop is refused while other connections have the database open, unless forced (they
   are refused from then on), and its files go. A primary's replicas take its catalog (Replica, peer protocol 5)
   and do the same; a Raft cluster's change is an entry of its log (Cluster, kind 5), applied by every server in the
   log's order, as etcd and CockroachDB change their ranges through their logs. *)

type changes = {
  ch_cfg : Config.t ref;  (* the databases now *)
  ch_base : Config.t;  (* as the server started (cluster.toml's own: [declared]) *)
  ch_cat : Catalog.t ref;
  ch_m : Mutex.t;  (* one change at a time *)
  ch_reg : registry;
  ch_srv : Core.t;
  ch_wal : Wal.t;
  ch_rep : Replica.t;
  ch_cluster : Cluster.t option;
  ch_raft : Cluster.opened option;
  ch_primary : Config.peer option;  (* a replica's primary *)
  mutable ch_stopped : bool;  (* the server stops: no change from then on *)
}

(* a Raft cluster's change of the databases, entry [i] of its log, into the catalog [cat] (at start: Net applies those
   of the log up to its commit hint that the catalog does not hold yet) *)
let catalog_step (cfg : Config.t) (cat : Catalog.t) i (c : Cluster.catalog) =
  if i <= cat.applied then cat
  else
    let held n = List.mem n (Result.fold ~ok:(fun (c : Config.t) -> c.databases) ~error:(fun _ -> []) (Config.with_catalog cfg cat)) in
    let cat =
      match c with
      | Cluster.Add { cname; _ } when held cname -> cat
      | Cluster.Add { cname; cmemory } -> Catalog.add cat { name = cname; memory = cmemory; id = (if cmemory then "" else Cluster.added_id cfg.id cname i) }
      | Cluster.Drop name when not (held name) -> cat
      | Cluster.Drop name ->
        let declared, declared_memory = cfg.declared in
        let id =
          match Catalog.find cat name with
          | Some e -> if e.id = "" then None else Some e.id
          | None -> if List.mem name declared_memory then None else if List.mem name declared then Some (Cluster.database_id cfg.id name) else None
        in
        Catalog.drop ?id cat name
    in
    { cat with applied = i }

let io_message = function
  | Unix.Unix_error (e, call, p) -> Printf.sprintf "%s %s: %s" call p (Unix.error_message e)
  | Disk.Io m | Failure m | Sys_error m -> m
  | e -> Printexc.to_string e

(* At start: the catalog (a copy from a Raft peer may have brought its own), a Raft cluster's changes up to its
   commit hint applied to it, the configuration made from it, the folders of the databases dropped that a crash left
   removed *)
let start_catalog (cfg : Config.t) raft_o =
  match Catalog.load cfg.data with
  | Error m -> Error m
  | Ok cat0 -> (
    let cat = match raft_o with Some o -> List.fold_left (fun c (i, x) -> catalog_step cfg c i x) cat0 (Cluster.catalog_entries o) | None -> cat0 in
    match if cat != cat0 then Catalog.save cfg.data cat with
    | exception e -> Error (Printf.sprintf "%s: %s" (Catalog.path cfg.data) (io_message e))
    | () -> (
      match Config.with_catalog cfg cat with
      | Error m -> Error m
      | Ok now -> (
        match
          List.iter
            (fun n ->
              let d = Config.database_dir cfg n in
              if (not (List.mem n now.databases)) && Sys.file_exists d then begin
                log "database %s was dropped: its folder %s, which a stop or a crash left, is removed" n d;
                Ops.rmrf d
              end)
            cat.dropped
        with
        | () -> Ok (now, cat)
        | exception e -> Error (io_message e))))

(* database [name] opened and registered, its catalog's entry written already (under [ch_m]) *)
let install ch ?id ~raft_id ~fresh name memory =
  let cur = !(ch.ch_cfg) in
  let cfg = { cur with databases = cur.databases @ [ name ]; memory = (if memory then cur.memory @ [ name ] else cur.memory) } in
  let i = Array.length (Atomic.get ch.ch_reg) in
  match open_one ~replica:ch.ch_primary ?raft:ch.ch_raft ~fresh ?id cfg ch.ch_wal ~raft_id i name with
  | Error m -> Error m
  | Ok (d, lines) -> (
    match
      if not memory then begin
        let rd = Replica.make_db ~name ~dir:d.core.dir ~live:d.live ~follow:d.follow ~sessions:d.core.sessions ~files:d.core.files in
        (match ch.ch_cluster with
         | Some _ -> Journal.share d.live.e.journal (fun _ -> true) ignore
         | None -> Wal.attach ch.ch_wal d.live.e.id d.live.e.journal; lines := (fun () -> Replica.status_lines ch.ch_rep rd));
        Replica.add_db ch.ch_rep rd;
        Option.iter (fun c -> Cluster.add_db c { Cluster.name; id = d.live.e.id; live = d.live; files = d.core.files }) ch.ch_cluster
      end
    with
    | exception e -> Engine.stop d.live; Error (io_message e)
    | () ->
      ch.ch_cfg := cfg;
      Atomic.set ch.ch_reg (Array.append (Atomic.get ch.ch_reg) [| Some d |]);
      Core.add ch.ch_srv d.core;
      log "database %s added%s, index %d" name (if memory then " (in memory)" else "") i;
      Ok d)

(* database [cd] closed and its files removed, its catalog's entry written already (under [ch_m]): its index names
   nothing from then on; the requests on it are refused, its watches and local readers end, a write in flight is
   answered closed *)
let uninstall ch (cd : Core.db) =
  match (Atomic.get ch.ch_reg).(cd.index) with
  | None -> ()
  | Some d ->
    Core.remove ch.ch_srv cd;
    let arr = Array.copy (Atomic.get ch.ch_reg) in
    arr.(cd.index) <- None;
    Atomic.set ch.ch_reg arr;
    let cur = !(ch.ch_cfg) in
    ch.ch_cfg := { cur with databases = List.filter (( <> ) cd.name) cur.databases; memory = List.filter (( <> ) cd.name) cur.memory };
    Watch.stop d.watch "unknown_database" (Printf.sprintf "database %s was dropped" cd.name);
    Follow.wake d.follow;
    if not cd.memory then begin
      Replica.remove_db ch.ch_rep cd.name;
      Option.iter (fun c -> Cluster.remove_db c d.live.e.id) ch.ch_cluster
    end;
    Engine.stop d.live;
    if not cd.memory then begin
      if ch.ch_cluster = None then Wal.detach ch.ch_wal d.live.e.id;
      Files.close cd.files;
      Option.iter (fun fd -> try Unix.close fd with Unix.Unix_error _ -> ()) d.page;
      d.page <- None;
      (try Unix.unlink (Follow.page_path d.live.e.id) with Unix.Unix_error _ -> ());
      try Ops.rmrf cd.dir
      with e -> log "database %s: its folder could not be removed (it is at the next start): %s" cd.name (io_message e)
    end;
    log "database %s dropped" cd.name

let save_catalog ch cat =
  match Catalog.save ch.ch_base.data cat with
  | () -> ch.ch_cat := cat; Ok ()
  | exception e ->
    log "%s could not be written: %s" (Catalog.path ch.ch_base.data) (io_message e);
    Error ("io", Core.own_files)

let find ch name = Hashtbl.find_opt (Atomic.get ch.ch_srv.reg).by_name name

(* ---- databases closed when nobody holds them ([storage] idle_close) ----
   A database on the disk of a single server that no connection holds, that no watch and no local reader follows, and
   that no program used for idle_close seconds is closed: its engine stopped, its vault and follow page closed, its
   index and its catalog entry kept (Core.close_db empties its slot). The next Open of its name, or request on its
   index, opens it again at the same index (Core's wake_db), once however many ask at once: under the changes' lock,
   the second finds it open (as golang.org/x/sync/singleflight). PgBouncer closes an idle server connection after
   server_idle_timeout the same way; a closed database costs its disk only. *)

let closable ch = ch.ch_cluster = None && ch.ch_primary = None && List.length ch.ch_base.peers = 1

let park ch (d : database) =
  Mutex.protect ch.ch_m (fun () ->
      let here = match (Atomic.get ch.ch_reg).(d.core.index) with Some d' -> d' == d | None -> false in
      if here && (not ch.ch_stopped) && (not d.core.memory) && Watch.active d.watch = 0 && Follow.readers d.follow = 0
         && Core.close_db ch.ch_srv d.core
      then begin
        let arr = Array.copy (Atomic.get ch.ch_reg) in
        arr.(d.core.index) <- None;
        Atomic.set ch.ch_reg arr;
        (* what a connection's older view of the registry still holds is refused, and that connection looks again *)
        Atomic.set d.core.gone true;
        Watch.stop d.watch "unknown_database" (Printf.sprintf "database %s was closed: open it again" d.core.name);
        Follow.wake d.follow;
        Replica.remove_db ch.ch_rep d.core.name;
        Engine.stop d.live;
        Wal.detach ch.ch_wal d.live.e.id;
        Files.close d.core.files;
        Option.iter (fun fd -> try Unix.close fd with Unix.Unix_error _ -> ()) d.page;
        d.page <- None;
        (try Unix.unlink (Follow.page_path d.live.e.id) with Unix.Unix_error _ -> ());
        log "database %s closed: nobody used it for %d s ([storage] idle_close)" d.core.name ch.ch_base.idle_close
      end)

let wake ch name =
  Mutex.protect ch.ch_m (fun () ->
      match find ch name with
      | Some cd -> Ok cd  (* opened again by the one that asked first *)
      | None -> (
        match Core.closed_index ch.ch_srv name with
        | None -> Error ("unknown_database", Printf.sprintf "no database %S on this server" name)
        | Some i -> (
          match open_one ~replica:ch.ch_primary !(ch.ch_cfg) ch.ch_wal ~raft_id:"" i name with
          | Error m ->
            log "database %s could not be opened again: %s" name m;
            Error ("unavailable", Printf.sprintf "database %s could not be opened again: %s" name m)
          | Ok (d, lines) -> (
            match
              let rd = Replica.make_db ~name ~dir:d.core.dir ~live:d.live ~follow:d.follow ~sessions:d.core.sessions ~files:d.core.files in
              Wal.attach ch.ch_wal d.live.e.id d.live.e.journal;
              lines := (fun () -> Replica.status_lines ch.ch_rep rd);
              Replica.add_db ch.ch_rep rd
            with
            | exception e -> Engine.stop d.live; Error ("unavailable", Printf.sprintf "database %s could not be opened again: %s" name (io_message e))
            | () ->
              let arr = Array.copy (Atomic.get ch.ch_reg) in
              arr.(i) <- Some d;
              Atomic.set ch.ch_reg arr;
              Core.reopen_db ch.ch_srv d.core;
              log "database %s opened again" name;
              Ok d.core))))

(* every database nobody held for idle_close seconds closed: the ticker's, once a second *)
let park_idle ch =
  if ch.ch_base.idle_close > 0 && closable ch then begin
    let now = Disk.real.now () in
    List.iter
      (fun d ->
        if (not d.core.memory) && Core.users ch.ch_srv d.core.index = 0 && now - Core.last_use ch.ch_srv d.core.index >= ch.ch_base.idle_close * 1000
        then park ch d)
      (databases ch.ch_reg)
  end

(* the size of a folder's files, in bytes *)
let rec dir_size p =
  match Unix.lstat p with
  | { st_kind = Unix.S_DIR; _ } -> Array.fold_left (fun n f -> n + dir_size (Filename.concat p f)) 0 (try Sys.readdir p with Sys_error _ -> [||])
  | { st_kind = Unix.S_REG; st_size; _ } -> st_size
  | _ -> 0
  | exception Unix.Unix_error _ -> 0


let check_add ch name memory =
  let declared, declared_memory = ch.ch_base.declared in
  let dir = Config.database_dir ch.ch_base name in
  if not (Config.valid_name name) then Error ("invalid", "a database's name is of lower-case letters, digits, '_' and '-', 64 at most")
  else if find ch name <> None || Core.closed_index ch.ch_srv name <> None then Error ("exists", Printf.sprintf "database %s exists" name)
  else if List.mem name declared && List.mem name declared_memory <> memory then
    Error ("invalid", Printf.sprintf "cluster.toml declares %s %s: add it so" name (if memory then "on the disk" else "with memory = true"))
  else if (not memory) && Sys.file_exists dir then begin
    log "database %s: the folder %s is there, and this server holds no database of that name: move it away first" name dir;
    Error ("exists", Printf.sprintf "the data folder holds a folder %s, and this server holds no database of that name (its log says where): move it away first" name)
  end
  else Ok ()

let check_drop ch (c : Core.conn) name ~force =
  match find ch name with
  | None -> Error ("unknown_database", Printf.sprintf "no database %S on this server" name)
  | Some cd ->
    let n = Core.users ch.ch_srv ~but:c.cid cd.index in
    if n > 0 && not force then
      Error ("busy", Printf.sprintf "database %s is open on %d other connection%s: close them, or drop it with --force (they are refused from then on)" name n (if n = 1 then "" else "s"))
    else if List.length (databases ch.ch_reg) = 1 then Error ("invalid", Printf.sprintf "%s is the server's last database: add another first" name)
    else Ok (cd, n)

let not_replica ch = match Replica.read_only ch.ch_rep with
  | Some _ -> Error ("read_only", Printf.sprintf "a replica's databases are its primary's: add and drop them there (%s)" (Replica.primary_address ch.ch_rep))
  | None -> Ok ()

(* a Raft cluster's change: its leader's (the Core sends the program on to it) *)
let leads ch = match ch.ch_srv.lead () with Some (code, m, _) -> Error (code, m) | None -> Ok ()

let add_database ch name memory =
  let ( let* ) = Result.bind in
  match ch.ch_cluster with
  | Some c -> (
    (* a Raft cluster: through the log, applied here before the answer (an Open after it finds the database) *)
    let* () = leads ch in
    let* () = Mutex.protect ch.ch_m (fun () -> check_add ch name memory) in
    let* i = Cluster.propose_catalog c (Cluster.Add { cname = name; cmemory = memory }) in
    match find ch name with
    | Some cd when cd.memory || (database_at ch.ch_reg cd.index).live.e.id = Cluster.added_id ch.ch_base.id name i ->
      Ok [ "database", name; "index", string_of_int cd.index; "memory", string_of_bool memory; "raft.index", string_of_int i ]
    | _ -> Error ("exists", Printf.sprintf "database %s was added by another request meanwhile" name))
  | None ->
    let* () = not_replica ch in
    Mutex.protect ch.ch_m (fun () ->
        let* () = if ch.ch_stopped then Error ("stopping", "the server is stopping") else Ok () in
        let* () = check_add ch name memory in
        let old = !(ch.ch_cat) in
        (* the id first, in the catalog: a replica tells this database from an earlier one of the same name by it *)
        let id = if memory then "" else Engine.random_id Disk.real in
        let* () = save_catalog ch (Catalog.add old { name; memory; id }) in
        match install ch ?id:(if memory then None else Some id) ~raft_id:"" ~fresh:false name memory with
        | Ok d -> Ok [ "database", name; "index", string_of_int d.core.index; "memory", string_of_bool memory ]
        | Error m ->
          log "database %s could not be added: %s" name m;
          (try Ops.rmrf (Config.database_dir ch.ch_base name) with _ -> ());
          ignore (save_catalog ch old);
          Error ("io", "the database could not be made (the server's log says why)"))

let drop_database ch (c : Core.conn) name ~force =
  let ( let* ) = Result.bind in
  match ch.ch_cluster with
  | Some cl -> (
    let* () = leads ch in
    let* _, n = Mutex.protect ch.ch_m (fun () -> check_drop ch c name ~force) in
    let* i = Cluster.propose_catalog cl (Cluster.Drop name) in
    Ok [ "database", name; "dropped", "true"; "connections", string_of_int n; "raft.index", string_of_int i ])
  | None ->
    let* () = not_replica ch in
    (* a closed database ([storage] idle_close) is opened first, then dropped as any *)
    let* () = if Core.closed_index ch.ch_srv name <> None then Result.map ignore (wake ch name) else Ok () in
    Mutex.protect ch.ch_m (fun () ->
        let* () = if ch.ch_stopped then Error ("stopping", "the server is stopping") else Ok () in
        let* cd, n = check_drop ch c name ~force in
        let id = if cd.memory then None else Some (database_at ch.ch_reg cd.index).live.e.id in
        let* () = save_catalog ch (Catalog.drop ?id !(ch.ch_cat) name) in
        uninstall ch cd;
        Ok [ "database", name; "dropped", "true"; "connections", string_of_int n ])

let list_databases ch =
  List.map
    (fun d ->
      ( "db." ^ d.core.name,
        Printf.sprintf "%s, index %d, group %d, open on %d connections" (if d.core.memory then "memory" else "disk") d.core.index
          (Atomic.get d.live.e.published).group (Core.users ch.ch_srv d.core.index) ))
    (databases ch.ch_reg)

(* db list details: each database's state (open, closed), last use, size and last backup, open ones first *)
let database_details ch =
  let backups = Ops.last_backups ch.ch_base.data in
  let one name i state dir =
    [ "db." ^ name ^ ".state", state; "db." ^ name ^ ".last_use", Ops.iso_utc (Core.last_use ch.ch_srv i);
      "db." ^ name ^ ".size", string_of_int (match dir with Some d -> dir_size d | None -> 0);
      "db." ^ name ^ ".last_backup", Option.value (List.assoc_opt name backups) ~default:"never" ]
  in
  List.concat_map (fun d -> one d.core.name d.core.index "open" (if d.core.memory then None else Some d.core.dir)) (databases ch.ch_reg)
  @ List.concat_map (fun (i, name) -> one name i "closed" (Some (Config.database_dir !(ch.ch_cfg) name))) (List.sort compare (Core.closed_databases ch.ch_srv))

(* the Admin operations "db ..." *)
let admin_changes ch (c : Core.conn) = function
  | [ "list" ] -> Some (Ok (list_databases ch @ List.map (fun (i, name) -> "db." ^ name, Printf.sprintf "disk, index %d, closed" i) (List.sort compare (Core.closed_databases ch.ch_srv))))
  | [ "list"; "details" ] -> Some (Ok (database_details ch))
  | [ "add"; name ] -> Some (add_database ch name false)
  | [ "add"; name; "memory" ] -> Some (add_database ch name true)
  | [ "drop"; name ] -> Some (drop_database ch c name ~force:false)
  | [ "drop"; name; "force" ] -> Some (drop_database ch c name ~force:true)
  | _ -> Some (Error ("invalid", "db list, db add NAME [memory] or db drop NAME [force]"))

(* a Raft cluster's committed change, in its apply thread, on every server *)
let apply_catalog ch ~index (c : Cluster.catalog) =
  Mutex.protect ch.ch_m (fun () ->
      let cat0 = !(ch.ch_cat) in
      if ch.ch_stopped then Ok false
      else if index <= cat0.applied then Ok true
      else
        let bump () = match save_catalog ch { cat0 with applied = index } with Ok () -> Ok true | Error _ -> Error "the catalog could not be written (the log says why)" in
        match c with
        | Cluster.Add { cname; _ } when find ch cname <> None -> bump ()
        | Cluster.Add { cname; cmemory } -> (
          let dir = Config.database_dir ch.ch_base cname in
          if (not cmemory) && Sys.file_exists dir then begin
            log "database %s: its folder %s, left by an earlier database of that name, is removed" cname dir;
            try Ops.rmrf dir with _ -> ()
          end;
          let id = if cmemory then "" else Cluster.added_id ch.ch_base.id cname index in
          match save_catalog ch { (Catalog.add cat0 { name = cname; memory = cmemory; id }) with applied = index } with
          | Error _ -> Error "the catalog could not be written (the log says why)"
          | Ok () -> (
            match install ch ~raft_id:id ~fresh:true cname cmemory with
            | Ok _ -> Ok true
            | Error m -> Error (Printf.sprintf "database %s could not be added: %s" cname m)))
        | Cluster.Drop name -> (
          match find ch name with
          | None -> bump ()
          | Some cd -> (
            let id = if cd.memory then None else Some (database_at ch.ch_reg cd.index).live.e.id in
            match save_catalog ch { (Catalog.drop ?id cat0 name) with applied = index } with
            | Error _ -> Error "the catalog could not be written (the log says why)"
            | Ok () -> uninstall ch cd; Ok true)))

(* a replica: its primary's catalog, when it differs from its own: written here first (a crash after it opens the
   databases at the next start), then the databases it drops (or made again: another id) dropped here, those it adds
   opened (their groups come as any database's) *)
let follow_catalog ch text =
  Mutex.protect ch.ch_m (fun () ->
      if not ch.ch_stopped then
        match Catalog.of_string "the primary's catalog" text with
        | Error m -> log "the primary's catalog of its databases is refused: %s" m
        | Ok cat -> (
          match Config.with_catalog ch.ch_base cat with
          | Error m -> log "the primary's catalog of its databases is refused: %s" m
          | Ok want -> (
            let p = Catalog.path ch.ch_base.data in
            match if text = "" then (try Unix.unlink p with Unix.Unix_error (Unix.ENOENT, _, _) -> ()) else Catalog.write_file p text with
            | exception e -> log "%s could not be written: %s" p (io_message e)
            | () ->
              ch.ch_cat := cat;
              let other (d : database) =
                (not (List.mem d.core.name want.databases))
                || List.mem d.core.name want.memory <> d.core.memory
                || match Catalog.find cat d.core.name with Some e -> e.id <> "" && e.id <> d.live.e.id | None -> false
              in
              List.iter (fun d -> if other d then uninstall ch d.core) (databases ch.ch_reg);
              List.iter
                (fun name ->
                  if find ch name = None then
                    let memory = List.mem name want.memory in
                    let id = match Catalog.find cat name with Some e when e.id <> "" -> Some e.id | _ -> None in
                    match install ch ?id ~raft_id:"" ~fresh:false name memory with
                    | Ok _ -> ()
                    | Error m -> log "database %s, which the primary added: %s" name m)
                want.databases)))

let checkpoint d =
  let g = (Atomic.get d.live.e.published).group in
  (* a memory database's sessions are lost with it at a stop: never saved *)
  if g <> d.checkpointed && not d.core.memory then begin
    (match Sessions.save Disk.real d.core.dir d.core.sessions ~published:g ~now:(Disk.real.now ()) with
     | () -> ()
     | exception Disk.Io m -> log "database %s: the sessions could not be saved: %s" d.core.name m);
    d.checkpointed <- g
  end

(* The role of the server (Replica): a replica's primary must be another [[peer]]; the epochs a promotion opened are
   written into the databases' histories (again: a promotion a crash cut is made whole) *)
let role_of (cfg : Config.t) =
  match Replica.read_role cfg.data with
  | Error m -> Error m
  | Ok role -> (
    match role with
    | Replica.Replica_of p when p = cfg.me || Replica.peer_of cfg p = None ->
      Error (Printf.sprintf "%s: replica_of = %S names no other [[peer]] of %s" (Replica.role_path cfg.data) p cfg.file)
    | _ -> (
      match Replica.apply_promoted role ~dir_of:(Config.database_dir cfg) with
      | () -> Ok role
      | exception Journal.Damaged m -> Error m
      | exception (Unix.Unix_error (e, _, p)) -> Error (p ^ ": " ^ Unix.error_message e)))

let serve (cfg : Config.t) =
  Mutex.protect reading.rm (fun () -> reading.closing <- false);
  Files.log_made := (fun path -> log "made the vault's master key %s: keep a copy apart from the data (without it, no file opens)" path);
  (* SIGTERM and SIGINT are waited for by the main thread: blocked first, so that every thread and domain made from
     here on (the databases' writers too) blocks them and none of them is killed by one *)
  let sigs = [ Sys.sigterm; Sys.sigint ] in
  ignore (Thread.sigmask Unix.SIG_BLOCK sigs);
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  let raft = Cluster.is_raft cfg in
  if raft then begin
    (* a Raft cluster's frames: never a large group's written by pieces into the journal before its commit (a frame
       past a MiB goes through the Raft log in pieces: Cluster) *)
    Resolve.large_min := max_int;
    Engine.frame_limit := Cluster.frame_limit
  end;
  (* [sparql]: its engine loaded first, so that a server that cannot load it says so before anything opens *)
  match (match cfg.sparql with Some _ -> Sparql_hook.load () | None -> Ok ()) with
  | Error m -> Error ("[sparql]: " ^ m)
  | Ok () ->
  match lock_data cfg.data with
  | Error m -> Error m
  | Ok lockfd -> (
    match role_of cfg with
    | Error m -> Unix.close lockfd; Error m
    | Ok role when raft && role <> Replica.Primary ->
      Unix.close lockfd;
      Error (Printf.sprintf "%s: a Raft cluster elects its leader; a replica's role file has no place in it" (Replica.role_path cfg.data))
    | Ok role ->
    let primary = match role with Replica.Replica_of p -> Replica.peer_of cfg p | _ -> None in
    (* a primary of a cluster of several peers asks the others, while its databases open, whether one was promoted
       after it (an old primary started again after a failover must not take writes) *)
    let several = List.length cfg.peers > 1 || raft in
    let checked = ref (Ok ()) in
    let checker =
      if several && primary = None && not raft then
        Some
          (Thread.create
             (fun () ->
               checked :=
                 match List.map (fun n -> n, Replica.load_epochs (Config.database_dir cfg n)) cfg.databases with
                 | mine -> Replica.check_peers cfg mine
                 | exception Journal.Damaged m -> Error m)
             ())
      else None
    in
    let join_checker () = Option.iter Thread.join checker; !checked in
    Option.iter Pages.set_capacity cfg.cache;
    Engine.erase_within := cfg.erase_within;
    let tokens_file = Config.tokens_path cfg in
    match Tokens.load tokens_file with
    | Error m -> Error m
    | Ok tokens -> (
      let t0 = Unix.gettimeofday () in
      (* the commit buffer's frames, which each database's open writes again into its journal; then the buffer is
         emptied, and every journal shares it *)
      (* a Raft cluster's log and state first: the databases' recovery writes their committed frames again *)
      let raft_log = if raft then Some (Cluster.recover cfg) else None in
      let opened =
        match raft_log with
        | Some (Error m) -> Error m
        | _ -> (
        let raft_o = match raft_log with Some (Ok o) -> Some o | _ -> None in
        (* the databases added and dropped while the server ran (Catalog; a copy from a Raft peer may have brought
           its own) *)
        match start_catalog cfg raft_o with
        | Error m -> Error m
        | Ok (cfg, cat) -> (
        match Wal.recover Disk.real cfg.data with
        | exception Journal.Damaged m -> Error m
        | exception Disk.Io m -> Error m
        | wal -> (
          (* the frames of databases dropped (a crash after the drop, before the buffer was emptied): left *)
          List.iter (fun id -> ignore (Wal.frames wal id)) cat.retired;
          let raft_id name = match Catalog.find cat name with Some e when e.id <> "" -> e.id | _ -> Cluster.database_id cfg.id name in
          match open_databases ~replica:primary ?raft:raft_o ~raft_id cfg wal with
          | Error m -> Error m
          | Ok opened -> (
            let dbs = Array.map fst opened in
            match join_checker (), Wal.start wal with
            | Error m, () -> Array.iter (fun d -> Engine.stop d.live) dbs; Wal.stop wal; Error m
            | Ok (), () ->
              (* a Raft cluster's journals: forced by the Raft log (a committed frame is written without an fsync);
                 a memory database's: by nothing *)
              Array.iter
                (fun d ->
                  if d.core.memory then ()
                  else if raft then Journal.share d.live.e.journal (fun _ -> true) ignore
                  else Wal.attach wal d.live.e.id d.live.e.journal)
                dbs;
              Ok (cfg, cat, wal, opened)
            | exception (Journal.Damaged m | Disk.Io m) -> Array.iter (fun d -> Engine.stop d.live) dbs; Error m))))
      in
      match opened with
      | Error m -> ignore (join_checker ()); Unix.close lockfd; Error m
      | Ok (cfg, cat, wal, opened) -> (
        let dbs = Array.map fst opened in
        (* a replica follows, a primary sends, the databases on the disk *)
        let make_rdb d = Replica.make_db ~name:d.core.name ~dir:d.core.dir ~live:d.live ~follow:d.follow ~sessions:d.core.sessions ~files:d.core.files in
        match Array.map (fun (d, lines) -> if d.core.memory then None else Some (make_rdb d, lines)) opened with
        | exception Journal.Damaged m -> Array.iter (fun d -> Engine.stop d.live) dbs; Wal.stop wal; Unix.close lockfd; Error m
        | rdbs -> (
        let rep = Replica.create cfg role (Array.of_list (List.filter_map (Option.map fst) (Array.to_list rdbs))) in
        let cluster_db d = { Cluster.name = d.core.name; id = d.live.e.id; live = d.live; files = d.core.files } in
        let cluster =
          match raft_log with
          | Some (Ok o) ->
            let c = Cluster.create ~retired:cat.retired cfg o (List.filter_map (fun d -> if d.core.memory then None else Some (cluster_db d)) (Array.to_list dbs)) in
            rep.on_raft <- Some (Cluster.serve_stream c);
            rep.on_copy <- Some (Cluster.serve_copy c);
            (* the peer port takes the members of the cluster (they change while it runs) *)
            rep.is_peer <- Cluster.known c;
            Some c
          | _ -> None
        in
        let raft_status () = match cluster with Some c -> Cluster.status c | None -> [] in
        if not raft then Array.iter (function Some (rd, lines) -> lines := fun () -> Replica.status_lines rep rd | None -> ()) rdbs;
        (* the databases now, by index: those added while the server runs take the next indexes *)
        let reg : registry = Atomic.make (Array.map Option.some dbs) in
        (* a promotion opens each database's visibility page (refused if another server on this machine holds it), then
           lets local readers in *)
        rep.on_promote <-
          (fun rd ->
            let d = databases reg |> List.find (fun d -> d.core.name = rd.Replica.name) in
            match Follow.open_page (Follow.page_path d.live.e.id) with
            | exception Unix.Unix_error (err, _, p) -> failwith (Printf.sprintf "database %s: %s: %s" d.core.name p (Unix.error_message err))
            | word, page -> fun () -> Follow.use_page d.follow word; d.page <- Some page; d.replica := false);
        let opened_ms = (Unix.gettimeofday () -. t0) *. 1e3 in
        let sid = server_id cfg.data in
        (* [files] false: the vaults stay open for a primary's handover (its replicas pull the files its last groups
           cite), closed after it *)
        let stop_all ?(files = true) () =
          Option.iter Cluster.stop cluster;
          List.iter (fun d -> if files then Files.close d.core.files; Engine.stop d.live) (databases reg);
          Wal.stop wal
        in
        (* the databases added and dropped while the server runs (cepheus db add, db drop): set once the core is made *)
        let changes = ref (fun (_ : Core.conn) (_ : string list) -> None) in
        (* cepheus cluster init: this single server grows into a Raft cluster of one, at its restart (Cluster.grow) *)
        let grow () =
          match cfg.tls, Replica.peer_of cfg cfg.me with
          | _ when raft -> Error ("invalid", "this server is a member of a Raft cluster already (cepheus cluster status)")
          | _ when Replica.is_replica rep || List.length cfg.peers > 1 ->
            Error ("invalid", Printf.sprintf "this server is a primary or a replica (%s names %d peers): a Raft cluster is grown from a single server" cfg.file (List.length cfg.peers))
          | None, _ -> Error ("invalid", Printf.sprintf "a Raft cluster's servers reach one another over mutual TLS: %s needs [tls] (cepheus cluster cert)" cfg.file)
          | _, None -> Error ("invalid", Printf.sprintf "[cluster] me names no [[peer]] in %s" cfg.file)
          | Some _, Some me -> (
            (* its peer port must be free: the server would not start again on it *)
            match Config.host_port "[[peer]] address" me.address with
            | exception Config.Bad m -> Error ("invalid", m)
            | h, p -> (
              match tcp_listener h p with
              | exception Unix.Unix_error (e, _, _) -> Error ("invalid", Printf.sprintf "the peer address %s: %s (another program holds it?)" me.address (Unix.error_message e))
              | s ->
                Unix.close s;
                if Atomic.compare_and_set Cluster.grow_asked false true then begin
                  Atomic.set Cluster.restart true;
                  log "cepheus cluster init: this server stops, and starts again as a Raft cluster of one (%s, peer port %s)" cfg.me me.address;
                  ignore (Thread.create (fun () -> Thread.delay 0.2; Unix.kill (Unix.getpid ()) Sys.sigterm) ())
                end;
                Ok [ "cluster.id", cfg.id; "cluster.me", cfg.me; "cluster.peer", me.address; "cluster.client", Config.client_address cfg me;
                     "restart", "the server stops cleanly and starts again as the leader of a Raft cluster of one; then cepheus cluster add" ]))
        in
        let cluster_op c what =
          match what, cluster with
          | [ "init" ], _ -> Some (grow ())
          | _, None -> Some (Error ("invalid", "this server is no member of a Raft cluster (cepheus cluster init grows a single server into one)"))
          | [ "status" ], Some cl -> Some (Ok (Cluster.members_lines cl))
          | [ "add"; address ], Some cl -> Some (Cluster.add_member cl address)
          | [ "remove"; name ], Some cl -> Some (Cluster.remove_member cl name)
          | _ -> ignore c; None
        in
        let ops c what =
          match what with
          | ("promote" | "promote --force") when raft ->
            Some (Error ("invalid", "a Raft cluster elects its leader by itself: promote is for a primary and its replica"))
          | "promote" -> Some (Replica.promote rep ~force:false)
          | "promote --force" -> Some (Replica.promote rep ~force:true)
          | _ -> (
            match List.filter (( <> ) "") (String.split_on_char ' ' what) with
            | "db" :: rest -> !changes c rest
            | "cluster" :: rest -> cluster_op c rest
            | _ -> None)
        in
        (* a memory database: served by a replica's primary; by a Raft cluster's leader, emptied when a new term
           begins (what an earlier leader held is not here) *)
        let memory_gate (cd : Core.db) =
          match cluster with
          | Some c -> (
            match (Atomic.get reg).(cd.index) with
            | Some d ->
              Mutex.protect d.rm (fun () ->
                  let term = Cluster.term c in
                  if d.term <> term then begin
                    if d.term >= 0 then empty_memory d;
                    d.term <- term
                  end);
              None
            | None -> None)
          | None ->
            if Replica.is_replica rep then
              Some ("not_leader", Printf.sprintf "database %s is held in memory by the primary" cd.name, Replica.primary_address rep)
            else None
        in
        let srv =
          Core.create ~server_id:sid ~cluster_id:cfg.id ~dbs:(Array.map (fun d -> d.core) dbs) ~tokens ~now:Disk.real.now
            ~new_session:(fun () -> 1 + (Int64.to_int (String.get_int64_le (Tokens.random 8) 0) land 0x3FFF_FFFF_FFFF_FFFF))
            ~more:(fun () -> (if raft then raft_status () else Wal.status wal @ Replica.server_lines rep) @ Space.server_lines cfg.data)
            ~read_only:(fun () -> Replica.read_only rep) ~primary:(fun () -> Replica.primary_address rep)
            ~peers:(match cluster with
                    | Some c -> fun () -> Cluster.member_addresses c ~others:true
                    | None -> let l = List.filter_map (fun (p : Config.peer) -> if p.pname = cfg.me then None else Some (Config.client_address cfg p)) cfg.peers in fun () -> l)
            ~lead:(match cluster with
                   | Some c -> Cluster.lead c
                   | None ->
                     (* cepheus cluster init: from the request to the restart, the programs try again (no_leader) and
                        find the cluster's leader, this server started again *)
                     fun () -> if Atomic.get Cluster.grow_asked then Some ("no_leader", "this server grows into a Raft cluster (cepheus cluster init): try again", "") else None)
            ~raft
            ?reads:(Option.map (fun c ~follower -> Cluster.read_gate c ~follower) cluster)
            ?files_commit:(Option.map Cluster.files_commit cluster) ?files_erase:(Option.map Cluster.files_erase cluster)
            ~members:(match cluster with Some c -> fun () -> Cluster.member_addresses c ~others:false | None -> fun () -> []) ~ops ~memory_gate
            ~sweep:(fun cd -> match (Atomic.get reg).(cd.index) with Some d -> sweep_memory d | None -> ())
            ~question_timeout:(float_of_int cfg.question_timeout) ~slow_ms:cfg.slow_ms ()
        in
        let ch =
          { ch_cfg = ref cfg; ch_base = cfg; ch_cat = ref cat; ch_m = Mutex.create (); ch_reg = reg; ch_srv = srv; ch_wal = wal; ch_rep = rep;
            ch_cluster = cluster; ch_raft = (match raft_log with Some (Ok o) -> Some o | _ -> None); ch_primary = primary; ch_stopped = false }
        in
        changes := admin_changes ch;
        srv.wake_db <- wake ch;
        Option.iter (fun c -> c.Cluster.on_catalog <- apply_catalog ch) cluster;
        rep.on_catalog <- follow_catalog ch;
        (* TLS for TCP: the server's certificate and key; programs show no certificate (a token) *)
        match
          Option.map
            (fun (t : Config.tls) ->
              match Tls.server_ctx ~ca:t.ca ~cert:t.cert ~key:t.key ~verify_peer:false with
              | Ok ctx -> ctx
              | Error m -> failwith ("[tls]: " ^ m))
            cfg.tls
        with
        | exception Failure m ->
          stop_all ();
          Unix.close lockfd;
          Error m
        | tls_ctx ->
        (* the peer port, for a cluster of several peers only: mutual TLS, a certificate of the cluster's CA naming a
           [[peer]] *)
        match
          let peer_ctx =
            match cfg.tls with
            | Some t when several -> (
              match Tls.server_ctx ~ca:t.ca ~cert:t.cert ~key:t.key ~verify_peer:true with Ok c -> Some c | Error m -> failwith ("[tls]: " ^ m))
            | _ -> None
          in
          let sock = Option.map unix_listener (Config.socket_path cfg) in
          let tcp = Option.map (fun (h, p) -> tcp_listener h p) cfg.listen in
          let peer =
            match peer_ctx, Replica.peer_of cfg cfg.me with
            | Some _, Some me -> let h, p = Config.host_port "[[peer]] address" me.address in Some (tcp_listener h p)
            | _ -> None
          in
          sock, tcp, peer, peer_ctx
        with
        | exception ((Failure _ | Unix.Unix_error _) as e) ->
          let m = match e with Unix.Unix_error (err, call, arg) -> Printf.sprintf "%s %s: %s" call arg (Unix.error_message err) | Failure m -> m | _ -> "" in
          stop_all ();
          Unix.close lockfd;
          Error m
        | sock, tcp, peer, peer_ctx ->
          let ios = Array.init cfg.domains (fun _ -> { m = Mutex.create (); cv = Condition.create (); fds = Queue.create (); stop = false; nconn = 0 }) in
          let socks = { sm = Mutex.create (); open_ = Hashtbl.create 64 } in
          let opened = Atomic.make 0 in
          let doms = Array.map (fun io -> Pool.spawn (io_domain srv reg socks ~idle:cfg.idle_timeout ~opened io)) ios in
          (* the domains that help large questions: the cores less one, within what the runtime's cap leaves once the
             databases' writers, the connections' domains and room for the merges are counted (Pool) *)
          Pool.limit := max 0 (min !Pool.limit (Pool.budget () - Atomic.get Pool.live - 4));
          let next = Atomic.make 0 in
          let accepting = Atomic.make true in
          let refused = Atomic.make 0 and noted = ref 0. in
          (* At the limit of connections ([clients] max_connections), a new one is closed at once: over the Unix
             socket after a frame saying why; over TCP with no word, before its TLS handshake, so that a refused
             connection costs no handshake's computation (milliseconds). The log says so at most once a second. *)
          let refuse fd tls =
            Atomic.incr refused;
            if tls = None then begin
              let b = Buffer.create 128 in
              Wire.put_reply b (Wire.Err { code = "too_many_connections";
                                           message = Printf.sprintf "the server holds its limit of %d connections (max_connections)" cfg.max_connections });
              let f = Buffer.create 160 in
              Wire.add_frame f ~id:0 ~kind:0 ~flags:Wire.f_error b;
              (try Unix.setsockopt_float fd Unix.SO_SNDTIMEO 1.0; ignore (Unix.write fd (Buffer.to_bytes f) 0 (Buffer.length f)) with Unix.Unix_error _ -> ())
            end;
            (try Unix.close fd with Unix.Unix_error _ -> ());
            let now = Unix.gettimeofday () in
            if now -. !noted >= 1.0 then begin
              noted := now;
              log "%d connections refused so far: the limit of %d is reached (max_connections)" (Atomic.get refused) cfg.max_connections
            end
          in
          let accept_loop s nodelay tls () =
            while Atomic.get accepting do
              match Unix.accept ~cloexec:true s with
              | fd, _ ->
                (* full: the slot of the oldest connection that has shown no token, if any (it ends a moment later) *)
                if Atomic.fetch_and_add opened 1 >= cfg.max_connections && not (take_oldest ()) then (Atomic.decr opened; refuse fd tls)
                else begin
                  note_unshown fd;
                  (* a peer gone already makes it fail: the connection ends at its first read *)
                  if nodelay then (try Unix.setsockopt fd Unix.TCP_NODELAY true with Unix.Unix_error _ -> ());
                  let io = ios.(Atomic.fetch_and_add next 1 mod Array.length ios) in
                  Mutex.protect io.m (fun () -> Queue.push (fd, tls) io.fds; Condition.signal io.cv)
                end
              | exception Unix.Unix_error ((Unix.EINTR | Unix.ECONNABORTED), _, _) -> ()
              | exception Unix.Unix_error ((Unix.EMFILE | Unix.ENFILE | Unix.ENOBUFS | Unix.ENOMEM), _, _) ->
                (* out of descriptors or memory: the connection waits in the backlog; the server goes on *)
                log "accept: out of file descriptors or memory (raise LimitNOFILE, or lower max_connections)";
                Thread.delay 0.1
              | exception Unix.Unix_error _ -> Atomic.set accepting false
            done
          in
          let acceptors =
            List.filter_map Fun.id
              [ Option.map (fun s -> Thread.create (accept_loop s false None) ()) sock;
                Option.map (fun s -> Thread.create (accept_loop s true tls_ctx) ()) tcp ]
          in
          let peer_acceptor = match peer, peer_ctx with Some s, Some ctx -> Some (Thread.create (Replica.peer_listener rep ctx s) ()) | _ -> None in
          (* [sparql]: the SPARQL Protocol over HTTP, on its own port (its engine loaded as the server started) *)
          let sparql =
            match cfg.sparql, !Sparql_hook.start with
            | Some sc, Some start ->
              let lead_why () = match srv.lead () with None -> None | Some (_, why, _) -> Some why in
              Some
                (start sc ~tls:tls_ctx ~timeout:(Float.of_int cfg.question_timeout)
                   ~dbs:(fun () -> List.map (fun d -> { Sparql_hook.name = d.core.name; view = d.core.view; live = d.live }) (databases reg))
                   ~tokens:(fun () -> Atomic.get srv.tokens) ~reads:lead_why
                   ~writes:(fun () -> match srv.read_only () with Some m -> Some m | None -> lead_why ()))
            | _ -> None
          in
          (* every second: tokens.toml reloaded when it changed, the session tables saved, a tier of runs merged by a
             writer idle since the last second (Engine.tidy), a writer that stopped on a failed disk stops the server
             (G10: systemd starts it again, and recovery decides) *)
          let stamp = ref (file_stamp tokens_file) in
          let failed = Atomic.make None in
          let ticking = Atomic.make true in
          let ticks = ref 0 and expire_every = 3600 and sweeping = Atomic.make false and clocking = Atomic.make false in
          let ticker () =
            while Atomic.get ticking do
              Thread.delay 1.0;
              let s = file_stamp tokens_file in
              if s <> !stamp then begin
                stamp := s;
                match Tokens.load tokens_file with
                | Ok t -> Atomic.set srv.tokens t; log "%s reloaded: %d tokens" tokens_file (List.length t.tokens)
                | Error m -> log "%s not reloaded: %s" tokens_file m
              end;
              (* the databases now; one dropped meanwhile is left (its files go) *)
              let dbs = databases reg in
              List.iter (fun d -> if not (Atomic.get d.core.gone) then try checkpoint d with _ when Atomic.get d.core.gone -> ()) dbs;
              Option.iter
                (fun c ->
                  Cluster.checkpoint c;
                  match Cluster.failed c with
                  | Some m when Atomic.get failed = None -> Atomic.set failed (Some ("Raft: " ^ m)); Unix.kill (Unix.getpid ()) Sys.sigterm
                  | _ -> ())
                cluster;
              List.iter (fun d -> Follow.tick d.follow) dbs;
              List.iter (fun d -> Engine.tidy d.live) dbs;
              (* every hour, the kinds kept so many days lose their older things (Engine.expire), in a thread of its
                 own: its writes wait for the writer as any; a replica's and a Raft follower's are refused *)
              incr ticks;
              if !ticks mod expire_every = 0 then
                ignore
                  (Thread.create
                     (fun () ->
                       List.iter
                         (fun d ->
                           if not !(d.replica) || d.live.raft then
                             match Engine.expire d.live with
                             | Ok 0 -> ()
                             | Ok n -> log "database %s: %d things past their kind's retention erased" d.core.name n
                             | Error e when Engine.is_not_leader e -> ()
                             | Error e -> log "database %s: the retention: %s" d.core.name (Engine.message e))
                         dbs)
                     ());
              (* every ten seconds, the facts of the properties a change of the schema retired (Migrate: dropped, or
                 the old one of a change of type) retracted (Engine.sweep), in a thread of its own, one at a time *)
              if !ticks mod 10 = 0 && not (Atomic.get sweeping) then begin
                let todo =
                  List.filter
                    (fun d -> ((not !(d.replica)) || d.live.raft) && Migrate.sweepable (Atomic.get d.live.e.published))
                    dbs
                in
                if todo <> [] then begin
                  Atomic.set sweeping true;
                  ignore
                    (Thread.create
                       (fun () ->
                         List.iter
                           (fun d ->
                             match Engine.sweep d.live with
                             | Ok 0 -> ()
                             | Ok n -> log "database %s: %d facts of retired properties retracted" d.core.name n
                             | Error e when Engine.is_not_leader e -> ()
                             | Error e -> log "database %s: the sweep: %s" d.core.name (Engine.message e))
                           todo;
                         Atomic.set sweeping false)
                       ())
                end
              end;
              (* every second, the clock of each database whose rules call TODAY, at its local midnight
                 (Core.clock_tick), in a thread of its own, one at a time: its write waits for the writer as any *)
              if not (Atomic.get clocking) then begin
                let todo =
                  List.filter_map
                    (fun d ->
                      if Atomic.get d.core.gone || (!(d.replica) && not d.live.raft) then None
                      else match Core.clock_tick d.core with [] -> None | ops -> Some (d, ops) | exception _ -> None)
                    dbs
                in
                if todo <> [] then begin
                  Atomic.set clocking true;
                  ignore
                    (Thread.create
                       (fun () ->
                         List.iter
                           (fun (d, ops) ->
                             match Engine.write d.live ops 0 Core.clock_why with
                             | Ok _ -> ()
                             | Error e when Engine.is_not_leader e -> ()
                             | Error e -> log "database %s: its clock: %s" d.core.name (Engine.message e))
                           todo;
                         Atomic.set clocking false)
                       ())
                end
              end;
              List.iter
                (fun d -> match d.live.e.stopped with
                   | Some _ when Atomic.get d.core.gone -> ()  (* dropped meanwhile *)
                   | Some e when Atomic.get failed = None ->
                     Atomic.set failed (Some (Printf.sprintf "database %s stopped: %s" d.core.name (Engine.message e)));
                     Unix.kill (Unix.getpid ()) Sys.sigterm
                   | _ -> ())
                dbs;
              (* the views the connections hold, unused too long, closed *)
              Core.idle_views srv;
              (* last, so that nothing above meets a database closed this second *)
              park_idle ch
            done
          in
          let tk = Thread.create ticker () in
          (* ten times a second, the memory databases' things past their time to live (Redis's active expiry), where
             they are served: a primary, a Raft cluster's leader *)
          let sweeper () =
            while Atomic.get ticking do
              Thread.delay 0.1;
              if srv.lead () = None && srv.read_only () = None then
                List.iter
                  (fun d ->
                    if d.core.memory && (not (Atomic.get d.core.gone)) && Expiry.due d.core.expiry (Disk.real.now ()) then
                      try sweep_memory d with e -> log "database %s: the sweep of the times to live: %s" d.core.name (Printexc.to_string e))
                  (databases reg)
            done
          in
          let sw = Thread.create sweeper () in
          log "ready in %.1f ms: %s; %s%s; %d I/O domains, at most %d connections; server %s, cluster %s" opened_ms
            (String.concat ", " (List.map (fun d -> Printf.sprintf "%s%s at group %d" d.core.name (if d.core.memory then " (memory)" else "") (d.core.view ()).group) (databases reg)))
            (match Config.socket_path cfg with Some p -> "socket " ^ p | None -> "no socket")
            ((match cfg.listen with Some (h, p) -> Printf.sprintf ", tcp %s:%d" h p | None -> "")
             ^ match cfg.sparql with Some { listen = h, p; _ } -> Printf.sprintf ", SPARQL http%s://%s:%d/DB/sparql" (if Sparql_hook.loopback h then "" else "s") h p | None -> "")
            cfg.domains cfg.max_connections sid cfg.id;
          (match role with Replica.Replica_of p -> log "a replica of %s: its writes go to the primary" p | _ -> ());
          Replica.start_followers rep;
          Option.iter
            (fun c ->
              log "a member of a Raft cluster (%s): an election within %d ms" (Cluster.describe c) (2 * !Cluster.election_ms);
              Cluster.start c)
            cluster;
          notify "READY=1";
          ignore (Thread.wait_signal sigs);
          (* stop: no new connection, no new request; the writes in flight end and are answered; each database closed
             cleanly (its marker), its sessions saved *)
          (* a restart on a copy of the databases (Cluster.restart) is no stop for systemd *)
          if not (Atomic.get Cluster.restart) then notify "STOPPING=1";
          log "stopping";
          (* a Raft cluster's leader hands its leadership over first (writes and reads paused, at most two election
             timeouts) *)
          Option.iter Cluster.hand_over cluster;
          Atomic.set srv.stopping true;
          Atomic.set accepting false;
          (* a replica's followers end, every frame they gave durable *)
          Replica.stop_followers rep;
          let close_listener s = try Unix.shutdown s Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> () in
          Option.iter close_listener sock;
          Option.iter close_listener tcp;
          Option.iter (fun (e : Sparql_hook.endpoint) -> e.stop ()) sparql;
          List.iter Thread.join acceptors;
          Option.iter Unix.close sock;
          Option.iter Unix.close tcp;
          Option.iter (fun p -> try Unix.unlink p with Unix.Unix_error _ -> ()) (Config.socket_path cfg);
          (* no database added or dropped from here on (one under way ends first) *)
          Mutex.protect ch.ch_m (fun () -> ch.ch_stopped <- true);
          let dbs = databases reg in
          List.iter (fun d -> Follow.wake d.follow; Watch.stop d.watch "stopping" "the server is stopping") dbs;
          stop_reading ();
          let conns = Mutex.protect srv.cm (fun () -> Hashtbl.fold (fun _ c acc -> c :: acc) srv.conns []) in
          List.iter Core.drain conns;
          Atomic.set ticking false;
          Thread.join tk;
          Thread.join sw;
          stop_all ~files:false ();
          (* a primary's replicas get its last groups and its word that it stopped (at most 10 s), and the files they
             cite *)
          Replica.handover rep;
          List.iter (fun d -> Files.close d.core.files) dbs;
          Option.iter (fun s -> try Unix.shutdown s Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ()) peer;
          Option.iter Thread.join peer_acceptor;
          Option.iter Unix.close peer;
          List.iter (fun d -> d.checkpointed <- -1; checkpoint d) dbs;
          (* the connections' threads wake from their reads and end *)
          Mutex.protect socks.sm (fun () ->
              Hashtbl.iter (fun fd () -> try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ()) socks.open_);
          Array.iter (fun io -> Mutex.protect io.m (fun () -> io.stop <- true; Condition.signal io.cv)) ios;
          Array.iter Domain.join doms;
          (* cepheus cluster init: the server stopped cleanly; it grows into a Raft cluster of one, under its lock *)
          let grown =
            if Atomic.get Cluster.grow_asked && Atomic.get failed = None then
              match Cluster.grow cfg (List.map (fun d -> d.core.name, d.core.memory, d.live.e.id) dbs) with
              | Ok () -> log "this server is now a Raft cluster of one: it starts again"; Ok ()
              | Error m -> Atomic.set Cluster.restart false; Error ("cepheus cluster init: " ^ m ^ " (the server stays a single server)")
            else Ok ()
          in
          Unix.close lockfd;
          log "stopped";
          match Atomic.get failed, grown with Some m, _ -> Error m | None, Error m -> Error m | None, Ok () -> Ok ()))))
