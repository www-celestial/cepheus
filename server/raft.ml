(* Raft, as a pure state machine: no thread, no clock, no file, no socket of its own. The server (Cluster) and the
   simulation (test/raft_sim.ml) feed it the same inputs (a tick with the time, a message from a peer, a proposal,
   the disk's word that entries are forced) and carry out the same effects it asks for, in order: the term and vote
   made durable before any message after it leaves, entries stored, messages sent, the commit index announced. So the
   code the simulation checks under faults is the server's.

   The algorithm is Ongaro and Ousterhout's (USENIX ATC 2014, Figure 2), with what spec/Raft.tla models and checks:
   - Pre-Vote (Ongaro's thesis, 9.6): a server whose election timeout passed asks for pre-votes for its next term, its
     own term unchanged, and stands for election only with a majority of them;
   - stickiness (thesis 4.2.3): a server that heard from a leader within the minimum election timeout, or started
     less than that ago, grants no vote, pre or real, and takes no term from a vote request; a leader grants none;
   - CheckQuorum (thesis 6.2): a leader that heard from no majority within an election timeout steps down;
   - the no-op of a new term (Raft 8), and a commit counted only on an entry of the leader's term (Raft 5.4.2);
   - entries acknowledged only once forced ([persisted], apart from the last index);
   - a lease for reads on the leader (thesis 6.4.1): from the time the newest round of heartbeats a majority answered
     was sent, for 9/10 of the minimum election timeout;
   - the 2018 rule (Alagappan et al., FAST 2018; design 8.5): a server with [repair] > 0 found its log damaged; it
     stores and acknowledges what a leader sends, but neither votes nor stands for election until it holds every
     entry up to [repair] from a leader whose commit index reaches it;
   - a catch-up from the databases (the role of InstallSnapshot, thesis ch. 5): a leader never sends from before its
     log's start; a peer that needs it is sent Snap, the index before the start and its term. A follower that holds
     that entry (or whose own start is past it) answers as to an Append; one that does not asks for a copy of the
     databases (Fetch: the server's part, Cluster), whose index X the source knows committed. Once copied and checked,
     the copy is installed unless this log holds entry X of the same term (Raft's rule: the copy dropped, the entries
     after X kept); from that decision on the server is inert (it answers nothing, stands for nothing) until it starts
     again on the copy, its log from X + 1;
   - the floor (what every server holds, as far as the leader knows: no server cuts its log past it) counts only the
     peers heard within [floor_ms] that need no copy, and never passes an index pinned for a copy being made;
   - a server that starts with no Raft state ([fresh]: a new cluster's, or one whose data directory was lost) may have
     voted and acknowledged entries before, and forgot it: it answers no vote and no Append, takes no term, stands for
     nothing, and asks every peer its state (Ask; State: its term, its last index, whether it is fresh; a damaged
     server answers nothing). It ends its freshness with the States of floor(n/2) + 1 other servers neither fresh nor
     damaged (every majority that elected a
     leader or committed an entry with its vote or acknowledgement holds one of them): its term becomes their newest,
     its vote in it its own (it may have voted in it), its repair mark their newest last index (the 2018 rule: it
     votes again once it holds every entry up to it from a leader that committed it); or, a new cluster, with a
     majority, itself included, of fresh servers, or with every other server's answer showing no history (fresh, or
     of term 0 and an empty log);
   - leadership handed over (thesis 3.10): the leader stops taking proposals and serving reads (its lease given up
     first: the votes that follow do not wait for the promises it rests on), waits until the most up-to-date peer it
     heard lately holds its whole log forced, and sends it Timeout_now; that peer stands for election at once, with no
     pre-vote, asking Vote_now, which a voter grants despite stickiness (the thesis' flag, 4.2.3), on the same rules
     otherwise (one vote a term, a log at least as up to date, not damaged, not fresh). The leader gives up after two
     election timeouts, and leads again;
   - the 2018 rule's repair by any peer (Alagappan et al.'s CTRL takes the damaged entries from the others): a damaged
     server whose election timeout passes asks every peer for the entries after its commit index (Fetch_entries);
     a peer that is neither damaged nor fresh gives the entries its own commit index covers, and only those
     (Entries): committed entries are the same on every server, so the damaged one takes them as from a leader
     (a conflicting entry of its own was not committed: cut), and its repair ends once it holds every entry up to
     the mark, forced, from a peer whose commit index reaches it. A peer whose log starts after the asker's end
     says so (its start), and the asker takes a copy of the databases from it.

   - membership changes one server at a time (thesis 4.1, 4.2; the learners of etcd raft, Apache-2.0, and the
     non-voters of hashicorp/raft, MPL, read for their design only, no code taken): the configuration in force is
     the newest in the log, committed or not (its entry's index given by [set_conf] when it is stored), and an entry
     cut takes it back. Only its voters elect and count in a majority (a commit, the lease, CheckQuorum, a read's
     confirmation); a learner is sent every entry and counts in nothing: a new server joins as one and is promoted
     once it caught up, in rounds (thesis 4.2.1: a round to the log's end as it was when the round began; one that
     ends within an election timeout makes it ready: [caught_up]). A server that is no voter never stands. A leader
     that the configuration it committed leaves out steps down (thesis 4.2.2), handing over to a voter that holds its
     whole log (Timeout_now). Joint consensus (thesis 4.3) is left out, as etcd's single-step changes do;
   - reads on any server by ReadIndex (thesis 6.4): the leader takes its commit index as the read's index once an
     entry of its term is committed, then a majority of the voters answering an Append it sent after that confirms
     it still leads (no clock in it); a follower asks the leader for the index (Read_index) and serves the read once
     it applied up to it (etcd raft's ReadOnlySafe). With [lease], the leader answers from its lease instead, without
     the round (etcd's ReadOnlyLeaseBased; the clocks trusted to run within 10 % of each other, the bounded drift
     CockroachDB's leases rest on too).

   Indexes start at 1. The log in memory is the terms (and sizes) of the entries from [start]; the entries' bytes are
   the transport's and the disk's (Raftlog). *)

open Cepheus

type role = Follower | Pre_candidate | Candidate | Leader

type msg =
  | Pre_vote of { term : int; last_index : int; last_term : int }  (** [term]: the candidate's next term *)
  | Pre_vote_reply of { term : int; granted : bool }
      (** granted: [term] is the one asked about; refused: the voter's own term, which a candidate behind takes *)
  | Vote of { term : int; last_index : int; last_term : int }
  | Vote_reply of { term : int; granted : bool }
  | Append of { term : int; seq : int; prev_index : int; prev_term : int; terms : int array; sizes : int array; commit : int; floor : int }
      (** entries prev_index + 1 ...: their terms and sizes here, their bytes beside (the transport's); [floor]: every
          server holds the leader's entries up to it, as far as the leader knows (no server cuts its log past it) *)
  | Append_reply of { term : int; seq : int; ok : bool; index : int }
      (** ok: the sender holds the leader's entries up to [index], forced; refused: retry after [index] *)
  | Snap of { term : int; seq : int; index : int; index_term : int; commit : int; floor : int }
      (** the leader's log starts after [index], whose term is [index_term]: a follower that does not hold that entry
          takes a copy of the databases; answered as an Append whose entries end at [index] *)
  | Timeout_now of { term : int }  (** the leader hands over to the receiver: stand for election now *)
  | Vote_now of { term : int; last_index : int; last_term : int }  (** a vote request of a handover: not sticky *)
  | Fetch_entries of { from : int }  (** a damaged server asks for the committed entries a peer holds from [from] *)
  | Entries of { prev_index : int; prev_term : int; terms : int array; sizes : int array; commit : int }
      (** committed entries after [prev_index] (of term [prev_term]), their bytes beside: the sender's commit index
          reaches the last; none, at the sender's log start, when it holds no entry the asker can follow *)
  | Ask  (** a fresh server asks for the sender's state *)
  | State of { term : int; last_index : int; fresh : bool }  (** the answer *)
  | Read_index of { ctx : int }  (** a follower asks the leader for the index a read of its waits for *)
  | Read_index_reply of { ctx : int; index : int; ok : bool }  (** confirmed by a majority, or refused (not leading) *)

type action =
  | Save  (** the term, the vote or the repair mark changed: durable before any later effect *)
  | Truncate of int  (** the log's entries from this index on are dropped (never a committed one) *)
  | Store of { first : int; skip : int; count : int }
      (** the received Append's entries [skip, skip + count) are entries [first, first + count): to store *)
  | Send of int * msg
  | Commit of int  (** the commit index grew to this *)
  | Lead  (** this server became the leader: its no-op, at [noop], empty, is to store before any later effect *)
  | Unlead  (** it stopped being the leader *)
  | Fetch of int  (** this server needs a copy of the databases: from this peer, which leads *)
  | Read_ready of { ctx : int; index : int }  (** read [ctx] is served once this server applied up to [index] *)
  | Read_failed of int  (** read [ctx] cannot be confirmed now (no leader, the leadership changed) *)

(* a configuration: the servers that vote, and those that only follow (by Raft's index, the transport's slots) *)
type conf = { voters : int list; learners : int list }

type peer = {
  mutable next : int;
  mutable matched : int;
  mutable probing : bool;  (* one Append at a time, until the follower's log is found *)
  mutable last_send : int;  (* ms *)
  mutable last_seq : int;  (* the newest Append sent: only its refusal makes a new probe (a stale or duplicated one
                              would multiply them) *)
  sent : (int * int) Queue.t;  (* (seq, ms) of the Appends sent in this term, not yet answered *)
  mutable acked_at : int;  (* when the newest answered Append was sent: the lease *)
  mutable contact : int;  (* when this peer last answered (the election, at first): CheckQuorum *)
  mutable acked_seq : int;  (* the newest Append of this term it answered: a read's confirmation *)
  mutable round_target : int;  (* a learner: the index its round of catching up ends at (0: none begun) *)
  mutable round_start : int;  (* when that round began (ms) *)
}

(* a read waiting for its confirmation on the leader: its context, who asked (this server, or a follower), its index,
   and the newest Append sent before it was taken (those after it confirm it) *)
type read = { ctx : int; from : int; index : int; after : int }

type t = {
  me : int;
  mutable n : int;  (* the slots: the arrays' size (every server this one knows an index of, grown as they come) *)
  election_ms : int;
  heartbeat_ms : int;
  floor_ms : int;
  lease : bool;  (* reads on the leader under its lease, and read indexes answered from it *)
  rng : Rng.t;
  (* durable *)
  mutable term : int;
  mutable vote : int;  (* -1: none in this term *)
  mutable repair : int;
  mutable fresh : bool;  (* no Raft state at its start, and not enough States since *)
  mutable told : (int * int * bool) option array;  (* a fresh server: the State each peer gave (term, last index, fresh) *)
  mutable asked : int;  (* when it last asked (ms) *)
  (* the log *)
  mutable start : int;  (* the first index held (entries before it are committed and applied) *)
  mutable prev_term : int;  (* the term of entry start - 1 *)
  mutable terms : int array;
  mutable sizes : int array;
  mutable len : int;
  mutable persisted : int;  (* forced up to this index *)
  mutable gen : int;  (* grows at each truncation: the disk's word about an older generation is ignored *)
  mutable commit : int;
  mutable floor : int;  (* a follower: the newest leader's floor *)
  (* volatile *)
  mutable role : role;
  mutable leader : int;  (* -1: unknown *)
  mutable votes : bool array;
  mutable deadline : int;
  mutable heard : int;  (* when the current leader was last heard *)
  started : int;
  mutable verified : int;  (* follower: its log is the leader's up to this index *)
  mutable peers : peer array;
  mutable noop : int;
  mutable seq : int;
  mutable pins : (int * int) list;  (* (index, until ms): a copy being made at that index needs the entries after it *)
  mutable inert : bool;  (* a copy will be installed at the next start: nothing more is answered or stood for *)
  mutable handing : (int * int) option;  (* the leader hands over: to this peer, until this time (ms) *)
  mutable base : int * conf;  (* the configuration at the log's start or before, and its entry's index (0: none) *)
  mutable confs : (int * conf) list;  (* those of the log's entries after it, newest first *)
  mutable conf : conf;  (* the newest: the one in force *)
  mutable reads : read list;  (* the leader's reads waiting for their confirmation, newest first *)
  mutable leaving : (int * int list) list;
      (* the leader's: the servers a configuration at this index removed, told the commit once it is committed (they
         hear from it no more after: an Append that carries the commit index lets them apply their removal) *)
  mutable rb_from : int;  (* the first Append of the round sent for them, not yet answered by a majority (0: none) *)
  mutable clock : int;  (* the time of the newest input (ms) *)
  mutable fx : action list;  (* newest first *)
}

(* how much an Append carries at most (the bytes of its entries, at least one), and how far a follower may lag in
   flight *)
let max_append_bytes = 1 lsl 20
let max_inflight = 1024
let max_inflight_bytes = 8 lsl 20

let emit t e = match e, t.fx with Save, Save :: _ -> () | _ -> t.fx <- e :: t.fx
let drain t = let l = List.rev t.fx in t.fx <- []; l

let last_index t = t.start + t.len - 1

let term_at t i =
  if i = t.start - 1 then t.prev_term
  else if i >= t.start && i <= last_index t then t.terms.(i - t.start)
  else -1

let last_term t = term_at t (last_index t)
let size_at t i = if i >= t.start && i <= last_index t then t.sizes.(i - t.start) else 0
let majority t = List.length t.conf.voters / 2 + 1
let random_timeout t now = now + t.election_ms + Rng.int t.rng t.election_ms

let voter t k = List.mem k t.conf.voters
let member t k = List.mem k t.conf.voters || List.mem k t.conf.learners

(* the members but this server: those the leader sends to *)
let others t = List.filter (( <> ) t.me) (t.conf.voters @ t.conf.learners)

let new_peer () =
  { next = 1; matched = 0; probing = true; last_send = 0; last_seq = 0; sent = Queue.create (); acked_at = min_int / 2; contact = 0;
    acked_seq = 0; round_target = 0; round_start = 0 }

(* the arrays hold slot [k] *)
let ensure t k =
  if k >= t.n then begin
    let n = max (k + 1) (2 * t.n) in
    t.peers <- Array.init n (fun i -> if i < t.n then t.peers.(i) else new_peer ());
    t.votes <- Array.init n (fun i -> i < t.n && t.votes.(i));
    t.told <- Array.init n (fun i -> if i < t.n then t.told.(i) else None);
    t.n <- n
  end

(* [conf]: the configuration at the log's start ([conf_index]: its entry's, 0 for one from cluster.toml); by default
   [n] voters, 0 to n - 1. A fresh server that votes alone, or votes not at all, has nothing to ask: it is not fresh *)
let make ?conf ?(conf_index = 0) ?(lease = true) ~me ~n ~election_ms ~heartbeat_ms ~floor_ms ~rng ~now ~term ~vote ~repair ~fresh ~start ~prev_term ~terms ~sizes ~commit () =
  let conf = match conf with Some c -> c | None -> { voters = List.init n Fun.id; learners = [] } in
  let n = List.fold_left (fun m k -> max m (k + 1)) (max n (me + 1)) (conf.voters @ conf.learners) in
  let len = Array.length terms in
  let cap = max 64 (2 * len) in
  let a = Array.make cap 0 and s = Array.make cap 0 in
  Array.blit terms 0 a 0 len;
  Array.blit sizes 0 s 0 len;
  let fresh = fresh && List.mem me conf.voters && conf.voters <> [ me ] in
  let t =
    { me; n; election_ms; heartbeat_ms; floor_ms; lease; rng; term; vote; repair; fresh; told = Array.make n None; asked = min_int / 2;
      start; prev_term; terms = a; sizes = s; len;
      persisted = start + len - 1; gen = 0; commit = 0; floor = 0; role = Follower; leader = -1; votes = Array.make n false;
      deadline = 0; heard = min_int / 2; started = now; verified = 0;
      peers = Array.init n (fun _ -> new_peer ());
      noop = 0; seq = 0; pins = []; inert = false; handing = None; base = (conf_index, conf); confs = []; conf; reads = []; leaving = []; rb_from = 0;
      clock = now; fx = [] }
  in
  t.commit <- min (last_index t) (max commit (start - 1));
  t.deadline <- random_timeout t now;
  t

(* ---- the log in memory ---- *)

let grow t need =
  if need > Array.length t.terms then begin
    let cap = max need (2 * Array.length t.terms) in
    let a = Array.make cap 0 and s = Array.make cap 0 in
    Array.blit t.terms 0 a 0 t.len;
    Array.blit t.sizes 0 s 0 t.len;
    t.terms <- a;
    t.sizes <- s
  end

let push t term size =
  grow t (t.len + 1);
  t.terms.(t.len) <- term;
  t.sizes.(t.len) <- size;
  t.len <- t.len + 1

(* entries from [i] on dropped; a configuration among them taken back (the one before it in force again) *)
let cut t i =
  t.len <- max 0 (i - t.start);
  t.gen <- t.gen + 1;
  if t.persisted >= i then t.persisted <- i - 1;
  if t.verified >= i then t.verified <- i - 1;
  if List.exists (fun (j, _) -> j >= i) t.confs then begin
    t.confs <- List.filter (fun (j, _) -> j < i) t.confs;
    t.conf <- (match t.confs with (_, c) :: _ -> c | [] -> snd t.base)
  end

(* the log's start moved to [i] (its entries before i are in the databases' journals) *)
let compact t i =
  if i > t.start && i - 1 <= t.commit && i - 1 <= t.persisted then begin
    let k = i - t.start in
    t.prev_term <- term_at t (i - 1);
    Array.blit t.terms k t.terms 0 (t.len - k);
    Array.blit t.sizes k t.sizes 0 (t.len - k);
    t.len <- t.len - k;
    t.start <- i;
    (match List.find_opt (fun (j, _) -> j < i) t.confs with Some b -> t.base <- b | None -> ());
    t.confs <- List.filter (fun (j, _) -> j >= i) t.confs
  end

(* ---- the configuration ---- *)

(* the newest configuration's entry is committed (one change at a time: the next waits for it) *)
let conf_committed t = match t.confs with (i, _) :: _ -> i <= t.commit | [] -> true

(* the configuration in force at index [i] *)
let conf_at t i = match List.find_opt (fun (j, _) -> j <= i) t.confs with Some (_, c) -> c | None -> snd t.base

let reset_peer now p ~next =
  p.next <- next;
  p.matched <- 0;
  p.probing <- true;
  p.last_send <- min_int / 2;
  Queue.clear p.sent;
  p.acked_at <- min_int / 2;
  p.contact <- now;
  p.acked_seq <- 0;
  p.round_target <- 0

(* ---- roles ---- *)

let up_to_date t ~last_index:li ~last_term:lt = lt > last_term t || (lt = last_term t && li >= last_index t)

let set_term t term =
  if term > t.term then begin
    t.term <- term;
    t.vote <- -1;
    emit t Save
  end

(* ---- reads (thesis 6.4) ---- *)

(* read [r] answered: here (Read_ready, Read_failed) or to the follower that asked *)
let answer t (r : read) ok =
  if r.from = t.me then emit t (if ok then Read_ready { ctx = r.ctx; index = r.index } else Read_failed r.ctx)
  else emit t (Send (r.from, Read_index_reply { ctx = r.ctx; index = (if ok then r.index else 0); ok }))

(* every read waiting refused: this server stopped leading *)
let drop_reads t =
  List.iter (fun r -> answer t r false) (List.rev t.reads);
  t.reads <- [];
  t.rb_from <- 0

let become_follower t now ~term ~leader =
  let was = t.role = Leader in
  if was then drop_reads t;
  t.handing <- None;
  set_term t term;
  t.role <- Follower;
  (* its committed entries are any leader's: known to match the new one *)
  if leader <> t.leader then t.verified <- t.commit;
  t.leader <- leader;
  t.deadline <- random_timeout t now;
  if was then emit t Unlead

(* a leader's sticky time: it, or a follower that heard from a leader within the minimum timeout, or a server that
   started less than that ago, takes no vote request *)
let sticky t now =
  t.role = Leader || (t.leader >= 0 && now - t.heard < t.election_ms) || now - t.started < t.election_ms

(* ---- the leader's sending ---- *)

let commit_to t i =
  if i > t.commit then begin
    t.commit <- i;
    emit t (Commit i)
  end

(* a leader that the configuration it committed leaves out steps down (thesis 4.2.2): a voter that holds its whole log
   stands at once (Timeout_now, as in a handover), else the others elect after their timeout *)
let step_down_if_removed t =
  if t.role = Leader && (not (voter t t.me)) && conf_committed t then begin
    (match List.find_opt (fun k -> k <> t.me && t.peers.(k).matched >= last_index t) t.conf.voters with
     | Some k -> emit t (Send (k, Timeout_now { term = t.term }))
     | None -> ());
    drop_reads t;
    t.role <- Follower;
    t.leader <- -1;
    t.handing <- None;
    t.deadline <- random_timeout t t.clock;
    emit t Unlead
  end

(* the newest index a majority of the voters holds forced, if its entry is of this term (the leader counts if it
   votes: one the newest configuration leaves out leads on until it is committed, not counting itself) *)
let advance t =
  if t.role = Leader && t.conf.voters <> [] then begin
    let m = Array.of_list (List.map (fun k -> if k = t.me then t.persisted else t.peers.(k).matched) t.conf.voters) in
    Array.sort (fun a b -> compare b a) m;
    let i = m.(majority t - 1) in
    if i > t.commit && term_at t i = t.term then begin
      commit_to t i;
      step_down_if_removed t
    end
  end

(* a peer the leader would have to send entries before its log's start: it needs a copy *)
let needs_copy t p = p.probing && p.next - 1 < t.start - 1

(* every server holds the leader's log up to this index (as far as the leader knows; a follower: what its leader said):
   a peer silent for [floor_ms], or that needs a copy, is not waited for (it takes a copy), and an index pinned for a
   copy being made is kept *)
let floor t now =
  t.pins <- List.filter (fun (_, until) -> until > now) t.pins;
  let f =
    if t.role = Leader then begin
      let f = ref t.persisted in
      List.iter
        (fun k -> let p = t.peers.(k) in if now - p.contact < t.floor_ms && not (needs_copy t p) then f := min !f p.matched)
        (others t);
      !f
    end
    else t.floor
  in
  List.fold_left (fun f (i, _) -> min f i) f t.pins

(* a copy of the databases at [index] is being made here (for a peer): the entries after it stay until [until] *)
let pin t ~index ~until = t.pins <- (index, until) :: List.filter (fun (i, _) -> i <> index) t.pins

let send_append t now k =
  let p = t.peers.(k) in
  let prev = p.next - 1 in
  let prev_term = term_at t prev in
  if prev_term >= 0 then begin
    (* the entries from next, up to max_append_bytes (at least one) *)
    let last = last_index t in
    let stop = ref p.next and bytes = ref 0 in
    while !stop <= last && (!stop = p.next || !bytes + size_at t !stop <= max_append_bytes) do
      bytes := !bytes + size_at t !stop;
      incr stop
    done;
    let count = !stop - p.next in
    let terms = Array.init count (fun j -> term_at t (p.next + j)) in
    let sizes = Array.init count (fun j -> size_at t (p.next + j)) in
    t.seq <- t.seq + 1;
    if Queue.length p.sent >= 4096 then ignore (Queue.take p.sent);
    Queue.push (t.seq, now) p.sent;
    p.last_send <- now;
    p.last_seq <- t.seq;
    if not p.probing then p.next <- p.next + count;
    emit t (Send (k, Append { term = t.term; seq = t.seq; prev_index = prev; prev_term; terms; sizes; commit = t.commit; floor = floor t now }))
  end
  else begin
    (* the peer needs entries before this log's start: they are in the databases only. Snap names the entry before
       the start; a follower that lacks it takes a copy (it keeps following meanwhile) *)
    p.probing <- true;
    t.seq <- t.seq + 1;
    if Queue.length p.sent >= 4096 then ignore (Queue.take p.sent);
    Queue.push (t.seq, now) p.sent;
    p.last_send <- now;
    p.last_seq <- t.seq;
    emit t (Send (k, Snap { term = t.term; seq = t.seq; index = t.start - 1; index_term = t.prev_term; commit = t.commit; floor = floor t now }))
  end

let in_flight t p =
  let b = ref 0 in
  for i = p.matched + 1 to min (p.next - 1) (last_index t) do b := !b + size_at t i done;
  !b

(* sends what each follower lacks: a probe at most every heartbeat, entries as they come once its log is found,
   within a window *)
let pump t now =
  if t.role = Leader && t.leaving <> [] then begin
    let told, left = List.partition (fun (i, _) -> i <= t.commit) t.leaving in
    t.leaving <- left;
    List.iter (fun (_, ks) -> List.iter (fun k -> if not (member t k) then send_append t now k) ks) told
  end;
  if t.role = Leader then
    List.iter
      (fun k ->
        let p = t.peers.(k) in
        if p.probing then (if now - p.last_send >= t.heartbeat_ms then send_append t now k)
        else begin
          let sent = ref false in
          while (not p.probing) && p.next <= last_index t && p.next - 1 - p.matched < max_inflight && in_flight t p < max_inflight_bytes do
            send_append t now k;
            sent := true
          done;
          if (not !sent) && now - p.last_send >= t.heartbeat_ms then send_append t now k
        end)
      (others t)

let become_leader t now =
  t.role <- Leader;
  t.leader <- t.me;
  t.reads <- [];
  t.leaving <- [];
  t.rb_from <- 0;
  Array.iter (fun p -> reset_peer now p ~next:(last_index t + 1)) t.peers;
  (* the no-op of this term: its commit commits every entry before it *)
  push t t.term 0;
  t.noop <- last_index t;
  emit t Lead;
  pump t now

(* the time from which a majority answered: the newest time such that a majority's answered Appends were sent at or
   after it (the leader itself: now) *)
let quorum_time t now f =
  match t.conf.voters with
  | [] -> min_int / 2
  | vs ->
    let m = Array.of_list (List.map (fun k -> if k = t.me then now else f t.peers.(k)) vs) in
    Array.sort (fun a b -> compare b a) m;
    m.(majority t - 1)

let lease_ms t = t.election_ms * 9 / 10

(* reads on this server are linearizable until this time (ms), if it leads *)
let lease_until t now = if t.role = Leader && t.handing = None then quorum_time t now (fun p -> p.acked_at) + lease_ms t else min_int

(* the handover: Timeout_now once its peer holds the whole log forced; given up at its time (the leader leads on) *)
let hand t now =
  match t.handing with
  | Some (k, until) when t.role = Leader ->
    if now >= until then t.handing <- None
    else if t.peers.(k).matched >= last_index t then emit t (Send (k, Timeout_now { term = t.term }))
  | _ -> t.handing <- None

(* a majority of the voters answered an Append of this leader numbered [s] or later (the leader itself counts) *)
let acked_from t s =
  List.fold_left (fun c k -> if k = t.me || t.peers.(k).acked_seq >= s then c + 1 else c) 0 t.conf.voters >= majority t

(* a round of Appends to every member: its answers confirm the reads taken before it *)
let broadcast t now =
  t.rb_from <- t.seq + 1;
  List.iter (fun k -> send_append t now k) (others t)

(* the reads a majority confirmed answered; those left get a round of their own once the one in flight is answered *)
let confirm t now =
  if t.reads <> [] then begin
    let ok, wait = List.partition (fun r -> acked_from t (r.after + 1)) t.reads in
    t.reads <- wait;
    List.iter (fun r -> answer t r true) (List.rev ok);
    if t.rb_from > 0 && acked_from t t.rb_from then t.rb_from <- 0;
    if t.reads <> [] && t.rb_from = 0 then broadcast t now
  end

(* a read asked of the leader (by itself, or by follower [from]): its index the commit index, once an entry of this
   term is committed; confirmed at once under the lease (with [lease]), else by a round of Appends *)
let take_read t now ~from ~ctx =
  if t.role <> Leader || t.commit < t.noop || t.handing <> None || t.inert then answer t { ctx; from; index = 0; after = 0 } false
  else if t.lease && lease_until t now > now then answer t { ctx; from; index = t.commit; after = 0 } true
  else begin
    t.reads <- { ctx; from; index = t.commit; after = t.seq } :: t.reads;
    if t.rb_from = 0 then broadcast t now;
    confirm t now
  end

(* ---- inputs ---- *)

let count t = List.fold_left (fun c k -> if t.votes.(k) then c + 1 else c) 0 t.conf.voters

(* this server stands for election: its term raised, its vote for itself forced, votes asked for of the voters;
   [handed]: the leader handed over to it (Vote_now). A voter alone is elected by its own vote *)
let stand t now ~handed =
  t.term <- t.term + 1;
  t.vote <- t.me;
  emit t Save;
  t.role <- Candidate;
  t.leader <- -1;
  Array.fill t.votes 0 t.n false;
  t.votes.(t.me) <- true;
  t.deadline <- random_timeout t now;
  List.iter
    (fun j ->
      if j <> t.me then
        let last_index = last_index t and last_term = last_term t in
        emit t (Send (j, if handed then Vote_now { term = t.term; last_index; last_term } else Vote { term = t.term; last_index; last_term })))
    t.conf.voters;
  if count t >= majority t then become_leader t now

let start_pre_vote t now =
  t.role <- Pre_candidate;
  Array.fill t.votes 0 t.n false;
  t.votes.(t.me) <- true;
  t.deadline <- random_timeout t now;
  List.iter
    (fun k -> if k <> t.me then emit t (Send (k, Pre_vote { term = t.term + 1; last_index = last_index t; last_term = last_term t })))
    t.conf.voters;
  if count t >= majority t then stand t now ~handed:false

let tick t now =
  t.clock <- now;
  if t.inert then ()
  else if t.fresh then begin
    if now - t.asked >= t.heartbeat_ms then begin
      t.asked <- now;
      (* every peer that has not said it is sound: a fresh one may end its freshness meanwhile *)
      List.iter
        (fun k -> if (match t.told.(k) with Some (_, _, false) -> false | _ -> true) then emit t (Send (k, Ask)))
        (others t)
    end
  end
  else
  match t.role with
  | Leader ->
    if now - quorum_time t now (fun p -> p.contact) >= t.election_ms then begin
      (* CheckQuorum: no majority heard within an election timeout *)
      drop_reads t;
      t.role <- Follower;
      t.leader <- -1;
      t.deadline <- random_timeout t now;
      emit t Unlead
    end
    else (pump t now; hand t now; confirm t now)
  | Follower | Pre_candidate | Candidate ->
    if now >= t.deadline then
      if t.repair > 0 then begin
        (* damaged: stands for no election; asks every peer for the committed entries it lacks *)
        t.deadline <- random_timeout t now;
        List.iter (fun k -> emit t (Send (k, Fetch_entries { from = t.commit + 1 }))) (others t)
      end
      else if voter t t.me then start_pre_vote t now
      else begin
        (* a learner, a server that joins or one left out: it never stands *)
        if t.role <> Follower then t.role <- Follower;
        t.deadline <- random_timeout t now
      end

let reply_append t k ~seq ~ok ~index = emit t (Send (k, Append_reply { term = t.term; seq; ok; index }))

(* a follower's acknowledgement, once forced: the leader's entries it holds forced, and the end of the 2018 repair *)
let acked t = min t.verified t.persisted

let check_repair t ~leader_commit =
  if t.repair > 0 && acked t >= t.repair && leader_commit >= t.repair then begin
    t.repair <- 0;
    emit t Save
  end

(* the first index of the term of entry [i] in this log, minus one: a refused Append's hint (never below commit) *)
let hint t i =
  let tm = term_at t i in
  let j = ref i in
  while !j - 1 >= t.start && !j - 1 > t.commit && term_at t (!j - 1) = tm do decr j done;
  max t.commit (!j - 1)

(* entries the follower holds up to [index] are the leader's (Append's prev_index or Snap's index, with no conflict
   found): its commit index and the 2018 rule follow *)
let held t k ~seq ~index ~commit =
  t.verified <- max t.verified index;
  commit_to t (min commit t.verified);
  check_repair t ~leader_commit:commit;
  reply_append t k ~seq ~ok:true ~index:(acked t)

(* a fresh server: enough States to end it (see the head of this file) *)
let end_fresh t =
  let n = List.length t.conf.voters in
  let others = List.filter_map (fun k -> if k = t.me then None else t.told.(k)) t.conf.voters in
  let sound = List.filter (fun (_, _, f) -> not f) others in
  (* a new cluster: a majority of fresh servers, itself included; or every other server answered with no history
     (fresh, or of term 0 with an empty log: one that ended its freshness as a new cluster's and heard of no election
     since). A server of term 0 with an empty log may also be one that never took part while the others ran: with
     it alone a lost disk would start a new history, so every other server must have answered *)
  let all_fresh = List.for_all (fun (_, _, f) -> f) others in
  let none = List.for_all (fun (tm, li, f) -> f || (tm = 0 && li = 0)) others in
  if List.length sound >= n / 2 + 1 || (all_fresh && List.length others + 1 >= majority t) || (none && List.length others = n - 1)
  then begin
    t.term <- List.fold_left (fun m (tm, _, _) -> max m tm) t.term others;
    t.vote <- t.me;
    t.repair <- List.fold_left (fun m (_, li, _) -> max m li) t.repair sound;
    t.fresh <- false;
    emit t Save
  end

let rec receive t now k msg =
  t.clock <- now;
  ensure t k;
  if t.inert then () else if t.fresh then receive_fresh t now k msg else receive_ t now k msg

(* a fresh server takes only States, and answers only Ask; a vote request is refused with its term unchanged *)
and receive_fresh t _now k msg =
  match msg with
  | Ask -> emit t (Send (k, State { term = t.term; last_index = last_index t; fresh = true }))
  | State { term; last_index; fresh } -> t.told.(k) <- Some (term, last_index, fresh); end_fresh t
  | Pre_vote _ -> emit t (Send (k, Pre_vote_reply { term = t.term; granted = false }))
  | Vote _ | Vote_now _ -> emit t (Send (k, Vote_reply { term = t.term; granted = false }))
  | Read_index { ctx } -> emit t (Send (k, Read_index_reply { ctx; index = 0; ok = false }))
  | Pre_vote_reply _ | Vote_reply _ | Append _ | Append_reply _ | Snap _ | Timeout_now _ | Fetch_entries _ | Entries _
  | Read_index_reply _ -> ()

and receive_ t now k msg =
  match msg with
  | Pre_vote { term; last_index; last_term } ->
    let granted = term > t.term && (not (sticky t now)) && t.repair = 0 && up_to_date t ~last_index ~last_term in
    emit t (Send (k, Pre_vote_reply { term = (if granted then term else t.term); granted }))
  | Pre_vote_reply { term; granted } ->
    (* a refusal from a server of a newer term: that term is taken (as etcd's pre-vote does), so that a candidate
       whose term fell behind can be elected at all *)
    if (not granted) && term > t.term then become_follower t now ~term ~leader:(-1)
    else if t.role = Pre_candidate && term = t.term + 1 && granted then begin
      t.votes.(k) <- true;
      if count t >= majority t then stand t now ~handed:false
    end
  | Timeout_now { term } ->
    (* the leader hands over: an election at once, no pre-vote, its votes asked for despite stickiness *)
    if term = t.term && t.role = Follower && t.leader = k && t.repair = 0 && voter t t.me then stand t now ~handed:true
  | Vote_now { term; last_index; last_term } -> vote t now k ~term ~last_index ~last_term
  | Vote { term; last_index; last_term } ->
    if sticky t now then emit t (Send (k, Vote_reply { term = t.term; granted = false }))
    else vote t now k ~term ~last_index ~last_term
  | Vote_reply { term; granted } ->
    if term > t.term then become_follower t now ~term ~leader:(-1)
    else if t.role = Candidate && term = t.term && granted then begin
      t.votes.(k) <- true;
      if count t >= majority t then become_leader t now
    end
  | Append { term; seq; prev_index; prev_term; terms; sizes; commit; floor } -> append t now k ~term ~seq ~prev_index ~prev_term ~terms ~sizes ~commit ~floor
  | Snap _ | Ask | State _ | Append_reply _ | Fetch_entries _ | Entries _ | Read_index _ | Read_index_reply _ -> receive_more t now k msg

(* a vote request of [term] (sticky or not, decided before) *)
and vote t now k ~term ~last_index ~last_term =
    begin
      if term > t.term then become_follower t now ~term ~leader:(-1);
      let granted = term = t.term && (t.vote = -1 || t.vote = k) && t.repair = 0 && up_to_date t ~last_index ~last_term in
      if granted then begin
        if t.vote <> k then (t.vote <- k; emit t Save);
        t.deadline <- random_timeout t now
      end;
      emit t (Send (k, Vote_reply { term = t.term; granted }))
    end

and append t now k ~term ~seq ~prev_index ~prev_term ~terms ~sizes ~commit ~floor =
    if term < t.term then reply_append t k ~seq ~ok:false ~index:(last_index t)
    else begin
      if term > t.term || t.role <> Follower || t.leader <> k then become_follower t now ~term ~leader:k;
      t.heard <- now;
      t.floor <- floor;
      t.deadline <- random_timeout t now;
      let count = Array.length terms in
      (* entries up to this log's start are committed here, so the leader's: the Append is taken from there *)
      let base = t.start - 1 in
      let skip = max 0 (base - prev_index) in
      let prev = prev_index + skip and prev_t = if skip > 0 then t.prev_term else prev_term in
      if skip >= count && skip > 0 then begin
        t.verified <- max t.verified (prev_index + count);
        reply_append t k ~seq ~ok:true ~index:(acked t)
      end
      else if prev > last_index t then reply_append t k ~seq ~ok:false ~index:(last_index t)
      else if skip = 0 && term_at t prev <> prev_t then reply_append t k ~seq ~ok:false ~index:(hint t prev)
      else if take t ~prev_index ~skip ~terms ~sizes ~commit then reply_append t k ~seq ~ok:true ~index:(acked t)
      else
        (* a leader's entry against a committed one: never taken (a bug, or a peer that is not what it says) *)
        reply_append t k ~seq ~ok:false ~index:t.commit
    end

(* entries after [prev_index], which this log holds (from [skip] on: those before are before its start) of the term
   the sender gave: those it lacks taken after those it holds of the same term, a conflict cutting the log there;
   false (nothing taken) for an entry against a committed one *)
and take t ~prev_index ~skip ~terms ~sizes ~commit =
  let count = Array.length terms in
  let j = ref skip and stop = ref false and bad = ref false in
  while (not !stop) && !j < count do
    let i = prev_index + 1 + !j in
    if i > last_index t then stop := true
    else if term_at t i = terms.(!j) then incr j
    else if i <= t.commit then (bad := true; stop := true)
    else begin
      cut t i;
      emit t (Truncate i);
      stop := true
    end
  done;
  if !bad then false
  else begin
    let first = prev_index + 1 + !j in
    if !j < count then begin
      for x = !j to count - 1 do push t terms.(x) sizes.(x) done;
      emit t (Store { first; skip = !j; count = count - !j })
    end;
    t.verified <- max t.verified (prev_index + count);
    commit_to t (min commit t.verified);
    check_repair t ~leader_commit:commit;
    true
  end

(* the committed entries a damaged peer asks for, from [from], within an Append's bytes *)
and give t k ~from =
  let prev = from - 1 in
  if t.repair > 0 || t.fresh then ()
  else if prev < t.start - 1 then
    emit t (Send (k, Entries { prev_index = t.start - 1; prev_term = t.prev_term; terms = [||]; sizes = [||]; commit = t.commit }))
  else if prev <= min t.commit (last_index t) then begin
    let upto = min t.commit (last_index t) in
    let stop = ref from and bytes = ref 0 in
    while !stop <= upto && (!stop = from || !bytes + size_at t !stop <= max_append_bytes) do
      bytes := !bytes + size_at t !stop;
      incr stop
    done;
    let n = !stop - from in
    emit t (Send (k, Entries { prev_index = prev; prev_term = term_at t prev; terms = Array.init n (fun j -> term_at t (from + j));
                              sizes = Array.init n (fun j -> size_at t (from + j)); commit = t.commit }))
  end

(* a damaged server takes committed entries from any peer; their sender's log starting after this log's end: a copy *)
and entries t k ~prev_index ~prev_term ~terms ~sizes ~commit =
  if t.repair > 0 && t.role <> Leader then begin
    let count = Array.length terms in
    let base = t.start - 1 in
    let skip = max 0 (base - prev_index) in
    let prev = prev_index + skip and prev_t = if skip > 0 then t.prev_term else prev_term in
    if prev_index + count > commit then ()  (* past what the sender knows committed: never taken *)
    else if skip >= count && skip > 0 then ()
    else if prev > last_index t then (if count = 0 then emit t (Fetch k))
    else if skip = 0 && term_at t prev <> prev_t then ()
    else ignore (take t ~prev_index ~skip ~terms ~sizes ~commit)
  end

and receive_more t now k msg =
  match msg with
  | Snap { term; seq; index; index_term; commit; floor } ->
    if term < t.term then reply_append t k ~seq ~ok:false ~index:(last_index t)
    else begin
      if term > t.term || t.role <> Follower || t.leader <> k then become_follower t now ~term ~leader:k;
      t.heard <- now;
      t.floor <- floor;
      t.deadline <- random_timeout t now;
      (* entries up to this log's start are committed here, so the leader's *)
      if index <= t.start - 1 || term_at t index = index_term then held t k ~seq ~index ~commit
      else begin
        emit t (Fetch k);
        reply_append t k ~seq ~ok:false ~index:(last_index t)
      end
    end
  | Ask ->
    (* a damaged server answers nothing: its log may lack what it acknowledged, and it has a history *)
    if t.repair = 0 then emit t (Send (k, State { term = t.term; last_index = last_index t; fresh = false }))
  | State _ -> ()
  | Fetch_entries { from } -> give t k ~from
  | Entries { prev_index; prev_term; terms; sizes; commit } -> entries t k ~prev_index ~prev_term ~terms ~sizes ~commit
  | Read_index { ctx } -> take_read t now ~from:k ~ctx
  | Read_index_reply { ctx; index; ok } -> emit t (if ok then Read_ready { ctx; index } else Read_failed ctx)
  | Append_reply { term; seq; ok; index } ->
    if term > t.term then become_follower t now ~term ~leader:(-1)
    else if t.role = Leader && term = t.term then begin
      let p = t.peers.(k) in
      p.contact <- now;
      if seq > p.acked_seq then p.acked_seq <- seq;
      (* the time its newest answered Append was sent: the lease's *)
      while (match Queue.peek_opt p.sent with Some (s, _) -> s < seq | None -> false) do ignore (Queue.take p.sent) done;
      (match Queue.peek_opt p.sent with
       | Some (s, at) when s = seq -> ignore (Queue.take p.sent); if at > p.acked_at then p.acked_at <- at
       | _ -> ());
      if ok then begin
        if index > p.matched then p.matched <- index;
        if p.probing then (p.probing <- false; p.next <- max p.next (p.matched + 1));
        if p.next <= p.matched then p.next <- p.matched + 1;
        advance t
      end
      else if seq = p.last_seq then begin
        (* its log differs or is shorter: probe again at once, after its hint. Shorter than what it acknowledged: the
           2018 rule set damaged entries aside there; they no longer count (a commit already made stays) *)
        if index < p.matched then p.matched <- index;
        p.probing <- true;
        p.next <- max (p.matched + 1) (min p.next (index + 1));
        p.last_send <- min_int / 2
      end;
      pump t now;
      confirm t now
    end
  | Pre_vote _ | Pre_vote_reply _ | Vote _ | Vote_reply _ | Append _ | Timeout_now _ | Vote_now _ -> ()

(* the disk forced the log up to [i] (in generation [gen]) *)
let persisted t ~gen i =
  if gen = t.gen && i > t.persisted && not t.inert then begin
    t.persisted <- min i (last_index t);
    match t.role with
    | Leader -> advance t
    | Follower when t.leader >= 0 && t.verified > 0 ->
      (* the acknowledgement the Append's reply could not give before the fsync *)
      check_repair t ~leader_commit:t.commit;
      reply_append t t.leader ~seq:0 ~ok:true ~index:(acked t)
    | _ -> ()
  end

(* a leader's new entry: its index, or None if this server does not lead *)
let propose t now size =
  t.clock <- now;
  if t.role <> Leader || t.handing <> None then None
  else begin
    push t t.term size;
    pump t now;
    Some (last_index t)
  end

let ready t = t.role = Leader && t.commit >= t.noop && (not t.inert) && t.handing = None

(* the leader hands over to the most up-to-date peer heard within an election timeout: true if one was chosen. From
   now on it takes no proposal and serves no read (its lease is given up: [lease_until]) *)
let hand_over t now =
  if t.role <> Leader then false
  else begin
    let best = ref (-1) in
    List.iter
      (fun k ->
        let p = t.peers.(k) in
        if k <> t.me && now - p.contact < t.election_ms && (!best < 0 || p.matched > t.peers.(!best).matched) then best := k)
      t.conf.voters;
    if !best < 0 then false
    else begin
      t.handing <- Some (!best, now + (2 * t.election_ms));
      hand t now;
      true
    end
  end

(* a copy at [index] whose entry there is of term [term] is installed at the next start, unless this log holds that
   entry (Raft's rule: its entries after it are kept, the copy is not needed) or its own start is past it: then
   false. True: from now on this server answers nothing and stands for nothing (inert) until it starts again *)
let install t ~index ~term =
  if index <= t.start - 1 || (index <= last_index t && term_at t index = term) then false
  else begin
    if t.role = Leader then (drop_reads t; emit t Unlead);
    t.role <- Follower;
    t.leader <- -1;
    t.inert <- true;
    true
  end

(* the connection to peer k broke: what was in flight may be lost, so its log is probed again *)
let unreachable t k =
  ensure t k;
  if t.role = Leader then begin
    let p = t.peers.(k) in
    p.probing <- true;
    p.next <- p.matched + 1;
    p.last_send <- min_int / 2
  end

(* the configuration of the log's entry [index] stored (a leader's proposal, an Append's entry, the log read at the
   start): in force from now on. A leader's new members are probed from its log's end, heard from no one yet *)
let set_conf t now index conf =
  List.iter (ensure t) (conf.voters @ conf.learners);
  let was = t.conf in
  t.confs <- (index, conf) :: List.filter (fun (j, _) -> j < index) t.confs;
  t.conf <- conf;
  if t.role = Leader then begin
    (match List.filter (fun k -> k <> t.me && not (List.mem k conf.voters || List.mem k conf.learners)) (was.voters @ was.learners) with
     | [] -> ()
     | gone -> t.leaving <- (index, gone) :: t.leaving);
    List.iter
      (fun k ->
        if k <> t.me && not (List.mem k was.voters || List.mem k was.learners) then begin
          let p = t.peers.(k) in
          reset_peer now p ~next:(last_index t + 1);
          p.contact <- min_int / 2
        end)
      (conf.voters @ conf.learners)
  end

(* the learners caught up with this leader (thesis 4.2.1): each is replicated to in rounds, a round ending at the
   log's end as it was when the round began; one that ends within an election timeout makes it ready. A learner that
   needs a copy, or did not answer lately, begins again *)
let caught_up t now =
  if t.role <> Leader then []
  else
    List.filter
      (fun k ->
        let p = t.peers.(k) in
        if k = t.me || p.probing || now - p.contact >= t.election_ms then (p.round_target <- 0; false)
        else if p.round_target = 0 then (p.round_target <- max 1 (last_index t); p.round_start <- now; false)
        else if p.matched >= p.round_target then
          if now - p.round_start <= t.election_ms then true
          else (p.round_target <- last_index t; p.round_start <- now; false)
        else false)
      t.conf.learners

(* a read asked here (its context [ctx], the transport's): Read_ready once its index is known and confirmed (the
   leader's own, or the one a follower got from its leader), Read_failed when none can be now *)
let read_index t now ~ctx =
  t.clock <- now;
  if t.inert || t.fresh then emit t (Read_failed ctx)
  else if t.role = Leader then take_read t now ~from:t.me ~ctx
  else if t.leader >= 0 then emit t (Send (t.leader, Read_index { ctx }))
  else emit t (Read_failed ctx)
