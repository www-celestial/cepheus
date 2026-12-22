(* The tokens N-Triples, N-Quads, Turtle and TriG share (RDF 1.1 N-Triples, section 7; Turtle, section 6.5): IRIREF,
   the strings and their escapes, blank node labels, language tags, the characters of names, white space and
   comments. Each reads from an Rdf_src, which knows the line and column of an error. *)

module S = Rdf_src

let fail = S.fail

let[@inline] hexval c =
  if c >= 48 && c <= 57 then c - 48 else if c >= 65 && c <= 70 then c - 55 else if c >= 97 && c <= 102 then c - 87 else -1

(* a code point of UTF-8 from the source, whose first byte c0 (>= 0x80) is consumed already *)
let utf8_rest s c0 =
  let cont () = let c = S.peek s in if c >= 0 && c land 0xC0 = 0x80 then (S.skip s; c land 0x3F) else fail s "bytes that are not UTF-8" in
  if c0 < 0xC2 then fail s "bytes that are not UTF-8"
  else if c0 < 0xE0 then ((c0 land 0x1F) lsl 6) lor cont ()
  else if c0 < 0xF0 then begin
    let c1 = cont () in let c2 = cont () in
    let c = ((c0 land 0x0F) lsl 12) lor (c1 lsl 6) lor c2 in
    if c < 0x800 || (c >= 0xD800 && c <= 0xDFFF) then fail s "bytes that are not UTF-8" else c
  end
  else if c0 < 0xF5 then begin
    let c1 = cont () in let c2 = cont () in let c3 = cont () in
    let c = ((c0 land 0x07) lsl 18) lor (c1 lsl 12) lor (c2 lsl 6) lor c3 in
    if c < 0x10000 || c > 0x10FFFF then fail s "bytes that are not UTF-8" else c
  end
  else fail s "bytes that are not UTF-8"

(* \uXXXX or \UXXXXXXXX, the backslash and the u consumed: the code point *)
let uchar s k =
  let v = ref 0 in
  for _ = 1 to k do
    let c = S.peek s in
    let h = hexval c in
    if h < 0 then fail s "a \\%c escape needs %d hexadecimal digits" (if k = 4 then 'u' else 'U') k;
    S.skip s;
    v := (!v lsl 4) lor h
  done;
  if (!v >= 0xD800 && !v <= 0xDFFF) || !v > 0x10FFFF then fail s "the escape \\%c%0*X is no character" (if k = 4 then 'u' else 'U') k !v;
  !v

(* PN_CHARS_BASE (Turtle 6.5) *)
let pn_chars_base c =
  (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
  || (c >= 0xC0 && c <= 0xD6) || (c >= 0xD8 && c <= 0xF6) || (c >= 0xF8 && c <= 0x2FF) || (c >= 0x370 && c <= 0x37D)
  || (c >= 0x37F && c <= 0x1FFF) || (c >= 0x200C && c <= 0x200D) || (c >= 0x2070 && c <= 0x218F)
  || (c >= 0x2C00 && c <= 0x2FEF) || (c >= 0x3001 && c <= 0xD7FF) || (c >= 0xF900 && c <= 0xFDCF)
  || (c >= 0xFDF0 && c <= 0xFFFD) || (c >= 0x10000 && c <= 0xEFFFF)

let pn_chars_u c = pn_chars_base c || c = 95

let pn_chars c = pn_chars_u c || c = 45 || (c >= 48 && c <= 57) || c = 0xB7 || (c >= 0x300 && c <= 0x36F) || (c >= 0x203F && c <= 0x2040)

(* the code point at the source's position, without consuming it, and its length; (-1, 0) at the end *)
let peek_cp s =
  let c = S.peek s in
  if c < 0x80 then c, (if c < 0 then 0 else 1)
  else begin
    let need = if c < 0xE0 then 2 else if c < 0xF0 then 3 else 4 in
    let b = Bytes.create need in
    for i = 0 to need - 1 do let x = S.peek_at s i in Bytes.set b i (Char.unsafe_chr (if x < 0 then 0 else x)) done;
    match Rdf_term.utf8_at (Bytes.unsafe_to_string b) 0 with -1, _ -> fail s "bytes that are not UTF-8" | cp, k -> cp, k
  end

(* the code point j bytes ahead, without consuming anything *)
let cp_at s j =
  let c = S.peek_at s j in
  if c < 0x80 then c, 1
  else begin
    let need = if c < 0xE0 then 2 else if c < 0xF0 then 3 else 4 in
    let b = Bytes.create need in
    for i = 0 to need - 1 do let x = S.peek_at s (j + i) in Bytes.set b i (Char.unsafe_chr (if x < 0 then 0 else x)) done;
    Rdf_term.utf8_at (Bytes.unsafe_to_string b) 0
  end

let skip_n s k = for _ = 1 to k do S.skip s done

let add_cp b c = Rdf_term.add_utf8 b c

(* white space and comments; true when a line break was passed *)
let ws s =
  let nl = ref false in
  let rec go () =
    match S.peek s with
    | 32 | 9 -> S.skip s; go ()
    | 10 | 13 -> nl := true; S.skip s; go ()
    | 35 (* # *) ->
      let rec line () = match S.peek s with -1 | 10 | 13 -> () | _ -> S.skip s; line () in
      line (); go ()
    | _ -> ()
  in
  go ();
  !nl

(* the bytes from the source's position to the first [stop], when the buffer holds them and none of them is a
   backslash, a line break, a byte past ASCII or one [bad] refuses: the fast path of IRIs and strings (most of a
   file's bytes), one scan and one copy; None sends the caller to its byte-by-byte path *)
let[@inline] fast_span (s : S.t) stop bad =
  let buf = s.buf and len = s.len in
  let rec scan i =
    if i >= len then -1
    else
      let c = Bytes.unsafe_get buf i in
      if c = stop then i else if c = '\\' || c = '\n' || c = '\r' || Char.code c >= 0x80 || bad c then -1 else scan (i + 1)
  in
  let i = scan s.pos in
  if i < 0 then None
  else begin
    let r = Bytes.sub_string buf s.pos (i - s.pos) in
    s.pos <- i + 1;
    Some r
  end

(* a term of a document (an IRI, a literal, a name, a blank node's label, an XML text) holds the source's limit at most
   (Rdf_src.served on a server), so that one term cannot hold a reader's memory; [room] fails past it *)
let room (s : S.t) b = if Buffer.length b > s.limit then fail s "a term of more than %d bytes (a limit of the readers)" s.limit

let iri_bad c = c <= ' ' || c = '<' || c = '"' || c = '{' || c = '}' || c = '|' || c = '^' || c = '`'

(* IRIREF, the '<' consumed: its characters, escapes decoded (an escape may not give a character IRIREF refuses) *)
let iriref s b =
  match fast_span s '>' iri_bad with Some r -> r | None ->
  Buffer.clear b;
  let rec go () =
    room s b;
    let c = S.peek s in
    if c < 0 then fail s "an IRI not closed by '>'"
    else if c = 62 then S.skip s
    else if c = 92 then begin
      S.skip s;
      let k = match S.peek s with 117 -> 4 | 85 -> 8 | _ -> fail s "an IRI holds only \\u and \\U escapes" in
      S.skip s;
      let cp = uchar s k in
      if cp <= 0x20 || cp = 60 || cp = 62 || cp = 34 || cp = 123 || cp = 125 || cp = 124 || cp = 94 || cp = 96 || cp = 92 then
        fail s "an IRI may not hold the character U+%04X" cp;
      add_cp b cp;
      go ()
    end
    else if c <= 0x20 || c = 60 || c = 34 || c = 123 || c = 125 || c = 124 || c = 94 || c = 96 then
      fail s "an IRI may not hold the character U+%04X" c
    else if c < 0x80 then (Buffer.add_char b (Char.unsafe_chr c); S.skip s; go ())
    else (S.skip s; add_cp b (utf8_rest s c); go ())
  in
  go ();
  Buffer.contents b

(* ECHAR or UCHAR, the backslash consumed *)
let escape s b =
  let c = S.peek s in
  S.skip s;
  match c with
  | 116 -> Buffer.add_char b '\t'
  | 98 -> Buffer.add_char b '\b'
  | 110 -> Buffer.add_char b '\n'
  | 114 -> Buffer.add_char b '\r'
  | 102 -> Buffer.add_char b '\012'
  | 34 -> Buffer.add_char b '"'
  | 39 -> Buffer.add_char b '\''
  | 92 -> Buffer.add_char b '\\'
  | 117 -> add_cp b (uchar s 4)
  | 85 -> add_cp b (uchar s 8)
  | _ -> fail s "a string holds no escape \\%s" (if c < 0 then "at the end" else String.make 1 (Char.chr (c land 0xFF)))

(* a string in quotes q (34 or 39), the opening quote consumed; long: the triple quotes form of Turtle *)
let string s b ~q ~long =
  match if long then None else fast_span s (Char.chr q) (fun _ -> false) with Some r -> r | None ->
  Buffer.clear b;
  let rec go () =
    room s b;
    let c = S.peek s in
    if c < 0 then fail s "a string not closed"
    else if c = q then begin
      if not long then S.skip s
      else if S.peek_at s 1 = q && S.peek_at s 2 = q then skip_n s 3 (* the first three quotes close it *)
      else (Buffer.add_char b (Char.chr q); S.skip s; go ())
    end
    else if c = 92 then (S.skip s; escape s b; go ())
    else if (c = 10 || c = 13) && not long then fail s "a line break in a string (\\n writes one)"
    else if c < 0x80 then (Buffer.add_char b (Char.unsafe_chr c); S.skip s; go ())
    else (S.skip s; add_cp b (utf8_rest s c); go ())
  in
  go ();
  Buffer.contents b

(* LANGTAG, the '@' consumed *)
let langtag s b =
  Buffer.clear b;
  let alpha c = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) in
  let rec part first =
    let c = S.peek s in
    if alpha c || ((not first) && c >= 48 && c <= 57) then (Buffer.add_char b (Char.chr c); S.skip s; part false)
    else if first then fail s "a language tag starts with a letter"
  in
  part true;
  let rec more () =
    if S.peek s = 45 then begin
      let c = S.peek_at s 1 in
      if (c >= 48 && c <= 57) || alpha c then begin
        Buffer.add_char b '-'; S.skip s;
        let rec sub () = let c = S.peek s in if alpha c || (c >= 48 && c <= 57) then (Buffer.add_char b (Char.chr c); S.skip s; sub ()) in
        sub (); more ()
      end
      else fail s "a language tag's part after '-' is letters and digits"
    end
  in
  more ();
  Buffer.contents b

(* BLANK_NODE_LABEL, the "_:" consumed (nt: unused, the two grammars agree) *)
let blank_label s b ~nt =
  ignore nt;
  Buffer.clear b;
  let cp, k = peek_cp s in
  if not (pn_chars_u cp || (cp >= 48 && cp <= 57) || false) then fail s "a blank node label starts with a letter, a digit or '_'";
  skip_n s k;
  add_cp b cp;
  (* PN_CHARS and '.', not ending with '.' *)
  let rec go () =
    room s b;
    let cp, k = peek_cp s in
    if pn_chars cp || false then (skip_n s k; add_cp b cp; go ())
    else if cp = 46 then begin
      (* a dot is the label's only if a label character follows the dots *)
      let rec dots j = match S.peek_at s j with 46 -> dots (j + 1) | c -> j, c in
      let j, c = dots 1 in
      let next_ok =
        if c < 0x80 then c >= 0 && (pn_chars c || false)
        else pn_chars (fst (cp_at s j))
      in
      if next_ok then begin
        for _ = 1 to j do Buffer.add_char b '.'; S.skip s done;
        let cp, k = peek_cp s in
        if not (pn_chars cp || false) then fail s "a blank node label may not end with '.'";
        skip_n s k; add_cp b cp; go ()
      end
    end
  in
  go ();
  Buffer.contents b
