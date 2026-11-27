(* The search sections of a new run (run format 11; the layout is Store's, "the search entries of a view"), made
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
     thing order, and inverted in memory by chunks of [chunk_entries] entries, a segment each (the single-pass
     in-memory inversion of Zobel and Moffat, "Inverted files for text search engines", ACM Computing Surveys 2006,
     section 5): memory bounded whatever the corpus.
   - none: a merge that takes a run without p's entries and is no bottom merge: the new run holds none of p either
     (a view reads p's entries only when every run holds them: Store.search_ready); the next bottom merge rebuilds.
   A large group's documents (things with no value of p before it: Resolve.resolve_large leaves the others to the
   ordinary way) are analysed here on up to [Bulk.domains] domains. *)

let chunk_entries = ref 2_000_000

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
    if w.bc = Store.term_block then flush_block w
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

let encode o (b : Buffer.t) =
  Buffer.clear b;
  Postings.encode_list b o.on ~thing:(Array.get o.oe) ~tf:(Array.get o.otf) ~dl:(Array.get o.odl)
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
}

(* a run part's segment j of entry k *)
let seg_src (b : Store.base) k j ~kind ~rank =
  let body = Store.sr_body b in
  let nb = Store.sr_seg b k j 1 and dir = body + Store.sr_seg b k j 2 in
  let q = ref 0 and blk = ref { Store.strs = [||]; nums = [||]; lists = 0 } and i = ref (-1) and off = ref 0 in
  let rec next () =
    if !i + 1 < Array.length !blk.strs then begin
      if !i >= 0 then off := !off + !blk.nums.((3 * !i) + 2);
      incr i;
      Some !blk.strs.(!i)
    end
    else if !q < nb then begin
      blk := Store.decode_block b (body + Store.ci64 b (dir + (8 * !q))) ~fields:true;
      incr q;
      i := -1;
      off := !blk.lists;
      next ()
    end
    else None
  in
  let ents () =
    let len = !blk.nums.((3 * !i) + 2) in
    of_plist (Postings.decode_list (Store.read_bytes b !off len) 0 len)
  in
  let s = { kind; rank; cur = None; next; ents; runs_ents = (fun () -> no_ents) } in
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
  let s = { kind = 1; rank; cur = None; next; ents = side true; runs_ents = side false } in
  s.cur <- next ();
  s

(* a source of documents inverted in memory: terms sorted, each with its entries *)
let mem_src (terms : (string * ents) array) ~rank =
  let i = ref (-1) in
  let next () = incr i; if !i < Array.length terms then Some (fst terms.(!i)) else None in
  let s = { kind = 0; rank; cur = None; next; ents = (fun () -> snd terms.(!i)); runs_ents = (fun () -> no_ents) } in
  s.cur <- next ();
  s

(* ---- documents inverted in memory ---- *)

(* the documents (thing, Postings.doc), in thing order: their terms sorted, each with its entries *)
let invert (docs : (int * Postings.doc) array) =
  let tab = Hashtbl.create 4096 in
  Array.iter
    (fun (e, (d : Postings.doc)) ->
      Array.iteri
        (fun i t ->
          let o = match Hashtbl.find_opt tab t with Some o -> o | None -> let o = eout () in Hashtbl.add tab t o; o in
          let p = d.pays.(i) in
          if t = "" then push o ~norm:true e 0 (Postings.norm_dl p) [||] 0
          else if Postings.is_word t then push o ~norm:false e 0 0 [||] 0
          else begin
            let tf, dl = Postings.tf_dl p in
            let pos = Array.make tf 0 in
            ignore (Postings.positions_into p pos 0);
            push o ~norm:false e tf dl pos 0
          end)
        d.terms)
    docs;
  let ts = Array.of_seq (Seq.map (fun (t, (o : eout)) -> t, { n = o.on; things = Array.sub o.oe 0 o.on; tf = Array.sub o.otf 0 o.on; dl = Array.sub o.odl 0 o.on; pstart = Array.sub o.ops 0 (o.on + 1); pos = Array.sub o.opos 0 o.opn }) (Hashtbl.to_seq tab)) in
  Array.sort (fun (a, _) (b, _) -> String.compare a b) ts;
  ts

(* the documents of things [es] (sorted), analysed on up to Bulk.domains domains: [texts e] gives e's values *)
let analyse lang (es : int array) (texts : int -> string list) =
  let n = Array.length es in
  let docs = Array.make n (0, Postings.no_doc) in
  let per = 256 in
  Bulk.parallel ((n + per - 1) / per) (fun c ->
      for i = c * per to min n ((c + 1) * per) - 1 do
        let e = es.(i) in
        match Postings.analyze lang (texts e) with Some d -> docs.(i) <- (e, d) | None -> docs.(i) <- (-1, Postings.no_doc)
      done);
  Array.of_list (List.filter (fun (e, _) -> e >= 0) (Array.to_list docs))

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

(* ---- the build ---- *)

(* does a run part hold p's entries in lang, at this version: its entry's index, or -1 *)
let holds (b : Store.base) p lang =
  let k = Store.sr_find b p in
  if k >= 0 && Store.sr_entry b k 1 = Analyze.code lang && Store.sr_entry b k 2 = Analyze.version then k else -1

(* The search sections of the run a merge writes: [src] the runs it takes (newest first), [bottom] when they are all
   the view's, [bulk] a large group's facts. Returns the parts a and t (their spools under [dir]). *)
let build disk ~dir ~name (v : Store.view) (src : Store.run array) ~bottom (bulk : Bulk.t) =
  let pa = part disk (Filename.concat dir (name ^ ".search-a.tmp")) and pt = part disk (Filename.concat dir (name ^ ".search-t.tmp")) in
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
        let indexed = Array.for_all (fun (r : Store.run) -> holds r.a p lang >= 0 && (Store.sr_find r.t p < 0 || holds r.t p lang >= 0)) src in
        if indexed then begin
          (* the copy: every source's cursors, newest first *)
          let srcs = ref [] in
          if Array.length bulk_es > 0 then begin
            srcs := mem_src (invert (analyse lang bulk_es bulk_texts)) ~rank:0 :: !srcs
          end;
          (match Store.delta_search v p with Some pd -> srcs := delta_src pd ~rank:1 :: !srcs | None -> ());
          Array.iteri
            (fun j (r : Store.run) ->
              let ka = holds r.a p lang in
              for s = 0 to Store.sr_segments r.a ka - 1 do srcs := seg_src r.a ka s ~kind:2 ~rank:(2 + (2 * j)) :: !srcs done;
              let kt = holds r.t p lang in
              if kt >= 0 then for s = 0 to Store.sr_segments r.t kt - 1 do srcs := seg_src r.t kt s ~kind:3 ~rank:(3 + (2 * j)) :: !srcs done)
            src;
          let srcs = Array.of_list (List.rev !srcs) in
          let wa = segw pa.sp and wt = segw pt.sp in
          let oa = eout () and ot = eout () and ba = Buffer.create 65536 and bt = Buffer.create 4096 in
          let go = ref true in
          while !go do
            let t = Array.fold_left (fun m s -> match s.cur, m with Some x, None -> Some x | Some x, Some y when String.compare x y < 0 -> Some x | _ -> m) None srcs in
            match t with
            | None -> go := false
            | Some t ->
              let at = Array.of_list (List.filter (fun s -> s.cur = Some t) (Array.to_list srcs)) in
              let ss = Array.map (fun s -> s, s.ents (), if s.kind = 1 then s.runs_ents () else no_ents) at in
              clear oa;
              clear ot;
              merge_term ~norm:(t = "") ~bottom ss oa ot;
              if oa.on > 0 then (encode oa ba; seg_term wa t ~n:oa.on ~sum:oa.osum ~lo:oa.oe.(0) ~hi:oa.oe.(oa.on - 1) ba);
              if ot.on > 0 then (encode ot bt; seg_term wt t ~n:ot.on ~sum:ot.osum ~lo:ot.oe.(0) ~hi:ot.oe.(ot.on - 1) bt);
              Array.iter (fun s -> s.cur <- s.next ()) at
          done;
          let sa = seg_finish wa and st = seg_finish wt in
          pa.props <- (p, Analyze.code lang, [ sa ]) :: pa.props;
          pt.props <- (p, Analyze.code lang, [ st ]) :: pt.props
        end
        else if bottom then begin
          (* the rebuild: every document of the new state, in thing order, by chunks *)
          let es = ref [] in
          Store.iter_holders v p (fun e -> es := e :: !es);
          let old = Array.of_list (List.sort_uniq compare !es) in
          let all = Array.of_list (List.sort_uniq compare (Array.to_list old @ Array.to_list bulk_es)) in
          let texts e = Store.field_texts v e p @ bulk_texts e in
          let segs = ref [] and i = ref 0 in
          let per = 4096 in
          let pending = ref [] and entries = ref 0 in
          let cut () =
            if !pending <> [] then begin
              let docs = Array.of_list (List.concat (List.rev !pending)) in
              let ts = invert docs in
              let w = segw pa.sp in
              let b = Buffer.create 65536 in
              Array.iter
                (fun (t, (x : ents)) ->
                  let o = { on = x.n; oe = x.things; otf = x.tf; odl = x.dl; ops = x.pstart; opn = Array.length x.pos; opos = x.pos; osum = 0 } in
                  let sum = ref 0 in
                  for j = 0 to x.n - 1 do sum := !sum + if t = "" then x.dl.(j) else x.tf.(j) done;
                  encode o b;
                  seg_term w t ~n:x.n ~sum:!sum ~lo:x.things.(0) ~hi:x.things.(x.n - 1) b)
                ts;
              segs := seg_finish w :: !segs;
              pending := [];
              entries := 0
            end
          in
          while !i < Array.length all do
            let es = Array.sub all !i (min per (Array.length all - !i)) in
            let docs = analyse lang es texts in
            pending := Array.to_list docs :: !pending;
            Array.iter (fun (_, (d : Postings.doc)) -> entries := !entries + Array.length d.terms) docs;
            if !entries >= !chunk_entries then cut ();
            i := !i + per
          done;
          cut ();
          pa.props <- (p, Analyze.code lang, List.rev !segs) :: pa.props
        end
      end)
    (Schema.searches v.schema);
  pa, pt

let close (pt : part) = close_spool pt.sp

(* the section's bytes into a writer: f bytes off len *)
let emit (pt : part) f =
  if pt.props <> [] then begin
    let h = head pt in
    f (Buffer.to_bytes h) 0 (Buffer.length h);
    iter_spool pt.sp f
  end
