(* Deterministic simulation of the server: the core of the real server (Core: every request from its frame to its
   reply, the rights, the sessions) over a simulated network and the simulated disk, one seed deciding everything:
   which client sends what (pipelined, with tokens of every right), how the bytes travel (cut at any byte, delayed,
   interleaved between connections), connections that break (requests and replies lost, the client connects again
   and sends its unanswered writes again with the same serials), the writer's batches and their commits, merges,
   checkpoints of the session tables, server deaths and power losses at any point (inside any disk call), failed
   fsyncs (the server stops and starts again, as systemd starts it), clean stops, and damaged session checkpoints.
   A failure prints its seed; [server_sim.exe --seed N] replays it.

   Checked through the protocol: G1 every receipt a client got survives every later crash; G2, G3 the journal holds
   exactly the groups the writer made; G4 a session's writes take groups in the order of their serials; G5 every read
   answers from a durable state, the exact state after the group it names, never before a write its client saw
   confirmed (read your writes); G10 nothing is confirmed after a failed fsync; G11 every Find's rows (and its
   aggregates) are the naive evaluator's on the model at the group it names; G14 each (session, serial) is in the
   journal at most once, and every receipt of it, first or resent, names that group and its new things; G16 a
   request is refused with "denied" exactly when its token lacks the right, and no group comes from a token that
   may not write.

   Local readers (G15) follow the database through the server's follow stream (Follow, Follower: the same code as
   the real server and client), with the events taken by the server's sender and applied by the reader at moments
   the seed draws (a reader paused, slow, or killed and started again; its stream cut when a server dies, with what
   was sent still readable), and the visibility page a value that a server's death keeps and a power loss resets.
   Every read, local or remote, is checked when it returns against three conditions, which make reads
   linearizable (spec/LocalReads.tla): it holds every group answered to any client before it started (Fresh), and
   every group any read returned before it started (Ordered), and it is the exact state of the journal at its group,
   durable (Durable: the model's facts at that group).

   Live questions (Watch) ride the same network: a client watches random questions (Give, projecting, aggregates),
   its pushes cut at any byte like replies, its connection broken at any message (it watches again from the group of
   its last message on the next connection: Same or the answer), the server's hub evaluating its frames late or at
   once, a watch falling behind (lagging: watched again), unwatched while its pushes are in flight; local readers
   watch on their follower, their stream cut by a server's death. At every message a watch gets its rows must be the
   naive evaluator's answer on the model at the message's group, a durable group, never older than its last
   message's (no gap, no duplicate, nothing shown before it is durable). *)

open Cepheus
module Top = Question.Top
open Cepheus_server
module C = Check

let dir = "/data/main"

let props =
  [ prop "name" Ttext; prop ~many:true "tag" Ttext; prop "score" Tint; prop ~unique:true "mail" Ttext;
    prop ~many:true "friend" Tlink; prop "at" Tdate; prop "price" (Tmoney 2) ]

let stats = Hashtbl.create 32
let count k = Hashtbl.replace stats k (1 + Option.value (Hashtbl.find_opt stats k) ~default:0)

exception Over

(* ---- tokens: one of each kind ---- *)
type kind = Writer | Reader | Stranger | Admin

let token_of = function Writer -> "w" | Reader -> "r" | Stranger -> "s" | Admin -> "a"

let tokens =
  let mk name databases admin = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin } in
  Tokens.with_tokens Tokens.empty
    [ mk "w" [ "main", Tokens.Write ] false; mk "r" [ "main", Tokens.Read ] false; mk "s" [ "other", Tokens.Write ] false;
      mk "a" [] true ]

(* ---- the world ---- *)

(* what any client knew when a read started: the newest group answered to any client, the newest group any read
   returned (Fresh and Ordered) *)
type known = { answered : int; returned : int }

(* a client's watch: its rows as its messages left them *)
type cwatch = {
  wq : Query.t;
  wsel : Wire.select;
  word : Question.Top.order;  (* Sort and Limit, or none *)
  mutable wid : int option;  (* the id of its Watch on the current connection *)
  mutable wrows : Value.t array list;
  mutable wgroup : int;
  mutable wstarted : bool;
  mutable wparts : Wire.push option;  (* a message in several frames, so far *)
}

type pending_req =
  | P_watch of cwatch
  | P_hello
  | P_get of int * int * known  (* thing, the client's last confirmed group when sent *)
  | P_find of Query.t * Wire.select * int * known
  | P_write of int  (* serial *)
  | P_other of string

type sconn = {
  mutable cc : Core.conn option;
  to_server : Buffer.t;  (* sent by the client, not yet delivered *)
  mutable sin : Bytes.t;  (* the server's input: delivered, not yet used *)
  mutable sin_n : int;
  to_client : Buffer.t;  (* flushed by the server, not yet delivered *)
  mutable cin : Bytes.t;
  mutable cin_n : int;
  mutable alive : bool;
  outstanding : (int, pending_req) Hashtbl.t;  (* by request id *)
  rows : (int, Value.t array list) Hashtbl.t;  (* the rows of a Find in several frames, so far *)
  unwatched : (int, unit) Hashtbl.t;  (* watches ended by Unwatch: their pushes still in flight are dropped *)
}

type client = {
  kind : kind;
  cname : int;
  mutable conn : sconn option;
  mutable session : int;
  mutable welcomed : bool;
  mutable serial : int;
  unanswered : (int, Resolve.op list) Hashtbl.t;  (* serial -> ops *)
  mutable confirmed : int;  (* the newest group of a receipt it got *)
  mutable next_id : int;
  mutable watches : cwatch list;
}

type server = {
  e : Engine.t;
  follow : Follow.t;
  core : Core.t;
  sessions : Sessions.t;
  wq : (Resolve.op list * int * string * ((Engine.receipt, Engine.error) result -> unit)) Queue.t;
  mutable pending : (Engine.batch * ((Engine.receipt, Engine.error) result -> unit) array) option;
  mutable hub : Live.hub option;  (* made at the first Watch, as the real server's *)
  mutable last : Store.view * int;  (* the state after the newest frame taken, and its tag *)
  hq : [ `Frame of int * Group.t list * Store.view | `Large of int * Store.view | `Durable of int ] Queue.t;
      (* what the syncer gave the hub's thread, not yet evaluated *)
}

(* a local reader: a program on the server's machine; its stream's events in flight (sent by the server, not yet
   applied), and the run files they pass (their bytes: a passed descriptor keeps a file's content) *)
type ev = E of Follow.event | R of int * (int * int) list * Follower.file list

(* a watch of a local reader, on its follower *)
type lwatch = { lq : Query.t; lsel : Wire.select; lord : Question.Top.order; mutable lrows : Value.t array list; mutable lgroup : int;
                mutable lstarted : bool; mutable lsub : Live.sub option }

type reader = {
  mutable lw : lwatch list;
  mutable fol : Follower.t option;
  mutable sf : Follow.follower option;  (* its queue at the server *)
  chan : ev Queue.t;
  mutable cut : bool;  (* its stream ended: once [chan] is applied, it stops *)
  mutable reading : known option;  (* a read in progress *)
}

type w = {
  seed : int;
  sim : Sim_disk.t;
  disk : Disk.t;
  r : Rng.t;
  mutable srv : server option;
  groups : (int, Group.t) Hashtbl.t;  (* every group the writer made, by number (lost ones removed at recovery) *)
  models : (int, C.F.t) Hashtbl.t;
  mutable acked : int;  (* the newest group any client got a receipt for *)
  mutable committed : int;  (* the newest durable group *)
  mutable stopped : bool;  (* a failed fsync: nothing may be confirmed until the restart *)
  clients : client array;
  receipts : (int * int, Engine.receipt) Hashtbl.t;  (* (session, serial) -> the first receipt a client saw *)
  page : int ref;  (* the visibility page's number: a server's death keeps it, a power loss resets it *)
  mutable returned : int;  (* the newest group a finished read returned *)
  readers : reader array;
}

let fail w fmt = Printf.ksprintf (fun s -> C.fail "seed %d: %s" w.seed s) fmt

let known w = { answered = w.acked; returned = w.returned }

let model w k =
  match Hashtbl.find_opt w.models k with
  | Some m -> m
  | None ->
    let rec build n = if n = 0 then C.F.empty else match Hashtbl.find_opt w.models n with Some m -> m | None -> (
        let prev = build (n - 1) in
        match Hashtbl.find_opt w.groups n with
        | Some g -> let m = C.apply_group prev g in Hashtbl.replace w.models n m; m
        | None -> fail w "group %d was never recorded" n; raise Over) in
    build k

let record_batch w (b : Engine.batch) =
  (* a large group's frame is written by pieces: its body is read back from the journal *)
  let body = match b.pending with Some p -> Journal.written_body p | None -> Buffer.to_bytes b.body in
  let r = Codec.reader body 0 (Bytes.length body) in
  for _ = 1 to b.count do
    let g = Group.decode r in
    Hashtbl.replace w.groups g.n g;
    Hashtbl.remove w.models g.n
  done

let server w = match w.srv with Some s -> s | None -> raise Over

(* ---- the server's side ---- *)

let start_server w =
  let rec go () =
    if Rng.chance w.r 0.1 then Sim_disk.crash_after w.sim (Rng.int w.r 15);
    match
      match Engine.open_ ~id_source:(fun _ -> "0123456789abcdef") w.disk dir with
      | Error e -> Error e
      | Ok e -> Ok (e, Sessions.load w.disk dir e.id)
    with
    | exception Sim_disk.Crash -> count "crash during a start"; Sim_disk.kill w.sim; go ()
    | Error (Io _) -> count "io error at a start"; Sim_disk.kill w.sim; go ()
    | Error e -> fail w "the server does not start: %s" (Engine.message e); raise Over
    | Ok (e, sessions) ->
      Sim_disk.crash_after w.sim (-1);
      let follow = Follow.create e { Follow.get = (fun () -> !(w.page)); set = (fun v -> w.page := v) } in
      let srv_ref = ref None in
      (* the hub, made at the first Watch at the newest frame taken (Watch.hub) *)
      let hub () =
        let s = Option.get !srv_ref in
        match s.hub with
        | Some h -> h
        | None ->
          let v, tag = s.last in
          let h = Live.create v ~tag ~durable:(Atomic.get s.e.published).group in
          s.hub <- Some h;
          h
      in
      let core_db = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "main"; index = 0; dir; view = (fun () -> Follow.view follow); sessions;
                      more = (fun () -> Follow.status follow); hub;
                      files = Files.cell ~disk:w.disk ~master:(fun () -> Ok (String.make 32 'k')) (Filename.concat dir "vault") } in
      let core =
        Core.create ~server_id:"cph-s-sim" ~cluster_id:"cph-c-0000000000000000" ~dbs:[| core_db |] ~tokens
          ~now:w.disk.now ~new_session:(let n = ref (1000 * (1 + Rng.int w.r 1000)) in fun () -> incr n; !n)
          ~max_inflight:(1 + Rng.int w.r 4) ()
      in
      let p = Atomic.get e.published in
      let srv = { e; follow; core; sessions; wq = Queue.create (); pending = None; hub = None; last = p, p.group; hq = Queue.create () } in
      srv_ref := Some srv;
      w.srv <- Some srv;
      e
  in
  let e = go () in
  let k = e.working.group in
  (* G1: every receipt survives; G2, G3: the journal is the groups the writer made *)
  if k < w.acked then fail w "recovered to group %d, a client had a receipt for %d" k w.acked;
  Hashtbl.filter_map_inplace (fun n g -> if n <= k then Some g else None) w.groups;
  Hashtbl.filter_map_inplace (fun n m -> if n <= k then Some m else None) w.models;
  (try
     Journal.read w.disk (dir ^ "/journal") e.id (fun g ->
         match Hashtbl.find_opt w.groups g.n with
         | Some g' -> if not (Group.equal g g') then fail w "group %d differs from what the writer made" g.n
         | None -> if g.n > 1 then fail w "group %d was never made" g.n else Hashtbl.replace w.groups 1 g)
   with Journal.Damaged m -> fail w "the journal is damaged after recovery: %s" m);
  w.committed <- k;
  w.stopped <- false;
  if not (C.F.equal (C.facts_of_view e.working) (model w k)) then fail w "the state at %d is not the model's" k;
  (* G14: each (session, serial) at most once in the journal *)
  let seen = Hashtbl.create 64 in
  Hashtbl.iter
    (fun n (g : Group.t) ->
      match Origin.parse g.why with
      | Some (o, _) when o.serial > 0 ->
        (match Hashtbl.find_opt seen (o.session, o.serial) with
         | Some n' -> fail w "session %d serial %d is in groups %d and %d" o.session o.serial n' n
         | None -> Hashtbl.replace seen (o.session, o.serial) n);
        if o.token <> "w" then fail w "group %d comes from token %s, which may not write" n o.token
      | _ -> ())
    w.groups;
  count "starts"

let kill_server w ~power =
  w.srv <- None;
  Array.iter
    (fun r ->
      r.sf <- None;
      if power then (r.fol <- None; Queue.clear r.chan; r.cut <- false; r.reading <- None) else if r.fol <> None then r.cut <- true)
    w.readers;
  if power then w.page := Rng.int w.r (1 + !(w.page));
  Array.iter (fun c -> Option.iter (fun sc -> sc.alive <- false) c.conn; c.conn <- None; c.welcomed <- false) w.clients;
  if power then (count "power losses"; Sim_disk.crash w.sim) else (count "server deaths"; Sim_disk.kill w.sim)

let restart w ~power =
  kill_server w ~power;
  start_server w

let prepare w =
  let s = server w in
  if s.pending = None && not (Queue.is_empty s.wq) then begin
    let n = min (Queue.length s.wq) (1 + Rng.int w.r 5) in
    let items = Array.init n (fun _ -> Queue.take s.wq) in
    let b = Engine.prepare s.e (Array.map (fun (ops, by, why, _) -> ops, by, why) items) in
    record_batch w b;
    let taken = Array.length b.results in
    (* the requests the frame did not take go first in the next one *)
    let rest = Queue.create () in
    for i = taken to n - 1 do Queue.push items.(i) rest done;
    Queue.transfer s.wq rest;
    Queue.transfer rest s.wq;
    s.pending <- Some (b, Array.init taken (fun i -> let _, _, _, k = items.(i) in k))
  end

let commit w =
  let s = server w in
  match s.pending with
  | None -> ()
  | Some (b, ks) ->
    s.pending <- None;
    Follow.before s.follow b;
    (* Watch.before and after: the frame to the hub's thread, then the durable group *)
    if b.count > 0 then begin
      let tag = b.first + b.count - 1 in
      s.last <- b.after, tag;
      if s.hub <> None then Queue.push (if b.runs <> [] then `Large (tag, b.after) else `Frame (tag, List.rev (Engine.whole b), b.after)) s.hq
    end;
    let res = Engine.commit s.e b in
    Follow.after s.follow;
    if s.hub <> None then Queue.push (`Durable (Atomic.get s.e.published).group) s.hq;
    Array.iteri
      (fun i r ->
        (match r with
         | Ok (rc : Engine.receipt) ->
           if w.stopped then fail w "a write was confirmed after a failed fsync";
           w.committed <- max w.committed rc.group
         | Error (Io _) -> w.stopped <- true
         | Error _ -> ());
        ks.(i) r)
      res

(* the hub's thread: what the syncer gave it, evaluated at a moment the seed draws (at once, or frames later) *)
let hub_step w =
  let s = server w in
  match s.hub with
  | None -> ()
  | Some h ->
    for _ = 1 to 1 + Rng.int w.r 3 do
      match Queue.take_opt s.hq with
      | Some (`Frame (tag, gs, v)) -> Live.frame h ~tag gs v
      | Some (`Large (tag, v)) -> count "watches reset by a large group"; Live.reset h v ~tag
      | Some (`Durable g) -> Live.durable h g
      | None -> ()
    done

(* the transport's pusher: the pushes of every connection into its output *)
let push_step w =
  Array.iter
    (fun cl -> match cl.conn with Some { cc = Some c; alive = true; _ } -> if Core.move_pushes c then c.flush () | _ -> ())
    w.clients

(* ---- the network ---- *)

let deliver_to_server w sc =
  match sc.cc with
  | None -> ()
  | Some c ->
    let n = Buffer.length sc.to_server in
    if n > 0 && sc.alive then begin
      (* a random prefix of what was sent: frames cut at any byte *)
      let k = 1 + Rng.int w.r n in
      if sc.sin_n + k > Bytes.length sc.sin then begin
        let b = Bytes.create (max (sc.sin_n + k) (2 * Bytes.length sc.sin)) in
        Bytes.blit sc.sin 0 b 0 sc.sin_n;
        sc.sin <- b
      end;
      Buffer.blit sc.to_server 0 sc.sin sc.sin_n k;
      sc.sin_n <- sc.sin_n + k;
      let rest = Buffer.sub sc.to_server k (n - k) in
      Buffer.clear sc.to_server;
      Buffer.add_string sc.to_server rest
    end;
    let used, why = Core.input ~arrived:0 c sc.sin 0 sc.sin_n in
    Bytes.blit sc.sin used sc.sin 0 (sc.sin_n - used);
    sc.sin_n <- sc.sin_n - used;
    c.flush ();
    if why = Core.Shut then (count "connections closed by the server"; sc.alive <- false)

(* ---- the clients ---- *)

let declare_ops (v : Store.view) =
  let next = ref Schema.first_prop and ops = ref [] in
  List.iter
    (fun (d : prop) ->
      if Schema.by_name v.schema d.name = None then begin
        while Schema.find v.schema !next <> None do incr next done;
        let p = !next in
        incr next;
        ops := !ops @ List.map (fun (e, q, x) -> Add (e, q, x)) (Schema.facts p d)
      end)
    props;
  !ops

let gen_ops r (v : Store.view) =
  match declare_ops v with
  | _ :: _ as ops -> ops
  | [] ->
    let p n = Option.get (Schema.by_name v.schema n) in
    let things = v.next_e - Schema.first_thing in
    let some () = if things = 0 then -1 else Schema.first_thing + Rng.int r (things + 2) in
    let small = [| "a"; "b"; "c" |] in
    let one () =
      match Rng.int r 10 with
      | 0 | 1 -> [ Add (-1, p "name", Text ("n" ^ Rng.pick r small)); Add (-1, p "score", Int (Rng.int r 5)) ]
      (* a counter over the wire: a write sent again is applied once (G14), so it counts once *)
      | 9 -> [ Incr (some (), p "score", 1, if Rng.bool r then Some (-1, p "score") else None) ]
      | 2 -> [ Add (some (), p "score", Int (Rng.int r 5)) ]
      | 3 -> [ Add (some (), p "tag", Text (Rng.pick r small)) ]
      | 4 -> [ Retract (some (), p "tag", Text (Rng.pick r small)) ]
      | 5 -> [ Add (some (), p "mail", Text (Rng.pick r small ^ "@x")) ]
      | 6 -> [ Add (-1, p "friend", Link (some ())); Add (-2, p "friend", Link (-1)) ]
      | 7 -> [ Expect (some (), p "score", Some (Int (Rng.int r 5))); Add (some (), p "price", Money (Rng.int r 1000)) ]
      | _ -> [ Add (some (), p "at", Date (Rng.int r 1000)) ]
    in
    List.concat (List.init (1 + Rng.int r 2) (fun _ -> one ()))

let new_conn w (cl : client) =
  let s = server w in
  let sc =
    { cc = None; to_server = Buffer.create 256; sin = Bytes.create 256; sin_n = 0; to_client = Buffer.create 256;
      cin = Bytes.create 256; cin_n = 0; alive = true; outstanding = Hashtbl.create 8; rows = Hashtbl.create 2;
      unwatched = Hashtbl.create 2 }
  in
  let flush c () =
    if sc.alive then Buffer.add_buffer sc.to_client c.Core.out;
    Buffer.clear c.Core.out
  in
  let rec core =
    lazy
      (Core.connect s.core
         ~flush:(fun () -> flush (Lazy.force core) ())
         ~submit:(fun _ ops by why k -> (server w).wq |> Queue.push (ops, by, why, k)))
  in
  sc.cc <- Some (Lazy.force core);
  cl.conn <- Some sc;
  cl.welcomed <- false;
  sc

let send (cl : client) sc req what =
  let id = cl.next_id in
  cl.next_id <- cl.next_id + 1;
  let body = Buffer.create 64 in
  Wire.put_request body req;
  Wire.add_frame sc.to_server ~id ~kind:(Wire.request_kind req) ~flags:0 body;
  Hashtbl.replace sc.outstanding id what

let floor (cl : client) = Hashtbl.fold (fun s _ m -> min s m) cl.unanswered (cl.serial + 1)

let send_write cl sc serial ops =
  send cl sc (Wire.Write { expire = []; db = 0; serial; floor = floor cl; by = cl.cname; why = "sim"; ops }) (P_write serial)

let allowed_read = function Writer | Reader -> true | Stranger | Admin -> false

let denied_ok w (cl : client) what code expect_ok =
  if code = "denied" && expect_ok then fail w "client %d (%s) was denied %s" cl.cname (token_of cl.kind) what
  else if code <> "denied" && not expect_ok then fail w "client %d (%s) was not denied %s but got %s" cl.cname (token_of cl.kind) what code

(* the group of (session, serial) among the groups made *)
let origin_group w session serial =
  Hashtbl.fold
    (fun n (g : Group.t) acc ->
      match Origin.parse g.why with Some (o, _) when o.session = session && o.serial = serial -> n :: acc | _ -> acc)
    w.groups []

(* a read that started knowing [k] returns the state of group [g]: Fresh and Ordered (Durable: its facts against
   the model, by the caller) *)
let linearizable w what (k : known) g =
  if g < k.answered then fail w "%s returned group %d, after group %d was answered (Fresh)" what g k.answered;
  if g < k.returned then fail w "%s returned group %d, after a read returned group %d (Ordered)" what g k.returned;
  if g > w.committed then fail w "%s returned group %d, not durable (%d)" what g w.committed;
  w.returned <- max w.returned g

(* the naive evaluator's answer of a question with its select, on the model at group [g] *)
let expected w g (q : Query.t) (sel : Wire.select) =
  let naive = C.naive (model w g) q in
  match sel with
  | Wire.Give [||] -> naive
  | Wire.Give give -> List.map (fun row -> Array.map (fun x -> row.(x)) give) naive
  | Wire.Over _ -> assert false (* the simulation makes no window *)
  | Wire.Group (keys, aggs) ->
    let t = Hashtbl.create 8 in
    List.iter
      (fun row ->
        let k = Array.map (fun x -> row.(x)) keys in
        Hashtbl.replace t k (row :: Option.value (Hashtbl.find_opt t k) ~default:[]))
      naive;
    Hashtbl.fold
      (fun k rs acc ->
        let num = function Value.Int n | Value.Money n | Value.Date n -> n | _ -> 0 in
        let mk x n = match List.hd rs |> fun row -> row.(x) with Value.Money _ -> Value.Money n | Value.Date _ -> Value.Date n | _ -> Value.Int n in
        let a =
          Array.map
            (function
              | Wire.Count -> Value.Int (List.length rs)
              | Wire.Sum x -> mk x (List.fold_left (fun s row -> s + num row.(x)) 0 rs)
              | Wire.Min x -> mk x (List.fold_left (fun s row -> min s (num row.(x))) max_int rs)
              | Wire.Max x -> mk x (List.fold_left (fun s row -> max s (num row.(x))) min_int rs)
              | _ -> assert false (* the simulation's groups aggregate by Count, Sum, Min and Max only *))
            aggs
        in
        Array.append k a :: acc)
      t []

let rec remove_one x = function [] -> None | y :: r when y = x -> Some r | y :: r -> Option.map (fun r -> y :: r) (remove_one x r)

(* a message of a watch, applied to its rows: then they must be the model's answer at its group; with Sort, each
   message's rows in the order *)
let watch_message w what ?(order = Top.none) rows group0 started (m : Wire.push) =
  let g = match m with Wire.Answer a -> a.group | Change c -> c.group | Same g -> g in
  if order <> Top.none then begin
    match m with
    | Wire.Answer a -> if not (C.in_order order a.rows) then fail w "%s: an answer's rows out of the order" what
    | Change c -> if not (C.in_order order c.added && C.in_order order c.removed) then fail w "%s: a change's rows out of the order" what
    | Same _ -> ()
  end;
  if g > w.committed then fail w "%s: a message of group %d, not durable (%d)" what g w.committed;
  (match m with
   | Wire.Change _ -> if not started || g <= group0 then fail w "%s: a change of group %d after %d" what g group0
   | Same _ -> if not started || g < group0 then fail w "%s: same %d after %d" what g group0
   | Answer _ -> if g < group0 then fail w "%s: an answer of group %d after %d" what g group0);
  let rows =
    match m with
    | Wire.Answer a -> a.rows
    | Same _ -> rows
    | Change c ->
      let rows = List.fold_left (fun rows x -> match remove_one x rows with Some r -> r | None -> fail w "%s: a row removed that it does not hold" what; rows) rows c.removed in
      c.added @ rows
  in
  rows, g

let check_watch w what ?(order = Top.none) rows g q sel =
  if order <> Top.none then begin
    (* Sort and Limit: the naive answer in the order, cut *)
    let want = C.top_rows order (expected w g q sel) in
    if C.top_rows { order with limit = 0 } rows <> want then
      fail w "%s with Sort and Limit at group %d: %d rows, the naive evaluator %d" what g (List.length rows) (List.length want)
    else count (what ^ "es with Sort and Limit checked")
  end
  else if C.sorted_rows rows <> C.sorted_rows (expected w g q sel) then
    fail w "%s at group %d: %d rows, the naive evaluator %d" what g (List.length rows) (List.length (expected w g q sel))
  else count (what ^ "es checked")

let send_watch (cl : client) sc cw =
  let from = if cw.wstarted then cw.wgroup else 0 in
  cw.wparts <- None;
  let id = cl.next_id in
  cl.next_id <- cl.next_id + 1;
  let body = Buffer.create 64 in
  Wire.put_request body (Wire.Watch { db = 0; query = cw.wq; select = cw.wsel; from; wextra = []; worder = cw.word; wtimeout = 0 });
  Wire.add_frame sc.to_server ~id ~kind:Wire.k_watch ~flags:0 body;
  Hashtbl.replace sc.outstanding id (P_watch cw);
  cw.wid <- Some id

let on_watch w (cl : client) sc id flags body cw =
  let r = Codec.reader body 0 (Bytes.length body) in
  if cw.wid <> Some id then ()
  else if flags land Wire.f_error <> 0 then begin
    Hashtbl.remove sc.outstanding id;
    cw.wid <- None;
    match Wire.get_reply Wire.k_watch flags r with
    | Wire.Err { code = "lagging"; _ } -> count "watches lagging"; send_watch cl sc cw
    | Wire.Err e ->
      denied_ok w cl "a watch" e.code (allowed_read cl.kind);
      if e.code <> "denied" && e.code <> "invalid" then fail w "a watch failed: %s %s" e.code e.message;
      cl.watches <- List.filter (fun x -> x != cw) cl.watches
    | _ -> fail w "a watch's error does not decode"
  end
  else begin
    let part = try Wire.get_push r with Codec.Short -> fail w "a push does not decode"; raise Over in
    let m = match cw.wparts with Some p -> Wire.join_push p part | None -> part in
    if flags land Wire.f_more <> 0 then cw.wparts <- Some m
    else begin
      cw.wparts <- None;
      if not (allowed_read cl.kind) then fail w "client %s watched without the right" (token_of cl.kind);
      let rows, g = watch_message w "a watch" ~order:cw.word cw.wrows cw.wgroup cw.wstarted m in
      cw.wrows <- rows;
      cw.wgroup <- g;
      cw.wstarted <- true;
      check_watch w "a watch" ~order:cw.word rows g cw.wq cw.wsel
    end
  end

let on_reply w (cl : client) sc id kind flags body =
  match Hashtbl.find_opt sc.outstanding id with
  | Some (P_watch cw) when kind = Wire.k_watch -> on_watch w cl sc id flags body cw
  | None when Hashtbl.mem sc.unwatched id -> ()
  | _ ->
  let r = Codec.reader body 0 (Bytes.length body) in
  let rep = try Wire.get_reply kind flags r with Codec.Short -> fail w "a reply does not decode"; raise Over in
  match Hashtbl.find_opt sc.outstanding id with
  | None -> fail w "a reply to request %d, which was not asked" id
  | Some what -> (
    let more = flags land Wire.f_more <> 0 in
    if not more then Hashtbl.remove sc.outstanding id;
    match what, rep with
    | P_hello, Wire.Welcome wl ->
      if cl.session <> 0 && wl.session <> cl.session then fail w "the session %d was not resumed (%d)" cl.session wl.session;
      cl.session <- wl.session;
      cl.welcomed <- true;
      (* the writes still unanswered, again, with their serials, in order *)
      let l = List.sort compare (Hashtbl.fold (fun s ops acc -> (s, ops) :: acc) cl.unanswered []) in
      List.iter (fun (s, ops) -> count "writes sent again"; send_write cl sc s ops) l;
      (* the watches again, each from the group of its last message *)
      List.iter (fun cw -> if cw.wstarted then count "watches resumed"; send_watch cl sc cw) cl.watches
    | P_hello, Wire.Err e -> fail w "Hello refused: %s %s" e.code e.message
    | P_get (thing, min_group, k), Wire.Facts f ->
      if not (allowed_read cl.kind) then fail w "client %s read without the right" (token_of cl.kind);
      linearizable w "a Get" k f.group;
      if f.group > w.committed then fail w "a Get answered from group %d, not durable (%d)" f.group w.committed;
      if f.group < min_group then fail w "a Get answered from group %d, before the client's confirmed %d" f.group min_group;
      let want = C.F.elements (C.F.filter (fun (e, _, _) -> e = thing) (model w f.group)) |> List.map (fun (_, p, v) -> p, v) in
      if List.sort compare f.facts <> List.sort compare want then fail w "a Get of #%d at group %d is not the model's" thing f.group;
      count "gets checked"
    | P_find (q, sel, min_group, k), Wire.Rows rw ->
      let prev = Option.value (Hashtbl.find_opt sc.rows id) ~default:[] in
      let rows = prev @ rw.rows in
      if more then Hashtbl.replace sc.rows id rows
      else begin
        Hashtbl.remove sc.rows id;
        if not (allowed_read cl.kind) then fail w "client %s found without the right" (token_of cl.kind);
        linearizable w "a Find" k rw.group;
        if rw.group > w.committed then fail w "a Find answered from group %d, not durable" rw.group;
        if rw.group < min_group then fail w "a Find answered from group %d, before the client's confirmed %d" rw.group min_group;
        let naive = C.naive (model w rw.group) q in
        let want =
          match sel with
          | Wire.Give [||] -> naive
          | Wire.Give give -> List.map (fun row -> Array.map (fun x -> row.(x)) give) naive
          | Wire.Over _ -> assert false (* the simulation makes no window *)
          | Wire.Group (keys, aggs) ->
            let t = Hashtbl.create 8 in
            List.iter
              (fun row ->
                let k = Array.map (fun x -> row.(x)) keys in
                Hashtbl.replace t k (row :: Option.value (Hashtbl.find_opt t k) ~default:[]))
              naive;
            Hashtbl.fold
              (fun k rs acc ->
                let num = function Value.Int n | Value.Money n | Value.Date n -> n | _ -> 0 in
                let mk x n = match List.hd rs |> fun row -> row.(x) with Value.Money _ -> Value.Money n | Value.Date _ -> Value.Date n | _ -> Value.Int n in
                let a =
                  Array.map
                    (function
                      | Wire.Count -> Value.Int (List.length rs)
                      | Wire.Sum x -> mk x (List.fold_left (fun s row -> s + num row.(x)) 0 rs)
                      | Wire.Min x -> mk x (List.fold_left (fun s row -> min s (num row.(x))) max_int rs)
                      | Wire.Max x -> mk x (List.fold_left (fun s row -> max s (num row.(x))) min_int rs)
                      | _ -> assert false (* the simulation's groups aggregate by Count, Sum, Min and Max only *))
                    aggs
                in
                Array.append k a :: acc)
              t []
        in
        if C.sorted_rows rows <> C.sorted_rows want then
          fail w "a Find at group %d gives %d rows, the naive evaluator %d" rw.group (List.length rows) (List.length want);
        count "finds checked"
      end
    | P_write serial, Wire.Receipt rc ->
      if cl.kind <> Writer then fail w "client %s wrote without the right" (token_of cl.kind);
      let ops = Option.value (Hashtbl.find_opt cl.unanswered serial) ~default:[] in
      Hashtbl.remove cl.unanswered serial;
      if rc.group > w.committed then fail w "a receipt for group %d, not durable (%d)" rc.group w.committed;
      (* G14: the group of this (session, serial), and only one *)
      (match origin_group w cl.session serial with
       | [ g ] -> if g <> rc.group then fail w "session %d serial %d: receipt names group %d, the journal %d" cl.session serial rc.group g
       | l -> fail w "session %d serial %d is in %d groups" cl.session serial (List.length l));
      (* its new things: numbered as the engine numbered them *)
      (match Hashtbl.find_opt w.groups rc.group with
       | Some g ->
         if rc.things <> Sessions.things ops g.first_new then fail w "session %d serial %d: the receipt's new things differ" cl.session serial;
         if g.count_new <> List.length rc.things then fail w "group %d made %d things, its receipt names %d" g.n g.count_new (List.length rc.things)
       | None -> fail w "a receipt for group %d, which was not made" rc.group);
      (match Hashtbl.find_opt w.receipts (cl.session, serial) with
       | Some r0 -> if r0 <> rc then fail w "session %d serial %d: a second receipt differs from the first" cl.session serial
       | None -> Hashtbl.replace w.receipts (cl.session, serial) rc);
      (* G4: groups follow serials within a session *)
      Hashtbl.iter
        (fun (s, k) (r0 : Engine.receipt) ->
          if s = cl.session && ((k < serial && r0.group > rc.group) || (k > serial && r0.group < rc.group)) then
            fail w "session %d: serial %d in group %d, serial %d in group %d" s k r0.group serial rc.group)
        w.receipts;
      cl.confirmed <- max cl.confirmed rc.group;
      w.acked <- max w.acked rc.group;
      count "receipts"
    | P_write serial, Wire.Err e ->
      Hashtbl.remove cl.unanswered serial;
      denied_ok w cl "a write" e.code (cl.kind = Writer);
      if e.code = "io" then count "writes failed on io" else count ("writes refused: " ^ e.code)
    | (P_get _ | P_find _), Wire.Err e ->
      denied_ok w cl "a read" e.code (allowed_read cl.kind);
      if e.code <> "denied" && e.code <> "invalid" then fail w "a read failed: %s %s" e.code e.message;
      count ("reads refused: " ^ e.code)
    | P_other "status", Wire.Status _ -> if cl.kind <> Admin then fail w "status without the admin right"; count "status"
    | P_other "status", Wire.Err e -> denied_ok w cl "status" e.code (cl.kind = Admin)
    | P_other "ping", Wire.Pong _ -> count "pongs"
    | P_other "unwatch", Wire.Unwatched -> count "unwatched"
    | _, Wire.Err e -> fail w "an unexpected error %s: %s" e.code e.message
    | _ -> fail w "an unexpected reply")

let deliver_to_client w (cl : client) sc =
  let n = Buffer.length sc.to_client in
  if n > 0 then begin
    let k = 1 + Rng.int w.r n in
    if sc.cin_n + k > Bytes.length sc.cin then begin
      let b = Bytes.create (max (sc.cin_n + k) (2 * Bytes.length sc.cin)) in
      Bytes.blit sc.cin 0 b 0 sc.cin_n;
      sc.cin <- b
    end;
    Buffer.blit sc.to_client 0 sc.cin sc.cin_n k;
    sc.cin_n <- sc.cin_n + k;
    let rest = Buffer.sub sc.to_client k (n - k) in
    Buffer.clear sc.to_client;
    Buffer.add_string sc.to_client rest
  end;
  let o = ref 0 in
  while sc.cin_n - !o >= 4 && sc.cin_n - !o >= 4 + Wire.u32 sc.cin !o do
    let len = Wire.u32 sc.cin !o in
    let id = Wire.u32 sc.cin (!o + 4) and kind = Bytes.get_uint8 sc.cin (!o + 8) and flags = Bytes.get_uint8 sc.cin (!o + 9) in
    on_reply w cl sc id kind flags (Bytes.sub sc.cin (!o + Wire.header) (len - 6));
    o := !o + 4 + len
  done;
  Bytes.blit sc.cin !o sc.cin 0 (sc.cin_n - !o);
  sc.cin_n <- sc.cin_n - !o

(* ---- local readers ---- *)

(* a run's bytes, as a descriptor passed now would keep them: the final name, or a large group's temporary one *)
let run_bytes w (r : Follow.run) =
  let try_ p = if w.disk.exists p then Some (Disk.read_all w.disk p) else None in
  match (match r.tmp with Some t -> try_ t | None -> None) with Some b -> Some b | None -> try_ r.path

let reader_connect w r =
  let s = server w in
  let f, vseq, vis = Follow.register s.follow in
  let runs = Follow.names s.follow.sdir vis.runs in
  let files = List.map (run_bytes w) runs in
  if List.mem None files then (Follow.unregister s.follow f; count "follows refused: a run removed")
  else
    match
      Follower.create ~id:s.e.id ~word:(fun () -> !(w.page)) ~names:(List.map (fun (x : Follow.run) -> x.lo, x.hi) runs)
        ~files:(List.map (fun b -> Follower.Mem (Option.get b)) files)
    with
    | exception Follower.Stream m -> fail w "a follower does not start: %s" m
    | fol ->
      Queue.clear r.chan;
      Follow.catch_up w.disk s.e vis (fun ev -> Queue.push (E ev) r.chan);
      Queue.push (E (Follow.Frame { vseq; first = vis.group + 1; count = 0; body = Buffer.create 0 })) r.chan;
      r.fol <- Some fol;
      r.sf <- Some f;
      r.cut <- false;
      count "follows"

(* the server's sender: what is queued, into the stream; a run gone already cuts the stream (the reader connects
   again), as a descriptor that cannot be opened does *)
let reader_send w r =
  match w.srv, r.sf with
  | Some s, Some f ->
    if f.dead then (r.sf <- None; r.cut <- true; count "followers cut off")
    else
      List.iter
        (fun ev ->
          match ev with
          | Follow.Frame _ | Follow.Durable _ -> Queue.push (E ev) r.chan
          | Follow.Runs x ->
            let files = List.map (run_bytes w) x.runs in
            if List.mem None files then (Follow.unregister s.follow f; r.sf <- None; r.cut <- true; count "streams cut: a run removed")
            else if r.sf <> None then
              Queue.push (R (x.vseq, List.map (fun (y : Follow.run) -> y.lo, y.hi) x.runs, List.map (fun b -> Follower.Mem (Option.get b)) files)) r.chan)
        (Follow.drain s.follow f)
  | _ -> ()

(* the reader applies the next event; at the end of a cut stream it stops *)
let reader_apply w r =
  match r.fol with
  | None -> ()
  | Some fol -> (
    match Queue.take_opt r.chan with
    | Some ev -> (
      match
        match ev with
        | E (Follow.Frame f) -> Follower.frame fol ~vseq:f.vseq ~first:f.first ~count:f.count (Buffer.to_bytes f.body)
        | E (Follow.Runs _) -> ()
        | E (Follow.Durable v) -> Follower.durable fol v
        | R (vseq, names, files) -> Follower.runs fol ~vseq ~names ~files
      with
      | () -> count "events applied"
      | exception Follower.Stream m -> fail w "a follower failed: %s" m)
    | None ->
      if r.cut then begin
        Follower.stop fol;
        r.fol <- None;
        r.cut <- false;
        r.reading <- None;
        count "streams ended"
      end)

(* a program's read in the reader: it starts, then returns the state visible under the page's number, or waits *)
let reader_read w r =
  match r.fol, r.reading with
  | None, _ -> ()
  | Some _, None -> r.reading <- Some (known w)
  | Some fol, Some k -> (
    match Follower.try_view fol with
    | None -> count "local reads waiting"
    | Some v ->
      r.reading <- None;
      linearizable w "a local read" k v.group;
      if not (C.F.equal (C.facts_of_view v) (model w v.group)) then fail w "a local read at group %d is not the model's state" v.group;
      count "local reads checked")

(* a local watch on the reader's follower, from the group of its last message *)
let local_subscribe w r (lw : lwatch) =
  match r.fol with
  | Some fol when lw.lsub = None && Follower.try_view fol <> None -> (
    match Follower.hub fol with
    | None -> ()
    | Some h -> (
      let emit (m : Live.msg) =
        (match m with
         | Live.Ended _ -> lw.lsub <- None
         | _ ->
           let p =
             match m with
             | Live.Answer a -> Wire.Answer { group = a.group; cols = 0; rows = a.rows }
             | Change c -> Wire.Change { group = c.group; cols = 0; added = c.added; removed = c.removed }
             | Same s -> Wire.Same s.group
             | Ended _ -> assert false
           in
           let rows, g = watch_message w "a local watch" ~order:lw.lord lw.lrows lw.lgroup lw.lstarted p in
           lw.lrows <- rows;
           lw.lgroup <- g;
           lw.lstarted <- true;
           check_watch w "a local watch" ~order:lw.lord rows g lw.lq lw.lsel);
        true
      in
      match Live.subscribe ~order:lw.lord h lw.lq lw.lsel ~from:(if lw.lstarted then lw.lgroup else 0) ~emit with
      | sub -> lw.lsub <- Some sub; count "local watches"
      | exception Failure m -> count ("local watches refused: " ^ m)
      | exception Query.Bad m -> fail w "a local watch refused: %s" m))
  | _ -> ()

let reader_watch w r =
  match r.fol with
  | Some fol when Follower.try_view fol <> None ->
    List.iter (local_subscribe w r) r.lw;
    if List.length r.lw < 2 then (
      (* the question from the server's schema, as a program has it from Connect *)
      match Option.map (fun s -> Atomic.get s.e.published) w.srv with
      | Some v -> (
        let facts = C.facts_of_view v in
        let rec ask k = match C.random_query w.r v facts (List.map (fun (d : prop) -> d.name) props) with None when k > 0 -> ask (k - 1) | q -> q in
        match ask 20 with
        | None -> ()
        | Some q ->
          let lsel = if Rng.bool w.r then Wire.Give [||] else Wire.Give (Array.init (1 + Rng.int w.r q.vars) (fun _ -> Rng.int w.r q.vars)) in
          let cols = match lsel with Wire.Give [||] -> q.vars | Give g -> Array.length g | Group _ | Over _ -> 0 in
          let lord = if Rng.bool w.r then C.random_order w.r cols else Top.none in
          let lw = { lq = q; lsel; lord; lrows = []; lgroup = 0; lstarted = false; lsub = None } in
          r.lw <- lw :: r.lw;
          local_subscribe w r lw)
      | None -> ())
  | _ -> ()

let reader_step w r =
  match Rng.int w.r 13 with
  | 10 | 11 | 12 -> if r.fol = None && w.srv <> None && not r.cut then reader_connect w r else begin
      (* the reader catches up with its stream, then watches *)
      reader_send w r;
      while r.fol <> None && not (Queue.is_empty r.chan) do reader_apply w r done;
      reader_watch w r
    end
  | 0 -> if r.fol = None && w.srv <> None && not r.cut then reader_connect w r
  | 1 | 2 -> reader_send w r
  | 3 | 4 | 5 -> reader_apply w r
  | 6 | 7 | 8 -> reader_read w r
  | _ ->
    if Rng.chance w.r 0.05 then begin
      (* the reader's process dies *)
      (match w.srv, r.sf with Some s, Some f -> Follow.unregister s.follow f | _ -> ());
      Option.iter Follower.stop r.fol;
      r.lw <- [];
      r.fol <- None;
      r.sf <- None;
      r.cut <- false;
      r.reading <- None;
      Queue.clear r.chan;
      count "readers killed"
    end

let client_step w (cl : client) =
  let s = server w in
  match cl.conn with
  | Some sc when not sc.alive ->
    (* the connection broke: what was in flight is lost; the client will connect again *)
    cl.conn <- None
  | None ->
    let sc = new_conn w cl in
    send cl sc (Wire.Hello { version = Wire.version; token = "cph_" ^ token_of cl.kind; program = "sim"; session = cl.session }) P_hello
  | Some sc when not cl.welcomed -> ignore sc
  | Some sc ->
    if Hashtbl.length sc.outstanding < 4 then begin
      let v = Atomic.get s.e.published in
      match Rng.int w.r 10 with
      | 0 | 1 | 2 | 3 when cl.kind = Writer || Rng.chance w.r 0.3 ->
        if Hashtbl.length cl.unanswered < 6 then begin
          cl.serial <- cl.serial + 1;
          let ops = gen_ops w.r v in
          Hashtbl.replace cl.unanswered cl.serial ops;
          send_write cl sc cl.serial ops
        end
      | 4 | 5 ->
        let thing = Schema.first_thing + Rng.int w.r (max 1 (v.next_e - Schema.first_thing + 1)) in
        send cl sc (Wire.Get { db = 0; thing }) (P_get (thing, cl.confirmed, known w))
      | 6 | 7 -> (
        match C.random_query w.r v (C.facts_of_view v) (List.map (fun (d : prop) -> d.name) props) with
        | None -> ()
        | Some q ->
          let sel =
            match Rng.int w.r 3 with
            | 0 -> Wire.Give [||]
            | 1 -> Wire.Give (Array.init (1 + Rng.int w.r q.vars) (fun _ -> Rng.int w.r q.vars))
            | _ -> (
              let ty = Query.types v q in
              let nums = List.filter (fun x -> match ty.(x) with Tint | Tmoney _ -> true | _ -> false) (List.init q.vars Fun.id) in
              let key = if q.vars > 1 then [| Rng.int w.r q.vars |] else [||] in
              match nums with
              | x :: _ -> Wire.Group (key, [| Wire.Count; Wire.Sum x; Wire.Min x; Wire.Max x |])
              | [] -> Wire.Group (key, [| Wire.Count |]))
          in
          send cl sc (Wire.Find { db = 0; query = q; select = sel; extra = []; order = Top.none; timeout = 0 }) (P_find (q, sel, cl.confirmed, known w)))
      | 8 when Rng.bool w.r -> send cl sc (Wire.Admin "status") (P_other "status")
      | 8 -> (
        (* a watch: a new one, or one unwatched *)
        match cl.watches with
        | cw :: rest when List.length cl.watches >= 3 || Rng.chance w.r 0.2 ->
          (match cw.wid with
           | Some id ->
             Hashtbl.remove sc.outstanding id;
             Hashtbl.replace sc.unwatched id ();
             send cl sc (Wire.Unwatch id) (P_other "unwatch")
           | None -> ());
          cl.watches <- rest
        | _ -> (
          match C.random_query w.r v (C.facts_of_view v) (List.map (fun (d : prop) -> d.name) props) with
          | None -> ()
          | Some q ->
            let sel =
              match Rng.int w.r 3 with
              | 0 -> Wire.Give [||]
              | 1 -> Wire.Give (Array.init (1 + Rng.int w.r q.vars) (fun _ -> Rng.int w.r q.vars))
              | _ -> (
                let ty = Query.types v q in
                let nums = List.filter (fun x -> match ty.(x) with Tint | Tmoney _ -> true | _ -> false) (List.init q.vars Fun.id) in
                let key = if q.vars > 1 then [| Rng.int w.r q.vars |] else [||] in
                match nums with
                | x :: _ -> Wire.Group (key, [| Wire.Count; Wire.Sum x; Wire.Min x; Wire.Max x |])
                | [] -> Wire.Group (key, [| Wire.Count |]))
            in
            (* Sort and Limit half of the time on a Give *)
            let word = match sel with Wire.Give g when Rng.bool w.r -> C.random_order w.r (if Array.length g = 0 then q.vars else Array.length g) | _ -> Top.none in
            let cw = { wq = q; wsel = sel; word; wid = None; wrows = []; wgroup = 0; wstarted = false; wparts = None } in
            cl.watches <- cl.watches @ [ cw ];
            count "watches";
            send_watch cl sc cw))
      | _ -> send cl sc (Wire.Ping "x") (P_other "ping")
    end

let step w =
  let s = server w in
  match Rng.int w.r 100 with
  | n when n < 19 -> client_step w (Rng.pick w.r w.clients)
  | n when n < 21 -> hub_step w
  | n when n < 22 -> push_step w;
    (* a watch falls behind: the next push finds its connection's queue full *)
    if Rng.chance w.r 0.05 then (Core.max_pushes := 0; push_step w; hub_step w; Core.max_pushes := 8 lsl 20)
  | n when n < 36 -> if Array.length w.readers > 0 then reader_step w (Rng.pick w.r w.readers)
  | n when n < 52 ->
    let cl = Rng.pick w.r w.clients in
    Option.iter (deliver_to_server w) cl.conn
  | n when n < 65 -> let cl = Rng.pick w.r w.clients in Option.iter (deliver_to_client w cl) cl.conn
  | n when n < 75 -> prepare w
  | n when n < 85 -> commit w
  | n when n < 87 ->
    (* a connection breaks: bytes in flight both ways are lost *)
    let cl = Rng.pick w.r w.clients in
    Option.iter (fun sc -> sc.alive <- false; count "connections broken") cl.conn
  | n when n < 89 ->
    if s.pending = None && not w.stopped then (match Engine.snapshot s.e with Ok () -> count "merges"; Follow.tick s.follow | Error _ -> ())
  | n when n < 91 -> (
    (* as the server's ticker: a failed checkpoint is reported, the older one stays *)
    match Sessions.save w.disk dir s.sessions ~published:(Atomic.get s.e.published).group ~now:(w.disk.now ()) with
    | () -> count "checkpoints"
    | exception Disk.Io _ -> count "checkpoints failed")
  | n when n < 92 -> ignore (restart w ~power:true)
  | n when n < 93 -> ignore (restart w ~power:false)
  | n when n < 94 ->
    (* a clean stop: the writes sent are written and answered, the database closed, the sessions saved *)
    while s.pending <> None || not (Queue.is_empty s.wq) do commit w; prepare w; commit w done;
    Engine.close s.e;
    (match Sessions.save w.disk dir s.sessions ~published:(Atomic.get s.e.published).group ~now:(w.disk.now ()) with
     | () -> ()
     | exception Disk.Io _ -> count "checkpoints failed");
    count "clean stops";
    w.srv <- None;
    Array.iter (fun r -> r.sf <- None; if r.fol <> None then r.cut <- true) w.readers;
    Array.iter (fun c -> Option.iter (fun sc -> sc.alive <- false) c.conn; c.conn <- None) w.clients;
    ignore (start_server w)
  | n when n < 95 -> Sim_disk.crash_after w.sim (Rng.int w.r 20)
  | n when n < 96 -> Sim_disk.fail_next_fsync w.sim
  | n when n < 97 ->
    (* a damaged checkpoint: ignored at the next start, the journal read from its beginning *)
    if Sim_disk.flip_durable w.sim (Sessions.path dir) 0 (Sim_disk.durable_size w.sim (Sessions.path dir)) <> None then begin
      count "checkpoints damaged";
      ignore (restart w ~power:false)
    end
  | _ -> Sim_disk.advance w.sim (Rng.int w.r 5000)

let run seed steps =
  let r = Rng.make seed in
  let sim = Sim_disk.create ~reverts:(Rng.chance r 0.3) (Rng.split r) in
  let kinds = [| Writer; Writer; Reader; Stranger; Admin |] in
  let clients =
    Array.mapi
      (fun i k -> { kind = k; cname = i; conn = None; session = 0; welcomed = false; serial = 0; unanswered = Hashtbl.create 8;
                    confirmed = 0; next_id = 1; watches = [] })
      (Array.sub kinds 0 (2 + Rng.int r 4))
  in
  let readers = Array.init (if Rng.chance r 0.1 then 0 else 1 + Rng.int r 3) (fun _ -> { lw = []; fol = None; sf = None; chan = Queue.create (); cut = false; reading = None }) in
  let w =
    { seed; sim; disk = Sim_disk.disk sim; r; srv = None; groups = Hashtbl.create 64; models = Hashtbl.create 64; acked = 0;
      committed = 0; stopped = false; clients; receipts = Hashtbl.create 64; page = ref 0; returned = 0; readers }
  in
  (* large groups (a run of their own, passed before their frame is durable) in some seeds *)
  Resolve.large_min := if Rng.chance r 0.3 then 2 + Rng.int r 3 else 20_000;
  Journal.segment_limit := 600 + Rng.int r 4000;
  Engine.compact_min := 5 + Rng.int r 60;
  w.disk.mkdir "/data";
  w.disk.sync_dir "/";
  (try
     ignore (start_server w);
     for _ = 1 to steps do
       try
         step w;
         (* after a failed fsync the server stops, and systemd starts it again *)
         if w.stopped then (count "stops after a failed fsync"; ignore (restart w ~power:(Rng.bool w.r)))
       with Sim_disk.Crash -> count "crash points"; ignore (restart w ~power:(Rng.chance w.r 0.3))
     done;
     (* the end: everything delivered, every write answered *)
     for _ = 1 to 200 do
       try
         Array.iter (fun cl -> client_step w cl; Option.iter (deliver_to_server w) cl.conn) w.clients;
         prepare w;
         commit w;
         hub_step w;
         hub_step w;
         push_step w;
         Array.iter (fun cl -> Option.iter (deliver_to_client w cl) cl.conn) w.clients;
         Array.iter (fun r -> reader_send w r; reader_apply w r; reader_read w r) w.readers;
         if w.stopped then ignore (restart w ~power:false)
       with Sim_disk.Crash -> ignore (restart w ~power:false)
     done;
     ignore (restart w ~power:true)
   with Over -> ());
  incr C.checks

(* ---- the vault keys of erased things: whatever call the server dies at, from the erasure's write on and through its
   restarts, a server that comes back with the erasure confirmed has destroyed the key ----
   A person owns a file; the program erases them, a few writes follow and a merge, which compacts the erasure. A server is
   what Net.open_one makes of a database: its engine, its cell of files, and Files.erase_keys told by the engine. *)
let erased_keys () =
  let open Cepheus_vault in
  let master = String.make 32 'm' in
  let eok = function Ok x -> x | Error e -> failwith (Engine.message e) and vok = function Ok x -> x | Error e -> failwith (Vault.message e) in
  let kept = ref 0 and confirmed = ref 0 and missing = ref 0 and first = ref "" in
  (* [i]: the call the server dies at, from the erasure on; [j]: the one its restart dies at; [hands]: who opens the
     database between the two *)
  let run ~power i j hands =
    let sim = Sim_disk.create (Rng.make ((i * 1000) + j)) in
    let disk = Sim_disk.disk sim in
    disk.mkdir "/s";
    disk.sync_dir "/";
    let key = ref true in
    let start () =
      let files = Files.cell ~disk ~master:(fun () -> if !key then Ok master else Error "vault.key is missing") "/s/vault" in
      let e = eok (Engine.open_ ~on_erase:(Files.erase_keys files) disk "/s") in
      Files.ready files (fun () -> (Atomic.get e.published).group);
      e, files
    in
    let die () = Sim_disk.crash_after sim (-1); if power then Sim_disk.crash sim else Sim_disk.kill sim in
    let e, files = start () in
    let w (e : Engine.t) ops : Engine.receipt = eok (Engine.commit e (Engine.prepare e [| ops, 0, "" |])).(0) in
    let n = Schema.first_prop in
    ignore (w e (List.map (fun (e, q, x) -> Resolve.Add (e, q, x)) (Schema.facts n (prop "person/name" Ttext))));
    let who = List.assoc (-1) (w e [ Add (-1, n, Text "SECRETSECRET") ]).things in
    let other = List.assoc (-1) (w e [ Add (-1, n, Text "another") ]).things in
    let put domain =
      let x = vok (Files.writer files (Result.get_ok (Files.vault files)) ~domain ~cold:false) in
      vok (Vault.feed x (Bytes.make 5000 'f') 0 5000);
      fst (vok (Vault.finish x))
    in
    let theirs = put who and others = put other in
    let erased = e.working.group + 1 in
    Sim_disk.crash_after sim i;
    let died =
      match
        ignore (w e [ Erase (who, "person") ]);
        for k = 1 to 3 do ignore (w e [ Add (-1, n, Text (string_of_int k)) ]) done;
        eok (Engine.snapshot e)
      with
      | () -> false
      | exception Sim_disk.Crash -> true
    in
    die ();
    Sim_disk.crash_after sim j;
    let again = match hands disk key start with () -> false | exception Sim_disk.Crash -> true in
    die ();
    key := true;
    let e, files = start () in
    if e.working.group >= erased then begin
      incr confirmed;
      let load root = Vault.load (Result.get_ok (Files.vault files)) root ~from:0 ~len:5000 (fun _ _ _ -> ()) in
      if load theirs <> Error (Vault.Erased who) then begin
        incr kept;
        if !first = "" then first := Printf.sprintf "power %b, died at call %d, then at %d" power i j
      end;
      if load others <> Ok () then incr missing
    end;
    died, again
  in
  let sweep name hands =
    kept := 0; confirmed := 0; missing := 0; first := "";
    List.iter
      (fun power ->
        let i = ref 0 and go = ref true in
        while !go do
          (* the restart dies at each of its calls in turn, or lives *)
          let j = ref 0 and more = ref true in
          while !more do
            let died, again = run ~power !i !j hands in
            if not died then go := false;
            more := again;
            j := !j + 3
          done;
          incr i
        done)
      [ false; true ];
    C.check (!confirmed > 100 && !kept = 0) "erased keys, %s: %d of %d confirmed erasures left their key (%s)" name !kept !confirmed !first;
    C.check (!missing = 0) "erased keys, %s: another owner's file reads (%d do not)" name !missing;
    Printf.printf "erased keys, %s: %d confirmed erasures, %d keys left\n%!" name !confirmed !kept
  in
  sweep "a server that starts again" (fun _ _ start -> ignore (start ()));
  (* a program that knows no vault (cepheus compact DIR): the erasure waits for the server's next start *)
  sweep "opened by a program without the vault" (fun disk _ _ ->
      let e = eok (Engine.open_ disk "/s") in
      eok (Engine.snapshot e));
  sweep "a server without its master key" (fun _ key start -> key := false; ignore (start ()))

(* ---- an erasure destroys only the keys that existed when it was applied ----
   Four things own files or will: Zeb, erased in one kind before he owns any; Carl, erased whole, then written again
   under the same number; Bob, who owns one when he is erased in one kind; Alice, never erased. Zeb and Carl get their
   first file after, and the erasures are told again, by the compaction and by each start. Whatever call the server dies
   at, there and in its restart: a file whose facts were confirmed loads; Bob's loads no more once his erasure is there,
   nor Zeb's once he is erased again. *)
type party = { files : Files.cell; e : Engine.t; said : string list ref }

let newer_keys () =
  let open Cepheus_vault in
  let master = String.make 32 'm' in
  let eok = function Ok x -> x | Error e -> failwith (Engine.message e) and vok = function Ok x -> x | Error e -> failwith (Vault.message e) in
  let w p ops : Engine.receipt =
    match (Engine.commit p.e (Engine.prepare p.e [| ops, 0, "" |])).(0) with Ok r -> r | Error e -> failwith (Engine.message e)
  in
  (* what Net.open_one does; [dates] false: a binary from before them (its keys have none) *)
  let start ?(dates = true) disk =
    let said = ref [] in
    let files = Files.cell ~disk ~say:(fun m -> said := m :: !said) ~master:(fun () -> Ok master) "/s/vault" in
    let on_erase l =
      if dates then Files.erase_keys files l
      else (List.iter (fun (_, x, _) -> match Files.on_disk files with Some v when Vault.key v x <> No_key -> vok (Vault.erase v x) | _ -> ()) l; true)
    in
    let e = eok (Engine.open_ ~on_erase disk "/s") in
    if dates then begin
      if e.erasures <> [] then ignore (Files.erase_keys files e.erasures);
      Files.ready files (fun () -> (Atomic.get e.published).group)
    end;
    { files; e; said }
  in
  let vault p = Result.get_ok (Files.vault p.files) in
  let n = Schema.first_prop in
  (* the bytes, then the group of the facts that cite them *)
  let put ?(dates = true) p domain =
    let x = vok (if dates then Files.writer p.files (vault p) ~domain ~cold:false else Vault.writer (vault p) ~domain ~cold:false) in
    vok (Vault.feed x (Bytes.make 5000 (Char.chr (domain land 255))) 0 5000);
    let root = fst (vok (Vault.finish x)) in
    ignore (w p [ Add (-1, n, Text "a picture") ]);
    root
  in
  let load p root = Vault.load (vault p) root ~from:0 ~len:5000 (fun _ _ _ -> ()) in
  let begins ?dates disk =
    disk.Disk.mkdir "/s";
    disk.sync_dir "/";
    let p = start ?dates disk in
    ignore (w p (List.concat_map (fun (i, name) -> List.map (fun (e, q, x) -> Resolve.Add (e, q, x)) (Schema.facts i (prop name Ttext))) [ n, "person/name"; n + 1, "account/login" ]));
    let thing two = List.assoc (-1) (w p (Add (-1, n, Text "SECRET") :: (if two then [ Resolve.Add (-1, n + 1, Text "login") ] else []))).things in
    p, thing
  in
  let deaths = ref 0 and first = ref "" and lost = ref 0 and kept = ref 0 in
  let bad count power i j what = incr count; if !first = "" then first := Printf.sprintf "%s: power %b, died at call %d, then at %d" what power i j in
  (* dies at call [i] of the erasures and what follows, then at call [j] of the restart; [spoil]: DIR/erasures damaged between *)
  let run ~power ~spoil i j =
    let sim = Sim_disk.create (Rng.make ((i * 1000) + j)) in
    let disk = Sim_disk.disk sim in
    let p, thing = begins disk in
    let zeb = thing true and carl = thing false and bob = thing true and alice = thing true in
    let alices = put p alice and bobs = put p bob in
    let files = ref [ alices ] and gone = ref None in
    let die () = Sim_disk.crash_after sim (-1); if power then Sim_disk.crash sim else Sim_disk.kill sim in
    let restart () =
      if spoil then begin
        let f = disk.openf "/s/erasures" true in
        disk.pwrite f 0 (Bytes.make 64 '?') 0 64;
        disk.fsync f;
        disk.close f;
        disk.sync_dir "/s"
      end;
      start disk
    in
    Sim_disk.crash_after sim i;
    let died =
      match
        ignore (w p [ Erase (zeb, "person") ]);
        ignore (w p [ Erase (carl, "person") ]);
        ignore (w p [ Add (carl, n, Text "again") ]);
        gone := Some (w p [ Erase (bob, "person") ]).group;
        List.iter (fun x -> let r = put p x in files := r :: !files) [ zeb; carl ];
        eok (Engine.snapshot p.e);
        ignore (w p [ Add (-1, n, Text "more") ])
      with
      | () -> false
      | exception Sim_disk.Crash -> true
    in
    die ();
    Sim_disk.crash_after sim j;
    let again = match let p = restart () in eok (Engine.snapshot p.e) with () -> false | exception Sim_disk.Crash -> true in
    die ();
    if died || again then incr deaths;
    (* twice: what a start left, the next one tells again *)
    for _ = 1 to 2 do
      let p = restart () in
      if List.exists (fun r -> load p r <> Ok ()) !files then bad lost power i j "a file lost";
      if !gone <> None && load p bobs <> Error (Vault.Erased bob) then bad kept power i j "Bob's key kept";
      if !(p.said) <> [] then bad kept power i j (List.hd !(p.said));
      eok (Engine.snapshot p.e);
      if List.exists (fun r -> load p r <> Ok ()) !files then bad lost power i j "a file lost by a compaction";
      die ()
    done;
    (* a later erasure still finds the newer key *)
    if not died then begin
      let p = restart () in
      let zebs = List.nth !files 1 in
      ignore (w p [ Erase (zeb, "account") ]);
      if load p zebs <> Error (Vault.Erased zeb) || load p (List.hd !files) <> Ok () then bad kept power i j "a newer key, erased in its turn"
    end;
    died, again
  in
  List.iter
    (fun (name, spoil) ->
      deaths := 0; first := ""; lost := 0; kept := 0;
      List.iter
        (fun power ->
          let i = ref 0 and go = ref true in
          while !go do
            let j = ref 0 and more = ref true in
            while !more do
              let died, again = run ~power ~spoil !i !j in
              if not died then go := false;
              more := again;
              j := !j + 7
            done;
            i := !i + 2
          done)
        [ false; true ];
      C.check (!deaths > 100 && !lost = 0) "newer keys, %s: %d times a file was lost, in %d deaths (%s)" name !lost !deaths !first;
      C.check (!kept = 0) "newer keys, %s: %d times a key that was to go stayed (%s)" name !kept !first;
      Printf.printf "newer keys, %s: %d deaths, %d files lost, %d keys left\n%!" name !deaths !lost !kept)
    [ "the erasures told again", false; "DIR/erasures damaged", true ];
  (* a database of a binary from before dates, which died with erasures waiting: Bob's key left by its crash, Zeb's made
     after his erasure. The start that dates its keys dies at each of its calls: both stay, and the log says so. Then an
     erasure of Dan, who owned a file already: destroyed, whatever call the server dies at *)
  let old ~power i j =
    let sim = Sim_disk.create (Rng.make ((i * 1000) + j)) in
    let disk = Sim_disk.disk sim in
    let die () = Sim_disk.crash_after sim (-1); if power then Sim_disk.crash sim else Sim_disk.kill sim in
    let p, thing = begins ~dates:false disk in
    let zeb = thing true and bob = thing true and dan = thing true in
    let put p x = put ~dates:false p x in
    let bobs = put p bob and dans = put p dan in
    ignore (w p [ Erase (zeb, "person") ]);
    let zebs = put p zeb in
    let keys = Disk.read_all disk "/s/vault/keys" in
    ignore (w p [ Erase (bob, "person") ]);
    die ();
    Disk.write_file disk "/s/vault/keys" keys;
    Sim_disk.crash_after sim i;
    let died = match start disk with (_ : party) -> false | exception Sim_disk.Crash -> true in
    die ();
    let p = start disk in
    if List.exists (fun r -> load p r <> Ok ()) [ zebs; bobs; dans ] then bad lost power i j "an older database's file lost";
    if not died then begin
      (* the first of the two starts said it, this one has nothing to say *)
      if !(p.said) <> [] then bad kept power i j "said twice"
    end;
    Sim_disk.crash_after sim j;
    let confirmed = ref false in
    let again = match ignore (w p [ Erase (dan, "person") ]); confirmed := true with () -> false | exception Sim_disk.Crash -> true in
    die ();
    let p = start disk in
    if !confirmed && load p dans <> Error (Vault.Erased dan) then bad kept power i j "Dan's key kept";
    if p.e.working.group > 0 && again && load p dans <> Ok () && load p dans <> Error (Vault.Erased dan) then bad kept power i j "Dan's file";
    if List.exists (fun r -> load p r <> Ok ()) [ zebs; bobs ] then bad lost power i j "an older database's file lost later";
    die ();
    died, again
  in
  deaths := 0; first := ""; lost := 0; kept := 0;
  List.iter
    (fun power ->
      let sweep f = let i = ref 0 in while (let more = f !i in more) do incr deaths; incr i done in
      sweep (fun i -> fst (old ~power i 0));
      sweep (fun j -> snd (old ~power 1_000_000 j)))
    [ false; true ];
  C.check (!deaths > 40 && !lost = 0 && !kept = 0) "newer keys, an older version's database: %d deaths, %d files lost, %d keys left (%s)" !deaths !lost !kept !first;
  Printf.printf "newer keys, an older version's database: %d deaths, %d files lost, %d keys left\n%!" !deaths !lost !kept;
  (* what its first start says *)
  let sim = Sim_disk.create (Rng.make 1) in
  let disk = Sim_disk.disk sim in
  let p, thing = begins ~dates:false disk in
  let zeb = thing true and fay = thing true in
  let fays = put ~dates:false p fay in
  ignore (w p [ Erase (zeb, "person") ]);
  let zebs = put ~dates:false p zeb in
  Sim_disk.kill sim;
  let p = start disk in
  C.check (List.length !(p.said) = 1 && load p zebs = Ok () && load p fays = Ok ()) "an older version's key, an erasure waiting: kept, said once (%s)" (String.concat " / " !(p.said));
  C.check (not (Vault.undated disk "/s/vault")) "and its keys have dates from then on";
  Sim_disk.kill sim;
  (* the copies: a key that comes from another copy, before or after the erasure is told *)
  let cell name = Files.cell ~disk ~master:(fun () -> Ok master) name in
  let source = cell "/a" in
  let sv = vault { p with files = source } in
  let entry made d = ignore (vok (Vault.writer ?made:(Option.map (fun m () -> m) made) sv ~domain:d ~cold:false)); Option.get (Vault.domain_entry sv d) in
  let at30 = entry (Some 30) 1 and at50 = entry (Some 50) 2 and none = entry None 3 and none' = entry None 4 in
  let said = ref 0 in
  let copy = Files.cell ~disk ~say:(fun _ -> incr said) ~master:(fun () -> Ok master) "/b" in
  let cv = vault { p with files = copy } in
  let group = ref 40 in
  Files.ready ~ahead:60 copy (fun () -> !group);
  let take l = vok (Files.take_keys copy cv l) in
  take [ at50; none ];
  C.check (Vault.key cv 2 = Made 50 && Vault.key cv 3 = Made 40) "a copy takes a key with its date, one without is dated by its group";
  ignore (Files.erase_keys copy [ 45, 1, "k"; 45, 2, "k"; 45, 3, "k"; 45, 4, "k" ]);
  C.check (Vault.key cv 2 = Made 50 && Vault.key cv 3 = No_key) "the erasure of group 45 leaves the key of group 50 and destroys that of group 40";
  group := 46;
  take [ at30; at50 ];
  C.check (Vault.key cv 1 = No_key && Vault.erased cv = [ 1; 3 ]) "a key of group 30 that comes after it is destroyed";
  C.check (!said = 0) "nothing of it is in doubt";
  take [ none' ];
  C.check (Vault.key cv 4 <> No_key && !said = 1) "one without a date that comes after it is kept, and said";
  ignore (Files.erase_keys copy [ 45, 2, "k"; 45, 4, "k" ]);
  C.check (Vault.key cv 2 = Made 50 && Vault.key cv 4 <> No_key) "told again, the erasure touches neither";
  ignore (Files.erase_keys copy [ 51, 2, "k"; 51, 4, "k" ]);
  C.check (Vault.key cv 2 = No_key && Vault.key cv 4 = No_key) "a later one destroys both";
  (* a member's keys may be ahead of its groups: dated by its log's newest *)
  let member = Files.cell ~disk ~say:(fun _ -> incr said) ~master:(fun () -> Ok master) "/c" in
  said := 0;
  vok (Vault.take_keys (vault { p with files = member }) [ none; none' ]);
  Files.ready ~ahead:60 member (fun () -> 40);
  ignore (Files.erase_keys member [ 55, 3, "k"; 61, 4, "k" ]);
  Files.close source;
  Files.ready (cell "/a") (fun () -> 47);
  C.check (not (Vault.undated ~newest:47 disk "/a")) "a restored copy: keys dated past its group come back to it";
  let mv = vault { p with files = member } in
  C.check (Vault.key mv 3 = Made 60 && Vault.key mv 4 = No_key && !said = 1) "a member: an older version's key is in doubt up to its log's newest group, not after";
  (* the doubt holds across a restart: the thing an erasure of the log names stays without a date until it is applied *)
  let member () = Files.cell ~disk ~say:(fun _ -> incr said) ~master:(fun () -> Ok master) "/m" in
  let c = member () in
  vok (Vault.take_keys (vault { p with files = c }) [ none; none' ]);
  Files.close c;
  said := 0;
  for _ = 1 to 2 do
    let c = member () in
    Files.ready ~ahead:60 ~doubt:(( = ) 3) c (fun () -> 40);
    let v = vault { p with files = c } in
    C.check (Vault.key v 3 = Undated && Vault.key v 4 = Made 40) "a member: the thing in doubt stays without a date, the other takes the applied group's";
    Files.close c
  done;
  let c = member () in
  let group = ref 40 in
  Files.ready ~ahead:60 ~doubt:(( = ) 3) c (fun () -> !group);
  ignore (Files.erase_keys c [ 55, 3, "k"; 56, 4, "k" ]);
  let v = vault { p with files = c } in
  C.check (Vault.key v 3 = Made 60 && Vault.key v 4 = No_key && !said = 1) "after two restarts, the erasure of the log: the key in doubt is kept, and said (%d)" !said;
  Files.close c;
  (* an erasure of the log that never comes (its entry replaced): the group reached, the key takes a date *)
  let c = Files.cell ~disk ~say:(fun _ -> incr said) ~master:(fun () -> Ok master) "/n" in
  vok (Vault.take_keys (vault { p with files = c }) [ none ]);
  Files.ready ~ahead:60 c (fun () -> !group);
  group := 59; Files.caught_up c;
  C.check (Vault.key (vault { p with files = c }) 3 = Undated) "a doubt before its group is reached";
  group := 60; Files.caught_up c;
  C.check (Vault.key (vault { p with files = c }) 3 = Made 60) "none after";
  (* the dated byte put on a key without a date, at a member and on the way to one *)
  let forged = Bytes.of_string none in
  Bytes.set_uint8 forged 5 1;
  Bytes.set_int64_le forged 16 (Int64.logor 0x4000_0000_0000L (Int64.logand 0x0FFF_FFFF_FFFF_FFFFL (Bytes.get_int64_le forged 16)));
  Bytes.set_int32_le forged 0 (Int32.of_int (Crc32c.bytes forged 4 108));
  let c = Files.cell ~disk ~say:(fun _ -> incr said) ~master:(fun () -> Ok master) "/o" in
  Files.ready ~ahead:60 c (fun () -> 60);
  C.check (match Files.take_keys c (vault { p with files = c }) [ Bytes.to_string forged ] with Error _ -> true | Ok () -> false) "a date changed under its key is refused";
  let keys = Disk.read_all disk "/n/keys" in
  let o = Bytes.length keys - 112 in
  let undated_file = Bytes.cat (Bytes.sub keys 0 o) (Bytes.of_string none) in
  Bytes.set_uint8 undated_file (o + 5) 1;
  Bytes.set_int32_le undated_file o (Int32.of_int (Crc32c.bytes undated_file (o + 4) 108));
  disk.mkdir "/q";
  Disk.write_file disk "/q/keys" undated_file;
  let c = Files.cell ~disk ~say:(fun _ -> incr said) ~master:(fun () -> Ok master) "/q" in
  Files.ready ~ahead:60 c (fun () -> 60);
  C.check (Vault.key (vault { p with files = c }) 3 = Made 60) "a member: a random date is none, the key takes one";
  ignore (Files.erase_keys c [ 61, 3, "k" ]);
  C.check (Vault.key (vault { p with files = c }) 3 = No_key) "and the next erasure destroys it";
  (* a full disk at the first start: files are taken as soon as there is room, no restart, and the dates saved *)
  let c () = Files.cell ~disk ~say:(fun _ -> incr said) ~master:(fun () -> Ok master) "/r" in
  let a = c () in
  vok (Vault.take_keys (vault { p with files = a }) [ none; none' ]);
  Files.close a;
  let a = c () in
  said := 0;
  Sim_disk.set_room sim 50;
  Files.ready a (fun () -> 70);
  C.check (!said = 1) "a full disk at the first start: said";
  Sim_disk.set_room sim (-1);
  Sim_disk.advance sim 10_000;
  let v = vault { p with files = a } in
  C.check (Result.is_ok (Files.writer a v ~domain:9 ~cold:false)) "once there is room, a file is taken without a restart";
  Files.close a;
  C.check (not (Vault.undated disk "/r")) "and the keys have their dates on the disk";
  let a = c () in
  Files.ready a (fun () -> 71);
  ignore (Files.erase_keys a [ 72, 3, "k" ]);
  C.check (Vault.key (vault { p with files = a }) 3 = No_key && Vault.key (vault { p with files = a }) 4 = Made 70 && !said = 1) "of the group of that start";
  said := 0;
  (* a replica: undated keys are its primary's to say, until a promotion; a promoted one goes on from its own groups *)
  let replica = Files.cell ~disk ~say:(fun _ -> incr said) ~follows:true ~master:(fun () -> Ok master) "/d" in
  said := 0;
  vok (Vault.take_keys (vault { p with files = replica }) [ none; at50 ]);
  C.check ((not (Files.erase_keys replica [ 45, 3, "k" ])) && !said = 0) "a replica: an undated key waits for its primary's word";
  Files.promoted replica (fun () -> 47);
  let rv = vault { p with files = replica } in
  C.check (Vault.key rv 3 <> No_key && !said = 1 && Vault.key rv 2 = Made 47) "promoted, it keeps the key and says so; its keys are of its groups";
  ignore (Files.erase_keys replica [ 48, 2, "k" ]);
  C.check (Vault.key rv 2 = No_key) "an erasure of its first group destroys them";
  (* a destruction that fails: no file under the old key, then once it can be done, none either *)
  let key = ref true in
  let c = Files.cell ~disk ~master:(fun () -> if !key then Ok master else Error "vault.key is missing") "/e" in
  ignore (vok (Files.writer c (vault { p with files = c }) ~domain:1 ~cold:false));
  Files.close c;
  let c = Files.cell ~disk ~master:(fun () -> if !key then Ok master else Error "vault.key is missing") "/e" in
  key := false;
  C.check (not (Files.erase_keys c [ 5, 1, "k" ])) "the master key missing: the erasure is not done";
  key := true;
  c.at <- (fun () -> 5);
  let v = vault { p with files = c } in
  C.check (match Files.writer c v ~domain:1 ~cold:false with Error (Vault.Erased 1) -> true | _ -> false) "a file after it finds the old key, destroyed first: refused";
  C.check (match Files.writer c v ~domain:2 ~cold:false with Ok _ -> true | _ -> false) "another owner's is taken";
  (* a key made between the moment an erasure is told and the one its group is published *)
  ignore (Files.erase_keys c [ 6, 3, "k" ]);
  ignore (vok (Files.writer c v ~domain:3 ~cold:false));
  C.check (Files.erase_keys c [ 6, 3, "k" ] && Vault.key v 3 = Made 6) "a key made once the erasure is told is newer than it, its group not published yet";
  (* a frame of several groups a replica takes: the file put after its owner's erasure is copied, the one put before is not *)
  let p = start disk in
  ignore (w p (List.concat_map (fun (i, name, t) -> List.map (fun (e, q, x) -> Resolve.Add (e, q, x)) (Schema.facts i (prop name t))) [ n + 2, "pic/Owner", Tlink; n + 3, "pic/Content", Ttext ]));
  let owner () = List.assoc (-1) (w p [ Add (-1, n, Text "owner") ]).things in
  let one = owner () and two = owner () in
  let root c = String.make 32 c in
  let file owner c = [ Resolve.Add (-1, n + 2, Link owner); Add (-1, n + 3, Text (Vault.hex (root c))) ], 0, "" in
  let b = Engine.prepare p.e [| [ Resolve.Erase (one, "person") ], 0, ""; file one '1'; file two '2'; [ Resolve.Erase (two, "person") ], 0, "" |] in
  let content = Replica.content_props p.e.working in
  let body = Buffer.to_bytes b.body in
  C.check (b.count = 4 && Replica.frame_roots content body (Bytes.length body) b.count = [ root '1' ])
    "a frame that erases and adds files: a replica takes the file put after its owner's erasure, not the one put before";
  (* the same frame at the end of a Raft log: what it erases is in doubt while it is not known committed *)
  let log, _ = Raftlog.open_ disk "/log" ~cluster:"cph-c-0123456789abcdef" in
  let first = p.e.working.group - b.count + 1 in
  Raftlog.append log ~first:1 ~commit:0 [ 1, Cluster.encode_frame p.e.id (Journal.frame_bytes b.body first b.count) ];
  let seen hint =
    let last = ref 0 and erased = Hashtbl.create 1 in
    let copy, cut = Cluster.frames_for ~last ~erased log ~hint p.e.id ~snapshot:0 in
    List.length copy, cut, !last, List.sort compare (Hashtbl.fold (fun x () l -> x :: l) erased [])
  in
  C.check (seen 0 = (0, Some first, first + 3, [ one; two ]) && seen 1 = (1, None, first + 3, [])) "a member's log: the things its last frames erase, those not known committed only";
  Raftlog.close log

let () =
  let seeds = ref 100 and one = ref None and steps = ref 400 in
  Arg.parse
    [ "--seeds", Arg.Set_int seeds, "N  run seeds 1..N"; "--seed", Arg.Int (fun s -> one := Some s), "S  run one seed";
      "--steps", Arg.Set_int steps, "N  steps a seed" ]
    (fun _ -> ()) "server_sim.exe [--seeds N | --seed S] [--steps N]";
  Pages.set_capacity (32 lsl 20);
  Snapshot.sync_every := 8 * Pages.size;
  (match !one with Some s -> run s !steps | None -> erased_keys (); newer_keys (); for s = 1 to !seeds do run s !steps done);
  let l = List.sort compare (Hashtbl.fold (fun k v acc -> (k, v) :: acc) stats []) in
  Printf.printf "server simulation: %s\n" (String.concat ", " (List.map (fun (k, v) -> Printf.sprintf "%d %s" v k) l));
  C.finish "server sim"
