(* Turtle (W3C Recommendation 2014) and TriG (2014): a recursive-descent parser of their grammars (Turtle 6.5, TriG
   5.5), which calls [quad] for each triple as soon as it is read and [boundary] after each statement (a group of a
   load is cut only there: the anonymous blank nodes of a statement are used inside it alone). Relative IRIs are
   resolved against the base (RFC 3986, 5.2); [ ] and ( ) nest at most [depth] deep. *)

module S = Rdf_src
module L = Rdf_lex
open Rdf_term

type state = {
  s : S.t;
  b : Buffer.t;
  mutable base : string;
  prefixes : (string, string) Hashtbl.t;
  mutable anon : int;  (* the anonymous blank nodes made: their labels "#1", "#2", ... *)
  mutable depth : int;
  max_depth : int;
  trig : bool;
  mutable graph : t option;
  quad : quad -> unit;
}

let fail st fmt = L.fail st.s fmt

let fresh st = st.anon <- st.anon + 1; Blank ("#" ^ string_of_int st.anon)

let emit st s p o = st.quad { s; p; o; g = st.graph }

let resolve st iri =
  if is_absolute iri then Rdf_term.resolve ~base:"" iri
  else if st.base = "" then fail st "a relative IRI <%s> and no base to resolve it against" iri
  else Rdf_term.resolve ~base:st.base iri

let ws st = ignore (L.ws st.s)

let peek st = S.peek st.s
let at st k = S.peek_at st.s k
let skip st = S.skip st.s

let expect st c what = ws st; if peek st <> Char.code c then fail st "%s" what; skip st

(* a keyword, case insensitive, followed by a character that ends a name *)
let keyword_ci st w =
  let n = String.length w in
  let rec ok i = i >= n || (let c = at st i in c >= 0 && Char.lowercase_ascii (Char.chr c) = Char.lowercase_ascii w.[i] && ok (i + 1)) in
  ok 0 && (let c, _ = L.cp_at st.s n in not (L.pn_chars c || c = 58))

(* PN_PREFIX? ':' — the prefix's name (without the colon), the colon consumed; None if what follows is no prefix *)
let pname_ns st =
  let b = st.b in
  Buffer.clear b;
  let cp, k = L.peek_cp st.s in
  if cp = 58 then (skip st; Some "")
  else if L.pn_chars_base cp then begin
    L.skip_n st.s k; L.add_cp b cp;
    let rec go () =
      L.room st.s b;
      let cp, k = L.peek_cp st.s in
      if L.pn_chars cp then (L.skip_n st.s k; L.add_cp b cp; go ())
      else if cp = 46 then begin
        (* dots inside, not at the end *)
        let rec dots j = match at st j with 46 -> dots (j + 1) | _ -> j in
        let j = dots 1 in
        if L.pn_chars (fst (L.cp_at st.s j)) then (for _ = 1 to j do Buffer.add_char b '.'; skip st done; go ())
      end
    in
    go ();
    if peek st = 58 then (skip st; Some (Buffer.contents b)) else fail st "a prefixed name %s needs ':'" (Buffer.contents b)
  end
  else None

(* PN_LOCAL, after the colon: its characters, PN_LOCAL_ESC decoded, %XX kept as they are *)
let pn_local st =
  let b = Buffer.create 32 in
  let esc () =
    skip st;
    let c = peek st in
    if c >= 0 && String.contains "_~.-!$&'()*+,;=/?#@%" (Char.chr c) then (Buffer.add_char b (Char.chr c); skip st)
    else fail st "a local name holds no escape \\%c" (if c < 0 then ' ' else Char.chr (c land 0xFF))
  in
  let pct () =
    let h1 = at st 1 and h2 = at st 2 in
    if L.hexval h1 < 0 || L.hexval h2 < 0 then fail st "'%%' in a local name is followed by two hexadecimal digits";
    Buffer.add_char b '%'; Buffer.add_char b (Char.chr h1); Buffer.add_char b (Char.chr h2);
    skip st; skip st; skip st
  in
  let first = ref true in
  let rec go () =
    L.room st.s b;
    let cp, k = L.peek_cp st.s in
    if cp = 92 then (esc (); first := false; go ())
    else if cp = 37 then (pct (); first := false; go ())
    else if L.pn_chars_u cp || cp = 58 || (cp >= 48 && cp <= 57) || ((not !first) && L.pn_chars cp) then begin
      L.skip_n st.s k; L.add_cp b cp; first := false; go ()
    end
    else if cp = 46 && not !first then begin
      (* a dot belongs to the name only if a name character comes after the dots *)
      let rec dots j = match at st j with 46 -> dots (j + 1) | _ -> j in
      let j = dots 1 in
      let c, _ = L.cp_at st.s j in
      if L.pn_chars c || c = 58 || c = 92 || c = 37 then (for _ = 1 to j do Buffer.add_char b '.'; skip st done; go ())
    end
  in
  go ();
  Buffer.contents b

let prefixed st =
  match pname_ns st with
  | None -> fail st "an IRI <...>, a prefixed name or a keyword was expected"
  | Some p ->
    let ns = match Hashtbl.find_opt st.prefixes p with Some ns -> ns | None -> fail st "the prefix %s: is not declared" p in
    ns ^ pn_local st

let iri st =
  match peek st with
  | 60 -> skip st; resolve st (L.iriref st.s st.b)
  | _ -> prefixed st

let blank_label st = skip st; skip st; Blank (L.blank_label st.s st.b ~nt:false)

(* a number, its sign included: INTEGER, DECIMAL or DOUBLE *)
let number st =
  let b = Buffer.create 16 in
  let digits () = let n = ref 0 in while (let c = peek st in c >= 48 && c <= 57) do L.room st.s b; Buffer.add_char b (Char.chr (peek st)); skip st; incr n done; !n in
  (match peek st with 43 | 45 -> Buffer.add_char b (Char.chr (peek st)); skip st | _ -> ());
  let i = digits () in
  let exp_at k = let c = at st k in (c = 101 || c = 69) && (let d = at st (k + 1) in (d >= 48 && d <= 57) || ((d = 43 || d = 45) && (let e = at st (k + 2) in e >= 48 && e <= 57))) in
  let f =
    if peek st = 46 && (let c = at st 1 in c >= 48 && c <= 57) then (Buffer.add_char b '.'; skip st; digits ())
    else if peek st = 46 && i > 0 && exp_at 1 then (Buffer.add_char b '.'; skip st; 0)
    else -1
  in
  let e =
    match peek st with
    | 101 | 69 ->
      let c1 = at st 1 in
      let ok = (c1 >= 48 && c1 <= 57) || ((c1 = 43 || c1 = 45) && (let c2 = at st 2 in c2 >= 48 && c2 <= 57)) in
      if ok then begin
        Buffer.add_char b (Char.chr (peek st)); skip st;
        (match peek st with 43 | 45 -> Buffer.add_char b (Char.chr (peek st)); skip st | _ -> ());
        ignore (digits ()); true
      end
      else if i > 0 || f > 0 then fail st "an exponent needs digits"
      else false
    | _ -> false
  in
  if i = 0 && f <= 0 then fail st "a number needs digits";
  let lex = Buffer.contents b in
  if e then Literal { lex; dt = xsd_double; lang = "" }
  else if f >= 0 then Literal { lex; dt = xsd_decimal; lang = "" }
  else Literal { lex; dt = xsd_integer; lang = "" }

let deeper st = st.depth <- st.depth + 1; if st.depth > st.max_depth then fail st "[ ] and ( ) nested deeper than %d" st.max_depth

let rec obj st : t =
  ws st;
  match peek st with
  | 60 -> Iri (iri st)
  | 95 when at st 1 = 58 -> blank_label st
  | 91 -> (* [ *) skip st; ws st; if peek st = 93 then (skip st; fresh st) else property_list st
  | 40 -> collection st
  | 34 | 39 -> literal st
  | c when (c >= 48 && c <= 57) || c = 43 || c = 45 || (c = 46 && let d = at st 1 in d >= 48 && d <= 57) -> number st
  | 116 when keyword st "true" -> skip_n st 4; Literal { lex = "true"; dt = xsd_boolean; lang = "" }
  | 102 when keyword st "false" -> skip_n st 5; Literal { lex = "false"; dt = xsd_boolean; lang = "" }
  | -1 -> fail st "an object was expected, the end came"
  | _ -> Iri (prefixed st)

(* a keyword (case sensitive) not followed by a name's character *)
and keyword st w =
  let n = String.length w in
  let rec ok i = i >= n || (at st i = Char.code w.[i] && ok (i + 1)) in
  ok 0 && (let c, _ = L.cp_at st.s n in not (L.pn_chars c || c = 58 || c = 46 && (let d = at st (n + 1) in L.pn_chars d)))

and skip_n st k = for _ = 1 to k do skip st done

and literal st =
  let q = peek st in
  let long = at st 1 = q && at st 2 = q in
  if long then skip_n st 3 else skip st;
  let lex = L.string st.s st.b ~q ~long in
  match peek st with
  | 64 -> skip st; let lang = L.langtag st.s st.b in Literal { lex; dt = lang_string; lang }
  | 94 when at st 1 = 94 -> skip st; skip st; Literal { lex; dt = iri st; lang = "" }
  | _ -> Literal { lex; dt = xsd_string; lang = "" }

(* '[' predicateObjectList ']', the '[' consumed and the blank after it *)
and property_list st =
  deeper st;
  let n = fresh st in
  predicate_objects st n;
  expect st ']' "a ']' closes a [ ... ] blank node";
  st.depth <- st.depth - 1;
  n

and collection st =
  skip st;
  deeper st;
  let rec items prev first =
    ws st;
    if peek st = 41 then begin
      skip st;
      (match prev with None -> () | Some p -> emit st p rdf_rest (Iri rdf_nil));
      first
    end
    else begin
      let node = fresh st in
      (match prev with None -> () | Some p -> emit st p rdf_rest node);
      let o = obj st in
      emit st node rdf_first o;
      items (Some node) (match first with None -> Some node | f -> f)
    end
  in
  let r = match items None None with None -> Iri rdf_nil | Some n -> n in
  st.depth <- st.depth - 1;
  r

and verb st =
  ws st;
  if peek st = 97 && (let c, _ = L.cp_at st.s 1 in not (L.pn_chars c || c = 58 || c = 46)) then (skip st; Some rdf_type)
  else
    match peek st with
    | 60 -> Some (iri st)
    | c when c = 93 || c = 46 || c = 125 || c = 59 || c < 0 -> None
    | _ -> Some (prefixed st)

(* verb objectList (';' (verb objectList)?)* *)
and predicate_objects st subj =
  match verb st with
  | None -> fail st "a predicate was expected"
  | Some p ->
    objects st subj p;
    let rec more () =
      ws st;
      if peek st = 59 then begin
        skip st;
        ws st;
        while peek st = 59 do skip st; ws st done;
        match verb st with Some p -> objects st subj p; more () | None -> ()
      end
    in
    more ()

and objects st subj p =
  let o = obj st in
  emit st subj p o;
  ws st;
  if peek st = 44 then (skip st; objects st subj p)

let subject st =
  ws st;
  match peek st with
  | 60 -> Iri (iri st)
  | 95 when at st 1 = 58 -> blank_label st
  | 40 -> collection st
  | _ -> Iri (prefixed st)

let directive_prefix st ~sparql =
  ws st;
  match pname_ns st with
  | None -> fail st "a prefix declaration names a prefix ending in ':'"
  | Some p ->
    ws st;
    if peek st <> 60 then fail st "a prefix declaration ends with an IRI <...>";
    skip st;
    let ns = resolve st (L.iriref st.s st.b) in
    Hashtbl.replace st.prefixes p ns;
    if not sparql then expect st '.' "@prefix ends with '.'"

let directive_base st ~sparql =
  ws st;
  if peek st <> 60 then fail st "a base declaration is an IRI <...>";
  skip st;
  st.base <- resolve st (L.iriref st.s st.b);
  if not sparql then expect st '.' "@base ends with '.'"

(* @prefix, @base, PREFIX, BASE: true when one was read *)
let directive st =
  if peek st = 64 then begin
    let word w = let n = String.length w in
      let rec ok i = i >= n || (at st i = Char.code w.[i] && ok (i + 1)) in
      ok 0 && (let c = at st n in not ((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c = 45)) in
    if word "@prefix" then (skip_n st 7; directive_prefix st ~sparql:false; true)
    else if word "@base" then (skip_n st 5; directive_base st ~sparql:false; true)
    else fail st "a directive is @prefix or @base"
  end
  else if keyword_ci st "PREFIX" then (skip_n st 6; directive_prefix st ~sparql:true; true)
  else if keyword_ci st "BASE" then (skip_n st 4; directive_base st ~sparql:true; true)
  else false

(* triples, the subject or the [ ... ] read: its predicates and objects (optional after [ ... ]) *)
let triples_after st subj ~anon_subject =
  ws st;
  if anon_subject && (peek st = 46 || (st.trig && peek st = 125)) then () else predicate_objects st subj

let triples st =
  ws st;
  if peek st = 91 then begin
    skip st; ws st;
    if peek st = 93 then (skip st; let n = fresh st in triples_after st n ~anon_subject:false)
    else let n = property_list st in triples_after st n ~anon_subject:true
  end
  else let subj = subject st in triples_after st subj ~anon_subject:false

(* a graph's block, the '{' consumed: triples separated by '.', the last '.' optional *)
let wrapped st ~boundary =
  let rec go () =
    ws st;
    if peek st = 125 then skip st
    else begin
      triples st;
      ws st;
      match peek st with
      | 46 -> skip st; boundary (); go ()
      | 125 -> skip st
      | _ -> fail st "triples in a graph end with '.' or '}'"
    end
  in
  go ()

let label_or_subject st =
  ws st;
  match peek st with
  | 60 -> Iri (iri st)
  | 95 when at st 1 = 58 -> blank_label st
  | 91 -> skip st; ws st; if peek st = 93 then (skip st; fresh st) else fail st "a graph's name is an IRI or a blank node"
  | _ -> Iri (prefixed st)

let parse ~trig ?(base = "") ?(max_depth = 256) (s : S.t) ~(quad : quad -> unit) ~(boundary : unit -> unit) =
  let st = { s; b = Buffer.create 256; base; prefixes = Hashtbl.create 16; anon = 0; depth = 0; max_depth; trig; graph = None; quad } in
  let rec statements () =
    ws st;
    if peek st >= 0 then begin
      if directive st then ()
      else if not trig then begin
        triples st;
        expect st '.' "a statement ends with '.'"
      end
      else begin
        (* TriG: a block *)
        if keyword_ci st "GRAPH" then begin
          skip_n st 5;
          let g = label_or_subject st in
          expect st '{' "GRAPH NAME is followed by { ... }";
          st.graph <- Some g;
          wrapped st ~boundary;
          st.graph <- None
        end
        else if peek st = 123 then begin
          skip st; wrapped st ~boundary
        end
        else begin
          ws st;
          match peek st with
          | 91 ->
            skip st; ws st;
            if peek st = 93 then begin
              skip st;
              let n = fresh st in
              ws st;
              if peek st = 123 then (skip st; st.graph <- Some n; wrapped st ~boundary; st.graph <- None)
              else (triples_after st n ~anon_subject:false; expect st '.' "a statement ends with '.'")
            end
            else begin
              let n = property_list st in
              triples_after st n ~anon_subject:true;
              expect st '.' "a statement ends with '.'"
            end
          | 40 -> let subj = collection st in triples_after st subj ~anon_subject:false; expect st '.' "a statement ends with '.'"
          | _ ->
            let subj = subject st in
            ws st;
            if peek st = 123 then begin
              (match subj with Iri _ | Blank _ -> () | Literal _ -> fail st "a graph's name is an IRI or a blank node");
              skip st; st.graph <- Some subj; wrapped st ~boundary; st.graph <- None
            end
            else (triples_after st subj ~anon_subject:false; expect st '.' "a statement ends with '.'")
        end
      end;
      boundary ();
      statements ()
    end
  in
  statements ()
