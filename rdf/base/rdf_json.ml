(* JSON (RFC 8259) and JSON-LD 1.1 to RDF (JSON-LD 1.1 Processing Algorithms and API, W3C Recommendation 2020):
   context processing (4.1, 4.2), IRI expansion (5.2), expansion (5.1), node map generation (7.2) and the
   deserialization to RDF (8.1), as the specification writes them. Remote contexts are read through a loader the
   caller gives (none by default: a document that names one is refused; the command maps URLs to files, or fetches
   from an allow-list of hosts). JSON nests at most [max_depth] deep; a document is read whole (JSON-LD's algorithms
   need the whole tree), at most [max_size] bytes; its top-level nodes are given one at a time where the document is
   an array or a @graph of them. *)

module S = Rdf_src
open Rdf_term

(* ---- JSON ---- *)

type json = Null | Bool of bool | Num of string | Str of string | Arr of json list | Obj of (string * json) list

let parse_json ?(max_depth = 256) (s : S.t) =
  let b = Buffer.create 64 in
  let ws () = while (match S.peek s with 32 | 9 | 10 | 13 -> true | _ -> false) do S.skip s done in
  let lit w v = String.iter (fun c -> if S.peek s <> Char.code c then S.fail s "JSON: %s was expected" w; S.skip s) w; v in
  let str () =
    S.skip s;
    Buffer.clear b;
    let rec go () =
      match S.peek s with
      | -1 -> S.fail s "JSON: a string not closed"
      | 34 -> S.skip s
      | 92 ->
        S.skip s;
        let c = S.next s in
        (match c with
         | 34 -> Buffer.add_char b '"' | 92 -> Buffer.add_char b '\\' | 47 -> Buffer.add_char b '/' | 98 -> Buffer.add_char b '\b'
         | 102 -> Buffer.add_char b '\012' | 110 -> Buffer.add_char b '\n' | 114 -> Buffer.add_char b '\r' | 116 -> Buffer.add_char b '\t'
         | 117 ->
           let hex () = let v = ref 0 in for _ = 1 to 4 do let h = Rdf_lex.hexval (S.next s) in if h < 0 then S.fail s "JSON: \\u needs 4 hexadecimal digits"; v := (!v lsl 4) lor h done; !v in
           let u = hex () in
           if u >= 0xD800 && u <= 0xDBFF then begin
             if S.next s <> 92 || S.next s <> 117 then S.fail s "JSON: a lone surrogate";
             let l = hex () in
             if l < 0xDC00 || l > 0xDFFF then S.fail s "JSON: a lone surrogate";
             add_utf8 b (0x10000 + ((u - 0xD800) lsl 10) + (l - 0xDC00))
           end
           else if u >= 0xDC00 && u <= 0xDFFF then S.fail s "JSON: a lone surrogate"
           else add_utf8 b u
         | _ -> S.fail s "JSON: a bad escape");
        go ()
      | c when c < 0x20 -> S.fail s "JSON: a control character in a string"
      | c when c < 0x80 -> Buffer.add_char b (Char.chr c); S.skip s; go ()
      | c -> S.skip s; add_utf8 b (Rdf_lex.utf8_rest s c); go ()
    in
    go ();
    Buffer.contents b
  in
  let num () =
    let nb = Buffer.create 16 in
    let take () = Buffer.add_char nb (Char.chr (S.peek s)); S.skip s in
    let digits () = let n = ref 0 in while (let c = S.peek s in c >= 48 && c <= 57) do take (); incr n done; !n in
    if S.peek s = 45 then take ();
    if S.peek s = 48 then take () else if digits () = 0 then S.fail s "JSON: a number needs digits";
    if S.peek s = 46 then (take (); if digits () = 0 then S.fail s "JSON: digits after '.'");
    if S.peek s = 101 || S.peek s = 69 then begin
      take ();
      if S.peek s = 43 || S.peek s = 45 then take ();
      if digits () = 0 then S.fail s "JSON: digits in an exponent"
    end;
    Num (Buffer.contents nb)
  in
  let rec value depth =
    if depth > max_depth then S.fail s "JSON: nested deeper than %d" max_depth;
    ws ();
    match S.peek s with
    | 123 ->
      S.skip s; ws ();
      if S.peek s = 125 then (S.skip s; Obj [])
      else begin
        let rec members acc =
          ws ();
          if S.peek s <> 34 then S.fail s "JSON: a key is a string";
          let k = str () in
          ws ();
          if S.peek s <> 58 then S.fail s "JSON: ':' after a key";
          S.skip s;
          let v = value (depth + 1) in
          ws ();
          let acc = (k, v) :: acc in
          match S.peek s with
          | 44 -> S.skip s; members acc
          | 125 -> S.skip s; List.rev acc
          | _ -> S.fail s "JSON: ',' or '}' in an object"
        in
        let m = members [] in
        (* a key twice: the last one (RFC 8259 leaves it open; JSON-LD's processors keep the last) *)
        let seen = Hashtbl.create 8 in
        Obj (List.rev (List.filter (fun (k, _) -> if Hashtbl.mem seen k then false else (Hashtbl.replace seen k (); true)) (List.rev m)))
      end
    | 91 ->
      S.skip s; ws ();
      if S.peek s = 93 then (S.skip s; Arr [])
      else begin
        let rec items acc =
          let v = value (depth + 1) in
          ws ();
          match S.peek s with
          | 44 -> S.skip s; items (v :: acc)
          | 93 -> S.skip s; List.rev (v :: acc)
          | _ -> S.fail s "JSON: ',' or ']' in an array"
        in
        Arr (items [])
      end
    | 34 -> Str (str ())
    | 116 -> lit "true" (Bool true)
    | 102 -> lit "false" (Bool false)
    | 110 -> lit "null" Null
    | c when c = 45 || (c >= 48 && c <= 57) -> num ()
    | -1 -> S.fail s "JSON: a value was expected, the end came"
    | _ -> S.fail s "JSON: a value was expected"
  in
  if S.peek s = 0xEF && S.peek_at s 1 = 0xBB && S.peek_at s 2 = 0xBF then (S.skip s; S.skip s; S.skip s);
  let v = value 0 in
  ws ();
  if S.peek s >= 0 then S.fail s "JSON: something after the document";
  v

(* ---- JSON-LD ---- *)

exception Jsonld of string * string  (* the specification's error code, a message *)

exception Ignored  (* a term whose @id looks like a keyword: ignored, as the specification says *)

let err code fmt = Printf.ksprintf (fun m -> raise (Jsonld (code, m))) fmt

module SM = Map.Make (String)

type def = {
  iri : string option;  (* None: the term maps to null *)
  reverse : bool;
  typ : string option;
  lang : string option option;  (* Some None: null set here *)
  dir : string option option;
  container : string list;
  index : string option;
  context : json option;
  prefix : bool;
  protected : bool;
  nest : string option;
  base_url : string option;  (* the base of a scoped context *)
}

type ctx = {
  base : string option;
  original_base : string option;
  vocab : string option;
  lang : string option;
  dir : string option;
  terms : def SM.t;
  previous : ctx option;
  v11 : bool;
}

type options = {
  loader : string -> json;  (* a remote context's document *)
  mode11 : bool;  (* processingMode json-ld-1.1 (the default) *)
  generalized : bool;  (* blank nodes as predicates (produceGeneralizedRdf) *)
  rdf_direction : string option;  (* "i18n-datatype", "compound-literal", or None *)
  expand_context : json option;
}

let no_loader url = err "loading remote context failed" "the remote context <%s>: remote contexts are not read (map it to a file, or allow its host)" url

let keywords =
  [ "@base"; "@container"; "@context"; "@default"; "@direction"; "@embed"; "@explicit"; "@graph"; "@id"; "@import"; "@included"; "@index"; "@json";
    "@language"; "@list"; "@nest"; "@none"; "@omitDefault"; "@prefix"; "@preserve"; "@protected"; "@propagate"; "@requireAll"; "@reverse"; "@set";
    "@type"; "@value"; "@version"; "@vocab" ]

let is_keyword s = List.mem s keywords

let keyword_like s =
  String.length s > 1 && s.[0] = '@' && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) (String.sub s 1 (String.length s - 1))

let is_bnode s = String.length s >= 2 && s.[0] = '_' && s.[1] = ':'
let is_abs s = is_absolute s

let gen_delims = ":/?#[]@"
let ends_gen_delim s = s <> "" && String.contains gen_delims s.[String.length s - 1]

let get k = function Obj m -> List.assoc_opt k m | _ -> None
let has k o = get k o <> None
let arr = function Arr l -> l | Null -> [] | v -> [ v ]

let initial ~base ~v11 = { base; original_base = base; vocab = None; lang = None; dir = None; terms = SM.empty; previous = None; v11 }

let resolve_against base r = match base with Some b -> Rdf_term.resolve ~base:b r | None -> r

let max_remote = 32

let rec process_ctx (o : options) (active : ctx) (local : json) ~base_url ~remote ?(override = false) ?(propagate = true) ?(validate = true) () : ctx =
  let propagate = match local with Obj _ -> (match get "@propagate" local with Some (Bool b) -> b | Some _ -> err "invalid @propagate value" "@propagate" | None -> propagate) | _ -> propagate in
  let result = ref (if (not propagate) && active.previous = None then { active with previous = Some active } else active) in
  List.iter
    (fun context ->
      match context with
      | Null ->
        if (not override) && SM.exists (fun _ d -> d.protected) !result.terms then err "invalid context nullification" "a context of null over protected terms";
        result := { (initial ~base:active.original_base ~v11:!result.v11) with previous = (if propagate then None else Some !result) }
      | Str url ->
        let url = resolve_against base_url url in
        if (not validate) && List.mem url remote then ()
        else begin
          if List.length remote > max_remote then err "context overflow" "more than %d remote contexts" max_remote;
          let doc = try o.loader url with Jsonld _ as e -> raise e | _ -> err "loading remote context failed" "the remote context <%s>" url in
          let c = match get "@context" doc with Some c -> c | None -> err "invalid remote context" "<%s> holds no @context" url in
          result := process_ctx o !result c ~base_url:(Some url) ~remote:(url :: remote) ~validate ()
        end
      | Obj _ ->
        let context = ref context in
        (match get "@version" !context with
         | Some (Num "1.1") -> if not o.mode11 then err "processing mode conflict" "@version 1.1 in json-ld-1.0"
         | Some _ -> err "invalid @version value" "@version"
         | None -> ());
        (match get "@import" !context with
         | Some (Str i) ->
           if not o.mode11 then err "invalid context entry" "@import in json-ld-1.0";
           let url = resolve_against base_url i in
           let doc = try o.loader url with Jsonld _ as e -> raise e | _ -> err "loading remote context failed" "<%s>" url in
           (match get "@context" doc with
            | Some (Obj m as imp) ->
              if has "@import" imp then err "invalid context entry" "@import inside an import";
              let own = match !context with Obj l -> l | _ -> [] in
              context := Obj (own @ List.filter (fun (k, _) -> not (List.mem_assoc k own)) m)
            | _ -> err "invalid remote context" "the import <%s>" url)
         | Some _ -> err "invalid @import value" "@import"
         | None -> ());
        let c = !context in
        (match get "@base" c with
         | Some _ when remote <> [] -> ()
         | Some Null -> result := { !result with base = None }
         | Some (Str b) ->
           if is_abs b then result := { !result with base = Some b }
           else (match !result.base with Some r -> result := { !result with base = Some (Rdf_term.resolve ~base:r b) } | None -> err "invalid base IRI" "@base %s" b)
         | Some _ -> err "invalid base IRI" "@base"
         | None -> ());
        (match get "@vocab" c with
         | Some Null -> result := { !result with vocab = None }
         | Some (Str v) ->
           (match expand_iri o !result v ~vocab:true ~doc:true with
            | Some x when is_abs x || is_bnode x || x = "" || not (String.contains x ':') -> result := { !result with vocab = Some x }
            | _ -> err "invalid vocab mapping" "@vocab %s" v)
         | Some _ -> err "invalid vocab mapping" "@vocab"
         | None -> ());
        (match get "@language" c with
         | Some Null -> result := { !result with lang = None }
         | Some (Str l) -> result := { !result with lang = Some (String.lowercase_ascii l) }
         | Some _ -> err "invalid default language" "@language"
         | None -> ());
        (match get "@direction" c with
         | Some Null -> result := { !result with dir = None }
         | Some (Str ("ltr" | "rtl" as d)) -> if not o.mode11 then err "invalid context entry" "@direction"; result := { !result with dir = Some d }
         | Some _ -> err "invalid base direction" "@direction"
         | None -> ());
        (match get "@propagate" c with Some _ when not o.mode11 -> err "invalid context entry" "@propagate in 1.0" | _ -> ());
        let protected = match get "@protected" c with Some (Bool b) -> b | Some _ -> err "invalid @protected value" "@protected" | None -> false in
        let defined = Hashtbl.create 16 in
        (match c with
         | Obj m ->
           List.iter
             (fun (k, _) ->
               if not (List.mem k [ "@base"; "@direction"; "@import"; "@language"; "@propagate"; "@protected"; "@version"; "@vocab" ]) then
                 result := create_def o !result c k defined ~base_url ~protected ~override ~remote ~validate)
             m
         | _ -> ())
      | _ -> err "invalid local context" "a context is null, a string or an object")
    (match local with Arr l -> l | v -> [ v ]);
  !result

and create_def o (active : ctx) (local : json) term defined ~base_url ~protected ~override ~remote ~validate : ctx =
  match Hashtbl.find_opt defined term with
  | Some true -> active
  | Some false -> err "cyclic IRI mapping" "the term %s" term
  | None ->
    if term = "" then err "invalid term definition" "an empty term";
    Hashtbl.replace defined term false;
    let value = match get term local with Some v -> v | None -> Null in
    if term = "@type" then begin
      if not o.mode11 then err "keyword redefinition" "@type";
      (match value with
       | Obj m when m <> [] && List.for_all (fun (k, v) -> (k = "@container" && v = Str "@set") || (k = "@protected" && (match v with Bool _ -> true | _ -> false))) m -> ()
       | _ -> err "keyword redefinition" "@type");
      Hashtbl.replace defined term true;
      let d = { iri = Some "@type"; reverse = false; typ = None; lang = None; dir = None; container = [ "@set" ]; index = None; context = None; prefix = false;
                protected = (match get "@protected" value with Some (Bool b) -> b | _ -> protected); nest = None; base_url = None } in
      (match SM.find_opt term active.terms with
       | Some p when p.protected && (not override) && { p with protected = false } <> { d with protected = false } -> err "protected term redefinition" "@type"
       | _ -> ());
      { active with terms = SM.add term d active.terms }
    end
    else if is_keyword term then err "keyword redefinition" "%s" term
    else if keyword_like term then (Hashtbl.replace defined term true; active)
    else try begin
      let previous = SM.find_opt term active.terms in
      let active = { active with terms = SM.remove term active.terms } in
      let value, simple = match value with Null -> Obj [ "@id", Null ], false | Str s -> Obj [ "@id", Str s ], true | Obj _ -> value, false | _ -> err "invalid term definition" "%s" term in
      let protected = match get "@protected" value with Some (Bool b) -> if not o.mode11 then err "invalid term definition" "@protected"; b | Some _ -> err "invalid @protected value" "%s" term | None -> protected in
      let active = ref active in
      let typ =
        match get "@type" value with
        | Some (Str t) ->
          let t' = expand_iri ~local ~defined ~ar:active ~base_url ~remote o !active t ~vocab:true ~doc:false in
          (match t' with
           | Some ("@id" | "@vocab") -> t'
           | Some ("@json" | "@none") -> if not o.mode11 then err "invalid type mapping" "%s" t; t'
           | Some x when is_abs x -> Some x
           | _ -> err "invalid type mapping" "%s" t)
        | Some _ -> err "invalid type mapping" "%s" term
        | None -> None
      in
      let reverse = has "@reverse" value in
      let iri =
        if reverse then begin
          if has "@id" value || has "@nest" value then err "invalid reverse property" "%s" term;
          match get "@reverse" value with
          | Some (Str r) ->
            if keyword_like r && not (is_keyword r) then None
            else (match expand_iri ~local ~defined ~ar:active ~base_url ~remote o !active r ~vocab:true ~doc:false with
                  | Some x when is_abs x || is_bnode x -> Some x
                  | _ -> err "invalid IRI mapping" "%s" r)
          | _ -> err "invalid IRI mapping" "%s" term
        end
        else
          match get "@id" value with
          | Some Null -> None
          | Some (Str id) when id <> term ->
            if keyword_like id && not (is_keyword id) then (Hashtbl.replace defined term true; raise Ignored)
            else begin
              let x = expand_iri ~local ~defined ~ar:active ~base_url ~remote o !active id ~vocab:true ~doc:false in
              (match x with
               | Some x when is_keyword x || is_abs x || is_bnode x -> ()
               | _ -> err "invalid IRI mapping" "%s" id);
              if x = Some "@context" then err "invalid keyword alias" "%s" term;
              (* a term that looks like an IRI must expand to itself *)
              if (String.length term > 2 && String.contains (String.sub term 1 (String.length term - 2)) ':') || String.contains term '/' then begin
                Hashtbl.replace defined term true;
                let self = expand_iri ~local ~defined ~ar:active ~base_url ~remote o !active term ~vocab:true ~doc:false in
                if self <> x then err "invalid IRI mapping" "%s" term
              end;
              x
            end
          | Some (Str _) | None -> (
            match if String.length term > 1 then String.index_from_opt term 1 ':' else None with
            | Some k ->
              let pre = String.sub term 0 k and suf = String.sub term (k + 1) (String.length term - k - 1) in
              if has pre local then active := create_def o !active local pre defined ~base_url ~protected:false ~override ~remote ~validate;
              (match SM.find_opt pre !active.terms with
               | Some { iri = Some p; _ } -> Some (p ^ suf)
               | _ -> Some term)
            | _ ->
              if String.contains term '/' then
                (match expand_iri ~local ~defined ~ar:active ~base_url ~remote o !active term ~vocab:true ~doc:false with
                 | Some x when is_abs x -> Some x
                 | _ -> err "invalid IRI mapping" "%s" term)
              else (match !active.vocab with Some v -> Some (v ^ term) | None -> err "invalid IRI mapping" "the term %s and no @vocab" term))
          | Some _ -> err "invalid IRI mapping" "%s" term
      in
      let prefix =
        (not reverse) && simple && not (String.contains term ':') && not (String.contains term '/')
        && (match iri with Some x -> ends_gen_delim x || is_bnode x | None -> false)
      in
      let container =
        match get "@container" value with
        | None -> []
        | Some c ->
          let l = List.map (function Str s -> s | _ -> err "invalid container mapping" "%s" term) (match c with Arr l -> l | v -> [ v ]) in
          let ok = [ "@list"; "@set"; "@index"; "@language"; "@id"; "@type"; "@graph" ] in
          if not (List.for_all (fun x -> List.mem x ok) l) then err "invalid container mapping" "%s" term;
          if (not o.mode11) && (List.length l > 1 || List.exists (fun x -> List.mem x [ "@id"; "@type"; "@graph" ]) l || (match c with Arr _ -> true | _ -> false)) then err "invalid container mapping" "%s" term;
          let sorted = List.sort compare l in
          let allowed =
            match sorted with
            | [ _ ] -> true
            | [ "@index"; "@set" ] | [ "@language"; "@set" ] | [ "@id"; "@set" ] | [ "@set"; "@type" ] -> true
            | [ "@graph"; "@id" ] | [ "@graph"; "@index" ] | [ "@graph"; "@set" ] | [ "@graph"; "@id"; "@set" ] | [ "@graph"; "@index"; "@set" ] -> true
            | _ -> false
          in
          if not allowed then err "invalid container mapping" "%s" term;
          if reverse && not (List.for_all (fun x -> x = "@set" || x = "@index") l) then err "invalid reverse property" "%s" term;
          l
      in
      let typ =
        if List.mem "@type" container then
          match typ with None -> Some "@id" | Some ("@id" | "@vocab") -> typ | _ -> err "invalid type mapping" "%s" term
        else typ
      in
      let index =
        match get "@index" value with
        | Some (Str i) ->
          if (not o.mode11) || not (List.mem "@index" container) then err "invalid term definition" "@index of %s" term;
          (match expand_iri ~local ~defined ~ar:active ~base_url ~remote o !active i ~vocab:true ~doc:false with Some x when is_abs x -> () | _ -> err "invalid term definition" "@index %s" i);
          Some i
        | Some _ -> err "invalid term definition" "@index of %s" term
        | None -> None
      in
      let context =
        match get "@context" value with
        | Some c ->
          if not o.mode11 then err "invalid term definition" "@context in 1.0";
          (try ignore (process_ctx o !active c ~base_url ~remote ~override:true ~validate:false ())
           with Jsonld (_, m) -> err "invalid scoped context" "%s: %s" term m);
          Some c
        | None -> None
      in
      let lang =
        if has "@type" value then None
        else match get "@language" value with Some Null -> Some None | Some (Str l) -> Some (Some (String.lowercase_ascii l)) | Some _ -> err "invalid language mapping" "%s" term | None -> None
      in
      let dir =
        if has "@type" value then None
        else match get "@direction" value with Some Null -> Some None | Some (Str ("ltr" | "rtl" as d)) -> Some (Some d) | Some _ -> err "invalid base direction" "%s" term | None -> None
      in
      let nest =
        match get "@nest" value with
        | Some (Str n) -> if not o.mode11 then err "invalid term definition" "@nest"; if is_keyword n && n <> "@nest" then err "invalid @nest value" "%s" n; Some n
        | Some _ -> err "invalid @nest value" "%s" term
        | None -> None
      in
      let prefix =
        match get "@prefix" value with
        | Some (Bool b) ->
          if (not o.mode11) || String.contains term ':' || String.contains term '/' then err "invalid term definition" "@prefix of %s" term;
          if b && (match iri with Some x -> is_keyword x | None -> false) then err "invalid term definition" "@prefix of %s" term;
          b
        | Some _ -> err "invalid @prefix value" "%s" term
        | None -> prefix
      in
      (match value with
       | Obj m ->
         List.iter (fun (k, _) -> if not (List.mem k [ "@id"; "@reverse"; "@container"; "@context"; "@direction"; "@index"; "@language"; "@nest"; "@prefix"; "@protected"; "@type" ]) then err "invalid term definition" "%s: %s" term k) m
       | _ -> ());
      let d = { iri; reverse; typ; lang; dir; container; index; context; prefix; protected; nest; base_url } in
      let d =
        match previous with
        | Some p when p.protected && not override ->
          if { p with protected = false } <> { d with protected = false } then err "protected term redefinition" "%s" term;
          p
        | _ -> d
      in
      Hashtbl.replace defined term true;
      { !active with terms = SM.add term d !active.terms }
    end
    with Ignored -> active

and expand_iri ?local ?defined ?ar ?(base_url = None) ?(remote = []) o (active : ctx) value ~vocab ~doc : string option =
  if is_keyword value then Some value
  else if keyword_like value then None
  else begin
    let active =
      match local, defined, ar with
      | Some l, Some d, Some r when has value l && Hashtbl.find_opt d value <> Some true ->
        r := create_def o !r l value d ~base_url ~protected:false ~override:false ~remote ~validate:true; !r
      | _ -> active
    in
    match (if vocab then SM.find_opt value active.terms else None) with
    | Some d -> d.iri
    | None -> (
      match if String.length value > 1 then String.index_from_opt value 1 ':' else None with
      | Some k ->
        let pre = String.sub value 0 k and suf = String.sub value (k + 1) (String.length value - k - 1) in
        if pre = "_" || (String.length suf >= 2 && String.sub suf 0 2 = "//") then Some value
        else begin
          let active =
            match local, defined, ar with
            | Some l, Some d, Some r when has pre l && Hashtbl.find_opt d pre <> Some true ->
              r := create_def o !r l pre d ~base_url ~protected:false ~override:false ~remote ~validate:true; !r
            | _ -> active
          in
          match SM.find_opt pre active.terms with
          | Some { iri = Some p; prefix = true; _ } -> Some (p ^ suf)
          | _ -> if is_abs value then Some value else rel active value ~vocab ~doc
        end
      | _ -> rel active value ~vocab ~doc)
  end

and rel active value ~vocab ~doc =
  if vocab && active.vocab <> None then Some (Option.get active.vocab ^ value)
  else if doc then Some (match active.base with Some b -> Rdf_term.resolve ~base:b value | None -> value)
  else Some value

let term_def (active : ctx) p = match p with Some p -> SM.find_opt p active.terms | None -> None
let container active p = match term_def active p with Some d -> d.container | None -> []

let add_values m k vs = let old = match List.assoc_opt k m with Some (Arr l) -> l | Some v -> [ v ] | None -> [] in (k, Arr (old @ vs)) :: List.remove_assoc k m

let is_value o = has "@value" o
let is_list o = has "@list" o
let is_graph o = match o with Obj m -> List.mem_assoc "@graph" m && List.for_all (fun (k, _) -> List.mem k [ "@graph"; "@id"; "@index"; "@context" ]) m | _ -> false

let expand_value o (active : ctx) prop (v : json) =
  let d = term_def active prop in
  match d with
  | Some { typ = Some "@id"; _ } when (match v with Str _ -> true | _ -> false) ->
    let s = match v with Str s -> s | _ -> "" in Obj [ "@id", (match expand_iri o active s ~vocab:false ~doc:true with Some x -> Str x | None -> Null) ]
  | Some { typ = Some "@vocab"; _ } when (match v with Str _ -> true | _ -> false) ->
    let s = match v with Str s -> s | _ -> "" in Obj [ "@id", (match expand_iri o active s ~vocab:true ~doc:true with Some x -> Str x | None -> Null) ]
  | _ ->
    let r = [ "@value", v ] in
    match d with
    | Some { typ = Some t; _ } when t <> "@id" && t <> "@vocab" && t <> "@none" -> Obj (r @ [ "@type", Str t ])
    | _ ->
      (match v with
       | Str _ ->
         let lang = match d with Some { lang = Some l; _ } -> l | _ -> active.lang in
         let dir = match d with Some { dir = Some x; _ } -> x | _ -> active.dir in
         Obj (r @ (match lang with Some l -> [ "@language", Str l ] | None -> []) @ match dir with Some x -> [ "@direction", Str x ] | None -> [])
       | _ -> Obj r)

let rec expand o (active : ctx) (prop : string option) (el : json) ~base_url ~from_map : json =
  match el with
  | Null -> Null
  | Str _ | Num _ | Bool _ ->
    if prop = None || prop = Some "@graph" then Null
    else
      let active = match term_def active prop with Some { context = Some c; base_url = bu; _ } -> process_ctx o active c ~base_url:bu ~remote:[] ~override:true () | _ -> active in
      expand_value o active prop el
  | Arr l ->
    let list_container = List.mem "@list" (container active prop) in
    Arr
      (List.concat_map
         (fun item ->
           match expand o active prop item ~base_url ~from_map with
           | Arr l when list_container -> [ Obj [ "@list", Arr l ] ]
           | Arr l -> l
           | Null -> []
           | e -> [ e ])
         l)
  | Obj m ->
    let scoped = match term_def active prop with Some { context = Some c; base_url = bu; _ } -> Some (c, bu) | _ -> None in
    let expands_to k t = expand_iri o active k ~vocab:true ~doc:false = Some t in
    let active =
      match active.previous with
      | Some prev
        when (not from_map) && (not (List.exists (fun (k, _) -> expands_to k "@value") m)) && not (match m with [ (k, _) ] -> expands_to k "@id" | _ -> false) ->
        prev
      | _ -> active
    in
    let active = match scoped with Some (c, bu) -> process_ctx o active c ~base_url:bu ~remote:[] ~override:true () | None -> active in
    let active = match List.assoc_opt "@context" m with Some c -> process_ctx o active c ~base_url ~remote:[] () | None -> active in
    let type_scoped = active in
    let type_keys = List.sort compare (List.filter_map (fun (k, _) -> if expand_iri o active k ~vocab:true ~doc:false = Some "@type" then Some k else None) m) in
    let active =
      List.fold_left
        (fun act k ->
          let terms = List.sort compare (List.filter_map (function Str s -> Some s | _ -> None) (arr (List.assoc k m))) in
          List.fold_left
            (fun act t -> match SM.find_opt t type_scoped.terms with Some { context = Some c; base_url = bu; _ } -> process_ctx o act c ~base_url:bu ~remote:[] ~propagate:false () | _ -> act)
            act terms)
        active type_keys
    in
    let input_type =
      match type_keys with
      | [] -> None
      | ks -> (
        match List.rev (List.filter_map (function Str s -> Some s | _ -> None) (arr (List.assoc (List.nth ks (List.length ks - 1)) m))) with
        | t :: _ -> expand_iri o active t ~vocab:true ~doc:false
        | [] -> None)
    in
    let result = ref [] and nests = ref [] in
    let entries (m : (string * json) list) =
      List.iter
        (fun (key, value) ->
          if key = "@context" then ()
          else
            match expand_iri o active key ~vocab:true ~doc:false with
            | None -> ()
            | Some ep when not (is_keyword ep || String.contains ep ':') -> ()
            | Some ep when is_keyword ep ->
              if prop = Some "@reverse" then err "invalid reverse property map" "%s in @reverse" ep;
              if List.mem_assoc ep !result && ep <> "@included" && ep <> "@type" then err "colliding keywords" "%s" ep;
              let ev =
                match ep with
                | "@id" -> (match value with Str s -> (match expand_iri o active s ~vocab:false ~doc:true with Some x -> Str x | None -> Null) | _ -> err "invalid @id value" "@id")
                | "@type" ->
                  let one = function Str s -> (match expand_iri o type_scoped s ~vocab:true ~doc:true with Some x -> Str x | None -> Null) | _ -> err "invalid type value" "@type" in
                  let v = match value with Arr l -> Arr (List.map one l) | v -> one v in
                  (match List.assoc_opt "@type" !result with Some old -> Arr (arr old @ arr v) | None -> v)
                | "@graph" -> Arr (arr (expand o active (Some "@graph") value ~base_url ~from_map:false))
                | "@included" ->
                  if not o.mode11 then Null
                  else begin
                    List.iter
                      (function
                        | Obj im when not (List.exists (fun (k, _) -> let e = expand_iri o active k ~vocab:true ~doc:false in e = Some "@value" || e = Some "@list") im) -> ()
                        | _ -> err "invalid @included value" "@included")
                      (arr value);
                    let e = arr (expand o active None value ~base_url ~from_map:false) in
                    List.iter (fun x -> if is_value x || is_list x || (match x with Obj _ -> false | _ -> true) then err "invalid @included value" "@included") e;
                    Arr ((match List.assoc_opt "@included" !result with Some old -> arr old | None -> []) @ e)
                  end
                | "@value" ->
                  if input_type = Some "@json" then value
                  else (match value with Obj _ | Arr _ -> err "invalid value object value" "@value" | v -> v)
                | "@language" -> (match value with Str s -> Str (String.lowercase_ascii s) | _ -> err "invalid language-tagged string" "@language")
                | "@direction" -> (match value with Str ("ltr" | "rtl") -> value | _ -> err "invalid base direction" "@direction")
                | "@index" -> (match value with Str _ -> value | _ -> err "invalid @index value" "@index")
                | "@list" ->
                  if prop = None || prop = Some "@graph" then Null
                  else Arr (arr (expand o active prop value ~base_url ~from_map:false))
                | "@set" -> expand o active prop value ~base_url ~from_map:false
                | "@reverse" -> (
                  match value with
                  | Obj _ ->
                    (match expand o active (Some "@reverse") value ~base_url ~from_map:false with
                     | Obj em ->
                       (match List.assoc_opt "@reverse" em with
                        | Some (Obj rm) -> List.iter (fun (p, vs) -> result := add_values !result p (arr vs)) rm
                        | _ -> ());
                       let others = List.filter (fun (k, _) -> k <> "@reverse") em in
                       if others = [] then Null
                       else begin
                         let rev = match List.assoc_opt "@reverse" !result with Some (Obj r) -> r | _ -> [] in
                         let rev =
                           List.fold_left
                             (fun r (p, vs) ->
                               List.iter (fun x -> if is_value x || is_list x then err "invalid reverse property value" "%s" p) (arr vs);
                               add_values r p (arr vs))
                             rev others
                         in
                         result := List.remove_assoc "@reverse" !result;
                         Obj rev
                       end
                     | _ -> Null)
                  | _ -> err "invalid @reverse value" "@reverse")
                | "@nest" -> nests := (key, value) :: !nests; Null
                | _ -> Null
              in
              if ev <> Null || ep = "@value" then result := (ep, ev) :: List.remove_assoc ep !result
              else if ep = "@type" || ep = "@graph" then result := (ep, ev) :: List.remove_assoc ep !result
            | Some ep ->
              let d = SM.find_opt key active.terms in
              let cont = match d with Some d -> d.container | None -> [] in
              let ev =
                if (match d with Some { typ = Some "@json"; _ } -> true | _ -> false) then Obj [ "@value", value; "@type", Str "@json" ]
                else if List.mem "@language" cont && (match value with Obj _ -> true | _ -> false) then begin
                  let dir = match d with Some { dir = Some x; _ } -> x | _ -> active.dir in
                  let langs = List.sort compare (match value with Obj l -> l | _ -> []) in
                  Arr
                    (List.concat_map
                       (fun (lang, vs) ->
                         List.filter_map
                           (function
                             | Null -> None
                             | Str s ->
                               let none = expand_iri o active lang ~vocab:true ~doc:false = Some "@none" in
                               Some (Obj ([ "@value", Str s ] @ (if none then [] else [ "@language", Str (String.lowercase_ascii lang) ]) @ match dir with Some x -> [ "@direction", Str x ] | None -> []))
                             | _ -> err "invalid language map value" "%s" lang)
                           (arr vs))
                       langs)
                end
                else if List.exists (fun c -> List.mem c cont) [ "@index"; "@type"; "@id" ] && (match value with Obj _ -> true | _ -> false) then begin
                  let index_key = match d with Some { index = Some i; _ } -> i | _ -> "@index" in
                  let items = List.sort compare (match value with Obj l -> l | _ -> []) in
                  Arr
                    (List.concat_map
                       (fun (index, iv) ->
                         let map_ctx = if List.mem "@id" cont || List.mem "@type" cont then (match active.previous with Some p -> p | None -> active) else active in
                         let map_ctx =
                           if List.mem "@type" cont then
                             match SM.find_opt index map_ctx.terms with Some { context = Some c; base_url = bu; _ } -> process_ctx o map_ctx c ~base_url:bu ~remote:[] () | _ -> map_ctx
                           else map_ctx
                         in
                         let expanded_index = expand_iri o active index ~vocab:true ~doc:false in
                         let ivs = arr (expand o map_ctx (Some key) (match iv with Arr _ -> iv | v -> Arr [ v ]) ~base_url ~from_map:true) in
                         List.map
                           (fun item ->
                             let item = if List.mem "@graph" cont && not (is_graph item) then Obj [ "@graph", Arr [ item ] ] else item in
                             match item with
                             | Obj im ->
                               if List.mem "@index" cont && index_key <> "@index" && expanded_index <> Some "@none" then begin
                                 let reexp = expand_value o active (Some index_key) (Str index) in
                                 let ek = match expand_iri o active index_key ~vocab:true ~doc:false with Some x -> x | None -> index_key in
                                 if is_value item then err "invalid value object" "a property-valued index on a value";
                                 let old = match List.assoc_opt ek im with Some v -> arr v | None -> [] in
                                 Obj ((ek, Arr (reexp :: old)) :: List.remove_assoc ek im)
                               end
                               else if List.mem "@index" cont && not (List.mem_assoc "@index" im) && expanded_index <> Some "@none" then Obj (im @ [ "@index", Str index ])
                               else if List.mem "@id" cont && not (List.mem_assoc "@id" im) && expanded_index <> Some "@none" then
                                 Obj (im @ [ "@id", (match expand_iri o active index ~vocab:false ~doc:true with Some x -> Str x | None -> Null) ])
                               else if List.mem "@type" cont && expanded_index <> Some "@none" then
                                 let t = match expanded_index with Some x -> Str x | None -> Null in
                                 Obj (("@type", Arr (t :: (match List.assoc_opt "@type" im with Some v -> arr v | None -> []))) :: List.remove_assoc "@type" im)
                               else item
                             | _ -> item)
                           ivs)
                       items)
                end
                else expand o active (Some key) value ~base_url ~from_map:false
              in
              if ev <> Null then begin
                let ev = if List.mem "@list" cont && not (is_list ev) then Obj [ "@list", Arr (arr ev) ] else ev in
                let ev = if List.mem "@graph" cont && not (List.mem "@id" cont) && not (List.mem "@index" cont) then Arr (List.map (fun x -> Obj [ "@graph", Arr (arr x) ]) (arr ev)) else ev in
                match d with
                | Some { reverse = true; _ } ->
                  let rev = match List.assoc_opt "@reverse" !result with Some (Obj r) -> r | _ -> [] in
                  List.iter (fun x -> if is_value x || is_list x then err "invalid reverse property value" "%s" key) (arr ev);
                  result := ("@reverse", Obj (add_values rev ep (arr ev))) :: List.remove_assoc "@reverse" !result
                | _ -> result := add_values !result ep (arr ev)
              end)
        m
    in
    entries m;
    (* nested properties *)
    let rec do_nests () =
      match !nests with
      | [] -> ()
      | (k, nv) :: rest ->
        nests := rest;
        List.iter
          (function
            | Obj nm when not (List.exists (fun (k, _) -> expand_iri o active k ~vocab:true ~doc:false = Some "@value") nm) -> entries nm
            | _ -> err "invalid @nest value" "%s" k)
          (arr nv);
        do_nests ()
    in
    do_nests ();
    let r = List.rev !result in
    let keys = List.map fst r in
    let r =
      if List.mem "@value" keys then begin
        if not (List.for_all (fun k -> List.mem k [ "@direction"; "@index"; "@language"; "@type"; "@value" ]) keys) then err "invalid value object" "a value object's keys";
        if List.mem "@type" keys && (List.mem "@language" keys || List.mem "@direction" keys) then err "invalid value object" "@type with @language";
        let v = List.assoc "@value" r in
        let t = List.assoc_opt "@type" r in
        if t = Some (Str "@json") then Obj r
        else if v = Null then Null
        else if (match v with Str _ -> false | _ -> true) && List.mem "@language" keys then err "invalid language-tagged value" "@language on a value not a string"
        else if (match t with Some (Str x) -> not (is_abs x) || is_bnode x || String.exists (fun c -> Char.code c <= 0x20 || String.contains "<>\"{}|^`\\" c) x | Some _ -> true | None -> false) then err "invalid typed value" "@type"
        else Obj r
      end
      else if List.mem "@type" keys then Obj (List.map (fun (k, v) -> if k = "@type" then k, (match v with Arr _ -> v | Null -> Arr [] | v -> Arr [ v ]) else k, v) r)
      else if List.mem "@set" keys || List.mem "@list" keys then begin
        if not (List.for_all (fun k -> List.mem k [ "@set"; "@list"; "@index" ]) keys) || (List.mem "@set" keys && List.mem "@list" keys) then err "invalid set or list object" "@set or @list";
        match List.assoc_opt "@set" r with Some v -> v | None -> Obj r
      end
      else Obj r
    in
    let r = match r with Obj [ ("@language", _) ] -> Null | r -> r in
    if prop = None || prop = Some "@graph" then
      match r with
      | Obj [] -> Null
      | Obj m when List.mem_assoc "@value" m || List.mem_assoc "@list" m -> Null
      | Obj [ ("@id", _) ] -> Null
      | r -> r
    else r

(* ---- the node map (7.2) ---- *)

type nm_node = { id : string; mutable props : (string * json list) list }

let to_rdf (o : options) (expanded : json) ~(quad : quad -> unit) ~(boundary : unit -> unit) =
  let counter = ref 0 and ids = Hashtbl.create 16 in
  let gen = function
    | Some l -> (match Hashtbl.find_opt ids l with Some x -> x | None -> incr counter; let x = "_:#j" ^ string_of_int !counter in Hashtbl.replace ids l x; x)
    | None -> incr counter; "_:#j" ^ string_of_int !counter
  in
  let graphs : (string, (string, nm_node) Hashtbl.t * string list ref) Hashtbl.t = Hashtbl.create 4 in
  let graph g = match Hashtbl.find_opt graphs g with Some x -> x | None -> let x = (Hashtbl.create 64, ref []) in Hashtbl.replace graphs g x; x in
  let node g id =
    let h, order = graph g in
    match Hashtbl.find_opt h id with Some n -> n | None -> let n = { id; props = [] } in Hashtbl.replace h id n; order := id :: !order; n
  in
  let add_to n p v ~dedupe =
    let old = match List.assoc_opt p n.props with Some l -> l | None -> [] in
    if dedupe && List.mem v old then () else n.props <- (p, old @ [ v ]) :: List.remove_assoc p n.props
  in
  let rec gen_node (el : json) g (subject : [ `None | `Id of string | `Rev of string ]) (prop : string option) (lst : json list ref option) =
    match el with
    | Arr l -> List.iter (fun x -> gen_node x g subject prop lst) l
    | Obj m ->
      let m = match List.assoc_opt "@type" m with
        | Some t when not (List.mem_assoc "@value" m) -> ("@type", Arr (List.map (function Str s when is_bnode s -> Str (gen (Some s)) | x -> x) (arr t))) :: List.remove_assoc "@type" m
        | _ -> m
      in
      if List.mem_assoc "@value" m then begin
        match lst with
        | None -> (match subject, prop with `Id s, Some p -> add_to (node g s) p (Obj m) ~dedupe:true | _ -> ())
        | Some l -> l := !l @ [ Obj m ]
      end
      else if List.mem_assoc "@list" m then begin
        let r = ref [] in
        gen_node (List.assoc "@list" m) g subject prop (Some r);
        let lo = Obj [ "@list", Arr !r ] in
        match lst with
        | None -> (match subject, prop with `Id s, Some p -> add_to (node g s) p lo ~dedupe:false | _ -> ())
        | Some l -> l := !l @ [ lo ]
      end
      else begin
        let id = match List.assoc_opt "@id" m with Some (Str s) -> if is_bnode s then gen (Some s) else s | Some Null | None -> gen None | Some _ -> gen None in
        let n = node g id in
        (match subject, prop with
         | `Rev s, Some p -> add_to n p (Obj [ "@id", Str s ]) ~dedupe:true
         | `Id s, Some p -> (
           let r = Obj [ "@id", Str id ] in
           match lst with None -> add_to (node g s) p r ~dedupe:true | Some l -> l := !l @ [ r ])
         | _ -> (match lst with Some l -> l := !l @ [ Obj [ "@id", Str id ] ] | None -> ()));
        List.iter
          (fun (k, v) ->
            match k with
            | "@id" | "@index" | "@context" -> ()
            | "@type" -> List.iter (fun t -> add_to n "@type" t ~dedupe:true) (arr v)
            | "@reverse" -> (match v with Obj rm -> List.iter (fun (p, vs) -> List.iter (fun x -> gen_node x g (`Rev id) (Some p) None) (arr vs)) rm | _ -> ())
            | "@graph" -> gen_node v id `None None None
            | "@included" -> gen_node v g `None None None
            | p ->
              let p = if is_bnode p then gen (Some p) else p in
              if not (List.mem_assoc p n.props) then n.props <- (p, []) :: n.props;
              gen_node v g (`Id id) (Some p) None)
          (List.sort compare m)
      end
    | _ -> ()
  in
  (* the top-level nodes one at a time: each one's quads given, then a boundary (they share blank nodes only through
     their labels, kept in [ids] across) *)
  let top = match expanded with Arr l -> l | Null -> [] | v -> [ v ] in
  (* an IRI that IRIREF takes (none of its forbidden characters), or a blank node; anything else gives no triple *)
  let well_formed s = String.for_all (fun c -> not (Char.code c <= 0x20 || String.contains "<>\"{}|^`\\" c)) s in
  let term s = if is_bnode s then Some (Blank (String.sub s 2 (String.length s - 2))) else if is_abs s && well_formed s then Some (Iri s) else None in
  let canon_json v =
    let b = Buffer.create 64 in
    let rec go = function
      | Null -> Buffer.add_string b "null"
      | Bool x -> Buffer.add_string b (if x then "true" else "false")
      | Num n ->
        let f = float_of_string n in
        if Float.is_integer f && Float.abs f < 1e21 then Buffer.add_string b (Printf.sprintf "%.0f" f)
        else (let rec p k = let s = Printf.sprintf "%.*g" k f in if k >= 17 || float_of_string s = f then s else p (k + 1) in Buffer.add_string b (p 1))
      | Str s -> Rdf_util.add_json_compact b s
      | Arr l -> Buffer.add_char b '['; List.iteri (fun i x -> if i > 0 then Buffer.add_char b ','; go x) l; Buffer.add_char b ']'
      | Obj m ->
        Buffer.add_char b '{';
        List.iteri (fun i (k, x) -> if i > 0 then Buffer.add_char b ','; Rdf_util.add_json_compact b k; Buffer.add_char b ':'; go x) (List.sort compare m);
        Buffer.add_char b '}'
    in
    go v;
    Buffer.contents b
  in
  let lit (m : (string * json) list) : t option * quad list =
    let v = List.assoc "@value" m in
    let dt = match List.assoc_opt "@type" m with Some (Str t) -> Some t | _ -> None in
    let lang = match List.assoc_opt "@language" m with Some (Str l) -> Some l | _ -> None in
    let dir = match List.assoc_opt "@direction" m with Some (Str d) -> Some d | _ -> None in
    if (match dt with Some t -> not (is_abs t) && t <> "@json" | None -> false) then None, []
    else if dt = Some "@json" then Some (Literal { lex = canon_json v; dt = rdf ^ "JSON"; lang = "" }), []
    else
      match v with
      | Bool x -> Some (Literal { lex = (if x then "true" else "false"); dt = Option.value dt ~default:xsd_boolean; lang = "" }), []
      | Num n ->
        let f = float_of_string n in
        if Float.is_integer f && Float.abs f < 1e21 && dt <> Some xsd_double then
          Some (Literal { lex = (if f = 0. then "0" else Printf.sprintf "%.0f" f); dt = Option.value dt ~default:xsd_integer; lang = "" }), []
        else Some (Literal { lex = Rdf_kinds.float_text f; dt = Option.value dt ~default:xsd_double; lang = "" }), []
      | Str s -> (
        match dir, o.rdf_direction with
        | Some d, Some "i18n-datatype" ->
          Some (Literal { lex = s; dt = "https://www.w3.org/ns/i18n#" ^ Option.value lang ~default:"" ^ "_" ^ d; lang = "" }), []
        | Some d, Some "compound-literal" ->
          let n = let x = gen None in Blank (String.sub x 2 (String.length x - 2)) in
          let extra =
            [ { s = n; p = rdf ^ "value"; o = Literal { lex = s; dt = xsd_string; lang = "" }; g = None } ]
            @ (match lang with Some l -> [ { s = n; p = rdf ^ "language"; o = Literal { lex = l; dt = xsd_string; lang = "" }; g = None } ] | None -> [])
            @ [ { s = n; p = rdf ^ "direction"; o = Literal { lex = d; dt = xsd_string; lang = "" }; g = None } ]
          in
          Some n, extra
        | _ -> (
          match lang with
          | Some l ->
            let ok = String.length l > 0 && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-') l && l.[0] <> '-' in
            if ok then Some (Literal { lex = s; dt = lang_string; lang = l }), [] else None, []
          | None -> Some (Literal { lex = s; dt = Option.value dt ~default:xsd_string; lang = "" }), []))
      | _ -> None, []
  in
  let rec obj g (v : json) : t option * quad list =
    match v with
    | Obj m when List.mem_assoc "@value" m -> let t, extra = lit m in t, List.map (fun q -> { q with g }) extra
    | Obj m when List.mem_assoc "@list" m -> list_rdf g (arr (List.assoc "@list" m))
    | Obj m -> (match List.assoc_opt "@id" m with Some (Str s) -> term s, [] | _ -> None, [])
    | _ -> None, []
  and list_rdf g items =
    match items with
    | [] -> Some (Iri rdf_nil), []
    | _ ->
      let nodes = List.map (fun _ -> Blank (let x = gen None in String.sub x 2 (String.length x - 2))) items in
      let qs = ref [] in
      List.iteri
        (fun i item ->
          let n = List.nth nodes i in
          let t, extra = obj g item in
          qs := !qs @ extra;
          (match t with Some t -> qs := !qs @ [ { s = n; p = rdf_first; o = t; g } ] | None -> ());
          qs := !qs @ [ { s = n; p = rdf_rest; o = (if i = List.length items - 1 then Iri rdf_nil else List.nth nodes (i + 1)); g } ])
        items;
      Some (List.hd nodes), !qs
  in
  let flush_graphs () =
    let names = List.sort compare (Hashtbl.fold (fun k _ acc -> k :: acc) graphs []) in
    List.iter
      (fun gname ->
        let h, order = graph gname in
        let g = if gname = "@default" then Some None else Option.map Option.some (term gname) in
        match g with
        | None -> ()
        | Some g ->
          List.iter
            (fun id ->
              let n = Hashtbl.find h id in
              match term id with
              | None -> ()
              | Some s ->
                List.iter
                  (fun (p, vs) ->
                    if p = "@type" then
                      List.iter (function Str t -> (match term t with Some t -> quad { s; p = rdf_type; o = t; g } | None -> ()) | _ -> ()) vs
                    else if is_keyword p then ()
                    else if (is_bnode p && not o.generalized) || not ((is_abs p && well_formed p) || is_bnode p) then ()
                    else
                      List.iter
                        (fun v ->
                          let t, extra = obj g v in
                          List.iter quad extra;
                          match t with Some t -> quad { s; p = (if is_bnode p then p else p); o = t; g } | None -> ())
                        vs)
                  (List.sort compare n.props))
            (List.sort compare !order))
      names;
    Hashtbl.reset graphs
  in
  List.iter (fun el -> gen_node el "@default" `None None None; ignore (graph "@default"); flush_graphs (); boundary ()) top

(* parse a JSON-LD document from a source *)
let parse ?(base = "") ?(max_depth = 256) ?(opts = { loader = no_loader; mode11 = true; generalized = false; rdf_direction = None; expand_context = None })
    (s : S.t) ~(quad : quad -> unit) ~(boundary : unit -> unit) =
  let doc = parse_json ~max_depth s in
  let base_opt = if base = "" then None else Some base in
  try
    let active = initial ~base:base_opt ~v11:opts.mode11 in
    let active = match opts.expand_context with Some c -> process_ctx opts active (match get "@context" c with Some x -> x | None -> c) ~base_url:base_opt ~remote:[] () | None -> active in
    let e = expand opts active None doc ~base_url:base_opt ~from_map:false in
    let e = match e with Obj [ ("@graph", g) ] -> g | Null -> Arr [] | Arr _ -> e | v -> Arr [ v ] in
    to_rdf opts e ~quad ~boundary
  with Jsonld (code, m) -> raise (S.Error { line = 1; col = 1; msg = "JSON-LD: " ^ code ^ ": " ^ m })
