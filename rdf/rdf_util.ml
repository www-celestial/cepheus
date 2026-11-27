(* Small helpers the RDF modules share. *)

(* the first index of sub in s, if any *)
let find_sub s sub =
  let n = String.length s and k = String.length sub in
  let rec go i = if i + k > n then None else if String.sub s i k = sub then Some i else go (i + 1) in
  go 0
