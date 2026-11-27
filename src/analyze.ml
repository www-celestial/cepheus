(* Text analysis for full-text search: the words of a text, and the term each one is indexed by.

   Each word goes through five steps, in this order:
   1. Segmentation: the word boundaries of UAX #29 (Unicode Standard Annex #29, "Unicode Text Segmentation",
      revision 45 for Unicode 16.0, rules WB1 to WB999), on the raw UTF-8 bytes, with the Word_Break and
      Extended_Pictographic properties of Unicode_tables. An invalid UTF-8 byte is read as a code point of Word_Break
      Other (as U+FFFD would be): a boundary on each side, never part of a word. Byte offsets are kept.
   2. A segment is a word when it holds a letter or a digit (a general category of L or N): each Han ideograph and
      each Hiragana is then a word of its own and a run of Katakana one word, as UAX #29 cuts them. Only the first
      max_bytes bytes of a text are read; a word of more than max_word bytes is skipped, its position counted.
   3. Fold: toNFKC_Casefold (the Unicode Standard, section 3.13: the NFKC_Casefold mapping of
      DerivedNormalizationProps.txt applied to each code point, that is compatibility decomposition, full case
      folding and the removal of Default_Ignorable_Code_Point, so "ex\u{AD}ample" is "example"), then NFC (UAX #15,
      "Unicode Normalization Forms": canonical decomposition, canonical ordering by combining class, canonical
      composition but for the composition exclusions, Hangul by its arithmetic), so canonically equivalent texts
      give the same words. A word all ASCII is only lowercased: no table is read. The typographic apostrophe U+2019
      is then read as U+0027, so "l’avion" and "l'avion", "don’t" and "don't" meet.
   4. The language: French cuts a leading elision (l' d' j' qu' n' s' t' m' c' jusqu' lorsqu' puisqu', the rest of
      the word not empty); then a stop word of the language's Snowball list gives the term "" (not indexed, its
      position counted, so a phrase keeps its gaps); then the language's Snowball stemmer (Stem_fr, Stem_en) runs
      on the folded word, accents included (French needs them). "simple" has no elision, no stop list, no stemmer.
   5. Strip: the diacritics removed, by canonical decomposition, the combining marks of U+0300-036F, U+1AB0-1AFF,
      U+1DC0-1DFF, U+20D0-20FF and U+FE20-FE2F dropped, and NFC again; ø ł đ ħ ŧ ı ð þ æ œ (letters with no
      decomposition) become o l d h t i d th ae oe. So "Élève", "eleve" and "e\u{301}le\u{300}ve" meet.
   The term is strip (stem w), the word strip w, for w the folded word of step 4 (after the elision). Homoglyphs are
   left as they are: Cyrillic "а" (U+0430) stays apart from Latin "a".

   Several domains analyse at once (merges, questions): the tables are decoded once into an immutable string, and
   each domain has its own scratch arrays (Domain.DLS); nothing else is mutable. *)

module U = Unicode_tables

(* ---- The tables: one string, decoded from base64 on first use ---- *)

let decode64 (s : string) len =
  let b = Bytes.create len in
  let acc = ref 0 and bits = ref 0 and o = ref 0 in
  for k = 0 to String.length s - 1 do
    let x =
      match String.unsafe_get s k with
      | 'A' .. 'Z' as c -> Char.code c - 65
      | 'a' .. 'z' as c -> Char.code c - 71
      | '0' .. '9' as c -> Char.code c + 4
      | '+' -> 62
      | '/' -> 63
      | _ -> -1
    in
    if x >= 0 then begin
      acc := ((!acc lsl 6) lor x) land 0xFFFF;
      bits := !bits + 6;
      if !bits >= 8 then begin
        bits := !bits - 8;
        if !o < len then Bytes.unsafe_set b !o (Char.unsafe_chr ((!acc lsr !bits) land 0xFF));
        incr o
      end
    end
  done;
  if !o <> len then failwith "Analyze: the Unicode tables are damaged";
  Bytes.unsafe_to_string b

(* Two domains that both find the cell empty both decode, and both get the same bytes: no lock is needed. *)
let cell : string option Atomic.t = Atomic.make None

let tables () =
  match Atomic.get cell with
  | Some t -> t
  | None ->
      let t = decode64 U.data U.length in
      Atomic.set cell (Some t);
      t

let[@inline] byte t o = Char.code (String.unsafe_get t o)
let[@inline] num t o w = if w = 1 then byte t o else (byte t o lsl 8) lor byte t (o + 1)

(* the value of code point c (at most 0x10FFFF) in a three-level table, as Unicode_tables describes it *)
let[@inline] look t c l1 l2 l3 s1 s2 w1 w2 w =
  let b = num t (l1 + ((c lsr s1) * w1)) w1 in
  let b = num t (l2 + (((b lsl (s1 - s2)) + ((c lsr s2) land ((1 lsl (s1 - s2)) - 1))) * w2)) w2 in
  num t (l3 + (((b lsl s2) + (c land ((1 lsl s2) - 1))) * w)) w

let[@inline] prop t c = look t c U.prop_l1 U.prop_l2 U.prop_l3 U.prop_s1 U.prop_s2 U.prop_w1 U.prop_w2 U.prop_w
let[@inline] norm t c = look t c U.norm_l1 U.norm_l2 U.norm_l3 U.norm_s1 U.norm_s2 U.norm_w1 U.norm_w2 U.norm_w
let[@inline] ccc t c = look t c U.ccc_l1 U.ccc_l2 U.ccc_l3 U.ccc_s1 U.ccc_s2 U.ccc_w1 U.ccc_w2 U.ccc_w
let fold_value t c = look t c U.fold_l1 U.fold_l2 U.fold_l3 U.fold_s1 U.fold_s2 U.fold_w1 U.fold_w2 U.fold_w
let kdecomp_value t c = look t c U.kdecomp_l1 U.kdecomp_l2 U.kdecomp_l3 U.kdecomp_s1 U.kdecomp_s2 U.kdecomp_w1 U.kdecomp_w2 U.kdecomp_w
let decomp_value t c = look t c U.decomp_l1 U.decomp_l2 U.decomp_l3 U.decomp_s1 U.decomp_s2 U.decomp_w1 U.decomp_w2 U.decomp_w

(* norm flags *)
let f_fold = 1 (* Changes_When_NFKC_Casefolded *)
let f_qc = 6 (* NFC_Quick_Check Maybe (2) or No (4) *)
let f_maybe = 2
let f_decomp = 8
let f_strip = 16
let f_ccc = 32
let f_nfkc = 64 (* U+0345 in its NFKD: a text that holds it is folded by way of its NFKC *)
let f_compat = 128 (* a compatibility decomposition, other than the canonical one *)

(* below U+0300 every code point is NFC_Quick_Check Yes with combining class 0 (gen.py checks it) *)
let nfc_safe = 0x300

(* ---- UTF-8 ---- *)

(* A decoded code point is cp lor (length lsl 21); an invalid byte is [bad] of length 1. *)
let bad = 0x1FFFFF
let cp_mask = 0x1FFFFF
let invalid = bad lor (1 lsl 21)

let[@inline never] decode_multi s i n c =
  let cont k = if i + k < n then (let x = Char.code (String.unsafe_get s (i + k)) in if x land 0xC0 = 0x80 then x land 0x3F else -1) else -1 in
  if c < 0xC2 then invalid
  else if c < 0xE0 then begin
    let c1 = cont 1 in
    if c1 < 0 then invalid else (((c land 0x1F) lsl 6) lor c1) lor (2 lsl 21)
  end
  else if c < 0xF0 then begin
    let c1 = cont 1 in
    if c1 < 0 || (c = 0xE0 && c1 < 0x20) || (c = 0xED && c1 >= 0x20) then invalid
    else
      let c2 = cont 2 in
      if c2 < 0 then invalid else (((c land 0x0F) lsl 12) lor (c1 lsl 6) lor c2) lor (3 lsl 21)
  end
  else if c < 0xF5 then begin
    let c1 = cont 1 in
    if c1 < 0 || (c = 0xF0 && c1 < 0x10) || (c = 0xF4 && c1 >= 0x10) then invalid
    else
      let c2 = cont 2 in
      if c2 < 0 then invalid
      else
        let c3 = cont 3 in
        if c3 < 0 then invalid else (((c land 0x07) lsl 18) lor (c1 lsl 12) lor (c2 lsl 6) lor c3) lor (4 lsl 21)
  end
  else invalid

(* the code point at byte i of s, reading no byte at or after n (i < n) *)
let[@inline] dec s i n =
  let c = Char.code (String.unsafe_get s i) in
  if c < 0x80 then c lor (1 lsl 21) else decode_multi s i n c

let decode s i =
  if i < 0 || i >= String.length s then invalid_arg "Analyze.decode";
  dec s i (String.length s)

let[@inline] utf8_length c = if c < 0x80 then 1 else if c < 0x800 then 2 else if c < 0x10000 then 3 else 4

let[@inline] put_utf8 b o c =
  if c < 0x80 then (Bytes.unsafe_set b o (Char.unsafe_chr c); o + 1)
  else if c < 0x800 then begin
    Bytes.unsafe_set b o (Char.unsafe_chr (0xC0 lor (c lsr 6)));
    Bytes.unsafe_set b (o + 1) (Char.unsafe_chr (0x80 lor (c land 0x3F)));
    o + 2
  end
  else if c < 0x10000 then begin
    Bytes.unsafe_set b o (Char.unsafe_chr (0xE0 lor (c lsr 12)));
    Bytes.unsafe_set b (o + 1) (Char.unsafe_chr (0x80 lor ((c lsr 6) land 0x3F)));
    Bytes.unsafe_set b (o + 2) (Char.unsafe_chr (0x80 lor (c land 0x3F)));
    o + 3
  end
  else begin
    Bytes.unsafe_set b o (Char.unsafe_chr (0xF0 lor (c lsr 18)));
    Bytes.unsafe_set b (o + 1) (Char.unsafe_chr (0x80 lor ((c lsr 12) land 0x3F)));
    Bytes.unsafe_set b (o + 2) (Char.unsafe_chr (0x80 lor ((c lsr 6) land 0x3F)));
    Bytes.unsafe_set b (o + 3) (Char.unsafe_chr (0x80 lor (c land 0x3F)));
    o + 4
  end

(* the code points a.(0 .. n-1) as a string; U+2019 written as U+0027 when [apos] *)
let encode ~apos (a : int array) n =
  let len = ref 0 in
  for k = 0 to n - 1 do
    let c = Array.unsafe_get a k in
    len := !len + (if apos && c = 0x2019 then 1 else utf8_length c)
  done;
  let b = Bytes.create !len in
  let o = ref 0 in
  for k = 0 to n - 1 do
    let c = Array.unsafe_get a k in
    o := put_utf8 b !o (if apos && c = 0x2019 then 0x27 else c)
  done;
  Bytes.unsafe_to_string b

let is_ascii s =
  let rec go s i n = i >= n || (Char.code (String.unsafe_get s i) < 0x80 && go s (i + 1) n) in
  go s 0 (String.length s)

(* ---- Word boundaries (UAX #29) ---- *)

(* Word_Break values, numbered as gen.py writes them (Unicode_tables.wb_values) *)
let wb_cr = 1
let wb_lf = 2
let wb_newline = 3
let wb_extend = 4
let wb_zwj = 5
let wb_ri = 6
let wb_format = 7
let wb_katakana = 8
let wb_hebrew = 9
let wb_aletter = 10
let wb_squote = 11
let wb_dquote = 12
let wb_midnumlet = 13
let wb_midletter = 14
let wb_midnum = 15
let wb_numeric = 16
let wb_extendnumlet = 17
let wb_wsegspace = 18

let p_extpict = 32
let p_letter = 64

let[@inline] propd t d = let c = d land cp_mask in if c = bad then 0 else prop t c
let[@inline] ignorable b = b = wb_extend || b = wb_format || b = wb_zwj
let[@inline] ahl x = x = wb_aletter || x = wb_hebrew
let[@inline] midletter x = x = wb_midletter || x = wb_midnumlet || x = wb_squote
let[@inline] midnum x = x = wb_midnum || x = wb_midnumlet || x = wb_squote

(* the Word_Break of the first code point at or after byte i that is not Extend, Format or ZWJ (WB4), -1 at n *)
let next_base t s i n =
  let rec go i = if i >= n then -1 else let d = dec s i n in let b = propd t d land 31 in if ignorable b then go (i + (d lsr 21)) else b in
  go i

(* Whether there is a boundary before the code point at byte i, of property pb, whose own length ends at [inext]:
   [a] is the Word_Break of the code point just before it, [l] and [ll] those of the last two code points before it
   that WB4 does not ignore, [ri] the number of Regional_Indicator in a row that ends at l. The rules from WB5 on
   only keep words together, so their order does not matter once WB3a, WB3b and WB4 are past. *)
let breaks t s n inext a l ll ri pb =
  let b = pb land 31 in
  if a = wb_cr then b <> wb_lf (* WB3, WB3a *)
  else if a = wb_lf || a = wb_newline then true (* WB3a *)
  else if b = wb_cr || b = wb_lf || b = wb_newline then true (* WB3b *)
  else if a = wb_zwj && pb land p_extpict <> 0 then false (* WB3c *)
  else if a = wb_wsegspace && b = wb_wsegspace then false (* WB3d *)
  else if ignorable b then false (* WB4 *)
  else begin
    let la = ahl l and ba = ahl b in
    not
      ((la && ba) (* WB5 *)
      || (la && midletter b && ahl (next_base t s inext n)) (* WB6 *)
      || (ahl ll && midletter l && ba) (* WB7 *)
      || (l = wb_hebrew && b = wb_squote) (* WB7a *)
      || (l = wb_hebrew && b = wb_dquote && next_base t s inext n = wb_hebrew) (* WB7b *)
      || (ll = wb_hebrew && l = wb_dquote && b = wb_hebrew) (* WB7c *)
      || (l = wb_numeric && b = wb_numeric) (* WB8 *)
      || (la && b = wb_numeric) (* WB9 *)
      || (l = wb_numeric && ba) (* WB10 *)
      || (ll = wb_numeric && midnum l && b = wb_numeric) (* WB11 *)
      || (l = wb_numeric && midnum b && next_base t s inext n = wb_numeric) (* WB12 *)
      || (l = wb_katakana && b = wb_katakana) (* WB13 *)
      || ((la || l = wb_numeric || l = wb_katakana || l = wb_extendnumlet) && b = wb_extendnumlet) (* WB13a *)
      || (l = wb_extendnumlet && (ba || b = wb_numeric || b = wb_katakana)) (* WB13b *)
      || (l = wb_ri && b = wb_ri && ri land 1 = 1)) (* WB15, WB16 *)
  end

(* f start stop kind for each segment of s.[0 .. n-1], in order; kind: bit 0 the segment holds a letter or a digit,
   bit 1 it holds a byte >= 0x80 *)
let segment t s n (f : int -> int -> int -> unit) =
  if n > 0 then begin
    let d = dec s 0 n in
    let p = propd t d in
    let a = ref (p land 31) and l = ref (p land 31) and ll = ref (-1) in
    let ri = ref (if p land 31 = wb_ri then 1 else 0) in
    let start = ref 0 in
    let kind = ref ((if p land p_letter <> 0 then 1 else 0) lor (if d land cp_mask >= 0x80 then 2 else 0)) in
    let i = ref (d lsr 21) in
    while !i < n do
      let d = dec s !i n in
      let len = d lsr 21 in
      let pb = propd t d in
      let b = pb land 31 in
      let brk = breaks t s n (!i + len) !a !l !ll !ri pb in
      if brk then begin
        f !start !i !kind;
        start := !i;
        kind := 0
      end;
      if pb land p_letter <> 0 then kind := !kind lor 1;
      if d land cp_mask >= 0x80 then kind := !kind lor 2;
      if brk || not (ignorable b) then begin
        ll := !l;
        l := b;
        ri := if b = wb_ri then !ri + 1 else 0
      end;
      a := b;
      i := !i + len
    done;
    f !start n !kind
  end

let segments s f =
  let t = tables () in
  segment t s (String.length s) (fun a b k -> f ~start:a ~stop:b ~word:(k land 1 <> 0))

(* ---- Scratch, per domain ---- *)

type scratch = { mutable a : int array; mutable b : int array }

let scratch_key = Domain.DLS.new_key (fun () -> { a = Array.make 1024 0; b = Array.make 1024 0 })

(* arrays this long or longer (a large text given to fold or strip) are dropped after the call *)
let scratch_keep = 1 lsl 16

let grow (a : int array) need = let x = Array.make (max need (2 * Array.length a)) 0 in Array.blit a 0 x 0 (Array.length a); x

let[@inline] push_a sc n c = (if n >= Array.length sc.a then sc.a <- grow sc.a (n + 1)); Array.unsafe_set sc.a n c

let[@inline] push_b sc n c = (if n >= Array.length sc.b then sc.b <- grow sc.b (n + 1)); Array.unsafe_set sc.b n c

let release sc = if Array.length sc.a >= scratch_keep || Array.length sc.b >= scratch_keep then begin sc.a <- Array.make 1024 0; sc.b <- Array.make 1024 0 end

(* ---- Normalization ---- *)

let sbase = 0xAC00
let lbase = 0x1100
let vbase = 0x1161
let tbase = 0x11A7
let lcount = 19
let vcount = 21
let tcount = 28
let ncount = vcount * tcount
let scount = lcount * ncount

let[@inline] get3 t o = (byte t o lsl 16) lor (byte t (o + 1) lsl 8) lor byte t (o + 2)
let[@inline] get2 t o = (byte t o lsl 8) lor byte t (o + 1)

(* the code points that [v], a 16-bit value of a mapping table for code point c, maps c to, pushed with [push] at
   [n]; returns the new count (Unicode_tables: 0x4000 nothing, below 0x8000 one code point by its difference,
   0x8000 lor k a single, 0xc000 lor k an entry) *)
let[@inline] expand t v c singles offsets data push n =
  if v = 0x4000 then n
  else if v < 0x8000 then (push n (c + v - 0x4000); n + 1)
  else if v < 0xC000 then (push n (get3 t (singles + (3 * (v land 0x3FFF)))); n + 1)
  else begin
    let k = v land 0x3FFF in
    let o0 = get2 t (offsets + (2 * k)) and o1 = get2 t (offsets + (2 * k) + 2) in
    for j = o0 to o1 - 1 do push (n + j - o0) (get3 t (data + (3 * j))) done;
    n + o1 - o0
  end

(* the canonical decomposition of c pushed into sc.b at n; returns the new count *)
let decompose_into t sc c n =
  if c >= sbase && c < sbase + scount then begin
    let si = c - sbase in
    push_b sc n (lbase + (si / ncount));
    push_b sc (n + 1) (vbase + (si mod ncount / tcount));
    let ti = si mod tcount in
    if ti = 0 then n + 2 else (push_b sc (n + 2) (tbase + ti); n + 3)
  end
  else if c >= 0xC0 && norm t c land f_decomp <> 0 then
    expand t (decomp_value t c) c U.decomp_singles U.decomp_offsets U.decomp_data (push_b sc) n
  else (push_b sc n c; n + 1)

(* canonical ordering of a.(0 .. n-1): each run of non-starters sorted by combining class, stably *)
let reorder t (a : int array) n =
  for i = 1 to n - 1 do
    let c = a.(i) in
    let cc = if c < nfc_safe then 0 else ccc t c in
    if cc <> 0 then begin
      let j = ref i in
      while !j > 0 && (let p = a.(!j - 1) in p >= nfc_safe && ccc t p > cc) do
        a.(!j) <- a.(!j - 1);
        decr j
      done;
      a.(!j) <- c
    end
  done

(* the primary composite of a and b, or -1 *)
let compose_pair t a b =
  if a >= lbase && a < lbase + lcount && b >= vbase && b < vbase + vcount then
    sbase + ((((a - lbase) * vcount) + (b - vbase)) * tcount)
  else if a >= sbase && a < sbase + scount && (a - sbase) mod tcount = 0 && b > tbase && b < tbase + tcount then
    a + (b - tbase)
  else begin
    let key = (a lsl 21) lor b in
    let lo = ref 0 and hi = ref U.compose_count in
    while !lo < !hi do
      let mid = (!lo + !hi) lsr 1 in
      let o = U.compose_keys + (6 * mid) in
      let k = (get3 t o lsl 24) lor get3 t (o + 3) in
      if k < key then lo := mid + 1 else hi := mid
    done;
    if !lo < U.compose_count && (let o = U.compose_keys + (6 * !lo) in (get3 t o lsl 24) lor get3 t (o + 3) = key)
    then get3 t (U.compose_values + (3 * !lo))
    else -1
  end

(* canonical composition of src.(0 .. n-1), in canonical order, into dst; returns the count (UAX #15, section 14:
   a code point composes with the last starter unless a code point of the same or higher class, or a starter,
   comes between them) *)
let compose t (src : int array) n (dst : int array) =
  if n = 0 then 0
  else begin
    let first = src.(0) in
    let starter_pos = ref 0 and starter = ref first in
    let last = ref (if first < nfc_safe || ccc t first = 0 then 0 else 256) in
    dst.(0) <- first;
    let k = ref 1 in
    for i = 1 to n - 1 do
      let c = src.(i) in
      let f = if c < nfc_safe then 0 else norm t c in
      let cc = if f land f_ccc = 0 then 0 else ccc t c in
      let comp = if f land f_qc = f_maybe && (!last < cc || !last = 0) then compose_pair t !starter c else -1 in
      if comp >= 0 then begin
        dst.(!starter_pos) <- comp;
        starter := comp
      end
      else begin
        if cc = 0 then begin
          starter_pos := !k;
          starter := c
        end;
        last := cc;
        dst.(!k) <- c;
        incr k
      end
    done;
    !k
  end

(* whether a.(0 .. n-1) is NFC by the quick check of UAX #15, section 9 (false means: perhaps not) *)
let quick_nfc t (a : int array) n =
  let last = ref 0 and ok = ref true and k = ref 0 in
  while !ok && !k < n do
    let c = Array.unsafe_get a !k in
    if c < nfc_safe then last := 0
    else begin
      let f = norm t c in
      if f land f_qc <> 0 then ok := false
      else if f land f_ccc <> 0 then begin
        let cc = ccc t c in
        if cc < !last then ok := false else last := cc
      end
      else last := 0
    end;
    incr k
  done;
  !ok

(* NFC of sc.a.(0 .. n-1), in sc.a; returns the count *)
let nfc_scratch t sc n =
  if quick_nfc t sc.a n then n
  else begin
    let m = ref 0 in
    for k = 0 to n - 1 do m := decompose_into t sc sc.a.(k) !m done;
    reorder t sc.b !m;
    if Array.length sc.a < !m then sc.a <- Array.make (Array.length sc.b) 0;
    compose t sc.b !m sc.a
  end

(* the code points of s.[i .. j-1] into sc.a, each invalid byte as U+FFFD; returns the count *)
let load sc s i j =
  let n = ref 0 and p = ref i in
  while !p < j do
    let d = dec s !p j in
    let c = d land cp_mask in
    push_a sc !n (if c = bad then 0xFFFD else c);
    incr n;
    p := !p + (d lsr 21)
  done;
  !n

(* the code point c mapped by NFKC_Casefold, pushed into sc.a at n; returns the new count *)
let[@inline] fold_push t sc c n =
  if c < 0x80 then (push_a sc n (if c >= 0x41 && c <= 0x5A then c + 32 else c); n + 1)
  else if norm t c land f_fold <> 0 then begin
    if n + U.fold_max > Array.length sc.a then sc.a <- grow sc.a (n + U.fold_max);
    expand t (fold_value t c) c U.fold_singles U.fold_offsets U.fold_data (fun k x -> Array.unsafe_set sc.a k x) n
  end
  else (push_a sc n c; n + 1)

(* the full compatibility decomposition (NFKD) of c pushed into sc.b at n; returns the new count *)
let kdecompose_into t sc c n =
  if c >= 0xA0 && norm t c land f_compat <> 0 then
    expand t (kdecomp_value t c) c U.kdecomp_singles U.kdecomp_offsets U.kdecomp_data (push_b sc) n
  else decompose_into t sc c n

(* toNFKC_Casefold of s.[i .. j-1], in sc.a, as NFC; returns the count.

   Case folding turns U+0345 COMBINING GREEK YPOGEGRAMMENI (combining class 240) into the letter U+03B9, so the
   literal definition (each code point folded, then NFC) is not closed under canonical equivalence there. A text
   that holds U+0345, or a code point whose NFKD holds it, is folded by the definition the analyzer follows, NFKC
   of the case folding of NFKC (as Python's normalize and casefold): put in NFKC first, then folded code point by
   code point and put in NFC. Every other text gives the same by the literal definition, which is faster
   (tools/unicode/gen.py checks that only U+0345 changes class when folded; test/analyze_test.ml compares with
   Python). *)
let fold_scratch t sc s i j =
  let n = ref 0 and p = ref i and nfkc = ref false in
  while (not !nfkc) && !p < j do
    let d = dec s !p j in
    let c = d land cp_mask in
    p := !p + (d lsr 21);
    if c = bad then n := fold_push t sc 0xFFFD !n
    else if c >= nfc_safe && norm t c land f_nfkc <> 0 then nfkc := true
    else n := fold_push t sc c !n
  done;
  if not !nfkc then nfc_scratch t sc !n
  else begin
    let k = load sc s i j in
    let m = ref 0 in
    for x = 0 to k - 1 do m := kdecompose_into t sc sc.a.(x) !m done;
    reorder t sc.b !m;
    if Array.length sc.a < !m then sc.a <- Array.make (Array.length sc.b) 0;
    let once = Array.sub sc.a 0 (compose t sc.b !m sc.a) in
    let n = ref 0 in
    Array.iter (fun c -> n := fold_push t sc c !n) once;
    nfc_scratch t sc !n
  end

let lower_ascii s i j =
  let rec upper k = k < j && (let c = String.unsafe_get s k in (c >= 'A' && c <= 'Z') || upper (k + 1)) in
  if not (upper i) then String.sub s i (j - i)
  else begin
    let b = Bytes.create (j - i) in
    for k = i to j - 1 do Bytes.unsafe_set b (k - i) (Char.lowercase_ascii (String.unsafe_get s k)) done;
    Bytes.unsafe_to_string b
  end

let fold s =
  let n = String.length s in
  if is_ascii s then lower_ascii s 0 n
  else begin
    let t = tables () and sc = Domain.DLS.get scratch_key in
    let m = fold_scratch t sc s 0 n in
    let r = encode ~apos:false sc.a m in
    release sc;
    r
  end

let nfc s =
  if is_ascii s then s
  else begin
    let t = tables () and sc = Domain.DLS.get scratch_key in
    let n = load sc s 0 (String.length s) in
    let m = nfc_scratch t sc n in
    let r = encode ~apos:false sc.a m in
    release sc;
    r
  end

let nfd s =
  if is_ascii s then s
  else begin
    let t = tables () and sc = Domain.DLS.get scratch_key in
    let n = load sc s 0 (String.length s) in
    let m = ref 0 in
    for k = 0 to n - 1 do m := decompose_into t sc sc.a.(k) !m done;
    reorder t sc.b !m;
    let r = encode ~apos:false sc.b !m in
    release sc;
    r
  end

(* ---- Diacritics ---- *)

let[@inline] strip_mark c =
  (c >= 0x0300 && c <= 0x036F) || (c >= 0x1AB0 && c <= 0x1AFF) || (c >= 0x1DC0 && c <= 0x1DFF)
  || (c >= 0x20D0 && c <= 0x20FF) || (c >= 0xFE20 && c <= 0xFE2F)

(* the letters with no decomposition that strip maps, to one or two ASCII letters (second 0 for none) *)
let strip_letter c =
  match c with
  | 0x00F8 -> 0x6F (* ø *)
  | 0x0142 -> 0x6C (* ł *)
  | 0x0111 -> 0x64 (* đ *)
  | 0x0127 -> 0x68 (* ħ *)
  | 0x0167 -> 0x74 (* ŧ *)
  | 0x0131 -> 0x69 (* ı *)
  | 0x00F0 -> 0x64 (* ð *)
  | 0x00FE -> 0x74 lor (0x68 lsl 8) (* þ: th *)
  | 0x00E6 -> 0x61 lor (0x65 lsl 8) (* æ: ae *)
  | 0x0153 -> 0x6F lor (0x65 lsl 8) (* œ: oe *)
  | _ -> -1

let strip_in t s =
  if is_ascii s then s
  else begin
    let len = String.length s in
    let rec any i = i < len && (let d = dec s i len in let c = d land cp_mask in (c <> bad && c >= 0x80 && norm t c land f_strip <> 0) || any (i + (d lsr 21))) in
    if not (any 0) then s
    else begin
      let sc = Domain.DLS.get scratch_key in
      let n = ref 0 and p = ref 0 in
      while !p < len do
        let d = dec s !p len in
        let c = d land cp_mask in
        p := !p + (d lsr 21);
        if c = bad then (push_a sc !n 0xFFFD; incr n)
        else if c < 0x80 || norm t c land f_strip = 0 then (push_a sc !n c; incr n)
        else begin
          let l = strip_letter c in
          if l >= 0 then begin
            push_a sc !n (l land 0xFF);
            incr n;
            if l lsr 8 <> 0 then (push_a sc !n (l lsr 8); incr n)
          end
          else if strip_mark c then ()
          else begin
            (* a code point whose canonical decomposition holds a mark to strip *)
            let m = decompose_into t sc c 0 in
            for k = 0 to m - 1 do
              let x = sc.b.(k) in
              if not (strip_mark x) then (push_a sc !n x; incr n)
            done
          end
        end
      done;
      let m = nfc_scratch t sc !n in
      let r = encode ~apos:false sc.a m in
      release sc;
      r
    end
  end

let strip s = strip_in (tables ()) s

(* ---- Languages ---- *)

type lang = Fr | En | Simple

let names = [ "fr"; "en"; "simple" ]
let of_name = function "fr" -> Some Fr | "en" -> Some En | "simple" -> Some Simple | _ -> None
let name = function Fr -> "fr" | En -> "en" | Simple -> "simple"

(* the numbers stored on disk: never reused for another language *)
let code = function Fr -> 1 | En -> 2 | Simple -> 3
let of_code = function 1 -> Some Fr | 2 -> Some En | 3 -> Some Simple | _ -> None

let version = 1
let max_bytes = 1_048_576
let max_word = 255

(* The stop lists of Snowball (https://snowballstem.org/algorithms/french/stop.txt and english/stop.txt, Copyright
   (c) 2001 Dr Martin Porter and (c) 2004, 2005 Richard Boulton, BSD 3-Clause licence), every word of them, in UTF-8
   NFC. The French list leaves out "été" and "étés" (also "summer"), as Snowball does. *)
let stop_fr =
  "au aux avec ce ces dans de des du elle en et eux il je la le leur lui ma mais me même mes moi mon ne nos notre \
   nous on ou par pas pour qu que qui sa se ses sur ta te tes toi ton tu un une vos votre vous c d j l à m n s t y \
   étée étées étant suis es êtes sont serai seras sera serons serez seront serais serait serions seriez seraient \
   étais était étions étiez étaient fus fut fûmes fûtes furent sois soit soyons soyez soient fusse fusses fussions \
   fussiez fussent ayant eu eue eues eus ai avons avez ont aurai aurons aurez auront aurais aurait aurions auriez \
   auraient avais avait aviez avaient eut eûmes eûtes eurent aie aies ait ayons ayez aient eusse eusses eût \
   eussions eussiez eussent ceci cela celà cet cette ici ils les leurs quel quels quelle quelles sans soi"

let stop_en =
  "i me my myself we our ours ourselves you your yours yourself yourselves he him his himself she her hers herself \
   it its itself they them their theirs themselves what which who whom this that these those am is are was were \
   be been being have has had having do does did doing would should could ought i'm you're he's she's it's we're \
   they're i've you've we've they've i'd you'd he'd she'd we'd they'd i'll you'll he'll she'll we'll they'll isn't \
   aren't wasn't weren't hasn't haven't hadn't doesn't don't didn't won't wouldn't shan't shouldn't can't cannot \
   couldn't mustn't let's that's who's what's here's there's when's where's why's how's a an the and but if or \
   because as until while of at by for with about against between into through during before after above below to \
   from up down in out on off over under again further then once here there when where why how all any both each \
   few more most other some such no nor not only own same so than too very"

let stop_table words =
  let h = Hashtbl.create 256 in
  List.iter (fun w -> if w <> "" then Hashtbl.replace h w ()) (String.split_on_char ' ' words);
  h

(* built once, on first use; a table is never written after it is published *)
let stops : ((string, unit) Hashtbl.t * (string, unit) Hashtbl.t) option Atomic.t = Atomic.make None

let stop_tables () =
  match Atomic.get stops with
  | Some s -> s
  | None ->
      let s = (stop_table stop_fr, stop_table stop_en) in
      Atomic.set stops (Some s);
      s

let is_stop lang w =
  match lang with
  | Simple -> false
  | Fr -> Hashtbl.mem (fst (stop_tables ())) w
  | En -> Hashtbl.mem (snd (stop_tables ())) w

(* French elision: the word without its leading l' d' j' qu' n' s' t' m' c' jusqu' lorsqu' puisqu' (apostrophes
   already U+0027), when something follows *)
let elide w =
  let n = String.length w in
  let cut k = if n > k then String.sub w k (n - k) else w in
  let starts p = String.length p < n && String.sub w 0 (String.length p) = p in
  if n > 2 && String.unsafe_get w 1 = '\'' then
    match String.unsafe_get w 0 with 'l' | 'd' | 'j' | 'n' | 's' | 't' | 'm' | 'c' -> cut 2 | _ -> w
  else if n > 3 && String.unsafe_get w 0 = 'q' && String.unsafe_get w 1 = 'u' && String.unsafe_get w 2 = '\'' then cut 3
  else if n > 6 && (starts "jusqu'") then cut 6
  else if n > 7 && (starts "lorsqu'" || starts "puisqu'") then cut 7
  else w

(* the stem of a folded word, by the language's Snowball stemmer, which runs on the code points in place (Stem_fr
   may lengthen the word while it works: ë and ï take two code points for a while) *)
let stem_in t lang w =
  match lang with
  | Simple -> w
  | Fr | En ->
      let sc = Domain.DLS.get scratch_key in
      let n = if is_ascii w then begin
          let n = String.length w in
          if Array.length sc.a < (2 * n) + 8 then sc.a <- Array.make ((2 * n) + 8) 0;
          for k = 0 to n - 1 do Array.unsafe_set sc.a k (Char.code (String.unsafe_get w k)) done;
          n
        end
        else begin
          let n = load sc w 0 (String.length w) in
          if Array.length sc.a < (2 * n) + 8 then sc.a <- grow sc.a ((2 * n) + 8);
          ignore t;
          n
        end
      in
      let m = if lang = Fr then Stem_fr.stem sc.a n else Stem_en.stem sc.a n in
      (* most words keep their stem's first m code points: compare before building a new string *)
      let same = m = n && (let rec eq k p = k >= m || (let d = dec w p (String.length w) in d land cp_mask = sc.a.(k) && eq (k + 1) (p + (d lsr 21))) in eq 0 0) in
      if same then w else encode ~apos:false sc.a m

let stem lang w = stem_in (tables ()) lang w

(* the folded word of s.[i .. j-1]; [high] when it holds a byte >= 0x80 *)
let fold_word t s i j high =
  if not high then lower_ascii s i j
  else begin
    let sc = Domain.DLS.get scratch_key in
    let n = fold_scratch t sc s i j in
    encode ~apos:true sc.a n
  end

(* the folded word of a whole string, for the query side *)
let base t s = fold_word t s 0 (String.length s) (not (is_ascii s))

let word s = if String.length s > max_word then "" else strip_in (tables ()) (base (tables ()) s)

let word_in lang s =
  if String.length s > max_word then ""
  else begin
    let t = tables () in
    let w = base t s in
    strip_in t (if lang = Fr then elide w else w)
  end

let term lang s =
  if String.length s > max_word then ""
  else begin
    let t = tables () in
    let w = base t s in
    let w = if lang = Fr then elide w else w in
    if w = "" || is_stop lang w then "" else strip_in t (stem_in t lang w)
  end

let iter lang s f =
  let t = tables () in
  let n = min (String.length s) max_bytes in
  let pos = ref 0 in
  segment t s n (fun i j kind ->
      if kind land 1 <> 0 then begin
        let p = !pos in
        incr pos;
        if j - i > max_word then f ~pos:p ~start:i ~stop:j ~term:"" ~word:""
        else begin
          let w = fold_word t s i j (kind land 2 <> 0) in
          let w = if lang = Fr then elide w else w in
          if w = "" || is_stop lang w then f ~pos:p ~start:i ~stop:j ~term:"" ~word:""
          else begin
            let word = strip_in t w in
            let term = strip_in t (stem_in t lang w) in
            f ~pos:p ~start:i ~stop:j ~term ~word
          end
        end
      end);
  !pos
