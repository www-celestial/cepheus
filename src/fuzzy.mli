(* Levenshtein automata over code points, for distances 0 to 2: is a word within edit distance d of another, and
   which words of a sorted list are, read with few reads of the list. An edit is an insertion, a deletion or a
   substitution of one code point; with [~transpositions], also the swap of two adjacent code points (optimal string
   alignment, as Lucene's default). Words are compared as they are: give folded words (Analyze.word). A Fuzzy.t
   keeps the states it has built: use it from one domain at a time. *)

type t

(* the automaton of a word for distance d (0, 1 or 2; Invalid_argument else) *)
val make : ?transpositions:bool -> string -> int -> t

(* Some k, k the edit distance from the automaton's word to this one, when k is at most the automaton's distance *)
val distance : t -> string -> int option

(* For the words 0 .. n-1, sorted by their bytes and valid UTF-8, read by [word i]: [f i k] for each one within the
   distance (k its distance), in order. The words that start with a prefix the automaton rejects are skipped by a
   search for the next string it could accept, not read one by one: [seek lo s], the first index from lo whose word
   is at least s, when the caller has a faster one than the galloping search over [word] (a run's dictionary: a
   binary search of its blocks' first words, then one block's). *)
val walk : ?seek:(int -> string -> int) -> t -> n:int -> word:(int -> string) -> (int -> int -> unit) -> unit

(* the words read by walk (calls of [word]), for the tests *)
val reads : int ref
