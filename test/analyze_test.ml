(* Tests of the text analyzer (Analyze) and of the Levenshtein automata (Fuzzy).

   analyze_test.exe [--data DIR] [--full DIR] [--bench]
   --data DIR: the committed samples (default data, then test/data): WordBreakTest.txt (whole), normalization.txt
               (a sample of NormalizationTest.txt), stem_en.tsv and stem_fr.tsv (samples of snowball-data).
   --full DIR: the downloaded files too: DIR/ucd/NormalizationTest.txt, DIR/ucd/auxiliary/WordBreakTest.txt,
               DIR/snowball-data/{english,french}/{voc,output}.txt, and DIR/gen/fold_cp.txt, DIR/gen/fold_str.txt
               (toNFKC_Casefold by Python, written by tools/unicode/gen.py --expect DIR/gen).
   --bench:    the speed of iter, in MB/s.
   Every failure prints a FAIL line; the last line counts checks and failures; the exit code is 1 on any failure. *)

open Cepheus
open Cepheus_search

let checks = ref 0
let failures = ref 0

let fail fmt = Printf.ksprintf (fun s -> incr failures; Printf.printf "FAIL %s\n%!" s) fmt

let check cond fmt =
  incr checks;
  Printf.ksprintf (fun s -> if not cond then (incr failures; Printf.printf "FAIL %s\n%!" s)) fmt

(* for loops of many checks: count one, print the failure only (at most [cap] of a kind) *)
let quiet ok cap shown what =
  incr checks;
  if not ok then begin
    incr failures;
    if !shown < cap then (incr shown; Printf.printf "FAIL %s\n%!" (what ()))
  end

let section name = Printf.printf "- %s\n%!" name

let fr = Option.get (Analyze.of_name "fr")
let en = Option.get (Analyze.of_name "en")
let simple = Option.get (Analyze.of_name "simple")

let utf8 cps =
  let b = Buffer.create 16 in
  List.iter (fun c -> Buffer.add_utf_8_uchar b (Uchar.of_int c)) cps;
  Buffer.contents b

let hex_cps s = utf8 (List.map (fun x -> int_of_string ("0x" ^ x)) (List.filter (( <> ) "") (String.split_on_char ' ' s)))

let show s =
  let b = Buffer.create 16 in
  String.iter (fun c -> if Char.code c >= 0x20 && Char.code c < 0x7F then Buffer.add_char b c else Buffer.add_string b (Printf.sprintf "\\x%02x" (Char.code c))) s;
  "\"" ^ Buffer.contents b ^ "\""

let read_lines path =
  let ic = open_in_bin path in
  let rec go acc = match input_line ic with l -> go (l :: acc) | exception End_of_file -> close_in ic; List.rev acc in
  go []

let words lang s =
  let l = ref [] in
  let n = Analyze.iter lang s (fun ~pos ~start ~stop ~term ~word -> l := (pos, start, stop, term, word) :: !l) in
  (n, List.rev !l)

let terms lang s = List.map (fun (_, _, _, t, _) -> t) (snd (words lang s))
let wordsof lang s = List.map (fun (_, _, _, _, w) -> w) (snd (words lang s))

let strings l = "[" ^ String.concat "; " (List.map show l) ^ "]"

(* ---- UAX #29 ---- *)

let wordbreak_file path =
  let lines = read_lines path in
  let n = ref 0 and bad = ref 0 and shown = ref 0 in
  List.iteri
    (fun lno line ->
      let line = match String.index_opt line '#' with Some k -> String.sub line 0 k | None -> line in
      let toks = List.filter (( <> ) "") (String.split_on_char ' ' (String.trim (String.map (fun c -> if c = '\t' then ' ' else c) line))) in
      if toks <> [] then begin
        incr n;
        let b = Buffer.create 32 and want = ref [] in
        List.iter
          (fun tok ->
            if tok = "\xc3\xb7" then want := Buffer.length b :: !want
            else if tok = "\xc3\x97" then ()
            else Buffer.add_utf_8_uchar b (Uchar.of_int (int_of_string ("0x" ^ tok))))
          toks;
        let s = Buffer.contents b in
        let got = ref [] in
        Analyze.segments s (fun ~start ~stop:_ ~word:_ -> got := start :: !got);
        let got = List.rev (String.length s :: !got) and want = List.rev !want in
        let ok = got = want in
        if not ok then incr bad;
        quiet ok 20 shown (fun () ->
            Printf.sprintf "%s line %d: boundaries [%s], UAX #29 says [%s]" (Filename.basename path) (lno + 1)
              (String.concat " " (List.map string_of_int got)) (String.concat " " (List.map string_of_int want)))
      end)
    lines;
  Printf.printf "  WordBreakTest: %d lines, %d wrong\n%!" !n !bad

(* ---- normalization ---- *)

let normalization_file path =
  let n = ref 0 and bad = ref 0 and shown = ref 0 in
  List.iter
    (fun line ->
      if line <> "" && line.[0] <> '#' && line.[0] <> '@' then begin
        let line = match String.index_opt line '#' with Some k -> String.sub line 0 k | None -> line in
        match String.split_on_char ';' line with
        | c1 :: c2 :: c3 :: c4 :: c5 :: _ ->
            incr n;
            let c = Array.map hex_cps [| c1; c2; c3; c4; c5 |] in
            let one name ok = quiet ok 20 shown (fun () -> Printf.sprintf "NormalizationTest %s: %s" c1 name); if not ok then incr bad in
            one "NFC c1 c2 c3 = c2" (List.for_all (fun k -> Analyze.nfc c.(k) = c.(1)) [ 0; 1; 2 ]);
            one "NFC c4 c5 = c4" (List.for_all (fun k -> Analyze.nfc c.(k) = c.(3)) [ 3; 4 ]);
            one "NFD c1 c2 c3 = c3" (List.for_all (fun k -> Analyze.nfd c.(k) = c.(2)) [ 0; 1; 2 ]);
            one "NFD c4 c5 = c5" (List.for_all (fun k -> Analyze.nfd c.(k) = c.(4)) [ 3; 4 ]);
            let f = Analyze.fold c.(0) in
            one "fold the same for c1 .. c5" (Array.for_all (fun x -> Analyze.fold x = f) c)
        | _ -> ()
      end)
    (read_lines path);
  Printf.printf "  NormalizationTest: %d lines, %d checks wrong\n%!" !n !bad

(* fold of every code point against Python's (gen.py --expect) *)
let fold_cp_file path =
  let want = Hashtbl.create 20000 in
  List.iter
    (fun line ->
      if line <> "" && line.[0] <> '#' then
        match String.split_on_char ';' line with
        | [ cp; r ] -> Hashtbl.replace want (int_of_string ("0x" ^ cp)) (hex_cps r)
        | _ -> fail "fold_cp.txt: a line %s" line)
    (read_lines path);
  let bad = ref 0 and shown = ref 0 and n = ref 0 in
  for c = 0 to 0x10FFFF do
    if c < 0xD800 || c > 0xDFFF then begin
      incr n;
      let s = utf8 [ c ] in
      let w = match Hashtbl.find_opt want c with Some r -> r | None -> s in
      let got = Analyze.fold s in
      let ok = got = w in
      if not ok then incr bad;
      quiet ok 20 shown (fun () -> Printf.sprintf "fold U+%04X: %s, Python %s" c (show got) (show w))
    end
  done;
  Printf.printf "  fold of every code point: %d, %d unlike Python\n%!" !n !bad

let fold_str_file path =
  let bad = ref 0 and shown = ref 0 and n = ref 0 in
  List.iter
    (fun line ->
      if line <> "" && line.[0] <> '#' then
        match String.split_on_char ';' line with
        | [ s; r ] ->
            incr n;
            let s = hex_cps s and r = hex_cps r in
            let got = Analyze.fold s in
            let ok = got = r in
            if not ok then incr bad;
            quiet ok 20 shown (fun () -> Printf.sprintf "fold %s: %s, Python %s" (show s) (show got) (show r))
        | _ -> fail "fold_str.txt: a line %s" line)
    (read_lines path);
  Printf.printf "  fold of random strings: %d, %d unlike Python\n%!" !n !bad

(* canonically equivalent texts fold alike: random strings of marks that reorder and compose, Greek with the iota
   subscript (whose folding changes its class), Hangul jamo; fold of the text, of its NFC and of its NFD agree *)
let equivalence () =
  let pool =
    [| 0x61; 0x65; 0x41; 0x45; 0x3B1; 0x391; 0x3B7; 0x3C9; 0x399; 0x345; 0x300; 0x301; 0x302; 0x308; 0x313; 0x314;
       0x316; 0x323; 0x327; 0x342; 0x1F80; 0x1F88; 0x1FB3; 0x1FB4; 0x1FB7; 0x1FBC; 0x1FC3; 0x1FF3; 0x37A; 0x1100;
       0x1161; 0x11A8; 0xAC00; 0xE9; 0xC9; 0x1EC7; 0x3099; 0x304B; 0x212B; 0xC5; 0x130; 0xDF; 0xAD; 0x1D6A8 |]
  in
  let r = Random.State.make [| 5 |] in
  let shown = ref 0 in
  for _ = 1 to 20_000 do
    let s = utf8 (List.init (1 + Random.State.int r 7) (fun _ -> pool.(Random.State.int r (Array.length pool)))) in
    let f = Analyze.fold s in
    quiet (Analyze.fold (Analyze.nfc s) = f && Analyze.fold (Analyze.nfd s) = f && Analyze.nfc f = f) 20 shown (fun () ->
        Printf.sprintf "fold of %s, of its NFC and of its NFD: %s %s %s" (show s) (show f) (show (Analyze.fold (Analyze.nfc s))) (show (Analyze.fold (Analyze.nfd s))));
    let w = Analyze.word s in
    quiet (Analyze.word (Analyze.nfd s) = w && Analyze.nfc (Analyze.nfd s) = Analyze.nfc s) 20 shown (fun () ->
        Printf.sprintf "word of %s and of its NFD: %s %s" (show s) (show w) (show (Analyze.word (Analyze.nfd s))))
  done;
  Printf.printf "  canonical equivalence: 20000 random strings\n%!"

(* ---- stemmers ---- *)

let stem_pairs lang name pairs =
  let bad = ref 0 and shown = ref 0 in
  List.iter
    (fun (w, want) ->
      let got = Analyze.stem lang w in
      let ok = got = want in
      if not ok then incr bad;
      quiet ok 30 shown (fun () -> Printf.sprintf "%s stem of %s: %s, Snowball %s" name (show w) (show got) (show want)))
    pairs;
  Printf.printf "  %s: %d words, %d unlike Snowball\n%!" name (List.length pairs) !bad

let tsv path =
  List.filter_map
    (fun l -> if l = "" || l.[0] = '#' then None else match String.split_on_char '\t' l with [ a; b ] -> Some (a, b) | _ -> None)
    (read_lines path)

let voc dir = List.combine (List.filter (( <> ) "") (read_lines (dir ^ "/voc.txt"))) (List.filter (( <> ) "") (read_lines (dir ^ "/output.txt")))

(* ---- Fuzzy: against brute force ---- *)

let cps s =
  let l = ref [] and i = ref 0 in
  while !i < String.length s do
    let x = Analyze.decode s !i in
    l := (x land 0x1FFFFF) :: !l;
    i := !i + (x lsr 21)
  done;
  Array.of_list (List.rev !l)

(* Levenshtein, or optimal string alignment with [tr], by the dynamic program over code points *)
let brute_cps tr a b =
  let n = Array.length a and m = Array.length b in
  let d = Array.make_matrix (n + 1) (m + 1) 0 in
  for i = 0 to n do d.(i).(0) <- i done;
  for j = 0 to m do d.(0).(j) <- j done;
  for i = 1 to n do
    for j = 1 to m do
      let cost = if a.(i - 1) = b.(j - 1) then 0 else 1 in
      d.(i).(j) <- min (min (d.(i - 1).(j) + 1) (d.(i).(j - 1) + 1)) (d.(i - 1).(j - 1) + cost);
      if tr && i > 1 && j > 1 && a.(i - 1) = b.(j - 2) && a.(i - 2) = b.(j - 1) then
        d.(i).(j) <- min d.(i).(j) (d.(i - 2).(j - 2) + 1)
    done
  done;
  d.(n).(m)

let brute tr a b = brute_cps tr (cps a) (cps b)

let alphabet = [| "a"; "b"; "c"; "d"; "e"; "\xc3\xa9"; "\xc3\xa8"; "\xc3\xaa"; "\xe6\x97\xa5"; "\xe6\x9c\xac"; "\xd0\xb0"; "\xf0\x9f\x98\x80" |]

let random_word r maxlen = String.concat "" (List.init (Random.State.int r (maxlen + 1)) (fun _ -> alphabet.(Random.State.int r (Array.length alphabet))))

let fuzzy_random () =
  let r = Random.State.make [| 7 |] in
  let shown = ref 0 and n = ref 0 in
  for trial = 1 to 3000 do
    let p = random_word r 7 in
    List.iter
      (fun (d, tr) ->
        let t = Fuzzy.make ~transpositions:tr p d in
        for _ = 1 to 4 do
          (* a word near p half of the time: p edited at random *)
          let w =
            if Random.State.bool r then random_word r 9
            else begin
              let a = cps p in
              let l = ref (Array.to_list a) in
              for _ = 1 to Random.State.int r 4 do
                let k = List.length !l in
                let pos = if k = 0 then 0 else Random.State.int r (k + 1) in
                let c = Uchar.to_int (Uchar.utf_decode_uchar (String.get_utf_8_uchar alphabet.(Random.State.int r (Array.length alphabet)) 0)) in
                l := (match Random.State.int r 4 with
                      | 0 -> List.filteri (fun i _ -> i < pos) !l @ [ c ] @ List.filteri (fun i _ -> i >= pos) !l
                      | 1 -> List.filteri (fun i _ -> i <> pos) !l
                      | 2 -> List.mapi (fun i x -> if i = pos then c else x) !l
                      | _ -> let a = Array.of_list !l in if pos + 1 < Array.length a then (let x = a.(pos) in a.(pos) <- a.(pos + 1); a.(pos + 1) <- x); Array.to_list a)
              done;
              utf8 !l
            end
          in
          incr n;
          let b = brute tr p w in
          let want = if b <= d then Some b else None in
          let got = Fuzzy.distance t w in
          quiet (got = want) 20 shown (fun () ->
              Printf.sprintf "Fuzzy trial %d: distance %s %s (d %d, transpositions %b): %s, brute force %d" trial (show p) (show w) d tr
                (match got with Some k -> string_of_int k | None -> "none") b)
        done)
      [ (0, false); (1, false); (2, false); (1, true); (2, true) ]
  done;
  Printf.printf "  Fuzzy.distance: %d random pairs against brute force\n%!" !n

(* pseudo-words of syllables, some with accents *)
let dictionary r n =
  let syl = [| "ka"; "ri"; "to"; "men"; "sa"; "lo"; "pre"; "con"; "\xc3\xa9"; "tion"; "ble"; "mu"; "dar"; "vi"; "que"; "ou"; "an"; "st"; "\xc3\xa8re"; "ing" |] in
  let h = Hashtbl.create n in
  while Hashtbl.length h < n do
    let w = String.concat "" (List.init (1 + Random.State.int r 4) (fun _ -> syl.(Random.State.int r (Array.length syl)))) in
    let w = if Random.State.int r 3 = 0 then w ^ String.make 1 (Char.chr (97 + Random.State.int r 26)) else w in
    Hashtbl.replace h w ()
  done;
  let a = Array.of_seq (Hashtbl.to_seq_keys h) in
  Array.sort String.compare a;
  a

let fuzzy_walk () =
  let r = Random.State.make [| 11 |] in
  let dict = dictionary r 100_000 in
  let n = Array.length dict in
  let dict_cps = Array.map cps dict in
  let worst = ref 0 and total = ref 0 and queries = ref 0 in
  List.iter
    (fun (d, tr) ->
      for q = 1 to 12 do
        let p = if q mod 3 = 0 then random_word r 6 else dict.(Random.State.int r n) in
        let t = Fuzzy.make ~transpositions:tr p d in
        Fuzzy.reads := 0;
        let got = ref [] in
        Fuzzy.walk t ~n ~word:(fun i -> dict.(i)) (fun i k -> got := (i, k) :: !got);
        let got = List.rev !got in
        let want = ref [] and pc = cps p in
        (* the distance is at least the difference of the lengths: the dynamic program runs on the others only *)
        Array.iteri
          (fun i c -> if abs (Array.length c - Array.length pc) <= d then (let b = brute_cps tr pc c in if b <= d then want := (i, b) :: !want))
          dict_cps;
        let want = List.rev !want in
        check (got = want) "Fuzzy.walk %s (d %d, transpositions %b): %d words, brute force %d" (show p) d tr (List.length got) (List.length want);
        incr queries;
        total := !total + !Fuzzy.reads;
        worst := max !worst !Fuzzy.reads;
        check (!Fuzzy.reads * 10 < n) "Fuzzy.walk %s (d %d): %d reads of %d words, at most a tenth" (show p) d !Fuzzy.reads n
      done)
    [ (1, false); (2, false); (2, true) ];
  Printf.printf "  Fuzzy.walk: %d words, %d queries, %d reads on average, %d at most\n%!" n !queries (!total / !queries) !worst

(* ---- the threats and the pipeline ---- *)

let pipeline () =
  section "pipeline";
  let t lang s = Analyze.term lang s and w s = Analyze.word s in
  (* canonical equivalence, case, accents *)
  let forms = [ "\xc3\xa9l\xc3\xa8ve"; "e\xcc\x81le\xcc\x80ve"; "\xc3\x89L\xc3\x88VE"; "eleve"; "E\xcc\x81le\xcc\x80ve" ] in
  List.iter (fun x -> check (t fr x = t fr "eleve" && w x = "eleve") "%s: term %s, word %s, as eleve" (show x) (show (t fr x)) (show (w x))) forms;
  check (Analyze.fold "e\xcc\x81" = "\xc3\xa9") "fold of e + U+0301 is NFC";
  check (wordsof simple "\xc3\xa9l\xc3\xa8ve" = wordsof simple "e\xcc\x81le\xcc\x80ve") "iter: NFC and NFD texts give the same words";
  (* fullwidth, ligatures, sharp s *)
  check (w "\xef\xbd\x86\xef\xbd\x8f\xef\xbd\x8f" = "foo") "fullwidth foo: %s" (show (w "\xef\xbd\x86\xef\xbd\x8f\xef\xbd\x8f"));
  check (wordsof simple "\xef\xbc\xa6\xef\xbd\x8f\xef\xbd\x8f bar" = [ "foo"; "bar" ]) "iter: fullwidth Foo is one word, foo";
  check (Analyze.fold "\xef\xac\x81" = "fi") "fold of the ligature fi";
  check (Analyze.fold "Stra\xc3\x9fe" = "strasse") "fold of Straße: strasse";
  (* soft hyphen inside a word: Word_Break Format, so one segment, and folded away *)
  check (wordsof simple "ex\xc2\xadample" = [ "example" ]) "soft hyphen: %s" (strings (wordsof simple "ex\xc2\xadample"));
  (* zero-width space: Word_Break Other, so UAX #29 cuts there: two words *)
  check (wordsof simple "foo\xe2\x80\x8bbar" = [ "foo"; "bar" ]) "zero-width space: %s" (strings (wordsof simple "foo\xe2\x80\x8bbar"));
  (* homoglyphs stay apart: Cyrillic р а у *)
  let cyr = "\xd1\x80\xd0\xb0\xd1\x83pal" in
  check (w cyr <> "paypal" && w cyr = cyr) "homoglyph %s stays as it is" (show (w cyr));
  check (w "\xd0\xb0" <> w "a") "Cyrillic a is not Latin a";
  (* Turkish dotted capital I: full case folding gives i + U+0307 (combining dot above); strip then drops the dot *)
  check (Analyze.fold "\xc4\xb0" = "i\xcc\x87") "fold of U+0130: %s" (show (Analyze.fold "\xc4\xb0"));
  check (w "\xc4\xb0stanbul" = "istanbul") "word of İstanbul: %s" (show (w "\xc4\xb0stanbul"));
  check (w "\xc4\xb1" = "i") "dotless i strips to i";
  (* the strip table *)
  check (Analyze.strip "\xc3\xb8\xc5\x82\xc4\x91\xc4\xa7\xc5\xa7\xc4\xb1\xc3\xb0\xc3\xbe\xc3\xa6\xc5\x93" = "oldhtidthaeoe") "strip table: %s"
    (show (Analyze.strip "\xc3\xb8\xc5\x82\xc4\x91\xc4\xa7\xc5\xa7\xc4\xb1\xc3\xb0\xc3\xbe\xc3\xa6\xc5\x93"));
  let a = "abc" in
  check (Analyze.strip a == a) "strip returns an ASCII string itself";
  (* Japanese voiced marks are not stripped: が stays が *)
  check (Analyze.strip "\xe3\x81\x8c" = "\xe3\x81\x8c") "strip keeps the dakuten of が";
  check (Analyze.fold "\xe1\x84\x80\xe1\x85\xa1\xe1\x86\xa8" = "\xea\xb0\x81") "Hangul jamo compose: %s" (show (Analyze.fold "\xe1\x84\x80\xe1\x85\xa1\xe1\x86\xa8"));
  (* French: elision with both apostrophes, stop words, stems *)
  check (wordsof fr "l'avion" = [ "avion" ] && wordsof fr "l\xe2\x80\x99avion" = [ "avion" ]) "French elision: %s, %s"
    (strings (wordsof fr "l'avion")) (strings (wordsof fr "l\xe2\x80\x99avion"));
  check (terms fr "Le chat" = [ ""; "chat" ]) "French stop word le: %s" (strings (terms fr "Le chat"));
  check (terms fr "jusqu'\xc3\xa0 qu'il" = [ ""; "" ]) "jusqu'à qu'il: %s" (strings (terms fr "jusqu'\xc3\xa0 qu'il"));
  check (terms fr "aujourd'hui" = [ "aujourd'hui" ]) "aujourd'hui stays one word: %s" (strings (terms fr "aujourd'hui"));
  check (terms fr "Les \xc3\xa9l\xc3\xa8ves continuaient" = [ ""; "elev"; "continu" ]) "French stems: %s" (strings (terms fr "Les \xc3\xa9l\xc3\xa8ves continuaient"));
  check (Analyze.word_in fr "L'Avion" = "avion" && Analyze.word "L'Avion" = "l'avion") "word_in cuts the elision, word does not";
  (* English: possessive with either apostrophe, stop words *)
  check (terms en "John's John\xe2\x80\x99s" = [ "john"; "john" ]) "English possessive: %s" (strings (terms en "John's John\xe2\x80\x99s"));
  check (terms en "The running dogs" = [ ""; "run"; "dog" ]) "English: %s" (strings (terms en "The running dogs"));
  check (t en "the" = "" && t fr "le" = "" && t simple "the" = "the") "term of a stop word";
  (* the accented stop words match their folded forms, written in NFC or NFD, upper or lower case *)
  List.iter
    (fun x -> check (Analyze.is_stop fr (Analyze.fold x) && Analyze.is_stop fr (Analyze.fold (Analyze.nfd (String.uppercase_ascii x)))) "French stop word %s" (show x))
    [ "m\xc3\xaame"; "\xc3\xa0"; "\xc3\xa9t\xc3\xa9e"; "\xc3\xaates"; "f\xc3\xbbmes"; "e\xc3\xbbtes"; "cel\xc3\xa0"; "e\xc3\xbbt"; "\xc3\xa9tions" ];
  check (terms en "I\xe2\x80\x99m don't" = [ ""; "" ]) "English stop words with either apostrophe";
  (* simple: no stop list, no stemmer *)
  check (terms simple "The running dogs" = [ "the"; "running"; "dogs" ]) "simple: %s" (strings (terms simple "The running dogs"));
  (* CJK: an ideograph a word, a Katakana run a word, each Hiragana a word *)
  check (wordsof simple "\xe6\x9d\xb1\xe4\xba\xac\xe3\x82\xbf\xe3\x83\xaf\xe3\x83\xbc" = [ "\xe6\x9d\xb1"; "\xe4\xba\xac"; "\xe3\x82\xbf\xe3\x83\xaf\xe3\x83\xbc" ])
    "CJK words: %s" (strings (wordsof simple "\xe6\x9d\xb1\xe4\xba\xac\xe3\x82\xbf\xe3\x83\xaf\xe3\x83\xbc"));
  check (List.length (wordsof simple "\xe3\x81\xb2\xe3\x82\x89\xe3\x81\x8c\xe3\x81\xaa") = 4) "each Hiragana is a word";
  (* numbers and punctuation *)
  check (wordsof simple "3.14 1,000 U.S.A. e-mail foo_bar" = [ "3.14"; "1,000"; "u.s.a"; "e"; "mail"; "foo_bar" ]) "numbers and punctuation: %s"
    (strings (wordsof simple "3.14 1,000 U.S.A. e-mail foo_bar"));
  check (wordsof simple "\xf0\x9f\x91\x8d\xf0\x9f\x8f\xbd !!" = []) "an emoji is not a word";
  (* positions and offsets *)
  let n, l = words fr "Le  chat, l'ami." in
  check (n = 3 && l = [ (0, 0, 2, "", ""); (1, 4, 8, "chat", "chat"); (2, 10, 15, "ami", "ami") ]) "positions and offsets: %d, %s" n
    (String.concat " " (List.map (fun (p, a, b, t, w) -> Printf.sprintf "(%d %d %d %s %s)" p a b t w) l));
  (* invalid UTF-8: separators, no exception *)
  let bad = "abc\xffdef\xc3(ghi\xed\xa0\x80jkl\xf4\x90\x80\x80mno\xc0\xafp" in
  check (wordsof simple bad = [ "abc"; "def"; "ghi"; "jkl"; "mno"; "p" ]) "invalid UTF-8: %s" (strings (wordsof simple bad));
  for k = 0 to 255 do
    let s = "ab" ^ String.make 1 (Char.chr k) ^ "cd" ^ String.make 3 (Char.chr k) in
    match Analyze.iter fr s (fun ~pos:_ ~start ~stop ~term:_ ~word:_ -> if start < 0 || stop > String.length s || start >= stop then fail "byte %d: offsets %d %d" k start stop) with
    | _ -> ()
    | exception e -> fail "byte %d: %s" k (Printexc.to_string e)
  done;
  (* a word of 1,000 bytes: skipped, its position counted *)
  let long = String.make 1000 'a' in
  let n, l = words en ("x " ^ long ^ " dog") in
  check (n = 3 && List.map (fun (p, _, _, t, w) -> (p, t, w)) l = [ (0, "x", "x"); (1, "", ""); (2, "dog", "dog") ]) "a 1,000-byte word is skipped";
  check (t en long = "" && w long = "") "term and word of a 1,000-byte word";
  let at = String.make 255 'b' in
  check (terms simple at = [ at ]) "a word of 255 bytes is kept";
  (* 10 MiB: only the first MiB, in linear time *)
  let unit = "word\xc3\xa9 " in
  let big = String.concat "" (List.init ((10 * 1048576 / String.length unit) + 1) (fun _ -> unit)) in
  let time f = let t0 = Unix.gettimeofday () in let x = f () in (x, Unix.gettimeofday () -. t0) in
  let count s = Analyze.iter simple s (fun ~pos:_ ~start:_ ~stop ~term:_ ~word:_ -> if stop > Analyze.max_bytes then fail "a word ends at %d, past max_bytes" stop) in
  let n1, t1 = time (fun () -> count (String.sub big 0 Analyze.max_bytes)) in
  let n10, t10 = time (fun () -> count big) in
  check (n1 = n10 && n10 > 100_000) "10 MiB text: %d words, as its first MiB (%d)" n10 n1;
  check (t10 < (3. *. t1) +. 0.05) "10 MiB text in %.3f s, its first MiB in %.3f s" t10 t1;
  (* names and codes *)
  check (List.for_all (fun x -> match Analyze.of_name x with Some l -> Analyze.name l = x && Analyze.of_code (Analyze.code l) = Some l | None -> false) Analyze.names)
    "names and codes";
  check (List.map (fun x -> Analyze.code (Option.get (Analyze.of_name x))) [ "fr"; "en"; "simple" ] = [ 1; 2; 3 ]) "codes fr 1, en 2, simple 3";
  check (Analyze.of_name "de" = None && Analyze.of_code 0 = None && Analyze.of_code 4 = None) "unknown names and codes"

(* iter and the query side agree: each word's term is [term] of its text, its word [word_in] of it (or "" with a
   term ""), on texts that say their words many times (iter keeps the words it met last) *)
let query_side texts =
  section "iter and the query side";
  let shown = ref 0 in
  List.iter
    (fun (lang, s) ->
      for _ = 1 to 2 do
        ignore
          (Analyze.iter lang s (fun ~pos ~start ~stop ~term ~word ->
               let raw = String.sub s start (stop - start) in
               let want_t = Analyze.term lang raw in
               let want_w = if want_t = "" then "" else Analyze.word_in lang raw in
               quiet (term = want_t && word = want_w) 20 shown (fun () ->
                   Printf.sprintf "%s word %d %s: iter %s %s, query side %s %s" (Analyze.name lang) pos (show raw) (show term) (show word) (show want_t) (show want_w))))
      done)
    texts

(* the same results from 4 domains at once *)
let domains texts =
  section "4 domains";
  let run () =
    List.map (fun s -> List.map (fun lang -> words lang s) [ fr; en; simple ], Analyze.fold s, Analyze.strip (Analyze.fold s)) texts
  in
  let want = run () in
  let ds = List.init 4 (fun _ -> Domain.spawn (fun () -> let r = ref [] in for _ = 1 to 5 do r := run () :: !r done; !r)) in
  List.iteri (fun k d -> List.iter (fun got -> check (got = want) "domain %d: iter, fold and strip as on one domain" k) (Domain.join d)) ds

let bench texts =
  section "speed";
  List.iter
    (fun (name, lang, s) ->
      (* processor time, the best of 5: other work on the machine counts less than in wall time *)
      let cpu () = (Unix.times ()).Unix.tms_utime in
      let best = ref infinity in
      for _ = 1 to 5 do
        let t0 = cpu () in
        ignore (Analyze.iter lang s (fun ~pos:_ ~start:_ ~stop:_ ~term:_ ~word:_ -> ()));
        best := min !best (cpu () -. t0)
      done;
      Printf.printf "  iter %s: %.1f MB in %.3f s, %.1f MB/s\n%!" name (float (String.length s) /. 1e6) !best (float (String.length s) /. 1e6 /. !best))
    texts

(* a text of n bytes or so from words, with capitals and punctuation: each word drawn uniformly, or with [zipf]
   word k of a random order drawn with weight 1 / (k + 1), as natural text repeats its words (Zipf's law) *)
let text_of ?(zipf = false) r words n =
  let b = Buffer.create (n + 64) in
  let a = Array.of_list words in
  let a = if zipf then Array.map snd (Array.of_list (List.sort compare (List.map (fun w -> (Random.State.bits r, w)) words))) else a in
  let cum = Array.make (Array.length a) 0. in
  Array.iteri (fun k _ -> cum.(k) <- (if k = 0 then 0. else cum.(k - 1)) +. (1. /. float (k + 1))) a;
  let draw () =
    if not zipf then Random.State.int r (Array.length a)
    else begin
      let x = Random.State.float r cum.(Array.length a - 1) in
      let lo = ref 0 and hi = ref (Array.length a - 1) in
      while !lo < !hi do let mid = (!lo + !hi) / 2 in if cum.(mid) < x then lo := mid + 1 else hi := mid done;
      !lo
    end
  in
  while Buffer.length b < n do
    let w = a.(draw ()) in
    if Random.State.int r 12 = 0 then Buffer.add_string b (String.capitalize_ascii w) else Buffer.add_string b w;
    Buffer.add_string b (match Random.State.int r 15 with 0 -> ", " | 1 -> ". " | 2 -> "\n" | _ -> " ")
  done;
  Buffer.contents b

let () =
  let data = ref (if Sys.file_exists "data/WordBreakTest.txt" then "data" else "test/data") in
  let full = ref "" and speed = ref false in
  let rec args = function
    | "--data" :: d :: l -> data := d; args l
    | "--full" :: d :: l -> full := d; args l
    | "--bench" :: l -> speed := true; args l
    | [] -> ()
    | x :: _ -> prerr_endline ("analyze_test: unknown argument " ^ x); exit 2
  in
  args (List.tl (Array.to_list Sys.argv));
  let file f = Filename.concat !data f in
  section "UAX #29 word boundaries";
  wordbreak_file (file "WordBreakTest.txt");
  section "normalization";
  normalization_file (file "normalization.txt");
  equivalence ();
  section "stemmers";
  let en_pairs = tsv (file "stem_en.tsv") and fr_pairs = tsv (file "stem_fr.tsv") in
  stem_pairs en "Snowball English sample" en_pairs;
  stem_pairs fr "Snowball French sample" fr_pairs;
  pipeline ();
  section "Fuzzy";
  fuzzy_random ();
  fuzzy_walk ();
  (match Fuzzy.make "abc" 3 with _ -> fail "Fuzzy.make with distance 3" | exception Invalid_argument _ -> incr checks);
  let r = Random.State.make [| 3 |] in
  let en_text = text_of r (List.map fst en_pairs) 4_000_000 and fr_text = text_of r (List.map fst fr_pairs) 4_000_000 in
  query_side [ (en, String.sub en_text 0 300_000); (fr, String.sub fr_text 0 300_000); (simple, String.sub fr_text 0 100_000) ];
  domains [ String.sub en_text 0 200_000; String.sub fr_text 0 200_000; "\xe6\x9d\xb1\xe4\xba\xac \xc3\x89L\xc3\x88VE l\xe2\x80\x99avion \xff ex\xc2\xadample" ];
  if !full <> "" then begin
    let d = !full in
    section ("full files in " ^ d);
    wordbreak_file (d ^ "/ucd/auxiliary/WordBreakTest.txt");
    normalization_file (d ^ "/ucd/NormalizationTest.txt");
    fold_cp_file (d ^ "/gen/fold_cp.txt");
    fold_str_file (d ^ "/gen/fold_str.txt");
    stem_pairs en "Snowball English voc.txt" (voc (d ^ "/snowball-data/english"));
    stem_pairs fr "Snowball French voc.txt" (voc (d ^ "/snowball-data/french"))
  end;
  if !speed then begin
    let en_zipf = text_of ~zipf:true r (List.map fst en_pairs) 4_000_000 and fr_zipf = text_of ~zipf:true r (List.map fst fr_pairs) 4_000_000 in
    bench
      [ ("en, words drawn uniformly", en, en_text); ("fr, words drawn uniformly", fr, fr_text);
        ("simple, French words drawn uniformly", simple, fr_text); ("en, Zipf's law", en, en_zipf); ("fr, Zipf's law", fr, fr_zipf);
        ("simple, French, Zipf's law", simple, fr_zipf) ]
  end;
  Printf.printf "analyze: %d checks, %d failures\n%!" !checks !failures;
  exit (if !failures = 0 then 0 else 1)
