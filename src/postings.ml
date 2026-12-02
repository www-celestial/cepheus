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

(* a word's pseudo-term, and back: its word and its term. The term is coded from the word: the bytes it shares with
   the word's start (one byte, at most 255), then the rest ("parlait" and "parl": 4 and nothing), so that a key costs
   the word and two bytes *)
let word_key word term =
  let n = min 255 (min (String.length word) (String.length term)) in
  let k = ref 0 in
  while !k < n && word.[!k] = term.[!k] do incr k done;
  let rest = String.length term - !k in
  let b = Bytes.create (String.length word + 3 + rest) in
  Bytes.set b 0 '\001';
  Bytes.blit_string word 0 b 1 (String.length word);
  Bytes.set b (1 + String.length word) '\000';
  Bytes.set b (2 + String.length word) (Char.chr !k);
  Bytes.blit_string term !k b (3 + String.length word) rest;
  Bytes.unsafe_to_string b

let is_word t = String.length t > 0 && t.[0] = '\001'

(* a word's key's word alone (its term not made again): what an automaton's walk reads *)
let key_word key =
  match String.index_from_opt key 1 '\000' with
  | Some i -> String.sub key 1 (i - 1)
  | None -> String.sub key 1 (String.length key - 1)
let word_payload = "\000"

let word_parts key =
  match String.index_from_opt key 1 '\000' with
  | Some i when i + 1 < String.length key ->
    let word = String.sub key 1 (i - 1) in
    let k = Char.code key.[i + 1] in
    word, String.sub word 0 (min k (String.length word)) ^ String.sub key (i + 2) (String.length key - i - 2)
  | _ -> String.sub key 1 (String.length key - 1), ""

(* tf and dl of any entry's payload: a term's, the norm's (tf 0), a word's (0 and 0) *)
let counts t (p : string) =
  if t = "" then (let i = ref 0 in 0, get_varint p i) else if is_word t then 0, 0 else (let i = ref 0 in let tf = get_varint p i in tf, get_varint p i)

(* The document of a field: its values, any order (they are sorted here). [None] when the thing has no value. *)
(* a term of a document under way: its positions, and the words (as written, folded) that gave it *)
type acc = { mutable ps : int array; mutable np : int; mutable ws : string list }

(* a field's terms into [tab] (empty): each term's positions and words; returns dl and the words' count *)
let table lang (values : string list) (tab : (string, acc) Hashtbl.t) =
    let values = match values with [ _ ] -> values | _ -> List.sort String.compare values in
    let base = ref 0 and dl = ref 0 and nw = ref 0 in
    List.iter
      (fun v ->
        let used =
          Analyze.iter lang v (fun ~pos:p ~start:_ ~stop:_ ~term ~word ->
              if term <> "" then begin
                incr dl;
                let a = match Hashtbl.find_opt tab term with Some a -> a | None -> let a = { ps = Array.make 2 0; np = 0; ws = [] } in Hashtbl.add tab term a; a in
                if a.np = Array.length a.ps then (let b = Array.make (2 * a.np) 0 in Array.blit a.ps 0 b 0 a.np; a.ps <- b);
                a.ps.(a.np) <- !base + p;
                a.np <- a.np + 1;
                (* a word once a term: most terms come from one word, compared physically first (the analyzer's
                   cache gives the same string for the same word) *)
                if word <> "" && not (List.exists (fun w -> w == word || String.equal w word) a.ws) then (a.ws <- word :: a.ws; incr nw)
              end)
        in
        base := !base + used + gap)
      values;
    !dl, !nw

let analyze lang (values : string list) =
  match values with
  | [] -> None
  | _ ->
    let tab : (string, acc) Hashtbl.t = Hashtbl.create 64 in
    let dl, nw = table lang values tab in
    let dl = ref dl and nw = ref nw in
    let n = Hashtbl.length tab in
    let ts = Array.make (n + !nw + 1) "" and ps = Array.make (n + !nw + 1) "" in
    ps.(0) <- norm_payload !dl;
    let k = ref 1 and b = Buffer.create 64 in
    Hashtbl.iter
      (fun t a ->
        Buffer.clear b;
        put_varint b a.np;
        put_varint b !dl;
        let last = ref 0 in
        for i = 0 to a.np - 1 do let x = a.ps.(i) in put_varint b (x - !last); last := x done;
        ts.(!k) <- t;
        ps.(!k) <- Buffer.contents b;
        incr k;
        List.iter (fun w -> ts.(!k) <- word_key w t; ps.(!k) <- word_payload; incr k) a.ws)
      tab;
    (* sorted by term, "" first; the payloads with them *)
    let o = Array.init (n + !nw) (fun i -> i + 1) in
    Array.sort (fun i j -> String.compare ts.(i) ts.(j)) o;
    let ts' = Array.make (n + !nw + 1) "" and ps' = Array.make (n + !nw + 1) ps.(0) in
    Array.iteri (fun i x -> ts'.(i + 1) <- ts.(x); ps'.(i + 1) <- ps.(x)) o;
    Some { dl = !dl; terms = ts'; pays = ps' }

(* the payload of term t in a document, "" when it lacks it: a binary search *)
let find_pay (d : doc) t =
  let lo = ref 0 and hi = ref (Array.length d.terms) in
  while !lo < !hi do
    let m = (!lo + !hi) lsr 1 in
    if String.compare d.terms.(m) t < 0 then lo := m + 1 else hi := m
  done;
  if !lo < Array.length d.terms && d.terms.(!lo) = t then d.pays.(!lo) else ""

(* ---- a term's list, as the runs code it ----
   n, then, for n of [short] or fewer, each entry's thing (its difference from the one before, the first whole),
   tf, dl and positions (gaps, the first its position), varints one after the other: a list of the long tail of rare
   terms costs a few bytes; for more, columns: the things (Pack: frames of reference or deltas, a block of 128), tf,
   dl, P (the positions), and every posting's positions as gaps in one column, the first of each posting its
   position. A word's list holds its things alone (its tf and dl are 0); the norm's has tf 0 and no position. *)

let short = 4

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

let encode_list ?(word = false) (b : Buffer.t) n ~(thing : int -> int) ~(tf : int -> int) ~(dl : int -> int) ~(pos : int -> int -> int) =
  Codec.put_varint b n;
  if n <= short then begin
    let last = ref 0 in
    for i = 0 to n - 1 do
      Codec.put_varint b (thing i - !last);
      last := thing i;
      if not word then begin
        Codec.put_varint b (tf i);
        Codec.put_varint b (dl i);
        let lp = ref 0 in
        for j = 0 to tf i - 1 do let x = pos i j in Codec.put_varint b (x - !lp); lp := x done
      end
    done
  end
  else begin
    Pack.put_ints b n thing;
    if not word then begin
      Pack.put_ints b n tf;
      Pack.put_ints b n dl;
      let p = ref 0 in
      for i = 0 to n - 1 do p := !p + tf i done;
      Codec.put_varint b !p;
      if !p > 0 then begin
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
    end
  end

(* raises Codec.Short on bytes that are not a list *)
let decode_list ?(word = false) (src : Bytes.t) off len =
  let r = Codec.reader src off len in
  let n = Codec.get_varint r in
  if n > len * 8 then raise Codec.Short;
  let things = Array.make n 0 and tf = Array.make n 0 and dl = Array.make n 0 in
  if n <= short then begin
    (* the positions read now: they are a few *)
    let ps = Array.make (n + 1) 0 and pos = ref [] and last = ref 0 in
    for i = 0 to n - 1 do
      last := !last + Codec.get_varint r;
      things.(i) <- !last;
      if not word then begin
        tf.(i) <- Codec.get_varint r;
        dl.(i) <- Codec.get_varint r;
        let lp = ref 0 in
        for _ = 1 to tf.(i) do lp := !lp + Codec.get_varint r; pos := !lp :: !pos done
      end;
      ps.(i + 1) <- ps.(i) + tf.(i)
    done;
    { n; things; tf; dl; pstart = ps; pos = Array.of_list (List.rev !pos); src; at = -1 }
  end
  else begin
    Pack.get_ints r n things 0;
    if word then { n; things; tf; dl; pstart = Array.make (n + 1) 0; pos = [||]; src; at = -1 }
    else begin
      Pack.get_ints r n tf 0;
      Pack.get_ints r n dl 0;
      { n; things; tf; dl; pstart = [||]; pos = [||]; src; at = r.pos }
    end
  end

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

(* the entry (t, e) becomes (vp, rp): one walk of the map of terms (SMap.update); the change in the entries' count *)
let set_entry terms e t vp rp =
  let d = ref 0 in
  let terms =
    SMap.update t
      (fun cur ->
        let dt = match cur with Some d -> d | None -> { na = 0; nt = 0; fe = IMap.empty } in
        let old = IMap.find_opt e dt.fe in
        let na = dt.na - (match old with Some o when o.vp <> "" -> 1 | _ -> 0) + if vp <> "" && vp <> rp then 1 else 0 in
        let nt = dt.nt - (match old with Some o when o.rp <> "" -> 1 | _ -> 0) + if rp <> "" && vp <> rp then 1 else 0 in
        let fe =
          if vp = rp then (if old <> None then d := -1; IMap.remove e dt.fe)
          else (if old = None then d := 1; IMap.add e { vp; rp } dt.fe)
        in
        if IMap.is_empty fe then None else Some { na; nt; fe })
      terms
  in
  terms, !d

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
  (* t's payloads in the view's new document and its old one, found by the walk below; in the runs': the old one's
     at the first change (they are one document then), a search otherwise *)
  let touch t vp ov =
    if first || vp <> ov then begin
      let rp = if first then ov else find_pay rd t in
      let ts, d = set_entry !terms e t vp rp in
      terms := ts;
      nent := !nent + d;
      if vp <> ov then incr changed
    end
  in
  (* the terms of the old and the new document of the view, each once, both sorted: one walk *)
  let i = ref 0 and j = ref 0 in
  let a = od.terms and b = nd.terms in
  while !i < Array.length a || !j < Array.length b do
    if !j >= Array.length b || (!i < Array.length a && String.compare a.(!i) b.(!j) < 0) then (touch a.(!i) "" od.pays.(!i); incr i)
    else if !i >= Array.length a || String.compare b.(!j) a.(!i) < 0 then (touch b.(!j) nd.pays.(!j) ""; incr j)
    else (touch a.(!i) nd.pays.(!j) od.pays.(!i); incr i; incr j)
  done;
  let same = match r, vdoc with None, None -> true | Some x, Some y -> x.terms = y.terms && x.pays = y.pays | _ -> false in
  let docs = if same then IMap.remove e pd.docs else IMap.add e (r, vdoc) pd.docs in
  let dlv = function Some (d : doc) -> d.dl | None -> 0 in
  let ndocs = pd.ndocs + (if vdoc <> None then 1 else 0) - if old <> None then 1 else 0 in
  { pd with terms = !terms; docs; nent = !nent; nsum = pd.nsum + dlv vdoc - dlv old; ndocs }, !changed

(* the delta's count of term t: entries in the view minus entries in the runs *)
let dcount (pd : dprop) t = match SMap.find_opt t pd.terms with Some d -> d.na - d.nt | None -> 0
