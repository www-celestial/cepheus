(* A base's bytes, in pages of 16 KiB, and the cache that keeps some of them in memory.

   A base is a table of frames, one a page (the page's bytes, or [absent]), and a table [hot] of the pages that can be
   read with no word to the policy. A read of a hot page is one array read and one comparison, with no lock, from any
   domain. Otherwise the read counts one for the policy and makes the page hot, or, for a page not in memory, takes
   the cache's lock, makes room, reads the page from its file, checks its CRC-32C (a damaged page is never served,
   G7) and publishes it. A frame is never reused in place: an evicted page leaves the tables, and the GC frees its
   bytes once no reader holds them, so a reader that raced with the eviction still reads the right bytes.

   Policy: S3-FIFO (Yang, Zhang, Qiu, Yue, Vinayak, "FIFO queues are all you need for cache eviction", SOSP 2023),
   checked on recorded traces against LRU, CLOCK, 2Q, ARC, SIEVE, W-TinyLFU and Belady's optimum (docs/book/theory.md in git history):
   a page enters a small FIFO (a tenth of the room) and goes to the main FIFO only if it was read again meanwhile, so
   a scan does not push out the pages read again and again; in the main FIFO a page read since the policy last looked
   at it is kept (its 2-bit counter lowered), as a CLOCK keeps a page whose bit is set. A ghost FIFO remembers the
   pages lately pushed out of the small one: a page that comes back soon goes straight to the main FIFO.

   The FIFOs hold a base's tables, never the base: a run's file is closed by a finaliser on its base (Snapshot), once
   no view holds it, and the GC frees its tables once no FIFO does. A base replaced by a merge leaves the FIFOs at once
   ([drop]); a page an older view reads of it afterwards enters them again and leaves as any other. *)

let bits = 14
let size = 1 lsl bits
let mask = size - 1

exception Unreadable of string
(* a page that does not check, or that the disk could not read *)

(* what the cache's FIFOs hold of a base: the arrays of its [frames], [hot] and [freq], and its [id] *)
type tables = { tid : int; tframes : Bytes.t array; thot : Bytes.t array; tfreq : Bytes.t }

type t = {
  id : int;  (* the cache's name for this base, in the ghost FIFO *)
  frames : Bytes.t array;  (* the resident pages *)
  hot : Bytes.t array;  (* the resident pages read since the policy last looked at them: a read needs nothing more *)
  freq : Bytes.t;  (* a page's reads counted for the policy, 0 to 3 *)
  len : int;  (* bytes *)
  load : (int -> Bytes.t) option;  (* reads and checks page k; None: every page is resident for good *)
  tables : tables;  (* the same arrays *)
}

(* a constant, so that the test of a frame needs no load: no page is empty *)
let absent = Bytes.unsafe_of_string ""
let ids = Atomic.make 0
let pages len = (len + size - 1) / size

let make id n len load =
  let frames = Array.make n absent and hot = Array.make n absent and freq = Bytes.make n '\000' in
  { id; frames; hot; freq; len; load; tables = { tid = id; tframes = frames; thot = hot; tfreq = freq } }

(* ---- the cache ---- *)

type entry = { b : tables; k : int }

(* a FIFO of entries or keys, in a growing ring *)
module Ring = struct
  type 'a r = { mutable a : 'a array; mutable head : int; mutable n : int; dummy : 'a }

  let make dummy = { a = Array.make 16 dummy; head = 0; n = 0; dummy }

  let push r x =
    if r.n = Array.length r.a then begin
      let a = Array.make (2 * r.n) r.dummy in
      for i = 0 to r.n - 1 do a.(i) <- r.a.((r.head + i) mod r.n) done;
      r.a <- a;
      r.head <- 0
    end;
    r.a.((r.head + r.n) mod Array.length r.a) <- x;
    r.n <- r.n + 1

  (* the entries for which [keep] holds, in their order: moved down in place, the slots freed left empty *)
  let filter r keep =
    let len = Array.length r.a and j = ref 0 in
    for i = 0 to r.n - 1 do
      let x = r.a.((r.head + i) mod len) in
      if keep x then begin
        r.a.((r.head + !j) mod len) <- x;
        incr j
      end
    done;
    for i = !j to r.n - 1 do r.a.((r.head + i) mod len) <- r.dummy done;
    r.n <- !j

  let pop r =
    let x = r.a.(r.head) in
    r.a.(r.head) <- r.dummy;
    r.head <- (r.head + 1) mod Array.length r.a;
    r.n <- r.n - 1;
    x
end

let none = { b = { tid = -1; tframes = [||]; thot = [||]; tfreq = Bytes.empty }; k = 0 }
let lock = Mutex.create ()
(* The cache's room in pages: [set_capacity], or by default 1 GiB or an eighth of the memory the process may use when
   that is less ([default_capacity]), decided at the first page that needs room, not at start-up (-1 until then). *)
let capacity = ref (-1)
let small = Ring.make none
let main = Ring.make none
let ghost = Ring.make (-1)
let ghosts : (int, int) Hashtbl.t = Hashtbl.create 1024 (* key -> times in the ghost FIFO *)
let resident = ref 0
let misses = Atomic.make 0 (* pages read from disk: for cepheus status, the tests and benchmarks *)

(* reads of a page in memory that the policy counts (not hot: the first read since the policy last looked at it),
   for cepheus status; the reads of a hot page are counted nowhere: one array read and one comparison each *)
let hits = Atomic.make 0
let evicted = ref 0 (* pages out since the last full collection *)

let key e = (e.b.tid lsl 32) lor e.k
let freq e = Char.code (Bytes.unsafe_get e.b.tfreq e.k)

let set_capacity bytes = capacity := max 16 (bytes / size)

(* The whole of a small file of /proc or /sys (at most 64 KiB), read 1 KiB at a time into a buffer of its size: a
   channel takes 64 KiB of buffer for each file, and In_channel.input_all as much again (its first room for a file
   whose size /proc does not say), which the process then keeps resident: 272 KB more for the 7 files read in a
   systemd scope, 1 % of a reader's memory. *)
let read_file f =
  match Unix.openfile f [ O_RDONLY; O_CLOEXEC ] 0 with
  | exception Unix.Unix_error _ -> None
  | fd ->
    Fun.protect
      ~finally:(fun () -> Unix.close fd)
      (fun () ->
        let chunk = Bytes.create 1024 and out = Buffer.create 128 in
        let rec go () =
          match Unix.read fd chunk 0 1024 with
          | 0 -> Some (Buffer.contents out)
          | n -> Buffer.add_subbytes out chunk 0 n; if Buffer.length out < 65536 then go () else Some (Buffer.contents out)
          | exception Unix.Unix_error (EINTR, _, _) -> go ()
          | exception Unix.Unix_error _ -> None
        in
        go ())

let read_int f = Option.bind (read_file f) (fun s -> int_of_string_opt (String.trim s))

(* the number of a line of /proc/meminfo that starts with [key] ("MemTotal:      11674672 kB"), read by hand: Scanf
   would add its module to every program (679 frame descriptors, which the runtime hashes at start-up) *)
let kb_of l key =
  let n = String.length key and len = String.length l in
  if len <= n || String.sub l 0 n <> key then None
  else begin
    let i = ref n and v = ref 0 and any = ref false in
    while !i < len && l.[!i] = ' ' do incr i done;
    while !i < len && l.[!i] >= '0' && l.[!i] <= '9' do
      v := (!v * 10) + Char.code l.[!i] - 48;
      any := true;
      incr i
    done;
    if !any then Some !v else None
  end

(* The bytes of memory the process may use: the smallest limit of its control groups (cgroup v2: memory.max of its group
   and of each group above it; v1: memory.limit_in_bytes of its memory group) and the machine's memory (MemTotal);
   max_int where none of them can be read (a system without /proc). *)
let memory_limit () =
  let lim = ref max_int in
  let take n = if n > 0 then lim := min !lim n in
  (match read_file "/proc/self/cgroup" with
   | None -> ()
   | Some s ->
     List.iter
       (fun l ->
         match String.split_on_char ':' l with
         | [ "0"; ""; path ] ->
           let rec up p =
             Option.iter take (read_int ("/sys/fs/cgroup" ^ p ^ "/memory.max"));
             if p <> "/" && p <> "" && p <> "." then up (Filename.dirname p)
           in
           up path
         | [ _; ctrls; path ] when List.mem "memory" (String.split_on_char ',' ctrls) ->
           Option.iter take (read_int ("/sys/fs/cgroup/memory" ^ path ^ "/memory.limit_in_bytes"))
         | _ -> ())
       (String.split_on_char '\n' s));
  (match read_file "/proc/meminfo" with
   | None -> ()
   | Some s -> List.iter (fun l -> Option.iter (fun kb -> take (kb * 1024)) (kb_of l "MemTotal:")) (String.split_on_char '\n' s));
  !lim

(* The default room: 1 GiB, or an eighth of [memory_limit ()] when that is less (at least 16 pages). The pages live in
   the OCaml heap, where the collector lets garbage reach 1.2 times the live data before a cycle frees it
   (space_overhead 120), and evicted pages wait for a full collection (a quarter of the cache): a cache of C holds up
   to about 2.75 C at worst, so an eighth leaves the process two thirds of its limit for the rest (merges, changes,
   questions). A database of 2 million passages loaded in a 3 GB container passed its limit with a cache of 1 GiB. *)
let default_capacity () = max 16 (min (1 lsl 30) (memory_limit () / 8) / size)

let[@inline never] decide () = if !capacity < 0 then capacity := default_capacity ()
let[@inline] cap () = if !capacity < 0 then decide (); !capacity

(* for cepheus status: the room in pages, and the pages in memory now (read without the lock: a moment's count) *)
let room_pages () = cap ()
let resident_pages () = !resident

let forget_ghost g =
  match Hashtbl.find_opt ghosts g with
  | Some 1 -> Hashtbl.remove ghosts g
  | Some c -> Hashtbl.replace ghosts g (c - 1)
  | None -> ()

(* frames first, then hot: see touch *)
let evict e =
  e.b.tframes.(e.k) <- absent;
  e.b.thot.(e.k) <- absent;
  decr resident;
  incr evicted

(* The counters. A page in the hot table is read with no word to the policy; it leaves the table each time the policy
   looks at it (lowers its counter, or moves it), and the next read of it counts one and puts it back: so a counter
   counts the periods between two looks of the policy in which the page was read, as a CLOCK bit does (Corbato 1968),
   with S3-FIFO's 2 bits. A page just read from the disk is hot for the read that needed it, and leaves the table at
   the next miss, so that only a later read counts. *)
let set_freq e f =
  e.b.thot.(e.k) <- absent;
  Bytes.unsafe_set e.b.tfreq e.k (Char.unsafe_chr f)

let fresh = ref none

(* one page out, under the lock *)
let rec make_room () =
  if small.n > 0 && (small.n >= cap () / 10 || main.n = 0) then begin
    let e = Ring.pop small in
    if e.b.tframes.(e.k) == absent then make_room ()
    else if freq e > 0 then begin
      (* read again while in the small FIFO: to the main one *)
      set_freq e 0;
      Ring.push main e;
      make_room ()
    end
    else begin
      evict e;
      let g = key e in
      Ring.push ghost g;
      Hashtbl.replace ghosts g (1 + Option.value (Hashtbl.find_opt ghosts g) ~default:0);
      if ghost.n > cap () then forget_ghost (Ring.pop ghost)
    end
  end
  else if main.n > 0 then begin
    let e = Ring.pop main in
    if e.b.tframes.(e.k) == absent then make_room ()
    else
      let f = freq e in
      if f > 0 then begin
        set_freq e (f - 1);
        Ring.push main e;
        make_room ()
      end
      else evict e
  end

(* A base the database no longer uses (replaced by a merge): its pages leave the cache now rather than when the policy
   gets to them, so that two bases are never held for one, and its entries leave the FIFOs, which would hold its
   tables until the cache is full (one pass over them, as long as the cache's room in pages, at each merge). A view
   that still reads it reads its pages again from the file. Nothing for a base built in memory (the GC frees it with
   its last view). *)
let drop b =
  if b.load <> None then begin
    Mutex.lock lock;
    let tb = b.tables in
    Array.iteri (fun k f -> if f != absent then evict { b = tb; k }) b.frames;
    let other e = e.b != tb in
    Ring.filter small other;
    Ring.filter main other;
    if !fresh.b == tb then fresh := none;
    Mutex.unlock lock
  end

(* trace mode, for the policy study: every read of a page of a cached base is recorded, as a key *)
let tracing = ref false
let trace = ref (Array.make 0 0)
let traced = ref 0

let record b k =
  let g = (b.id lsl 32) lor k in
  if !traced = 0 || Array.unsafe_get !trace (!traced - 1) <> g then begin
    if !traced = Array.length !trace then begin
      let a = Array.make (max 1024 (2 * !traced)) 0 in
      Array.blit !trace 0 a 0 !traced;
      trace := a
    end;
    Array.unsafe_set !trace !traced g;
    incr traced
  end

(* under the lock: room for one more page *)
let room () =
  while !resident >= cap () && (small.n > 0 || main.n > 0) do make_room () done;
  (* the bytes of evicted pages go back to the system only when a collection finds them: one full collection after
     each quarter of the cache evicted keeps the pages in memory under 1.25 times the cache (and at least 256 pages,
     4 MB, for a tiny cache, where a full collection every few pages costs more than the pages) *)
  if !evicted >= max 256 (cap () / 4) then begin
    evicted := 0;
    Gc.full_major ()
  end

(* under the lock: page k of b, resident now, enters the policy's FIFOs with a count of 0 *)
let enter b k f =
  b.frames.(k) <- f;
  Bytes.unsafe_set b.freq k '\000';
  incr resident;
  let e = { b = b.tables; k } in
  if Hashtbl.mem ghosts (key e) then Ring.push main e else Ring.push small e;
  e

let fill b k load =
  Mutex.lock lock;
  match
    if b.frames.(k) != absent then b.frames.(k)
    else begin
      room ();
      let f = load k in
      Atomic.incr misses;
      let e = enter b k f in
      (* the page read before this one leaves the hot table: its next read will count *)
      let p = !fresh in
      if p.b.tid >= 0 && freq p = 0 then p.b.thot.(p.k) <- absent;
      fresh := e;
      if not !tracing then b.hot.(k) <- f;
      f
    end
  with
  | f -> Mutex.unlock lock; f
  | exception ex -> Mutex.unlock lock; raise ex

(* A page a merge has just written (and checked by its CRC) enters the cache cold: in the small FIFO, not hot, so that
   the policy keeps it only if it is read before the FIFO reaches it (a merge's output is a scan). Counted as resident
   like every page: a merge holds no more than the cache. *)
let admit b k f =
  Mutex.lock lock;
  match if b.frames.(k) == absent then (room (); ignore (enter b k f)) with
  | () -> Mutex.unlock lock
  | exception ex -> Mutex.unlock lock; raise ex

(* the slow path of a read of a page that is not hot: one read counted and the page hot again, or a miss *)
let[@inline never] touch b k =
  if !tracing then record b k;
  let f = b.frames.(k) in
  if f != absent then begin
    Atomic.incr hits;
    if not !tracing then begin
      let c = Char.code (Bytes.unsafe_get b.freq k) in
      if c < 3 then Bytes.unsafe_set b.freq k (Char.unsafe_chr (c + 1));
      b.hot.(k) <- f;
      (* evicted meanwhile by another domain: not hot after all (its bytes stay right for whoever holds them) *)
      if b.frames.(k) != f then b.hot.(k) <- absent
    end;
    f
  end
  else
    match b.load with
    | Some load -> fill b k load
    | None -> invalid_arg "Pages: a page of a base built in memory is missing"

(* In trace mode no page is hot but for the lookup under way (Store's lookups that read again from their start
   after a miss): each lookup records each page it reads once, and the page leaves the table when it ends. One
   domain only. *)
let warm = ref []

let fault b k =
  let f = touch b k in
  if !tracing then begin
    b.hot.(k) <- f;
    warm := (b, k) :: !warm
  end

let cool () =
  List.iter (fun (b, k) -> b.hot.(k) <- absent) !warm;
  warm := []

let[@inline] frame b o =
  let k = o lsr bits in
  let f = Array.get b.hot k in
  if f != absent then f else touch b k

external get64u : Bytes.t -> int -> int64 = "%caml_bytes_get64u"
external get32u : Bytes.t -> int -> int32 = "%caml_bytes_get32u"
external get16u : Bytes.t -> int -> int = "%caml_bytes_get16u"

(* reads of 2, 4 and 8 bytes are aligned to their size (every section starts at a multiple of 8), so none crosses a
   page *)
let[@inline] get64 b o = Int64.to_int (get64u (frame b o) (o land mask))
let[@inline] get32 b o = Int32.to_int (get32u (frame b o) (o land mask)) land 0xFFFFFFFF
let[@inline] get16 b o = get16u (frame b o) (o land mask)
let[@inline] get8 b o = Char.code (Bytes.unsafe_get (frame b o) (o land mask))

(* ---- a part with no page (Store.nothing) ---- *)

let empty = make (-1) 0 0 None

(* ---- runs read from a file through the cache (every run) ---- *)

let on_file len load = make (Atomic.fetch_and_add ids 1) (pages len) len (Some load)

(* page k as it is (from the cache or the disk), for writing a base out *)
let page b k = frame b (k lsl bits)
let count b = Array.length b.frames
