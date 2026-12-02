(* Levenshtein automata: which words are within edit distance d (0, 1 or 2) of a word, over code points.

   The automaton is the nondeterministic one of Wu and Manber ("Fast text searching allowing errors", CACM 35(10),
   1992) in its bit-parallel form (Baeza-Yates and Navarro, "Faster approximate string matching", Algorithmica
   23(2), 1999), anchored at both ends: after n code points of the input, bit i of R_k says that the first i code
   points of the pattern can be matched with at most k edits. A step on code point c, M the positions i + 1 where
   pattern.(i) = c:
     R'_0 = (R_0 << 1) & M
     R'_k = ((R_k << 1) & M) | R_{k-1} (insertion) | (R_{k-1} << 1) (substitution) | (R'_{k-1} << 1) (deletion)
   With transpositions (optimal string alignment: an adjacent swap costs 1, as Lucene's FuzzyQuery does by
   default), bit i of T_k marks a swap begun at i, pattern.(i + 1) read there: T'_k = R_{k-1} & (M >> 2); and R'_k
   gains (T_k & (M >> 1)) << 2, pattern.(i) read next. The word is within distance k when bit m (the pattern's
   length) of R_k is set; its distance is the least such k.

   Every reachable position i after n code points has |i - n| <= d, so each R_k is kept as the 2d + 1 bits of the
   band [n - d, n + d] (Schulz and Mihov, "Fast string correction with Levenshtein automata", IJDAR 5(1), 2002,
   build their universal automaton on the same band). A state, the bands and n packed in one int, is made
   deterministic lazily: the states met are numbered in a hash table, and the step from a state on each code point
   class of the pattern (each distinct code point, and one class for every other) is computed once and kept. A
   Fuzzy.t is for one domain at a time; [reads] is a plain counter, for the tests. *)

module H = Hashtbl.Make (Int)

type t = {
  pat : int array; (* the pattern's code points *)
  m : int;
  d : int;
  tr : bool;
  chars : int array; (* the distinct code points of the pattern, sorted; class k + 1 is chars.(k), class 0 any other *)
  classes : int; (* Array.length chars + 1 *)
  ids : int H.t; (* packed state -> number *)
  mutable keys : int array; (* number -> packed state *)
  mutable accept : int array; (* number -> distance, or -1 *)
  mutable next : int array; (* number * classes + class -> number, -1 not yet computed *)
  mutable count : int;
}

let reads = ref 0

let width t = (2 * t.d) + 1

(* packing: R_k at bits k * w, T_k at bits (d + k) * w (k >= 1), n from bit 32 *)
let[@inline] field t key j = (key lsr (j * width t)) land ((1 lsl width t) - 1)

let code_points s =
  let n = String.length s in
  let out = ref [] and i = ref 0 in
  while !i < n do
    let x = Analyze.decode s !i in
    out := (x land 0x1FFFFF) :: !out;
    i := !i + (x lsr 21)
  done;
  Array.of_list (List.rev !out)

let accepting t key =
  let n = key lsr 32 in
  let j = t.m - (n - t.d) in
  if j < 0 || j > 2 * t.d then -1
  else begin
    let r = ref (-1) and k = ref 0 in
    while !r < 0 && !k <= t.d do
      if (field t key !k lsr j) land 1 = 1 then r := !k;
      incr k
    done;
    !r
  end

let add t key =
  match H.find_opt t.ids key with
  | Some s -> s
  | None ->
      let s = t.count in
      if s = Array.length t.keys then begin
        let grow a fill = let x = Array.make (2 * Array.length a) fill in Array.blit a 0 x 0 (Array.length a); x in
        t.keys <- grow t.keys 0;
        t.accept <- grow t.accept (-1);
        let x = Array.make (2 * Array.length t.next) (-1) in
        Array.blit t.next 0 x 0 (Array.length t.next);
        t.next <- x
      end;
      t.keys.(s) <- key;
      t.accept.(s) <- accepting t key;
      t.count <- s + 1;
      H.add t.ids key s;
      s

(* The packed state after code point c (-1: a code point the pattern does not hold) from the packed state [key], or
   -1 for the dead state. Bit j of a band is position b + j, b = n - d before the step and b' = b + 1 after it:
   so the shift left by one of the formulas above keeps a bit where it is, a position kept (insertion) moves one bit
   right, and M is taken relative to b'. *)
let step t key c =
  let w = width t and d = t.d in
  let n = key lsr 32 in
  let b' = n + 1 - d in
  (* M relative to the new band: bit j when pattern.(b' + j - 1) = c, for j = 0 .. 2d + 2 *)
  let mm = ref 0 in
  if c >= 0 then
    for j = 0 to (2 * d) + 2 do
      let i = b' + j - 1 in
      if i >= 0 && i < t.m && t.pat.(i) = c then mm := !mm lor (1 lsl j)
    done;
  let mm = !mm in
  (* the positions b' + j <= m of the band *)
  let valid = ref 0 in
  for j = 0 to 2 * d do if b' + j >= 0 && b' + j <= t.m then valid := !valid lor (1 lsl j) done;
  let valid = !valid in
  let prev_new = ref 0 and prev_old = ref 0 and alive = ref false in
  let packed = ref 0 in
  for k = 0 to d do
    let r = field t key k in
    let x =
      if k = 0 then r land mm
      else begin
        let base = (r land mm) lor (!prev_old lsr 1) lor !prev_old lor (!prev_new lsl 1) lor !prev_new in
        if t.tr then base lor ((field t key (d + k) land mm) lsl 1) else base
      end
    in
    let x = x land valid in
    if x <> 0 then alive := true;
    packed := !packed lor (x lsl (k * w));
    if t.tr && k >= 1 then begin
      let tk = (!prev_old lsr 1) land (mm lsr 2) land ((1 lsl w) - 1) in
      if tk <> 0 then alive := true;
      packed := !packed lor (tk lsl ((d + k) * w))
    end;
    prev_old := r;
    prev_new := x
  done;
  if !alive then !packed lor ((n + 1) lsl 32) else -1

let make ?(transpositions = false) word d =
  if d < 0 || d > 2 then invalid_arg "Fuzzy.make: a distance of 0, 1 or 2";
  let pat = code_points word in
  let chars = Array.copy pat in
  Array.sort Int.compare chars;
  let chars =
    let l = ref [] in
    Array.iteri (fun i c -> if i = 0 || chars.(i - 1) <> c then l := c :: !l) chars;
    Array.of_list (List.rev !l)
  in
  let classes = Array.length chars + 1 in
  let t =
    { pat; m = Array.length pat; d; tr = transpositions; chars; classes; ids = H.create 64;
      keys = Array.make 16 0; accept = Array.make 16 (-1); next = Array.make (16 * classes) (-1); count = 0 }
  in
  (* state 0 is the dead state; state 1 the start: R_k = positions 0 .. k, at bits d .. d + k of the band *)
  ignore (add t (-1));
  let start = ref 0 in
  for k = 0 to d do
    let r = ref 0 in
    for i = 0 to min k t.m do r := !r lor (1 lsl (i + d)) done;
    start := !start lor (!r lsl (k * width t))
  done;
  ignore (add t !start);
  t

let[@inline] class_of t c =
  let lo = ref 0 and hi = ref (Array.length t.chars) in
  while !lo < !hi do
    let mid = (!lo + !hi) lsr 1 in
    if t.chars.(mid) < c then lo := mid + 1 else hi := mid
  done;
  if !lo < Array.length t.chars && t.chars.(!lo) = c then !lo + 1 else 0

(* the state after code point c from state s *)
let move t s c =
  if s = 0 then 0
  else begin
    let cls = class_of t c in
    let k = (s * t.classes) + cls in
    let x = t.next.(k) in
    if x >= 0 then x
    else begin
      let key = step t t.keys.(s) (if cls = 0 then -1 else c) in
      let x = if key < 0 then 0 else add t key in
      let k = (s * t.classes) + cls in
      t.next.(k) <- x;
      x
    end
  end

let distance t w =
  let n = String.length w in
  let s = ref 1 and i = ref 0 in
  while !s <> 0 && !i < n do
    let x = Analyze.decode w !i in
    s := move t !s (x land 0x1FFFFF);
    i := !i + (x lsr 21)
  done;
  if !s = 0 then None else (let a = t.accept.(!s) in if a < 0 then None else Some a)

(* the smallest code point above c that leads from state s to a live state, or -1 *)
let next_live t s c =
  let other_alive = move t s (-1) <> 0 in
  let r = ref (-1) in
  if other_alive then begin
    (* every code point not in the pattern is alive: c + 1, unless it is a pattern code point that is not *)
    let x = ref (c + 1) in
    while !r < 0 && !x <= 0x10FFFF do
      if !x >= 0xD800 && !x <= 0xDFFF then x := 0xE000
      else if class_of t !x = 0 || move t s !x <> 0 then r := !x
      else incr x
    done
  end
  else
    Array.iter (fun x -> if !r < 0 && x > c && x <= 0x10FFFF && move t s x <> 0 then r := x) t.chars;
  !r

let utf8 c =
  let b = Buffer.create 4 in
  Buffer.add_utf_8_uchar b (Uchar.of_int c);
  Buffer.contents b

(* The words with a dead prefix are skipped by seeking, as Lucene's AutomatonTermsEnum does (Muir and McCandless):
   when the automaton dies on code point q of a word, the next word that could match starts with the smallest live
   extension of a shorter prefix, found by stepping back, and a binary search finds it. The states along the
   current word are kept, so the next word resumes from its common prefix with this one. *)
let walk ?seek:given t ~n ~word f =
  (* the last word read is kept: a seek often ends on the word it read last *)
  let last_i = ref (-1) and last_w = ref "" in
  let get i = if i <> !last_i then begin incr reads; last_i := i; last_w := word i end; !last_w in
  (* states.(k): the state after the first k code points of [cur]; offs.(k): their bytes *)
  let states = ref (Array.make 64 1) and offs = ref (Array.make 64 0) in
  let cur = ref "" and depth = ref 0 in
  let push st o =
    if !depth + 1 >= Array.length !states then begin
      let g a = let x = Array.make (2 * Array.length a) 0 in Array.blit a 0 x 0 (Array.length a); x in
      states := g !states;
      offs := g !offs
    end;
    incr depth;
    !states.(!depth) <- st;
    !offs.(!depth) <- o
  in
  (* the first index in [lo, n) whose word is >= target: a galloping search (Bentley and Yao 1976), the bound
     doubled from lo until a word is >= target, then a binary search below it, so a near target costs few reads *)
  let seek lo target =
    match given with Some s -> s lo target | None ->
    let lo = ref lo and hi = ref n and step = ref 1 and go = ref true in
    while !go do
      let p = !lo + !step - 1 in
      if p >= n then go := false
      else if String.compare (get p) target >= 0 then (hi := p; go := false)
      else (lo := p + 1; step := 2 * !step)
    done;
    while !lo < !hi do
      let mid = (!lo + !hi) lsr 1 in
      if String.compare (get mid) target < 0 then lo := mid + 1 else hi := mid
    done;
    !lo
  in
  let i = ref 0 in
  while !i < n do
    let w = get !i in
    (* resume from the longest prefix shared with the word before *)
    let lcp =
      let c = !cur in
      let l = min (String.length c) (String.length w) in
      let k = ref 0 in
      while !k < l && String.unsafe_get c !k = String.unsafe_get w !k do incr k done;
      !k
    in
    while !depth > 0 && !offs.(!depth) > lcp do decr depth done;
    cur := w;
    let len = String.length w in
    let dead = ref false in
    while (not !dead) && !offs.(!depth) < len do
      let o = !offs.(!depth) in
      let x = Analyze.decode w o in
      let s' = move t !states.(!depth) (x land 0x1FFFFF) in
      if s' = 0 then dead := true else push s' (o + (x lsr 21))
    done;
    if not !dead then begin
      let a = t.accept.(!states.(!depth)) in
      if a >= 0 then f !i a;
      incr i
    end
    else begin
      (* the prefix up to the dead code point is dead: find the next live string after it *)
      let target = ref "" and found = ref false and q = ref !depth in
      while (not !found) && !q >= 0 do
        let o = !offs.(!q) in
        let x = Analyze.decode w o in
        let c = x land 0x1FFFFF in
        let c' = next_live t !states.(!q) c in
        if c' >= 0 then begin
          target := String.sub w 0 o ^ utf8 c';
          found := true
        end
        else decr q
      done;
      if not !found then i := n
      else begin
        depth := !q;
        i := seek (!i + 1) !target
      end
    end
  done
