(* The search sections of a new run (run format 11; the layout is Sread's, "the runs' search sections"), made
   before the run is laid out, so that each section's room is its exact size: the bytes go to a spool (a buffer, a
   file of the database's directory past 16 MiB), then into the run as the merge writes its other sections.

   For each searchable property p of the schema, one of three ways:
   - copy: every run the merge takes holds p's entries (in p's language, at this analyzer's version). Their entries,
     the delta's and those of a large group's documents are merged, term after term and thing after thing, as the
     facts are: a key (term, thing) takes its state at the end from the newest place that holds it (an addition its
     payload, a retraction none), its state below the merged runs from the oldest (a retraction its payload, an
     addition none: it was absent below); when the two differ, part t gets the state below and part a the state at
     the end. The lists are copied (decoded, merged, coded again), never analysed again: Lucene merges its segments
     so (Lucene's documentation, "Index File Formats"). One segment a part.
   - rebuild: a bottom merge (it takes every run) where some run lacks p's entries (written before p was searchable,
     or by another version of the analyzer): every document of p in the new state is analysed from its texts, in
     thing order, and inverted in memory by chunks of [chunk_bytes] bytes of text, a segment each (the single-pass
     in-memory inversion of Zobel and Moffat, "Inverted files for text search engines", ACM Computing Surveys 2006,
     section 5): memory bounded whatever the corpus.
   - none: a merge that takes a run without p's entries and is no bottom merge: the new run holds none of p either
     (a view reads p's entries only when every run holds them: Sread.search_ready); the next bottom merge rebuilds.
   A large group's documents (things with no value of p before it: Resolve.resolve_large leaves the others to the
   ordinary way) are analysed here on up to [Bulk.domains] domains. *)

(* the bytes of text a rebuild or a lone large group inverts in memory at once, a segment each: its lists take about
   30 times the text while they are made (4 MiB: about 120 MB) *)
let chunk_bytes = ref (4 lsl 20)

(* CEPHEUS_SEARCH_TRACE set: each build's phases and their times on stderr (the benchmarks' breakdown) *)
let trace = Sys.getenv_opt "CEPHEUS_SEARCH_TRACE" <> None
let clock () = Unix.gettimeofday ()
let say fmt = Printf.ksprintf (fun m -> if trace then prerr_endline ("search build: " ^ m)) fmt

(* ---- a spool: bytes appended, held in memory, spilled to a file past [spill] bytes ---- *)

let spill = ref (16 lsl 20)

type spool = { disk : Disk.t; path : string; mutable fd : Disk.fd option; buf : Buffer.t; mutable flushed : int }

let spool disk path = { disk; path; fd = None; buf = Buffer.create 4096; flushed = 0 }
let length sp = sp.flushed + Buffer.length sp.buf

let flush_spool sp =
  let n = Buffer.length sp.buf in
  if n > 0 then begin
    let fd = match sp.fd with Some fd -> fd | None -> let fd = sp.disk.Disk.openf sp.path true in sp.disk.truncate fd 0; sp.fd <- Some fd; fd in
    sp.disk.pwrite fd sp.flushed (Buffer.to_bytes sp.buf) 0 n;
    sp.flushed <- sp.flushed + n;
    Buffer.clear sp.buf
  end

let add_buffer sp (b : Buffer.t) = Buffer.add_buffer sp.buf b; if Buffer.length sp.buf >= !spill then flush_spool sp
let add_string sp s = Buffer.add_string sp.buf s; if Buffer.length sp.buf >= !spill then flush_spool sp
let add_u64 sp x = Buffer.add_int64_le sp.buf (Int64.of_int x)
let pad8 sp = while length sp land 7 <> 0 do Buffer.add_char sp.buf '\000' done

(* every byte, in order, by pieces: f bytes off len *)
let iter_spool sp (f : Bytes.t -> int -> int -> unit) =
  (match sp.fd with
   | Some fd ->
     let piece = 1 lsl 20 in
     let b = Bytes.create piece in
     let at = ref 0 in
     while !at < sp.flushed do
       let n = min piece (sp.flushed - !at) in
       sp.disk.pread fd !at b 0 n;
       f b 0 n;
       at := !at + n
     done
   | None -> ());
  let n = Buffer.length sp.buf in
  if n > 0 then f (Buffer.to_bytes sp.buf) 0 n

let close_spool sp =
  match sp.fd with
  | Some fd -> sp.fd <- None; (try sp.disk.close fd with Disk.Io _ -> ()); (try sp.disk.remove sp.path with Disk.Io _ -> ())
  | None -> ()

(* ---- a segment, written into a part's body ---- *)

type seginfo = { terms : int; tblocks : int; tdir : int; lo : int; hi : int }

type segw = {
  body : spool;
  recs : Buffer.t;
  lists : Buffer.t;
  mutable bc : int;
  mutable prev : string;
  mutable nterms : int;
  mutable blocks : int list;  (* the term blocks' bytes, newest first *)
  mutable lo : int;
  mutable hi : int;
}

let segw body = { body; recs = Buffer.create 4096; lists = Buffer.create 65536; bc = 0; prev = ""; nterms = 0; blocks = []; lo = max_int; hi = min_int }

let shared a b = let n = min (String.length a) (String.length b) in let i = ref 0 in while !i < n && a.[!i] = b.[!i] do incr i done; !i

let code (buf : Buffer.t) prev s =
  let k = shared prev s in
  Codec.put_varint buf k;
  Codec.put_varint buf (String.length s - k);
  Buffer.add_substring buf s k (String.length s - k)

let flush_block w =
  if w.bc > 0 then begin
    w.blocks <- length w.body :: w.blocks;
    let h = Buffer.create 16 in
    Codec.put_varint h w.bc;
    Codec.put_varint h (Buffer.length w.recs);
    add_buffer w.body h;
    add_buffer w.body w.recs;
    add_buffer w.body w.lists;
    Buffer.clear w.recs;
    Buffer.clear w.lists;
    w.bc <- 0;
    w.prev <- ""
  end

(* a term's list (its coded bytes in [l]) of n entries, [sum] its sum, [lo] [hi] its least and greatest thing *)
let seg_raw w t ~n ~sum ~lo ~hi (l : Bytes.t) len =
  if n > 0 then begin
    code w.recs w.prev t;
    Codec.put_varint w.recs n;
    Codec.put_varint w.recs sum;
    Codec.put_varint w.recs len;
    Buffer.add_subbytes w.lists l 0 len;
    w.prev <- t;
    w.bc <- w.bc + 1;
    w.nterms <- w.nterms + 1;
    if lo < w.lo then w.lo <- lo;
    if hi > w.hi then w.hi <- hi;
    if w.bc = Sread.term_block then flush_block w
  end

let seg_term w t ~n ~sum ~lo ~hi (l : Buffer.t) =
  if n > 0 then begin
    code w.recs w.prev t;
    Codec.put_varint w.recs n;
    Codec.put_varint w.recs sum;
    Codec.put_varint w.recs (Buffer.length l);
    Buffer.add_buffer w.lists l;
    w.prev <- t;
    w.bc <- w.bc + 1;
    w.nterms <- w.nterms + 1;
    if lo < w.lo then w.lo <- lo;
    if hi > w.hi then w.hi <- hi;
    if w.bc = Sread.term_block then flush_block w
  end

(* the segment's end: its blocks' directory *)
let seg_finish w =
  flush_block w;
  pad8 w.body;
  let tdir = length w.body in
  List.iter (add_u64 w.body) (List.rev w.blocks);
  { terms = w.nterms; tblocks = List.length w.blocks; tdir; lo = (if w.lo = max_int then 0 else w.lo); hi = (if w.hi = min_int then 0 else w.hi) }

(* ---- entries of one term, as arrays ---- *)

type ents = { n : int; things : int array; tf : int array; dl : int array; pstart : int array; pos : int array }

let no_ents = { n = 0; things = [||]; tf = [||]; dl = [||]; pstart = [| 0 |]; pos = [||] }

let of_plist (l : Postings.plist) = Postings.positions l; { n = l.n; things = l.things; tf = l.tf; dl = l.dl; pstart = l.pstart; pos = l.pos }

(* a growable output of entries *)
type eout = { mutable on : int; mutable oe : int array; mutable otf : int array; mutable odl : int array; mutable ops : int array; mutable opn : int; mutable opos : int array; mutable osum : int }

let eout () = { on = 0; oe = Array.make 16 0; otf = Array.make 16 0; odl = Array.make 16 0; ops = Array.make 17 0; opn = 0; opos = Array.make 16 0; osum = 0 }

let grow a n = if n <= Array.length a then a else (let b = Array.make (max n (2 * Array.length a)) 0 in Array.blit a 0 b 0 (Array.length a); b)

(* a small one, for an inversion's many terms, most of them rare (Zipf's law): its arrays grow when they fill; a
   word's holds things alone *)
let eout_small () = { on = 0; oe = Array.make 2 0; otf = Array.make 2 0; odl = Array.make 2 0; ops = Array.make 3 0; opn = 0; opos = Array.make 2 0; osum = 0 }
let empty_ints : int array = [||]
let eout_word () = { on = 0; oe = Array.make 2 0; otf = empty_ints; odl = empty_ints; ops = empty_ints; opn = 0; opos = empty_ints; osum = 0 }

(* a word's entry: its thing *)
let add_thing o e =
  if o.on = Array.length o.oe then o.oe <- grow o.oe (o.on + 1);
  Array.unsafe_set o.oe o.on e;
  o.on <- o.on + 1


let push o ~norm e tf dl (pos : int array) at =
  let i = o.on in
  o.oe <- grow o.oe (i + 1);
  o.otf <- grow o.otf (i + 1);
  o.odl <- grow o.odl (i + 1);
  o.ops <- grow o.ops (i + 2);
  o.oe.(i) <- e;
  o.otf.(i) <- tf;
  o.odl.(i) <- dl;
  o.opos <- grow o.opos (o.opn + tf);
  Array.blit pos at o.opos o.opn tf;
  o.opn <- o.opn + tf;
  o.ops.(i + 1) <- o.opn;
  o.on <- i + 1;
  o.osum <- o.osum + if norm then dl else tf

let clear o = o.on <- 0; o.opn <- 0; o.osum <- 0

let encode ?(word = false) o (b : Buffer.t) =
  Buffer.clear b;
  Postings.encode_list ~word b o.on ~thing:(Array.get o.oe) ~tf:(Array.get o.otf) ~dl:(Array.get o.odl)
    ~pos:(fun i j -> o.opos.(o.ops.(i) + j))

(* ---- the sources of a copy: term cursors, newest first ---- *)

(* kind: 0 a large group's documents (additions), 1 the delta, 2 a run's additions, 3 a run's retractions; rank:
   the order of age, newest first; segments of one part share a rank (they hold different things) *)
type src = {
  kind : int;
  rank : int;
  mutable cur : string option;  (* the term under the cursor *)
  next : unit -> string option;  (* the next term *)
  ents : unit -> ents;  (* the current term's entries (for the delta: in the view, tf -1 for a hidden one) *)
  runs_ents : unit -> ents;  (* the delta's entries in the runs (tf -1: none there) *)
  raw : unit -> (Bytes.t * int * int) option;  (* a run's: the current term's list as coded, its n and its sum *)
  count : unit -> int;  (* the current term's entries (the delta's: its things with a change) *)
  slo : int;  (* a run segment's least and greatest thing (0 and max_int otherwise) *)
  shi : int;
}

(* a run part's segment j of entry k *)
let seg_src (b : Store.base) k j ~kind ~rank =
  let body = Sread.sr_body b in
  let nb = Sread.sr_seg b k j 1 and dir = body + Sread.sr_seg b k j 2 in
  let q = ref 0 and blk = ref { Sread.strs = [||]; nums = [||]; lists = 0 } and i = ref (-1) and off = ref 0 in
  let rec next () =
    if !i + 1 < Array.length !blk.strs then begin
      if !i >= 0 then off := !off + !blk.nums.((3 * !i) + 2);
      incr i;
      Some !blk.strs.(!i)
    end
    else if !q < nb then begin
      blk := Sread.decode_block b (body + Store.ci64 b (dir + (8 * !q))) ~fields:true;
      incr q;
      i := -1;
      off := !blk.lists;
      next ()
    end
    else None
  in
  let ents () =
    let len = !blk.nums.((3 * !i) + 2) in
    of_plist (Postings.decode_list ~word:(Postings.is_word !blk.strs.(!i)) ~things:b.ne (Sread.read_bytes b !off len) 0 len)
  in
  let raw () = let len = !blk.nums.((3 * !i) + 2) in Some (Sread.read_bytes b !off len, !blk.nums.(3 * !i), !blk.nums.((3 * !i) + 1)) in
  let count () = !blk.nums.(3 * !i) in
  let s = { kind; rank; cur = None; next; ents; runs_ents = (fun () -> no_ents); raw; count; slo = Sread.sr_seg b k j 3; shi = Sread.sr_seg b k j 4 } in
  s.cur <- next ();
  s

(* the delta's entries of one property *)
let delta_src (pd : Postings.dprop) ~rank =
  let seq = ref (Postings.SMap.to_seq pd.terms) and cur_t = ref None in
  let next () = match !seq () with Seq.Cons ((t, dt), rest) -> seq := rest; cur_t := Some (t, dt); Some t | Seq.Nil -> cur_t := None; None in
  let side view () =
    match !cur_t with
    | None -> no_ents
    | Some (t, (dt : Postings.dterm)) ->
      let n = Postings.IMap.cardinal dt.fe in
      let things = Array.make n 0 and tf = Array.make n 0 and dl = Array.make n 0 and ps = Array.make (n + 1) 0 in
      let pays = Array.make n "" in
      let i = ref 0 in
      Postings.IMap.iter
        (fun e (x : Postings.ent) ->
          let p = if view then x.vp else x.rp in
          things.(!i) <- e;
          pays.(!i) <- p;
          (if p = "" then tf.(!i) <- -1 else (let a, b = Postings.counts t p in tf.(!i) <- a; dl.(!i) <- b));
          ps.(!i + 1) <- ps.(!i) + max 0 tf.(!i);
          incr i)
        dt.fe;
      let pos = Array.make ps.(n) 0 in
      Array.iteri (fun j p -> if tf.(j) > 0 then ignore (Postings.positions_into p pos ps.(j))) pays;
      { n; things; tf; dl; pstart = ps; pos }
  in
  let count () = match !cur_t with Some (_, (dt : Postings.dterm)) -> Postings.IMap.cardinal dt.fe | None -> 0 in
  let s = { kind = 1; rank; cur = None; next; ents = side true; runs_ents = side false; raw = (fun () -> None); count; slo = 0; shi = max_int } in
  s.cur <- next ();
  s

(* a source of documents inverted in memory: terms sorted, each with its entries *)
let mem_src (terms : (string * ents) array) ~rank =
  let i = ref (-1) in
  let next () = incr i; if !i < Array.length terms then Some (fst terms.(!i)) else None in
  let s = { kind = 0; rank; cur = None; next; ents = (fun () -> snd terms.(!i)); runs_ents = (fun () -> no_ents); raw = (fun () -> None); count = (fun () -> (snd terms.(!i)).n); slo = 0; shi = max_int } in
  s.cur <- next ();
  s

(* ---- documents inverted in memory ---- *)

(* A term a domain's inversion met: its entries so far, the document under way (its index, -1 before any) and the
   words that gave it, each with its own entries (things alone). A word occurrence costs one lookup of its term, and
   its word is most often the first of the term's few (compared physically first: the analyzer's cache gives the
   same string for the same word). *)
type tacc = { o : eout; mutable doc : int; mutable ws : (string * eout) list }

(* strings hashed and compared as strings (the generic table compares them by the polymorphic compare) *)
module SH = Hashtbl.Make (struct type t = string let equal = String.equal let hash (s : string) = Hashtbl.hash s end)

(* the entry of thing e opened in o: tf 0, its positions to come *)
let open_entry o e =
  let i = o.on in
  if i + 2 > Array.length o.ops then begin
    let m = max (i + 2) (2 * Array.length o.ops) in
    o.oe <- grow o.oe m; o.otf <- grow o.otf m; o.odl <- grow o.odl m; o.ops <- grow o.ops (m + 1)
  end;
  Array.unsafe_set o.oe i e;
  Array.unsafe_set o.otf i 0;
  o.on <- i + 1

let add_pos o p =
  if o.opn = Array.length o.opos then o.opos <- grow o.opos (o.opn + 1);
  Array.unsafe_set o.opos o.opn p;
  o.opn <- o.opn + 1;
  let i = o.on - 1 in
  Array.unsafe_set o.otf i (Array.unsafe_get o.otf i + 1)

(* the open entry closed: its dl, where its positions end *)
let close_entry o dl =
  let i = o.on - 1 in
  o.odl.(i) <- dl;
  o.ops.(i + 1) <- o.opn;
  o.osum <- o.osum + o.otf.(i)

(* The documents of things [es] (sorted) analysed and inverted on up to Bulk.domains domains, [texts e] giving e's
   values: each domain inverts a stretch of the things in its own table, each word occurrence going straight into its
   term's list (no document built: the single-pass in-memory inversion of Zobel and Moffat 2006, section 5), and a
   term's lists are joined in the stretches' order, so in thing order. *)
let invert_texts lang (es : int array) (texts : int -> string list) =
  let n = Array.length es in
  let d = max 1 (min !Bulk.domains ((n + 255) / 256)) in
  let parts = Array.make d [||] in
  let t0 = clock () in
  Bulk.parallel d (fun c ->
      let lo = c * n / d and hi = (c + 1) * n / d in
      let tab : tacc SH.t = SH.create (min 65536 ((16 * (hi - lo)) + 16)) in
      let norm = eout () in
      (* the terms of the document under way *)
      let held = ref (Array.make 256 { o = norm; doc = -1; ws = [] }) and nh = ref 0 in
      for i = lo to hi - 1 do
        let e = es.(i) in
        match texts e with
        | [] -> ()
        | vs ->
          let vs = match vs with [ _ ] -> vs | _ -> List.sort String.compare vs in
          let base = ref 0 and dl = ref 0 in
          nh := 0;
          List.iter
            (fun v ->
              let used =
                Analyze.iter lang v (fun ~pos:p ~start:_ ~stop:_ ~term ~word ->
                    if term <> "" then begin
                      incr dl;
                      let a =
                        match SH.find_opt tab term with
                        | Some a -> a
                        | None -> let a = { o = eout_small (); doc = -1; ws = [] } in SH.add tab term a; a
                      in
                      if a.doc <> i then begin
                        a.doc <- i;
                        open_entry a.o e;
                        if !nh = Array.length !held then (let b = Array.make (2 * !nh) a in Array.blit !held 0 b 0 !nh; held := b);
                        Array.unsafe_set !held !nh a;
                        incr nh
                      end;
                      add_pos a.o (!base + p);
                      if word <> "" then begin
                        let rec find = function
                          | (w, wo) :: _ when w == word || String.equal w word -> wo
                          | _ :: r -> find r
                          | [] -> let wo = eout_word () in a.ws <- (word, wo) :: a.ws; wo
                        in
                        let wo = find a.ws in
                        if wo.on = 0 || wo.oe.(wo.on - 1) <> e then add_thing wo e
                      end
                    end)
              in
              base := !base + used + Postings.gap)
            vs;
          open_entry norm e;
          close_entry norm !dl;
          norm.osum <- norm.osum + !dl;
          for k = 0 to !nh - 1 do close_entry (Array.unsafe_get !held k).o !dl done
      done;
      (* the stretch's keys (the norm's "", its terms, its words' keys) sorted, here, in parallel *)
      let ks = ref (if norm.on > 0 then [ "", norm ] else []) in
      SH.iter (fun t a -> ks := (t, a.o) :: !ks; List.iter (fun (w, wo) -> ks := (Postings.word_key w t, wo) :: !ks) a.ws) tab;
      let ks = Array.of_list !ks in
      Array.sort (fun (a, _) (b, _) -> String.compare a b) ks;
      parts.(c) <- ks);
  let t1 = clock () in
  (* every key once, its stretches' lists in their order: the sorted stretches merged *)
  let heads = Array.make d 0 and keys = ref [] in
  let go = ref true in
  while !go do
    let best = ref "" and some = ref false in
    for c = 0 to d - 1 do
      if heads.(c) < Array.length parts.(c) then begin
        let k = fst parts.(c).(heads.(c)) in
        if (not !some) || String.compare k !best < 0 then (best := k; some := true)
      end
    done;
    if not !some then go := false
    else begin
      let os = ref [] in
      for c = d - 1 downto 0 do
        if heads.(c) < Array.length parts.(c) && String.equal (fst parts.(c).(heads.(c))) !best then begin
          os := snd parts.(c).(heads.(c)) :: !os;
          heads.(c) <- heads.(c) + 1
        end
      done;
      keys := (!best, !os) :: !keys
    end
  done;
  let ts = Array.of_list (List.rev !keys) in
  let t2 = clock () in
  let join (t, os) =
    (* a word's lists hold things alone: their tf, dl and position starts 0 *)
    List.iter (fun o -> if Array.length o.otf < o.on then (o.otf <- Array.make o.on 0; o.odl <- Array.make o.on 0; o.ops <- Array.make (o.on + 1) 0)) os;
    let n = List.fold_left (fun n (o : eout) -> n + o.on) 0 os and np = List.fold_left (fun n (o : eout) -> n + o.opn) 0 os in
    match os with
    | [ o ] ->
      (* one stretch: its arrays as they are, cut to their length *)
      let cut a k = if Array.length a = k then a else Array.sub a 0 k in
      t, { n; things = cut o.oe n; tf = cut o.otf n; dl = cut o.odl n; pstart = cut o.ops (n + 1); pos = cut o.opos np }
    | _ ->
      let things = Array.make n 0 and tf = Array.make n 0 and dl = Array.make n 0 and pstart = Array.make (n + 1) 0 and pos = Array.make np 0 in
      let k = ref 0 and q = ref 0 in
      List.iter
        (fun (o : eout) ->
          Array.blit o.oe 0 things !k o.on;
          Array.blit o.otf 0 tf !k o.on;
          Array.blit o.odl 0 dl !k o.on;
          Array.blit o.opos 0 pos !q o.opn;
          for i = 0 to o.on - 1 do pstart.(!k + i + 1) <- !q + o.ops.(i + 1) done;
          k := !k + o.on;
          q := !q + o.opn)
        os;
      t, { n; things; tf; dl; pstart; pos }
  in
  (* the joins on the domains, a stretch of keys each *)
  let m = Array.length ts in
  let r = Array.make m ("", no_ents) in
  let per = 4096 in
  Bulk.parallel ((m + per - 1) / per) (fun c -> for i = c * per to min m ((c + 1) * per) - 1 do r.(i) <- join ts.(i) done);
  say "inversion of %d documents: %.0f ms analysed, %.0f ms keys merged, %.0f ms lists joined" n ((t1 -. t0) *. 1000.) ((t2 -. t1) *. 1000.) ((clock () -. t2) *. 1000.);
  r

(* ---- the copy: one term's entries from every source ---- *)

let same_payload (x : ents) i (y : ents) j =
  x.tf.(i) = y.tf.(j) && x.dl.(i) = y.dl.(j)
  && (let a = x.pstart.(i) and b = y.pstart.(j) in
      let ok = ref true in
      for k = 0 to x.tf.(i) - 1 do if x.pos.(a + k) <> y.pos.(b + k) then ok := false done;
      !ok)

(* [ss]: the sources at term t, in rank order (newest first), each with its entries (and the delta's in the runs);
   into [oa] and [ot] the entries of parts a and t *)
let merge_term ~norm ~bottom (ss : (src * ents * ents) array) oa ot =
  let k = Array.length ss in
  let cur = Array.make k 0 in
  let go = ref true in
  while !go do
    let lo = ref max_int in
    for s = 0 to k - 1 do
      let _, x, r = ss.(s) in
      let i = cur.(s) in
      if i < x.n && x.things.(i) < !lo then lo := x.things.(i);
      ignore r
    done;
    if !lo = max_int then go := false
    else begin
      let e = !lo in
      (* the end: the first source holding e; below: the last *)
      let first = ref (-1) and last = ref (-1) in
      for s = 0 to k - 1 do
        let _, x, _ = ss.(s) in
        if cur.(s) < x.n && x.things.(cur.(s)) = e then (if !first < 0 then first := s; last := s)
      done;
      let src_f, xf, _ = ss.(!first) and src_l, xl, rl = ss.(!last) in
      let fi = cur.(!first) and li = cur.(!last) in
      (* the end's payload: (ents, index) or none *)
      let fin = match src_f.kind with 0 | 2 -> Some (xf, fi) | 1 -> if xf.tf.(fi) >= 0 then Some (xf, fi) else None | _ -> None in
      let below =
        if bottom then None
        else match src_l.kind with 3 -> Some (xl, li) | 1 -> if rl.tf.(li) >= 0 then Some (rl, li) else None | _ -> None
      in
      let differ =
        match fin, below with
        | None, None -> false
        | Some (x, i), Some (y, j) -> not (same_payload x i y j)
        | _ -> true
      in
      if differ then begin
        (match below with Some (y, j) -> push ot ~norm e y.tf.(j) y.dl.(j) y.pos y.pstart.(j) | None -> ());
        match fin with Some (x, i) -> push oa ~norm e (max 0 x.tf.(i)) x.dl.(i) x.pos x.pstart.(i) | None -> ()
      end;
      for s = 0 to k - 1 do
        let _, x, _ = ss.(s) in
        if cur.(s) < x.n && x.things.(cur.(s)) = e then cur.(s) <- cur.(s) + 1
      done
    end
  done

(* ---- a long term's copy, streamed ----
   A term whose entries in the sources number [stream_min] or more is not decoded into arrays: each source is read by
   a cursor, a block of 128 of each column at a time (a run's list from its coded bytes; the delta's and a large
   group's from their arrays), and the merged entries are coded as they come, each column a block of 128 at a time,
   into the same bytes as Postings.encode_list writes. The memory of such a term is then its sources' coded bytes and
   its lists' (a few bytes an entry), not 4 to 6 words an entry of every source and of the result. *)

let stream_min = ref 65_536

(* a cursor: the entry under it (has, its thing, tf, dl and positions ps.(0 .. tf-1)); for the delta, its payload in
   the runs too (rtf -1: none) *)
type cur = {
  mutable has : bool;
  mutable e : int;
  mutable tf : int;
  mutable dl : int;
  mutable ps : int array;
  mutable rtf : int;
  mutable rdl : int;
  mutable rps : int array;
  mutable adv : unit -> unit;
}

let ensure a n = if Array.length a >= n then a else Array.make (max n (2 * Array.length a)) 0

let new_cur () = { has = false; e = 0; tf = 0; dl = 0; ps = Array.make 8 0; rtf = -1; rdl = 0; rps = Array.make 8 0; adv = ignore }

(* over arrays of entries ([runs]: the delta's in the runs, the same things) *)
let ents_cur (x : ents) (runs : ents option) =
  let c = new_cur () and i = ref 0 in
  c.adv <-
    (fun () ->
      if !i >= x.n then c.has <- false
      else begin
        let k = !i in
        c.has <- true;
        c.e <- x.things.(k);
        c.tf <- x.tf.(k);
        c.dl <- x.dl.(k);
        let tf = max 0 c.tf in
        c.ps <- ensure c.ps tf;
        Array.blit x.pos x.pstart.(k) c.ps 0 tf;
        (match runs with
         | Some r ->
           c.rtf <- r.tf.(k);
           c.rdl <- r.dl.(k);
           let rt = max 0 c.rtf in
           c.rps <- ensure c.rps rt;
           Array.blit r.pos r.pstart.(k) c.rps 0 rt
         | None -> ());
        incr i
      end);
  c.adv ();
  c

(* the reader past n ints of a column (Pack's), none decoded (each block's header read, its bits skipped); raises
   Codec.Short on bytes that are not a column *)
let skip_ints (r : Codec.reader) n =
  let i = ref 0 in
  while !i < n do
    let len = min Pack.block (n - !i) in
    let h = Codec.get_byte r in
    let w = h land 0x7F in
    if w > 63 then raise Codec.Short;
    ignore (Codec.get_int r);
    let nb = if h land 0x80 = 0 then Pack.bytes len w else (if len < 2 then raise Codec.Short; ignore (Codec.get_int r); Pack.bytes (len - 1) w) in
    if nb > r.stop - r.pos then raise Codec.Short;
    r.pos <- r.pos + nb;
    i := !i + len
  done

(* A list copied as it is, checked first: a list that does not read would go from run to run, and every question on its
   term fail, until the term is written again. Its entries' count and its positions' are the term's record's, each
   block of its columns has its header and its bits, and nothing follows; no value is decoded, but for a list of
   [Postings.short] entries or fewer. Raises Codec.Short. *)
let check_list ~word ~norm (l : Bytes.t) len ~n ~sum =
  let r = Codec.reader l 0 len in
  if Codec.get_varint r <> n then raise Codec.Short;
  let positions = if word || norm then 0 else sum in
  if n <= Postings.short then begin
    let p = ref 0 in
    for _ = 1 to n do
      ignore (Codec.get_varint r);
      if not word then begin
        let tf = Codec.get_varint r in
        ignore (Codec.get_varint r);
        if tf > positions - !p then raise Codec.Short;
        p := !p + tf;
        for _ = 1 to tf do ignore (Codec.get_varint r) done
      end
    done;
    if !p <> positions then raise Codec.Short
  end
  else begin
    skip_ints r n;
    if not word then begin
      skip_ints r n;
      skip_ints r n;
      if Codec.get_varint r <> positions then raise Codec.Short;
      skip_ints r positions
    end
  end;
  if not (Codec.at_end r) then raise Codec.Short

(* a column read a block at a time *)
type colr ={ rr : Codec.reader; cb : int array; mutable ci : int; mutable cn : int; mutable left : int }

let colr rr n = { rr; cb = Array.make Pack.block 0; ci = 0; cn = 0; left = n }

let colr_next c =
  if c.ci = c.cn then begin
    let len = min Pack.block c.left in
    Pack.get_ints c.rr len c.cb 0;
    c.cn <- len;
    c.ci <- 0;
    c.left <- c.left - len
  end;
  let x = c.cb.(c.ci) in
  c.ci <- c.ci + 1;
  x

(* over a list as Postings.encode_list codes it (raises Codec.Short on bytes that are not one) *)
let coded_cur ~word (src : Bytes.t) len =
  let c = new_cur () in
  let r = Codec.reader src 0 len in
  let n = Codec.get_varint r in
  let i = ref 0 in
  if n <= Postings.short then begin
    let last = ref 0 in
    c.adv <-
      (fun () ->
        if !i >= n then c.has <- false
        else begin
          c.has <- true;
          last := !last + Codec.get_varint r;
          c.e <- !last;
          if word then (c.tf <- 0; c.dl <- 0)
          else begin
            c.tf <- Codec.get_varint r;
            c.dl <- Codec.get_varint r;
            c.ps <- ensure c.ps c.tf;
            let lp = ref 0 in
            for j = 0 to c.tf - 1 do lp := !lp + Codec.get_varint r; c.ps.(j) <- !lp done
          end;
          incr i
        end)
  end
  else begin
    let at () = { Codec.buf = src; pos = r.pos; stop = len } in
    let th = colr (at ()) n in
    let rest =
      if word then None
      else begin
        let s = at () in
        skip_ints s n;
        let tfr = colr { s with pos = s.pos } n in
        skip_ints s n;
        let dlr = colr { s with pos = s.pos } n in
        skip_ints s n;
        let p = Codec.get_varint s in
        Some (tfr, dlr, colr { s with pos = s.pos } p)
      end
    in
    c.adv <-
      (fun () ->
        if !i >= n then c.has <- false
        else begin
          c.has <- true;
          c.e <- colr_next th;
          (match rest with
           | None -> c.tf <- 0; c.dl <- 0
           | Some (tfr, dlr, gr) ->
             c.tf <- colr_next tfr;
             c.dl <- colr_next dlr;
             c.ps <- ensure c.ps c.tf;
             let lp = ref 0 in
             for j = 0 to c.tf - 1 do
               (* each entry's positions: the first whole, then their gaps *)
               let g = colr_next gr in
               lp := (if j = 0 then g else !lp + g);
               c.ps.(j) <- !lp
             done);
          incr i
        end)
  end;
  c.adv ();
  c

(* a column written as Pack.put_ints codes one: a block of 128 coded each time it fills *)
type colw = { wb : Buffer.t; wblk : int array; mutable wk : int }

let colw () = { wb = Buffer.create 1024; wblk = Array.make Pack.block 0; wk = 0 }

let colw_add c x =
  c.wblk.(c.wk) <- x;
  c.wk <- c.wk + 1;
  if c.wk = Pack.block then (Pack.put_ints c.wb c.wk (Array.get c.wblk); c.wk <- 0)

let colw_end c = if c.wk > 0 then (Pack.put_ints c.wb c.wk (Array.get c.wblk); c.wk <- 0)

(* a list written as its entries come; its first [Postings.short] + 1 entries kept, for a list that short *)
type lw = {
  word : bool;
  norm : bool;
  cth : colw;
  ctf : colw;
  cdl : colw;
  cps : colw;
  mutable ln : int;
  mutable lp : int;
  mutable lsum : int;
  mutable llo : int;
  mutable lhi : int;
  mutable firsts : (int * int * int * int array) list;
}

let lw ~word ~norm = { word; norm; cth = colw (); ctf = colw (); cdl = colw (); cps = colw (); ln = 0; lp = 0; lsum = 0; llo = 0; lhi = 0; firsts = [] }

let lw_add o e tf dl (ps : int array) =
  if o.ln = 0 then o.llo <- e;
  o.lhi <- e;
  if o.ln <= Postings.short then o.firsts <- (e, tf, dl, Array.sub ps 0 tf) :: o.firsts;
  o.ln <- o.ln + 1;
  o.lsum <- o.lsum + (if o.norm then dl else tf);
  colw_add o.cth e;
  if not o.word then begin
    colw_add o.ctf tf;
    colw_add o.cdl dl;
    let last = ref 0 in
    for j = 0 to tf - 1 do let x = ps.(j) in colw_add o.cps (x - !last); last := x done;
    o.lp <- o.lp + tf
  end

(* the list's bytes into b (cleared), as Postings.encode_list codes them *)
let lw_bytes o (b : Buffer.t) =
  Buffer.clear b;
  if o.ln <= Postings.short then begin
    let es = Array.of_list (List.rev o.firsts) in
    Postings.encode_list ~word:o.word b o.ln
      ~thing:(fun i -> let e, _, _, _ = es.(i) in e) ~tf:(fun i -> let _, t, _, _ = es.(i) in t)
      ~dl:(fun i -> let _, _, d, _ = es.(i) in d) ~pos:(fun i j -> let _, _, _, p = es.(i) in p.(j))
  end
  else begin
    colw_end o.cth;
    Codec.put_varint b o.ln;
    Buffer.add_buffer b o.cth.wb;
    if not o.word then begin
      colw_end o.ctf;
      colw_end o.cdl;
      colw_end o.cps;
      Buffer.add_buffer b o.ctf.wb;
      Buffer.add_buffer b o.cdl.wb;
      Codec.put_varint b o.lp;
      if o.lp > 0 then Buffer.add_buffer b o.cps.wb
    end
  end

(* merge_term's rule over cursors (in rank order, newest first) *)
let merge_stream ~bottom (cs : (src * cur) array) (oa : lw) (ot : lw) =
  let k = Array.length cs in
  let same tf dl (ps : int array) tf' dl' (ps' : int array) =
    tf = tf' && dl = dl' && (let ok = ref true in for j = 0 to tf - 1 do if ps.(j) <> ps'.(j) then ok := false done; !ok)
  in
  let go = ref true in
  while !go do
    let lo = ref max_int in
    Array.iter (fun (_, c) -> if c.has && c.e < !lo then lo := c.e) cs;
    if !lo = max_int then go := false
    else begin
      let e = !lo in
      let first = ref (-1) and last = ref (-1) in
      for s = 0 to k - 1 do let c = snd cs.(s) in if c.has && c.e = e then (if !first < 0 then first := s; last := s) done;
      let sf, cf = cs.(!first) and sl, cl = cs.(!last) in
      let fin = match sf.kind with 0 | 2 -> true | 1 -> cf.tf >= 0 | _ -> false in
      let below = if bottom then 0 else match sl.kind with 3 -> 1 | 1 -> if cl.rtf >= 0 then 2 else 0 | _ -> 0 in
      let differ =
        match fin, below with
        | false, 0 -> false
        | true, 1 -> not (same cf.tf cf.dl cf.ps cl.tf cl.dl cl.ps)
        | true, 2 -> not (same cf.tf cf.dl cf.ps cl.rtf cl.rdl cl.rps)
        | _ -> true
      in
      if differ then begin
        (match below with 1 -> lw_add ot e cl.tf cl.dl cl.ps | 2 -> lw_add ot e cl.rtf cl.rdl cl.rps | _ -> ());
        if fin then lw_add oa e (max 0 cf.tf) cf.dl cf.ps
      end;
      Array.iter (fun (_, c) -> if c.has && c.e = e then c.adv ()) cs
    end
  done

(* ---- a part's section ---- *)

type part = { sp : spool; mutable props : (int * int * seginfo list) list (* p, analyzer code, segments; newest first *) }

let part disk path = { sp = spool disk path; props = [] }

(* the section's bytes: its head, then the body *)
let head (pt : part) =
  let props = List.rev pt.props in
  let q = List.length props in
  let nseg = List.fold_left (fun n (_, _, l) -> n + List.length l) 0 props in
  let h = 16 + (64 * q) + (64 * nseg) in
  let b = Buffer.create h in
  let put x = Buffer.add_int64_le b (Int64.of_int x) in
  put q;
  put h;
  let at = ref (16 + (64 * q)) in
  List.iter (fun (p, code, segs) -> put p; put code; put Analyze.version; put (List.length segs); put !at; put 0; put 0; put 0; at := !at + (64 * List.length segs)) props;
  List.iter
    (fun (_, _, segs) ->
      List.iter (fun (s : seginfo) -> List.iter put [ s.terms; s.tblocks; s.tdir; s.lo; s.hi; 0; 0; 0 ]) segs)
    props;
  b

let size (pt : part) = if pt.props = [] then 0 else Buffer.length (head pt) + length pt.sp

(* ---- the collector's room ---- *)

(* A merge's search work allocates fast (its inversions' arrays on the domains of Bulk.parallel, which end before the
   collector has done their share, and a copy's decoded lists: 59 GB for a load of 1 million passages in groups of
   50,000), faster than OCaml 5's collector frees it: the heap reached 5 times the live data (392 MB live, the cache's
   384 MB of it; 2.0 GB of heap, as much resident, which the process never gives back). After each chunk of analysis,
   every 1,024 terms of a copy and at a build's end, a full collection when the major heap has grown 256 MB past its
   size after the last one: the heap stays within the live data and 256 MB plus what a check's stretch allocates
   (peak 1.5 GB for the same load, 50 collections); then malloc's free pages go back to the system. *)
let after_last = ref 0

(* the free pages of malloc's arenas given back to the system (the core's src/trim_stubs.c) *)
let malloc_trim = Fulltext.malloc_trim

let tidy () =
  let heap = (Gc.quick_stat ()).heap_words * (Sys.word_size / 8) in
  if heap > !after_last + (256 lsl 20) then begin
    Gc.full_major ();
    malloc_trim ();
    after_last := (Gc.quick_stat ()).heap_words * (Sys.word_size / 8);
    say "a full collection: the heap from %d MB to %d MB" (heap lsr 20) (!after_last lsr 20)
  end

(* ---- the build ---- *)

(* does a run part hold p's entries in lang, at this version: its entry's index, or -1 *)
let holds (b : Store.base) p lang =
  let k = Sread.sr_find b p in
  if k >= 0 && Sread.sr_entry b k 1 = Analyze.code lang && Sread.sr_entry b k 2 = Analyze.version then k else -1

(* The search sections of the run a merge writes: [src] the runs it takes (newest first), [bottom] when they are all
   the view's, [bulk] a large group's facts. Returns the parts a and t (their spools under [dir]). *)

(* The documents of things [all] (sorted) analysed and inverted by chunks of [chunk_bytes] bytes of text at most (a
   document alone past it), each a segment of [sp]: memory bounded by the chunk, whatever the documents' count *)
let chunked sp p lang (all : int array) (texts : int -> string list) =
  let segs = ref [] and i = ref 0 in
  let w = Buffer.create 65536 in
  while !i < Array.length all do
    let j = ref !i and bytes = ref 0 and held = Hashtbl.create 1024 in
    while !j < Array.length all && (!j = !i || !bytes < !chunk_bytes) do
      let x = texts all.(!j) in
      List.iter (fun t -> bytes := !bytes + String.length t) x;
      Hashtbl.replace held all.(!j) x;
      incr j
    done;
    let ts = invert_texts lang (Array.sub all !i (!j - !i)) (fun e -> Option.value (Hashtbl.find_opt held e) ~default:[]) in
    let sg = segw sp in
    Array.iter
      (fun (t, (x : ents)) ->
        if x.n > 0 then begin
          let o = { on = x.n; oe = x.things; otf = x.tf; odl = x.dl; ops = x.pstart; opn = Array.length x.pos; opos = x.pos; osum = 0 } in
          let sum = ref 0 in
          for k = 0 to x.n - 1 do sum := !sum + if t = "" then x.dl.(k) else x.tf.(k) done;
          encode ~word:(Postings.is_word t) o w;
          seg_term sg t ~n:x.n ~sum:!sum ~lo:x.things.(0) ~hi:x.things.(x.n - 1) w
        end)
      ts;
    segs := seg_finish sg :: !segs;
    say "property %d: %d documents (%d bytes) inverted into a segment" p (!j - !i) !bytes;
    i := !j;
    tidy ()
  done;
  List.rev !segs

(* The copy of p's entries, [f]; false when a run's lists do not read (their pages check: what wrote or reads them is at
   fault). The entries are made from the texts, which the facts hold: a bottom merge makes them again, any other leaves
   the new run without p's, as for a run from before p was searchable. An index never stops a merge, nor so an open. *)
let copied ~bottom p f =
  match f () with
  | () -> true
  | exception ((Codec.Short | Invalid_argument _) as e) ->
    prerr_endline
      (Printf.sprintf "cepheus: the search index of property %d does not read (%s): %s" p (Printexc.to_string e)
         (if bottom then "it is made again from the texts"
          else "searches read the texts until the next full merge, which makes it again"));
    false

let build disk ~dir ~name (v : Store.view) (src : Store.run array) ~bottom (bulk : Bulk.t) =
  let t_start = clock () in
  let pa = part disk (Filename.concat dir (name ^ ".search-a.tmp")) and pt = part disk (Filename.concat dir (name ^ ".search-t.tmp")) in
  let make () =
  let np = Schema.count v.schema in
  List.iter
    (fun (p, lang) ->
      if p < np then begin
        (* the large group's documents of p: its rows by (p, w, e), gathered by thing *)
        let bulk_es, bulk_texts =
          if p >= Array.length bulk.poff - 1 then [||], (fun _ -> [])
          else begin
            let r0 = bulk.poff.(p) and r1 = bulk.poff.(p + 1) in
            let rows = Array.init (r1 - r0) (fun i -> Bulk.pthing bulk (r0 + i), Bulk.pword bulk (r0 + i)) in
            Array.sort compare rows;
            let tbl = Hashtbl.create 64 in
            Array.iter (fun (e, w) -> Hashtbl.replace tbl e (Store.text v w :: Option.value (Hashtbl.find_opt tbl e) ~default:[])) rows;
            let es = Array.of_list (List.sort_uniq compare (Array.to_list (Array.map fst rows))) in
            es, fun e -> Option.value (Hashtbl.find_opt tbl e) ~default:[]
          end
        in
        let indexed = Array.for_all (fun (r : Store.run) -> holds r.a p lang >= 0 && (Sread.sr_find r.t p < 0 || holds r.t p lang >= 0)) src in
        let delta_holds = match Sread.delta_search v p with Some pd -> not (Postings.SMap.is_empty pd.terms) | None -> false in
        if indexed && Array.length bulk_es > 0 && Array.length src = 0 && not delta_holds then
          (* a large group's documents alone (no run taken, no change of p in the delta): its entries are its
             documents', added, none retracted: inverted by chunks, a segment each, as a rebuild *)
          pa.props <- (p, Analyze.code lang, chunked pa.sp p lang bulk_es bulk_texts) :: pa.props
        else if indexed && copied ~bottom p (fun () ->
          (* the copy: every source's cursors, newest first *)
          let srcs = ref [] in
          if Array.length bulk_es > 0 then begin
            let t0 = clock () in
            let inv = invert_texts lang bulk_es bulk_texts in
            say "property %d: %d documents analysed and inverted in %.0f ms" p (Array.length bulk_es) ((clock () -. t0) *. 1000.);
            srcs := mem_src inv ~rank:0 :: !srcs
          end;
          (match Sread.delta_search v p with Some pd -> srcs := delta_src pd ~rank:1 :: !srcs | None -> ());
          Array.iteri
            (fun j (r : Store.run) ->
              let ka = holds r.a p lang in
              for s = 0 to Sread.sr_segments r.a ka - 1 do srcs := seg_src r.a ka s ~kind:2 ~rank:(2 + (2 * j)) :: !srcs done;
              let kt = holds r.t p lang in
              if kt >= 0 then for s = 0 to Sread.sr_segments r.t kt - 1 do srcs := seg_src r.t kt s ~kind:3 ~rank:(3 + (2 * j)) :: !srcs done)
            src;
          let srcs = Array.of_list (List.rev !srcs) in
          let wa = segw pa.sp and wt = segw pt.sp in
          let oa = eout () and ot = eout () and ba = Buffer.create 65536 and bt = Buffer.create 4096 in
          let go = ref true and terms = ref 0 and sel = if Array.length srcs = 0 then [||] else Array.make (Array.length srcs) srcs.(0) in
          while !go do
            (* the least term under the sources' cursors, and the sources at it (no list, no option a source) *)
            let t = ref "" and some = ref false in
            Array.iter (fun s -> match s.cur with Some x when (not !some) || String.compare x !t < 0 -> t := x; some := true | _ -> ()) srcs;
            if not !some then go := false
            else begin
              let t = !t in
              let k = ref 0 in
              Array.iter (fun s -> match s.cur with Some x when String.equal x t -> sel.(!k) <- s; incr k | _ -> ()) srcs;
              let at = Array.sub sel 0 !k in
              incr terms;
              if !terms land 1023 = 0 then tidy ();
              (match at with
               | [| s |] when s.kind = 2 || (s.kind = 3 && not bottom) -> (
                 (* the term in one run's segment alone: no other place has an entry of it, so its entries are the
                    new run's as they are (an addition stays one, a retraction too): its bytes checked and copied, no
                    decoding *)
                 match s.raw () with
                 | Some (l, n, sum) ->
                   check_list ~word:(Postings.is_word t) ~norm:(t = "") l (Bytes.length l) ~n ~sum;
                   seg_raw (if s.kind = 2 then wa else wt) t ~n ~sum ~lo:s.slo ~hi:s.shi l (Bytes.length l)
                 | None -> ())
               | _ when Array.fold_left (fun m s -> m + s.count ()) 0 at >= !stream_min ->
                 (* a long term: its sources read and its lists written a block at a time *)
                 let word = Postings.is_word t and norm = t = "" in
                 let cs =
                   Array.map
                     (fun s ->
                       s,
                       match s.raw () with
                       | Some (l, _, _) -> coded_cur ~word l (Bytes.length l)
                       | None -> ents_cur (s.ents ()) (if s.kind = 1 then Some (s.runs_ents ()) else None))
                     at
                 in
                 let la = lw ~word ~norm and lt = lw ~word ~norm in
                 merge_stream ~bottom cs la lt;
                 if la.ln > 0 then (lw_bytes la ba; seg_term wa t ~n:la.ln ~sum:la.lsum ~lo:la.llo ~hi:la.lhi ba);
                 if lt.ln > 0 then (lw_bytes lt bt; seg_term wt t ~n:lt.ln ~sum:lt.lsum ~lo:lt.llo ~hi:lt.lhi bt)
               | _ ->
                 let ss = Array.map (fun s -> s, s.ents (), if s.kind = 1 then s.runs_ents () else no_ents) at in
                 clear oa;
                 clear ot;
                 merge_term ~norm:(t = "") ~bottom ss oa ot;
                 let word = Postings.is_word t in
                 if oa.on > 0 then (encode ~word oa ba; seg_term wa t ~n:oa.on ~sum:oa.osum ~lo:oa.oe.(0) ~hi:oa.oe.(oa.on - 1) ba);
                 if ot.on > 0 then (encode ~word ot bt; seg_term wt t ~n:ot.on ~sum:ot.osum ~lo:ot.oe.(0) ~hi:ot.oe.(ot.on - 1) bt));
              Array.iter (fun s -> s.cur <- s.next ()) at
            end
          done;
          let sa = seg_finish wa and st = seg_finish wt in
          say "property %d: copied from %d sources, %d terms, in %.0f ms (since the build's start)" p (Array.length srcs) sa.terms ((clock () -. t_start) *. 1000.);
          pa.props <- (p, Analyze.code lang, [ sa ]) :: pa.props;
          pt.props <- (p, Analyze.code lang, [ st ]) :: pt.props)
        then ()
        else if bottom then begin
          (* the rebuild: every document of the new state, in thing order, by chunks *)
          let es = ref [] in
          Store.iter_holders v p (fun e -> es := e :: !es);
          let old = Array.of_list (List.sort_uniq compare !es) in
          let all = Array.of_list (List.sort_uniq compare (Array.to_list old @ Array.to_list bulk_es)) in
          let texts e = Store.field_texts v e p @ bulk_texts e in
          pa.props <- (p, Analyze.code lang, chunked pa.sp p lang all texts) :: pa.props
        end
      end)
    (Schema.searches v.schema)
  in
  match make () with
  | () -> tidy (); pa, pt
  | exception Disk.Killed -> raise Disk.Killed
  (* a full disk, say: the spools' files give their room back *)
  | exception e -> close_spool pa.sp; close_spool pt.sp; raise e

let close (pt : part) = close_spool pt.sp

(* the section's bytes into a writer: f bytes off len *)
let emit (pt : part) f =
  if pt.props <> [] then begin
    let h = head pt in
    f (Buffer.to_bytes h) 0 (Buffer.length h);
    iter_spool pt.sp f
  end

(* a part as the core's merge takes it (Fulltext.part) *)
let as_part (pt : part) = { Fulltext.size = size pt; emit = emit pt; close = (fun () -> close pt) }
