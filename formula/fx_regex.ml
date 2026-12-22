(* Excel's REGEXTEST, REGEXEXTRACT and REGEXREPLACE (Microsoft's pages, semantics only), category "text", on the core's
   one regex engine (Cepheus.Regex: XPath 3.1's patterns, F&O 3.1 section 5.6, matched by a Pike VM in time linear in
   the text whatever the pattern; Cox 2009). A formula is text from anyone: a backtracking engine would let one
   pattern hang the database (ReDoS), this one cannot.

   Excel's engine is PCRE2. What this one refuses (back-references, lookaround, named groups, \b, a syntax error) is
   #VALUE!, as Excel answers a pattern it cannot read. Positions count characters (code points), as every text
   function here does. Case: 0 (the default) is case-sensitive, 1 folds case (the engine's flag i). *)

open Fx_value

let reg name ~min ~max f = Fx_lib.register name ~category:"text" ~min ~max (Lifted f)

let arg_opt args i = match List.nth_opt args i with Some Blank | None -> None | v -> v
let str c v = let s = to_text c.env.zone v in letters c (String.length s); s

let folds = function None -> false | Some v -> (match int_of v with 0 -> false | 1 -> true | _ -> raise (E e_value))

(* a pattern compiled (or found compiled), its program charged a step an instruction *)
let compile c pattern icase =
  match Regex.make ~flags:(if icase then "i" else "") pattern with
  | r -> steps c (Array.length r.prog); r
  | exception Regex.Bad _ -> raise (E e_value)

(* a text's code points and the byte offset of each (and of its end) *)
type subject = { text : string; cps : int array; offs : int array }

let subject t = let cps, offs = Regex.decode t in { text = t; cps; offs }
let piece s a z = String.sub s.text s.offs.(a) (s.offs.(z) - s.offs.(a))

(* the first match at or after [from], the engine's real work charged (a step a unit: threads, captures copied):
   a search that would pass the formula's budget stops there, #CALC! *)
let search c r s from =
  let room = max_steps - c.steps in
  let budget = ref room in
  match Regex.search ~budget r s.cps from with
  | m -> steps c (room - !budget); m
  | exception Regex.Budget -> raise Calc

(* every match, left to right; after an empty match the next is looked for one character on (as PCRE2 and Perl) *)
let all c r s =
  let n = Array.length s.cps in
  let rec go from acc =
    if from > n then List.rev acc
    else match search c r s from with None -> List.rev acc | Some ((a, z, _) as m) -> go (if z = a then z + 1 else z) (m :: acc)
  in
  go 0 []

(* group k of a match: its text, "" when it took no part *)
let group s caps k = if (2 * k) + 1 < Array.length caps && caps.(2 * k) >= 0 && caps.((2 * k) + 1) >= 0 then piece s caps.(2 * k) caps.((2 * k) + 1) else ""

(* a replacement: $0 to $9 (or ${n}) a group's text, $$ a dollar; any other $ is #VALUE! (as PCRE2 refuses it) *)
let expand s (r : Regex.t) a z caps repl b =
  let m = String.length repl in
  let grp k = if k > r.ngroups then raise (E e_value) else if k = 0 then Buffer.add_string b (piece s a z) else Buffer.add_string b (group s caps k) in
  let i = ref 0 in
  while !i < m do
    (match repl.[!i] with
     | '$' when !i + 1 < m && repl.[!i + 1] = '$' -> Buffer.add_char b '$'; incr i
     | '$' when !i + 1 < m && repl.[!i + 1] >= '0' && repl.[!i + 1] <= '9' -> grp (Char.code repl.[!i + 1] - 48); incr i
     | '$' when !i + 1 < m && repl.[!i + 1] = '{' -> (
       match String.index_from_opt repl (!i + 2) '}' with
       | Some j -> (match int_of_string_opt (String.sub repl (!i + 2) (j - !i - 2)) with Some k when k >= 0 -> grp k; i := j | _ -> raise (E e_value))
       | None -> raise (E e_value))
     | '$' -> raise (E e_value)
     | ch -> Buffer.add_char b ch);
    incr i
  done

let () =
  reg "REGEXTEST" ~min:2 ~max:3 (fun c args ->
      let t = str c (List.hd args) in
      let p = str c (List.nth args 1) in
      let r = compile c p (folds (arg_opt args 2)) in
      bool (search c r (subject t) 0 <> None));
  reg "REGEXEXTRACT" ~min:2 ~max:4 (fun c args ->
      let t = str c (List.hd args) in
      let p = str c (List.nth args 1) in
      let mode = match arg_opt args 2 with Some v -> int_of v | None -> 0 in
      let r = compile c p (folds (arg_opt args 3)) in
      let s = subject t in
      match mode with
      | 0 -> (match search c r s 0 with Some (a, z, _) -> text (piece s a z) | None -> Err e_na)
      | 1 -> (
        match all c r s with
        | [] -> Err e_na
        | ms -> make c (List.length ms) 1 (Array.of_list (List.map (fun (a, z, _) -> text (piece s a z)) ms)))
      | 2 -> (
        match search c r s 0 with
        | Some (_, _, caps) when r.ngroups > 0 -> make c 1 r.ngroups (Array.init r.ngroups (fun k -> text (group s caps (k + 1))))
        | _ -> Err e_na)
      | _ -> Err e_value);
  reg "REGEXREPLACE" ~min:3 ~max:5 (fun c args ->
      let t = str c (List.hd args) in
      let p = str c (List.nth args 1) in
      let repl = str c (List.nth args 2) in
      let occ = match arg_opt args 3 with Some v -> int_of v | None -> 0 in
      let r = compile c p (folds (arg_opt args 4)) in
      let s = subject t in
      let ms = Array.of_list (all c r s) in
      let k = Array.length ms in
      (* the one match replaced (its index), or every match *)
      let only = if occ = 0 then None else Some (if occ > 0 then occ - 1 else k + occ) in
      let b = Buffer.create (String.length t + 16) in
      let last = ref 0 in
      Array.iteri
        (fun i (a, z, caps) ->
          if only = None || only = Some i then (
            Buffer.add_string b (piece s !last a);
            expand s r a z caps repl b;
            if Buffer.length b > max_text then raise (E e_value);
            last := z))
        ms;
      Buffer.add_string b (piece s !last (Array.length s.cps));
      if Buffer.length b > max_text then Err e_value else text (Buffer.contents b))
