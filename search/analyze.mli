(* Text analysis for full-text search: UAX #29 words, toNFKC_Casefold, French elision, Snowball stop words and
   stemmers, diacritics stripped (the order and the details are in analyze.ml). Every function may be called from
   several domains at once. *)

(* the core's languages (Lang) *)
type lang = Lang.lang = Fr | En | Simple

(* "fr", "en", "simple" *)
val of_name : string -> lang option
val name : lang -> string

(* the number stored on disk: fr 1, en 2, simple 3; never reused *)
val code : lang -> int
val of_code : int -> lang option
val names : string list

(* 1; bumped whenever the terms or words any text gives change *)
val version : int

(* 1_048_576: the bytes of a value that are analysed; the rest is not *)
val max_bytes : int

(* 255: a word of more bytes (raw) is skipped, its position counted *)
val max_word : int

(* The words of a text, in order: for each word (a UAX #29 segment that holds a letter, a digit or an ideograph,
   within the first max_bytes bytes), its position (0, 1, 2 ... counting every word, stop words included), its byte
   offsets [start, stop) in the text, its term (the indexed form: folded, stemmed, diacritics stripped) and its word
   (folded, diacritics stripped, NOT stemmed: for prefix and fuzzy). A stop word gives term = "" and word = "" (not
   indexed, its position counted); a word over max_word bytes is skipped the same way. Returns the positions used. *)
val iter : lang -> string -> (pos:int -> start:int -> stop:int -> term:string -> word:string -> unit) -> int

(* the term of one word (the whole string, not segmented) as iter would give it: "" for a stop word or a string of
   more than max_word bytes *)
val term : lang -> string -> string

(* the word of one word as iter would give it but for the language: folded, diacritics stripped, no elision, no
   stop list, no stemming; "" over max_word bytes *)
val word : string -> string

(* the word of one word exactly as iter gives it in that language (French elision included), but for the stop
   list: for a prefix or fuzzy query *)
val word_in : lang -> string -> string

(* toNFKC_Casefold of a text (Unicode's definition: NFKC of the full case folding, Default_Ignorable_Code_Points
   removed), as NFC; no diacritic stripped; an invalid UTF-8 byte becomes U+FFFD *)
val fold : string -> string

(* diacritics stripped from a folded text: canonical decomposition, the combining marks of U+0300-036F,
   U+1AB0-1AFF, U+1DC0-1DFF, U+20D0-20FF, U+FE20-FE2F removed, NFC again; ø ł đ ħ ŧ ı ð þ æ œ to o l d h t i d th
   ae oe. The same string (physically) when nothing changes. *)
val strip : string -> string

(* the UAX #29 word boundaries of a whole string (no byte limit): f for each segment, in order, [word] when it
   holds a letter or a digit *)
val segments : string -> (start:int -> stop:int -> word:bool -> unit) -> unit

(* NFC and NFD (UAX #15) of a text; an invalid UTF-8 byte becomes U+FFFD *)
val nfc : string -> string
val nfd : string -> string

(* the language's Snowball stemmer on a folded word (the word itself for simple) *)
val stem : lang -> string -> string

(* whether a folded word is in the language's stop list *)
val is_stop : lang -> string -> bool

(* the code point that starts at byte i of s and its length in bytes, as cp lor (length lsl 21); an invalid byte
   is code point 0x1FFFFF of length 1; Invalid_argument when i is not in s *)
val decode : string -> int -> int
