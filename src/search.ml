(* A search: a query's words, phrases, prefixes, fuzzy words, OR and NOT, answered from a view's entries of the
   searchable properties (Store, Postings), each thing ranked by BM25 (Robertson and Zaragoza, "The Probabilistic
   Relevance Framework: BM25 and Beyond", Foundations and Trends in Information Retrieval 3(4), 2009), several fields
   combined as BM25F (the same, section 3.5; Robertson, Zaragoza and Taylor, "Simple BM25 extension to multiple
   weighted fields", CIKM 2004).

   The query, as PostgreSQL's websearch_to_tsquery and the search engines read one: words, all of which must match;
   "a phrase"; a OR b; -word (none of these); word* (a prefix: the words of the index that start with it); word~,
   word~1, word~2 (fuzzy: the words within this many edits, by a Levenshtein automaton over the index's words: Fuzzy;
   ~ alone: 0 edits for 1 or 2 letters, 1 for 3 to 5, 2 from 6, Elasticsearch's AUTO). Each word is analysed as the
   field's values are (Analyze): its terms, the field's language's.

   The score of a thing, for each clause that holds (a sum over them, an OR's alternatives that hold summed too):
     term t:     idf(t) * tf~ (k1 + 1) / (tf~ + k1),   tf~ = sum over fields f of w_f tf_f / (1 - b + b dl_f / avgdl_f)
     idf(t) = ln (1 + (N - df + 0.5) / (df + 0.5)), N the documents, df those that hold t in any field (Lucene's BM25)
     a phrase:   the same with tf_f the phrase's occurrences, and idf the sum of its words' (Lucene's PhraseQuery)
     a prefix or fuzzy word: the best of its expansions' term scores, each times its boost (1 for a prefix's; for an
                 expansion at d edits of a word of L letters, 1 - d / (L + 1))
   N is the largest of the fields' documents (exact for one field, and when every document has every field; df when
   it is larger), avgdl_f the field's mean dl. Every count is the view's own: the same view gives the same scores. *)

let bad = Query.bad

let k1 = 1.2
let b = 0.75
let max_query = 1024
let max_clauses = 64
let max_expansions = 128
let max_candidates = 512

(* ---- the query ---- *)

type word = { raw : string; prefix : bool; fuzzy : int  (* -1 none; 0, 1, 2 edits; 3: by its length *) }

type clause = { neg : bool; alts : word list list  (* alternatives, each its words (a phrase when several) *) }

let is_space c = c = ' ' || c = '\t' || c = '\n' || c = '\r'

(* a token's word: its * or ~ mark taken off *)
let word_of tok =
  let n = String.length tok in
  if n > 1 && tok.[n - 1] = '*' then { raw = String.sub tok 0 (n - 1); prefix = true; fuzzy = -1 }
  else if n > 2 && tok.[n - 2] = '~' && tok.[n - 1] >= '0' && tok.[n - 1] <= '2' then
    { raw = String.sub tok 0 (n - 2); prefix = false; fuzzy = Char.code tok.[n - 1] - 48 }
  else if n > 1 && tok.[n - 1] = '~' then { raw = String.sub tok 0 (n - 1); prefix = false; fuzzy = 3 }
  else { raw = tok; prefix = false; fuzzy = -1 }

let parse (q : string) =
  if String.length q > max_query then bad "a search takes at most %d bytes, not %d" max_query (String.length q);
  let n = String.length q and i = ref 0 in
  let out = ref [] and pending_or = ref false in
  let push neg alt =
    match !out with
    | c :: rest when !pending_or && (not c.neg) && not neg -> out := { c with alts = c.alts @ [ alt ] } :: rest; pending_or := false
    | _ -> out := { neg; alts = [ alt ] } :: !out; pending_or := false
  in
  while !i < n do
    if is_space q.[!i] then incr i
    else begin
      let neg = q.[!i] = '-' && !i + 1 < n && not (is_space q.[!i + 1]) in
      if neg then incr i;
      if q.[!i] = '"' then begin
        let j = match String.index_from_opt q (!i + 1) '"' with Some j -> j | None -> n in
        let inside = String.sub q (!i + 1) (max 0 (j - !i - 1)) in
        let ws = List.filter (fun s -> s <> "") (String.split_on_char ' ' (String.map (fun c -> if is_space c then ' ' else c) inside)) in
        if ws <> [] then push neg (List.map (fun raw -> { raw; prefix = false; fuzzy = -1 }) ws);
        i := min n (j + 1)
      end
      else begin
        let j = ref !i in
        while !j < n && not (is_space q.[!j]) do incr j done;
        let tok = String.sub q !i (!j - !i) in
        i := !j;
        if tok = "OR" && (not neg) && !out <> [] then pending_or := true else push neg [ word_of tok ]
      end
    end
  done;
  let cs = List.rev !out in
  if List.length cs > max_clauses then bad "a search takes at most %d words, phrases and alternatives, not %d" max_clauses (List.length cs);
  if cs = [] then bad "a search needs a word";
  if List.for_all (fun c -> c.neg) cs then bad "a search needs a word that must match, beside its -words";
  cs

(* ---- a field's index at a view ---- *)

type fx = {
  p : int;
  lang : Analyze.lang;
  w : float;  (* its weight *)
  ndocs : int;
  avgdl : float;
  list : string -> positions:bool -> Postings.plist;  (* the view's entries of a term *)
  count : string -> int;  (* df *)
  prefix : string -> int -> (string * string) list;  (* words with the prefix, at most n, with their terms *)
  word_lists : unit -> (int * (int -> string * string)) list;  (* every word, by lists, for an automaton's walk *)
}

(* the field read from the view's entries (every run holds them: Store.search_ready) *)
let of_entries (v : Store.view) p lang w =
  let n, s = Store.search_count v p "" in
  { p; lang; w; ndocs = n; avgdl = (if n = 0 then 1. else float s /. float n);
    list = (fun t ~positions -> Store.search_list v p t ~positions);
    count = (fun t -> fst (Store.search_count v p t));
    prefix = (fun pre limit -> Store.search_words v p pre ~limit);
    word_lists = (fun () -> Store.search_word_lists v p) }

(* the field read from its facts, every document analysed (a view some run of which lacks p's entries): the whole
   field inverted in memory once a view, kept for the next question on the same view *)
let scanned = Atomic.make None

let of_facts ?stop (v : Store.view) p lang w =
  let tab =
    match Atomic.get scanned with
    | Some (runs, delta, p', code, tab) when runs == v.runs && delta == v.delta && p' = p && code = Analyze.code lang -> tab
    | _ ->
      let es = ref [] in
      Store.iter_holders v p (fun e -> es := e :: !es);
      let es = Array.of_list (List.sort_uniq compare !es) in
      let docs =
        Array.of_list
          (List.filter_map
             (fun e ->
               (match stop with Some s when e land 255 = 0 -> Query.check s | _ -> ());
               Option.map (fun d -> e, d) (Postings.analyze lang (Store.field_texts v e p)))
             (Array.to_list es))
      in
      let ts = Sbuild.invert docs in
      let tab = Hashtbl.create (Array.length ts) in
      Array.iter (fun (t, x) -> Hashtbl.replace tab t x) ts;
      let ws = Array.of_list (List.filter_map (fun (t, _) -> if Postings.is_word t then Some (Postings.word_parts t) else None) (Array.to_list ts)) in
      let r = (tab, ws) in
      Atomic.set scanned (Some (v.runs, v.delta, p, Analyze.code lang, r));
      r
  in
  let terms, ws = tab in
  let get t = match Hashtbl.find_opt terms t with Some (x : Sbuild.ents) -> x | None -> Sbuild.no_ents in
  let norm = get "" in
  let n = norm.n and s = Array.fold_left ( + ) 0 norm.dl in
  let to_list (x : Sbuild.ents) = { Postings.n = x.n; things = x.things; tf = x.tf; dl = x.dl; pstart = x.pstart; pos = x.pos; src = Bytes.empty; at = -1 } in
  let lower pre = let lo = ref 0 and hi = ref (Array.length ws) in while !lo < !hi do let m = (!lo + !hi) / 2 in if String.compare (fst ws.(m)) pre < 0 then lo := m + 1 else hi := m done; !lo in
  { p; lang; w; ndocs = n; avgdl = (if n = 0 then 1. else float s /. float n);
    list = (fun t ~positions:_ -> to_list (get t));
    count = (fun t -> (get t).n);
    prefix =
      (fun pre limit ->
        let l = String.length pre and out = ref [] and i = ref (lower pre) in
        while !i < Array.length ws && List.length !out < limit && String.length (fst ws.(!i)) >= l && String.sub (fst ws.(!i)) 0 l = pre do out := ws.(!i) :: !out; incr i done;
        List.rev !out);
    word_lists = (fun () -> [ (Array.length ws, Array.get ws) ]) }

(* for the tests: every field read from its facts *)
let force_scan = ref false

let field ?stop (v : Store.view) (p, w) =
  match Schema.search v.schema p with
  | Some lang -> if Store.search_ready v p lang && not !force_scan then of_entries v p lang w else of_facts ?stop v p lang w
  | None -> (
    match Schema.find v.schema p with
    | Some d -> bad "%s is not searchable: declare it with search (Text(search = \"fr\") in Cesia) first" d.name
    | None -> bad "no property %d" p)

(* ---- a query against fields ---- *)

(* a position of a phrase: its place from the phrase's first word, and the terms that may stand there with their
   boosts (one for a plain word; a prefix's or a fuzzy word's expansions) *)
type slot = { rel : int; terms : (string * float) array; words : string list array  (* an expansion's words; [||] for a plain word *) }

let codepoints s = let n = ref 0 in String.iter (fun c -> if Char.code c land 0xC0 <> 0x80 then incr n) s; !n

(* a word's terms in a field: (term, word, position) of each of its tokens, stop words left out but counted *)
let tokens_used lang raw =
  let l = ref [] in
  let used = Analyze.iter lang raw (fun ~pos ~start:_ ~stop:_ ~term ~word -> if term <> "" then l := (term, word, pos) :: !l) in
  List.rev !l, used

let tokens lang raw = fst (tokens_used lang raw)

(* The expansions of a prefix or a fuzzy word in a field: the view's words that start with it, or are within its
   edits (each kept when the view holds it: its count above 0), as their terms, each with its best boost and its
   words; the most frequent terms first, at most [max_expansions]. *)
let expand (f : fx) ~prefix ~fuzzy word =
  let cands =
    if prefix then List.map (fun (w, t) -> t, 1., w) (f.prefix word max_candidates)
    else begin
      let len = codepoints word in
      let d = if fuzzy = 3 then (if len <= 2 then 0 else if len <= 5 then 1 else 2) else fuzzy in
      let a = Fuzzy.make word d in
      let found = Hashtbl.create 16 in
      List.iter
        (fun (n, get) ->
          Fuzzy.walk a ~n ~word:(fun i -> fst (get i)) (fun i d ->
              if Hashtbl.length found < 4 * max_candidates then (let w, t = get i in Hashtbl.replace found (w, t) d)))
        (f.word_lists ());
      Hashtbl.fold
        (fun (w, t) d acc -> if f.count (Postings.word_key w t) > 0 then (t, 1. -. (float d /. float (len + 1)), w) :: acc else acc)
        found []
    end
  in
  (* each term once, its best boost and its words; the most frequent kept *)
  let best = Hashtbl.create 16 in
  List.iter
    (fun (t, bo, w) ->
      match Hashtbl.find_opt best t with
      | Some (b0, ws) -> Hashtbl.replace best t (Float.max b0 bo, w :: ws)
      | None -> Hashtbl.replace best t (bo, [ w ]))
    cands;
  let l = Hashtbl.fold (fun t (bo, ws) acc -> (t, bo, ws, f.count t) :: acc) best [] in
  let l = List.filter (fun (_, _, _, df) -> df > 0) l in
  let l = List.sort (fun (t, _, _, a) (t', _, _, b) -> if a <> b then compare b a else String.compare t t') l in
  Array.of_list (List.map (fun (t, bo, ws, _) -> t, bo, List.sort_uniq String.compare ws) (List.filteri (fun i _ -> i < max_expansions) l))

(* an alternative's slots in a field: its words' tokens one after the other; a prefix or fuzzy mark expands the
   word's last token *)
let slots (f : fx) (ws : word list) =
  let base = ref 0 and out = ref [] in
  List.iter
    (fun w ->
      let ts, used = tokens_used f.lang w.raw in
      let last = List.length ts - 1 in
      List.iteri
        (fun i (term, word, pos) ->
          if i = last && (w.prefix || w.fuzzy >= 0) then begin
            let x = expand f ~prefix:w.prefix ~fuzzy:w.fuzzy word in
            out := { rel = !base + pos; terms = Array.map (fun (t, bo, _) -> t, bo) x; words = Array.map (fun (_, _, ws) -> ws) x } :: !out
          end
          else out := { rel = !base + pos; terms = [| (term, 1.) |]; words = [||] } :: !out)
        ts;
      (* the positions the word takes, its stop words' too, as in the documents *)
      base := !base + max 1 used)
    ws;
  let l = List.rev !out in
  match l with [] -> [] | s0 :: _ -> List.map (fun s -> { s with rel = s.rel - s0.rel }) l

(* a scored set of things: sorted, each its score *)
type scored = { es : int array; sc : float array }

let empty = { es = [||]; sc = [||] }

(* N at least df: with several fields, df (the things that hold the term in any of them) may pass the largest
   field's N, and the idf stays above 0 *)
let idf n df = let n = max n df in log (1. +. ((float n -. float df +. 0.5) /. (float df +. 0.5)))

let sat tf = tf *. (k1 +. 1.) /. (tf +. k1)

let norm (f : fx) dl = 1. -. b +. (b *. float dl /. f.avgdl)

(* per thing, the sum of its values in several sorted (things, values) lists *)
let union_sum (ls : (int array * float array) list) =
  let tab = Hashtbl.create 64 in
  List.iter (fun (es, xs) -> Array.iteri (fun i e -> Hashtbl.replace tab e (xs.(i) +. Option.value (Hashtbl.find_opt tab e) ~default:0.)) es) ls;
  let es = Array.of_seq (Hashtbl.to_seq_keys tab) in
  Array.sort compare es;
  es, Array.map (Hashtbl.find tab) es

(* one term over the fields: its tf~ per thing (sorted), and its df (the things that hold it in any of these fields);
   [only] the things a field keeps (an expansion's: those that hold one of its words), all when none *)
let term_tf (fs : (fx * (int -> bool) option) list) t =
  let lists = List.map (fun ((f : fx), only) -> f, only, f.list t ~positions:false) fs in
  let parts =
    List.map
      (fun ((f : fx), only, (l : Postings.plist)) ->
        match only with
        | None -> l.things, Array.init l.n (fun i -> f.w *. float l.tf.(i) /. norm f l.dl.(i))
        | Some keep ->
          let es = ref [] and xs = ref [] in
          for i = l.n - 1 downto 0 do if keep l.things.(i) then (es := l.things.(i) :: !es; xs := (f.w *. float l.tf.(i) /. norm f l.dl.(i)) :: !xs) done;
          Array.of_list !es, Array.of_list !xs)
      lists
  in
  let df = match lists with [ (_, _, l) ] -> l.n | _ -> Array.length (fst (union_sum (List.map (fun (_, _, (l : Postings.plist)) -> l.things, Array.make l.n 0.) lists))) in
  let es, xs = match parts with [ x ] -> x | _ -> union_sum parts in
  es, xs, df

(* the things that hold one of these words in a field, as a test *)
let holders (f : fx) term (ws : string list) =
  let a = Array.concat (List.map (fun w -> (f.list (Postings.word_key w term) ~positions:false).things) ws) in
  Array.sort compare a;
  fun e -> Query.in_sorted a e

(* a phrase over one field: the occurrences of its slots at their places, per thing; a slot's terms' lists together *)
let phrase_field (f : fx) (ss : slot list) =
  let slot_list (s : slot) =
    (* thing -> positions, every term of the slot *)
    let tab = Hashtbl.create 64 and dls = Hashtbl.create 64 in
    Array.iter
      (fun (t, _) ->
        let l = f.list t ~positions:true in
        for i = 0 to l.n - 1 do
          let e = l.things.(i) in
          let ps = Array.sub l.pos l.pstart.(i) l.tf.(i) in
          Hashtbl.replace tab e (ps :: Option.value (Hashtbl.find_opt tab e) ~default:[]);
          Hashtbl.replace dls e l.dl.(i)
        done)
      s.terms;
    tab, dls
  in
  match ss with
  | [] -> [||], [||]
  | first :: rest ->
    let t0, dls = slot_list first in
    let others = List.map (fun s -> s.rel, fst (slot_list s)) rest in
    let es = ref [] in
    Hashtbl.iter
      (fun e ps0 ->
        if List.for_all (fun (_, tab) -> Hashtbl.mem tab e) others then begin
          let sets = List.map (fun (rel, tab) -> rel, List.concat_map Array.to_list (Hashtbl.find tab e)) others in
          let starts = List.sort_uniq compare (List.concat_map Array.to_list ps0) in
          let occ = List.length (List.filter (fun p0 -> List.for_all (fun (rel, ps) -> List.mem (p0 + rel) ps) sets) starts) in
          if occ > 0 then es := (e, f.w *. float occ /. norm f (Hashtbl.find dls e)) :: !es
        end)
      t0;
    let a = Array.of_list (List.sort compare !es) in
    Array.map fst a, Array.map snd a

(* an alternative's scores *)
let alt_scores (fs : fx list) nmax (ws : word list) =
  let per = List.map (fun f -> f, slots f ws) fs in
  (* every field gives the same number of slots (one language) or its own; a field where the words give nothing
     takes no part *)
  let per = List.filter (fun (_, ss) -> ss <> []) per in
  if per = [] then None
  else begin
    (* the first field's form decides: a word (one slot) or a phrase; a field whose language gives the words another
       form (a stop word in one language, a word in another) takes its own first slot for a word *)
    let one = List.length (snd (List.hd per)) = 1 in
    if one then begin
      (* a word, or its expansions: each term's score, the best per thing *)
      let terms = Hashtbl.create 8 in
      List.iter
        (fun ((f : fx), ss) ->
          let s = List.hd ss in
          Array.iteri
            (fun j (t, bo) ->
              (* an expansion keeps the things that hold one of its words: a prefix's are the words written so *)
              let only = if Array.length s.words = 0 then None else Some (holders f t s.words.(j)) in
              Hashtbl.replace terms t ((f, only, bo) :: Option.value (Hashtbl.find_opt terms t) ~default:[]))
            s.terms)
        per;
      let parts =
        Hashtbl.fold
          (fun t fbs acc ->
            let fs' = List.map (fun (f, o, _) -> f, o) fbs and bo = List.fold_left (fun m (_, _, b) -> Float.max m b) 0. fbs in
            let es, tfs, df = term_tf fs' t in
            let id = idf nmax df in
            (es, Array.map (fun x -> bo *. id *. sat x) tfs) :: acc)
          terms []
      in
      let tab = Hashtbl.create 64 in
      List.iter (fun (es, xs) -> Array.iteri (fun i e -> match Hashtbl.find_opt tab e with Some y when y >= xs.(i) -> () | _ -> Hashtbl.replace tab e xs.(i)) es) parts;
      let es = Array.of_seq (Hashtbl.to_seq_keys tab) in
      Array.sort compare es;
      Some { es; sc = Array.map (Hashtbl.find tab) es }
    end
    else begin
      (* a phrase: its occurrences per field, their tf~; idf the sum of its slots' (each slot's df: the things that
         hold one of its terms in a field) *)
      let parts = List.map (fun (f, ss) -> phrase_field f ss) per in
      let es, tfs = union_sum parts in
      let f0, ss0 = List.hd per in
      ignore f0;
      let id =
        List.fold_left
          (fun acc (s : slot) ->
            let df = Array.fold_left (fun m (t, _) -> max m (List.fold_left (fun m (f, _) -> max m ((f : fx).count t)) 0 per)) 0 s.terms in
            acc +. idf nmax df)
          0. ss0
      in
      Some { es; sc = Array.map (fun x -> id *. sat x) tfs }
    end
  end

let inter (a : scored) (b : scored) =
  let out_e = ref [] and out_s = ref [] and i = ref 0 and j = ref 0 in
  while !i < Array.length a.es && !j < Array.length b.es do
    let x = a.es.(!i) and y = b.es.(!j) in
    if x = y then (out_e := x :: !out_e; out_s := (a.sc.(!i) +. b.sc.(!j)) :: !out_s; incr i; incr j)
    else if x < y then incr i
    else incr j
  done;
  { es = Array.of_list (List.rev !out_e); sc = Array.of_list (List.rev !out_s) }

let minus (a : scored) (b : scored) =
  let keep = Array.map (fun e -> not (Query.in_sorted b.es e)) a.es in
  let es = ref [] and sc = ref [] in
  Array.iteri (fun i e -> if keep.(i) then (es := e :: !es; sc := a.sc.(i) :: !sc)) a.es;
  { es = Array.of_list (List.rev !es); sc = Array.of_list (List.rev !sc) }

(* The things that match a query in the fields [(p, weight)] of v, sorted, each with its score. *)
let run ?stop (v : Store.view) (fields : (int * float) list) (q : string) =
  if fields = [] then bad "a Match names one field at least";
  List.iter (fun (_, w) -> if not (w > 0. && w < infinity) then bad "a field's weight is above 0, not %g" w) fields;
  let cs = parse q in
  (* the question's time looked at as each term's entries are read: a search's work is its lists' *)
  let look () = match stop with Some s -> Query.check s | None -> () in
  let fs = List.map (fun f -> let x = field ?stop v f in { x with list = (fun t ~positions -> look (); x.list t ~positions) }) fields in
  let nmax = List.fold_left (fun m (f : fx) -> max m f.ndocs) 0 fs in
  let clause c =
    let parts = List.filter_map (alt_scores fs nmax) c.alts in
    match parts with
    | [] -> None
    | [ x ] -> Some x
    | l -> let es, sc = union_sum (List.map (fun x -> x.es, x.sc) l) in Some { es; sc }
  in
  let pos = List.filter_map (fun c -> if c.neg then None else clause c) cs in
  let negs = List.filter_map (fun c -> if c.neg then clause c else None) cs in
  (* clauses of stop words only take no part; a query of stop words only matches nothing *)
  match List.sort (fun a b -> compare (Array.length a.es) (Array.length b.es)) pos with
  | [] -> empty
  | first :: rest ->
    let r = List.fold_left inter first rest in
    List.fold_left minus r negs

(* the score as a question gives it: Money of 6 digits (millionths), whose words keep its order *)
let score_digits = 6
let score_word s = Float.to_int (Float.round (s *. 1e6))

(* ---- highlights: the matched words of a text, and its best window ---- *)

(* the byte spans [start, stop) of the words of [text] that a query's positive words match in this language *)
let marks lang (q : string) text =
  let cs = List.filter (fun c -> not c.neg) (parse q) in
  let ws = List.concat_map (fun c -> List.concat c.alts) cs in
  let exact = Hashtbl.create 8 and prefixes = ref [] and fuzzies = ref [] in
  List.iter
    (fun w ->
      let ts = tokens lang w.raw in
      let last = List.length ts - 1 in
      List.iteri
        (fun i (term, word, _) ->
          if i = last && w.prefix then prefixes := word :: !prefixes
          else if i = last && w.fuzzy >= 0 then begin
            let len = codepoints word in
            let d = if w.fuzzy = 3 then (if len <= 2 then 0 else if len <= 5 then 1 else 2) else w.fuzzy in
            fuzzies := Fuzzy.make word d :: !fuzzies
          end
          else Hashtbl.replace exact term ())
        ts)
    ws;
  let out = ref [] in
  ignore
    (Analyze.iter lang text (fun ~pos:_ ~start ~stop ~term ~word ->
         if term <> ""
            && (Hashtbl.mem exact term
                || List.exists (fun p -> String.length word >= String.length p && String.sub word 0 (String.length p) = p) !prefixes
                || List.exists (fun a -> Fuzzy.distance a word <> None) !fuzzies)
         then out := (start, stop) :: !out));
  List.rev !out

(* the window of at most [width] bytes of [text] (cut at word ends) that holds the most matched words, its first
   one leading, and the marks inside it, from the window's start; the whole text when it is short *)
let snippet ?(width = 200) lang q text =
  let ms = Array.of_list (marks lang q text) in
  let n = String.length text in
  if n <= width then text, Array.to_list ms
  else begin
    (* the run of marks within [width] bytes holding the most, the earliest among equals *)
    let best = ref 0 and best_n = ref 0 and j = ref 0 in
    for i = 0 to Array.length ms - 1 do
      while !j < Array.length ms && snd ms.(!j) - fst ms.(i) <= width do incr j done;
      if !j - i > !best_n then (best := i; best_n := !j - i)
    done;
    let start =
      if Array.length ms = 0 then 0
      else begin
        (* a few words before the first mark, at a word's start *)
        let s = max 0 (fst ms.(!best) - (width / 5)) in
        let s = ref s in
        while !s > 0 && !s < n && not (is_space text.[!s - 1]) do decr s done;
        !s
      end
    in
    let stop = ref (min n (start + width)) in
    while !stop < n && !stop > start && Char.code text.[!stop] land 0xC0 = 0x80 do decr stop done;
    let stop = !stop in
    let inside = List.filter_map (fun (a, z) -> if a >= start && z <= stop then Some (a - start, z - start) else None) (Array.to_list ms) in
    String.sub text start (stop - start), inside
  end
