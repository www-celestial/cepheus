(* The SPARQL 1.1 Protocol (W3C Recommendation, 2013) over HTTP/1.1 (RFC 9112), on the server, when cluster.toml has a
   [sparql] section: each database at /DB/sparql, a query by GET (?query=) or POST (application/sparql-query, or a
   form's query=), an update by POST (application/sparql-update, or a form's update=), default-graph-uri,
   named-graph-uri, using-graph-uri and using-named-graph-uri as the protocol says, the answer's format by Accept.

   - Who: the token of the server (tokens.toml) in Authorization: Bearer cph_...; the same rights as over the wire. A
     database of [sparql] public is read without a token (its reads only). Rights before any output: a property the
     token may not read (its kind, a named graph it may not read) is no property of the dataset it sees, so a query
     learns nothing of it, not even that it exists; an update needs the right to write the whole database.
   - Limits: the server's question_timeout for each query or update (503 past it); max_rows solutions in any step of a
     query (503 past it, saying so); max_body bytes a request (413); rate requests a second a token (an address
     without one), else 429; at most max_connections at once, else 503; a request's head within 30 s and 64 KiB.
   - Over TLS (the server's [tls]) unless it listens on the loopback only. SERVICE: only to the endpoints of [sparql]
     service (by curl, a bounded time and size, no redirect); none by default. LOAD: off. *)

open Cepheus
open Cepheus_server
module Q = Cepheus_sparql.Sparql_query
module U = Cepheus_sparql.Sparql_update
module CS = Cepheus_sparql

type config = Config.sparql = {
  listen : string * int;
  public : string list;
  max_rows : int;
  max_body : int;
  rate : int;
  service : string list;
  max_connections : int;
}

type db = Sparql_hook.db = { name : string; view : unit -> Store.view; live : Engine.live }

let log fmt = Printf.ksprintf (fun s -> try prerr_endline ("cepheus: sparql: " ^ s) with Sys_error _ -> ()) fmt

(* ---- bytes of a connection: plain or TLS ---- *)

type io = { read : Bytes.t -> int -> int -> int; write : string -> unit; close : unit -> unit }

exception Bad_request of int * string

let fail code fmt = Printf.ksprintf (fun m -> raise (Bad_request (code, m))) fmt

(* a buffered reader over [io] *)
type reader = { io : io; buf : Bytes.t; mutable lo : int; mutable hi : int }

let fill r =
  if r.lo >= r.hi then begin
    r.lo <- 0;
    r.hi <- r.io.read r.buf 0 (Bytes.length r.buf)
  end;
  r.hi > r.lo

let max_head = 65536

(* the request's head: its lines up to the empty one *)
let read_head r =
  let b = Buffer.create 512 in
  let rec go () =
    if Buffer.length b > max_head then fail 431 "a request head of more than %d bytes" max_head;
    if not (fill r) then (if Buffer.length b = 0 then raise End_of_file else fail 400 "the request head is cut short")
    else begin
      let c = Bytes.get r.buf r.lo in
      r.lo <- r.lo + 1;
      Buffer.add_char b c;
      let n = Buffer.length b in
      if n >= 4 && Buffer.sub b (n - 4) 4 = "\r\n\r\n" then Buffer.sub b 0 (n - 4)
      else if n >= 2 && Buffer.sub b (n - 2) 2 = "\n\n" then Buffer.sub b 0 (n - 2)
      else go ()
    end
  in
  go ()

let read_body r n =
  let b = Bytes.create n in
  let got = ref 0 in
  while !got < n do
    if not (fill r) then fail 400 "the body is cut short";
    let k = min (n - !got) (r.hi - r.lo) in
    Bytes.blit r.buf r.lo b !got k;
    r.lo <- r.lo + k;
    got := !got + k
  done;
  Bytes.unsafe_to_string b

(* ---- URLs and forms ---- *)

let percent_decode ~plus s =
  let n = String.length s in
  let b = Buffer.create n in
  let hex c = match c with '0' .. '9' -> Char.code c - 48 | 'a' .. 'f' -> Char.code c - 87 | 'A' .. 'F' -> Char.code c - 55 | _ -> -1 in
  let i = ref 0 in
  while !i < n do
    (match s.[!i] with
     | '%' when !i + 2 < n && hex s.[!i + 1] >= 0 && hex s.[!i + 2] >= 0 -> Buffer.add_char b (Char.chr ((hex s.[!i + 1] * 16) + hex s.[!i + 2])); i := !i + 2
     | '+' when plus -> Buffer.add_char b ' '
     | c -> Buffer.add_char b c);
    incr i
  done;
  Buffer.contents b

let form s =
  List.filter_map
    (fun kv ->
      if kv = "" then None
      else
        match String.index_opt kv '=' with
        | Some k -> Some (percent_decode ~plus:true (String.sub kv 0 k), percent_decode ~plus:true (String.sub kv (k + 1) (String.length kv - k - 1)))
        | None -> Some (percent_decode ~plus:true kv, ""))
    (String.split_on_char '&' s)

(* ---- the answer's format, by Accept (RFC 9110, 12.5.1: the first listed that we write; q-values honoured) ---- *)

let accept_formats header =
  let items =
    List.filter_map
      (fun part ->
        match String.split_on_char ';' (String.trim part) with
        | [] -> None
        | mt :: params ->
          let q = List.fold_left (fun q p -> match String.split_on_char '=' (String.trim p) with [ "q"; v ] -> (match float_of_string_opt v with Some f -> f | None -> q) | _ -> q) 1.0 params in
          if q <= 0. then None else Some (String.lowercase_ascii (String.trim mt), q))
      (String.split_on_char ',' header)
  in
  List.map fst (List.stable_sort (fun (_, a) (_, b) -> compare b a) items)

let format_of_media = function
  | "application/sparql-results+json" | "application/json" -> Some "json"
  | "application/sparql-results+xml" | "application/xml" -> Some "xml"
  | "text/csv" -> Some "csv"
  | "text/tab-separated-values" -> Some "tsv"
  | "text/turtle" | "application/x-turtle" -> Some "ttl"
  | "application/n-triples" | "text/plain" -> Some "nt"
  | "application/rdf+xml" -> Some "rdfxml"
  | "application/ld+json" -> Some "jsonld"
  | "application/n-quads" -> Some "nq"
  | "application/trig" -> Some "trig"
  | _ -> None

let pick_format (a : CS.answer) accept =
  let wanted = List.filter_map format_of_media (accept_formats accept) in
  let fits f = match a with CS.Rows _ | CS.Bool _ -> List.mem f [ "json"; "xml"; "csv"; "tsv" ] | CS.Graph _ -> CS.rdf_syntax f <> None in
  match List.find_opt fits wanted with Some f -> f | None -> (match a with CS.Graph _ -> "ttl" | _ -> "json")

(* ---- responses ---- *)

let reason = function
  | 200 -> "OK" | 204 -> "No Content" | 400 -> "Bad Request" | 401 -> "Unauthorized" | 403 -> "Forbidden" | 404 -> "Not Found"
  | 405 -> "Method Not Allowed" | 411 -> "Length Required" | 413 -> "Content Too Large" | 415 -> "Unsupported Media Type"
  | 429 -> "Too Many Requests" | 431 -> "Request Header Fields Too Large" | 500 -> "Internal Server Error" | 503 -> "Service Unavailable"
  | _ -> "Error"

let respond io ?(headers = []) code ctype body =
  let b = Buffer.create (String.length body + 256) in
  Printf.bprintf b "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n" code (reason code) ctype (String.length body);
  List.iter (fun (k, v) -> Printf.bprintf b "%s: %s\r\n" k v) headers;
  Buffer.add_string b "\r\n";
  Buffer.add_string b body;
  io.write (Buffer.contents b)

(* a large answer: chunked (RFC 9112, 7.1), the pieces as the writer gives them *)
let respond_chunked io ctype (produce : (string -> unit) -> unit) =
  io.write (Printf.sprintf "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nTransfer-Encoding: chunked\r\n\r\n" ctype);
  produce (fun s -> if s <> "" then io.write (Printf.sprintf "%x\r\n%s\r\n" (String.length s) s));
  io.write "0\r\n\r\n"

let text_error io code m = respond io code "text/plain; charset=utf-8" (m ^ "\n")

(* ---- rate: a bucket of [rate] requests a second for each token (or address) ---- *)

type bucket = { mutable tokens : float; mutable at : float }

let buckets : (string, bucket) Hashtbl.t = Hashtbl.create 64
let bucket_lock = Mutex.create ()

let allowed rate who =
  rate <= 0
  || Mutex.protect bucket_lock (fun () ->
         let now = Unix.gettimeofday () in
         let b = match Hashtbl.find_opt buckets who with Some b -> b | None -> let b = { tokens = Float.of_int rate; at = now } in (if Hashtbl.length buckets > 100_000 then Hashtbl.reset buckets); Hashtbl.replace buckets who b; b in
         b.tokens <- Float.min (Float.of_int rate) (b.tokens +. ((now -. b.at) *. Float.of_int rate));
         b.at <- now;
         if b.tokens >= 1. then (b.tokens <- b.tokens -. 1.; true) else false)

(* ---- SERVICE: an allowed endpoint, asked by curl ---- *)

let service_call allowed_eps ~timeout ep text _vars =
  if not (List.mem ep allowed_eps) then Error (Printf.sprintf "SERVICE <%s> is not one of [sparql] service" ep)
  else begin
    let qf = Filename.temp_file "cepheus-service" ".rq" and out = Filename.temp_file "cepheus-service" ".srj" in
    (* Stdlib's channels, not Out_channel: the plugin calls only modules the command links (bin/sparql_plugin.ml) *)
    (let oc = open_out_bin qf in Fun.protect ~finally:(fun () -> close_out oc) (fun () -> output_string oc text));
    let argv =
      [| "curl"; "-sS"; "--fail"; "--proto"; "=https,http"; "--max-redirs"; "0"; "--max-time"; string_of_int (max 1 (int_of_float timeout));
         "--max-filesize"; "67108864"; "-H"; "Accept: application/sparql-results+json"; "--data-urlencode"; "query@" ^ qf; "-o"; out; ep |]
    in
    let r =
      match Unix.create_process "curl" argv Unix.stdin Unix.stdout Unix.stderr with
      | pid -> (
        match Unix.waitpid [] pid with
        | _, Unix.WEXITED 0 -> (
          try
            match Cepheus_sparql.Sparql_results.read_json (In_channel.with_open_bin out In_channel.input_all) with
            | Cepheus_sparql.Sparql_results.Rows_of r -> Ok (r.vars, r.rows)
            | Cepheus_sparql.Sparql_results.Bool_of _ -> Error "the endpoint gave a boolean"
          with e -> Error ("the endpoint's answer: " ^ Printexc.to_string e))
        | _ -> Error (Printf.sprintf "SERVICE <%s> failed" ep))
      | exception Unix.Unix_error (e, _, _) -> Error ("curl: " ^ Unix.error_message e)
    in
    (try Sys.remove qf; Sys.remove out with Sys_error _ -> ());
    r
  end

(* ---- a database as the update's backend: its writes through its writer, as any group ---- *)

let backend (d : db) ~why_suffix : Cepheus_rdf.backend =
  let write ~why ops = Engine.write d.live ops 0 (why ^ why_suffix) in
  let rec declare props =
    match Resolve.declare (d.view ()) props with
    | Error m -> Error (Engine.Invalid m)
    | Ok (ids, []) -> Ok ids
    | Ok (ids, ops) -> (
      match write ~why:"cepheus: declare" ops with Ok _ -> Ok ids | Error (Engine.Conflict _) -> declare props | Error e -> Error e)
  in
  { view = d.view; write; declare; define = (fun _ -> Error (Engine.Invalid "rules are not defined over SPARQL")) }

(* ---- one request ---- *)

type ctx = {
  cfg : config;
  dbs : unit -> db list;  (* the server's databases now (some are added and dropped while it runs) *)
  tokens : unit -> Tokens.t;
  timeout : float;
  peer : string;
  reads : unit -> string option;  (* Some why: no read served here (a Raft member that does not lead) *)
  gone : unit -> bool;  (* the connection is closed by its peer: a query stops *)
  writes : unit -> string option;  (* Some why: no write taken here (a replica) *)
}

let header headers k = List.assoc_opt k headers

let handle ctx io (meth, target, headers, body) =
  let path, qs = match String.index_opt target '?' with Some k -> String.sub target 0 k, String.sub target (k + 1) (String.length target - k - 1) | None -> target, "" in
  let db_name =
    match String.split_on_char '/' path with
    | [ ""; db; "sparql" ] -> db
    | _ -> fail 404 "no endpoint here: a database's is /DB/sparql"
  in
  let d = match List.find_opt (fun (d : db) -> d.name = db_name) (ctx.dbs ()) with Some d -> d | None -> fail 404 "no database %s on this server" db_name in
  (* the parameters: the URL's, and a form's *)
  let ctype = match header headers "content-type" with Some c -> String.lowercase_ascii (String.trim (List.hd (String.split_on_char ';' c))) | None -> "" in
  let params = form qs @ if meth = "POST" && ctype = "application/x-www-form-urlencoded" then form body else [] in
  let all k = List.filter_map (fun (k', v) -> if k' = k then Some v else None) params in
  let one k = match all k with [ v ] -> Some v | [] -> None | _ -> fail 400 "%s given twice" k in
  let query, update =
    match meth, ctype with
    | "GET", _ -> (if one "update" <> None then fail 400 "an update is sent by POST"); one "query", None
    | "POST", "application/sparql-query" -> Some body, None
    | "POST", "application/sparql-update" -> None, Some body
    | "POST", "application/x-www-form-urlencoded" -> one "query", one "update"
    | "POST", _ -> fail 415 "a POST's body is application/sparql-query, application/sparql-update or a form"
    | _ -> fail 405 "GET or POST"
  in
  (* who *)
  let token =
    match header headers "authorization" with
    | Some a when String.length a > 7 && String.lowercase_ascii (String.sub a 0 7) = "bearer " -> (
      match Tokens.check (ctx.tokens ()) (String.trim (String.sub a 7 (String.length a - 7))) with
      | Some t -> Some t
      | None -> fail 401 "this token is not known")
    | Some _ -> fail 401 "Authorization: Bearer cph_... expected"
    | None -> None
  in
  let who = match token with Some t -> "token " ^ t.name | None -> "address " ^ ctx.peer in
  if not (allowed ctx.cfg.rate who) then raise (Bad_request (429, Printf.sprintf "more than %d requests a second" ctx.cfg.rate));
  let right =
    match token with
    | Some t -> (match Tokens.right t d.name with Some r -> Some r | None -> fail 403 "this token may not read %s" d.name)
    | None -> if List.mem d.name ctx.cfg.public then None else raise (Bad_request (401, "a token is needed (Authorization: Bearer cph_...)"))
  in
  (match ctx.reads () with Some m -> raise (Bad_request (503, m)) | None -> ());
  match query, update with
  | Some _, Some _ -> fail 400 "a query or an update, not both"
  | None, None -> fail 400 "no query and no update"
  | Some text, None -> (
    let v = d.view () in
    let may_read_prop = match right with Some (Tokens.Kinds _ as r) -> Some (fun p -> Core.reads_prop v r p) | _ -> None in
    let may_read_graph g = match right with Some r -> Tokens.reads_graph r g | None -> true in
    let opts =
      { Q.default_options with
        timeout = (if ctx.timeout > 0. then Some ctx.timeout else None);
        limits = { Q.default_options.limits with max_rows = ctx.cfg.max_rows };
        default_graphs = (match all "default-graph-uri" with [] -> None | l -> Some l);
        named_graphs = (match all "named-graph-uri" with [] -> None | l -> Some l);
        may_read_graph; may_read_prop; gone = ctx.gone;
        service = (if ctx.cfg.service = [] then None else Some (service_call ctx.cfg.service ~timeout:(if ctx.timeout > 0. then ctx.timeout else 30.))) }
    in
    match Q.run ~opts v text with
    | Ok a ->
      let f = pick_format a (Option.value (header headers "accept") ~default:"") in
      respond_chunked io (CS.media_type f) (fun out -> CS.write a f out)
    | Error (Q.Syntax _ as e) -> text_error io 400 (Q.error_message e)
    | Error (Q.Refused m) -> text_error io 400 m
    | Error Q.Timeout -> text_error io 503 (Printf.sprintf "the query passed its %g seconds (question_timeout)" ctx.timeout)
    | Error (Q.Limit m) -> text_error io 503 ("a limit: " ^ m)
    | Error Q.Cancelled -> ()
    | Error (Q.Failed m) -> log "%s: %s" d.name m; text_error io 500 "the query failed (the server's log says why)")
  | None, Some text -> (
    (match right with Some Tokens.Write -> () | _ -> fail 403 "an update needs the right to write the whole of %s" d.name);
    (match ctx.writes () with Some m -> raise (Bad_request (503, m)) | None -> ());
    let opts =
      { U.default_options with
        timeout = (if ctx.timeout > 0. then Some ctx.timeout else None);
        why = "sparql update";
        using = (match all "using-graph-uri" with [] -> None | l -> Some l);
        using_named = (match all "using-named-graph-uri" with [] -> None | l -> Some l) }
    in
    match U.run ~opts (backend d ~why_suffix:(match token with Some t -> " (" ^ t.name ^ ")" | None -> "")) text with
    | Ok s ->
      respond io 200 "application/json"
        (Printf.sprintf "{\"group\":%s,\"added\":%d,\"removed\":%d}\n" (match s.group with Some g -> string_of_int g | None -> "null") s.added s.removed)
    | Error (U.Syntax _ as e) -> text_error io 400 (U.error_message e)
    | Error U.Timeout -> text_error io 503 "the update passed its time (question_timeout)"
    | Error e -> text_error io 400 (U.error_message e))

(* ---- a connection: requests one after another (keep-alive), each within its limits ---- *)

let max_requests = 10_000

let connection ctx io =
  let r = { io; buf = Bytes.create 65536; lo = 0; hi = 0 } in
  let rec loop n =
    if n < max_requests then
      match read_head r with
      | exception End_of_file -> ()
      | head -> (
        let lines = List.map (fun l -> if String.length l > 0 && l.[String.length l - 1] = '\r' then String.sub l 0 (String.length l - 1) else l) (String.split_on_char '\n' head) in
        let continue =
          try
            let meth, target, version =
              match String.split_on_char ' ' (List.hd lines) with
              | [ m; t; v ] when String.length v >= 8 && String.sub v 0 7 = "HTTP/1." -> m, t, v
              | _ -> fail 400 "not an HTTP/1.1 request line"
            in
            let headers =
              List.filter_map
                (fun l -> match String.index_opt l ':' with Some k -> Some (String.lowercase_ascii (String.trim (String.sub l 0 k)), String.trim (String.sub l (k + 1) (String.length l - k - 1))) | None -> None)
                (List.tl lines)
            in
            if header headers "transfer-encoding" <> None then fail 411 "a body with Content-Length, not chunked";
            let len = match header headers "content-length" with Some s -> (match int_of_string_opt s with Some n when n >= 0 -> n | _ -> fail 400 "a bad Content-Length") | None -> 0 in
            if len > ctx.cfg.max_body then fail 413 "a body of more than %d bytes (max_body)" ctx.cfg.max_body;
            let body = read_body r len in
            handle ctx io (meth, target, headers, body);
            let close = match header headers "connection" with Some c -> String.lowercase_ascii c = "close" | None -> version = "HTTP/1.0" in
            not close
          with
          | Bad_request (code, m) ->
            text_error io code m;
            (* after a refused body, the stream may be out of step: the connection ends *)
            code = 401 || code = 403 || code = 404 || code = 429
        in
        if continue then loop (n + 1))
  in
  (try loop 0 with Unix.Unix_error _ | Sys_error _ | Failure _ | End_of_file -> ());
  io.close ()

(* ---- the listener ---- *)

type t = { sock : Unix.file_descr; thread : Thread.t; stop : bool Atomic.t }

let loopback = Sparql_hook.loopback

let start (cfg : config) ~tls ~dbs ~tokens ~timeout ~reads ~writes =
  let host, port = cfg.listen in
  let addr = (Unix.getaddrinfo host (string_of_int port) [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ] |> List.hd).ai_addr in
  let sock = Unix.socket ~cloexec:true (Unix.domain_of_sockaddr addr) Unix.SOCK_STREAM 0 in
  Unix.setsockopt sock Unix.SO_REUSEADDR true;
  Unix.bind sock addr;
  Unix.listen sock 128;
  let stop = Atomic.make false and open_ = Atomic.make 0 in
  let accept () =
    while not (Atomic.get stop) do
      match Unix.accept ~cloexec:true sock with
      | fd, peer ->
        let peer = match peer with Unix.ADDR_INET (a, _) -> Unix.string_of_inet_addr a | _ -> "local" in
        Unix.setsockopt_float fd Unix.SO_RCVTIMEO 30.;
        Unix.setsockopt_float fd Unix.SO_SNDTIMEO 30.;
        (try Unix.setsockopt fd Unix.TCP_NODELAY true with Unix.Unix_error _ -> ());
        if Atomic.fetch_and_add open_ 1 >= cfg.max_connections then begin
          Atomic.decr open_;
          (try ignore (Unix.write_substring fd "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" 0 74) with Unix.Unix_error _ -> ());
          (try Unix.close fd with Unix.Unix_error _ -> ())
        end
        else
          ignore
            (Thread.create
               (fun () ->
                 let closed = ref false in
                 let close_fd () = if not !closed then (closed := true; try Unix.close fd with Unix.Unix_error _ -> ()) in
                 (try
                    let io =
                      match tls with
                      | Some ctx when not (loopback host) -> (
                        match Tls.handshake ctx fd ~server:true ~host:"" with
                        | Ok t ->
                          { read = (fun b o n -> Tls.read t b o n); write = (fun s -> Tls.write t (Bytes.unsafe_of_string s) 0 (String.length s));
                            close = (fun () -> Tls.close t; close_fd ()) }
                        | Error m -> failwith m)
                      | _ ->
                        { read = (fun b o n -> Unix.read fd b o n);
                          write = (fun s -> let b = Bytes.unsafe_of_string s in let rec go o = if o < Bytes.length b then go (o + Unix.write fd b o (Bytes.length b - o)) in go 0);
                          close = close_fd }
                    in
                    connection { cfg; dbs; tokens; timeout; peer; reads; writes; gone = (fun () -> Fdpass.peer_closed fd) } io
                  with _ -> ());
                 close_fd ();
                 Atomic.decr open_)
               ())
      | exception Unix.Unix_error ((Unix.EINTR | Unix.ECONNABORTED), _, _) -> ()
      | exception Unix.Unix_error ((Unix.EMFILE | Unix.ENFILE | Unix.ENOBUFS | Unix.ENOMEM), _, _) -> Thread.delay 0.1
      | exception Unix.Unix_error _ -> Atomic.set stop true
    done
  in
  { sock; thread = Thread.create accept (); stop }

let stop t =
  Atomic.set t.stop true;
  (try Unix.shutdown t.sock Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ());
  Thread.join t.thread;
  try Unix.close t.sock with Unix.Unix_error _ -> ()

(* the server's place for the endpoint, filled as this plugin loads *)
let () = Sparql_hook.start := Some (fun cfg ~tls ~dbs ~tokens ~timeout ~reads ~writes -> let t = start cfg ~tls ~dbs ~tokens ~timeout ~reads ~writes in { Sparql_hook.stop = (fun () -> stop t) })
