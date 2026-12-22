(* A client of the protocol, in OCaml: for the tests, the benchmarks and the `cepheus` command (the Cesia client of
   step 4 speaks the same protocol). One connection; requests may be pipelined ([send] then [recv]); replies are
   matched by id. Writes are numbered in the connection's session: when the connection breaks, [write] connects
   again with the same session and sends the write again with the same serial, so it is applied once (G14).

   Local reads: a database opened over the Unix socket (the server's machine) is followed in this process (a second
   connection, Follow, applied by a domain of its own: Follower), and [get] and [find] read it here, linearizably
   (Follow); over TCP, or when following fails, they ask the server. The program's code is the same. *)

open Cepheus
module Top = Question.Top

type address = Unix_socket of string | Tcp of string * int

type t = {
  mutable address : address;  (* a Raft cluster's follower sends it to its leader (not_leader) *)
  token : string;
  program : string;
  mutable fd : Unix.file_descr option;
  mutable tls : Tls.t option;
  ca : string option;  (* the cluster's CA: TCP needs it *)
  cluster : string option;  (* the cluster id the server must have *)
  mutable inb : Bytes.t;
  mutable have : int;
  mutable next_id : int;
  out : Buffer.t;
  body : Buffer.t;
  mutable session : int;
  mutable serial : int;  (* the last serial given *)
  waiting : (int, unit) Hashtbl.t;  (* serials sent, not yet answered *)
  early : (int, (int * int * Bytes.t) list) Hashtbl.t;  (* replies that came before they were asked for *)
  mutable welcome : Wire.reply option;
  mutable follows : (Unix.file_descr * (unit -> unit)) list;
      (* the follow streams of its databases, each a domain of its own, and its join *)
  mutable spoken : int;  (* the protocol's version this connection speaks: 6, or less with a server that speaks no more *)
  mutable members : address list;  (* a Raft cluster's servers, from Welcome: where to go when this one is gone *)
  mutable addresses : address list;
      (* where to look for the server that takes writes: the program's addresses, then those the servers name (their
         peers, Wire.place), as etcd's client syncs its endpoints from the members *)
  mutable seek_writes : bool;
      (* the connection follows the server that takes writes (libpq's target_session_attrs=read-write): given several
         addresses, or one whose server is no replica and that can reach the others (TCP, or a CA); false for one
         address of a replica (reads there) *)
  mutable role : int;  (* the server's, from its Welcome (Wire.r_writes when it does not say) *)
  mutable writes_to : address option;  (* where it says writes go *)
  mutable follower : bool;
      (* its reads at any member of a Raft cluster (connect ~read:Follower; Wire's Reads, sent after each Welcome of
         a server of protocol 14) *)
}

(* where a connection's reads are served in a Raft cluster: at the leader (under its lease), or at any member, each
   read waiting there for an index the leader confirms (ReadIndex, Ongaro's thesis 6.4): it sees every write
   committed before it began *)
type read = Leader | Follower

(* a question with Not, Or, In, Prefix, Sort, Limit or After, on a connection to a server of protocol 1 *)
let older = "this server speaks protocol 1: Not, Or, In, Prefix, Sort, Limit and After need a server of protocol 2"

(* a question the server refuses before it decodes it (Wire.max_patterns): refused here, before it is sent *)
let too_many_patterns (q : Query.t) =
  Printf.sprintf "a question has at most %d patterns, not %d: ask several, or name a part with a rule" Wire.max_patterns (List.length q.where)

(* a file, on a connection to a server of protocol 1 or 2 *)
let no_files = "this server speaks protocol 2 or older: files need a server of protocol 3"

(* an Incr, on a connection to a server of protocol 3 or older: refused here, never sent (such a server closes the
   connection on an operation it does not know) *)
let no_incr = "this server speaks protocol 3 or older: Incr needs a server of protocol 4"

(* Trunc, or an aggregate of a report (Avg, Count of a variable, Values, Quantile, Variance, Stddev), on a connection
   to a server of protocol 8 or older: refused here, never sent (such a server refuses the request whole) *)
let no_report spoken =
  Printf.sprintf "this server speaks protocol %d: Trunc, Avg, Count(x), Values, Quantile, Variance and Stddev need a server of protocol 9" spoken

(* windows (Running, Rank, Prev) and Each on a connection to a server of protocol 9 or older: refused here, never
   sent (such a server cannot read the select) *)
let no_match spoken = Printf.sprintf "this server speaks protocol %d: Match and searchable properties need a server of protocol 11" spoken

let no_formula spoken = Printf.sprintf "this server speaks protocol %d: Bind and Test need a server of protocol 16" spoken
let no_window spoken = Printf.sprintf "this server speaks protocol %d: Running, Rank, Prev and Each need a server of protocol 10" spoken

let has_incr ops = List.exists (function Resolve.Incr _ -> true | _ -> false) ops

(* a Delete, or a link that names a kind (the facts of cepheus/to and cepheus/delete), on a connection to a server of
   protocol 7 or older: refused here, never sent (such a server closes the connection on the operation, and knows no
   property 7 or 8) *)
let no_delete spoken = Printf.sprintf "this server speaks protocol %d: Delete and links that name a kind need a server of protocol 8" spoken

let needs_8 ops =
  List.exists
    (function
      | Resolve.Delete _ | Resolve.Erase _ -> true
      | Resolve.Add (_, p, _) | Resolve.Retract (_, p, _) | Resolve.Expect (_, p, _) -> p = Schema.p_to || p = Schema.p_delete
      | Resolve.Incr _ -> false)
    ops

(* an Erase, or the retention of a kind (the facts of cepheus/keep), on a connection to a server of protocol 11 or
   older: refused here, never sent (such a server closes the connection on the operation, and knows no property 12) *)
let no_erase spoken = Printf.sprintf "this server speaks protocol %d: Erase and the retention of a kind (keep) need a server of protocol 12" spoken

(* the links that name a thing of another database (cepheus/outside), declared against a server of protocol 14 or
   older: refused here, never sent (such a server knows no property 15) *)
let no_outside spoken = Printf.sprintf "this server speaks protocol %d: links to another database (outside) need a server of protocol 15" spoken

(* a property filled from another one (Migrate.Into) at a server of protocol 15 or older: refused here, never sent. Such
   a server retracts the converted values of a thing whose source is written, the filler's own emptying of the source
   included: both properties would end empty *)
let no_migrate_from spoken = Printf.sprintf "this server speaks protocol %d: Migrate(..., from = ...) needs a server of protocol 16" spoken

let fills_from = function Migrate.Into _ -> true | _ -> false

(* a question about cepheus/outside to a server of protocol 14 or older, which knows no property 15 and refuses it:
   its answer is no row, without asking (the schema read at a server, Migrate.read_schema) *)
let unknown_there spoken (q : Query.t) = spoken < 15 && List.exists (fun (a : Query.pattern) -> a.p = Schema.p_outside) q.where

let needs_12 ops =
  List.exists
    (function
      | Resolve.Erase _ -> true
      | Resolve.Add (_, p, _) | Resolve.Retract (_, p, _) | Resolve.Expect (_, p, _) -> p = Schema.p_keep
      | Resolve.Delete _ | Resolve.Incr _ -> false)
    ops

(* a watch with Sort and Limit, on a connection to a server of protocol 4 or older: refused here, never sent (such a
   server refuses the watch's order) *)
let no_sorted_watch spoken = Printf.sprintf "this server speaks protocol %d: a watch with Sort and Limit needs a server of protocol 5" spoken

(* a question's time, on a connection to a server of protocol 5 or older: refused here, never sent (such a server
   closes the connection on the bytes after the question) *)
let no_timeout spoken = Printf.sprintf "this server speaks protocol %d: a question's timeout needs a server of protocol 6" spoken

(* Less and Optional, on a connection to a server of protocol 6 or older: refused here, never sent (such a server
   refuses an operator it does not know) *)
let no_less spoken = Printf.sprintf "this server speaks protocol %d: Less, LessOrEqual and Optional need a server of protocol 7" spoken

(* a question's time in seconds as the wire's milliseconds (0: none given), 1 ms to a week; an infinite, NaN or
   negative time is the program's mistake *)
let timeout_ms = function
  | None -> 0
  | Some t ->
    if Float.is_nan t || t <= 0. then invalid_arg (Printf.sprintf "a question's timeout is a number of seconds above 0, not %g" t);
    int_of_float (Float.ceil (Float.min (t *. 1000.) (float_of_int Wire.max_timeout)))

(* the stop of a question read in the program's own memory: its time, if it has one *)
let local_stop = function None -> None | Some t -> ignore (timeout_ms (Some t)); Some (Query.stop t)

exception Broken of string

(* a Raft cluster's refusal: Some address, the leader's, to ask instead (not_leader); None, no leader now
   (no_leader): asked again after a pause. [with_retry] follows both, within the retry budget *)
exception Moved of string option

let address_of_string s =
  if String.length s > 0 && (s.[0] = '/' || s.[0] = '.') then Unix_socket s
  else
    let h, p = Config.host_port "address" s in
    Tcp (h, p)

(* How long a connection's handshake may take (connect, TLS, Hello; Follow and its Start for a follow stream) before it
   is given up as broken, and tried again within the retry budget: a peer that takes the connection and never answers
   (a hung server, another program on the port) never holds a client for ever. Past the handshake, reads and writes
   wait as long as they must (a write's fsync, a long Find, an idle connection). *)
let handshake_timeout = ref 5.0

(* the socket's reads and writes (and connect, on Linux) give up after [t] seconds; 0: never *)
let set_timeouts fd t = Unix.setsockopt_float fd Unix.SO_RCVTIMEO t; Unix.setsockopt_float fd Unix.SO_SNDTIMEO t

let open_socket address =
  match address with
  | Unix_socket p ->
    Option.iter failwith (Config.long_socket p);
    let fd = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
    (try set_timeouts fd !handshake_timeout; Unix.connect fd (Unix.ADDR_UNIX p) with e -> Unix.close fd; raise e);
    fd
  | Tcp (h, p) -> Config.connect h p (fun fd -> Unix.setsockopt fd Unix.TCP_NODELAY true; set_timeouts fd !handshake_timeout)

let write_all = Fdpass.write_all

let fd c = match c.fd with Some fd -> fd | None -> raise (Broken "not connected")

(* the connection's bytes: TLS when it has it *)
let io_read c b o n = match c.tls with Some t -> Tls.read t b o n | None -> Unix.read (fd c) b o n
let io_write c b o n = match c.tls with Some t -> Tls.write t b o n | None -> write_all (fd c) b o n

(* a Put's bytes go in frames of a MiB: the Put with the first, then Pieces; an RdfLoad's too *)
let piece = 1 lsl 20

(* a request whose bytes go in Pieces after it: the request with none of them, and its bytes *)
let pieced = function
  | Wire.Put p when String.length p.data > piece -> Some (Wire.Put { p with data = "" }, p.data)
  | Wire.RdfLoad l when String.length l.data > piece -> Some (Wire.RdfLoad { l with data = "" }, l.data)
  | _ -> None

(* queue a request: it leaves at the next [flush] *)
let send c req =
  let id = c.next_id in
  (* 1 to 2^31 - 1, then 1 again: 0 is the server's own id, for a frame that says why it closes the connection *)
  c.next_id <- (if c.next_id >= 0x7FFF_FFFF then 1 else c.next_id + 1);
  Buffer.clear c.body;
  (match pieced req with
   | Some (head, data) ->
     let n = String.length data in
     Wire.put_request c.body head;
     Buffer.add_substring c.body data 0 piece;
     Wire.add_frame c.out ~id ~kind:(Wire.request_kind head) ~flags:Wire.f_more c.body;
     let o = ref piece in
     while !o < n do
       let k = min piece (n - !o) in
       Buffer.clear c.body;
       Buffer.add_substring c.body data !o k;
       o := !o + k;
       Wire.add_frame c.out ~id ~kind:Wire.k_piece ~flags:(if !o < n then Wire.f_more else 0) c.body
     done
   | None ->
     Wire.put_request c.body req;
     Wire.add_frame c.out ~id ~kind:(Wire.request_kind req) ~flags:0 c.body);
  id

let flush c =
  let s = Buffer.to_bytes c.out in
  Buffer.clear c.out;
  try io_write c s 0 (Bytes.length s) with
  | Unix.Unix_error (e, _, _) -> raise (Broken (Unix.error_message e))
  | Failure m -> raise (Broken m)

(* the next frame: id, kind, flags, body *)
let next_frame c =
  let rec fill need =
    if c.have < need then begin
      if need > Bytes.length c.inb then begin
        let b = Bytes.create (max need (2 * Bytes.length c.inb)) in
        Bytes.blit c.inb 0 b 0 c.have;
        c.inb <- b
      end;
      let k =
        try io_read c c.inb c.have (Bytes.length c.inb - c.have) with
        | Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
          raise (Broken (Printf.sprintf "no answer within %g s" !handshake_timeout))
        | Unix.Unix_error (e, _, _) -> raise (Broken (Unix.error_message e))
        | Failure m -> raise (Broken m)
      in
      if k = 0 then raise (Broken "the server closed the connection");
      c.have <- c.have + k;
      fill need
    end
  in
  fill 4;
  let len = Wire.u32 c.inb 0 in
  if len < 6 || len > Wire.max_frame then raise (Broken "a malformed frame");
  fill (4 + len);
  let id = Wire.u32 c.inb 4 and kind = Bytes.get_uint8 c.inb 8 and flags = Bytes.get_uint8 c.inb 9 in
  let body = Bytes.sub c.inb Wire.header (len - 6) in
  Bytes.blit c.inb (4 + len) c.inb 0 (c.have - 4 - len);
  c.have <- c.have - 4 - len;
  id, kind, flags, body

let decode kind flags body =
  let r = Codec.reader body 0 (Bytes.length body) in
  try Wire.get_reply kind flags r with Codec.Short -> raise (Broken "a reply does not decode")

(* the frames of reply [id], in order (a Find in several frames ends with one without the flag more) *)
let rec frames c id =
  match Hashtbl.find_opt c.early id with
  | Some fs when List.exists (fun (_, f, _) -> f land Wire.f_more = 0) fs ->
    Hashtbl.remove c.early id;
    List.rev fs
  | _ ->
    let id', kind, flags, body = next_frame c in
    (* request id 0: the server says why it closes the connection (idle, too many connections) *)
    if id' = 0 && flags land Wire.f_error <> 0 then
      raise (Broken (match decode kind flags body with Wire.Err e -> e.code ^ ": " ^ e.message | _ -> "the server closed the connection"));
    let prev = Option.value (Hashtbl.find_opt c.early id') ~default:[] in
    Hashtbl.replace c.early id' ((kind, flags, body) :: prev);
    frames c id

(* a reply in several frames joined: the rows of a Find, the bytes of a Load, the facts of a Get and the properties of
   an Open too long for one frame (a server of an earlier version sends those in one), the parts of a Module's, of an
   RdfLoaded's groups and of the Records *)
let join parts =
  let two () = raise (Broken "a reply in parts of two kinds") in
  match List.find_opt (function Wire.Err _ -> true | _ -> false) parts with
  | Some e -> e
  | None -> (
    match parts with
    | Wire.Data _ :: _ -> Wire.Data (String.concat "" (List.map (function Wire.Data s -> s | _ -> two ()) parts))
    | Wire.Facts f :: _ -> Wire.Facts { f with facts = List.concat_map (function Wire.Facts x -> x.facts | _ -> two ()) parts }
    | Wire.Opened o :: _ -> Wire.Opened { o with props = List.concat_map (function Wire.Opened x -> x.props | _ -> two ()) parts }
    | Wire.RdfLoaded l :: _ ->
      (* a load's groups in parts: the first part's counts, every part's groups and what no rule reasons on *)
      let groups = List.concat_map (function Wire.RdfLoaded x -> x.groups | _ -> two ()) parts
      and outside = List.concat_map (function Wire.RdfLoaded x -> x.outside | _ -> two ()) parts in
      Wire.RdfLoaded { l with groups; outside }
    | Wire.Records _ :: _ ->
      (* the records in parts, a record of many groups cut into several of the same load: joined back *)
      let rs = List.concat_map (function Wire.Records l -> l | _ -> two ()) parts in
      let rec merge = function
        | (a : Wire.rdf_record) :: (b : Wire.rdf_record) :: rest when a.load = b.load -> merge ({ a with groups = a.groups @ b.groups; imports = a.imports @ b.imports } :: rest)
        | a :: rest -> a :: merge rest
        | [] -> []
      in
      Wire.Records (merge rs)
    | Wire.Extracted _ :: _ ->
      let xs = List.map (function Wire.Extracted x -> x | _ -> two ()) parts in
      let all f = List.concat_map f xs in
      let texts = List.filter_map (fun (x : Wire.extracted) -> x.text) xs in
      Wire.Extracted
        { signature = all (fun x -> x.signature); axioms = all (fun x -> x.axioms); rules = all (fun x -> x.rules);
          text = (if texts = [] then None else Some (String.concat "" texts)) }
    | _ ->
      let group = ref 0 and cols = ref 0 in
      let rows =
        List.concat_map (function Wire.Rows r -> group := r.group; cols := r.cols; r.rows | _ -> raise (Broken "a reply in parts that is not rows")) parts
      in
      Wire.Rows { group = !group; cols = !cols; rows })

(* the reply to [id]; a Raft cluster's not_leader and no_leader raise Moved *)
let recv c id =
  match frames c id with
  | [ (kind, flags, body) ] -> (
    match decode kind flags body with
    | Wire.Err { code = "not_leader"; _ } -> raise (Moved (Wire.moved flags (Codec.reader body 0 (Bytes.length body))))
    | Wire.Err { code = "no_leader"; _ } -> raise (Moved None)
    | Wire.Err { code = "read_only"; _ } when c.seek_writes ->
      (* a replica, the connection following the server that takes writes: to its primary *)
      raise (Moved (Wire.moved flags (Codec.reader body 0 (Bytes.length body))))
    | r -> r)
  | fs -> join (List.map (fun (k, f, b) -> decode k f b) fs)

let call c req =
  let id = send c req in
  flush c;
  recv c id

(* Error (permanent, why): a refusal that trying again will not change (the token, the version, another cluster) *)
let hello c =
  let id = send c (Wire.Hello { version = c.spoken; token = c.token; program = c.program; session = c.session }) in
  flush c;
  let reply =
    match frames c id with
    | [ (kind, flags, body) ] ->
      let r = decode kind flags body in
      (match r with
       | Wire.Welcome _ ->
         let parse l = List.filter_map (fun a -> try Some (address_of_string a) with Config.Bad _ -> None) l in
         let l = Wire.members (Codec.reader body 0 (Bytes.length body)) in
         if l <> [] then c.members <- parse l;
         (match Wire.place (Codec.reader body 0 (Bytes.length body)) with
          | Some (role, writes_to, peers) ->
            c.role <- role;
            c.writes_to <- (match parse [ writes_to ] with [ a ] -> Some a | _ -> None);
            List.iter (fun a -> if not (List.mem a c.addresses) then c.addresses <- c.addresses @ [ a ]) (parse l @ parse peers)
          | None -> c.role <- Wire.r_writes; c.writes_to <- None)
       | _ -> ());
      r
    | fs -> join (List.map (fun (k, f, b) -> decode k f b) fs)
  in
  match reply with
  | Wire.Welcome w when (match c.cluster with Some id -> id <> w.cluster | None -> false) ->
    Error (true, Printf.sprintf "the server belongs to cluster %s, not %s" w.cluster (Option.get c.cluster))
  | Wire.Welcome w as r -> c.session <- w.session; c.welcome <- Some r; Ok ()
  | Wire.Err e when e.code = "version" && c.spoken > Wire.oldest ->
    (* an older server: the connection is made again in the version before (it closed this one) *)
    c.spoken <- c.spoken - 1;
    Error (false, "retry")
  | Wire.Err e -> Error (List.mem e.code [ "auth"; "version"; "denied" ], e.code ^ ": " ^ e.message)
  | _ -> Error (true, "an unexpected reply to Hello")

(* a connection whose reads go to any member says so after its Welcome (a server of protocol 13 or older serves its
   reads at the leader, as before) *)
let rec reads c =
  if c.follower && c.spoken >= 14 then
    match call c (Wire.Reads true) with
    | Wire.Status _ -> Ok ()
    | Wire.Err e -> Error (false, e.code ^ ": " ^ e.message)
    | _ -> Error (false, "an unexpected reply to Reads")
  else Ok ()

and reconnect c =
  (match c.fd with Some fd -> (try Unix.close fd with Unix.Unix_error _ -> ()) | None -> ());
  c.fd <- None;
  c.tls <- None;
  c.have <- 0;
  Hashtbl.reset c.early;
  match open_socket c.address with
  | fd -> (
    c.fd <- Some fd;
    let secured =
      match c.address, c.ca with
      | Unix_socket _, _ -> Ok ()
      | Tcp _, None -> Error (true, "a TCP connection needs the cluster's CA (ca)")
      | Tcp (host, _), Some ca -> (
        match Tls.client_ctx ~ca () with
        | Error m -> Error (true, m)
        | Ok ctx -> ( match Tls.handshake ctx fd ~server:false ~host with Ok t -> c.tls <- Some t; Ok () | Error m -> Error (false, m)))
    in
    let ready =
      match secured with
      | Error e -> Error e
      | Ok () -> ( try match hello c with Ok () -> reads c | e -> e with Broken m | Moved (Some m) -> Error (false, m) | Moved None -> Error (false, "no leader"))
    in
    match ready with
    | Ok () -> set_timeouts fd 0.; Ok ()
    | Error (false, "retry") -> (try Unix.close fd with Unix.Unix_error _ -> ()); c.fd <- None; c.tls <- None; reconnect c
    | Error e -> (try Unix.close fd with Unix.Unix_error _ -> ()); c.fd <- None; c.tls <- None; Error e)
  | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINPROGRESS), _, _) ->
    Error (false, Printf.sprintf "no answer within %g s" !handshake_timeout)
  | exception Unix.Unix_error (e, _, _) -> Error (false, Unix.error_message e)
  | exception Failure m -> Error (true, m)

let string_of_address = function Unix_socket p -> p | Tcp (h, p) -> Printf.sprintf "%s:%d" h p

(* how long a request keeps trying to reach the server after the connection broke *)
let retry_budget = ref 30.0

let drop c =
  (match c.fd with Some fd -> (try Unix.close fd with Unix.Unix_error _ -> ()) | None -> ());
  c.fd <- None;
  c.tls <- None

(* Connected to a server that takes writes, as libpq does with several hosts and target_session_attrs=read-write:
   the current address first, then where a server says writes go (its primary, its leader), then the others in their
   order (the program's, then those the servers named). A round that finds none (a promotion or an election under
   way) is made again after a pause (10 ms, doubling up to 1 s, 50 ms in a Raft cluster) until [deadline]; [patient]
   false: not when no server answered at all. Error (true, why) when every server refused for good (the token,
   another cluster); then, or past the deadline, the connection is closed: no request reaches a server that takes no
   writes. The session stays the same: a write sent again is applied once (G14). *)
let seek ?(patient = true) ?deadline c =
  let deadline = match deadline with Some d -> d | None -> Unix.gettimeofday () +. !retry_budget in
  let cap = if c.members <> [] then 0.05 else 1.0 in
  let start = c.address in
  let rec round pause =
    let tried = ref [] and refused = ref 0 and answered = ref false and last = ref "no server answered" in
    let rec go = function
      | [] -> None
      | a :: rest when List.mem a !tried -> go rest
      | a :: rest -> (
        tried := a :: !tried;
        c.address <- a;
        match reconnect c with
        | Ok () when c.role = Wire.r_writes -> Some (Ok ())
        | Ok () ->
          answered := true;
          last := Printf.sprintf "%s takes no writes%s" (string_of_address a)
              (match c.writes_to with Some w -> " (they go to " ^ string_of_address w ^ ")" | None -> "");
          go (match c.writes_to with Some w -> w :: rest | None -> rest)
        | Error (true, m) -> incr refused; last := m; go rest
        | Error (false, m) -> last := string_of_address a ^ ": " ^ m; go rest)
    in
    match go (start :: c.addresses) with
    | Some r -> r
    | None ->
      if !refused = List.length !tried then (drop c; Error (true, !last))
      else if Unix.gettimeofday () +. pause > deadline || not (patient || !answered) then (drop c; c.address <- start; Error (false, !last))
      else (Unix.sleepf pause; round (min cap (pause *. 2.)))
  in
  round 0.01

(* A write to a connection the server closed fails with EPIPE, never SIGPIPE: every write is a send with MSG_NOSIGNAL
   (Fdpass.write_all), so the library leaves the process's signals alone.
   [also]: more addresses of the cluster's servers (cepheus://a,b,c/db): the connection goes to the one that takes
   writes, and follows it (a promotion, a new leader). With one address, the connection is made there, whatever its
   server's role; it then follows the server that takes writes if this one took writes or is a Raft member and the
   connection can reach the others (over TCP, or with a CA), and stays on a replica named alone (reads there, writes
   refused read_only), as before. *)
let connect ?(program = "ocaml") ?(session = 0) ?ca ?cluster ?(also = []) ?(read = Leader) address token =
  let c =
    { address; token; program; fd = None; tls = None; ca; cluster; inb = Bytes.create 65536; have = 0; next_id = 1; out = Buffer.create 4096;
      body = Buffer.create 4096; session; serial = 0; waiting = Hashtbl.create 8; early = Hashtbl.create 8; welcome = None;
      follows = []; spoken = Wire.version; members = []; addresses = address :: List.filter (fun a -> a <> address) also;
      seek_writes = also <> []; role = Wire.r_writes; writes_to = None; follower = read = Follower }
  in
  if c.follower then begin
    (* [read] Follower: the first address that answers, whatever its role (a follower serves the reads; a write is
       sent on to the leader, and the connection stays there) *)
    let rec first last = function
      | [] -> Error last
      | a :: rest -> (
        c.address <- a;
        match reconnect c with
        | Ok () -> Ok ()
        | Error (true, m) -> Error m
        | Error (false, m) -> first (string_of_address a ^ ": " ^ m) rest)
    in
    match first "no address" c.addresses with
    | Ok () ->
      c.seek_writes <- c.role <> Wire.r_replica && (match c.address with Tcp _ -> true | Unix_socket _ -> ca <> None);
      Ok c
    | Error m -> Error m
  end
  else
  match reconnect c with
  | Ok () when also = [] ->
    c.seek_writes <- c.role <> Wire.r_replica && (match address with Tcp _ -> true | Unix_socket _ -> ca <> None);
    Ok c
  | Ok () when c.role = Wire.r_writes -> Ok c
  | Error (_, m) when also = [] -> Error m
  | Ok () | Error _ -> ( match seek ~patient:false c with Ok () -> Ok c | Error (_, m) -> Error m)

let close c =
  (match c.fd with
   | Some fd -> c.fd <- None; (try Unix.close fd with Unix.Unix_error _ -> ())
   | None -> ());
  (* the follow streams end; their domains stop *)
  List.iter (fun (fd, _) -> try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ()) c.follows;
  List.iter (fun (_, join) -> join ()) c.follows;
  c.follows <- []

type error = { code : string; message : string }

let result = function Wire.Err e -> Error { code = e.code; message = e.message } | r -> Ok r

type db = {
  handle : int;
  group : int;
  props : (int * Schema.prop) list;
  mutable local : Follower.t option;  (* followed in this process *)
  mutable wants_local : bool;
  mutable retry_at : float;  (* a follower that stopped (the server restarted) is made again from this time on *)
}

(* ---- local reads: the follow stream ---- *)

(* the page cache of this process's local readers (Pages), set when the first database is followed *)
let local_cache = ref (256 lsl 20)
let cache_set = ref false

(* a follow connection's bytes and descriptors, read with recvmsg only: a plain read would drop the descriptors *)
type fconn = { ffd : Unix.file_descr; mutable fb : Bytes.t; mutable fhave : int; fds : Unix.file_descr Queue.t }

let ffill fc need =
  while fc.fhave < need do
    if need > Bytes.length fc.fb then begin
      let b = Bytes.create (max need (2 * Bytes.length fc.fb)) in
      Bytes.blit fc.fb 0 b 0 fc.fhave;
      fc.fb <- b
    end;
    let n, fds = Fdpass.recv fc.ffd fc.fb fc.fhave (Bytes.length fc.fb - fc.fhave) in
    List.iter (fun f -> Queue.push f fc.fds) fds;
    if n = 0 then raise (Broken "the follow stream ended");
    fc.fhave <- fc.fhave + n
  done

let fnext fc =
  ffill fc 4;
  let len = Wire.u32 fc.fb 0 in
  if len < 6 || len > Wire.max_frame then raise (Broken "a malformed frame on the follow stream");
  ffill fc (4 + len);
  let id = Wire.u32 fc.fb 4 and kind = Bytes.get_uint8 fc.fb 8 and flags = Bytes.get_uint8 fc.fb 9 in
  let body = Bytes.sub fc.fb Wire.header (len - 6) in
  Bytes.blit fc.fb (4 + len) fc.fb 0 (fc.fhave - 4 - len);
  fc.fhave <- fc.fhave - 4 - len;
  id, kind, flags, body

let take_fds fc k =
  if Queue.length fc.fds < k then raise (Broken "the follow stream's descriptors are missing");
  List.init k (fun _ -> Queue.pop fc.fds)

let fclose fc =
  (try Unix.close fc.ffd with Unix.Unix_error _ -> ());
  Queue.iter (fun f -> try Unix.close f with Unix.Unix_error _ -> ()) fc.fds;
  Queue.clear fc.fds

(* the stream, applied in order until it ends; then nothing more is served locally *)
let follow_loop fc fol () =
  (try
     while true do
       let _, kind, flags, body = fnext fc in
       if flags land Wire.f_error <> 0 then raise Exit;
       let r = Codec.reader body 0 (Bytes.length body) in
       if kind = Wire.k_frame then begin
         let vseq, first, count = Wire.get_frame_head r in
         let data =
           if flags land Wire.f_more = 0 then Bytes.sub body r.pos (r.stop - r.pos)
           else begin
             let b = Buffer.create (4 * Bytes.length body) in
             Buffer.add_subbytes b body r.pos (r.stop - r.pos);
             let rec more () =
               let _, k, fl, part = fnext fc in
               if k <> Wire.k_frame || fl land Wire.f_error <> 0 then raise Exit;
               Buffer.add_bytes b part;
               if fl land Wire.f_more <> 0 then more ()
             in
             more ();
             Buffer.to_bytes b
           end
         in
         Follower.frame fol ~vseq ~first ~count data
       end
       else if kind = Wire.k_durable then Follower.durable fol (Codec.get_varint r)
       else if kind = Wire.k_runs then begin
         let vseq, runs = Wire.get_runs_push r in
         let fds = take_fds fc (List.length runs) in
         Follower.runs fol ~vseq ~names:runs ~files:(List.map (fun f -> Follower.Fd f) fds)
       end
     done
   with
   | Exit | Broken _ | Unix.Unix_error _ -> ()
   (* a searchable property, and no full-text search's plugin here: the reads go to the server from now on *)
   | Follower.Unsearchable m -> Follower.refuse fol m
   | e -> prerr_endline ("cepheus client: local reads stopped: " ^ Printexc.to_string e));
  Follower.stop fol;
  fclose fc

(* the server refuses to follow for this token: one that may not read every kind *)
exception Not_followed

(* a second connection, Follow on it: the page and the runs passed, the follower made, the rest applied by a domain
   of its own; None over TCP, or when the server refuses (the reads then go to the server) *)
let follow c handle =
  match c.address with
  | Tcp _ -> None
  | Unix_socket _ -> (
    match open_socket c.address with
    | exception Unix.Unix_error _ -> None
    | fd -> (
      let fc = { ffd = fd; fb = Bytes.create 65536; fhave = 0; fds = Queue.create () } in
      let ask id req =
        let b = Buffer.create 64 and f = Buffer.create 80 in
        Wire.put_request b req;
        Wire.add_frame f ~id ~kind:(Wire.request_kind req) ~flags:0 b;
        let s = Buffer.to_bytes f in
        write_all fd s 0 (Bytes.length s);
        let _, kind, flags, body = fnext fc in
        Wire.get_reply kind flags (Codec.reader body 0 (Bytes.length body))
      in
      match
        match ask 1 (Wire.Hello { version = c.spoken; token = c.token; program = c.program ^ " (follow)"; session = 0 }) with
        | Wire.Welcome _ -> (
          match ask 2 (Wire.Follow handle) with
          | Wire.Err { code = "denied"; _ } -> raise Not_followed
          | Wire.Start st ->
            (* the handshake is over: the stream waits for the server's groups as long as there are none *)
            set_timeouts fd 0.;
            let fds = take_fds fc (1 + List.length st.runs) in
            let page = Fun.protect ~finally:(fun () -> Unix.close (List.hd fds)) (fun () -> Fdpass.map_page (List.hd fds)) in
            if not !cache_set then (cache_set := true; Pages.set_capacity !local_cache);
            Some
              (Follower.create ~id:st.id ~word:(fun () -> Fdpass.word page) ~names:st.runs
                 ~files:(List.map (fun f -> Follower.Fd f) (List.tl fds)))
          | _ -> None)
        | _ -> None
      with
      | Some fol -> (
        (* a domain of its own, counted (Pool), so that its frames never wait for the program's computation; the
           Cesia client's engine has no systhreads to share one *)
        match Pool.spawn (follow_loop fc fol) with
        | d -> c.follows <- (fd, fun () -> Domain.join d) :: c.follows; Some fol
        | exception _ -> fclose fc; None)
      | None -> fclose fc; None
      | exception Not_followed -> fclose fc; raise Not_followed
      | exception (Broken _ | Follower.Stream _ | Codec.Short | Unix.Unix_error _ | Failure _ | Wire.Malformed _) -> fclose fc; None))

(* the state to read locally, if this database is followed: None when it is not, or no longer; a follower that
   stopped (its server restarted) is made again, at most every 100 ms while it fails *)
let local_view c db =
  match db.local with
  | Some f when Follower.refused f <> None -> db.local <- None; db.wants_local <- false; None
  | Some f when not (Follower.dead f) -> Follower.view f
  | _ when db.wants_local && Unix.gettimeofday () >= db.retry_at -> (
    (* a token that may not read every kind is never followed: its reads stay at the server *)
    (db.local <- try follow c db.handle with Not_followed -> db.wants_local <- false; None);
    match db.local with
    | Some f -> Follower.view f
    | None -> db.retry_at <- Unix.gettimeofday () +. 0.1; None)
  | _ -> None

let facts_of (v : Store.view) thing =
  let l = ref [] in
  Store.iter_facts v thing (fun p w ->
      match Schema.find v.schema p with Some d when not (Schema.retired v.schema p) -> l := (p, Store.value v d.typ w) :: !l | _ -> ());
  List.rev !l

(* [attempt ()] again on a new connection after a broken one (the server stopped, restarted, or closed an idle
   connection), until it returns or the budget is spent; then [gave_up ()] *)
let with_retry c attempt gave_up =
  let deadline = Unix.gettimeofday () +. !retry_budget in
  (* the pause between two tries doubles up to 1 s; in a Raft cluster (its members known) up to 50 ms: another member
     answers at once, and an election lasts about a second *)
  let cap = if c.members <> [] then 0.05 else 1.0 in
  let rec go pause =
    match attempt () with
    | r -> r
    | exception Moved where when c.seek_writes ->
      (* to the server named (a leader, a replica's primary), or to the one that takes writes now; a pause first
         when none is named, or this one again (an election) *)
      if Unix.gettimeofday () > deadline then gave_up "no server took the writes within the retry budget"
      else begin
        let moved = match where with Some a -> (try let a' = address_of_string a in let m = a' <> c.address in c.address <- a'; m with Config.Bad _ -> false) | None -> false in
        if not moved then Unix.sleepf pause;
        match seek ~deadline c with
        | Ok () -> go (if moved then pause else min cap (pause *. 2.))
        | Error (_, m) -> gave_up m
      end
    | exception Moved where ->
      (* a Raft cluster: to its leader (at once the first time, then after a pause: an address that sends back),
         or again here after a pause while an election runs *)
      if Unix.gettimeofday () > deadline then gave_up "no leader answered within the retry budget"
      else begin
        let moved = match where with Some a -> (try let a' = address_of_string a in let m = a' <> c.address in c.address <- a'; m with Config.Bad _ -> false) | None -> false in
        if not moved then Unix.sleepf pause;
        match if moved then reconnect c else Ok () with
        | Ok () -> go (if moved then pause else min cap (pause *. 2.))
        | Error (true, m) ->
          gave_up (match where with Some a -> Printf.sprintf "not_leader: the leader is at %s, which this connection cannot reach (%s)" a m | None -> m)
        | Error (false, _) -> Unix.sleepf pause; go (min cap (pause *. 2.))
      end
    | exception Broken m when c.seek_writes -> (
      (* the server that takes writes: this one again, or another (a promotion, a new leader) *)
      match seek ~deadline c with
      | Ok () -> go pause
      | Error (_, m') -> gave_up (if m' = m then m else m ^ "; " ^ m'))
    | exception Broken m ->
      let rec again pause =
        if Unix.gettimeofday () > deadline then gave_up m
        else
          match reconnect c with
          | Ok () -> go pause
          | Error (true, m) -> gave_up m
          | Error (false, _) ->
            (* a Raft cluster's server gone: the next member (it sends the program on to the leader); over TCP only,
               the members' addresses being TCP's *)
            (match c.members, c.ca with
             | (_ :: _ as l), Some _ ->
               let rec after = function x :: (y :: _ as rest) -> if x = c.address then y else after rest | _ -> List.hd l in
               c.address <- after l
             | _ -> ());
            Unix.sleepf pause;
            again (min cap (pause *. 2.))
      in
      again pause
  in
  go 0.01

(* a read (it changes nothing): sent again as it is *)
let read_call c req = with_retry c (fun () -> call c req) (fun m -> raise (Broken m))

(* [local] false: the reads of this handle go to the server even over the Unix socket (declare's Opens, and the
   benchmarks of the socket's round trip) *)
let open_db ?(local = true) c name =
  match read_call c (Wire.Open name) with
  | Wire.Opened o ->
    let fol, wants = if local then (match follow c o.db with f -> f, true | exception Not_followed -> None, false) else None, false in
    Ok { handle = o.db; group = o.group; props = o.props; local = fol; wants_local = wants; retry_at = 0. }
  | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Open" })

let prop db name = List.find_map (fun (p, (d : Schema.prop)) -> if d.name = name then Some p else None) db.props

let get c db thing =
  match local_view c db with
  | Some v -> ( match facts_of v thing with f -> Ok (v.group, f) | exception Pages.Unreadable m -> Error { code = "damaged"; message = m })
  | None -> (
    match read_call c (Wire.Get { db = db.handle; thing }) with
    | Wire.Facts f -> Ok (f.group, f.facts)
    | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Get" }))

(* a question with a Match is answered here only when this program has full-text search's plugin (Search_hook): else
   the server answers it *)
let local_for c db extra =
  if List.exists (function Question.Match _ -> true | _ -> false) extra && Result.is_error (Search_hook.ready ()) then None
  else local_view c db

let find c db ?(select = Wire.Give [||]) ?(extra = []) ?(order = Top.none) ?timeout query =
  let ms = timeout_ms timeout in
  match local_for c db extra with
  | Some v -> (
    match Answer.answer ~order ~extra ?stop:(local_stop timeout) v query select with
    | a ->
      let typs = Array.init a.cols a.typ in
      ignore typs;
      Ok (v.group, List.init a.n (fun i -> Array.init a.cols (fun j -> Answer.value v a i j)))
    | exception Query.Bad m -> Error { code = "invalid"; message = m }
    | exception Query.Timeout t -> Error { code = "timeout"; message = Query.timeout_message t }
    | exception Pages.Unreadable m -> Error { code = "damaged"; message = m })
  | None when (extra <> [] || order <> Top.none) && c.spoken < 2 -> Error { code = "invalid"; message = older }
  | None when ms > 0 && c.spoken < 6 -> Error { code = "invalid"; message = no_timeout c.spoken }
  | None when c.spoken < 7 && Wire.needs_7 extra -> Error { code = "invalid"; message = no_less c.spoken }
  | None when c.spoken < 9 && Wire.needs_9 extra select -> Error { code = "invalid"; message = no_report c.spoken }
  | None when c.spoken < 10 && Wire.needs_10 select -> Error { code = "invalid"; message = no_window c.spoken }
  | None when c.spoken < 11 && Wire.needs_11 extra -> Error { code = "invalid"; message = no_match c.spoken }
  | None when c.spoken < 16 && Wire.needs_16 extra -> Error { code = "invalid"; message = no_formula c.spoken }
  | None when List.length query.where > Wire.max_patterns -> Error { code = "invalid"; message = too_many_patterns query }
  | None -> (
    match read_call c (Wire.Find { db = db.handle; query; select; extra; order; timeout = ms }) with
    | Wire.Rows r -> Ok (r.group, r.rows)
    | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Find" }))

let floor c = Hashtbl.fold (fun s () m -> min s m) c.waiting (c.serial + 1)

(* A write in the session: sent, and sent again with the same serial after a broken connection, until it is answered
   or the budget is spent: then Error unreachable, and the write was applied once or not at all. *)
let no_expire spoken = Printf.sprintf "this server speaks protocol %d: Expire needs a server of protocol 13" spoken

(* [expire]: (thing, seconds) pairs, the times to live of a memory database's things (Expire: a new thing of [ops] by
   its negative number; a negative number of seconds takes the time to live away) *)
let write c db ?(by = 0) ?(why = "") ?(expire = []) ops =
  (* before the first try only: once sent, the write may be applied, and only the server's answer or the budget
     tells (a connection made again to an older server, which closes it on the operation, ends as unreachable) *)
  if c.spoken < 13 && expire <> [] then Error { code = "invalid"; message = no_expire c.spoken }
  else if c.spoken < 4 && has_incr ops then Error { code = "invalid"; message = no_incr }
  else if c.spoken < 8 && needs_8 ops then Error { code = "invalid"; message = no_delete c.spoken }
  else if c.spoken < 12 && needs_12 ops then Error { code = "invalid"; message = no_erase c.spoken }
  else begin
    c.serial <- c.serial + 1;
    let serial = c.serial in
    Hashtbl.replace c.waiting serial ();
    with_retry c
      (fun () ->
        let r = call c (Wire.Write { db = db.handle; serial; floor = floor c; by; why; ops; expire }) in
        Hashtbl.remove c.waiting serial;
        match r with
        | Wire.Receipt rc -> Ok rc
        | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Write" }))
      (fun _ ->
        Hashtbl.remove c.waiting serial;
        Error { code = "unreachable"; message = "the server did not answer in time: the write was applied once or not at all" })
  end

(* The time to live of [thing] in a memory database: gone [seconds] from now, from every answer at once (Redis's
   EXPIRE); a negative number takes it away (Redis's PERSIST). *)
let expire c db thing seconds = Result.map ignore (write c db ~expire:[ thing, seconds ] [])

(* Changes of the schema (Migrate) made by a program at a server, as Cepheus.migrate makes them in a database it
   opened: read through questions (Migrate.remote), written as its writes. The server sweeps the retired properties'
   facts on its own. *)
let migrate c name (changes : (Migrate.change * (Value.t -> Value.t option)) list) =
  (* at the start, and at each write: a program connected again may have found an older server *)
  let from = List.exists (fun (x, _) -> fills_from x) changes in
  let refused () = if from && c.spoken < 16 then Some { code = "invalid"; message = no_migrate_from c.spoken } else None in
  match match refused () with Some e -> Error e | None -> open_db ~local:false c name with
  | Error e -> Error e
  | Ok db -> (
    let find query extra order =
      match if unknown_there c.spoken query then Ok (0, []) else find c db ~extra ~order query with
      | Ok (_, rows) -> rows
      | Error e -> raise (Migrate.Failed { code = e.code; message = e.message })
    in
    let write ~why ops =
      match match refused () with Some e -> Error e | None -> write c db ~why ops with
      | Ok _ -> Ok ()
      | Error e -> Error { Migrate.code = e.code; message = e.message }
    in
    match Migrate.run (Migrate.remote ~find ~write) changes with
    | Ok () -> Ok ()
    | Error f -> Error { code = f.code; message = f.message })

(* A file: its bytes and its facts (kind/Name, Size, Type, Owner, Content), a Put of the session: sent again with the
   same serial after a broken connection (its bytes then found stored), applied once; its receipt's thing [-1] is
   the file. [owner]: the thing whose key seals the bytes (0: the database's own); [cold]: Zstandard, for files read
   seldom. *)
let put c db ~kind ~name ?(typ = "application/octet-stream") ?(owner = 0) ?(cold = false) ?(by = 0) ?(why = "") data =
  if c.spoken < 3 then Error { code = "invalid"; message = no_files }
  else begin
    c.serial <- c.serial + 1;
    let serial = c.serial in
    Hashtbl.replace c.waiting serial ();
    with_retry c
      (fun () ->
        let r = call c (Wire.Put { db = db.handle; serial; floor = floor c; by; why; kind; name; typ; owner; cold; data }) in
        Hashtbl.remove c.waiting serial;
        match r with
        | Wire.Receipt rc -> Ok rc
        | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Put" }))
      (fun _ ->
        Hashtbl.remove c.waiting serial;
        Error { code = "unreachable"; message = "the server did not answer in time: the file was stored once or not at all" })
  end

(* the bytes [from, from + len) of a file (len -1: to its end), by its thing and its kind's Content property *)
let load c db ~thing ~prop ?(from = 0) ?(len = -1) () =
  if c.spoken < 3 then Error { code = "invalid"; message = no_files }
  else
    match read_call c (Wire.Load { db = db.handle; thing; prop; from; len }) with
    | Wire.Data s -> Ok s
    | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Load" })

(* the key of an owner destroyed (a right to write the whole database): its files can no longer be read *)
let erase c db ~owner =
  if c.spoken < 3 then Error { code = "invalid"; message = no_files }
  else
    match read_call c (Wire.Erase { db = db.handle; owner }) with
    | Wire.Erased -> Ok ()
    | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Erase" })

let ping c s = match read_call c (Wire.Ping s) with Wire.Pong p -> Ok p | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "Ping" })

(* Why (version 16) to a server that speaks less: refused here, never sent *)
let no_why v = Printf.sprintf "Why needs protocol 16: this server speaks %d" v

(* [why c db facts]: the proofs of facts of the database ([view] 0: as it is now), at most [limit] nodes in all (1 to
   100,000) and Wire.max_proof_bytes of facts, the premises past them one Cut of their number; a fact that does not
   hold, None. Read where the database is read: here when this
   program follows it (Reason.why on the local view), else at the server, which hides what the token may not read *)
let why c db ?(view = 0) ?(limit = 1000) facts =
  if limit < 1 || limit > Wire.why_limit then Error { code = "invalid"; message = Printf.sprintf "Why's limit is 1 to 100,000 nodes, not %d" limit }
  else
    match local_view c db with
    | Some v when view = 0 -> (
      match Wire.proofs v ~limit facts with
      | l -> Ok l
      | exception Failure m -> Error { code = "invalid"; message = m }
      | exception Pages.Unreadable m -> Error { code = "damaged"; message = m })
    | _ when c.spoken < 16 -> Error { code = "invalid"; message = no_why c.spoken }
    | _ -> (
      match read_call c (Wire.Why { db = db.handle; view; facts; limit }) with
      | Wire.Proofs l -> Ok l
      | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Why" }))

(* ---- views and the history (version 16) ---- *)

let no_history v = Printf.sprintf "views and the history need protocol 16: this server speaks %d" v

(* the error of a reply that is not the one asked *)
let unexpected what r = Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to " ^ what })

(* [view c db ~at ()]: the database as it was after group [at], read only; without [at], a fork of it now with these
   rules defined and these operations written, where the writes made through it stay (Suppose). A database to read
   at the server (never followed here), held by this connection: [unview] closes it, as the connection's end and 600
   s unused do. *)
let view c db ?at ?(ops = []) ?(rules = []) () =
  if c.spoken < 16 then Error { code = "invalid"; message = no_history c.spoken }
  else
    let rules = List.map (fun (r : Rules.t) -> r.name, Rules.to_text r) rules in
    match read_call c (Wire.View { db = db.handle; at; ops; rules }) with
    | Wire.Viewed id -> Ok { db with handle = id; group = Option.value at ~default:db.group; local = None; wants_local = false }
    | r -> unexpected "View" r

(* the view closed at the server: its watches end; a view closed already is no error *)
let unview c db =
  if c.spoken < 16 then Error { code = "invalid"; message = no_history c.spoken }
  else match read_call c (Wire.Unview db.handle) with Wire.Unviewed -> Ok () | r -> unexpected "Unview" r

(* the groups that pass the filter, the newest first, each with its number of changes and those [changes] asks (at
   most Wire.max_changes a group); the [before] that gives the next ones *)
let groups c db ?(changes = Wire.Without) (filter : History.filter) =
  if c.spoken < 16 then Error { code = "invalid"; message = no_history c.spoken }
  else
    match read_call c (Wire.Groups { db = db.handle; filter; changes }) with
    | Wire.Grouped g -> Ok (g.groups, g.before)
    | r -> unexpected "Groups" r

(* Revert and Restore are sent once: a connection that breaks before the reply leaves them applied once or not at
   all (a revert sent again would find its own changes, and refuse them as later ones) *)
let once c what req k =
  match call c req with
  | r -> k r
  | exception Moved (Some a) -> Error { code = "not_leader"; message = "this server takes no writes: the leader is at " ^ a }
  | exception Moved None -> Error { code = "no_leader"; message = "the Raft cluster has no leader now: try again" }
  | exception Broken m -> Error { code = "unreachable"; message = Printf.sprintf "%s: the %s was applied once or not at all" m what }

(* a write that undoes the asserted changes of these groups: Error conflict when a later group changed one of their
   facts, unless [partial], which leaves those (the report's skipped: thing, property, value and the later group) *)
let revert c db ?(partial = false) ?(by = 0) ?(why = "") groups =
  if c.spoken < 16 then Error { code = "invalid"; message = no_history c.spoken }
  else
    once c "revert" (Wire.Revert { db = db.handle; groups; partial; by; why }) (function
      | Wire.Reverted v -> Ok (v.receipt, { History.reverted = v.reverted; skipped = v.skipped; kept = v.kept })
      | r -> unexpected "Revert" r)

(* a write that gives these things the facts they had after group [group] *)
let restore c db ?(by = 0) ?(why = "") things ~group =
  if c.spoken < 16 then Error { code = "invalid"; message = no_history c.spoken }
  else once c "restore" (Wire.Restore { db = db.handle; things; group; by; why }) (function Wire.Receipt r -> Ok r | r -> unexpected "Restore" r)

(* ---- RDF documents at the server (protocol 16) ---- *)

let no_rdf v = Printf.sprintf "RDF loads and dumps need protocol 16: this server speaks %d" v

(* the digest of a document's bytes, as Rdf_load takes it: the scope of its blank nodes, by which a load resumes *)
let rdf_digest data = String.sub (Digest.BLAKE128.to_hex (Digest.BLAKE128.string data)) 0 16

(** What an RDF load did (Wire.RdfLoaded): its record's thing, the triples written, those not written (by an earlier
    run, or held already), the groups that wrote the document's facts, what no rule reasons on (what, how many, the
    first examples) *)
type loaded = { load : int; triples : int; skipped : int; groups : int list; outside : (string * int * string list) list }

(* An RDF document ([data], in [syntax]: Rdf.syntax_of_name's names, or "owl": the server reads its syntax from its
   first piece, Rdf.sniff) loaded into [db] at the server, in groups, its record kept. Sent again on a new connection
   when the first broke: it goes on from the groups written (a new version's difference is found again). [graphs]:
   "keep", "merge" or a graph's IRI; [replaces]: the record of the load it is a new version of; [group]: the triples
   of a group (0: the server's) *)
let rdf_load c db ?(base = "") ?(graphs = "keep") ?(why = "rdf load") ?name ?replaces ?(group = 0) ~syntax data =
  if c.spoken < 16 then Error { code = "invalid"; message = no_rdf c.spoken }
  else
    let req =
      Wire.RdfLoad { db = db.handle; syntax; base; graphs; why; name; digest = rdf_digest data; size = String.length data; replaces; group; data }
    in
    match read_call c req with
    | Wire.RdfLoaded l -> Ok { load = l.load; triples = l.triples; skipped = l.skipped; groups = l.groups; outside = l.outside }
    | r -> unexpected "RdfLoad" r
    | exception Moved (Some a) -> Error { code = "not_leader"; message = "this server takes no writes: the leader is at " ^ a }
    | exception Moved None -> Error { code = "no_leader"; message = "the Raft cluster has no leader now: try again" }
    | exception Broken m -> Error { code = "unreachable"; message = m ^ ": the load goes on from its groups written when sent again" }

(* the RDF of [db] in [syntax]: every subject's, or [things]' and the blank nodes they reach; the derived facts too
   with [derived] *)
let rdf_dump c db ?(things = []) ?(derived = false) ~syntax () =
  if c.spoken < 16 then Error { code = "invalid"; message = no_rdf c.spoken }
  else
    match read_call c (Wire.RdfDump { db = db.handle; syntax; things; derived }) with
    | Wire.Data s -> Ok s
    | r -> unexpected "RdfDump" r
    | exception Broken m -> Error { code = "unreachable"; message = m }

(* the ⊥-module of [signature] (IRIs, and properties' names) and [things] (by their IRIs) in [db] (Rdf_module): with
   [data], the assertions about individuals too; with [syntax], its triples written in it *)
let rdf_module c db ?(things = []) ?(data = false) ?syntax signature =
  if c.spoken < 16 then Error { code = "invalid"; message = no_rdf c.spoken }
  else
    match read_call c (Wire.Module { db = db.handle; signature; things; data; syntax }) with
    | Wire.Extracted x -> Ok x
    | r -> unexpected "Module" r
    | exception Broken m -> Error { code = "unreachable"; message = m }

(* the records of the RDF documents loaded into [db] *)
let rdf_loads c db =
  if c.spoken < 16 then Error { code = "invalid"; message = no_rdf c.spoken }
  else
    match read_call c (Wire.RdfLoads db.handle) with
    | Wire.Records l -> Ok l
    | r -> unexpected "RdfLoads" r
    | exception Broken m -> Error { code = "unreachable"; message = m }

let status c =
  match read_call c (Wire.Admin "status") with
  | Wire.Status l -> Ok l
  | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Admin" })

(* an admin operation (promote): sent once, never again on a new connection (its effect may be done) *)
let admin c what =
  match call c (Wire.Admin what) with
  | Wire.Status l -> Ok l
  | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Admin" })
  | exception Moved (Some a) -> Error { code = "not_leader"; message = "this server does not lead its Raft cluster: its leader is at " ^ a }
  | exception Moved None -> Error { code = "no_leader"; message = "the Raft cluster has no leader now: try again" }
  | exception Broken m -> Error { code = "unreachable"; message = m ^ ": the operation was done once or not at all (see cepheus status)" }

(* An admin operation that a Raft cluster's leader alone does (db add, db drop): sent on to the leader that a member
   names (it refused it: not done), never again after a lost connection (it may be done) *)
let admin_leader c what =
  let rec go tries =
    match call c (Wire.Admin what) with
    | Wire.Status l -> Ok l
    | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Admin" })
    | exception Moved (Some a) when tries > 0 -> (
      match address_of_string a with
      | exception Config.Bad m -> Error { code = "not_leader"; message = Printf.sprintf "the leader is at %s, an address this program cannot use: %s" a m }
      | a' -> (
        c.address <- a';
        match reconnect c with
        | Ok () -> go (tries - 1)
        | Error (_, m) -> Error { code = "unreachable"; message = Printf.sprintf "the leader is at %s: %s" a m }))
    | exception Moved (Some a) -> Error { code = "not_leader"; message = "no leader took the operation; the last named is at " ^ a }
    | exception Moved None -> Error { code = "no_leader"; message = "the Raft cluster has no leader now: try again" }
    | exception Broken m -> Error { code = "unreachable"; message = m ^ ": the operation was done once or not at all (cepheus db list)" }
  in
  go 3

(* A database added while the server runs (an admin token): on the disk, or held in memory only ([memory]: no file,
   empty at each start; Expire). In a Raft cluster, through its log; a primary's replicas follow. *)
let add_database ?(memory = false) c name = admin_leader c ("db add " ^ name ^ if memory then " memory" else "")

(* A database dropped while the server runs (an admin token): refused while other connections have it open, unless
   [force] (they are refused from then on); its files go. *)
let drop_database ?(force = false) c name = admin_leader c ("db drop " ^ name ^ if force then " force" else "")

(* the databases the server holds now: ("db.NAME", "disk|memory, index I, group G, open on N connections") *)
let databases c = admin c "db list"
let database_details c = admin c "db list details"

(* ---- a Raft cluster's members (an admin token) ---- *)

(* the server at [address] (host:port of its peer port), made ready by cepheus cluster join, joins as a learner and
   becomes a voter by itself once it caught up with the log: Ok once the change is committed (the leader does it: a
   member sends the program on) *)
let cluster_add c address = admin_leader c ("cluster add " ^ address)

(* member [name] leaves (the leader too: it hands its leadership over); Ok once the change is committed *)
let cluster_remove c name = admin_leader c ("cluster remove " ^ name)

(* the members as the server connected to sees them: ("member.NAME", "voter|learner, ..."), the leader, the change
   under way *)
let cluster_status c = admin c "cluster status"

(* a single server grown into a Raft cluster of one: it stops cleanly and starts again as its leader *)
let cluster_init c = admin c "cluster init"

(* the kind a property of the database links to, from the facts of the property thing (a Get) *)
let link_of_via call db p =
  match call (Wire.Get { db = db.handle; thing = p }) with
  | Wire.Facts f ->
    let one q = List.find_map (fun (q', (x : Value.t)) -> match x with Text s when q' = q -> Some s | _ -> None) f.facts in
    Ok
      (match one Schema.p_to with
       | None -> None
       | Some kind -> Some { Schema.kind; on_delete = Option.value ~default:Schema.Refuse (Option.bind (one Schema.p_delete) Schema.on_delete_of) })
  | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Get" })

(* the property a property of the database is ordered within, from the facts of the property thing (a Get) *)
let within_of_via call db p =
  match call (Wire.Get { db = db.handle; thing = p }) with
  | Wire.Facts f -> Ok (List.find_map (fun (q, (x : Value.t)) -> match x with Link p1 when q = Schema.p_within -> Some p1 | _ -> None) f.facts)
  | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Get" })

(* the language a property of the database is searchable in, from the facts of the property thing (a Get) *)
let search_of_via call db p =
  match call (Wire.Get { db = db.handle; thing = p }) with
  | Wire.Facts f -> Ok (List.find_map (fun (q, (x : Value.t)) -> match x with Text l when q = Schema.p_search -> Some l | _ -> None) f.facts)
  | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Get" })

(* the days a property of the database is kept, from the facts of the property thing (a Get) *)
let keep_of_via call db p =
  match call (Wire.Get { db = db.handle; thing = p }) with
  | Wire.Facts f -> Ok (List.find_map (fun (q, (x : Value.t)) -> match x with Int d when q = Schema.p_keep -> Some d | _ -> None) f.facts)
  | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Get" })

(* Is a property of a database at the server a link to another database (cepheus/outside)? *)
let outside_of_via call db p =
  match call (Wire.Get { db = db.handle; thing = p }) with
  | Wire.Facts f -> Ok (List.exists (fun (q, (x : Value.t)) -> q = Schema.p_outside && x = Bool true) f.facts)
  | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "an unexpected reply to Get" })

let link_of c = link_of_via (read_call c)
let within_of c = within_of_via (read_call c)
let search_of c = search_of_via (read_call c)
let keep_of c = keep_of_via (read_call c)
let outside_of c = outside_of_via (read_call c)

(* How a declaration reaches the server: [Client]'s own calls on a connection no other code reads yet (Connect's), or
   those of a connection shared by a program's fibers (the Cesia binding's Declare); one code path declares for both. *)
type via = {
  vcall : Wire.request -> Wire.reply;  (* a read, sent again as it is *)
  vfind : db -> Question.item list -> Top.order -> Query.t -> (Value.t array list, error) result;
  vwrite : db -> why:string -> Resolve.op list -> (unit, error) result;
  vopen : local:bool -> string -> (db, error) result;
  vspoken : unit -> int;  (* the protocol the server speaks now *)
}

(* The schema of a database read at the server: the facts of its schema things (Migrate.schema_props, a Find each),
   made a view that holds them (Migrate.mirror). [Ok None] when no property ever changed (no cepheus/was) and [only]
   asks for that case alone, or the server knows no change of the schema (an older one). *)
let schema_mirror_via ?(only = false) via db =
  let find query extra order =
    match if unknown_there (via.vspoken ()) query then Ok [] else via.vfind db extra order query with
    | Ok rows -> rows
    | Error e -> raise (Migrate.Failed { code = e.code; message = e.message })
  in
  match find { Query.vars = 2; where = [ { e = Var 0; p = Schema.p_was; v = Var 1 } ]; ranges = [] } [] Top.none with
  | exception Migrate.Failed _ -> Ok None
  | [] when only -> Ok None
  | _ -> (
    match Migrate.read_schema ~find with
    | Ok v -> Ok (Some v)
    | Error f -> Error { code = f.code; message = f.message }
    | exception Migrate.Failed f -> Error { code = f.code; message = f.message })

(* the properties' ids for these names, declaring the missing ones in one write (as Cepheus.declare): the schema is
   read with Open again, and a declaration that lost a race for an id is made again without the ids it tried. Open
   lists the properties only: an id held by a rule (a schema thing too) is found by that conflict, and skipped.
   [links]: (name, link) of link properties that name a kind, declared in the same write (Resolve.link_ops); the kind
   an existing one names is read from its facts. *)
(* a name renamed, dropped or given another type by a change of the schema: what became of it, from the schema's
   history (Resolve.declare on its mirror), rather than a new, empty property; read only when a name is new to the
   database or declared otherwise *)
let history via db (props : Schema.prop list) =
  if not (List.exists (fun (d : Schema.prop) -> match prop db d.name with None -> true | Some p -> List.assoc p db.props <> d) props) then None
  else
    match schema_mirror_via ~only:true via db with
    | Ok (Some v) -> (match Resolve.declare v props with Error m -> Some m | Ok _ -> None)
    | _ -> None

let rec declare_via ?(avoid = []) ?(links = []) ?(withins = []) ?(searches = []) ?(keeps = []) ?(outside = []) via name (props : Schema.prop list) =
  match via.vopen ~local:false name with
  | Error e -> Error e
  | Ok db -> (
    match if avoid = [] then history via db props else None with
    | Some m -> Error { code = "invalid"; message = m }
    | None -> declared ~avoid ~links ~withins ~searches ~keeps ~outside via name db props)

and declared ~avoid ~links ~withins ~searches ~keeps ~outside via name db (props : Schema.prop list) =
    let used = avoid @ List.map fst db.props in
    let next = ref Schema.first_prop and ops = ref [] and ids = ref [] and bad = ref None in
    (* past the last number: schema full (every number held, by the properties Open lists and the rest by rules) *)
    let full what =
      let properties = List.length (List.filter (fun (p, _) -> p >= Schema.first_prop) db.props) in
      Schema.full_message { Schema.properties; rules = Schema.room - properties; free = 0 } what
    in
    let free what =
      while List.mem !next used do incr next done;
      if !next >= Schema.first_thing then (if !bad = None then bad := Some { code = "invalid"; message = full what }; None)
      else begin
        let p = !next in
        incr next;
        Some p
      end
    in
    List.iter
      (fun (d : Schema.prop) ->
        match prop db d.name with
        | Some p ->
          let cur = List.assoc p db.props in
          if cur.typ <> d.typ || cur.many <> d.many || cur.unique <> d.unique then
            bad := Some { code = "invalid"; message = d.name ^ " is declared already as another kind of property: its type changes by a Migrate" };
          ids := p :: !ids
        | None -> (
          match free d.name with
          | None -> ids := 0 :: !ids
          | Some p ->
            ids := p :: !ids;
            ops := Resolve.Expect (p, Schema.p_name, None) :: !ops;
            List.iter (fun (e, q, x) -> ops := Resolve.Add (e, q, x) :: !ops) (Schema.facts p d)))
      props;
    (* the links: by the id each name has now (in the database, or in this write) *)
    let id_of n = List.assoc n (List.combine (List.map (fun (d : Schema.prop) -> d.name) props) (List.rev !ids)) in
    let fresh p = List.exists (function Resolve.Expect (q, r, None) -> q = p && r = Schema.p_name | _ -> false) !ops in
    let named = List.map (fun (n, l) -> id_of n, n, l) links in
    let current = Hashtbl.create 4 in
    let read_links =
      List.fold_left
        (fun acc (p, _, _) ->
          match acc with
          | Error _ -> acc
          | Ok () when fresh p -> Hashtbl.replace current p None; acc
          | Ok () -> (match link_of_via via.vcall db p with Ok l -> Hashtbl.replace current p l; Ok () | Error e -> Error e))
        (Ok ()) named
    in
    let lops =
      match !bad, read_links with
      | Some e, _ | None, Error e -> Error e
      | None, Ok () -> (
        match Resolve.link_ops (fun p -> Option.join (Hashtbl.find_opt current p)) named with
        | Ok l -> Ok l
        | Error m -> Error { code = "invalid"; message = m })
    in
    (* the pairs (p2 within p1, by name), likewise: the p1 an existing p2 is within read from its facts *)
    let wops =
      match lops with
      | Error e -> Error e
      | Ok _ -> (
        let named = List.map (fun (n2, n1) -> id_of n2, n2, id_of n1, n1) withins in
        let current = Hashtbl.create 4 in
        let read =
          List.fold_left
            (fun acc (p2, _, _, _) ->
              match acc with
              | Error _ -> acc
              | Ok () when fresh p2 -> Hashtbl.replace current p2 None; acc
              | Ok () -> (match within_of_via via.vcall db p2 with Ok w -> Hashtbl.replace current p2 w; Ok () | Error e -> Error e))
            (Ok ()) named
        in
        let name_of p = match List.find_opt (fun (q, _) -> q = p) db.props with Some (_, d) -> d.Schema.name | None -> string_of_int p in
        match read with
        | Error e -> Error e
        | Ok () -> (
          match Resolve.within_ops (fun p -> Option.map (fun p1 -> p1, name_of p1) (Option.join (Hashtbl.find_opt current p))) named with
          | Ok l -> Ok l
          | Error m -> Error { code = "invalid"; message = m }))
    in
    (* the searchable properties (by name, with their languages), likewise: an existing one's language read from its
       facts; a server older than protocol 11 knows no cepheus/search *)
    let sops =
      match wops with
      | Error e -> Error e
      | Ok _ when searches <> [] && via.vspoken () < 11 -> Error { code = "invalid"; message = no_match (via.vspoken ()) }
      | Ok _ -> (
        let named = List.map (fun (n, l) -> let p = id_of n in p, n, (List.find (fun (d : Schema.prop) -> d.name = n) props).typ, l) searches in
        let current = Hashtbl.create 4 in
        let read =
          List.fold_left
            (fun acc (p, _, _, _) ->
              match acc with
              | Error _ -> acc
              | Ok () when fresh p -> Hashtbl.replace current p None; acc
              | Ok () -> (match search_of_via via.vcall db p with Ok l -> Hashtbl.replace current p l; Ok () | Error e -> Error e))
            (Ok ()) named
        in
        match read with
        | Error e -> Error e
        | Ok () -> (
          match Resolve.search_ops (fun p -> Option.join (Hashtbl.find_opt current p)) named with
          | Ok l -> Ok l
          | Error m -> Error { code = "invalid"; message = m }))
    in
    (* the retentions (by name, in days: cepheus/keep, Cepheus.keep), likewise: a property kept other days changes to
       these (one-valued); a server older than protocol 12 knows no cepheus/keep *)
    let kops =
      match sops with
      | Error e -> Error e
      | Ok _ when keeps <> [] && via.vspoken () < 12 -> Error { code = "invalid"; message = no_erase (via.vspoken ()) }
      | Ok _ ->
        List.fold_left
          (fun acc (n, d) ->
            match acc with
            | Error _ -> acc
            | Ok l when d < 1 -> ignore l; Error { code = "invalid"; message = Printf.sprintf "%s: a retention is 1 day or more, not %d" n d }
            | Ok l -> (
              let p = id_of n in
              match if fresh p then Ok None else keep_of_via via.vcall db p with
              | Error e -> Error e
              | Ok (Some d') when d' = d -> Ok l
              | Ok old -> Ok (Resolve.Add (p, Schema.p_keep, Int d) :: Resolve.Expect (p, Schema.p_keep, Option.map (fun x -> Value.Int x) old) :: l)))
          (Ok []) keeps
    in
    (* the links that name a thing of another database (by name: cepheus/outside), likewise: one marked already is
       left; a server older than protocol 15 knows no cepheus/outside *)
    let oops =
      match kops with
      | Error e -> Error e
      | Ok _ when outside <> [] && via.vspoken () < 15 -> Error { code = "invalid"; message = no_outside (via.vspoken ()) }
      | Ok _ ->
        List.fold_left
          (fun acc n ->
            match acc with
            | Error _ -> acc
            | Ok l -> (
              let p = id_of n in
              match if fresh p then Ok false else outside_of_via via.vcall db p with
              | Error e -> Error e
              | Ok true -> Ok l
              | Ok false -> Ok (Resolve.Add (p, Schema.p_outside, Bool true) :: l)))
          (Ok []) outside
    in
    let lops =
      match lops, wops, sops, kops, oops with
      | Ok l, Ok w, Ok s, Ok k, Ok o -> Ok (l @ w @ s @ List.rev k @ List.rev o)
      | (Error e, _, _, _, _) | (_, Error e, _, _, _) | (_, _, Error e, _, _) | (_, _, _, Error e, _) | (_, _, _, _, Error e) -> Error e
    in
    match lops with
    | Error e -> Error e
    | Ok lops -> (
      let all = List.rev_append !ops lops in
      if all = [] then Ok (db, List.rev !ids)
      else
        match via.vwrite db ~why:"cepheus: declare" all with
        | Ok () -> ( match via.vopen ~local:true name with Ok db -> Ok (db, List.rev !ids) | Error e -> Error e)
        | Error { code = "conflict"; _ } ->
          let tried = List.filter_map (function Resolve.Expect (p, q, None) when q = Schema.p_name -> Some p | _ -> None) !ops in
          declare_via ~avoid:(tried @ avoid) ~links ~withins ~searches ~keeps ~outside via name props
        | Error e -> Error e)

(* the transport of a connection no other code reads (Client's own calls) *)
let via_of c =
  { vcall = read_call c;
    vfind = (fun db extra order q -> Result.map snd (find c db ~extra ~order q));
    vwrite = (fun db ~why ops -> Result.map ignore (write c db ~why ops));
    vopen = (fun ~local name -> open_db ~local c name);
    vspoken = (fun () -> c.spoken) }

let schema_mirror ?only c db = schema_mirror_via ?only (via_of c) db

let declare ?avoid ?links ?withins ?searches ?keeps ?outside c name props =
  declare_via ?avoid ?links ?withins ?searches ?keeps ?outside (via_of c) name props

(* ---- live questions ----
   A watch at the server: [watch] sends it, [next_push] gives its messages in order: the answer (or same), then the
   changes; [Ended] once the server ends it ("lagging": watch again from the group of the last message). On the
   server's machine a program watches its follower instead (Follower.hub, Live.subscribe): no network at all. *)

type pushed = Pushed of Wire.push | Ended of error

let watch c db ?(select = Wire.Give [||]) ?(from = 0) ?(extra = []) ?(order = Top.none) ?timeout query =
  let ms = timeout_ms timeout in
  if extra <> [] && c.spoken < 2 then invalid_arg older;
  if order <> Top.none && c.spoken < 5 then invalid_arg (no_sorted_watch c.spoken);
  if ms > 0 && c.spoken < 6 then invalid_arg (no_timeout c.spoken);
  if c.spoken < 7 && Wire.needs_7 extra then invalid_arg (no_less c.spoken);
  if c.spoken < 9 && Wire.needs_9 extra select then invalid_arg (no_report c.spoken);
  if c.spoken < 10 && Wire.needs_10 select then invalid_arg (no_window c.spoken);
  if c.spoken < 16 && Wire.needs_16 extra then invalid_arg (no_formula c.spoken);
  if List.length query.where > Wire.max_patterns then invalid_arg (too_many_patterns query);
  let id = send c (Wire.Watch { db = db.handle; query; select; from; wextra = extra; worder = order; wtimeout = ms }) in
  flush c;
  id

(* the next message of watch [id], its frames joined *)
let rec next_push c id =
  let fs = List.rev (Option.value (Hashtbl.find_opt c.early id) ~default:[]) in
  let rec split acc = function
    | ((_, f, _) as x) :: rest -> if f land Wire.f_more = 0 then Some (List.rev (x :: acc), rest) else split (x :: acc) rest
    | [] -> None
  in
  match split [] fs with
  | Some (mine, rest) -> (
    if rest = [] then Hashtbl.remove c.early id else Hashtbl.replace c.early id (List.rev rest);
    match mine with
    | [ (k, f, b) ] when f land Wire.f_error <> 0 -> (
      match decode k f b with Wire.Err e -> Ended { code = e.code; message = e.message } | _ -> Ended { code = "protocol"; message = "a watch's end" })
    | _ ->
      let parts =
        List.map (fun (_, _, b) -> try Wire.get_push (Codec.reader b 0 (Bytes.length b)) with Codec.Short -> raise (Broken "a push does not decode")) mine
      in
      Pushed (List.fold_left Wire.join_push (List.hd parts) (List.tl parts)))
  | None ->
    let id', kind, flags, body = next_frame c in
    if id' = 0 && flags land Wire.f_error <> 0 then
      raise (Broken (match decode kind flags body with Wire.Err e -> e.code ^ ": " ^ e.message | _ -> "the server closed the connection"));
    let prev = Option.value (Hashtbl.find_opt c.early id') ~default:[] in
    Hashtbl.replace c.early id' ((kind, flags, body) :: prev);
    next_push c id

let unwatch c id = match call c (Wire.Unwatch id) with Wire.Unwatched -> Ok () | r -> Error (match result r with Error e -> e | Ok _ -> { code = "protocol"; message = "Unwatch" })

(* the hub of this program's live questions on a database it follows here: None when it is read at the server *)
let local_hub c db = match local_view c db with Some _ -> Option.bind db.local Follower.hub | None -> None
