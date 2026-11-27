(* The Snowball French stemmer, written from its description at https://snowballstem.org/algorithms/french/stemmer.html
   and its Snowball program french.sbl (Martin Porter; Copyright (c) 2001 Dr Martin Porter, (c) 2004, 2005 Richard
   Boulton, BSD 3-Clause licence), the version of snowball-data's french/output.txt, which test/analyze_test.ml
   checks word by word.

   It works in place on the code points w.(0 .. n-1) of a lowercase word, accents included, and returns the stem's
   length; w must have room for 2n + 4 code points (the prelude writes ë and ï as two code points, He and Hi, for a
   while). While it runs, U, I and Y stand for a u, i or y that is a consonant, and H marks ë and ï.

   Suffixes are written in Latin-1 escapes, one byte a code point: \xe0 à, \xe2 â, \xe7 ç, \xe8 è, \xe9 é, \xea ê,
   \xeb ë, \xee î, \xef ï, \xf4 ô, \xf9 ù, \xfb û.

   Regions: RV is the part after the third letter if the word starts with two vowels, after par, col, tap, or ni
   followed by a vowel, else after the first vowel that is not the first letter; R1 is the part after the first
   non-vowel that follows a vowel, R2 the same inside R1; pv, p1, p2 are where they start. A suffix list is searched
   for its longest suffix of the word (within RV where the step says so), and only that one is tried, as Snowball's
   among does. *)

type st = { w : int array; mutable n : int; mutable pv : int; mutable p1 : int; mutable p2 : int }

let[@inline] vowel c =
  match c with
  | 0x61 | 0x65 | 0x69 | 0x6F | 0x75 | 0x79 (* a e i o u y *)
  | 0xE2 | 0xE0 | 0xEB | 0xE9 | 0xEA | 0xE8 | 0xEF | 0xEE | 0xF4 | 0xFB | 0xF9 -> true
  | _ -> false

let c_U = 0x55
let c_I = 0x49
let c_Y = 0x59
let c_H = 0x48

let[@inline] code (s : string) k = Char.code (String.unsafe_get s k)

let ends_at st e s =
  let k = String.length s in
  k <= e && (let rec go j = j >= k || (st.w.(e - k + j) = code s j && go (j + 1)) in go 0)

let ends st s = ends_at st st.n s

let set st at s =
  String.iteri (fun j c -> st.w.(at + j) <- Char.code c) s;
  st.n <- at + String.length s

(* the longest suffix of the list (sorted longest first) that the word has and that starts at [lim] or after, as
   its index, or -1 *)
let longest_from st lim (l : string array) =
  let r = ref (-1) and k = ref 0 in
  while !r < 0 && !k < Array.length l do
    let s = l.(!k) in
    if st.n - String.length s >= lim && ends st s then r := !k;
    incr k
  done;
  !r

(* a list of suffixes, or of suffixes with what to do, longest first *)
let longest_first len l = let a = Array.of_list l in Array.stable_sort (fun x y -> Int.compare (len y) (len x)) a; a
let sorted l = longest_first String.length l
let sorted_pairs l = longest_first (fun (s, _) -> String.length s) l

(* ---- the forward passes ---- *)

let elision_char c = match c with 0x63 | 0x64 | 0x6A | 0x6C | 0x6D | 0x6E | 0x73 | 0x74 | 0x7A -> true | _ -> false

(* a leading c' d' j' l' m' n' s' t' z' or qu', when something follows *)
let elisions st =
  let w = st.w in
  let cut k = Array.blit w k w 0 (st.n - k); st.n <- st.n - k in
  if st.n > 2 && elision_char w.(0) && w.(1) = 0x27 then cut 2
  else if st.n > 3 && w.(0) = 0x71 && w.(1) = 0x75 && w.(2) = 0x27 then cut 3

let insert st at c =
  Array.blit st.w at st.w (at + 1) (st.n - at);
  st.w.(at) <- c;
  st.n <- st.n + 1

(* one change of the prelude at position p, if one applies there *)
let prelude_at st p =
  let w = st.w and n = st.n in
  let c = w.(p) in
  if vowel c && p + 1 < n
     && (let d = w.(p + 1) in
         if d = 0x75 && p + 2 < n && vowel w.(p + 2) then (w.(p + 1) <- c_U; true)
         else if d = 0x69 && p + 2 < n && vowel w.(p + 2) then (w.(p + 1) <- c_I; true)
         else if d = 0x79 then (w.(p + 1) <- c_Y; true)
         else false)
  then true
  else if c = 0xEB then (w.(p) <- c_H; insert st (p + 1) 0x65; true)
  else if c = 0xEF then (w.(p) <- c_H; insert st (p + 1) 0x69; true)
  else if c = 0x79 && p + 1 < n && vowel w.(p + 1) then (w.(p) <- c_Y; true)
  else if c = 0x71 && p + 1 < n && w.(p + 1) = 0x75 then (w.(p + 1) <- c_U; true)
  else false

(* Snowball's "repeat goto": after a change at p, p is tried again *)
let prelude st =
  let p = ref 0 in
  while !p < st.n do
    if not (prelude_at st !p) then incr p
  done

let mark_regions st =
  let w = st.w and n = st.n in
  let starts s = String.length s <= n && (let rec go j = j >= String.length s || (w.(j) = code s j && go (j + 1)) in go 0) in
  st.pv <- n;
  st.p1 <- n;
  st.p2 <- n;
  (if n >= 3 && vowel w.(0) && vowel w.(1) then st.pv <- 3
   else if starts "par" || starts "col" || starts "tap" then st.pv <- 3
   else if starts "ni" && n >= 3 && vowel w.(2) then st.pv <- 3
   else begin
     let rec go i = if i < n then (if vowel w.(i) then st.pv <- i + 1 else go (i + 1)) in
     go 1
   end);
  let region i =
    let rec v i = if i >= n then -1 else if vowel w.(i) then nv (i + 1) else v (i + 1)
    and nv i = if i >= n then -1 else if vowel w.(i) then nv (i + 1) else i + 1 in
    v i
  in
  let p1 = region 0 in
  if p1 >= 0 then begin
    st.p1 <- p1;
    let p2 = region p1 in
    if p2 >= 0 then st.p2 <- p2
  end

let postlude st =
  let w = st.w in
  let o = ref 0 and i = ref 0 in
  while !i < st.n do
    let c = w.(!i) in
    if c = c_I then (w.(!o) <- 0x69; incr o; incr i)
    else if c = c_U then (w.(!o) <- 0x75; incr o; incr i)
    else if c = c_Y then (w.(!o) <- 0x79; incr o; incr i)
    else if c = c_H && !i + 1 < st.n && w.(!i + 1) = 0x65 then (w.(!o) <- 0xEB; incr o; i := !i + 2)
    else if c = c_H && !i + 1 < st.n && w.(!i + 1) = 0x69 then (w.(!o) <- 0xEF; incr o; i := !i + 2)
    else if c = c_H then incr i
    else (w.(!o) <- c; incr o; incr i)
  done;
  st.n <- !o

(* ---- the backward steps ---- *)

let[@inline] rv st i = i >= st.pv
let[@inline] r1 st i = i >= st.p1
let[@inline] r2 st i = i >= st.p2

(* the actions of standard_suffix, by suffix *)
type std =
  | Delete_r2 | Atrice | Logie | Usion | Ence | Ement | Ite | If | Eaux | Aux | Oux | Euse | Issement | Amment
  | Emment | Ment

let std_list =
  sorted_pairs
    (List.concat_map
       (fun (l, a) -> List.map (fun s -> (s, a)) l)
       [ ([ "ance"; "iqUe"; "isme"; "able"; "iste"; "eux"; "ances"; "iqUes"; "ismes"; "ables"; "istes" ], Delete_r2);
         ([ "atrice"; "ateur"; "ation"; "atrices"; "ateurs"; "ations" ], Atrice);
         ([ "logie"; "logies" ], Logie);
         ([ "usion"; "ution"; "usions"; "utions" ], Usion);
         ([ "ence"; "ences" ], Ence);
         ([ "ement"; "ements" ], Ement);
         ([ "it\xe9"; "it\xe9s" ], Ite);
         ([ "if"; "ive"; "ifs"; "ives" ], If);
         ([ "eaux" ], Eaux);
         ([ "aux" ], Aux);
         ([ "oux" ], Oux);
         ([ "euse"; "euses" ], Euse);
         ([ "issement"; "issements" ], Issement);
         ([ "amment" ], Amment);
         ([ "emment" ], Emment);
         ([ "ment"; "ments" ], Ment) ])

let std_suffixes = Array.map fst std_list

let ement_suffixes = [| "i\xe8r"; "I\xe8r"; "eus"; "abl"; "iqU"; "iv" |]
let ite_suffixes = [| "abil"; "ic"; "iv" |]

let oux_ending c = match c with 0x62 | 0x68 | 0x6A | 0x6C | 0x6E | 0x70 -> true | _ -> false

(* [ic] at the end: deleted in R2, else iqU *)
let ic_tail st =
  if ends st "ic" then (let s = st.n - 2 in if r2 st s then st.n <- s else set st s "iqU")

let standard_suffix st =
  let k = longest_from st 0 std_suffixes in
  if k < 0 then false
  else begin
    let sfx, a = std_list.(k) in
    let s = st.n - String.length sfx in
    match a with
    | Delete_r2 -> r2 st s && (st.n <- s; true)
    | Atrice -> r2 st s && (st.n <- s; ic_tail st; true)
    | Logie -> r2 st s && (set st s "log"; true)
    | Usion -> r2 st s && (set st s "u"; true)
    | Ence -> r2 st s && (set st s "ent"; true)
    | Ement ->
        rv st s
        && begin
          st.n <- s;
          let j = longest_from st 0 ement_suffixes in
          (if j >= 0 then begin
             let x = ement_suffixes.(j) in
             let s2 = st.n - String.length x in
             match x with
             | "iv" -> if r2 st s2 then (st.n <- s2; if ends st "at" && r2 st (st.n - 2) then st.n <- st.n - 2)
             | "eus" -> if r2 st s2 then st.n <- s2 else if r1 st s2 then set st s2 "eux"
             | "abl" | "iqU" -> if r2 st s2 then st.n <- s2
             | _ (* ièr, Ièr *) -> if rv st s2 then set st s2 "i"
           end);
          true
        end
    | Ite ->
        r2 st s
        && begin
          st.n <- s;
          let j = longest_from st 0 ite_suffixes in
          (if j >= 0 then begin
             let x = ite_suffixes.(j) in
             let s2 = st.n - String.length x in
             match x with
             | "abil" -> if r2 st s2 then st.n <- s2 else set st s2 "abl"
             | "ic" -> if r2 st s2 then st.n <- s2 else set st s2 "iqU"
             | _ (* iv *) -> if r2 st s2 then st.n <- s2
           end);
          true
        end
    | If ->
        r2 st s
        && begin
          st.n <- s;
          if ends st "at" && r2 st (st.n - 2) then begin
            st.n <- st.n - 2;
            ic_tail st
          end;
          true
        end
    | Eaux -> set st s "eau"; true
    | Aux -> r1 st s && (set st s "al"; true)
    | Oux -> s > 0 && oux_ending st.w.(s - 1) && (set st s "ou"; true)
    | Euse -> if r2 st s then (st.n <- s; true) else r1 st s && (set st s "eux"; true)
    | Issement -> r1 st s && s > 0 && (not (vowel st.w.(s - 1))) && (st.n <- s; true)
    (* the next three change the word and fail, so that the verb suffixes are tried next (Snowball's fail) *)
    | Amment -> if rv st s then set st s "ant"; false
    | Emment -> if rv st s then set st s "ent"; false
    | Ment -> if s > 0 && vowel st.w.(s - 1) && rv st (s - 1) then st.n <- s; false
  end

let i_verb_suffixes =
  sorted
    [ "\xeemes"; "\xeet"; "\xeetes"; "i"; "ie"; "ies"; "ir"; "ira"; "irai"; "iraIent"; "irais"; "irait"; "iras";
      "irent"; "irez"; "iriez"; "irions"; "irons"; "iront"; "is"; "issaIent"; "issais"; "issait"; "issant";
      "issante"; "issantes"; "issants"; "isse"; "issent"; "isses"; "issez"; "issiez"; "issions"; "issons"; "it" ]

(* within RV, and the letter before it within RV too: not H, a non-vowel *)
let i_verb_suffix st =
  st.n >= st.pv
  && begin
    let k = longest_from st st.pv i_verb_suffixes in
    k >= 0
    && begin
      let s = st.n - String.length i_verb_suffixes.(k) in
      s - 1 >= st.pv && st.w.(s - 1) <> c_H && (not (vowel st.w.(s - 1))) && (st.n <- s; true)
    end
  end

type verb = Ions | Delete | Ante | Ais | Eais

let verb_list =
  sorted_pairs
    (List.concat_map
       (fun (l, a) -> List.map (fun s -> (s, a)) l)
       [ ([ "ions" ], Ions);
         ( [ "\xe9"; "\xe9e"; "\xe9es"; "\xe9s"; "\xe8rent"; "er"; "era"; "erai"; "eraIent"; "erais"; "erait"; "eras";
             "erez"; "eriez"; "erions"; "erons"; "eront"; "ez"; "iez" ],
           Delete );
         ( [ "\xe2mes"; "\xe2t"; "\xe2tes"; "a"; "ai"; "aIent"; "ait"; "ant"; "ante"; "antes"; "ants"; "as"; "asse";
             "assent"; "asses"; "assiez"; "assions" ],
           Ante );
         ([ "ais"; "aise"; "aises" ], Ais);
         ([ "eais" ], Eais) ])

let verb_suffixes = Array.map fst verb_list

(* the suffix within RV; what it checks before it may lie before RV *)
let verb_suffix st =
  st.n >= st.pv
  && begin
    let k = longest_from st st.pv verb_suffixes in
    k >= 0
    && begin
      let sfx, a = verb_list.(k) in
      let s = st.n - String.length sfx in
      match a with
      | Ions -> r2 st s && (st.n <- s; true)
      | Delete | Eais -> st.n <- s; true
      | Ante ->
          if s > 0 && st.w.(s - 1) = 0x65 && rv st (s - 1) then st.n <- s - 1 else st.n <- s;
          true
      | Ais ->
          (* not after X + al (the whole word: balais, calais, palais), auv (mauvais) or épl (déplais) *)
          let kept = (s = 3 && ends_at st s "al") || ends_at st s "auv" || ends_at st s "\xe9pl" in
          (not kept) && (st.n <- s; true)
    end
  end

let keep_with_s c = match c with 0x61 | 0x69 | 0x6F | 0x75 | 0xE8 | 0x73 -> true | _ -> false

let residual_suffix st =
  if ends st "s" && st.n >= 2 && ((st.n >= 3 && st.w.(st.n - 3) = c_H && st.w.(st.n - 2) = 0x69) || not (keep_with_s st.w.(st.n - 2)))
  then st.n <- st.n - 1;
  if st.n >= st.pv then begin
    if ends st "ion" && st.n - 3 >= st.pv then begin
      let s = st.n - 3 in
      if r2 st s && s - 1 >= st.pv && (st.w.(s - 1) = 0x73 || st.w.(s - 1) = 0x74) then st.n <- s
    end
    else begin
      let k = longest_from st st.pv [| "I\xe8re"; "i\xe8re"; "Ier"; "ier"; "e" |] in
      if k >= 0 then (if k = 4 then st.n <- st.n - 1 else set st (st.n - (if k < 2 then 4 else 3)) "i")
    end
  end

let un_double st =
  if ends st "enn" || ends st "onn" || ends st "ett" || ends st "ell" || ends st "eill" then st.n <- st.n - 1

let un_accent st =
  let j = ref (st.n - 1) in
  while !j >= 0 && not (vowel st.w.(!j)) do decr j done;
  if !j < st.n - 1 && !j >= 0 && (st.w.(!j) = 0xE9 || st.w.(!j) = 0xE8) then st.w.(!j) <- 0x65

let stem (w : int array) n =
  let st = { w; n; pv = n; p1 = n; p2 = n } in
  elisions st;
  prelude st;
  mark_regions st;
  if standard_suffix st || i_verb_suffix st || verb_suffix st then begin
    let n = st.n in
    if n > 0 && st.w.(n - 1) = c_Y then st.w.(n - 1) <- 0x69
    else if n > 0 && st.w.(n - 1) = 0xE7 then st.w.(n - 1) <- 0x63
  end
  else residual_suffix st;
  un_double st;
  un_accent st;
  postlude st;
  st.n
