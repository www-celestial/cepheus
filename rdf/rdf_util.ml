(* Small helpers the RDF modules share. *)

(* the first index of sub in s, if any *)
let find_sub s sub =
  let n = String.length s and k = String.length sub in
  let rec go i = if i + k > n then None else if String.sub s i k = sub then Some i else go (i + 1) in
  go 0

(* a JSON string as RFC 8785 (JSON canonicalization) writes it: only the quote, the backslash and the control
   characters escaped, \b \t \n \f \r in their short forms *)
let add_json_compact b s =
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\b' -> Buffer.add_string b "\\b"
      | '\t' -> Buffer.add_string b "\\t"
      | '\n' -> Buffer.add_string b "\\n"
      | '\012' -> Buffer.add_string b "\\f"
      | '\r' -> Buffer.add_string b "\\r"
      | '\000' .. '\031' -> Printf.bprintf b "\\u%04x" (Char.code c)
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"'
