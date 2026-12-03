(* The full-text benchmark's Cepheus side (bench/fulltext/run.sh drives it beside the giants):
     fbench load DOCS DIR [--batch N]     a corpus of JSON lines ({"id", "lang", "title", "text", ...}) loaded into
                                          the database DIR: per language, its title and text searchable in it
                                          (fr/title, fr/text, en/title, en/text), every other field a property of
                                          doc/; groups of N documents (large groups), then a snapshot. Prints the
                                          documents, the seconds of the load and of the snapshot, docs/s, the bytes
                                          of DIR and the peak memory.
     fbench query DIR QUERIES OUT [--fields text|both] [--limit K]
                                          each query (qid, lang, query, filter: TSV) asked as a question, a Match of
                                          the language's fields sorted by its score, Limit K (20), the filter a
                                          pattern (field=value, an Int or a Text of doc/); its rows' ids and its
                                          time: OUT, TSV qid rank docid latency_us.
     fbench writes DIR N [--searchable] [--memory]
                                          N groups of one document each (a title and a text), confirmed one by
                                          one: writes per second, with or without the fields searchable; with
                                          --memory on a fork in memory (no disk, no fsync: the CPU's cost alone). *)

open Cepheus
open Cepheus_search

let () = Search.install ()

let ok what = function Ok x -> x | Error e -> failwith (what ^ ": " ^ message e)

(* ---- a JSON object of one level: strings, numbers, booleans, null ---- *)

let utf8 b c =
  if c < 0x80 then Buffer.add_char b (Char.chr c)
  else if c < 0x800 then (Buffer.add_char b (Char.chr (0xC0 lor (c lsr 6))); Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F))))
  else if c < 0x10000 then begin
    Buffer.add_char b (Char.chr (0xE0 lor (c lsr 12)));
    Buffer.add_char b (Char.chr (0x80 lor ((c lsr 6) land 0x3F)));
    Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F)))
  end
  else begin
    Buffer.add_char b (Char.chr (0xF0 lor (c lsr 18)));
    Buffer.add_char b (Char.chr (0x80 lor ((c lsr 12) land 0x3F)));
    Buffer.add_char b (Char.chr (0x80 lor ((c lsr 6) land 0x3F)));
    Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F)))
  end

type json = S of string | N of float | B of bool | Null

let parse_object (s : string) =
  let n = String.length s and i = ref 0 in
  let skip () = while !i < n && (s.[!i] = ' ' || s.[!i] = '\t' || s.[!i] = '\r' || s.[!i] = '\n') do incr i done in
  let expect c = skip (); if !i >= n || s.[!i] <> c then failwith (Printf.sprintf "JSON: %c expected at %d" c !i); incr i in
  let hex4 () = let x = int_of_string ("0x" ^ String.sub s !i 4) in i := !i + 4; x in
  let str () =
    expect '"';
    let b = Buffer.create 64 in
    while s.[!i] <> '"' do
      if s.[!i] = '\\' then begin
        incr i;
        (match s.[!i] with
         | 'n' -> Buffer.add_char b '\n' | 't' -> Buffer.add_char b '\t' | 'r' -> Buffer.add_char b '\r'
         | 'b' -> Buffer.add_char b '\b' | 'f' -> Buffer.add_char b '\012'
         | 'u' ->
           incr i;
           let c = hex4 () in
           let c =
             if c >= 0xD800 && c < 0xDC00 && !i + 6 <= n && s.[!i] = '\\' && s.[!i + 1] = 'u' then (i := !i + 2; let d = hex4 () in 0x10000 + ((c - 0xD800) lsl 10) + (d - 0xDC00))
             else c
           in
           utf8 b c;
           decr i
         | c -> Buffer.add_char b c);
        incr i
      end
      else (Buffer.add_char b s.[!i]; incr i)
    done;
    incr i;
    Buffer.contents b
  in
  let value () =
    skip ();
    match s.[!i] with
    | '"' -> S (str ())
    | 't' -> i := !i + 4; B true
    | 'f' -> i := !i + 5; B false
    | 'n' -> i := !i + 4; Null
    | _ ->
      let j = !i in
      while !i < n && (match s.[!i] with '0' .. '9' | '-' | '+' | '.' | 'e' | 'E' -> true | _ -> false) do incr i done;
      N (float_of_string (String.sub s j (!i - j)))
  in
  expect '{';
  let out = ref [] in
  skip ();
  if s.[!i] = '}' then []
  else begin
    let go = ref true in
    while !go do
      let k = str () in
      expect ':';
      out := (k, value ()) :: !out;
      skip ();
      if s.[!i] = ',' then incr i else (expect '}'; go := false)
    done;
    List.rev !out
  end

(* ---- measures ---- *)

(* a field of /proc/self/status, in kB *)
let status field =
  let ic = open_in "/proc/self/status" in
  let r = ref 0 and n = String.length field in
  (try while true do let l = input_line ic in if String.length l > n && String.sub l 0 n = field then r := Scanf.sscanf (String.sub l (n + 1) (String.length l - n - 1)) " %d kB" Fun.id done with End_of_file -> ());
  close_in ic;
  !r

let rss_peak () = status "VmHWM:"

(* FBENCH_TRACE set: after each group of a load, its documents, the time, the resident set and the OCaml heap on
   stderr, to see where the memory goes *)
let trace = Sys.getenv_opt "FBENCH_TRACE" <> None
let say_mem t0 what =
  if trace then begin
    let g = Gc.quick_stat () in
    Printf.eprintf "fbench %s: %.1f s, rss %d MB (peak %d), major heap %d MB, its top %d MB\n%!" what (Unix.gettimeofday () -. t0)
      (status "VmRSS:" / 1024) (rss_peak () / 1024) (g.heap_words * 8 / 1048576) (g.top_heap_words * 8 / 1048576)
  end

let rec du path =
  match (Unix.lstat path).st_kind with
  | Unix.S_DIR -> Array.fold_left (fun n f -> n + du (Filename.concat path f)) 0 (Sys.readdir path)
  | Unix.S_REG -> (Unix.lstat path).st_size
  | _ -> 0

let now () = Unix.gettimeofday ()

let fields_of_lang = [ "fr", [ "fr/title"; "fr/text" ]; "en", [ "en/title"; "en/text" ] ]

(* the title's weight beside the text's (1: Lucene's MultiFieldQueryParser, which sums the fields' scores) *)
let title_weight = 1.

(* ---- load ---- *)

let load docs dir batch ~plain =
  (* FBENCH_LARGE_MIN: the operations a group needs to take the large groups' way (Resolve.large_min) *)
  (match Sys.getenv_opt "FBENCH_LARGE_MIN" with Some n -> Resolve.large_min := int_of_string n | None -> ());
  (* FBENCH_CACHE: the cache's size in MiB (Cepheus.set_cache; 1 GiB by default) *)
  (match Sys.getenv_opt "FBENCH_CACHE" with Some m -> set_cache (int_of_string m lsl 20) | None -> ());
  let db = ok "open" (open_ dir) in
  (* the schema from the first document: its other fields' types *)
  let ic = open_in_bin docs in
  let first = parse_object (input_line ic) in
  close_in ic;
  let extra = List.filter_map (fun (k, v) -> if List.mem k [ "lang"; "title"; "text" ] then None else Some (k, match v with N _ -> Tint | _ -> Ttext)) first in
  let props = List.map (fun (k, t) -> prop ("doc/" ^ k) t) extra @ List.concat_map (fun (_, ps) -> List.map (fun p -> prop p Ttext) ps) fields_of_lang in
  let ids = ok "declare" (declare db props) in
  let id name = List.assoc name (List.combine (List.map (fun (d : prop) -> d.name) props) ids) in
  if not plain then ok "search" (search db (List.concat_map (fun (l, ps) -> List.map (fun p -> id p, l) ps) fields_of_lang));
  let ic = open_in_bin docs in
  let t0 = now () and n = ref 0 and bytes = ref 0 in
  let ops = ref [] and k = ref 0 in
  let flush () =
    if !ops <> [] then (ignore (ok "write" (write db !ops)); ops := []; k := 0; say_mem t0 (Printf.sprintf "%d documents" !n))
  in
  (try
     while true do
       let o = parse_object (input_line ic) in
       incr n;
       incr k;
       let e = - !k in
       let lang = match List.assoc_opt "lang" o with Some (S l) -> l | _ -> "en" in
       List.iter
         (fun (key, v) ->
           match key, v with
           | ("title" | "text"), S x ->
             bytes := !bytes + String.length x;
             if x <> "" then ops := Add (e, id (lang ^ "/" ^ key), Text x) :: !ops
           | "lang", _ -> ()
           | key, N f when List.mem_assoc key extra -> ops := Add (e, id ("doc/" ^ key), Int (Float.to_int f)) :: !ops
           | key, S x when List.mem_assoc key extra -> ops := Add (e, id ("doc/" ^ key), Text x) :: !ops
           | _ -> ())
         o;
       if !k >= batch then flush ()
     done
   with End_of_file -> ());
  flush ();
  close_in ic;
  let t1 = now () in
  say_mem t0 "before the snapshot";
  ok "snapshot" (snapshot db);
  let t2 = now () in
  say_mem t0 "after the snapshot";
  close db;
  let size = du dir in
  Printf.printf "documents %d, text %d bytes, load %.1f s, snapshot %.1f s, %.0f docs/s, %d bytes on disk (%.2f of the text), peak %d MB\n%!" !n !bytes
    (t1 -. t0) (t2 -. t1) (float !n /. (t2 -. t0)) size (float size /. float !bytes) (rss_peak () / 1024)

(* ---- queries ---- *)

(* a query of a kind of bench/fulltext's sets in the syntax of Match, as the giants' runners write theirs: words
   lower-cased (OR in capitals would be an operator), all of which must match; a phrase quoted; a prefix starred
   (scored here, constant in Lucene); a fuzzy word at 1 edit; the judged questions their words, OR *)
let syntax kind q =
  let q = String.lowercase_ascii q in
  match kind with
  | "phrase" -> "\"" ^ q ^ "\""
  | "prefix" -> q ^ "*"
  | "fuzzy" -> q ^ "~1"
  | "judged" ->
    let en = Option.get (Analyze.of_name "simple") in
    let ws = ref [] in
    ignore (Analyze.iter en q (fun ~pos:_ ~start ~stop ~term:_ ~word:_ -> ws := String.sub q start (stop - start) :: !ws));
    String.concat " OR " (List.rev !ws)
  | _ -> q

let query dir queries out ~both ~limit =
  let db = ok "open" (open_ dir) in
  let v = view db in
  let pid name = match property v name with Some p -> p | None -> failwith ("no property " ^ name) in
  let doc_id = pid "doc/id" in
  let oc = open_out_bin out in
  let ic = open_in_bin queries in
  let lat = ref [] in
  let kind = Option.value (Sys.getenv_opt "KIND") ~default:"term" in
  let warm = match Sys.getenv_opt "WARM" with Some w -> int_of_string w | None -> 0 in
  let lines = ref [] in
  (try while true do lines := input_line ic :: !lines done with End_of_file -> ());
  let lines = List.rev !lines in
  let pass timed = List.iter (fun l -> try ignore (timed l) with Exit -> ()) lines in
  let ask_line ~timed l =
       match String.split_on_char '\t' l with
       | qid :: lang :: q :: rest when qid <> "qid" ->
         let q = syntax kind q in
         let filter = match rest with f :: _ -> String.trim f | [] -> "" in
         let fields =
           List.filter_map
             (fun f -> if (not both) && Filename.basename f = "title" then None else Some (pid f, if Filename.basename f = "title" then title_weight else 1.))
             (List.assoc lang fields_of_lang)
         in
         (* variables: 0 the thing, 1 its id, 2 a filter's value; the score computed after them *)
         let filter_items, nv =
           match String.index_opt filter '=' with
           | Some i when filter <> "" ->
             let k = String.sub filter 0 i and x = String.sub filter (i + 1) (String.length filter - i - 1) in
             let p = pid ("doc/" ^ k) in
             let value = match describe v p with Some { typ = Tint; _ } -> Value.Int (int_of_string x) | _ -> Value.Text x in
             [ Question.Pattern { e = Var 0; p; v = Val value } ], 2
           | _ -> [], 2
         in
         let qu =
           { Question.vars = nv; items = Question.Match (nv, 0, fields, q) :: Question.Pattern { e = Var 0; p = doc_id; v = Var 1 } :: filter_items;
             give = [| 1; nv |]; sort = [ { Question.col = 1; desc = true } ]; limit; after = None }
         in
         let t0 = now () in
         let rows = match ask (view db) qu with Ok r -> r | Error e -> prerr_endline (qid ^ ": " ^ message e); [] in
         let us = Float.to_int ((now () -. t0) *. 1e6) in
         if timed then begin
           lat := us :: !lat;
           List.iteri (fun r row -> Printf.fprintf oc "%s\t%d\t%s\t%d\n" qid (r + 1) (match row.(0) with Value.Int i -> string_of_int i | x -> Value.to_string x) us) rows;
           if rows = [] then Printf.fprintf oc "%s\t0\t-1\t%d\n" qid us
         end
       | _ -> ()
  in
  for _ = 1 to warm do pass (ask_line ~timed:false) done;
  pass (ask_line ~timed:true);
  close_in ic;
  close_out oc;
  let a = Array.of_list !lat in
  Array.sort compare a;
  let pct q = if a = [||] then 0 else a.(min (Array.length a - 1) (Float.to_int (q *. float (Array.length a)))) in
  Printf.printf "queries %d, p50 %d us, p99 %d us, peak %d MB\n%!" (Array.length a) (pct 0.5) (pct 0.99) (rss_peak () / 1024);
  close db

(* ---- writes ---- *)

let writes dir n ~searchable ~memory =
  let db = if memory then fork empty else ok "open" (open_ dir) in
  let[@warning "-8"] [ title; text ] = ok "declare" (declare db [ prop "w/title" Ttext; prop "w/text" Ttext ]) in
  if searchable then ok "search" (search db [ (title, "en"); (text, "en") ]);
  let r = Rng.make 7 in
  let words = [| "invoice"; "client"; "late"; "payment"; "delivery"; "order"; "paid"; "account"; "bank"; "transfer"; "refund"; "notice" |] in
  let sentence k = String.concat " " (List.init k (fun _ -> words.(Rng.int r (Array.length words)) ^ string_of_int (Rng.int r 50))) in
  let t0 = now () in
  for _ = 1 to n do ignore (ok "write" (write db [ Add (-1, title, Text (sentence 6)); Add (-1, text, Text (sentence 60)) ])) done;
  let dt = now () -. t0 in
  Printf.printf "writes %d (%s%s), %.1f s, %.0f writes/s, %.1f us a write\n%!" n (if searchable then "searchable" else "not searchable") (if memory then ", in memory" else "") dt (float n /. dt) (dt *. 1e6 /. float n);
  close db

(* ---- where the bytes of the search sections go ---- *)

let stats dir =
  let db = ok "open" (open_ dir) in
  let v = view db in
  Array.iteri
    (fun j (r : Store.run) ->
      let b = r.a in
      let q = Sread.sr_q b in
      Printf.printf "run %d: part a %d bytes, its search section %d bytes, %d properties\n" j (b.len - b.o_erank) (b.len - b.o_search) q;
      for k = 0 to q - 1 do
        let body = Sread.sr_body b in
        let terms = ref 0 and words = ref 0 and tl = ref 0 and wl = ref 0 and nl = ref 0 and recs = ref 0 and ten = ref 0 and wen = ref 0 and short = ref 0 in
        for sg = 0 to Sread.sr_segments b k - 1 do
          let nb = Sread.sr_seg b k sg 1 and dir = body + Sread.sr_seg b k sg 2 in
          for bl = 0 to nb - 1 do
            let x = body + Store.ci64 b (dir + (8 * bl)) in
            let blk = Sread.decode_block b x ~fields:true in
            recs := !recs + (blk.lists - x);
            Array.iteri
              (fun i t ->
                let n = blk.nums.(3 * i) and len = blk.nums.((3 * i) + 2) in
                if n <= 2 then incr short;
                if t = "" then nl := !nl + len
                else if Postings.is_word t then (incr words; wl := !wl + len; wen := !wen + n)
                else (incr terms; tl := !tl + len; ten := !ten + n))
              blk.strs
          done
        done;
        Printf.printf "  property %d: %d terms (%d entries, lists %d bytes), %d words (%d entries, lists %d bytes), norms %d bytes, records %d bytes, %d lists of 1 or 2 entries\n"
          (Sread.sr_entry b k 0) !terms !ten !tl !words !wen !wl !nl !recs !short
      done)
    v.runs;
  close db

let () =
  match Array.to_list Sys.argv with
  | _ :: "stats" :: dir :: _ -> stats dir
  | _ :: "load" :: docs :: dir :: rest ->
    let rec batch = function "--batch" :: b :: _ -> int_of_string b | _ :: r -> batch r | [] -> 10_000 in
    load docs dir (batch rest) ~plain:(List.mem "--plain" rest)
  | _ :: ("query" | "run") :: dir :: queries :: out :: rest ->
    let rec opts both limit = function "--fields" :: f :: r -> opts (f = "both") limit r | "--limit" :: k :: r -> opts both (int_of_string k) r | _ -> both, limit in
    let both, limit = opts true 20 rest in
    query dir queries out ~both ~limit
  | _ :: "writes" :: dir :: n :: rest -> writes dir (int_of_string n) ~searchable:(List.mem "--searchable" rest) ~memory:(List.mem "--memory" rest)
  | _ -> prerr_endline "fbench load DOCS DIR [--batch N] | query DIR QUERIES OUT [--fields text|both] [--limit K] | writes DIR N [--searchable] [--memory]"; exit 2
