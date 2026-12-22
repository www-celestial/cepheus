(* Full-text search (Cepheus.search, run format 11): random notes of random things (a one-valued text and a
   many-valued one, both searchable, beside a text that is not), written, changed, retracted, the delta merged at
   random into runs (alone on top, with the newest runs, or all: a bottom run), large groups, a declaration before
   the data or after it. After each step, every term's entries the view can read are checked against the analysis of
   the facts by brute force: the things that hold it, each one's tf, dl and positions (Sread.search_list), and the
   counts of every term and of the norm (Sread.search_count). [search.exe --seeds N], [search.exe --seed N] replays
   one. *)

open Cepheus
open Cepheus_search

let () = Search.install ()
module C = Check

let vocab =
  [| "facture"; "factures"; "client"; "clients"; "payée"; "payee"; "élève"; "eleve"; "Paris"; "paris"; "Lyon"; "urgent";
     "retard"; "livraison"; "livré"; "commande"; "le"; "la"; "de"; "des"; "et"; "the"; "invoice"; "invoices"; "late";
     "paid"; "running"; "runs"; "ran"; "Zoë"; "naïve"; "cœur"; "coeur"; "x"; "42"; "2026"; "été"; "ete"; "Straße" |]

let sentence r =
  let n = 1 + Rng.int r 8 in
  String.concat (if Rng.int r 5 = 0 then ", " else " ") (List.init n (fun _ -> vocab.(Rng.int r (Array.length vocab))))

let props = [ prop "doc/note" Ttext; prop ~many:true "doc/tag" Ttext; prop "doc/title" Ttext ]

(* the expected entries of p in v: term -> (thing, tf, dl, positions) sorted by thing *)
let expected (v : Store.view) p lang =
  let tab = Hashtbl.create 64 in
  let es = ref [] in
  Store.iter_holders v p (fun e -> es := e :: !es);
  List.iter
    (fun e ->
      match Doc.analyze lang (Store.field_texts v e p) with
      | None -> ()
      | Some d ->
        Array.iteri
          (fun i t ->
            let pay = d.pays.(i) in
            let x =
              if t = "" then (e, 0, Postings.norm_dl pay, [||])
              else begin
                let tf, dl = Postings.tf_dl pay in
                let pos = Array.make tf 0 in
                ignore (Postings.positions_into pay pos 0);
                (e, tf, dl, pos)
              end
            in
            Hashtbl.replace tab t (x :: Option.value (Hashtbl.find_opt tab t) ~default:[]))
          d.terms)
    (List.sort_uniq compare !es);
  Hashtbl.filter_map_inplace (fun _ l -> Some (List.sort compare l)) tab;
  tab

(* merges on a simulated disk of each seed's own *)
let disk = ref (Sim_disk.disk (Sim_disk.create (Rng.make 1)))

let fresh_disk () = let d = Sim_disk.disk (Sim_disk.create (Rng.make 1)) in d.mkdir "/merge"; disk := d

let merge_runs (v : Store.view) take =
  let w = Snapshot.merge !disk "/merge" "0123456789abcdef" v ~take ~level:(1 + take) { Journal.segment = 1; offset = 40; next = v.group + 1 } in
  Snapshot.install !disk "/merge" w;
  w.view

let compact (v : Store.view) = merge_runs v (Array.length v.runs)
let push (v : Store.view) = merge_runs v 0

let list_checks = ref 0
let ready = ref 0
let unready = ref 0

let check_entries seed (v : Store.view) =
  List.iter
    (fun (p, lang) ->
      if not (Sread.search_ready v p lang) then incr unready
      else begin
        incr ready;
        let want = expected v p lang in
        let terms = Hashtbl.fold (fun t _ acc -> t :: acc) want [ "nothing-here"; "zzz" ] in
        List.iter
          (fun t ->
            let w = Option.value (Hashtbl.find_opt want t) ~default:[] in
            let l = Sread.search_list v p t ~positions:true in
            let got = List.init l.n (fun i -> l.things.(i), l.tf.(i), l.dl.(i), Array.sub l.pos l.pstart.(i) l.tf.(i)) in
            incr list_checks;
            if got <> w then
              C.fail "seed %d: term %S of property %d: got %d entries [%s], want %d [%s] (%d runs, delta %b)" seed t p l.n
                (String.concat "; " (List.map (fun (e, tf, dl, _) -> Printf.sprintf "%d:%d/%d" e tf dl) got)) (List.length w)
                (String.concat "; " (List.map (fun (e, tf, dl, _) -> Printf.sprintf "%d:%d/%d" e tf dl) w))
                (Array.length v.runs) (Sread.delta_search v p <> None);
            let n, s = Sread.search_count v p t in
            let wn = List.length w and ws = List.fold_left (fun s (_, tf, dl, _) -> s + if t = "" then dl else tf) 0 w in
            C.check (n = wn && s = ws) "seed %d: the counts of %S of property %d: %d and %d, want %d and %d (%d runs: %s; delta %d)" seed t p n s wn ws
              (Array.length v.runs)
              (String.concat " " (Array.to_list (Array.map (fun (r : Store.run) ->
                   let k = Sread.sr_find r.a p and kt = Sread.sr_find r.t p in
                   Printf.sprintf "[a %d t %d]" (if k >= 0 then fst (Sread.part_counts r.a k t) else -1) (if kt >= 0 && r.t.n > 0 then fst (Sread.part_counts r.t kt t) else -1)) v.runs)))
              (match Sread.delta_search v p with Some pd -> Postings.dcount pd t | None -> 0))
          terms
      end)
    (Schema.searches v.schema)


(* ---- questions: Match against a brute-force scorer over the facts ---- *)

(* the levenshtein distance of two strings of code points (for the fuzzy words), by dynamic programming *)
let cps s =
  let l = ref [] and i = ref 0 in
  while !i < String.length s do
    let c = Char.code s.[!i] in
    let n = if c < 0x80 then 1 else if c < 0xE0 then 2 else if c < 0xF0 then 3 else 4 in
    l := String.sub s !i (min n (String.length s - !i)) :: !l;
    i := !i + n
  done;
  Array.of_list (List.rev !l)

let lev a b =
  let a = cps a and b = cps b in
  let n = Array.length a and m = Array.length b in
  let d = Array.make_matrix (n + 1) (m + 1) 0 in
  for i = 0 to n do d.(i).(0) <- i done;
  for j = 0 to m do d.(0).(j) <- j done;
  for i = 1 to n do
    for j = 1 to m do
      d.(i).(j) <- min (min (d.(i - 1).(j) + 1) (d.(i).(j - 1) + 1)) (d.(i - 1).(j - 1) + if a.(i - 1) = b.(j - 1) then 0 else 1)
    done
  done;
  d.(n).(m)

type odoc = { otf : (string, int list) Hashtbl.t; odl : int; owords : (string * string) list }

(* a field's documents by brute force: thing -> its terms' positions, dl, (word, term) pairs *)
let odocs (v : Store.view) p lang =
  let es = ref [] in
  Store.iter_holders v p (fun e -> es := e :: !es);
  List.filter_map
    (fun e ->
      let vals = List.sort String.compare (Store.field_texts v e p) in
      if vals = [] then None
      else begin
        let tf = Hashtbl.create 8 and dl = ref 0 and base = ref 0 and ws = ref [] in
        List.iter
          (fun x ->
            let used =
              Analyze.iter lang x (fun ~pos ~start:_ ~stop:_ ~term ~word ->
                  if term <> "" then begin
                    incr dl;
                    Hashtbl.replace tf term ((!base + pos) :: Option.value (Hashtbl.find_opt tf term) ~default:[]);
                    ws := (word, term) :: !ws
                  end)
            in
            base := !base + used + Postings.gap)
          vals;
        Some (e, { otf = tf; odl = !dl; owords = !ws })
      end)
    (List.sort_uniq compare !es)

(* the scores the definitions give (Search's header), by brute force: thing -> score *)
let oracle (v : Store.view) (fields : (int * float) list) q =
  let cs = Search.parse q in
  let fs = List.map (fun (p, w) -> let lang = Option.get (Schema.search v.schema p) in lang, w, odocs v p lang) fields in
  let nmax = List.fold_left (fun m (_, _, ds) -> max m (List.length ds)) 0 fs in
  let avg ds = if ds = [] then 1. else float (List.fold_left (fun s (_, d) -> s + d.odl) 0 ds) /. float (List.length ds) in
  let idf df = let n = max nmax df in log (1. +. ((float n -. float df +. 0.5) /. (float df +. 0.5))) in
  let sat x = x *. 2.2 /. (x +. 1.2) in
  let nrm a d = 1. -. 0.75 +. (0.75 *. float d.odl /. a) in
  let all = List.sort_uniq compare (List.concat_map (fun (_, _, ds) -> List.map fst ds) fs) in
  (* an alternative's score of thing e, or None *)
  let alt e ws =
    let per =
      List.filter_map
        (fun (lang, w, ds) ->
          (* each word's tokens at their places in the phrase: a word takes the positions its analysis counts *)
          let base = ref 0 in
          let toks =
            List.concat_map
              (fun (x : Search.word) ->
                let ts, used = Search.tokens_used lang x.raw in
                let b0 = !base in
                base := !base + max 1 used;
                List.mapi (fun i (t, w', p) -> x, i = List.length ts - 1, (t, w', b0 + p)) ts)
              ws
          in
          if toks = [] then None else Some (lang, w, ds, toks))
        fs
    in
    if per = [] then `Empty
    else begin
      let n_slots = List.length (let _, _, _, t = List.hd per in t) in
      let expansions (lang, ds) (x : Search.word) last (term, word, _) =
        ignore lang;
        if last && x.prefix then
          List.sort_uniq compare (List.concat_map (fun (_, d) -> List.filter_map (fun (w', t) -> let l = String.length word in if String.length w' >= l && String.sub w' 0 l = word then Some (t, 1.) else None) d.owords) ds)
        else if last && x.fuzzy >= 0 then begin
          let len = Array.length (cps word) in
          let dmax = if x.fuzzy = 3 then (if len <= 2 then 0 else if len <= 5 then 1 else 2) else x.fuzzy in
          List.concat_map (fun (_, d) -> List.filter_map (fun (w', t) -> let dd = lev word w' in if dd <= dmax then Some (t, 1. -. (float dd /. float (len + 1))) else None) d.owords) ds
        end
        else [ (term, 1.) ]
      in
      if n_slots = 1 then begin
        (* a term or its expansions: each field's terms with their boosts (the best over the view's words that give
           them) and the things that hold one of those words; df from the term's whole lists *)
        let cands =
          List.concat_map
            (fun (lang, w, ds, toks) ->
              let x, last, ((term, word, _) as tk) = List.hd toks in
              if last && ((x : Search.word).prefix || x.fuzzy >= 0) then begin
                ignore term;
                let matched = expansions (lang, ds) x last tk in
                ignore word;
                (* (word, term) pairs that match, and their boosts *)
                let pairs = List.sort_uniq compare (List.concat_map (fun (_, d) -> d.owords) ds) in
                let mp =
                  List.filter_map
                    (fun (w', t) ->
                      let l = String.length word in
                      if x.prefix then (if String.length w' >= l && String.sub w' 0 l = word then Some (w', t, 1.) else None)
                      else begin
                        let len = Array.length (cps word) in
                        let dmax = if x.fuzzy = 3 then (if len <= 2 then 0 else if len <= 5 then 1 else 2) else x.fuzzy in
                        let dd = lev word w' in
                        if dd <= dmax then Some (w', t, 1. -. (float dd /. float (len + 1))) else None
                      end)
                    pairs
                in
                ignore matched;
                List.map
                  (fun t ->
                    let ms = List.filter (fun (_, t', _) -> t' = t) mp in
                    let bo = List.fold_left (fun m (_, _, b) -> Float.max m b) 0. ms in
                    let holds e = match List.assoc_opt e ds with Some d -> List.exists (fun (w', t', _) -> List.mem (w', t') d.owords) ms | None -> false in
                    t, bo, (w, ds), holds)
                  (List.sort_uniq compare (List.map (fun (_, t, _) -> t) mp))
              end
              else [ (term, 1., (w, ds), fun _ -> true) ])
            per
        in
        let terms = List.sort_uniq compare (List.map (fun (t, _, _, _) -> t) cands) in
        let scores =
          List.filter_map
            (fun t ->
              let fl = List.filter (fun (t', _, _, _) -> t' = t) cands in
              let bo = List.fold_left (fun m (_, b, _, _) -> Float.max m b) 0. fl in
              let df = List.length (List.filter (fun e' -> List.exists (fun (_, _, (_, ds), _) -> match List.assoc_opt e' ds with Some d -> Hashtbl.mem d.otf t | None -> false) fl) all) in
              let tfx =
                List.fold_left
                  (fun s (_, _, (w, ds), holds) ->
                    if not (holds e) then s
                    else match List.assoc_opt e ds with Some d -> (match Hashtbl.find_opt d.otf t with Some ps -> s +. (w *. float (List.length ps) /. nrm (avg ds) d) | None -> s) | None -> s)
                  0. fl
              in
              if tfx > 0. then Some (bo *. idf df *. sat tfx) else None)
            terms
        in
        match scores with [] -> `No | l -> `Yes (List.fold_left Float.max 0. l)
      end
      else begin
        (* a phrase: its occurrences in each field *)
        let tfx = ref 0. and idsum = ref 0. in
        List.iteri
          (fun fi (lang, w, ds, toks) ->
            let p0 = let _, _, (_, _, p) = List.hd toks in p in
            let slots = List.map (fun (x, last, ((_, _, p) as tk)) -> p - p0, List.map fst (expansions (lang, ds) x last tk)) toks in
            let rels = List.mapi (fun i (r, _) -> i, r) slots in
            ignore rels;
            (* the slots' positions, in order: each word's place from the phrase's first *)
            let base = ref 0 and rel = ref [] in
            List.iter (fun (x, _, (_, _, p)) -> ignore x; rel := p :: !rel) toks;
            ignore base;
            if fi = 0 then
              List.iter (fun (_, ts) -> let df = List.fold_left (fun m t -> max m (List.fold_left (fun m (_, _, ds', _) -> max m (List.length (List.filter (fun (_, d) -> Hashtbl.mem d.otf t) ds'))) 0 per)) 0 ts in idsum := !idsum +. idf df) slots;
            match List.assoc_opt e ds with
            | None -> ()
            | Some d ->
              let poss ts = List.concat_map (fun t -> Option.value (Hashtbl.find_opt d.otf t) ~default:[]) ts in
              let (_, ts0) = List.hd slots in
              let starts = List.sort_uniq compare (poss ts0) in
              let occ = List.length (List.filter (fun s0 -> List.for_all (fun (r, ts) -> List.mem (s0 + r) (poss ts)) (List.tl slots)) starts) in
              if occ > 0 then tfx := !tfx +. (w *. float occ /. nrm (avg ds) d))
          per;
        if !tfx > 0. then `Yes (!idsum *. sat !tfx) else `No
      end
    end
  in
  let clause e (c : Search.clause) =
    let rs = List.map (alt e) c.alts in
    if List.for_all (fun r -> r = `Empty) rs then `Empty
    else
      match List.filter_map (function `Yes x -> Some x | _ -> None) rs with
      | [] -> `No
      | l -> `Yes (List.fold_left ( +. ) 0. l)
  in
  List.filter_map
    (fun e ->
      let pos = List.filter (fun (c : Search.clause) -> not c.neg) cs and neg = List.filter (fun (c : Search.clause) -> c.neg) cs in
      let rp = List.map (clause e) pos in
      let real = List.filter (fun r -> r <> `Empty) rp in
      if real = [] then None
      else if List.exists (fun r -> r = `No) real then None
      else if List.exists (fun c -> match clause e c with `Yes _ -> true | _ -> false) neg then None
      else Some (e, List.fold_left (fun s r -> match r with `Yes x -> s +. x | _ -> s) 0. real))
    all

let query_checks = ref 0
(* a word with its last letter replaced (a code point, never a byte of one), or one more letter *)
let typos w = let c = cps w in if Array.length c > 3 then String.concat "" (Array.to_list (Array.sub c 0 (Array.length c - 1))) ^ "z" else w ^ "e"

let random_query r =
  let w () = vocab.(Rng.int r (Array.length vocab)) in
  let one () =
    match Rng.int r 9 with
    | 0 -> "\"" ^ w () ^ " " ^ w () ^ "\""
    | 1 -> "-" ^ w ()
    | 2 -> let x = w () in String.sub x 0 (min (String.length x) (1 + Rng.int r 3)) ^ "*"
    | 3 -> typos (w ()) ^ "~"
    | 4 -> w () ^ " OR " ^ w ()
    | _ -> w ()
  in
  let q = String.concat " " (List.init (1 + Rng.int r 3) (fun _ -> one ())) in
  if String.length q > 0 && q.[0] = '-' then w () ^ " " ^ q else q

let check_questions seed r (v : Store.view) =
  let searchable = Schema.searches v.schema in
  if searchable <> [] then
    for _ = 1 to 6 do
      let fields =
        match searchable with
        | [ (p, _) ] -> [ (p, 1.) ]
        | l -> (match Rng.int r 3 with 0 -> [ (fst (List.hd l), 1.) ] | 1 -> [ (fst (List.nth l 1), 1.) ] | _ -> List.map (fun (p, _) -> p, 0.5 +. float (Rng.int r 3)) l)
      in
      let q = random_query r in
      let want = List.sort compare (oracle v fields q) in
      List.iter
        (fun scan ->
          Search.force_scan := scan;
          let qu = { Question.vars = 1; items = [ Question.Match (1, 0, fields, q) ]; give = [| 0; 1 |]; sort = []; limit = 0; after = None } in
          (match ask v qu with
           | Error e -> C.fail "seed %d: %S: %s" seed q (message e)
           | Ok rows ->
             let got = List.sort compare (List.map (fun row -> match row.(0), row.(1) with Value.Link e, Money m -> e, m | _ -> -1, 0) rows) in
             incr query_checks;
             let same = List.length got = List.length want && List.for_all2 (fun (e, m) (e', s) -> e = e' && abs (m - Float.to_int (Float.round (s *. 1e6))) <= 1) got want in
             if not same then
               C.fail "seed %d: %S on %s%s: got [%s], want [%s]" seed q (String.concat "," (List.map (fun (p, w) -> Printf.sprintf "%d/%g" p w) fields)) (if scan then " (scan)" else "")
                 (String.concat " " (List.map (fun (e, m) -> Printf.sprintf "%d:%d" e m) got))
                 (String.concat " " (List.map (fun (e, s) -> Printf.sprintf "%d:%.0f" e (s *. 1e6)) want)));
          Search.force_scan := false)
        [ false; true ];
      (* a page sorted by the score, the best first, and the page after it: the walk in the scores' order (Top's
         index path forced) and the heap give the rows of the whole answer sorted, cut *)
      let k = 1 + Rng.int r 4 in
      let sorted = List.sort (fun (e, s) (e', s') -> let a = Float.to_int (Float.round (s *. 1e6)) and b = Float.to_int (Float.round (s' *. 1e6)) in if a <> b then compare b a else compare e e') want in
      let page after =
        { Question.vars = 1; items = [ Question.Match (1, 0, fields, q) ]; give = [| 0; 1 |]; sort = [ { Question.col = 1; desc = true } ]; limit = k; after }
      in
      let rows path after =
        Question.Top.path := path;
        let r = ask v (page after) in
        Question.Top.path := Question.Top.Auto;
        match r with Ok rows -> List.map (fun row -> match row.(0), row.(1) with Value.Link e, Money m -> e, m | _ -> -1, 0) rows | Error e -> C.fail "seed %d: %S paged: %s" seed q (message e); []
      in
      let first = rows Question.Top.Index None and heap = rows Question.Top.Heap None in
      let want1 = List.filteri (fun i _ -> i < k) sorted in
      let close (e, m) (e', s) = e = e' && abs (m - Float.to_int (Float.round (s *. 1e6))) <= 1 in
      incr query_checks;
      C.check (first = heap && List.length first = List.length want1 && List.for_all2 close first want1)
        "seed %d: %S, a page of %d by the score: the walk gives [%s], the heap [%s]" seed q k
        (String.concat " " (List.map (fun (e, m) -> Printf.sprintf "%d:%d" e m) first)) (String.concat " " (List.map (fun (e, m) -> Printf.sprintf "%d:%d" e m) heap));
      (match List.rev first with
       | (e, m) :: _ ->
         let after = Some [| Value.Link e; Value.Money m |] in
         let next = rows Question.Top.Index after and nheap = rows Question.Top.Heap after in
         C.check (next = nheap) "seed %d: %S, the page after (%d, %d): the walk and the heap agree" seed q e m
       | [] -> ())
    done

(* one random group on a fork *)
let step r (db : db) things note tag title =
  let v = view db in
  let pick () = if !things = [] || Rng.int r 4 = 0 then -1 else List.nth !things (Rng.int r (List.length !things)) in
  let ops =
    List.concat
      (List.init (1 + Rng.int r 4) (fun _ ->
           let e = pick () in
           match Rng.int r 6 with
           | 0 | 1 -> [ Add (e, note, Text (sentence r)) ]
           | 2 -> [ Add (e, tag, Text (sentence r)) ]
           | 3 -> [ Add (e, title, Text (sentence r)) ]
           | 4 when e > 0 -> List.map (fun x -> Retract (e, note, x)) (values v e note)
           | _ when e > 0 -> (match values v e tag with x :: _ -> [ Retract (e, tag, x) ] | [] -> [ Add (e, tag, Text (sentence r)) ])
           | _ -> [ Add (e, note, Text (sentence r)) ]))
  in
  match write db ops with
  | Ok rc -> List.iter (fun (_, id) -> if not (List.mem id !things) then things := id :: !things) rc.things
  | Error e -> C.fail "a write failed: %s" (message e)

let run seed =
  fresh_disk ();
  let r = Rng.make seed in
  (* a merge's long terms streamed: from every entry (0) to none past a few *)
  Sbuild.stream_min := (match Rng.int r 3 with 0 -> 0 | 1 -> 1 + Rng.int r 16 | _ -> max_int);
  let early = Rng.bool r in
  let db = fork empty in
  let[@warning "-8"] (Ok [ note; tag; title ]) = declare db props in
  let lang = if Rng.bool r then "fr" else "en" in
  if early then ignore (search db [ (note, lang); (tag, "simple") ]);
  let things = ref [] in
  let v = ref (view db) in
  for i = 1 to 12 do
    let db = fork !v in
    for _ = 1 to 1 + Rng.int r 6 do step r db things note tag title done;
    if (not early) && i = 4 then ignore (search db [ (note, lang); (tag, "simple") ]);
    v := view db;
    check_entries seed !v;
    check_questions seed r !v;
    v :=
      (match Rng.int r 5 with
       | 0 -> compact !v
       | 1 when Array.length !v.runs > 0 -> merge_runs !v 1
       | 2 when Array.length !v.runs > 1 -> merge_runs !v 2
       | _ -> push !v);
    check_entries seed !v
  done;
  (* in the end, a bottom merge: every run holds the index *)
  v := compact !v;
  check_entries seed !v;
  C.check (List.for_all (fun (p, l) -> Sread.search_ready !v p l) (Schema.searches !v.schema)) "seed %d: a bottom merge leaves the index ready" seed

(* ---- on a database: the engine's merges, large groups, closes, power losses, runs of format 10 ---- *)

let ok = function Ok x -> x | Error e -> failwith (message e)

let disk_checks = ref 0

let disk_run seed =
  let r = Rng.make ((seed * 31) + 7) in
  let sim = Sim_disk.create (Rng.split r) in
  let disk = Sim_disk.disk sim in
  Engine.compact_min := 20 + Rng.int r 80;
  Resolve.large_min := 30;
  (* small chunks and spools: a large group's or a rebuild's documents in several segments, the sections through files *)
  Sbuild.chunk_bytes := 64 + Rng.int r 4096;
  Sbuild.stream_min := (match Rng.int r 3 with 0 -> 0 | 1 -> 1 + Rng.int r 16 | _ -> max_int);
  Sbuild.spill := 256 + Rng.int r 65536;
  let old = Rng.int r 4 = 0 in
  Snapshot.format10 := old;
  let db = ref (ok (open_on disk "db")) in
  let[@warning "-8"] [ note; tag; title ] = ok (declare !db props) in
  let lang = if Rng.bool r then "fr" else "en" in
  let early = Rng.bool r in
  if early then ok (search !db [ (note, lang); (tag, "simple") ]);
  let things = ref [] in
  for i = 1 to 14 do
    for _ = 1 to 1 + Rng.int r 4 do step r !db things note tag title done;
    (* a large group: new things only, its documents analysed by the merge it makes *)
    if Rng.int r 3 = 0 then begin
      let ops = List.concat (List.init (20 + Rng.int r 20) (fun j -> [ Add (-(j + 1), note, Text (sentence r)); Add (-(j + 1), tag, Text (sentence r)) ])) in
      match write !db ops with
      | Ok rc -> List.iter (fun (_, id) -> things := id :: !things) rc.things
      | Error e -> C.fail "seed %d: a large group: %s" seed (message e)
    end;
    if (not early) && i = 5 then ok (search !db [ (note, lang); (tag, "simple") ]);
    if old && i = 7 then Snapshot.format10 := false;
    (match Rng.int r 7 with
     | 0 -> ok (snapshot !db)
     | 1 -> close !db; db := ok (open_on disk "db")
     | 2 ->
       (* a power loss once the engine is idle (its background merges are its own: the simulated disk takes one
          caller at a time): every confirmed group must come back *)
       close !db;
       Sim_disk.crash sim;
       db := ok (open_on disk "db")
     | _ -> ());
    incr disk_checks;
    check_entries seed (view !db);
    check_questions seed r (view !db)
  done;
  ok (snapshot !db);
  let v = view !db in
  check_entries seed v;
  check_questions seed r v;
  C.check (List.for_all (fun (p, l) -> Sread.search_ready v p l) (Schema.searches v.schema)) "seed %d: on the disk, a snapshot leaves the index ready" seed;
  close !db;
  Snapshot.format10 := false

(* ---- the threats: a huge text, long words, bad bytes, Unicode's tricks, a flood of terms, queries that explode ---- *)

(* the streamed copy's codec against the arrays': a list written entry by entry (Sbuild.lw) is the bytes
   Postings.encode_list writes, and a cursor over those bytes (Sbuild.coded_cur) gives its entries back *)
let stream_codec () =
  let r = Rng.make 99 in
  for case = 1 to 300 do
    let n = if Rng.bool r then Rng.int r 6 else Rng.int r 700 in
    let word = Rng.int r 4 = 0 and norm = Rng.int r 4 = 0 in
    let things = Array.make n 0 in
    let e = ref (Rng.int r 100) in
    for i = 0 to n - 1 do e := !e + 1 + Rng.int r (if Rng.bool r then 3 else 5000); things.(i) <- !e done;
    let tf = Array.init n (fun _ -> if word || norm then 0 else 1 + Rng.int r 5) in
    let dl = Array.init n (fun i -> if word then 0 else tf.(i) + Rng.int r 300) in
    let pos = Array.init n (fun i -> let p = ref (Rng.int r 10) in Array.init tf.(i) (fun _ -> let x = !p in p := !p + 1 + Rng.int r 40; x)) in
    let b = Buffer.create 64 in
    Postings.encode_list ~word b n ~thing:(Array.get things) ~tf:(Array.get tf) ~dl:(Array.get dl) ~pos:(fun i j -> pos.(i).(j));
    let o = Sbuild.lw ~word ~norm in
    for i = 0 to n - 1 do Sbuild.lw_add o things.(i) tf.(i) dl.(i) pos.(i) done;
    let b2 = Buffer.create 64 in
    Sbuild.lw_bytes o b2;
    C.check (n = 0 || Buffer.contents b = Buffer.contents b2) "stream codec %d: %d entries (word %b): the same bytes as encode_list" case n word;
    let bytes = Buffer.to_bytes b in
    let c = Sbuild.coded_cur ~word bytes (Bytes.length bytes) in
    let ok = ref true and i = ref 0 in
    while c.has do
      if !i >= n || c.e <> things.(!i) || c.tf <> tf.(!i) || c.dl <> dl.(!i) || Array.sub c.ps 0 c.tf <> pos.(!i) then ok := false;
      incr i;
      c.adv ()
    done;
    C.check (!ok && !i = n) "stream codec %d: the cursor gives the %d entries back" case n;
    (* the check of a list copied as it is takes it, and no part of it, nor another count *)
    let sum = Array.fold_left ( + ) 0 (if norm then dl else tf) in
    let checks n sum len = match Sbuild.check_list ~word ~norm bytes len ~n ~sum with () -> true | exception Codec.Short -> false in
    let len = Bytes.length bytes in
    C.check (checks n sum len) "stream codec %d: the list copied checks" case;
    C.check (not (checks (n + 1) sum len) && not (checks n sum (len - 1)) && (word || norm || not (checks n (sum + 1) len)))
      "stream codec %d: a list cut, or of another count, does not check" case
  done

(* Lists as regular as an application makes them: things evenly numbered (a page and its 4 steps, 5,000 times), each
   with the same words. A block of 128 of them takes a few bytes, and every length must read back. *)
let regular_lists () =
  let bad = ref [] in
  List.iter
    (fun (word, norm) ->
      List.iter
        (fun stride ->
          let n = ref 0 in
          while !n < 6000 do
            let k = !n in
            let tf = if word || norm then 0 else 1 and dl = if word then 0 else 1 in
            let b = Buffer.create 64 in
            Postings.encode_list ~word b k ~thing:(fun i -> 65_536 + (stride * i)) ~tf:(fun _ -> tf) ~dl:(fun _ -> dl) ~pos:(fun _ _ -> 0);
            let bytes = Buffer.to_bytes b in
            (match Postings.decode_list ~word bytes 0 (Bytes.length bytes) with
             | l ->
               Postings.positions l;
               (match Sbuild.check_list ~word ~norm bytes (Bytes.length bytes) ~n:k ~sum:(k * if norm then dl else tf) with
                | () -> ()
                | exception Codec.Short -> bad := (word, norm, stride, k) :: !bad);
               if not (l.n = k && Array.for_all (( = ) true) (Array.mapi (fun i e -> e = 65_536 + (stride * i) && l.tf.(i) = tf && l.dl.(i) = dl) l.things))
               then bad := (word, norm, stride, k) :: !bad
             | exception Codec.Short -> bad := (word, norm, stride, k) :: !bad);
            (* every length to 1,200 (some ten blocks of 128), then every one within 2 of a block's edge *)
            n := if k < 1200 || (k + 3) mod 128 < 5 then k + 1 else ((k + 3 + 127) / 128 * 128) - 2
          done)
        [ 1; 2; 5; 1000 ])
    [ false, false; false, true; true, false ];
  match List.rev !bad with
  | [] -> C.check true "regular lists"
  | (word, _, stride, n) :: _ as l -> C.fail "regular lists: %d do not read back, the first of %d things %d apart (word %b)" (List.length l) n stride word

(* the same through a database: 100 notes of one word, a snapshot, one more note, a snapshot: the merge reads the
   first run's lists. Then a question, an erasure and its compaction, and an open that has it to do *)
let regular_notes () =
  let sim = Sim_disk.create (Rng.make 5) in
  let disk = Sim_disk.disk sim in
  let db = ref (ok (open_on disk "db")) in
  let[@warning "-8"] [ note; _; _ ] = ok (declare !db props) in
  ok (search !db [ (note, "simple") ]);
  let add () = List.assoc (-1) (ok (write !db [ Add (-1, note, Text "x") ])).things in
  let ids = List.init 100 (fun _ -> add ()) in
  let took what f =
    match f () with
    | Ok x -> C.check true "%s" what; Some x
    | Error e -> C.fail "regular notes: %s: %s" what (message e); None
    | exception e -> C.fail "regular notes: %s: exception %s" what (Printexc.to_string e); None
  in
  let snap what = ignore (took what (fun () -> snapshot !db)) in
  let count what n =
    ignore
      (took what (fun () ->
           Result.map
             (fun rows -> C.check (List.length rows = n) "regular notes: %s: %d notes found, %d wanted" what (List.length rows) n)
             (ask (view !db) { Question.vars = 1; items = [ Question.Match (-1, 0, [ (note, 1.) ], "x") ]; give = [| 0 |]; sort = []; limit = 0; after = None })))
  in
  snap "the first snapshot";
  count "a question on the run" 100;
  ignore (add ());
  snap "a snapshot that merges the run";
  count "a question after the merge" 101;
  ignore (ok (write !db [ Erase (List.nth ids 50, "doc") ]));
  close !db;
  match took "the open that compacts the erasure" (fun () -> open_on disk "db") with
  | None -> ()
  | Some d ->
    db := d;
    C.check (erasures d = 0) "regular notes: nothing left to compact";
    count "a question after the erasure" 100;
    close d

(* A run whose list of a term does not read although its pages check (a fault of what wrote it): the list's first block
   given a width of 127 bits, the page's, the table's and the header's CRCs made again. The merge says so and makes the
   index again from the texts: no snapshot fails, no open is refused, no note is lost. *)
let unread_index_of word =
  let sim = Sim_disk.create (Rng.make 6) in
  let disk = Sim_disk.disk sim in
  let db = ok (open_on disk "db") in
  let[@warning "-8"] [ note; _; _ ] = ok (declare db props) in
  ok (search db [ (note, "simple") ]);
  let add db s = List.assoc (-1) (ok (write db [ Add (-1, note, Text s) ])).things in
  let first = add db "x" in
  for _ = 2 to 100 do ignore (add db "x") done;
  ok (snapshot db);
  close db;
  let run = List.find (fun f -> Filename.check_suffix f ".run") (Sim_disk.files sim) in
  let b = Sim_disk.durable_bytes sim run in
  let list = Buffer.create 64 in
  Postings.encode_list list 100 ~thing:(fun i -> first + i) ~tf:(fun _ -> 1) ~dl:(fun _ -> 1) ~pos:(fun _ _ -> 0);
  let list = Buffer.contents list in
  let rec find i = if Bytes.sub_string b i (String.length list) = list then i else find (i + 1) in
  let at = find Snapshot.header in
  Bytes.set b (at + 1) '\127';
  let u32 i = Int32.to_int (Bytes.get_int32_le b i) land 0xFFFFFFFF and set i x = Bytes.set_int32_le b i (Int32.of_int x) in
  let f = (at - Snapshot.header) / Pages.size in
  let e = 24 + (8 * Snapshot.fields_of (u32 4)) in
  let field k = Int64.to_int (Bytes.get_int64_le b (24 + (8 * k))) in
  let nfields = Snapshot.fields_of (u32 4) in
  let written = field (nfields - 1) in
  let table = Snapshot.header + (written * Pages.size) in
  let size = Bytes.length b - table in
  for k = 0 to (size / 8) - 1 do
    if u32 (table + (8 * k)) = f then set (table + (8 * k) + 4) (Crc32c.bytes b (Snapshot.header + (f * Pages.size)) Pages.size)
  done;
  set e (Crc32c.bytes b table size);
  set (e + 4) (Crc32c.bytes b 0 (e + 4));
  let fd = disk.openf run false in
  disk.pwrite fd 0 b 0 (Bytes.length b);
  disk.fsync fd;
  disk.close fd;
  let db = ok (open_on disk "db") in
  C.check (notes db = []) "unread index: the run checks (%s)" (String.concat "; " (notes db));
  ignore (add db word);
  let wanted = if word = "x" then 101 else 100 in
  C.check (Result.is_ok (snapshot db)) "unread index: a merge makes it again";
  (match ask (view db) { Question.vars = 1; items = [ Question.Match (-1, 0, [ (note, 1.) ], "x") ]; give = [| 0 |]; sort = []; limit = 0; after = None } with
   | Ok rows -> C.check (List.length rows = wanted) "unread index: %d notes found after it, %d wanted" (List.length rows) wanted
   | Error e -> C.fail "unread index: %s" (message e)
   | exception e -> C.fail "unread index (a new note %S): the question raises %s" word (Printexc.to_string e));
  C.check (Sread.search_ready (view db) note (List.assoc note (Schema.searches (view db).schema))) "unread index: the index is there again";
  close db

(* the new note holds the term of the list that does not read, or another: the list is then in one run alone, copied *)
let unread_index () = List.iter unread_index_of [ "x"; "y" ]

(* lists made to cost much memory: refused before anything is allocated for what they claim *)
let hostile_lists () =
  let refused what most f =
    let a = Gc.allocated_bytes () in
    let short = match f () with _ -> false | exception Codec.Short -> true in
    let mb = (Gc.allocated_bytes () -. a) /. 1e6 in
    C.check (short && mb < most) "hostile list, %s: refused %b, %.1f MB allocated" what short mb
  in
  let list n f = let b = Buffer.create 64 in Codec.put_varint b n; f b; Buffer.to_bytes b in
  let len = 1 lsl 20 in
  let zeros = Bytes.extend (list (Pack.most len) ignore) 0 len in
  Bytes.fill zeros 4 (Bytes.length zeros - 4) '\000';
  refused "more entries than the run has things" 1. (fun () -> Postings.decode_list ~things:1000 zeros 0 (Bytes.length zeros));
  let tf_of tf np b = Pack.put_ints b 5 Fun.id; Pack.put_ints b 5 (fun _ -> tf); Pack.put_ints b 5 (fun _ -> 1); Codec.put_varint b np in
  List.iter
    (fun (what, tf, np) ->
      let b = list 5 (tf_of tf np) in
      refused what 1. (fun () -> Postings.positions (Postings.decode_list b 0 (Bytes.length b))))
    [ "terms repeated 2^25 times", 1 lsl 25, 1; "the same, its positions' count with it", 1 lsl 25, 5 lsl 25; "a negative count", -1, 0;
      "a sum that wraps", max_int, 5 * max_int land max_int ]

(* a run's text order (format 9, Prefix), now sorted by prefix keys: texts sharing 14 bytes and more, texts with NUL
   bytes, texts that are prefixes of others, all in the order of their bytes *)
let text_order () =
  let r = Rng.make 5 in
  let sim = Sim_disk.create (Rng.make 6) in
  let db = ok (open_on (Sim_disk.disk sim) "db") in
  let[@warning "-8"] [ p ] = ok (declare db [ prop "t/text" Ttext ]) in
  let stems = [| ""; "Il est"; "Il est né à "; "The quick brown fox "; "\000\000"; "a"; "ab" |] in
  let texts =
    List.init 3000 (fun _ ->
        stems.(Rng.int r (Array.length stems)) ^ String.init (Rng.int r 20) (fun _ -> if Rng.int r 10 = 0 then '\000' else Char.chr (97 + Rng.int r 3)))
  in
  List.iteri (fun i t -> if i mod 500 = 0 then ignore (ok (write db [ Add (-1, p, Text (t ^ "!")) ])); ignore (ok (write db [ Add (-1, p, Text t) ]))) texts;
  ok (snapshot db);
  let v = view db in
  let b = v.runs.(0).a in
  let s, n = Store.tord_range b p in
  let got = List.init n (fun i -> Store.text v (v.runs.(0).s0 + Store.tord_word b (s + i))) in
  let want = List.sort_uniq String.compare got in
  C.check (got = want && n = List.length (List.sort_uniq compare (List.map (fun t -> t) texts @ List.filteri (fun i _ -> i mod 500 = 0) (List.map (fun t -> t ^ "!") texts))))
    "text order: %d texts of the run in the order of their bytes" n;
  close db

(* A load's memory stays bounded: a searchable property loaded in large groups, merged and snapshotted, first 20,000
   documents, then 80,000; the top of the major heap above where it began may grow at most twice for 4 times the
   documents (measured 2026-12-02: 1.5 times, and 1.2 times without the search; a path that holds a run's texts or a
   term's list whole grows near 4 times). Run first, alone, on one domain, on the real disk (the simulated one keeps
   its files in the heap), with a small cache, chunks, spool and stream threshold, so that each bounded path is taken
   at this scale. *)
let memory_bound () =
  let domains = !Bulk.domains and large = !Resolve.large_min and sm = !Sbuild.stream_min and cb = !Sbuild.chunk_bytes and sp = !Sbuild.spill in
  Bulk.domains := 1;
  Resolve.large_min := 1000;
  Sbuild.stream_min := 2048;
  Sbuild.chunk_bytes := 128 lsl 10;
  Sbuild.spill := 256 lsl 10;
  set_cache (2 lsl 20);
  let r = Rng.make 11 in
  let vocab = Array.init 4000 (fun i -> Printf.sprintf "w%dx%d" i (i * 7919 mod 1000)) in
  let doc () = String.concat " " (List.init 60 (fun _ -> vocab.(min (Array.length vocab - 1) (Rng.int r 50 * Rng.int r 80)))) in
  (* on the real disk: the simulated one keeps its files in the heap *)
  let tmp = Option.value (Sys.getenv_opt "CEPHEUS_TMP") ~default:(Filename.get_temp_dir_name ()) in
  let dir = Filename.concat tmp (Printf.sprintf "cepheus-search-memory-%d" (Unix.getpid ())) in
  let db = ok (open_ dir) in
  let[@warning "-8"] [ p ] = ok (declare db [ prop "m/text" Ttext ]) in
  ok (search db [ (p, "en") ]);
  let load n = for _ = 1 to n / 2000 do ignore (ok (write db (List.init 2000 (fun i -> Add (-1 - i, p, Text (doc ())))))) done; ok (snapshot db) in
  let top () = Gc.full_major (); (Gc.quick_stat ()).top_heap_words * 8 in
  let h0 = top () in
  load 20_000;
  let h1 = top () in
  load 60_000;
  let h2 = top () in
  Printf.printf "memory bound: the top heap %d KB above the start after 20,000 documents, %d KB after 80,000\n" ((h1 - h0) / 1024) ((h2 - h0) / 1024);
  C.check (h2 - h0 <= 2 * (h1 - h0)) "memory bound: 4 times the documents, the top heap %d KB above the start against %d KB (at most twice)" ((h2 - h0) / 1024) ((h1 - h0) / 1024);
  close db;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  Bulk.domains := domains;
  Resolve.large_min := large;
  Sbuild.stream_min := sm;
  Sbuild.chunk_bytes := cb;
  Sbuild.spill := sp;
  set_cache (1 lsl 30)

let threats () =
  let db = fork empty in
  let[@warning "-8"] [ note ] = ok (declare db [ prop "t/note" Ttext ]) in
  ok (search db [ (note, "en") ]);
  let add x = thing (ok (write db [ Add (-1, note, Text x) ])) (-1) in
  let found ?timeout q =
    match ask ?timeout (view db) { Question.vars = 1; items = [ Question.Match (-1, 0, [ (note, 1.) ], q) ]; give = [| 0 |]; sort = []; limit = 0; after = None } with
    | Ok rows -> Ok (List.sort compare (List.map (fun r -> match r.(0) with Value.Link e -> e | _ -> -1) rows))
    | Error e -> Error (message e)
  in
  let has q e = match found q with Ok l -> List.mem e l | Error _ -> false in
  let time f = let t0 = Unix.gettimeofday () in let r = f () in r, Unix.gettimeofday () -. t0 in
  (* a huge text: 10 MiB, its first MiB analysed and indexed, the rest kept and not searchable *)
  let b = Buffer.create (10 lsl 20) in
  Buffer.add_string b "early ";
  let i = ref 0 in
  while Buffer.length b < (1 lsl 20) + 1000 do Buffer.add_string b (Printf.sprintf "w%d " (!i mod 5000)); incr i done;
  Buffer.add_string b "lateword ";
  while Buffer.length b < 10 lsl 20 do Buffer.add_string b "filler " done;
  let huge, dt = time (fun () -> add (Buffer.contents b)) in
  Printf.printf "  a text of 10 MiB written in %.0f ms (its first MiB analysed)\n" (dt *. 1000.);
  C.check (has "early" huge) "threats: a word of a huge text's first MiB is found";
  C.check (not (has "lateword" huge)) "threats: a word past the first MiB is not indexed";
  C.check (List.length (values (view db) huge note) = 1) "threats: the huge text is kept whole";
  (* a word of 1,000 bytes: skipped, its neighbours indexed; bytes that are no UTF-8: separators *)
  let long = add (String.make 1000 'x' ^ " neighbour") in
  C.check (has "neighbour" long && found (String.make 1000 'x') = Ok []) "threats: a word of 1,000 bytes is skipped, its neighbour found";
  let bad = add "\xff\xfeabc\xc3 def\x80" in
  C.check (has "abc" bad && has "def" bad) "threats: bytes that are no UTF-8 separate words";
  (* Unicode: canonical and compatibility equivalents are one word; default ignorables vanish; homoglyphs stay *)
  let nfc = add "\xc3\xa9l\xc3\xa8ve" (* élève, composed *) and nfd = add "e\xcc\x81le\xcc\x80ve" (* the same, decomposed *) in
  C.check (has "\xc3\xa9l\xc3\xa8ve" nfd && has "e\xcc\x81le\xcc\x80ve" nfc && has "eleve" nfc) "threats: NFC and NFD texts are one word, and so without accents";
  let wide = add "\xef\xbd\x90\xef\xbd\x81\xef\xbd\x92\xef\xbd\x89\xef\xbd\x93" (* ｐａｒｉｓ *) in
  C.check (has "paris" wide) "threats: fullwidth letters are their compatibility form";
  let soft = add "pa\xc2\xadris" (* a soft hyphen inside *) in
  C.check (has "paris" soft) "threats: a soft hyphen inside a word vanishes (Default_Ignorable)";
  let zw = add "foo\xe2\x80\x8bbar" (* a zero-width space *) in
  C.check (has "foo" zw && has "bar" zw && not (has "foobar" zw)) "threats: a zero-width space separates two words (UAX #29)";
  let cyr = add "\xd1\x80aris" (* a Cyrillic er then Latin *) in
  C.check (not (has "paris" cyr) && has "\xd1\x80aris" cyr) "threats: a homoglyph stays itself: Cyrillic er is not p";
  (* a flood of terms: 100,000 distinct words in one value, then 20 values of 20,000 *)
  let flood n k = String.concat " " (List.init n (fun j -> Printf.sprintf "f%dx%d" k j)) in
  let f1, dt = time (fun () -> add (flood 100_000 0)) in
  Printf.printf "  100,000 distinct words in one value: %.0f ms\n" (dt *. 1000.);
  let _, dt = time (fun () -> ok (write db (List.init 20 (fun k -> Add (-1 - k, note, Text (flood 20_000 (k + 1))))))) in
  Printf.printf "  20 values of 20,000 distinct words in one group: %.0f ms, the delta's changes %d\n" (dt *. 1000.) (view db).delta.dn;
  let r, dt = time (fun () -> found "f0x99999") in
  C.check (r = Ok [ f1 ]) "threats: after a flood of terms, a word is found";
  Printf.printf "  a word among 500,000 terms of the delta: %.2f ms\n" (dt *. 1000.);
  (* queries that explode: a prefix of 500,000 words, a fuzzy word over them, many clauses, a long query *)
  let r, dt = time (fun () -> found "f*") in
  C.check (match r with Ok l -> l <> [] | Error _ -> false) "threats: a prefix of 500,000 words answers";
  Printf.printf "  f* over 500,000 words (128 expansions at most): %.1f ms\n" (dt *. 1000.);
  Fuzzy.reads := 0;
  let r, dt = time (fun () -> found "f3x1999~2") in
  C.check (match r with Ok l -> l <> [] | Error _ -> false) "threats: a fuzzy word over 500,000 words answers";
  Printf.printf "  f3x1999~2 over 500,000 words: %.1f ms, %d words read\n" (dt *. 1000.) !Fuzzy.reads;
  C.check (match found (String.make 1025 'a') with Error m -> String.length m > 0 | Ok _ -> false) "threats: a query of 1,025 bytes is refused";
  C.check (match found (String.concat " " (List.init 65 (fun i -> Printf.sprintf "w%d" i))) with Error _ -> true | Ok _ -> false) "threats: 65 clauses are refused";
  C.check (match found "-early" with Error _ -> true | Ok _ -> false) "threats: a query of -words only is refused";
  C.check (found "the of" = Ok []) "threats: a query of stop words only matches nothing";
  let r = found ~timeout:0.001 (String.concat " OR " (List.init 30 (fun k -> Printf.sprintf "f%d*" k))) in
  C.check (match r with Error m -> String.length m > 7 && String.sub m 0 7 = "timeout" | Ok _ -> false)
    "threats: a search past its time stops with Timeout (%s)" (match r with Error m -> m | Ok l -> string_of_int (List.length l) ^ " rows")

let () =
  let seeds = ref 100 and one = ref (-1) in
  Arg.parse [ "--seeds", Arg.Set_int seeds, "N"; "--seed", Arg.Set_int one, "S" ] (fun _ -> ()) "search.exe";
  if !one >= 0 then (run !one; disk_run !one) else begin memory_bound (); stream_codec (); regular_lists (); regular_notes (); unread_index (); hostile_lists (); text_order (); threats (); for s = 1 to !seeds do run s; if s <= max 10 (!seeds / 5) then disk_run s done end;
  Printf.printf "search: %d term lists checked on %d ready views (%d not ready), %d questions (%d pages walked in the scores' order), %d steps on a disk\n" !list_checks !ready !unready !query_checks (Atomic.get Question.Top.ranked_walks) !disk_checks;
  C.finish "search"
