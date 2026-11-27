(* The Snowball English stemmer ("Porter2"), written from its description at
   https://snowballstem.org/algorithms/english/stemmer.html and its Snowball program english.sbl (Martin Porter;
   Copyright (c) 2001 Dr Martin Porter, (c) 2004, 2005 Richard Boulton, BSD 3-Clause licence), the version of
   snowball-data's english/output.txt, which test/analyze_test.ml checks word by word.

   It works in place on the code points w.(0 .. n-1) of a lowercase word and returns the stem's length (at most
   n + 1; w must have room for one more). A code point other than a b ... z and ' is a non-vowel that no suffix
   holds, as in Snowball, so a word with other letters is stemmed by its ASCII ending only. Y stands for a y that
   is a consonant while the stemmer runs.

   Regions: R1 is the part after the first non-vowel that follows a vowel (or after one of the prefixes gener,
   commun, arsen, past, univers, later, emerg, organ, inter), R2 the same rule applied again inside R1; p1 and p2
   are where they start. A suffix list is searched for its longest suffix of the word, and only that one is tried,
   as Snowball's among does. *)

type st = { w : int array; mutable n : int; mutable p1 : int; mutable p2 : int }

let[@inline] vowel c = c = 0x61 || c = 0x65 || c = 0x69 || c = 0x6F || c = 0x75 || c = 0x79 (* a e i o u y *)

let[@inline] code (s : string) k = Char.code (String.unsafe_get s k)

(* whether the word ends with s, ending at [e] (compared from the last letter, where most suffixes differ); the
   steps use loops, not local closures, which would be allocated at each call *)
let ends_at st e s =
  let k = String.length s in
  k <= e
  && begin
    let j = ref (k - 1) and base = e - k in
    while !j >= 0 && Array.unsafe_get st.w (base + !j) = code s !j do decr j done;
    !j < 0
  end

let ends st s = ends_at st st.n s

(* the suffix from [at] replaced by s *)
let set st at s =
  for j = 0 to String.length s - 1 do st.w.(at + j) <- code s j done;
  st.n <- at + String.length s

(* a suffix list (longest first) and, for each last letter, the indices of the suffixes that end with it *)
type table = { sfx : string array; by_last : int array array }

let table (sfx : string array) =
  let by = Array.make 128 [||] in
  for k = Array.length sfx - 1 downto 0 do
    let c = code sfx.(k) (String.length sfx.(k) - 1) in
    by.(c) <- Array.append [| k |] by.(c)
  done;
  { sfx; by_last = by }

(* the longest suffix of the table that the word has, as its index, or -1 *)
let longest st tb =
  if st.n = 0 then -1
  else begin
    let c = st.w.(st.n - 1) in
    if c >= 128 then -1
    else begin
      let l = tb.by_last.(c) in
      let r = ref (-1) and k = ref 0 in
      while !r < 0 && !k < Array.length l do
        if ends st tb.sfx.(l.(!k)) then r := l.(!k);
        incr k
      done;
      !r
    end
  end

(* the whole word is s *)
let is st s = st.n = String.length s && ends st s

(* whether the word starts with s *)
let starts st s =
  let k = String.length s in
  k <= st.n
  && begin
    let j = ref 0 in
    while !j < k && st.w.(!j) = code s !j do incr j done;
    !j = k
  end

(* the index after the first vowel at or after i, then after the first non-vowel: where a region starts, or -1 *)
let region st i =
  let n = st.n and k = ref i in
  while !k < n && not (vowel st.w.(!k)) do incr k done;
  while !k < n && vowel st.w.(!k) do incr k done;
  if !k < n then !k + 1 else -1

(* a short syllable ends at e: a non-vowel other than w, x, Y after a vowel after a non-vowel; or a non-vowel
   after a vowel that starts the word; or "past" *)
let shortv st e =
  let w = st.w in
  (e >= 3
   && (let c = w.(e - 1) in not (vowel c || c = 0x77 || c = 0x78 || c = 0x59))
   && vowel w.(e - 2)
   && not (vowel w.(e - 3)))
  || (e = 2 && (not (vowel w.(1))) && vowel w.(0))
  || ends_at st e "past"

let exception1 =
  [| ("skis", "ski"); ("skies", "sky"); ("idly", "idl"); ("gently", "gentl"); ("ugly", "ugli"); ("early", "earli");
     ("only", "onli"); ("singly", "singl"); ("sky", "sky"); ("news", "news"); ("howe", "howe"); ("atlas", "atlas");
     ("cosmos", "cosmos"); ("bias", "bias"); ("andes", "andes") |]

let prelude st =
  if st.n > 0 && st.w.(0) = 0x27 then begin
    Array.blit st.w 1 st.w 0 (st.n - 1);
    st.n <- st.n - 1
  end;
  let found = ref false in
  if st.n > 0 && st.w.(0) = 0x79 then (st.w.(0) <- 0x59; found := true);
  for i = 1 to st.n - 1 do
    if st.w.(i) = 0x79 && vowel st.w.(i - 1) then (st.w.(i) <- 0x59; found := true)
  done;
  !found

let prefixes = [| "univers"; "commun"; "gener"; "arsen"; "later"; "emerg"; "organ"; "inter"; "past" |]

let mark_regions st =
  st.p1 <- st.n;
  st.p2 <- st.n;
  let p = ref (-1) and k = ref 0 in
  while !p < 0 && !k < Array.length prefixes do
    if starts st prefixes.(!k) then p := String.length prefixes.(!k);
    incr k
  done;
  let p1 = if !p >= 0 then !p else region st 0 in
  if p1 >= 0 then begin
    st.p1 <- p1;
    let p2 = region st p1 in
    if p2 >= 0 then st.p2 <- p2
  end

let has_vowel st i j =
  let k = ref i in
  while !k < j && not (vowel st.w.(!k)) do incr k done;
  !k < j

let step_1a st =
  if ends st "'s'" then st.n <- st.n - 3 else if ends st "'s" then st.n <- st.n - 2 else if ends st "'" then st.n <- st.n - 1;
  if ends st "sses" then st.n <- st.n - 2
  else if ends st "ied" || ends st "ies" then (if st.n - 3 >= 2 then set st (st.n - 3) "i" else set st (st.n - 3) "ie")
  else if ends st "us" || ends st "ss" then ()
  else if ends st "s" then (if st.n >= 3 && has_vowel st 0 (st.n - 2) then st.n <- st.n - 1)

(* the word ends with bb dd ff gg mm nn pp rr or tt *)
let ends_double st =
  let n = st.n in
  n >= 2
  && st.w.(n - 1) = st.w.(n - 2)
  && (match st.w.(n - 1) with 0x62 | 0x64 | 0x66 | 0x67 | 0x6D | 0x6E | 0x70 | 0x72 | 0x74 -> true | _ -> false)

(* the word up to [s] is exactly p *)
let is_before st s p = s = String.length p && ends_at st s p

(* after ed, edly, ing or ingly is found at [s]: delete it if a vowel comes before, then tidy the end *)
let step_1b_ed st s =
  if has_vowel st 0 s then begin
    st.n <- s;
    if ends st "at" || ends st "bl" || ends st "iz" then set st st.n "e"
    else if ends_double st then begin
      let aeo c = c = 0x61 || c = 0x65 || c = 0x6F in
      if not (st.n = 3 && aeo st.w.(0)) then st.n <- st.n - 1
    end
    else if st.n = st.p1 && shortv st st.n then set st st.n "e"
  end

let step_1b st =
  if ends st "eedly" || ends st "eed" then begin
    let s = st.n - (if ends st "eedly" then 5 else 3) in
    if s >= st.p1 then begin
      if not (is_before st s "proc" || is_before st s "exc" || is_before st s "succ") then set st s "ee"
    end
  end
  else if ends st "ingly" then step_1b_ed st (st.n - 5)
  else if ends st "edly" then step_1b_ed st (st.n - 4)
  else if ends st "ing" then begin
    let s = st.n - 3 in
    let special =
      if is_before st s "inn" || is_before st s "out" || is_before st s "cann" || is_before st s "herr"
         || is_before st s "earr" || is_before st s "even"
      then true
      else if ends_at st s "y" then begin
        (* dying, lying, tying, vying: a non-vowel then ying, the whole word *)
        if s = 2 && not (vowel st.w.(0)) then (set st 1 "ie"; true) else false
      end
      else false
    in
    if not special then step_1b_ed st s
  end
  else if ends st "ed" then step_1b_ed st (st.n - 2)

let step_1c st =
  let n = st.n in
  if n >= 3 && (st.w.(n - 1) = 0x79 || st.w.(n - 1) = 0x59) && not (vowel st.w.(n - 2)) then st.w.(n - 1) <- 0x69

(* a suffix list, longest first, with what replaces each one *)
let sorted l =
  let a = Array.of_list l in
  Array.stable_sort (fun (x, _) (y, _) -> Int.compare (String.length y) (String.length x)) a;
  a

let step_2_list =
  sorted
    [ ("tional", "tion"); ("enci", "ence"); ("anci", "ance"); ("abli", "able"); ("entli", "ent"); ("izer", "ize");
      ("ization", "ize"); ("ational", "ate"); ("ation", "ate"); ("ator", "ate"); ("alism", "al"); ("aliti", "al");
      ("alli", "al"); ("fulness", "ful"); ("ousli", "ous"); ("ousness", "ous"); ("iveness", "ive"); ("iviti", "ive");
      ("biliti", "ble"); ("bli", "ble"); ("ogist", "og"); ("ogi", "og"); ("fulli", "ful"); ("lessli", "less");
      ("li", "") ]

let step_2_suffixes = table (Array.map fst step_2_list)

(* c d e g h k m n r t *)
let valid_li c = match c with 0x63 | 0x64 | 0x65 | 0x67 | 0x68 | 0x6B | 0x6D | 0x6E | 0x72 | 0x74 -> true | _ -> false

let step_2 st =
  let k = longest st step_2_suffixes in
  if k >= 0 then begin
    let sfx, rep = step_2_list.(k) in
    let s = st.n - String.length sfx in
    if s >= st.p1 then begin
      if sfx = "ogi" then (if s > 0 && st.w.(s - 1) = 0x6C then set st s rep)
      else if sfx = "li" then (if s > 0 && valid_li st.w.(s - 1) then st.n <- s)
      else set st s rep
    end
  end

let step_3_list =
  sorted
    [ ("tional", "tion"); ("ational", "ate"); ("alize", "al"); ("icate", "ic"); ("iciti", "ic"); ("ical", "ic");
      ("ful", ""); ("ness", ""); ("ative", "") ]

let step_3_suffixes = table (Array.map fst step_3_list)

let step_3 st =
  let k = longest st step_3_suffixes in
  if k >= 0 then begin
    let sfx, rep = step_3_list.(k) in
    let s = st.n - String.length sfx in
    if s >= st.p1 then (if sfx = "ative" then (if s >= st.p2 then st.n <- s) else set st s rep)
  end

let step_4_suffixes =
  table @@ Array.map fst
    (sorted
       (List.map (fun s -> (s, ""))
          [ "al"; "ance"; "ence"; "er"; "ic"; "able"; "ible"; "ant"; "ement"; "ment"; "ent"; "ism"; "ate"; "iti"; "ous";
            "ive"; "ize"; "ion" ]))

let step_4 st =
  let k = longest st step_4_suffixes in
  if k >= 0 then begin
    let sfx = step_4_suffixes.sfx.(k) in
    let s = st.n - String.length sfx in
    if s >= st.p2 then begin
      if sfx = "ion" then (if s > 0 && (st.w.(s - 1) = 0x73 || st.w.(s - 1) = 0x74) then st.n <- s)
      else st.n <- s
    end
  end

let step_5 st =
  let n = st.n in
  if ends st "e" then begin
    let s = n - 1 in
    if s >= st.p2 || (s >= st.p1 && not (shortv st s)) then st.n <- s
  end
  else if ends st "l" then begin
    let s = n - 1 in
    if s >= st.p2 && s > 0 && st.w.(s - 1) = 0x6C then st.n <- s
  end

let stem (w : int array) n =
  let st = { w; n; p1 = n; p2 = n } in
  let exc = ref (-1) and k = ref 0 in
  while !exc < 0 && !k < Array.length exception1 do
    if is st (fst exception1.(!k)) then exc := !k;
    incr k
  done;
  if !exc >= 0 then begin
    set st 0 (snd exception1.(!exc));
    st.n
  end
  else if n < 3 then n
  else begin
    let found = prelude st in
    mark_regions st;
    step_1a st;
    step_1b st;
    step_1c st;
    step_2 st;
    step_3 st;
    step_4 st;
    step_5 st;
    if found then for i = 0 to st.n - 1 do if st.w.(i) = 0x59 then st.w.(i) <- 0x79 done;
    st.n
  end
