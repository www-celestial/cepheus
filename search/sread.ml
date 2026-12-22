(* The search entries of a view, read: its runs' search sections (run format 11, their layout below; Sbuild writes
   them) and the delta's entries (Store's views hold them, Search_hook's shapes), for a Match (Search), a merge (Sbuild)
   and the tests. The plugin's alone: a program that never searches maps none of it. *)

open Store

(* ---- the runs' search sections ----

   A part's search section (at o_search, to len; empty before format 11, and when no property is searchable):
     0   q u64, the properties it indexes | 8  H u64, the byte of its body from the section's start
     16  q entries of 8 u64, by property: p | its analyzer's code | the analyzer's version | segments m | the byte of
         its first segment's entry from the section's start | 0 | 0 | 0; then the segments' entries, 8 u64 each:
         terms T | term blocks B | the byte of their directory (from the body) | its least thing | its greatest
         thing | 0 | 0 | 0
     H   the body: each segment's term blocks, then their directory (B u64: each block's byte from the body).
   A term block holds up to 64 terms in byte order: count c | the records' bytes | c records, each a term coded from
   the one before it (the bytes it shares with it, then the rest: varint, varint, bytes; the block's first shares
   none), its entries n, a sum (the dl of its entries for the norm "", their tf otherwise) and its list's bytes (three
   varints) | the c lists, one after the other (Postings.encode_list). The words of the documents are terms of
   their own (Postings.word_key: "\001" first, so they sort before the others). The segments of a part hold
   increasing, disjoint ranges of things, so a term's entries in a part are its lists in the segments' order. *)

let term_block = 64

(* bytes [off, off + len) of a part, copied through the cache *)
let read_bytes b off len =
  let r = Bytes.create len in
  let i = ref 0 in
  while !i < len do
    let o = off + !i in
    let f = framec b o in
    let at = o land Pages.mask in
    let m = min (len - !i) (Pages.size - at) in
    Bytes.blit f at r !i m;
    i := !i + m
  done;
  r

let cvarint b (pos : int ref) =
  let x = ref 0 and sh = ref 0 and go = ref true in
  while !go do
    let c = cbyte b !pos in
    incr pos;
    x := !x lor ((c land 0x7f) lsl !sh);
    sh := !sh + 7;
    if c < 0x80 || !sh > 63 then go := false
  done;
  !x

let sr_q b = Array.length b.srch / search_words

(* the byte of a part's search body *)
let sr_body b = b.o_search + b.srch.(Array.length b.srch - 1)

(* the index of p's entry in a part's search section, -1 when it has none *)
let sr_find b p =
  let q = sr_q b in
  let lo = ref 0 and hi = ref q in
  while !lo < !hi do
    let m = (!lo + !hi) lsr 1 in
    if b.srch.(search_words * m) < p then lo := m + 1 else hi := m
  done;
  if !lo < q && b.srch.(search_words * !lo) = p then !lo else -1

let sr_entry b k i = b.srch.((search_words * k) + i)
let sr_segments b k = sr_entry b k 3
let sr_seg b k j i = ci64 b (b.o_search + sr_entry b k 4 + (64 * j) + (8 * i))

(* a block of front-coded strings at byte x: its strings, and for terms ([fields]) three varints after each (n, sum,
   the list's bytes) and the byte where its lists start *)
type sblock = { strs : string array; nums : int array; lists : int }

let read_coded b (pos : int ref) (prev : string) =
  let shared = cvarint b pos in
  let rest = cvarint b pos in
  if shared > String.length prev then invalid_arg "Sread.read_coded";
  let s = Bytes.create (shared + rest) in
  Bytes.blit_string prev 0 s 0 shared;
  Bytes.blit (read_bytes b !pos rest) 0 s shared rest;
  pos := !pos + rest;
  Bytes.unsafe_to_string s

let decode_block b x ~fields =
  let pos = ref x in
  let c = cvarint b pos in
  let recbytes = if fields then cvarint b pos else 0 in
  let start = !pos in
  let strs = Array.make c "" and nums = Array.make (if fields then 3 * c else 0) 0 in
  let prev = ref "" in
  for i = 0 to c - 1 do
    let s = read_coded b pos !prev in
    strs.(i) <- s;
    prev := s;
    if fields then begin
      nums.(3 * i) <- cvarint b pos;
      nums.((3 * i) + 1) <- cvarint b pos;
      nums.((3 * i) + 2) <- cvarint b pos
    end
  done;
  { strs; nums; lists = (if fields then start + recbytes else !pos) }

(* the first string of a block: its first record shares nothing *)
let block_first b x ~fields =
  let pos = ref x in
  ignore (cvarint b pos);
  if fields then ignore (cvarint b pos);
  ignore (cvarint b pos);
  let rest = cvarint b pos in
  Bytes.unsafe_to_string (read_bytes b !pos rest)

(* the last block of a directory (at byte dir, of nb blocks, bytes from [body]) whose first string is at most s, -1
   when s comes before them all *)
let block_of b body dir nb s ~fields =
  let lo = ref 0 and hi = ref nb in
  while !lo < !hi do
    let m = (!lo + !hi) lsr 1 in
    if String.compare (block_first b (body + ci64 b (dir + (8 * m))) ~fields) s <= 0 then lo := m + 1 else hi := m
  done;
  !lo - 1

(* term t in segment j of entry k: (n, sum, the list's byte, its length) *)
let sr_term b k j t =
  let body = sr_body b in
  let nb = sr_seg b k j 1 and dir = body + sr_seg b k j 2 in
  let q = block_of b body dir nb t ~fields:true in
  if q < 0 then None
  else begin
    let blk = decode_block b (body + ci64 b (dir + (8 * q))) ~fields:true in
    let off = ref blk.lists and r = ref None in
    Array.iteri
      (fun i s ->
        if !r = None then begin
          let len = blk.nums.((3 * i) + 2) in
          if s = t then r := Some (blk.nums.(3 * i), blk.nums.((3 * i) + 1), !off, len);
          off := !off + len
        end)
      blk.strs;
    !r
  end

(* the counts of t in a part's entry k: entries, sum *)
let part_counts b k t =
  let n = ref 0 and s = ref 0 in
  for j = 0 to sr_segments b k - 1 do
    match sr_term b k j t with Some (a, c, _, _) -> n := !n + a; s := !s + c | None -> ()
  done;
  !n, !s

(* The things a list of either part of a run may name, at most: an entry added or retracted is a document changed by the
   run, so by one of its facts, whose thing has a row in one of the two parts (both counts are in memory; the highest
   thing's number, a.ne, says nothing in a database of many things). Part t alone is no bound: a value added to a field
   of many retracts the entries of its old document, and no fact *)
let most_things (r : run) = r.a.k + r.t.k

(* t's list in a part's entry k, its segments' lists one after the other; [things]: the most things its run may have
   entries of. Raises Codec.Short on a list that is not one, or not of the entries its record counts *)
let part_list b k t ~things =
  let ls = ref [] in
  for j = sr_segments b k - 1 downto 0 do
    match sr_term b k j t with
    | Some (n, _, off, len) ->
      let l = Postings.decode_list ~word:(Postings.is_word t) ~things (read_bytes b off len) 0 len in
      if l.n <> n then raise Codec.Short;
      ls := l :: !ls
    | None -> ()
  done;
  match !ls with
  | [] -> Postings.empty_list
  | [ l ] -> l
  | ls ->
    let n = List.fold_left (fun n (l : Postings.plist) -> n + l.n) 0 ls in
    let things = Array.make n 0 and tf = Array.make n 0 and dl = Array.make n 0 in
    let at = ref 0 in
    List.iter (fun (l : Postings.plist) -> Postings.positions l; Array.blit l.things 0 things !at l.n; Array.blit l.tf 0 tf !at l.n; Array.blit l.dl 0 dl !at l.n; at := !at + l.n) ls;
    let pos = Array.concat (List.map (fun (l : Postings.plist) -> l.pos) ls) in
    let pstart = Array.make (n + 1) 0 in
    for i = 0 to n - 1 do pstart.(i + 1) <- pstart.(i) + tf.(i) done;
    { Postings.n; things; tf; dl; pstart; pos; src = Bytes.empty; at = -1 }

(* [f] on each list of a part's entry k: its term, its entries' count and sum as the term's record says them, its bytes *)
let iter_lists b k f =
  let body = sr_body b in
  for j = 0 to sr_segments b k - 1 do
    let dir = body + sr_seg b k j 2 in
    for q = 0 to sr_seg b k j 1 - 1 do
      let blk = decode_block b (body + ci64 b (dir + (8 * q))) ~fields:true in
      let off = ref blk.lists in
      Array.iteri
        (fun i t ->
          let len = blk.nums.((3 * i) + 2) in
          f t blk.nums.(3 * i) blk.nums.((3 * i) + 1) (read_bytes b !off len);
          off := !off + len)
        blk.strs
    done
  done

(* Does every run of v hold p's entries in [lang] at this version (each run written while p was searchable in it):
   then a search reads them; else it reads p's facts *)
let search_ready v p lang =
  let code = Lang.code lang in
  Array.for_all
    (fun r ->
      let k = sr_find r.a p in
      (* part t's entry may be missing: a bottom run's, rebuilt, retracts nothing *)
      k >= 0 && sr_entry r.a k 1 = code && sr_entry r.a k 2 = Lang.version
      && (let k = sr_find r.t p in k < 0 || (sr_entry r.t k 1 = code && sr_entry r.t k 2 = Lang.version)))
    v.runs

(* The properties whose entries a question could not read, on the runs of its view (Store.run.unread): searches read
   their texts, and a merge that takes one of these runs copies none of their entries (Sbuild). In memory alone: after
   a restart, or once a merge under way has copied the entries, the next question that meets them marks them again. *)
let unread_in (r : run) p = match Atomic.get r.unread with [] -> false | l -> List.mem p l
let unread v p = Array.exists (fun r -> unread_in r p) v.runs

(* p marked on every run of v (which of them does not read is not known); true for one alone of the questions that
   mark the same runs at once *)
let mark_unread v p =
  let rec add (r : run) =
    let l = Atomic.get r.unread in
    (not (List.mem p l)) && (Atomic.compare_and_set r.unread l (p :: l) || add r)
  in
  Array.fold_left (fun _ r -> add r) false v.runs

let delta_search v p = IM.find_opt p v.delta.dft

(* the documents that hold t in v (df), and for the norm "" the documents (N) and the sum of their dl *)
let search_count v p t =
  let n = ref 0 and s = ref 0 in
  Array.iter
    (fun r ->
      let k = sr_find r.a p in
      if k >= 0 then (let a, c = part_counts r.a k t in n := !n + a; s := !s + c);
      let k = sr_find r.t p in
      if k >= 0 then (let a, c = part_counts r.t k t in n := !n - a; s := !s - c))
    v.runs;
  (match delta_search v p with
   | Some pd ->
     n := !n + Postings.dcount pd t;
     if t = "" then s := !s + pd.nsum
     else (
       match Postings.SMap.find_opt t pd.terms with
       | Some dt ->
         Postings.IMap.iter
           (fun _ (x : Postings.ent) -> s := !s + (if x.vp <> "" then fst (Postings.counts t x.vp) else 0) - if x.rp <> "" then fst (Postings.counts t x.rp) else 0)
           dt.fe
       | None -> ())
   | None -> ());
  !n, !s

(* The entries of t in v: for each thing, the newest place that holds (t, thing) decides (the delta, then each run's
   additions, then its retractions): an addition gives its payload, a retraction hides it. With [positions], the
   positions of each one. *)
let search_list v p t ~positions =
  let rs = v.runs in
  let srcs = ref [] in
  (* newest first: the delta's, as a list of its own whose hidden things have tf -1 *)
  (match delta_search v p with
   | Some pd -> (
     match Postings.SMap.find_opt t pd.terms with
     | Some dt ->
       let n = Postings.IMap.cardinal dt.fe in
       let things = Array.make n 0 and tf = Array.make n 0 and dl = Array.make n 0 and pays = Array.make n "" in
       let i = ref 0 in
       Postings.IMap.iter
         (fun e (x : Postings.ent) ->
           things.(!i) <- e;
           pays.(!i) <- x.vp;
           (if x.vp = "" then tf.(!i) <- -1 else (let a, b = Postings.counts t x.vp in tf.(!i) <- a; dl.(!i) <- b));
           incr i)
         dt.fe;
       let l = { Postings.n; things; tf; dl; pstart = [||]; pos = [||]; src = Bytes.empty; at = -1 } in
       if positions then begin
         let ps = Array.make (n + 1) 0 in
         for j = 0 to n - 1 do ps.(j + 1) <- ps.(j) + max 0 tf.(j) done;
         let pos = Array.make ps.(n) 0 in
         for j = 0 to n - 1 do if tf.(j) > 0 then ignore (Postings.positions_into pays.(j) pos ps.(j)) done;
         l.pstart <- ps;
         l.pos <- pos
       end;
       srcs := [ l, true ]
     | None -> ())
   | None -> ());
  Array.iter
    (fun r ->
      let most = most_things r in
      let k = sr_find r.a p in
      if k >= 0 then (let l = part_list r.a k t ~things:most in if l.n > 0 then srcs := (l, true) :: !srcs);
      let k = sr_find r.t p in
      if k >= 0 then (let l = part_list r.t k t ~things:most in if l.n > 0 then srcs := (l, false) :: !srcs))
    rs;
  let srcs = Array.of_list (List.rev !srcs) in
  let ns = Array.length srcs in
  if positions then Array.iter (fun ((l : Postings.plist), _) -> Postings.positions l) srcs;
  if ns = 1 && snd srcs.(0) && not (Array.exists (fun x -> x < 0) (fst srcs.(0)).tf) then fst srcs.(0)
  else if ns = 0 then Postings.empty_list
  else begin
    let cap = Array.fold_left (fun n ((l : Postings.plist), add) -> if add then n + l.n else n) 0 srcs in
    let things = Array.make cap 0 and tf = Array.make cap 0 and dl = Array.make cap 0 and from = Array.make cap 0 in
    let cur = Array.make ns 0 and m = ref 0 in
    let go = ref true in
    while !go do
      (* the least thing at a head *)
      let lo = ref max_int in
      for s = 0 to ns - 1 do
        let (l : Postings.plist), _ = srcs.(s) in
        if cur.(s) < l.n && l.things.(cur.(s)) < !lo then lo := l.things.(cur.(s))
      done;
      if !lo = max_int then go := false
      else begin
        let decided = ref false in
        for s = 0 to ns - 1 do
          let (l : Postings.plist), add = srcs.(s) in
          let i = cur.(s) in
          if i < l.n && l.things.(i) = !lo then begin
            if not !decided then begin
              decided := true;
              if add && l.tf.(i) >= 0 then begin
                things.(!m) <- !lo;
                tf.(!m) <- l.tf.(i);
                dl.(!m) <- l.dl.(i);
                from.(!m) <- (s lsl 40) lor i;
                incr m
              end
            end;
            cur.(s) <- i + 1
          end
        done
      end
    done;
    let n = !m in
    let l = { Postings.n; things = Array.sub things 0 n; tf = Array.sub tf 0 n; dl = Array.sub dl 0 n; pstart = [||]; pos = [||]; src = Bytes.empty; at = -1 } in
    if positions then begin
      let ps = Array.make (n + 1) 0 in
      for j = 0 to n - 1 do ps.(j + 1) <- ps.(j) + l.tf.(j) done;
      let pos = Array.make ps.(n) 0 in
      for j = 0 to n - 1 do
        let s = from.(j) lsr 40 and i = from.(j) land ((1 lsl 40) - 1) in
        let (x : Postings.plist), _ = srcs.(s) in
        Array.blit x.pos x.pstart.(i) pos ps.(j) l.tf.(j)
      done;
      l.pstart <- ps;
      l.pos <- pos
    end;
    l
  end

(* The words read for a prefix in each run's segment and in the delta, at most: a prefix of one or two letters stands
   for the most frequent of the first ones in byte order *)
let prefix_scan = 16_384

(* The words of p's documents in v that start with [pre], with their terms, each once, at most [limit], the most
   frequent first: the pseudo-terms of words (Postings.word_key) from each run's part a and the delta, a stretch of
   their dictionaries found by a binary search (at most [prefix_scan] words of each), ranked by their entries there
   (read from the dictionary's records, summed), each kept when the view's count of it is above 0 (a word of a
   document gone since is no longer the view's). *)
let search_words v p pre ~limit =
  let key = "\001" ^ pre in
  let n = String.length key in
  let starts s = String.length s >= n && String.sub s 0 n = key in
  let counts = Hashtbl.create 256 in
  let add w c = Hashtbl.replace counts w (c + Option.value (Hashtbl.find_opt counts w) ~default:0) in
  Array.iter
    (fun r ->
      let b = r.a in
      let k = sr_find b p in
      if k >= 0 then begin
        let body = sr_body b in
        for j = 0 to sr_segments b k - 1 do
          let nb = sr_seg b k j 1 and dir = body + sr_seg b k j 2 in
          let q = ref (max 0 (block_of b body dir nb key ~fields:true)) and stop = ref false and count = ref 0 in
          while (not !stop) && !q < nb && !count < prefix_scan do
            let blk = decode_block b (body + ci64 b (dir + (8 * !q))) ~fields:true in
            Array.iteri (fun i s -> if starts s then (add s blk.nums.(3 * i); incr count) else if String.compare s key > 0 then stop := true) blk.strs;
            incr q
          done
        done
      end)
    v.runs;
  (match delta_search v p with
   | Some pd ->
     let n = ref 0 in
     let rec go sq =
       match sq () with
       | Seq.Cons ((w, (dt : Postings.dterm)), rest) when starts w && !n < prefix_scan -> if dt.na > 0 then add w dt.na; incr n; go rest
       | _ -> ()
     in
     go (Postings.SMap.to_seq_from key pd.terms)
   | None -> ());
  let ranked = List.sort (fun (w, a) (w', b) -> if a <> b then compare b a else String.compare w w') (Hashtbl.fold (fun w c acc -> (w, c) :: acc) counts []) in
  (* the live ones among the most frequent, twice the limit looked at (a word gone since its run was written) *)
  let live = List.filter (fun (w, _) -> fst (search_count v p w) > 0) (List.filteri (fun i _ -> i < 2 * limit) ranked) in
  List.map (fun (w, _) -> Postings.word_parts w) (List.filteri (fun i _ -> i < limit) live)

let delta_words : (Postings.dterm Postings.SMap.t * string array) option Atomic.t = Atomic.make None

(* The words of p's documents in v, for an automaton's walk: for each run's part a segment and the delta, the count
   of its words and the word and term of an index (a run's term blocks decoded as the walk reads them: its words'
   pseudo-terms are one stretch of its dictionary). A superset: a word found is kept when the view's count of it is
   above 0 (Search). *)
let search_word_lists v p =
  let lists = ref [] in
  Array.iter
    (fun r ->
      let b = r.a in
      let k = sr_find b p in
      if k >= 0 then begin
        let body = sr_body b in
        for j = 0 to sr_segments b k - 1 do
          let nb = sr_seg b k j 1 and dir = body + sr_seg b k j 2 and nt = sr_seg b k j 0 in
          (* the index of the first term at or after s *)
          let index s =
            let q = block_of b body dir nb s ~fields:true in
            if q < 0 then 0
            else begin
              let blk = decode_block b (body + ci64 b (dir + (8 * q))) ~fields:true in
              let i = ref 0 in
              while !i < Array.length blk.strs && String.compare blk.strs.(!i) s < 0 do incr i done;
              (q * term_block) + !i
            end
          in
          let i0 = index "\001" and i1 = min nt (index "\002") in
          if i1 > i0 then begin
            (* the blocks a walk decoded, direct-mapped by their number (its seeks come back to the blocks they
               crossed) *)
            let cq = Array.make 256 (-1) and cs = Array.make 256 [||] in
            let get i =
              let i = i0 + i in
              let q = i / term_block in
              let k = q land 255 in
              let strs =
                if cq.(k) = q then cs.(k)
                else (let x = (decode_block b (body + ci64 b (dir + (8 * q))) ~fields:true).strs in cq.(k) <- q; cs.(k) <- x; x)
              in
              strs.(i mod term_block)
            in
            (* the first index from lo whose word is at least w: the last block whose first word is at most w, by a
               binary search of the blocks' first words (read whole: a block's first record shares nothing), then
               that block's words *)
            let seek lo w =
              let key = "\001" ^ w in
              let q0 = (i0 + lo) / term_block and q1 = (i1 - 1) / term_block in
              let a = ref q0 and z = ref (q1 + 1) in
              while !a < !z do
                let m = (!a + !z) lsr 1 in
                if String.compare (block_first b (body + ci64 b (dir + (8 * m))) ~fields:true) key <= 0 then a := m + 1 else z := m
              done;
              let q = max q0 (!a - 1) in
              let i = ref (max (i0 + lo) (q * term_block)) in
              let stop = min i1 ((q + 1) * term_block) in
              while !i < stop && String.compare (get (!i - i0)) key < 0 do incr i done;
              !i - i0
            in
            lists := (i1 - i0, (fun i -> Postings.key_word (get i)), (fun i -> Postings.word_parts (get i)), Some seek) :: !lists
          end
        done
      end)
    v.runs;
  (match delta_search v p with
   | Some pd ->
     (* the delta's words in an array, made once a delta's entries (the next questions on the view read it again) *)
     let a =
       match Atomic.get delta_words with
       | Some (terms, a) when terms == pd.terms -> a
       | _ ->
         let rec take sq acc = match sq () with Seq.Cons ((w, (dt : Postings.dterm)), rest) when Postings.is_word w -> take rest (if dt.na > 0 then w :: acc else acc) | _ -> List.rev acc in
         let a = Array.of_list (take (Postings.SMap.to_seq_from "\001" pd.terms) []) in
         Atomic.set delta_words (Some (pd.terms, a));
         a
     in
     if Array.length a > 0 then lists := (Array.length a, (fun i -> Postings.key_word a.(i)), (fun i -> Postings.word_parts a.(i)), None) :: !lists
   | None -> ());
  !lists
