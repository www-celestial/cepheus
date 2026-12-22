(* One database: its directory, its journal, its single writer. The core is deterministic and has no threads:
   [prepare] resolves a batch of writes on the working view (which runs ahead of the disk), [commit] writes the batch
   as one frame and makes it durable, [publish] makes it visible. The simulation test drives these steps itself,
   in an order drawn from a seed; [Live] drives them with two threads, so that the next batch is resolved while the
   previous one is being forced to disk, and only the clients of a forced frame are woken.

   Files:  DIR/cepheus     the database's id and format (written once, atomically)
           DIR/lock        held while the database is open (one writer, G9)
           DIR/journal/    the segments
           DIR/snapshots/  the newest snapshots *)

type error =
  | Conflict of string
  | Invalid of string
  | Not_unique of string
  | Damaged of string
  | Io of string
  | Busy of string
  | Closed
  | Timeout of string

(* A Raft cluster's server stopped leading before a write's frame was committed: the write was applied once or not
   at all (Busy with this very string, which the server tells apart by its address, so that the public type does not
   change) *)
let lost_leadership = "not leader: this server stopped leading before the write was committed; it was applied once or not at all (send it again in its session)"
let not_leader = Busy lost_leadership
let is_not_leader = function Busy m -> m == lost_leadership | _ -> false

let message = function
  | Conflict m -> "conflict: " ^ m
  | Invalid m -> "invalid: " ^ m
  | Not_unique m -> "not unique: " ^ m
  | Damaged m -> "damaged: " ^ m
  | Io m -> "input/output error: " ^ m
  | Busy m -> "busy: " ^ m
  | Closed -> "the database is closed"
  | Timeout m -> "timeout: " ^ m

let of_resolve = function
  | Resolve.Conflict m -> Conflict m
  | Resolve.Invalid m -> Invalid m
  | Resolve.Not_unique m -> Not_unique m

(* errors as a change of the schema (Migrate) says them, by their codes as the server's: both ways *)
let to_failure e : Migrate.failure =
  match e with
  | Conflict m -> { code = "conflict"; message = m }
  | Invalid m -> { code = "invalid"; message = m }
  | Not_unique m -> { code = "unique"; message = m }
  | Damaged m -> { code = "damaged"; message = m }
  | Io m -> { code = "io"; message = m }
  | Busy m -> { code = "busy"; message = m }
  | Closed -> { code = "closed"; message = "the database is closed" }
  | Timeout m -> { code = "timeout"; message = m }

let of_failure ({ code; message } : Migrate.failure) =
  match code with
  | "conflict" -> Conflict message
  | "unique" -> Not_unique message
  | "damaged" -> Damaged message
  | "io" -> Io message
  | "busy" -> Busy message
  | "closed" -> Closed
  | "timeout" -> Timeout message
  | _ -> Invalid message

type receipt = { group : int; things : (int * int) list }

type t = {
  disk : Disk.t;
  dir : string;
  id : string;
  journal : Journal.t;
  mutable working : Store.view;  (* every prepared group, durable or not *)
  published : Store.view Atomic.t;  (* durable groups only (G5) *)
  mutable stopped : error option;  (* after a failed write or fsync: nothing more is confirmed (G10) *)
  mutable notes : string list;  (* what recovery found and did *)
  at : Journal.position Atomic.t;  (* the journal's end after the last durable frame: where a merge's replay starts *)
  mutable merged : int;  (* the group of the newest run *)
  closed : bool Atomic.t;  (* close ran: a second one does nothing *)
  pm : Mutex.t;
  mutable provisional : (Store.run * string) list;
      (* the provisional runs of the working view (changes of the rules' derived facts, level 0) and their files, under
         [pm]: removed once a merge that took them is installed, at a Raft take-back that drops them, at close *)
  merged_runs : int Atomic.t;  (* merges installed since the open (cepheus status) *)
  merged_us : int Atomic.t;  (* their time together, in microseconds: a background one's from its start to its catch-up *)
  merged_bytes : int Atomic.t;  (* the bytes of the runs they wrote *)
  mutable erasures : (int * int * string) list;
      (* the erasures not yet compacted, (group, thing, kind), oldest first: the file DIR/erasures holds them *)
  mutable erase_since : int;  (* the clock (ms) when the oldest of them was recorded *)
  mutable erase_merges : int;  (* [merged_runs] then: the first merge after them compacts them *)
  mutable keys_left : (int * int * string) list;
      (* erasures compacted whose vault keys could not be destroyed: DIR/erasures holds them too, before those of
         [erasures], until a compaction or an open tells them again *)
  on_erase : (int * string) list -> bool;
      (* the things (and kinds) a durable group erased, once recorded, and again before their erasures are compacted: a
         server destroys their vault keys; false when one may be left *)
  mutable on_compacted : unit -> unit;
      (* after a compaction took erased facts out of the journal: a server cuts its other copies (Raft log, buffer) *)
  forget : bool;
  mutable meta_wide : bool;  (* DIR/cepheus says wide (format 2): written once, before the first frame that needs it *)
      (* a memory database (Mem_disk): its journal keeps no history, each merge removes the segments its run holds *)
}

type batch = {
  results : (receipt, error) result array;  (* one for each request it took: a prefix of those given to [prepare] *)
  groups : Group.t list;  (* newest first; a change's group without the derived facts of its run of their own: [rest] *)
  rest : (int * (unit -> Group.change array)) list;
      (* the changes groups hold beyond their records, by group: a change's derived facts in its run of their own (R),
         read from R's columns by a reader that needs them as records ([whole]: the watch, on its own domain), never
         made records on the writer's path *)
  body : Buffer.t;
  first : int;
  count : int;
  after : Store.view;
  runs : Snapshot.written list;  (* the runs of its large groups, to install once its frame is durable; newest first *)
  pending : Journal.pending option;  (* a large group's frame, its body written beside its merge: [body] is empty *)
  own : bool;  (* resolved here (writes), not a frame taken from elsewhere (Apply): in a Raft cluster, proposed *)
  change : Store.view option;  (* the request after the prefix is a change for the background path (Reason.Background):
                                  the view after its asserted changes, to find the texts it names *)
}

(* a batch's groups, newest first, each with all its changes: those of [rest] made records after its own *)
let whole b =
  match b.rest with
  | [] -> b.groups
  | rest ->
    List.map (fun (g : Group.t) -> match List.assoc_opt g.n rest with Some f -> { g with changes = Array.append g.changes (f ()) } | None -> g) b.groups

(* The levels (Store, Snapshot): the delta is merged once it holds [compact_min] changes; level l holds at most
   compact_min * ratio^l rows. A merge takes the delta and the newest runs, down to the first level that can hold
   them all, and writes one run there (leveling: Luo, Carey 2020; the theory and the choice of the ratio:
   docs/book/theory.md, section 9). *)
let compact_min = ref 200_000
let ratio = ref 4
let frames = Atomic.make 0 (* frames written by this process: for the benchmarks, and a merge's fsyncs *)

(* for the benchmarks, in microseconds: the writer's resolution of a batch, its wait at a merge switch, a background
   merge from its start to its catch-up *)
let prepare_us = Histogram.create ()

(* a large group's time in the writer, in microseconds: resolved (with its facts sorted), encoded for the journal,
   merged into a run file *)
let large_resolve_us = Histogram.create ()
let large_encode_us = Histogram.create ()
let large_merge_us = Histogram.create ()
let switch_us = Histogram.create ()
let merge_us = Histogram.create ()

(* the provisional runs a view holds at most (changes of the rules' runs of their own, which no merge took yet): past
   [max_provisional / 2] a merge starts, at [max_provisional] a change writes its derived facts into the delta as a
   smaller one does, so that a merge never takes more runs than Snapshot.max_take *)
let max_provisional = 8

let needs_compaction (v : Store.view) = v.delta.dn > !compact_min || Store.provisionals v.runs >= max_provisional / 2

(* saturated: a [compact_min] near max_int (the merge benchmark turns merges off so) must not wrap around *)
let cap l = let c = ref !compact_min in for _ = 1 to l do c := if !c > max_int / !ratio then max_int else !c * !ratio done; !c

(* which runs a merge of [v] takes (the newest [take]), and the level of the run it writes; [extra]: rows a large
   group adds *)
let plan ?(extra = 0) (v : Store.view) =
  let rs = v.runs in
  let rec go l j size =
    let j = ref j and size = ref size in
    while !j < Array.length rs && rs.(!j).level <= l do size := !size + Store.run_rows rs.(!j); incr j done;
    if !size <= cap l then !j, l else go (l + 1) !j !size
  in
  go 1 0 (v.delta.dn + extra)

(* A large group's merge (lazy leveling: Dostoevsky, Dayan and Idreos 2018). Its run takes the delta and the newest
   runs of the levels below the one that holds them, and stays beside the runs of that level, the large groups' before
   it, rather than merging with them, until [tier] of them would lie side by side: then all are merged in this one pass
   ([plan]). So a load written as many large groups writes each fact about twice (its group's run, the tier's merge),
   not once a level; reads meanwhile visit up to [tier] runs of the level. A large group never leaves more than [tier]
   runs; the delta's merges add at most one a level: far below the 31 a merge may take (Snapshot.max_take). *)
let tier = ref 16

let plan_large ~extra (v : Store.view) =
  let rs = v.runs in
  let rec fit l j size =
    let j = ref j and size = ref size in
    while !j < Array.length rs && rs.(!j).level < l do size := !size + Store.run_rows rs.(!j); incr j done;
    if !size <= cap l then !j, l else fit (l + 1) !j !size
  in
  let j, l = fit 1 0 (v.delta.dn + extra) in
  let k = ref 0 in
  while j + !k < Array.length rs && rs.(j + !k).level = l do incr k done;
  if !k + 1 >= !tier || Array.length rs - j + 1 > !tier then plan ~extra v else j, l

(* The merge of a writer that has been idle a tick (Tidy): the delta and the newest runs, down to the oldest of the first
   level, from the newest, that two runs share (the large groups' runs a load leaves side by side, [plan_large]),
   into the first level that holds them all, with every newer run of a level up to it (as [plan]); None when every
   level holds one run. Lazy leveling keeps a load's writes at about two a fact; once the writes stop, the reads pay
   for every run of the tier at each lookup (5 runs after the invoices app's seed: each read visits them all), so the
   tier is merged as leveling would have (Dayan and Idreos 2018: leveling is the read-optimal end of the trade-off) *)
let plan_tier (v : Store.view) =
  let rs = v.runs in
  let n = Array.length rs in
  let last = ref (-1) and i = ref 1 in
  while !last < 0 && !i < n do
    if rs.(!i).level > 0 && rs.(!i).level = rs.(!i - 1).level then begin
      let k = ref !i in
      while !k + 1 < n && rs.(!k + 1).level = rs.(!i).level do incr k done;
      last := !k
    end;
    incr i
  done;
  if !last < 0 then None
  else begin
    let rec go l j size =
      let j = ref j and size = ref size in
      while !j < n && (!j <= !last || rs.(!j).level <= l) do size := !size + Store.run_rows rs.(!j); incr j done;
      if !size <= cap l then Some (!j, l) else go (l + 1) !j !size
    in
    go rs.(!last).level 0 v.delta.dn
  end

(* every run and the delta into one, at a level that holds them *)
let plan_all (v : Store.view) =
  let rs = v.runs in
  let size = Array.fold_left (fun n r -> n + Store.run_rows r) v.delta.dn rs in
  let l = ref (Array.fold_left (fun l (r : Store.run) -> max l r.level) 1 rs) in
  while cap !l < size do incr l done;
  Array.length rs, !l

(* The largest frame body the writer makes: the journal's limit (Journal.max_body); tests make it small. *)
let frame_limit = ref Journal.max_body

(* A group whose frame would pass the limit is refused. *)
let too_large size = Invalid (Printf.sprintf "a group of %d bytes is over the frame limit of %d" size !frame_limit)

(* [a ()] beside [b ()]: on two domains where the disk takes calls from several at once, else one after the other (on
   the simulated disk, whose order of calls a seed replays); the first exception of either, once both have returned *)
let beside (disk : Disk.t) a b =
  (* a domain past the process's budget (Pool): one after the other *)
  match if disk.parallel then Pool.try_spawn a else None with
  | Some d ->
    let y = match b () with y -> Ok y | exception e -> Error e in
    let x = match Domain.join d with x -> Ok x | exception e -> Error e in
    (match x, y with Error e, _ | _, Error e -> raise e | Ok x, Ok y -> x, y)
  | None ->
    let x = a () in
    x, b ()

exception Deferred

(* what only the writer may do in its order, so that a change with it is computed inline, in its group: new things
   (a temporary id in an operation: their numbers are the writer's to give), an Incr (its counter is read at its
   point of the writer's order: groups that count with one counter never conflict) and a Delete (the facts it
   retracts, and the things that link to it, are read at that point too) *)
let inline_only ops =
  List.exists
    (function
      | Resolve.Add (e, _, x) | Retract (e, _, x) -> e < 0 || (match x with Value.Link t -> t < 0 | _ -> false)
      | Expect (e, _, _) -> e < 0
      | Incr _ | Delete _ | Erase _ -> true)
    ops

(* The groups of a prefix of the requests, resolved on the working view, in order, as one frame: the prefix stops at
   the first group that would take the frame past [frame_limit] (it waits for the next frame, the working view not
   advanced by it), and at a large group, which has a frame of its own; the batch's [results] say how many requests
   it took. A large group (Resolve.resolve_large) is merged at once with the delta and the newest runs into a run
   file, not yet named, while another domain writes its frame's body to the journal (Journal.begin_frame): the batch
   carries both, and the commit finishes the frame, then names the run once the frame is durable, as a background
   merge's (G12). The writer runs no background merge then, and nothing else appends to the journal meanwhile. *)
let prepare ?(release = fun (_ : int) -> ()) ?(background = false) ?(ready = fun () -> false) t (reqs : (Resolve.op list * int * string) array) =
  let body = Buffer.create 1024 in
  let first = t.working.group + 1 in
  let count = ref 0 and groups = ref [] and runs = ref [] and pending = ref None and change = ref None in
  let one = Buffer.create 256 in
  let results = ref [] and full = ref false and i = ref 0 in
  (* [ready ()]: a change in the background waits for its install: the prefix stops there, so that the install's last
     catch-up holds no more groups than it must *)
  while (not !full) && !i < Array.length reqs && not (!count > 0 && ready ()) do
    let ops, by, why = reqs.(!i) in
    let large_ops = List.compare_length_with ops !Resolve.large_min >= 0 in
    (* the result of request i, or None: it waits for the next frame *)
    let r =
      match t.stopped with
      | Some e -> Some (Error e)
      | None when large_ops && !count > 0 -> None
      | None -> (
        let n = t.working.group + 1 and time = t.disk.now () in
        let t0 = Journal.clock () in
        (* a page of the base that cannot be read fails the group, as on the ordinary path *)
        let large =
          if large_ops then (match Resolve.resolve_large t.working ~n ~time ~by ~why ops with l -> Ok l | exception Pages.Unreadable m -> Error m)
          else Ok None
        in
        (match large with Ok (Some _) -> Histogram.record large_resolve_us (Journal.clock () - t0) | _ -> ());
        match large with
        | Error m -> Some (Error (Damaged m))
        | Ok (Some l) -> (
          (* the operations are mapped: let them go, so that the collector may reuse their memory (millions of
             blocks) while the group is merged, unless the caller keeps them *)
          reqs.(!i) <- ([], by, why);
          release !i;
          (* beside the merge, on another domain: the group coded (in memory: a few bytes a fact), its frame begun
             at the end of the journal and its body written by pieces, then the receipt. A failure of the journal
             stops the database (G10), one of the run's file fails the group only; a group whose coding passes the
             frame limit is refused, its run abandoned *)
          let failed = ref None and things = ref [] and big = ref None and pend = ref None in
          let encode () =
            let t1 = Journal.clock () in
            let body = Resolve.encode_large l in
            let len = Buffer.length body in
            if len > !frame_limit then big := Some len
            else begin
              (match Journal.begin_frame t.journal len n 1 with
               | p ->
                 pend := Some p;
                 let bytes = Buffer.to_bytes body and piece = 1 lsl 20 in
                 let o = ref 0 in
                 (try
                    while !o < len do
                      let k = min piece (len - !o) in
                      Journal.body p bytes !o k;
                      o := !o + k
                    done
                  with Disk.Io m -> failed := Some m)
               | exception Disk.Io m -> failed := Some m);
              Histogram.record large_encode_us (Journal.clock () - t1);
              (* the receipt, a pair a new thing, made here beside the merge *)
              if Option.is_none !failed then things := Resolve.receipt l
            end
          and merge () =
            let t1 = Journal.clock () in
            let take, level = plan_large ~extra:l.facts.n l.view in
            (* not forced here: the commit forces it beside the frame's fsync *)
            let w =
              Snapshot.merge ~bulk:l.facts ~sync:false t.disk (Filename.concat t.dir "snapshots") t.id l.view ~take ~level
                (Atomic.get t.at)
            in
            Histogram.record large_merge_us (Journal.clock () - t1);
            w
          in
          let stop m = t.stopped <- Some (Io m); Some (Error (Io m)) in
          let lost e =
            match !pend with
            | None -> Some (Error e)
            | Some p -> (match Journal.drop p with () -> Some (Error e) | exception Disk.Io m -> stop m)
          in
          match beside t.disk encode merge with
          | (), w -> (
            match !failed, !big, !pend with
            | Some m, _, _ -> Snapshot.abandon t.disk w; stop m
            | None, Some len, _ -> Snapshot.abandon t.disk w; Some (Error (too_large len))
            | None, None, p ->
              t.working <- w.view;
              runs := w :: !runs;
              pending := p;
              incr count;
              full := true;
              Some (Ok { group = n; things = !things }))
          | exception Disk.Io m -> (match !failed with Some m -> stop m | None -> lost (Io m))
          | exception Pages.Unreadable m -> (match !failed with Some m -> stop m | None -> lost (Damaged m)))
        | Ok None -> (
          (* a change of the rules or the ontology leaves the batch for the background path ([background]: the
             threaded writer), unless it makes new things (their numbers are the writer's to give, in order) *)
          let reason ~v0 v changes words =
            if not background then Reason.run ~v0 v changes words
            else
              try Reason.run ~background ~v0 v changes words
              with Reason.Background -> if inline_only ops then Reason.run ~v0 v changes words else (change := Some v; raise Deferred)
          in
          match Resolve.resolve t.working ~n ~time ~by ~why ~reason ops with
          | exception Deferred -> None
          | Ok (v, g, temps) ->
            Buffer.clear one;
            Group.encode one g;
            if Buffer.length one > !frame_limit then Some (Error (too_large (Buffer.length one)))
            else if Buffer.length body + Buffer.length one > !frame_limit then None
            else begin
              t.working <- v;
              Buffer.add_buffer body one;
              groups := g :: !groups;
              incr count;
              Some (Ok { group = n; things = temps })
            end
          | Error e -> Some (Error (of_resolve e))
          | exception Pages.Unreadable m -> Some (Error (Damaged m))))
    in
    match r with
    | Some r -> results := r :: !results; incr i
    | None -> full := true
  done;
  { results = Array.of_list (List.rev !results); groups = !groups; rest = []; body; first; count = !count; after = t.working;
    runs = !runs; pending = !pending; own = true; change = !change }

(* ---- A replica's frames ----
   A replica takes its primary's groups as its primary's journal codes them, never resolves a write: [prepare_apply]
   decodes a frame (bounds checked: Group.decode), skips the groups the working view holds already (a frame sent again
   after a connection broke), replays the others in order, without a gap, as recovery does (a large group merged at
   once into a run, as the primary did), and makes the batch whose body the syncer appends to this journal: the
   frame's own bytes when it is applied whole. Nothing changes on an error. *)

type frame = { first : int; count : int; body : Bytes.t; len : int }

(* the groups of a frame, decoded; Error if it does not decode to exactly its groups *)
let decode_frame f =
  let r = Codec.reader f.body 0 f.len in
  match List.init f.count (fun k -> let g = Group.decode r in (if g.n <> f.first + k then raise Codec.Short); g) with
  | gs when Codec.at_end r -> Ok gs
  | _ -> Error (Damaged (Printf.sprintf "the frame of groups %d to %d has bytes after its groups" f.first (f.first + f.count - 1)))
  | exception (Codec.Short | Invalid_argument _) ->
    Error (Damaged (Printf.sprintf "the frame of groups %d to %d does not decode to its groups" f.first (f.first + f.count - 1)))

(* may hold a large group: the writer lets no merge run beside it *)
let maybe_large gs = List.exists (fun (g : Group.t) -> Array.length g.changes >= !Resolve.large_min) gs

let prepare_apply t (f : frame) gs =
  match t.stopped with
  | Some e -> Error e
  | None -> (
    let start = t.working in
    let fresh = List.filter (fun (g : Group.t) -> g.n > start.group) gs in
    let runs = ref [] in
    match
      List.fold_left
        (fun (v : Store.view) (g : Group.t) ->
          if g.n <> v.group + 1 then raise (Journal.Damaged (Printf.sprintf "group %d after group %d: a gap" g.n v.group));
          match Resolve.replay_large v g with
          | Some (v', facts) ->
            if !runs <> [] then raise (Journal.Damaged "two large groups in one frame");
            let take, level = plan_large ~extra:facts.n v' in
            let w = Snapshot.merge ~bulk:facts ~sync:false t.disk (Filename.concat t.dir "snapshots") t.id v' ~take ~level (Atomic.get t.at) in
            runs := [ w ];
            w.view
          | None -> Resolve.replay v g)
        start fresh
    with
    | after ->
      let body = Buffer.create (if List.length fresh = f.count then f.len else 256) in
      if List.length fresh = f.count then Buffer.add_subbytes body f.body 0 f.len
      else List.iter (Group.encode body) fresh;
      t.working <- after;
      let count = List.length fresh in
      Ok
        { results = [| Ok { group = after.group; things = [] } |]; groups = List.rev fresh; rest = []; body;
          first = (match fresh with g :: _ -> g.n | [] -> start.group + 1); count; after; runs = !runs; pending = None; own = false; change = None }
    | exception Journal.Damaged m -> List.iter (Snapshot.abandon t.disk) !runs; Error (Damaged m)
    | exception Pages.Unreadable m -> List.iter (Snapshot.abandon t.disk) !runs; Error (Damaged m)
    | exception Disk.Io m -> List.iter (Snapshot.abandon t.disk) !runs; Error (Io m)
    | exception e ->
      (* groups that decode and do not replay (a peer's bug, or worse): refused, the writer goes on *)
      List.iter (Snapshot.abandon t.disk) !runs;
      Error (Damaged (Printf.sprintf "the frame of groups %d to %d does not replay: %s" f.first (f.first + f.count - 1) (Printexc.to_string e))))

let drop_runs rs = List.iter (fun (r : Store.run) -> Pages.drop r.a.pg) rs

(* The files of the provisional runs that left the working view (a merge that took them is installed, a Raft take-back
   dropped them): a view taken before still reads them, through the descriptor the file keeps open *)
let sweep t =
  let gone =
    Mutex.protect t.pm (fun () ->
        let live, gone = List.partition (fun (r, _) -> Array.exists (fun r' -> r' == r) t.working.runs) t.provisional in
        t.provisional <- live;
        gone)
  in
  List.iter (fun ((r : Store.run), f) -> Pages.drop r.a.pg; try t.disk.remove f with Disk.Io _ -> ()) gone

(* ---- Erasures: those not yet compacted, in DIR/erasures ----
   An Erase's group holds a marker (thing, kind) for each thing it erases (Resolve). Once the group is durable, the
   erasure is recorded in DIR/erasures (at open, from the groups replayed, before a run holds them): "cepheus
   erasures\n", their count, each (group, thing, kind), a CRC-32C of what is before it, written whole, beside, forced,
   renamed over, the directory forced (Disk.write_file); removed once none is left. The compaction ([compact_erasures])
   takes their facts out of the runs and the journal, then out of the file. An erasure leaves the file only once the
   vault keys of its things were destroyed too ([on_erase]): a server that died between the two, or could not reach
   them, is told again at its next start. A program that opens a database with a vault and knows none (cepheus compact
   DIR) leaves them there for the server. *)
let erasures_magic = "cepheus erasures\n"
let erasures_file dir = Filename.concat dir "erasures"

let write_erasures disk dir l =
  let f = erasures_file dir in
  if l = [] then (if disk.Disk.exists f then (disk.remove f; disk.sync_dir dir))
  else begin
    let b = Buffer.create 64 in
    Buffer.add_string b erasures_magic;
    Codec.put_int b (List.length l);
    List.iter (fun (g, x, k) -> Codec.put_int b g; Codec.put_int b x; Codec.put_string b k) l;
    Buffer.add_int32_le b (Int32.of_int (Crc32c.string (Buffer.contents b)));
    Disk.write_file disk f (Buffer.to_bytes b)
  end

let read_erasures disk dir =
  let f = erasures_file dir in
  if not (disk.Disk.exists f) then []
  else begin
    let b = Disk.read_all disk f in
    let n = Bytes.length b and m = String.length erasures_magic in
    let bad () = raise (Journal.Damaged (f ^ " does not check")) in
    if n < m + 4 || Bytes.sub_string b 0 m <> erasures_magic
       || Int32.to_int (Bytes.get_int32_le b (n - 4)) land 0xFFFFFFFF <> Crc32c.bytes b 0 (n - 4)
    then bad ();
    let r = Codec.reader b m (n - 4 - m) in
    let one _ = let g = Codec.get_int r in let x = Codec.get_int r in let k = Codec.get_string r in g, x, k in
    match List.init (Codec.get_int r) one with
    | l -> if Codec.at_end r then l else bad ()
    | exception Codec.Short -> bad ()
  end

(* the erasures of a group: its markers of a thing, first among its changes (a journal's trace, of no thing, aside) *)
let markers (g : Group.t) =
  let rec go i acc =
    if i >= Array.length g.changes || g.changes.(i).kind <> Group.Erased then List.rev acc
    else
      let c = g.changes.(i) in
      go (i + 1) (match c.v with Value.Text k when c.e >= Schema.first_thing && k <> "" -> (g.n, c.e, k) :: acc | _ -> acc)
  in
  go 0 []

(* erasures of durable groups recorded (the file first), then told ([on_erase]: the vault keys) *)
let record t l =
  if l <> [] then begin
    let fresh = List.filter (fun m -> not (List.mem m t.erasures)) l in
    if fresh <> [] then begin
      write_erasures t.disk t.dir (t.keys_left @ t.erasures @ fresh);
      if t.erasures = [] then (t.erase_since <- t.disk.now (); t.erase_merges <- Atomic.get t.merged_runs);
      t.erasures <- t.erasures @ fresh
    end;
    ignore (t.on_erase (List.map (fun (_, x, k) -> x, k) l))
  end

let meta_magic = "cepheus database\n"

exception Refused of string

(* a database made by a newer binary, of a format this one does not read *)
exception Too_new of string

(* The database's file DIR/cepheus, in one of two states (F1's online schema change moves a schema between states,
   each read by every server before the next is written: Rae et al., VLDB 2013): format 1, "cepheus database\n", its
   id and a CRC, a narrow database, as every binary before the wide numbers wrote and reads it; format 2, "cepheus
   database 2\n", its id, its flags (bit 0: wide, its thing numbers past 2^31 - 1 and its runs of format 12) and a
   CRC. A binary from before refuses format 2 at its first read, before it touches any other file ("is not a Cepheus
   database file"); this one refuses a format above 2 the same way, and says it is newer. The switch to format 2 is
   made once, forced, before the first frame or run that needs it (Engine.commit, [widen_dir]). *)
let meta_format = 2
let meta_magic2 = "cepheus database 2\n"
let meta_prefix = "cepheus database"

let read_meta_wide disk dir =
  let b = Disk.read_all disk (Filename.concat dir "cepheus") in
  let crc_ok n = Int32.to_int (Bytes.get_int32_le b n) land 0xFFFFFFFF = Crc32c.bytes b 0 n in
  let n1 = String.length meta_magic and n2 = String.length meta_magic2 in
  let len = Bytes.length b in
  if len = n1 + 16 + 4 && Bytes.sub_string b 0 n1 = meta_magic && crc_ok (n1 + 16) then Bytes.sub_string b n1 16, false
  else if len = n2 + 16 + 8 + 4 && Bytes.sub_string b 0 n2 = meta_magic2 && crc_ok (n2 + 24) then
    Bytes.sub_string b n2 16, Int64.to_int (Bytes.get_int64_le b (n2 + 16)) land 1 = 1
  else begin
    (* "cepheus database N\n": a format this binary does not know *)
    let p = String.length meta_prefix in
    let s = Bytes.to_string b in
    match String.index_from_opt s p '\n' with
    | Some e when len > p + 2 && String.sub s 0 p = meta_prefix && s.[p] = ' ' -> (
      match int_of_string_opt (String.sub s (p + 1) (e - p - 1)) with
      | Some f when f > meta_format ->
        raise (Too_new (Printf.sprintf "%s is a Cepheus database of format %d, newer than this binary, which reads formats 1 and %d: open it with the binary that made it, or a newer one" dir f meta_format))
      | _ -> raise (Journal.Damaged (dir ^ "/cepheus is not a Cepheus database file")))
    | _ -> raise (Journal.Damaged (dir ^ "/cepheus is not a Cepheus database file"))
  end

let read_meta disk dir = fst (read_meta_wide disk dir)

(* the file of format 1 (narrow), or 2 (wide), written beside and renamed, forced *)
let meta_bytes id ~wide =
  let b = Buffer.create 64 in
  if wide then (Buffer.add_string b meta_magic2; Buffer.add_string b id; Buffer.add_int64_le b 1L)
  else (Buffer.add_string b meta_magic; Buffer.add_string b id);
  Buffer.add_int32_le b (Int32.of_int (Crc32c.string (Buffer.contents b)));
  Buffer.to_bytes b

let write_meta disk dir id ~wide = Disk.write_file disk (Filename.concat dir "cepheus") (meta_bytes id ~wide)

(* a group past 2^31 - 1 made the view wide: the meta file says so, forced, before its frame goes anywhere (written
   here, proposed to a Raft log, sent to a replica): a binary from before then refuses the database at its first
   read, never meets a number it cannot hold; and a peer that speaks an older protocol is sent none of its frames
   (Replica, Cluster) *)
let widen_meta t (after : Store.view) = if after.wide && not t.meta_wide then (write_meta t.disk t.dir t.id ~wide:true; t.meta_wide <- true)

(* Writes and forces the frame; on failure the database stops, and the batch's writes fail. A large group's run is
   forced beside its frame (two fsyncs at once, on two files), and named once both are done (G12); if only the run's
   fsync fails, the group is durable and confirmed, and the database stops (the next open replays it). *)
let commit t b =
  match t.stopped with
  | Some e ->
    Option.iter (fun p -> try Journal.drop p with Disk.Io _ -> ()) b.pending;
    Array.map (function Ok _ -> Error e | r -> r) b.results
  | None -> (
    let runs_failed = ref None in
    let journal () = widen_meta t b.after; match b.pending with Some p -> Journal.finish p | None -> Journal.append t.journal b.body b.first b.count in
    let force () = try List.iter Snapshot.force b.runs with Disk.Io m -> runs_failed := Some m in
    match
      if b.count > 0 then begin
        (match b.runs with [] -> journal () | _ -> ignore (beside t.disk force journal));
        Atomic.incr frames
      end
    with
    | () ->
      if b.count > 0 then Atomic.set t.at (Journal.position t.journal);
      (* its erasures recorded before a run may hold its groups; a failure stops the database (the next open finds
         them again in the journal) *)
      (match record t (List.concat_map markers (List.rev b.groups)) with
       | () -> ()
       | exception Disk.Io m -> prerr_endline ("cepheus: the erasures could not be recorded: " ^ m); t.stopped <- Some (Io m));
      (* the runs of its large groups take their names: their groups are durable now. A failure stops the database
         (the groups are durable; the next open replays them from the journal) *)
      Option.iter (fun m -> prerr_endline ("cepheus: the run of a large group could not be forced: " ^ m); t.stopped <- Some (Io m)) !runs_failed;
      List.iter
        (fun (w : Snapshot.written) ->
          if t.stopped = None then
            match Snapshot.install t.disk (Filename.concat t.dir "snapshots") w with
            | () -> t.merged <- w.group; List.iter (fun (r : Store.run) -> Pages.drop r.a.pg) w.replaced
            | exception Disk.Io m ->
              prerr_endline ("cepheus: the run of a large group could not be named: " ^ m);
              t.stopped <- Some (Io m))
        (List.rev b.runs);
      if b.runs <> [] then sweep t;
      Atomic.set t.published b.after;
      b.results
    | exception Disk.Io m ->
      let e = Io m in
      t.stopped <- Some e;
      List.iter (Snapshot.abandon t.disk) b.runs;
      Array.map (function Ok _ -> Error e | r -> r) b.results)

(* ---- Merges: the one way to make a run ----
   A merge writes the view's delta and its newest runs into a new run file (Snapshot.merge), which replaces them. It
   may start from a view that runs ahead of the disk (a background merge); its file takes its name only when its
   group is durable, so that a run never holds a group the journal could lose (G12). *)

let sdir t = Filename.concat t.dir "snapshots"

(* the merge of [v] into a file, not yet installed: the runs [plan] says, or all of them; [Atomic.get t.at] taken with
   [v]: its first group is <= v.group + 1; [busy]: clients may be writing beside it (a background merge) *)
let merge_begin ?busy ?(all = false) ?(tier = false) t (v : Store.view) pos =
  let take, level = if all then plan_all v else match if tier then plan_tier v else None with Some p -> p | None -> plan v in
  Snapshot.merge ?busy t.disk (sdir t) t.id v ~take ~level pos

(* a frame was written since the last call: the journal is busy, its fsyncs are waited for *)
let journal_busy () =
  let last = ref (Atomic.get frames) in
  fun () ->
    let f = Atomic.get frames in
    let b = f <> !last in
    last := f;
    b


(* The switch, with nothing in flight: [w]'s file takes its name, and [v] (w's view with the groups written since)
   becomes the working and the published view; the runs it replaces leave the cache. *)
let forget_segment = 1 lsl 20

let install t (w : Snapshot.written) (v : Store.view) =
  if t.stopped <> None || (Atomic.get t.published).group < w.group then invalid_arg "Engine.install: not durable";
  (* a run holds the groups up to its position in the journal, which the next open reads from: a shared journal is
     forced first, so that no run rests on frames the commit buffer alone holds *)
  Journal.checkpoint t.journal;
  Snapshot.install t.disk (sdir t) w;
  t.merged <- w.group;
  t.working <- v;
  Atomic.set t.published v;
  drop_runs w.replaced;
  sweep t;
  (* a memory database keeps only its newest groups: its journal starts a segment of its own past a MiB, and the
     segments the run holds go (the next merge takes the one just sealed) *)
  if t.forget then begin
    if (Journal.position t.journal).offset > forget_segment then (Journal.rotate t.journal; Atomic.set t.at (Journal.position t.journal));
    Journal.forget t.journal w.group
  end

(* A merge now of every run and the delta, with nothing in flight (working = published). *)
(* a merge installed, for cepheus status: its time, its run's bytes *)
let count_merge t (w : Snapshot.written) us =
  Atomic.incr t.merged_runs;
  ignore (Atomic.fetch_and_add t.merged_us us);
  ignore (Atomic.fetch_and_add t.merged_bytes w.bytes)

let compact ?blank t =
  let t0 = Histogram.now_us () in
  let take, level = plan_all t.working in
  let w = Snapshot.merge ?blank t.disk (sdir t) t.id t.working ~take ~level (Atomic.get t.at) in
  match install t w w.view with
  | () -> count_merge t w (Histogram.now_us () - t0)
  | exception (Disk.Io _ as e) -> Snapshot.abandon t.disk w; raise e

(* ---- Erasure: the compaction ----
   The facts of the erasures recorded leave the disk, with nothing in flight (working = published):
   1. the journal starts a new segment (Journal.rotate): every segment that holds an erased fact's change is sealed,
      and the run of step 2 resumes in the new one, whose offsets step 3 never moves;
   2. a full merge, every run and the delta into one bottom run (Snapshot.merge), its dictionary without the texts
      and floats that only erased facts held (written empty, left out of its hash table), installed as any merge;
   3. the sealed segments written again without the changes of erased facts (Journal.erase_segments): a change of
      thing x, of a property of kind k, in a group up to the erasure's, unless the fact is in the state now (written
      again after the erasure, or derived);
   4. the erasures done leave DIR/erasures, but for those whose vault keys may be left ([on_erase], told once more
      before step 1's segments are read again), and the server is told ([on_compacted]: its Raft log, its commit buffer).
   A crash at any point leaves the old runs or the new one, each segment old or new, whole (Journal.convert removes
   a .seg.tmp), and DIR/erasures as it was: the next open does it again, and a segment already clean is not written.
   As in RocksDB's compaction filter (Apache-2.0: a compaction drops the entries a filter says, and only a
   compaction makes a delete reach the disk), in Lethe (Sarkar, Papon, Staratzis, Athanassoulis, SIGMOD 2020: a
   delete persists within a bound of time, [erase_within], by a compaction the bound triggers), as Datomic's
   excision and XTDB 1.x's evict (MIT) take the history of an entity out of the log and the indexes, and as
   PostgreSQL's DELETE then VACUUM: the delete hides, the compaction takes the bytes away. *)

(* seconds an erasure waits, at most, for a merge before the writer compacts at the next tick (Lethe's
   delete-persistence threshold) *)
let erase_within = ref 3600

(* what a failure of a merge or a compaction says of itself *)
let reason_of = function
  | Disk.Io m | Journal.Damaged m | Pages.Unreadable m | Search_hook.Unavailable m -> m
  | e -> Printexc.to_string e

let compact_erasures t =
  match t.erasures with
  | [] -> ()
  | pending ->
    let jdir = Filename.concat t.dir "journal" in
    Journal.rotate t.journal;
    Atomic.set t.at (Journal.position t.journal);
    let v = t.working in
    let upto = List.fold_left (fun a (g, _, _) -> max a g) 0 pending
    and low = List.fold_left (fun a (g, _, _) -> min a g) max_int pending in
    (* the erasures the journal holds: a group replaced since (a Raft take-back) holds no such marker *)
    let held = Hashtbl.create 8 in
    Journal.read_after t.disk jdir t.id (low - 1) (fun g -> if g.n <= upto then List.iter (fun m -> Hashtbl.replace held m ()) (markers g));
    (* the keys first: a server that died after it recorded an erasure may not have destroyed them *)
    let keys = t.keys_left @ List.filter (Hashtbl.mem held) pending in
    let destroyed = t.on_erase (List.map (fun (_, x, k) -> x, k) keys) in
    let ix = Schema.index v.schema in
    let by_thing = Hashtbl.create 8 in
    List.iter
      (fun ((g, x, k) as m) ->
        let ki = Schema.kind_id ix k in
        if Hashtbl.mem held m && ki >= 0 then
          Hashtbl.replace by_thing x ((g, ix.members.(ki)) :: Option.value (Hashtbl.find_opt by_thing x) ~default:[]))
      pending;
    (* in the state now: read in the working view, before the merge and after it *)
    let absent (c : Group.change) =
      let v = t.working in
      match Store.word v c.v with None -> true | Some w -> not (Store.mem v c.e c.p w)
    in
    let drop (g : Group.t) (c : Group.change) =
      c.kind <> Group.Erased
      && match Hashtbl.find_opt by_thing c.e with
         | Some l -> List.exists (fun (n, ps) -> g.n <= n && Array.mem c.p ps) l && absent c
         | None -> false
    in
    let before = Journal.current_segment t.journal in
    let segs, values = Journal.erasable t.disk jdir t.id ~before ~upto ~drop in
    (* the texts and floats only erased facts held: no fact uses them, no rule names them *)
    let constants = Reason.constants v and np = Schema.count v.schema in
    let blanks = Hashtbl.create 8 in
    List.iter
      (fun (x : Value.t) ->
        let typ = match x with Text s when s <> "" -> Some Value.Ttext | Float _ -> Some Tfloat | _ -> None in
        match typ, Store.word v x with
        | Some typ, Some w when (not (Hashtbl.mem blanks w)) && not (List.exists (Value.equal x) constants) ->
          let used = ref false and p = ref 0 in
          while (not !used) && !p < np do
            (match Schema.find v.schema !p with Some d when d.typ = typ -> used := Store.count_things v !p w > 0 | _ -> ());
            incr p
          done;
          if not !used then Hashtbl.replace blanks w ()
        | _ -> ())
      values;
    compact ~blank:(Hashtbl.mem blanks) t;
    ignore (Journal.erase_segments t.disk jdir t.id segs ~drop);
    let left = List.filter (fun m -> not (List.mem m pending)) t.erasures in
    let keys_left = if destroyed then [] else keys in
    write_erasures t.disk t.dir (keys_left @ left);
    t.erasures <- left;
    t.keys_left <- keys_left;
    t.on_compacted ()

let snapshot t =
  match t.stopped with
  | Some e -> Error e
  | None -> (
    (* a page of the base that cannot be read, or a failed disk: no snapshot, an error, and the writer goes on *)
    match
      if t.erasures <> [] then compact_erasures t
      (* one run and nothing new: a merge all the same when a question found its search index unreadable *)
      else if t.working.group > t.merged || Array.length t.working.runs > 1
              || Array.exists (fun (r : Store.run) -> Atomic.get r.unread <> []) t.working.runs
      then compact t
    with
    | () -> Ok ()
    | exception Disk.Io m -> Error (Io m)
    | exception Pages.Unreadable m -> Error (Damaged m)
    (* a database with a searchable property, in a program without full-text search's plugin: no merge *)
    | exception Search_hook.Unavailable m -> Error (Invalid m)
    | exception Journal.Damaged m -> Error (Damaged m))

let random_id disk =
  (* 16 bytes from the kernel; on a simulated disk, from its clock (a test's databases differ by directory) *)
  try
    let ic = open_in_bin "/dev/urandom" in
    Fun.protect ~finally:(fun () -> close_in ic) (fun () -> really_input_string ic 16)
  with Sys_error _ -> Printf.sprintf "%016d" (disk.Disk.now () mod 10_000_000_000_000_000)

let rec mkdirs disk d =
  if not (disk.Disk.exists d) then begin
    mkdirs disk (Filename.dirname d);
    disk.mkdir d;
    disk.sync_dir (Filename.dirname d)
  end


(* Opens or creates the database in [dir]: recovery = newest snapshot that checks, then the journal after it.
   [buffer]: the database is opened by a server whose commit buffer (Wal) will force its journal; given the database's
   id, the frames the buffer holds for it, which recovery writes again into the journal. [bootstrap] false: a new
   database stays empty, at group 0 (a replica's copy, whose groups all come from its primary, the first included).
   [on_erase]: destroys the vault keys of erased things (t.on_erase), told here already of those a crash left. *)
let open_ ?(id_source = random_id) ?buffer ?raft ?bootstrap_time ?(bootstrap = true) ?(on_compacted = ignore) ?on_erase ?(forget = false) disk dir =
  (* without [on_erase], the keys of a vault beside the database are not in reach: they are left, and said so *)
  let on_erase = match on_erase with Some f -> f | None -> fun _ -> not (disk.Disk.exists (Filename.concat (Filename.concat dir "vault") "keys")) in
  (* a Raft cluster's database: its journal is shared with the Raft log as with a commit buffer (the marker), and
     [raft id g] gives, for the newest run's group g, the frames to write again and the group to cut the journal at *)
  let buffer = match raft with Some _ -> Some (fun _ -> []) | None -> buffer in
  try
    mkdirs disk dir;
    let lock = Filename.concat dir "lock" in
    if not (disk.lock lock) then Error (Busy (dir ^ " is open in another process"))
    else
      let release () = disk.unlock lock in
      try
        let meta = Filename.concat dir "cepheus" in
        let jdir = Filename.concat dir "journal" and sdir = Filename.concat dir "snapshots" in
        let fresh = not (disk.exists meta) in
        if fresh then Disk.write_file disk meta (meta_bytes (id_source disk) ~wide:false);
        let id, wide = read_meta_wide disk dir in
        let too_new f =
          Too_new (Printf.sprintf "%s holds a run of format %d, newer than this binary, which reads formats up to %d: open it with a newer binary" dir f Snapshot.format_wide)
        in
        Option.iter (fun f -> raise (too_new f)) (Snapshot.newer disk (Filename.concat dir "snapshots"));
        (* After a crash, what the dead process wrote and did not force may sit in the page cache: the database's
           names, the journal's newest frames and names. They are forced before anything rests on them (G5, G12),
           unless the last process closed cleanly: [close] leaves a marker once everything is durable, and an open
           removes it before it writes anything, so a marker seen means that no process wrote since a clean close,
           or that a power loss came after, which leaves nothing in the page cache (PostgreSQL keeps the same state in
           pg_control: shut down, or in production). For a database never written through a commit buffer, the
           marker's own changes need no fsync: lost, they only make the next open force. *)
        let marker = Filename.concat dir "closed" in
        let clean = disk.exists marker in
        (* [shared]: a server's commit buffer forces the journal (made durable before its first frame; removed by the
           next open without the buffer, after a clean close). Without a clean close, the newest confirmed frames may
           be in that buffer alone: an open without it would cut them as a torn tail, or take their holes for damage *)
        let shared = Filename.concat dir "shared" in
        let was_shared = disk.exists shared in
        if was_shared && (not clean) && buffer = None then
          raise (Refused (dir ^ " was written through a server's commit buffer and not closed cleanly: its newest "
                          ^ "writes may be in the server's DATA/server.wal.1 or .2 alone; start the server on its data "
                          ^ "directory, which writes them into the journal, and stop it"));
        if clean then disk.remove marker;
        let mark = buffer <> None && not was_shared and unmark = buffer = None && was_shared in
        if mark then disk.close (disk.openf shared true);
        if unmark then disk.remove shared;
        (* the marker's removal made durable, before the journal is written, for a database written through a commit
           buffer ([was_shared]; [unmark] is one): brought back by a power loss, the marker would let an open without
           the buffer take it for one closed cleanly, and lose the frames the buffer alone holds *)
        if (not clean) || mark || was_shared then disk.sync_dir dir;
        if not (disk.exists jdir) then (disk.mkdir jdir; disk.sync_dir dir);
        if not (disk.exists sdir) then (disk.mkdir sdir; disk.sync_dir dir);
        (* a journal of format 1 coded in columns once, before anything reads it *)
        ignore (Journal.convert disk jdir id);
        Snapshot.clean disk sdir;
        let loaded, notes =
          try Snapshot.load disk sdir id with Snapshot.Too_new f -> raise (too_new f)
        in
        let start, from = match loaded with Some (v, pos) -> v, Some pos | None -> Store.empty (), None in
        let start = if wide then { start with wide } else start in
        let v = ref start and merged = ref start.group in
        (* the erasures not compacted: those of the file, and those of the groups replayed, recorded before a run
           holds their groups *)
        let pending, unlisted =
          match read_erasures disk dir with
          | l -> ref l, false
          | exception Journal.Damaged m ->
            (* the file only says which of the journal's erasures wait: all of them do, then (a compaction where nothing
               is left to drop changes nothing). They are read below, once the journal is recovered *)
            prerr_endline (Printf.sprintf "cepheus: %s: every erasure of the journal is compacted again" m);
            ref [], true
        and found = ref [] in
        let flush () =
          if unlisted then found := []
          else if !found <> [] then begin
            let fresh = List.filter (fun m -> not (List.mem m !pending)) (List.rev !found) in
            if fresh <> [] then (write_erasures disk dir (!pending @ fresh); pending := !pending @ fresh);
            found := []
          end
        in
        (* A merge the replay makes on its way that fails (the disk is full, a fault of ours) does not stop the open:
           the groups stay in memory, replayed, and no other merge is tried before the writer's own. Damage does, and a
           searchable property in a program without the search plugin. [f] makes the merge and
           installs it; a run left without its name goes. *)
        let merging = ref true in
        let merged_on_the_way f =
          !merging
          &&
          let made = ref None in
          match f (fun w -> made := Some w; w) with
          | () -> true
          | exception ((Disk.Killed | Pages.Unreadable _ | Journal.Damaged _ | Search_hook.Unavailable _) as e) -> raise e
          | exception e ->
            prerr_endline
              (Printf.sprintf "cepheus: %s: the groups read back could not be merged into a run, they stay in memory: %s" dir (reason_of e));
            Option.iter (Snapshot.abandon disk) !made;
            merging := false;
            false
        in
        (* a long tail is merged as it is replayed, into files, as the writer would have: the newest segment is
           forced before the replay (Journal.recover), so each group replayed is durable *)
        let at = ref None in
        let frame pos = at := Some pos in
        let install_replayed (w : Snapshot.written) =
          flush ();
          Snapshot.install disk sdir w;
          v := w.view;
          merged := w.group;
          drop_runs w.replaced
        in
        let replay (g : Group.t) =
          if g.n > !v.group then begin
            found := List.rev_append (markers g) !found;
            match Resolve.replay_large !v g with
            | Some (v', facts)
              when merged_on_the_way (fun made ->
                       (* a large group: merged at once, as the writer did *)
                       let take, level = plan_large ~extra:facts.n v' in
                       install_replayed (made (Snapshot.merge ~bulk:facts disk sdir id v' ~take ~level (Option.get !at)))) -> ()
            | _ ->
              v := Resolve.replay !v g;
              if needs_compaction !v then
                ignore
                  (merged_on_the_way (fun made ->
                       let take, level = plan !v in
                       install_replayed (made (Snapshot.merge disk sdir id !v ~take ~level (Option.get !at)))))
          end
        in
        let copy, cut = match raft, buffer with Some f, _ -> f id start.group | None, Some f -> f id, None | None, None -> [], None in
        let journal = Journal.recover ~frame ~after:start.group ~copy ?cut ~force:(not clean) disk jdir id from replay in
        (* a snapshot is installed only once the journal holds its groups durably (G12): a journal that ends before
           it lost durable frames (a damaged newest frame, which would otherwise be cut as torn) *)
        if Journal.next_group journal <= start.group then
          raise (Journal.Damaged (Printf.sprintf "the journal ends at group %d, before the snapshot of group %d"
                                    (Journal.next_group journal - 1) start.group));
        (* the erasures replayed that the file does not hold and cannot take (a full disk): the database opens for its
           questions, and takes no write nor merge, whose run would hold their groups without them being recorded *)
        let unrecorded = match flush () with () -> None | exception Disk.Io m -> Some m in
        if unlisted then begin
          let l = ref [] in
          Journal.read_after disk jdir id 0 (fun g -> l := List.rev_append (markers g) !l);
          pending := List.rev !l;
          (* the damaged file still says that all of them wait: one that cannot be written now (a full disk) is made at
             the next open, or by the next erasure or compaction *)
          try write_erasures disk dir !pending with Disk.Io _ -> ()
        end;
        (* a journal whose groups passed 2^31 - 1 under a meta file that does not say so (a copy of an older one) *)
        if !v.wide && not wide then write_meta disk dir id ~wide:true;
        let t =
          { disk; dir; id; journal; working = !v; published = Atomic.make !v; stopped = None; notes;
            at = Atomic.make (Journal.position journal); merged = !merged; closed = Atomic.make false; pm = Mutex.create ();
            merged_runs = Atomic.make 0; merged_us = Atomic.make 0; merged_bytes = Atomic.make 0;
            provisional = []; erasures = !pending; erase_since = disk.now (); erase_merges = 0; keys_left = []; on_erase;
            on_compacted; forget; meta_wide = wide || !v.wide }
        in
        if !v.group = 0 && bootstrap then begin
          (* a new database: the first group describes the system properties (a replica's copy takes its primary's) *)
          let n = 1 in
          let time = match bootstrap_time with Some x -> x | None -> disk.now () in
          match Resolve.resolve ~bootstrap:true !v ~n ~time ~by:0 ~why:"cepheus: create" Resolve.bootstrap_ops with
          | Ok (v', g, _) ->
            let body = Buffer.create 256 in
            Group.encode body g;
            Journal.append journal body 1 1;
            Atomic.set t.at (Journal.position journal);
            t.working <- v';
            Atomic.set t.published v'
          | Error e -> failwith ("bootstrap: " ^ Resolve.error_message e)
        end;
        (match unrecorded with
         | Some m ->
           prerr_endline (Printf.sprintf "cepheus: %s: its erasures could not be recorded (%s): it takes no write until it is opened again" dir m);
           t.stopped <- Some (Io m)
         | None -> (
           (* erasures recorded and not compacted (a crash during a compaction, or before one): compacted now. The facts
              are erased already (no question gives them): a compaction that fails (a full disk, an old segment that no
              longer checks, a fault of ours) never keeps the database closed. It is said, and tried again after the
              next merge, within [erase_within], and at the next open. *)
           match compact_erasures t with
           | () -> ()
           | exception Disk.Killed -> raise Disk.Killed
           | exception e ->
             prerr_endline
               (Printf.sprintf "cepheus: %s: the compaction of its %d erasures failed, they wait for the next one: %s" dir
                  (List.length t.erasures) (reason_of e))));
        Ok t
      with
      | Journal.Damaged m | Pages.Unreadable m -> release (); Error (Damaged m)
      | Disk.Io m -> release (); Error (Io m)
      | Refused m -> release (); Error (Busy m)
      | Too_new m -> release (); Error (Invalid m)
      | Search_hook.Unavailable m -> release (); Error (Invalid m)
      | Disk.Killed -> raise Disk.Killed
      (* a fault nobody expected: raised, the lock given back, so that this process may try again *)
      | e -> release (); raise e
  with
  | Disk.Io m -> Error (Io m)
  | Journal.Damaged m -> Error (Damaged m)

(* Every frame and every name is durable now (frames are forced as they are written, or here when a server's commit
   buffer forced them; names as they change), unless an fsync failed: then no marker, and the next open forces what
   the page cache holds. The runs' pages leave the
   cache: a view kept after the close reads them again from its file. Once: a second close does nothing, for the
   database may be open in another engine by then, whose files a marker or an unlock would betray. *)
let close t =
  if Atomic.compare_and_set t.closed false true then begin
    (* a shared journal's checkpoint may have failed in the commit buffer's thread, unknown to the writer: no marker
       then either *)
    let forced =
      match Journal.close t.journal with
      | () -> Journal.forced t.journal
      | exception Disk.Io m -> prerr_endline ("cepheus: the journal could not be forced at close: " ^ m); false
    in
    if t.stopped = None && forced then t.disk.close (t.disk.openf (Filename.concat t.dir "closed") true);
    drop_runs (Array.to_list t.working.runs);
    List.iter (fun (_, f) -> try t.disk.remove f with Disk.Io _ -> ()) (Mutex.protect t.pm (fun () -> let l = t.provisional in t.provisional <- []; l));
    t.disk.unlock (Filename.concat t.dir "lock")
  end

(* ---- The threaded driver ---- *)

type req = {
  mutable w : Resolve.op list * int * string;  (* emptied once a large group is mapped: see [prepare] *)
  mutable handed : bool;  (* in a batch the syncer has: the syncer answers it, never the writer *)
  mutable res : (receipt, error) result option;
  rm : Mutex.t;
  rc : Condition.t;
}

(* a request nobody has answered: the one way to make one, here and in the server ([rm], [rc]: the caller's own, when
   it waits for several) *)
let request ?(rm = Mutex.create ()) ?(rc = Condition.create ()) w = { w; handed = false; res = None; rm; rc }

(* Apply: a replica's frame from its primary, or a Raft cluster's frame of another leader: [req]'s result once it is
   durable here. Wake: a background domain is done (a merge, a change): the writer looks, even when no write comes *)
type control = Write of req | Snapshot of req | Apply of req * frame | Wake | Tidy | Stop

(* ---- Merging in the background ----
   The writer never stops for a merge: another domain writes the new base's file from the working view of the
   moment (Snapshot.merge), then replays the groups written since onto the new base (the writer keeps them in a
   log), until it is a few hundred behind; the writer then waits for the syncer to be idle (at most one fsync), replays
   the rest, installs the file (its group is durable now) and switches both views to the new runs. Levels: the delta
   (level 0, persistent maps) is merged with the newest runs into one run (levels 1, 2, ...: run files). *)
type ready = Done of Snapshot.written * Store.view * int | Failed

type merger = {
  lm : Mutex.t;
  mutable log : Group.t list;  (* groups prepared since the merge started, newest first *)
  mutable logn : int;
  ready : ready option Atomic.t;  (* the file and the new lineage, and how many logged groups it holds *)
  mutable dom : (unit -> unit) option;  (* its join (Writers.background: a domain, or a thread of the writer's) *)
  mutable took : int;  (* microseconds from its start to its catch-up, once ready *)
}

let merges = Atomic.make 0 (* finished background merges, for the tests and benchmarks *)
let on_merge : (Store.view -> Store.view -> unit) ref = ref (fun _ _ -> ())
let catch_up = 256

(* the [n] logged groups after the first [applied], oldest first *)
let after_applied m applied =
  Mutex.lock m.lm;
  let k = m.logn - applied in
  let rec take i l acc = if i = 0 then acc else match l with g :: r -> take (i - 1) r (g :: acc) | [] -> acc in
  let gs = take k m.log [] in
  Mutex.unlock m.lm;
  gs, k

let start_merge ?(wake = ignore) ?tier t (from : Store.view) =
  let pos = Atomic.get t.at in
  let m = { lm = Mutex.create (); log = []; logn = 0; ready = Atomic.make None; dom = None; took = 0 } in
  m.dom <-
    Some
      (Writers.background (fun () ->
           try
             let t0 = Journal.clock () in
             let w = merge_begin ~busy:(journal_busy ()) ?tier t from pos in
             let v = ref w.view and applied = ref 0 in
             let go = ref true in
             while !go do
               let gs, k = after_applied m !applied in
               List.iter (fun g -> v := Resolve.replay !v g) gs;
               applied := !applied + k;
               if k < catch_up then begin
                 Histogram.record merge_us (Journal.clock () - t0);
                 m.took <- Journal.clock () - t0;
                 Atomic.set m.ready (Some (Done (w, !v, !applied)));
                 go := false
               end
             done;
             wake ()
           with e ->
             prerr_endline ("cepheus: background merge failed: " ^ Printexc.to_string e);
             Atomic.set m.ready (Some Failed);
             wake ()));
  m

(* ---- Changes of the rules or the ontology, in the background (the reasoner design, section 5.11; G19;
   spec/RuleChange.tla) ----
   A change (Reason: a group that changes the rules, or the ontology past a data write's budget) leaves the writer's
   batch ([prepare ~background:true]). A domain builds its consequences on a fork of the working view of the moment
   (Resolve.resolve with a change's budget: the materialisation of the state plus the change under the new rules),
   then catches up with the groups the writer prepares meanwhile, which the writer logs, by batches of all it finds
   (Resolve.catch_up: their net asserted changes, the new rules' consequences of them), keeping the difference
   between the writer's states (old rules) and its own (new rules) fact by fact. When a pass finds fewer than
   [change_behind] groups or takes less than [change_pass], the writer takes the rest, resolves the change's asserted part again against its own view (its Expects then: Conflict like any
   group's), and writes one group: the asserted changes, then the difference as derived changes, and makes the
   background's view its working view. No view before that group holds a fact of the new rules, every view from it
   holds all of them (G19). A change never runs beside a background merge (they would not share their runs): it waits
   for the merge in flight, and no merge starts while it runs.

   The texts: the writer interns the change's texts and its rules' constants into the working view before the fork,
   and each step of the catch-up takes the dictionary of the writer's view after the group, so the background never
   interns a text and its view's text numbers are the writer's: the view can be adopted. *)

let change_behind = 64
let change_pass = 0.005  (* seconds: a catch-up pass this short makes the background ready (the writer's last one is
                             shorter still) *)
let change_backlog = 65_536  (* groups logged and not yet taken by the background: past it the writer waits for it *)
let change_pause = ref 0.  (* seconds the background waits after its build, before its catch-up: the tests' interleavings *)
let changes_done = Atomic.make 0  (* installed changes, for the tests and benchmarks *)
let change_us = Histogram.create ()  (* a change in the background: from its start to the catch-up *)
let install_us = Histogram.create ()  (* the writer's part at its install: the last groups, the frame *)
let build_us = Histogram.create ()  (* a change's build alone: its consequences on the state it started from *)
let run_us = Histogram.create ()  (* the run of its own of a change's derived facts: sorted, written *)

(* a change whose derived facts set apart are at least this many writes them as a run of their own (as a group of
   [Resolve.large_min] operations takes the path of loads); tests make it small *)
let change_run_min = ref 20_000
let runs_installed = Atomic.make 0  (* changes installed with a run of their own, for the tests and benchmarks *)

(* a fact's states in the writer's lineage and in the change's view, where they differ: (thing, property, word) ->
   4 x writer's + change's (0 absent, 1 asserted, 2 only derived) *)
type diff = (int * int * int, int) Hashtbl.t

(* A large change's derived facts in a run of their own (the provisional run R, level 0), under the change's view's
   delta: the facts it adds that the view's delta holds no entry for (Reason.apart), sorted, written by a merge of
   them alone (no fsync: never named; recovery replays the change's frame). [rt]: a bit by row of R in its order by
   thing, set once the fact is in the table ([nt] of them): R's facts enter the table only when a step touches them,
   with the states (absent, derived) before, and stay there when their two states agree (the frame takes R's facts
   the table lacks as derived) *)
type run_of_its_own = { r : Store.run; file : string; facts : Bulk.t; things : Store.tbits; rt : Bytes.t; mutable nt : int }

type built = {
  bv : Store.view;  (* under the new rules: the state after [applied] logged groups, with the change *)
  diff : diff;
  own : Group.change array;  (* the change's asserted changes at the build *)
  own_keys : (int * int * int, unit) Hashtbl.t;  (* their facts *)
  limit : int;  (* its budget *)
  run : run_of_its_own option;
}

(* the row of R that holds (e p w) in its order by thing, or -1: a binary search *)
let run_row (f : Bulk.t) e p w =
  let cmp r =
    let i = Bulk.row f r in
    let e' = Bulk.thing f i in
    if e' <> e then compare (e' : int) e
    else
      let p' = Bulk.prop f i in
      if p' <> p then compare (p' : int) p else compare (Bulk.word f i : int) w
  in
  let lo = ref 0 and hi = ref f.n in
  while !lo < !hi do
    let m = (!lo + !hi) lsr 1 in
    if cmp m < 0 then lo := m + 1 else hi := m
  done;
  if !lo < f.n && cmp !lo = 0 then !lo else -1

let bit (b : Bytes.t) i = Char.code (Bytes.unsafe_get b (i lsr 3)) land (1 lsl (i land 7)) <> 0
let set_bit (b : Bytes.t) i = Bytes.unsafe_set b (i lsr 3) (Char.unsafe_chr (Char.code (Bytes.unsafe_get b (i lsr 3)) lor (1 lsl (i land 7))))

(* the run's file, when the change ends without its install *)
let drop_run t (b : built) = Option.iter (fun ro -> Pages.drop ro.r.a.pg; try t.disk.remove ro.file with Disk.Io _ -> ()) b.run

type outcome = Built of built | Ended of error

type change = {
  creq : req;
  cops : Resolve.op list * int * string;
  stop : bool Atomic.t;
  cm : Mutex.t;
  clog : (Group.t list * Store.view) Queue.t;  (* the batches prepared since the fork and not yet applied: their groups,
                                                   oldest first, and the writer's view after them *)
  mutable backlog : int;  (* the groups in [clog] *)
  out : outcome option Atomic.t;
  mutable cdom : (unit -> unit) option;  (* its join (Writers.background) *)
  born : int;  (* the writer's lineage when it started (Raft) *)
}

exception Interfered of error

let before_of : Group.kind -> int = function Added | Derived | Erased -> 0 | Retracted | Now_derived -> 1 | Now_asserted | Underived -> 2

(* Facts with a small int each, by open addressing on (thing, property, word), in arrays: a step's states take no
   block a fact (a pass over thousands of groups found its facts in hash tables of tuples: a fifth of its time, and
   blocks the collector stops every domain for) *)
type facts = { mutable fn : int; mutable mask : int; mutable slot : int array; mutable xe : int array; mutable xp : int array;
               mutable xw : int array; mutable xs : int array }

let facts_create k =
  let size = ref 16 in
  while !size < 2 * k do size := 2 * !size done;
  let k = max 8 k in
  { fn = 0; mask = !size - 1; slot = Array.make !size 0; xe = Array.make k 0; xp = Array.make k 0; xw = Array.make k 0; xs = Array.make k 0 }

let[@inline] fhash e p w = let h = (e * 0x1E3779B97F4A7C15) lxor (p * 0x05EBCA77C2B2AE63) lxor (w * 0x165667B19E3779F9) in (h lxor (h lsr 29)) land max_int

(* the index of (e p w), or -1 *)
let facts_find f e p w =
  let i = ref (fhash e p w land f.mask) and r = ref (-2) in
  while !r = -2 do
    let x = Array.unsafe_get f.slot !i - 1 in
    if x < 0 then r := -1
    else if Array.unsafe_get f.xe x = e && Array.unsafe_get f.xp x = p && Array.unsafe_get f.xw x = w then r := x
    else i := (!i + 1) land f.mask
  done;
  !r

let facts_grow f =
  let n = Array.length f.xe * 2 in
  let ext a = let b = Array.make n 0 in Array.blit a 0 b 0 f.fn; b in
  f.xe <- ext f.xe; f.xp <- ext f.xp; f.xw <- ext f.xw; f.xs <- ext f.xs;
  let size = ref (Array.length f.slot) in
  while !size < 2 * n do size := 2 * !size done;
  f.slot <- Array.make !size 0;
  f.mask <- !size - 1;
  for x = 0 to f.fn - 1 do
    let i = ref (fhash f.xe.(x) f.xp.(x) f.xw.(x) land f.mask) in
    while f.slot.(!i) <> 0 do i := (!i + 1) land f.mask done;
    f.slot.(!i) <- x + 1
  done

(* (e p w) with [s] when it is new, else [upd] of its int *)
let facts_put f e p w s upd =
  let x = facts_find f e p w in
  if x >= 0 then f.xs.(x) <- upd f.xs.(x)
  else begin
    if f.fn = Array.length f.xe then facts_grow f;
    let x = f.fn in
    f.xe.(x) <- e; f.xp.(x) <- p; f.xw.(x) <- w; f.xs.(x) <- s;
    f.fn <- x + 1;
    let i = ref (fhash e p w land f.mask) in
    while f.slot.(!i) <> 0 do i := (!i + 1) land f.mask done;
    f.slot.(!i) <- x + 1
  end

(* a group's changes, each fact once: its state before the first change of it and after the last, as 4 b + a *)
let fact_states (v : Store.view) (cs : Group.change array) =
  let f = facts_create (Array.length cs) in
  Array.iter
    (fun (c : Group.change) ->
      match Store.word v c.v with
      | None -> ()
      | Some _ when c.kind = Erased -> ()
      | Some w ->
        let a = Group.after c.kind in
        facts_put f c.e c.p w ((before_of c.kind lsl 2) lor a) (fun st -> (st land lnot 3) lor a))
    cs;
  f

(* the difference after a step: [w] the writer's changes of facts, [c] the change's; a fact of R not in the table was
   absent in the writer's lineage and derived in the change's view, and stays in the table once there *)
let track (d : diff) (run : run_of_its_own option) (w : facts) (c : facts) =
  (* [ws], [cs]: the states 4 b + a of the fact on each side, -1 when that side did not touch it *)
  let one e p x ~ws ~cs =
    let ri = match run with Some ro when Store.tbits_mem ro.things e -> run_row ro.facts e p x | _ -> -1 in
    if ri < 0 && ws >= 0 && cs >= 0 && ws = cs && not (Hashtbl.mem d (e, p, x)) then ()  (* both sides alike, as before *)
    else begin
      let k = (e, p, x) in
      let w0, c0 =
        match Hashtbl.find_opt d k with
        | Some st -> st lsr 2, st land 3
        | None when ri >= 0 -> 0, 2
        | None -> let b = if ws >= 0 then ws lsr 2 else cs lsr 2 in b, b
      in
      let w1 = if ws >= 0 then ws land 3 else w0 and c1 = if cs >= 0 then cs land 3 else c0 in
      if w1 = c1 && ri < 0 then Hashtbl.remove d k
      else begin
        Hashtbl.replace d k ((w1 lsl 2) lor c1);
        match run with
        | Some ro when ri >= 0 && not (bit ro.rt ri) -> set_bit ro.rt ri; ro.nt <- ro.nt + 1
        | _ -> ()
      end
    end
  in
  for i = 0 to w.fn - 1 do
    let e = w.xe.(i) and p = w.xp.(i) and x = w.xw.(i) in
    let j = facts_find c e p x in
    one e p x ~ws:w.xs.(i) ~cs:(if j >= 0 then c.xs.(j) else -1)
  done;
  for j = 0 to c.fn - 1 do
    let e = c.xe.(j) and p = c.xp.(j) and x = c.xw.(j) in
    if facts_find w e p x < 0 then one e p x ~ws:(-1) ~cs:c.xs.(j)
  done

(* the logged batches not yet applied, oldest first, and how many groups they hold *)
let take_log ch =
  Mutex.protect ch.cm (fun () ->
      let l = List.of_seq (Queue.to_seq ch.clog) in
      Queue.clear ch.clog;
      let k = ch.backlog in
      ch.backlog <- 0;
      l, k)

(* the logged batches applied to the change's view at once (Resolve.catch_up); a group that touches a fact the change
   asserts, or a state the new rules refuse, ends the change with Conflict *)
let step ch b (bv : Store.view) (batches : (Group.t list * Store.view) list) =
  match List.rev batches with
  | [] -> bv
  | (_, dv) :: _ ->
    let gs = List.concat_map fst batches in
    List.iter
      (fun (g : Group.t) ->
        Array.iter
          (fun (c : Group.change) ->
            match c.kind with
            | Derived | Underived | Erased -> ()
            | _ when not (Array.exists (fun (o : Group.change) -> o.e = c.e && o.p = c.p) b.own) -> ()
            | _ -> (
              match Store.word dv c.v with
              | Some x when Hashtbl.mem b.own_keys (c.e, c.p, x) ->
                raise (Interfered (Conflict (Printf.sprintf "group %d, written meanwhile, changed [#%d %d %s], which the change writes" g.n c.e c.p (Value.to_string c.v))))
              | _ -> ()))
          g.changes)
      gs;
    let w = fact_states dv (Array.concat (List.map (fun (g : Group.t) -> g.changes) gs)) in
    match Resolve.catch_up ~limit:b.limit ~stop:ch.stop bv dv gs with
    | Error e -> raise (Interfered (of_resolve e))
    | Ok (bv', cs) ->
      track b.diff b.run w (fact_states bv' cs);
      let in_run = match b.run with Some ro -> ro.facts.n - ro.nt | None -> 0 in
      if Hashtbl.length b.diff + in_run > b.limit + Array.length b.own then
        raise (Interfered (Conflict (Printf.sprintf "the change derived more than %d facts with the groups written meanwhile" b.limit)));
      bv'

(* the change's derived facts set apart by the reasoner ([a]), sorted, as the run R on top of [bv]'s runs, under its
   delta (which holds no entry for them): written by a merge of them alone, at level 0, under a name of its own that
   ends in .tmp (an open removes it: Snapshot.clean), not forced. It holds no text: the texts interned since the
   newest run stay the dictionary's (its first text is the dictionary's first, so that a merge that takes R takes
   them from the dictionary, once) *)
let run_of_its_own t (bv : Store.view) (a : Reason.apart) =
  let t0 = Journal.clock () in
  let n = a.an in
  let e = Bigarray.Array1.sub a.ae 0 n and p = Bigarray.Array1.sub a.ap 0 n and w = Bigarray.Array1.sub a.aw 0 n in
  let sorted = a.sorted in
  let order = if sorted then Bulk.i32 0 else Bulk.by_thing e p w n in
  let facts = Bulk.make ~d0:0 ~sorted ~order e p w n ~np:(Schema.count bv.schema) in
  let lo = if Array.length bv.runs = 0 then 0 else bv.runs.(0).hi in
  let file = Filename.concat (sdir t) (Snapshot.name lo bv.group ^ ".change" ^ Snapshot.tmp_suffix) in
  let alone = { bv with delta = Store.empty_delta; dict = { bv.dict with dnext = bv.dict.chunks.c0 } } in
  (* no journal position: R is never opened, nothing replays from it (the writer's, which moves on during the build,
     may be past the change's view) *)
  let none = { Journal.segment = 0; offset = 0; next = 0 } in
  let w = Snapshot.merge ~bulk:facts ~sync:false ~file t.disk (sdir t) t.id alone ~take:0 ~level:0 none in
  let r = w.view.runs.(0) in
  (* its things, a bit each: most facts a step touches are of other things, found so with one bit *)
  let things = Store.tbits () in
  for i = 0 to n - 1 do Store.tbits_add things (Bigarray.Array1.unsafe_get e i) done;
  Histogram.record run_us (Journal.clock () - t0);
  { bv with runs = Array.append [| r |] bv.runs }, { r; file; facts; things; rt = Bytes.make ((n + 7) / 8) '\000'; nt = 0 }

(* the background: the build, then the catch-up until fewer than [change_behind] groups are left *)
let change_run ~wake t ch (w0 : Store.view) =
  let t0 = Journal.clock () in
  let ops, by, why = ch.cops in
  let ended e = Atomic.set ch.out (Some (Ended e)) in
  let made = ref None in
  (match
     let limit = ref 0 in
     let apart = Reason.apart ~min:(if Store.provisionals w0.runs >= max_provisional then max_int else !change_run_min) in
     let reason ~v0 v changes words =
       limit := !Reason.budget_base + (!Reason.budget_per * Array.length changes) + (!Reason.change_per * Store.facts v0);
       Reason.run ~limit:!limit ~stop:ch.stop ~apart ~v0 v changes words
     in
     match Resolve.resolve (Store.fork w0) ~n:(w0.group + 1) ~time:0 ~by ~why ~reason ops with
     | Error e -> ended (of_resolve e)
     | Ok (bv, g, _) ->
       Histogram.record build_us (Journal.clock () - t0);
       let bv, run =
         if apart.an = 0 then bv, None
         else begin
           let bv, ro = run_of_its_own t bv apart in
           made := Some ro;
           bv, Some ro
         end
       in
       let diff : diff = Hashtbl.create (Array.length g.changes + 16) in
       track diff None (facts_create 0) (fact_states bv g.changes);
       let own = Array.of_list (List.filter (fun (c : Group.change) -> c.kind <> Derived && c.kind <> Underived) (Array.to_list g.changes)) in
       let own_keys = Hashtbl.create 8 in
       Array.iter (fun (c : Group.change) -> match Store.word bv c.v with Some x -> Hashtbl.replace own_keys (c.e, c.p, x) () | None -> ()) own;
       let b = ref { bv; diff; own; own_keys; limit = !limit; run } in
       if !change_pause > 0. then Unix.sleepf !change_pause;
       let go = ref true in
       while !go do
         if Atomic.get ch.stop then raise (Interfered Closed);
         let batches, k = take_log ch in
         let tq = Unix.gettimeofday () in
         b := { !b with bv = step ch !b !b.bv batches };
         let dt = Unix.gettimeofday () -. tq in
         (* ready: few groups left, or a pass short enough that the writer's last one stays short *)
         if k < change_behind || dt < change_pass then go := false
       done;
       Histogram.record change_us (Journal.clock () - t0);
       Atomic.set ch.out (Some (Built !b))
   with
   | () -> ()
   | exception e ->
     (* the run of a change that ends here goes with it *)
     Option.iter (fun ro -> Pages.drop ro.r.a.pg; try t.disk.remove ro.file with Disk.Io _ -> ()) !made;
     match e with
     | Interfered e -> ended e
     | Pages.Unreadable m -> ended (Damaged m)
     | Disk.Io m -> ended (Io m)
     | e ->
       prerr_endline ("cepheus: a change of the rules failed: " ^ Printexc.to_string e);
       ended (Invalid ("the change failed: " ^ Printexc.to_string e)));
  wake ()

(* The follow stream (the server's local readers, server/follow.ml): [before b] as the syncer takes the frame of [b],
   before it is written; [after ()] once it is durable and published, before its writers are answered. Both run in
   the syncer, one frame at a time. *)
type follow = { before : batch -> unit; after : unit -> unit }

let no_follow = { before = ignore; after = ignore }

type live = {
  e : t;
  m : Mutex.t;
  c_req : Condition.t;
  mutable queue : control list;  (* newest first *)
  sm : Mutex.t;
  c_sync : Condition.t;
  mutable to_sync : (batch * req array) option;
  mutable syncing : bool;
  mutable joins : (unit -> unit) option;  (* its writer's and syncer's, threads of a writers' domain (Writers.run) *)
  mutable closed : bool;
  mutable merging : merger option;
  mutable retry : int;  (* after a failed merge, the next waits until the delta has this many changes *)
  follow : follow;
  mutable replica : bool;  (* takes its primary's frames (Apply) and no write; a promotion ends it *)
  raft : bool;  (* a member of a Raft cluster: writes and Apply both, each write's frame proposed before it is written *)
  mutable propose : int -> int -> Bytes.t -> (unit, error) result;
      (* Raft: the frame of groups [first, first + count), whole, proposed; Ok once committed, Error if this server
         stopped leading before *)
  mutable rollback : bool;  (* a proposed frame was not committed: the working view goes back to the published one *)
  mutable lineage : int;
      (* Raft: one more each time the working view leaves this writer's own line (a proposed frame not committed and
         taken back, a frame of another leader applied): a change of the rules started on an older lineage is never
         installed, it is answered not_leader *)
  mutable change : change option;  (* the change in the background *)
  mutable waiting : (req * Store.view) list;  (* the changes that wait for it, or for the merge in flight, oldest first *)
  mutable held : req option;  (* the change the writer is starting or installing, in neither of the two: a fault
                                 there still answers it *)
  mutable quiet : int;  (* the working view's group at the last Tidy: the same at the next one, the writer was idle *)
}

let deliver r res =
  Mutex.lock r.rm;
  r.res <- Some res;
  Condition.signal r.rc;
  Mutex.unlock r.rm

let submit l c =
  Mutex.lock l.m;
  if l.closed then (Mutex.unlock l.m; false)
  else begin
    l.queue <- c :: l.queue;
    Condition.signal l.c_req;
    Mutex.unlock l.m;
    true
  end

let wait_idle l =
  Mutex.lock l.sm;
  while l.to_sync <> None || l.syncing do Condition.wait l.c_sync l.sm done;
  Mutex.unlock l.sm

(* What the writer or the syncer did not expect (a bug, memory that ran out) never ends its thread, which would leave
   every program that waits for it, and the ones after, without an answer: the database stops, as after a failed fsync
   (its state may be half made: no more write, the questions go on with the last view published), and says why; an open
   finds every confirmed group in the journal. *)
let broken t who e =
  let m = Printf.sprintf "the %s of %s failed (%s): no more writes until the database is opened again" who t.dir (Printexc.to_string e) in
  prerr_endline ("cepheus: " ^ m);
  match t.stopped with Some e -> e | None -> t.stopped <- Some (Damaged m); Damaged m

(* the hook after a frame is durable: a failure of it takes nothing back from the frame's writers *)
let after (l : live) = try l.follow.after () with e -> ignore (broken l.e "syncer" e)

let force_batch l (b : batch) =
  if l.raft && b.own && b.count > 0 && l.e.stopped = None then
    (* proposed first; written, published and seen by the hooks only once committed (a wide group's meta file
       before its proposal: a member of an older protocol is sent none of it) *)
    match widen_meta l.e b.after; l.propose b.first b.count (Journal.frame_bytes b.body b.first b.count) with
    | Ok () -> l.follow.before b; let r = commit l.e b in after l; r
    | Error e ->
      Mutex.protect l.sm (fun () -> l.rollback <- true);
      Array.map (function Ok _ -> Error e | r -> r) b.results
  else begin
    l.follow.before b;
    let r = commit l.e b in
    after l;
    r
  end

let syncer l () =
  let go = ref true in
  while !go do
    Mutex.lock l.sm;
    while l.to_sync = None && not l.closed do Condition.wait l.c_sync l.sm done;
    match l.to_sync with
    | None -> Mutex.unlock l.sm; go := false
    | Some (b, reqs) ->
      l.to_sync <- None;
      l.syncing <- true;
      Mutex.unlock l.sm;
      let results =
        match force_batch l b with
        | r -> r
        | exception e -> let e = broken l.e "syncer" e in Array.map (function Ok _ -> Error e | r -> r) b.results
      in
      Array.iteri (fun i r -> deliver r results.(i)) reqs;
      Mutex.lock l.sm;
      l.syncing <- false;
      Condition.broadcast l.c_sync;
      Mutex.unlock l.sm
  done

(* Raft: the working view leaves this writer's own line; a change of the rules in the background, which started from
   it or logged its groups, is stopped, and answered not_leader when the writer polls it *)
let break_lineage l =
  l.lineage <- l.lineage + 1;
  Option.iter (fun ch -> Atomic.set ch.stop true) l.change

(* Raft: the working view back to the published one, after a proposed frame that was not committed *)
let roll_back l =
  if l.rollback then begin
    l.e.working <- Atomic.get l.e.published;
    sweep l.e;
    break_lineage l;
    Mutex.protect l.sm (fun () -> l.rollback <- false)
  end

(* Waits for the merger, then switches to the new base when nothing is in flight. *)
let finish_merge l =
  match l.merging with
  | None -> ()
  | Some m ->
    let t0 = Journal.clock () in
    Option.iter (fun join -> join ()) m.dom;
    l.merging <- None;
    wait_idle l;
    let failed () = l.retry <- l.e.working.delta.dn + !compact_min in
    (match Atomic.get m.ready with
     | Some (Done (w, _, _)) when l.rollback ->
       (* it started from groups that were not committed: abandoned (the working view goes back below) *)
       Snapshot.abandon l.e.disk w
     | Some (Done (w, v, applied)) when l.e.stopped = None -> (
       let gs, _ = after_applied m applied in
       match
         let v = List.fold_left Resolve.replay v gs in
         !on_merge l.e.working v;
         install l.e w v
       with
       | () -> l.retry <- 0; Atomic.incr merges; count_merge l.e w m.took
       | exception Disk.Io msg ->
         prerr_endline ("cepheus: a merge could not be installed: " ^ msg);
         Snapshot.abandon l.e.disk w;
         failed ()
       | exception Pages.Unreadable msg ->
         prerr_endline ("cepheus: a merge could not catch up: " ^ msg);
         Snapshot.abandon l.e.disk w;
         failed ())
     | Some (Done (w, _, _)) -> Snapshot.abandon l.e.disk w
     | Some Failed -> failed ()
     | None -> ());
    roll_back l;
    Histogram.record switch_us (Journal.clock () - t0)

(* Raft: nothing in flight, and the working view back if the last proposed frame was not committed (a merge started
   from it abandoned) *)
let settle l =
  wait_idle l;
  if l.rollback then (match l.merging with Some _ -> finish_merge l | None -> roll_back l)

(* The erasures recorded are compacted after the first merge that follows them, or once they waited [erase_within]
   seconds (at a tick): with nothing in flight, no change of the rules in the background, nothing waiting for one. A
   failure leaves them recorded, for the next merge or the next open. The writes go on after it, in the journal's old
   segment when the new one could not be made (a full disk); only a journal whose fsync failed takes no more. *)
let erase_if_due l =
  let t = l.e in
  if t.erasures <> [] && t.stopped = None && l.change = None && l.waiting = [] && (not l.rollback)
     && (Atomic.get t.merged_runs > t.erase_merges || t.disk.now () - t.erase_since >= !erase_within * 1000)
  then begin
    finish_merge l;
    wait_idle l;
    if l.raft then settle l;
    if t.stopped = None && not l.rollback then
      let later m =
        prerr_endline ("cepheus: the erasures could not be compacted, they wait for the next merge: " ^ m);
        t.erase_since <- t.disk.now ();
        t.erase_merges <- Atomic.get t.merged_runs
      in
      match compact_erasures t with
      | () -> ()
      | exception e -> later (reason_of e)
  end

let max_batch = 4096
let max_frame = 8 lsl 20

(* two batches prepared one after the other, as one frame (never a large group's, which has its own) *)
let merge a b =
  if Option.is_some a.pending || Option.is_some b.pending then invalid_arg "Engine.merge: a frame of its own";
  let body = Buffer.create (Buffer.length a.body + Buffer.length b.body) in
  Buffer.add_buffer body a.body;
  Buffer.add_buffer body b.body;
  { results = Array.append a.results b.results; groups = b.groups @ a.groups; rest = b.rest @ a.rest; body; first = a.first;
    count = a.count + b.count; after = b.after; runs = b.runs @ a.runs; pending = None; own = a.own && b.own; change = None }

(* a batch to the syncer: while it forces the previous frame, the next one grows: everything that arrived meanwhile goes
   into one frame and one fsync (group commit), within the frame limit; a change in the background logs its groups *)
let hand l b reqs =
  Array.iter (fun r -> r.handed <- true) reqs;
  Mutex.lock l.sm;
  while
    match l.to_sync with
    | Some (b0, _) ->
      Option.is_some b0.pending || Option.is_some b.pending || b0.runs <> [] || b.runs <> [] || Buffer.length b0.body > max_frame
      || Buffer.length b0.body + Buffer.length b.body > !frame_limit
    | None -> false
  do
    Condition.wait l.c_sync l.sm
  done;
  (match l.to_sync with
   | None -> l.to_sync <- Some (b, reqs)
   | Some (b0, r0) -> l.to_sync <- Some (merge b0 b, Array.append r0 reqs));
  Condition.broadcast l.c_sync;
  Mutex.unlock l.sm;
  match l.change with
  | Some ch when b.count > 0 -> Mutex.protect ch.cm (fun () -> Queue.push (List.rev (whole b), b.after) ch.clog; ch.backlog <- ch.backlog + b.count)
  | _ -> ()

(* after a batch handed: its groups logged for the merge in flight, which is switched to when it is done; or a merge
   started, when the delta is large enough and no change of the rules runs or waits (they would not share their runs) *)
let to_merge l (b : batch) =
  match l.merging with
  | Some m ->
    Mutex.lock m.lm;
    m.log <- whole b @ m.log;
    m.logn <- m.logn + b.count;
    Mutex.unlock m.lm;
    if Atomic.get m.ready <> None then finish_merge l
  | None ->
    if needs_compaction l.e.working && l.e.working.delta.dn > l.retry && l.e.stopped = None && l.change = None && l.waiting = [] then
      l.merging <- Some (start_merge ~wake:(fun () -> ignore (submit l Wake)) l.e l.e.working)

(* The change's install, by the writer: the groups logged since the background was ready, the asserted part again
   against the working view (its Expects; the same as the build's, or Conflict), the frame (the asserted changes in
   their order, then the difference as derived changes), handed to the syncer; the change's view adopted. In a Raft
   cluster, once nothing is in flight (its frame is proposed alone, as every write's), and only on the lineage it
   started from: its view holds no group that was not committed, and every group another leader wrote. *)
let install_change l ch (b : built) =
  let t = l.e in
  let t0 = Journal.clock () in
  if l.raft then settle l;
  match t.stopped with
  | Some e -> drop_run t b; deliver ch.creq (Error e)
  | None when ch.born <> l.lineage -> drop_run t b; deliver ch.creq (Error not_leader)
  | None -> (
    match
      let batches, _ = take_log ch in
      let bv = step ch b b.bv batches in
      let ops, by, why = ch.cops in
      let n = t.working.group + 1 in
      let reason ~v0:_ (v : Store.view) (asserted : Group.change array) _ =
        let same =
          Array.length asserted = Array.length b.own
          && Array.for_all2
               (fun (a : Group.change) (o : Group.change) -> a.e = o.e && a.p = o.p && Value.equal a.v o.v && Group.after a.kind = Group.after o.kind)
               asserted b.own
        in
        if not same then raise (Interfered (Conflict "the facts of the change were written meanwhile"));
        if not (Store.IM.is_empty bv.dict.extra) then raise (Interfered (Conflict "the change met a text the writer had not interned"));
        (* the view adopted: the writer's dictionary (the same numbers), its things marked touched *)
        let tb = v.touched in
        Store.tbits_union tb bv.ftouched;
        let va = { bv with writer = true; dict = v.dict; touched = tb; ftouched = Store.tbits_empty (); schema = bv.schema } in
        (* the frame: each fact of the difference with its kind; the asserted ones first, in the group's order *)
        let kind st : Group.kind =
          match st lsr 2, st land 3 with
          | 0, 1 -> Added | 2, 1 -> Now_asserted | 1, 0 -> Retracted | 1, 2 -> Now_derived | 0, 2 -> Derived | _ -> Underived
        in
        let value p w = match Schema.find va.schema p with Some d -> Store.value va d.typ w | None -> Value.Int w in
        let first =
          List.filter_map
            (fun (o : Group.change) ->
              match Store.word va o.v with
              | Some w -> (match Hashtbl.find_opt b.diff (o.e, o.p, w) with Some st -> Some { o with kind = kind st } | None -> None)
              | None -> None)
            (Array.to_list b.own)
        in
        (* the table's facts whose two states differ (R's that agree stay there, and are none of the frame's) *)
        let differs st = st lsr 2 <> st land 3 in
        let derived st = differs st && st lsr 2 <> 1 && st land 3 <> 1 in
        let nt = Hashtbl.fold (fun _ st n -> if derived st then n + 1 else n) b.diff 0 in
        let nr = match b.run with Some ro -> ro.facts.n - ro.nt | None -> 0 in
        let nd = nt + nr in
        if nd > b.limit then raise (Interfered (Invalid (Printf.sprintf "a change of the rules or the ontology derived more than %d facts" b.limit)));
        let de = Array.make nt 0 and dp = Array.make nt 0 and dw = Array.make nt 0 and ds = Array.make nt 0 in
        let i = ref 0 in
        Hashtbl.iter
          (fun ((e, p, w) as k) st ->
            if derived st then (de.(!i) <- e; dp.(!i) <- p; dw.(!i) <- w; ds.(!i) <- st; incr i)
            else if differs st && not (Hashtbl.mem b.own_keys k) then
              raise (Interfered (Conflict (Printf.sprintf "the change's view differs on an asserted fact [#%d %d]" e p))))
          b.diff;
        (* in the table's order, then R's facts the table lacks, in thing order (below): replay applies states, and the
           order of facts of one group does not matter to it *)
        let frame = Array.init nt (fun j -> { Group.kind = kind ds.(j); e = de.(j); p = dp.(j); v = value dp.(j) dw.(j) }) in
        va, Array.append (Array.of_list first) frame
      in
      match Resolve.resolve t.working ~n ~time:(t.disk.now ()) ~by ~why ~reason ops with
      | Error e -> Error (of_resolve e)
      | Ok (v, g, temps) ->
        let body = Buffer.create 4096 in
        (* the group's records, then R's facts the table lacks, coded from R's columns: a record and a value a fact
           (135 k of them for an axiom over LUBM-10) took the writer 25 ms, made and coded; the watch makes them
           ([rest]), on its own domain *)
        let rest =
          match b.run with
          | Some ro when ro.facts.n > ro.nt ->
            let f = ro.facts and nr = ro.facts.n - ro.nt in
            let row =
              if ro.nt = 0 then Bulk.row f
              else begin
                let kept = Array.make nr 0 and j = ref 0 in
                for r = 0 to f.n - 1 do if not (bit ro.rt r) then (kept.(!j) <- Bulk.row f r; incr j) done;
                Array.get kept
              end
            in
            let find p = Schema.find v.schema p in
            let tags = Hashtbl.create 8 in
            let tag p =
              match Hashtbl.find_opt tags p with
              | Some t -> t
              | None -> let t = match find p with Some d -> Group.tag_of_typ d.typ | None -> 0 in Hashtbl.replace tags p t; t
            in
            (* its columns beside each other: the frame's coding is on the path of every write that waits *)
            Group.encode_parts ~parallel:(fun k f -> Bulk.parallel k f) body g ~n:nr ~thing:(fun j -> Bulk.thing f (row j)) ~prop:(fun j -> Bulk.prop f (row j)) ~tag
              ~word:(fun j -> Bulk.word f (row j)) ~text:(Store.text v);
            let value p w = match find p with Some d -> Store.value v d.typ w | None -> Value.Int w in
            [ n, fun () -> Array.init nr (fun j -> let x = row j in let p = Bulk.prop f x in { Group.kind = Derived; e = Bulk.thing f x; p; v = value p (Bulk.word f x) }) ]
          | _ -> Group.encode body g; []
        in
        if Buffer.length body > !frame_limit then Error (too_large (Buffer.length body))
        else begin
          t.working <- v;
          Option.iter (fun ro -> Mutex.protect t.pm (fun () -> t.provisional <- (ro.r, ro.file) :: t.provisional); Atomic.incr runs_installed) b.run;
          Atomic.incr changes_done;
          hand l { results = [| Ok { group = n; things = temps } |]; groups = [ g ]; rest; body; first = n; count = 1; after = v; runs = [];
                   pending = None; own = true; change = None } [| ch.creq |];
          Ok ()
        end
    with
    | Ok () -> Histogram.record install_us (Journal.clock () - t0)
    | Error e -> drop_run t b; deliver ch.creq (Error e)
    | exception Interfered e -> drop_run t b; deliver ch.creq (Error e)
    | exception Pages.Unreadable m -> drop_run t b; deliver ch.creq (Error (Damaged m)))

(* the change in the background, if it is done: installed or answered; else the next waiting one started, when no
   merge is in flight. A start interns the change's texts into the working view, then forks it. *)
let rec poll_change l =
  match l.change with
  | Some ch -> (
    match Atomic.get ch.out with
    | None -> ()
    | Some o ->
      l.change <- None;
      l.held <- Some ch.creq;
      (* installed, then its domain joined: what it made is the writer's from [out] on (an atomic), and the join waits
         for the domain's end, which the writer need not wait for first *)
      (match o with
       | Built b when ch.born <> l.lineage -> drop_run l.e b; deliver ch.creq (Error not_leader)
       | _ when ch.born <> l.lineage -> deliver ch.creq (Error not_leader)
       | Built b -> install_change l ch b
       | Ended e -> deliver ch.creq (Error e));
      l.held <- None;
      Option.iter (fun join -> join ()) ch.cdom;
      poll_change l)
  | None -> (
    match l.waiting with
    | (r, va) :: rest when l.merging = None ->
      l.waiting <- rest;
      l.held <- Some r;
      if l.e.stopped <> None then (deliver r (Error (Option.get l.e.stopped)); poll_change l)
      else begin
        let ops, _, _ = r.w in
        let texts =
          List.filter_map
            (function Resolve.Add (_, _, x) | Retract (_, _, x) | Expect (_, _, Some x) -> Some x | Expect (_, _, None) | Incr _ | Delete _ | Erase _ -> None)
            ops
          @ Reason.constants va
        in
        match
          List.fold_left (fun v (x : Value.t) -> match x with Text _ | Float _ -> fst (Store.word_intern v x) | _ -> v) l.e.working texts
        with
        (* a page of the dictionary that does not check: this change is refused, as a write that meets one *)
        | exception Pages.Unreadable m -> deliver r (Error (Damaged m)); poll_change l
        | w ->
        l.e.working <- w;
        let ch =
          { creq = r; cops = r.w; stop = Atomic.make false; cm = Mutex.create (); clog = Queue.create (); backlog = 0; out = Atomic.make None;
            cdom = None; born = l.lineage }
        in
        (* in a domain of its own, or past the process's budget a thread of the writer's (Writers.background); a thread
           the system cannot give answers the change, never stops the writer *)
        match Writers.background (fun () -> change_run ~wake:(fun () -> ignore (submit l Wake)) l.e ch w) with
        | join -> ch.cdom <- Some join; l.change <- Some ch; l.held <- None
        | exception e -> deliver r (Error (Busy ("a change of the rules could not start: " ^ Printexc.to_string e))); poll_change l
      end
    | _ -> l.held <- None)

(* waits for the change in the background and installs it (before a large group or a snapshot) *)
let finish_change l =
  match l.change with
  | Some ch -> Option.iter (fun join -> join ()) ch.cdom; ch.cdom <- None; poll_change l
  | None -> ()

let writer l () =
  let go = ref true in
  while !go do
    Mutex.lock l.m;
    while l.queue = [] do Condition.wait l.c_req l.m done;
    let items = List.rev l.queue in
    l.queue <- [];
    Mutex.unlock l.m;
    (* writes up to the first control, in order *)
    let rec split acc = function
      | Write r :: rest when List.length acc < max_batch -> split (r :: acc) rest
      | rest -> List.rev acc, rest
    in
    let rec handle items =
      match items with
      | [] -> ()
      | Write r :: rest when l.replica ->
        deliver r (Error (Busy "this database is a replica: it takes its primary's groups, and no write"));
        handle rest
      | Apply (r, _) :: rest when not (l.replica || l.raft) ->
        deliver r (Error (Busy "this database is not a replica: it takes no frame"));
        handle rest
      | Apply (r, f) :: rest ->
        (* Raft: another leader's frame; a change of the rules started here is not installed (its lineage is gone) *)
        if l.raft then (settle l; break_lineage l);
        (match decode_frame f with
         | Error e -> deliver r (Error e)
         | Ok gs -> (
           (* a large group merges at once with the newest runs: no merge beside it, nothing in flight *)
           if maybe_large gs then (finish_merge l; wait_idle l);
           match prepare_apply l.e f gs with
           | Error e -> deliver r (Error e)
           | Ok b -> hand l b [| r |]; to_merge l b));
        handle rest
      | Write _ :: _ ->
        (* a change in the background that is ready is installed before the batch, not after it: the batch's groups
           would be its last catch-up's (up to 256 groups, 6 to 10 ms of the install, at 256 clients) *)
        poll_change l;
        (* Raft: nothing in flight, so that a frame that is not committed takes back nothing but itself *)
        if l.raft then settle l;
        let ws, rest = split [] items in
        let reqs = Array.of_list ws in
        (* a large group merges at once with the newest runs: no merge may run beside it; and it writes its frame as it
           goes: the frame before it must be durable first *)
        if Array.exists (fun r -> let ops, _, _ = r.w in List.compare_length_with ops !Resolve.large_min >= 0) reqs then begin
          finish_change l;
          finish_merge l;
          wait_idle l
        end;
        let t0 = Journal.clock () in
        let ready () = match l.change with Some ch -> Atomic.get ch.out <> None | None -> false in
        let b = prepare ~release:(fun i -> reqs.(i).w <- ([], 0, "")) ~background:true ~ready l.e (Array.map (fun r -> r.w) reqs) in
        Histogram.record prepare_us (Journal.clock () - t0);
        (* the requests the frame did not take go first in the next one *)
        let taken = Array.length b.results in
        let left = List.filteri (fun i _ -> i >= taken) ws in
        let reqs = Array.sub reqs 0 taken in
        (* a change found at the end of the prefix: it waits its turn for the background path *)
        let left =
          match b.change, left with
          | Some va, r :: left -> l.waiting <- l.waiting @ [ (r, va) ]; left
          | _ -> left
        in
        if Array.length reqs > 0 then hand l b reqs;
        to_merge l b;
        (* a change far behind: the writer waits for it, so that its log and the deltas stay bounded *)
        (match l.change with Some ch when Mutex.protect ch.cm (fun () -> ch.backlog) > change_backlog -> finish_change l | _ -> ());
        poll_change l;
        handle (List.map (fun r -> Write r) left @ rest)
      | Snapshot r :: rest ->
        finish_change l;
        finish_merge l;
        wait_idle l;
        (* a failure nobody expected answers the snapshot, and the writer goes on: the run it was making is not installed,
           or it is, whole (a fault met later, by a compaction's journal segments: the erasures stay recorded) *)
        let done_ =
          match snapshot l.e with
          | r -> r
          | exception e ->
            let m = Printf.sprintf "a snapshot of %s failed: %s" l.e.dir (reason_of e) in
            prerr_endline ("cepheus: " ^ m);
            Error (Damaged m)
        in
        deliver r (Result.map (fun () -> { group = l.e.working.group; things = [] }) done_);
        poll_change l;
        handle rest
      | Wake :: rest ->
        (match l.merging with Some m when Atomic.get m.ready <> None -> finish_merge l | _ -> ());
        poll_change l;
        if l.merging = None then erase_if_due l;
        handle rest
      | Tidy :: rest ->
        (* no group since the last tick: a tier of runs a load left is merged now, in the background, as a merge of
           the delta is (the reads stop paying for each of its runs); after a merge that failed (a full disk), not
           before the delta's next [compact_min] changes, as the delta's merges wait ([retry]) *)
        let g = l.e.working.group in
        if g = l.quiet && l.merging = None && l.change = None && l.waiting = [] && l.e.stopped = None && (not l.rollback)
           && (l.retry = 0 || l.e.working.delta.dn > l.retry) && plan_tier l.e.working <> None
        then l.merging <- Some (start_merge ~wake:(fun () -> ignore (submit l Wake)) ~tier:true l.e l.e.working);
        l.quiet <- g;
        if l.merging = None then erase_if_due l;
        handle rest
      | Stop :: rest ->
        (* a change in the background is cancelled: nothing of it was written *)
        (match l.change with
         | Some ch ->
           Atomic.set ch.stop true;
           Option.iter (fun join -> join ()) ch.cdom;
           (match Atomic.get ch.out with Some (Built b) -> drop_run l.e b | _ -> ());
           deliver ch.creq (Error Closed);
           l.change <- None
         | None -> ());
        List.iter (fun (r, _) -> deliver r (Error Closed)) l.waiting;
        l.waiting <- [];
        finish_merge l;
        wait_idle l;
        List.iter (function Write r | Snapshot r | Apply (r, _) -> deliver r (Error Closed) | Wake | Tidy | Stop -> ()) rest;
        go := false
    in
    match handle items with
    | () -> ()
    | exception e ->
      (* every request the syncer has not is answered; a Stop among them still ends the writer *)
      let e = broken l.e "writer" e in
      let refuse r = if not r.handed then Mutex.protect r.rm (fun () -> if r.res = None then (r.res <- Some (Error e); Condition.signal r.rc)) in
      Option.iter (fun ch -> Atomic.set ch.stop true; refuse ch.creq) l.change;
      l.change <- None;
      Option.iter refuse l.held;
      l.held <- None;
      List.iter (fun (r, _) -> refuse r) l.waiting;
      l.waiting <- [];
      List.iter (function Write r | Snapshot r | Apply (r, _) -> refuse r | Wake | Tidy -> () | Stop -> go := false) items
  done;
  Mutex.lock l.sm;
  l.closed <- true;
  Condition.broadcast l.c_sync;
  Mutex.unlock l.sm

let start ?(follow = no_follow) ?(replica = false) ?(raft = false) e =
  let l =
    { e; m = Mutex.create (); c_req = Condition.create (); queue = []; sm = Mutex.create (); c_sync = Condition.create ();
      to_sync = None; syncing = false; joins = None; closed = false; merging = None; retry = 0; follow; replica; raft;
      propose = (fun _ _ _ -> Error (Busy "no Raft yet")); rollback = false; change = None; waiting = []; held = None; lineage = 0; quiet = -1 }
  in
  (* the writer and the syncer in a writers' domain (Writers.run): they never wait for the runtime lock of the clients *)
  l.joins <- Some (Writers.run [ writer l; syncer l ]);
  l

let call l make =
  let r = request ([], 0, "") in
  let r = make r in
  match r with
  | Write q | Snapshot q | Apply (q, _) ->
    if not (submit l r) then Error Closed
    else begin
      Mutex.lock q.rm;
      while q.res = None do Condition.wait q.rc q.rm done;
      Mutex.unlock q.rm;
      Option.get q.res
    end
  | Wake | Tidy | Stop -> Ok { group = 0; things = [] }

let write l ops by why = call l (fun r -> Write { r with w = (ops, by, why) })

(* a tick of the server's clock (every second): the writer merges a tier of runs if no group came since the last one *)
let tidy l = ignore (submit l Tidy)

(* A replica's promotion: from the next control on, its writer takes writes and refuses frames. Called once every frame
   given is durable (the follower stopped and waited), so that no write resolves on a state the primary's frames
   would still change. *)
let promote l =
  Mutex.lock l.m;
  l.replica <- false;
  Mutex.unlock l.m
let snapshot_live l = call l (fun r -> Snapshot r)

let stop l =
  if submit l Stop then Option.iter (fun join -> join ()) l.joins;
  close l.e

(* ---- Retention: a kind's things kept so many days ----
   [p cepheus/keep days] on each property of a kind (Cepheus.keep): a thing of the kind made (its id given) more than
   [days] days ago is erased with its facts of the kind, by groups of Erase the writer resolves as any (who: 0, why:
   "cepheus: keep KIND"); the compaction that follows takes them off the disk. The things made before a time come
   from the journal's group times (Journal.made_before), as RocksDB's TTL compaction filter (Apache-2.0) drops the
   entries older than their time to live. *)

(* the kinds kept a number of days: the fewest days any of their properties says *)
let retention (v : Store.view) =
  let ix = Schema.index v.schema in
  let out = ref [] in
  Array.iteri
    (fun ki k ->
      let days = ref max_int in
      Array.iter
        (fun p -> Store.iter_values v p Schema.p_keep (fun w -> match Store.value v Value.Tint w with Int d -> days := min !days d | _ -> ()))
        ix.Schema.members.(ki);
      if !days < max_int then out := (k, !days) :: !out)
    ix.kinds;
  List.rev !out

(* ---- The sweep: the facts of the retired properties (a change of the schema, Migrate) retracted, in groups that
   the writer resolves as any (who: 0, why: "cepheus: sweep NAME", which alone retracts them); they stay in the history. A server runs it every
   ten seconds when some retired property holds facts; Cepheus.migrate at the end of its changes. ---- *)
let sweep l =
  let t = l.e in
  match
    Migrate.sweep ~view:(fun () -> Atomic.get t.published) ~write:(fun ~why ops -> match write l ops 0 why with Ok _ -> Ok () | Error e -> Error (to_failure e))
  with
  | Ok n -> Ok n
  | Error f -> Error (of_failure f)
  | exception Journal.Damaged m -> Error (Damaged m)
  | exception Disk.Io m -> Error (Io m)

let expire_batch = 1000

(* the things of each kept kind made before its days, erased; the number erased. A thing a link refuses to lose
   (on_delete refuse) is left, and the others of its batch erased one at a time *)
let expire l =
  let t = l.e in
  let v = Atomic.get t.published in
  let now = t.disk.now () and jdir = Filename.concat t.dir "journal" in
  let ix = Schema.index v.schema in
  let erase k xs =
    match write l (List.map (fun x -> Resolve.Erase (x, k)) xs) 0 ("cepheus: keep " ^ k) with
    | Ok _ -> Ok (List.length xs)
    | Error (Invalid _) ->
      List.fold_left
        (fun acc x ->
          match acc with
          | Error _ -> acc
          | Ok n -> (
            match write l [ Resolve.Erase (x, k) ] 0 ("cepheus: keep " ^ k) with
            | Ok _ -> Ok (n + 1)
            | Error (Invalid _) -> Ok n
            | Error e -> Error e))
        (Ok 0) xs
    | Error e -> Error e
  in
  match
    List.fold_left
      (fun acc (k, days) ->
        match acc with
        | Error _ -> acc
        | Ok n ->
          let bound = Journal.made_before t.disk jdir t.id (now - (days * 86_400_000)) in
          let things = Hashtbl.create 64 in
          let ki = Schema.kind_id ix k in
          if ki >= 0 && bound > Schema.first_thing then
            Array.iter
              (fun p -> Store.iter_holders v p (fun x -> if x >= Schema.first_thing && x < bound then Hashtbl.replace things x ()))
              ix.members.(ki);
          let xs = List.sort compare (Hashtbl.fold (fun x () l -> x :: l) things []) in
          let rec go n xs =
            if xs = [] then Ok n
            else
              let now = List.filteri (fun i _ -> i < expire_batch) xs and rest = List.filteri (fun i _ -> i >= expire_batch) xs in
              match erase k now with Ok m -> go (n + m) rest | Error e -> Error e
          in
          go n xs)
      (Ok 0) (retention v)
  with
  | r -> r
  | exception Journal.Damaged m -> Error (Damaged m)
  | exception Disk.Io m -> Error (Io m)

(* The switch to the wide numbers by a command (cepheus widen DIR), ahead of the need, on a database no process holds:
   its meta file in format 2, forced; its runs of format 12 from its next merge on. A binary from before the wide
   numbers refuses it from then on, at its first read. [Ok false]: it was wide already. *)
let widen_dir (disk : Disk.t) dir =
  let lock = Filename.concat dir "lock" in
  if not (disk.exists (Filename.concat dir "cepheus")) then Error (Invalid (dir ^ " holds no Cepheus database"))
  else if not (disk.lock lock) then Error (Busy (dir ^ " is open in another process"))
  else
    Fun.protect ~finally:(fun () -> disk.unlock lock) (fun () ->
        match read_meta_wide disk dir with
        | _, true -> Ok false
        | id, false -> write_meta disk dir id ~wide:true; Ok true
        | exception Journal.Damaged m -> Error (Damaged m)
        | exception Too_new m -> Error (Invalid m)
        | exception Disk.Io m -> Error (Io m))

(* For the tests: the database's next thing number, as if that many things had been made (a database pushed near
   2^31 without making two billion things). The writer's next group takes it, its frame keeps it (Group.first_new:
   a replay takes the largest). Only while no write is under way. *)
let jump_next (l : live) n =
  let t = l.e in
  if n > t.working.next_e then begin
    t.working <- { t.working with next_e = n };
    Atomic.set t.published { (Atomic.get t.published) with next_e = n }
  end
