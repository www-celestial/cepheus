(* The bytes a parser reads: a file descriptor or a string through a buffer of 1 MiB, its place (the byte offset, the
   line, the line's first offset) kept as it goes, so that an error names its line and column. A parser reads at most
   the buffer ahead of what it consumed: a file of any size is read in bounded memory. *)

exception Error of { line : int; col : int; msg : string }

type t = {
  fill : bytes -> int -> int -> int;  (* reads up to n bytes at an offset; 0 at the end *)
  mutable buf : bytes;
  mutable pos : int;
  mutable len : int;
  mutable base : int;  (* the offset of buf.[0] in the input *)
  mutable line : int;
  mutable line_start : int;  (* the offset of the current line's first byte *)
  mutable eof : bool;
  limit : int;  (* the bytes a term, or a child of an XML root, may hold: past it the readers stop (max_int: no limit) *)
}

let size = 1 lsl 20

(* the limit a server reads documents under: 16 MiB, its frame's size, so that no document it is sent makes it hold more
   (a file read by the command or the library, its owner's, has none) *)
let served = 16 lsl 20

let of_fill ?(limit = max_int) fill = { fill; limit; buf = Bytes.create size; pos = 0; len = 0; base = 0; line = 1; line_start = 0; eof = false }

let of_fd fd = of_fill (fun b o n -> Unix.read fd b o n)

let of_channel ic = of_fill (fun b o n -> input ic b o n)

let of_string ?limit s =
  let off = ref 0 in
  of_fill ?limit (fun b o n ->
      let k = min n (String.length s - !off) in
      Bytes.blit_string s !off b o k;
      off := !off + k;
      k)

(* the offset of the next byte *)
let[@inline] offset s = s.base + s.pos

(* the column (from 1) of the next byte, in characters when the line's start is still in the buffer and at most 4 KiB
   back (the bytes refill keeps), else in bytes: a column costs at most 4 KiB read, so that a reader asking it at each
   element of a long line stays linear *)
let col s =
  let ls = s.line_start - s.base in
  if ls >= 0 && ls <= s.pos && s.pos - ls <= 4096 then begin
    let c = ref 1 in
    for i = ls to s.pos - 1 do if Char.code (Bytes.unsafe_get s.buf i) land 0xC0 <> 0x80 then incr c done;
    !c
  end
  else offset s - s.line_start + 1

let fail s fmt = Printf.ksprintf (fun msg -> raise (Error { line = s.line; col = col s; msg })) fmt

(* make at least k bytes ahead readable, if the input has them; false at the end *)
let refill s k =
  if s.eof then false
  else begin
    if s.pos > 0 then begin
      let keep = s.len - s.pos in
      (* keep the line's start in the buffer when it is near, for the column of an error *)
      let from = let ls = s.line_start - s.base in if ls >= 0 && ls < s.pos && s.pos - ls < 4096 && keep + (s.pos - ls) < size then ls else s.pos in
      Bytes.blit s.buf from s.buf 0 (s.len - from);
      s.base <- s.base + from;
      s.pos <- s.pos - from;
      s.len <- s.len - from
    end;
    if s.len + k > Bytes.length s.buf then begin
      let b = Bytes.create (max (2 * Bytes.length s.buf) (s.len + k)) in
      Bytes.blit s.buf 0 b 0 s.len;
      s.buf <- b
    end;
    let rec go () =
      if s.len - s.pos < k && not s.eof then begin
        let n = s.fill s.buf s.len (Bytes.length s.buf - s.len) in
        if n = 0 then s.eof <- true else s.len <- s.len + n;
        go ()
      end
    in
    go ();
    s.len - s.pos >= k
  end

(* the next byte as an int, -1 at the end *)
let[@inline] peek s = if s.pos < s.len then Char.code (Bytes.unsafe_get s.buf s.pos) else if refill s 1 then Char.code (Bytes.unsafe_get s.buf s.pos) else -1

(* the byte k ahead, -1 past the end *)
let[@inline] peek_at s k = if s.pos + k < s.len then Char.code (Bytes.unsafe_get s.buf (s.pos + k)) else if refill s (k + 1) then Char.code (Bytes.unsafe_get s.buf (s.pos + k)) else -1

(* consume one byte (a line break counted) *)
let[@inline] skip s =
  if Bytes.unsafe_get s.buf s.pos = '\n' then begin s.line <- s.line + 1; s.line_start <- s.base + s.pos + 1 end;
  s.pos <- s.pos + 1

let[@inline] next s = let c = peek s in if c >= 0 then skip s; c

(* the input left from an offset: for a load that resumes (a file only: its descriptor seeked by the caller) *)
let set_offset s ~offset ~line = s.base <- offset; s.pos <- 0; s.len <- 0; s.line <- line; s.line_start <- offset; s.eof <- false
