(* The entries of a full-text index, the same in memory (the delta) and on disk (the runs' search sections).

   A document is a thing's field: every value of a searchable property p that the thing holds, the values in the
   order of their bytes, joined with a gap of [gap] positions (so that no phrase spans two values). Its analysis
   (Analyze.iter) gives, for each term t it holds, an entry (t, thing) with a payload: tf, the term's occurrences;
   dl, the document's indexed words; and the positions of t. One more entry, under the pseudo-term "" (the norm),
   says that the thing has a document, with dl: so the documents of a view are counted (N) and their lengths summed
   from the entries of "" as any term's are. And for each word of the document as it was written (folded, before
   stemming: Analyze's word), an entry under the pseudo-term "\001" ^ word ^ "\000" ^ its term, payload "\000": so
   the words that start with a prefix (typeahead), or are within a few edits of a word (fuzzy), are a stretch or a
   walk of the dictionary, and a word is the view's exactly as a term is (no word of a document gone since).

   The entries are kept as the facts are (Store): each run of the view adds entries (part a) and retracts entries of
   the runs below it (part t), never an entry absent below nor one present below with the same payload; the delta
   holds, for each thing whose field changed since the last merge, its entries in the view against those of the runs.
   So a view's entries of t are found by taking, for each thing, the newest place that holds an entry of (t, thing):
   an addition gives the thing's payload, a retraction hides it; and the number of documents that hold t (df) is a
   sum of exact counts. A score at a view is then a function of the view alone, whatever its runs are. *)

let gap = 100

(* ---- payloads ---- *)

(* A payload coded as varints: tf, dl, then each position's gap from the one before it (the first: its position).
   The norm's: dl alone. Two entries are the same when their payloads are the same bytes. *)
let put_varint b n = Codec.put_varint b n

let payload ~tf ~dl (positions : int array) =
  let b = Buffer.create (4 + tf) in
  put_varint b tf;
  put_varint b dl;
  let last = ref 0 in
  Array.iter (fun p -> put_varint b (p - !last); last := p) positions;
  Buffer.contents b

let norm_payload dl = let b = Buffer.create 4 in put_varint b dl; Buffer.contents b

let get_varint (s : string) (i : int ref) =
  let x = ref 0 and sh = ref 0 and go = ref true in
  while !go do
    let c = Char.code (String.unsafe_get s !i) in
    incr i;
    x := !x lor ((c land 0x7f) lsl !sh);
    sh := !sh + 7;
    if c < 0x80 then go := false
  done;
  !x

(* tf and dl of a term's payload *)
let tf_dl (s : string) = let i = ref 0 in let tf = get_varint s i in let dl = get_varint s i in tf, dl

let norm_dl (s : string) = let i = ref 0 in get_varint s i

(* the positions of a term's payload, into [out] from [at]; returns the next free index *)
let positions_into (s : string) (out : int array) at =
  let i = ref 0 in
  let tf = get_varint s i in
  ignore (get_varint s i);
  let p = ref 0 in
  for k = 0 to tf - 1 do
    p := !p + get_varint s i;
    out.(at + k) <- !p
  done;
  at + tf

(* ---- documents ---- *)

type doc = {
  dl : int;  (* the indexed words *)
  terms : string array;  (* sorted by bytes, "" (the norm) first *)
  pays : string array;  (* each term's payload *)
}

let no_doc = { dl = 0; terms = [||]; pays = [||] }

(* a word's pseudo-term, and back: its word and its term *)
let word_key word term = "\001" ^ word ^ "\000" ^ term
let is_word t = String.length t > 0 && t.[0] = '\001'
let word_payload = "\000"

let word_parts k =
  match String.index_from_opt k 1 '\000' with
  | Some i -> String.sub k 1 (i - 1), String.sub k (i + 1) (String.length k - i - 1)
  | None -> String.sub k 1 (String.length k - 1), ""

(* tf and dl of any entry's payload: a term's, the norm's (tf 0), a word's (0 and 0) *)
let counts t (p : string) =
  if t = "" then (let i = ref 0 in 0, get_varint p i) else if is_word t then 0, 0 else (let i = ref 0 in let tf = get_varint p i in tf, get_varint p i)

(* The document of a field: its values, any order (they are sorted here). [None] when the thing has no value. *)
let analyze lang (values : string list) =
  match values with
  | [] -> None
  | _ ->
    let values = List.sort String.compare values in
    let pos = Hashtbl.create 64 and words = Hashtbl.create 64 in
    let base = ref 0 and dl = ref 0 in
    List.iter
      (fun v ->
        let used =
          Analyze.iter lang v (fun ~pos:p ~start:_ ~stop:_ ~term ~word ->
              if term <> "" then begin
                incr dl;
                (match Hashtbl.find_opt pos term with
                 | Some l -> Hashtbl.replace pos term ((!base + p) :: l)
                 | None -> Hashtbl.add pos term [ !base + p ]);
                if word <> "" then Hashtbl.replace words (word_key word term) ()
              end)
        in
        base := !base + used + gap)
      values;
    let terms = Array.of_list (Hashtbl.fold (fun t _ acc -> t :: acc) pos (Hashtbl.fold (fun w () acc -> w :: acc) words [])) in
    Array.sort String.compare terms;
    let n = Array.length terms in
    let ts = Array.make (n + 1) "" and ps = Array.make (n + 1) (norm_payload !dl) in
    Array.iteri
      (fun i t ->
        ts.(i + 1) <- t;
        if is_word t then ps.(i + 1) <- word_payload
        else begin
          let l = Array.of_list (List.rev (Hashtbl.find pos t)) in
          ps.(i + 1) <- payload ~tf:(Array.length l) ~dl:!dl l
        end)
      terms;
    Some { dl = !dl; terms = ts; pays = ps }

(* the payload of term t in a document, "" when it lacks it: a binary search *)
let find_pay (d : doc) t =
  let lo = ref 0 and hi = ref (Array.length d.terms) in
  while !lo < !hi do
    let m = (!lo + !hi) lsr 1 in
    if String.compare d.terms.(m) t < 0 then lo := m + 1 else hi := m
  done;
  if !lo < Array.length d.terms && d.terms.(!lo) = t then d.pays.(!lo) else ""

(* ---- a term's list, as the runs code it ----
   n | the things (a Pack column: frames of reference or deltas, a block of 128) | tf | dl | P, the positions | each
   posting's positions as gaps (a Pack column of P ints), the first of each posting its position. The norm's list
   has tf 0 and no position. *)

type plist = {
  n : int;
  things : int array;
  tf : int array;
  dl : int array;
  mutable pstart : int array;  (* n + 1: the first position of each posting in [pos]; empty until decoded *)
  mutable pos : int array;
  src : Bytes.t;  (* the coded list, for its positions *)
  at : int;  (* where its positions start in [src], -1 when they are held already *)
}

let empty_list = { n = 0; things = [||]; tf = [||]; dl = [||]; pstart = [| 0 |]; pos = [||]; src = Bytes.empty; at = -1 }

let encode_list (b : Buffer.t) n ~(thing : int -> int) ~(tf : int -> int) ~(dl : int -> int) ~(pos : int -> int -> int) =
  Codec.put_varint b n;
  Pack.put_ints b n thing;
  Pack.put_ints b n tf;
  Pack.put_ints b n dl;
  let p = ref 0 in
  for i = 0 to n - 1 do p := !p + tf i done;
  Codec.put_varint b !p;
  if !p > 0 then begin
    (* the gaps of every posting's positions, in one column *)
    let gaps = Array.make !p 0 and k = ref 0 in
    for i = 0 to n - 1 do
      let last = ref 0 in
      for j = 0 to tf i - 1 do
        let x = pos i j in
        gaps.(!k) <- x - !last;
        last := x;
        incr k
      done
    done;
    Pack.put_ints b !p (Array.get gaps)
  end

(* raises Codec.Short on bytes that are not a list *)
let decode_list (src : Bytes.t) off len =
  let r = Codec.reader src off len in
  let n = Codec.get_varint r in
  if n > len * 8 then raise Codec.Short;
  let things = Array.make n 0 and tf = Array.make n 0 and dl = Array.make n 0 in
  Pack.get_ints r n things 0;
  Pack.get_ints r n tf 0;
  Pack.get_ints r n dl 0;
  { n; things; tf; dl; pstart = [||]; pos = [||]; src; at = r.pos }

let positions (l : plist) =
  if Array.length l.pstart = 0 then begin
    let ps = Array.make (l.n + 1) 0 in
    for i = 0 to l.n - 1 do ps.(i + 1) <- ps.(i) + l.tf.(i) done;
    let p = ps.(l.n) in
    let pos = Array.make p 0 in
    if p > 0 && l.at >= 0 then begin
      let r = Codec.reader l.src l.at (Bytes.length l.src - l.at) in
      let np = Codec.get_varint r in
      if np <> p then raise Codec.Short;
      Pack.get_ints r p pos 0;
      for i = 0 to l.n - 1 do
        for j = ps.(i) + 1 to ps.(i + 1) - 1 do pos.(j) <- pos.(j) + pos.(j - 1) done
      done
    end;
    l.pstart <- ps;
    l.pos <- pos
  end

(* ---- the delta's entries of a property ---- *)

module SMap = Map.Make (String)
module IMap = Map.Make (Int)

(* an entry of the delta: the payload in the view and in the runs, "" when absent there; never both equal *)
type ent = { vp : string; rp : string }

type dterm = {
  na : int;  (* entries with a payload in the view *)
  nt : int;  (* entries with a payload in the runs *)
  fe : ent IMap.t;  (* by thing *)
}

type dprop = {
  lang : Analyze.lang;
  terms : dterm SMap.t;
  docs : (doc option * doc option) IMap.t;  (* by thing whose field changed: its document in the runs, in the view *)
  nent : int;  (* the entries of [terms]: what the delta's size counts *)
  ndocs : int;  (* documents in the view minus documents in the runs, of the things of [docs] *)
  nsum : int;  (* the same for the sum of their dl *)
}

let dprop lang = { lang; terms = SMap.empty; docs = IMap.empty; nent = 0; ndocs = 0; nsum = 0 }

let set_entry terms e t vp rp nent =
  let dt = match SMap.find_opt t terms with Some d -> d | None -> { na = 0; nt = 0; fe = IMap.empty } in
  let old = IMap.find_opt e dt.fe in
  let na = dt.na - (match old with Some o when o.vp <> "" -> 1 | _ -> 0) + if vp <> "" && vp <> rp then 1 else 0 in
  let nt = dt.nt - (match old with Some o when o.rp <> "" -> 1 | _ -> 0) + if rp <> "" && vp <> rp then 1 else 0 in
  let fe, d = if vp = rp then IMap.remove e dt.fe, (if old = None then 0 else -1) else IMap.add e { vp; rp } dt.fe, (if old = None then 1 else 0) in
  let terms = if IMap.is_empty fe then SMap.remove t terms else SMap.add t { na; nt; fe } terms in
  terms, nent + d

(* Thing e's field became [vdoc] in the view. [rdoc ()] is its document in the runs, asked only the first time the
   delta sees e. Returns the property's delta and the entries changed. An entry (t, e) is (its payload in the view,
   in the runs) when they differ, and none when they agree; the norm's entries' dl summed in [nsum] (an entry's
   share is its view's dl minus its runs', 0 when it has none: the two agree). *)
let update (pd : dprop) e ~(rdoc : unit -> doc option) (vdoc : doc option) =
  let first = not (IMap.mem e pd.docs) in
  let r, old =
    match IMap.find_opt e pd.docs with
    | Some (r, v) -> r, v
    | None -> let r = rdoc () in r, r
  in
  let get = function Some d -> d | None -> no_doc in
  let rd = get r and od = get old and nd = get vdoc in
  let terms = ref pd.terms and nent = ref pd.nent and changed = ref 0 in
  let touch t =
    let vp = find_pay nd t in
    let ov = find_pay od t in
    if first || vp <> ov then begin
      let ts, ne = set_entry !terms e t vp (find_pay rd t) !nent in
      terms := ts;
      nent := ne;
      if vp <> ov then incr changed
    end
  in
  (* the terms of the old and the new document of the view, each once (at the first change the old is the runs') *)
  let i = ref 0 and j = ref 0 in
  let a = od.terms and b = nd.terms in
  while !i < Array.length a || !j < Array.length b do
    if !j >= Array.length b || (!i < Array.length a && String.compare a.(!i) b.(!j) < 0) then (touch a.(!i); incr i)
    else if !i >= Array.length a || String.compare b.(!j) a.(!i) < 0 then (touch b.(!j); incr j)
    else (touch a.(!i); incr i; incr j)
  done;
  let same = match r, vdoc with None, None -> true | Some x, Some y -> x.terms = y.terms && x.pays = y.pays | _ -> false in
  let docs = if same then IMap.remove e pd.docs else IMap.add e (r, vdoc) pd.docs in
  let dlv = function Some (d : doc) -> d.dl | None -> 0 in
  let ndocs = pd.ndocs + (if vdoc <> None then 1 else 0) - if old <> None then 1 else 0 in
  { pd with terms = !terms; docs; nent = !nent; nsum = pd.nsum + dlv vdoc - dlv old; ndocs }, !changed

(* the delta's count of term t: entries in the view minus entries in the runs *)
let dcount (pd : dprop) t = match SMap.find_opt t pd.terms with Some d -> d.na - d.nt | None -> 0
