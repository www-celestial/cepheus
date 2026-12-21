(* UTF-8, decoded once for the core and the libraries above it: RDF's readers and writers (Rdf_term.utf8_at) and the
   regular expressions of SPARQL and of formulas (Regex). *)

(** The code point at byte [i] of [s] and its length in bytes, or [(-1, 1)] for bytes that are not UTF-8 (overlong
    forms, surrogates and code points past U+10FFFF refused, as RFC 3629 says). *)
let at s i =
  let n = String.length s in
  let c0 = Char.code (String.unsafe_get s i) in
  let cont k = if i + k < n then let c = Char.code (String.unsafe_get s (i + k)) in if c land 0xC0 = 0x80 then c land 0x3F else -1 else -1 in
  if c0 < 0x80 then c0, 1
  else if c0 < 0xC2 then -1, 1
  else if c0 < 0xE0 then (let c1 = cont 1 in if c1 < 0 then -1, 1 else ((c0 land 0x1F) lsl 6) lor c1, 2)
  else if c0 < 0xF0 then begin
    let c1 = cont 1 and c2 = cont 2 in
    if c1 < 0 || c2 < 0 then -1, 1
    else
      let c = ((c0 land 0x0F) lsl 12) lor (c1 lsl 6) lor c2 in
      if c < 0x800 || (c >= 0xD800 && c <= 0xDFFF) then -1, 1 else c, 3
  end
  else if c0 < 0xF5 then begin
    let c1 = cont 1 and c2 = cont 2 and c3 = cont 3 in
    if c1 < 0 || c2 < 0 || c3 < 0 then -1, 1
    else
      let c = ((c0 land 0x07) lsl 18) lor (c1 lsl 12) lor (c2 lsl 6) lor c3 in
      if c < 0x10000 || c > 0x10FFFF then -1, 1 else c, 4
  end
  else -1, 1
