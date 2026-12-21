(* The server's RDF requests (protocol 16): RdfLoad, a document loaded into a database or a Suppose view in groups,
   resumable, its record kept (Rdf_load.load_document_via), its bytes coming in Pieces; RdfDump, a database's or a
   view's RDF (Rdf_dump) in Data frames. Installed in Core by the command's main ([install]): a library apart, so that
   the server's library, whose client side Cesia's engine links, links no loader.

   A load's parser reads the bytes as they come: once it has read every piece come so far it waits (the effect
   Starved), its connection's thread goes on reading frames, and the next piece wakes it where it stopped (Effect.Deep:
   the same thread, no thread of its own). So a document of any size is read in bounded memory: one piece, the
   parser's buffer, one group. *)

open Cepheus
open Cepheus_server
open Cepheus_rdf

type _ Effect.t += Starved : unit Effect.t

(* the connection ended, or its token lost its right to write, before the document's last byte: answered already *)
exception Cut

(* a load stopped by what its pieces say (code, message) *)
exception Refused_now of string * string

let max_group = 1_000_000

(* where a load or a dump reads and writes: the database (its writes through its writer, waited for) or a view *)
let backend c (t : Core.rdf_target) : Rdf_map.backend =
  let view () = match t.tview with Some h -> Core.view_state h | None -> t.tdb.view () in
  let write ~why ops : (Cepheus.receipt, Cepheus.error) result =
    match t.tview with
    | Some h -> ( try Core.view_resolve h ~by:0 ~why ops with Pages.Unreadable m -> Error (Damaged m))
    | None -> Core.write_wait c t.tdb ~why ops
  in
  let rec declare ?(tries = 8) props =
    match Resolve.declare (view ()) props with
    | Error m -> Error (Invalid m)
    | Ok (ids, []) -> Ok ids
    | Ok (ids, ops) -> (
      match write ~why:"cepheus: declare" ops with
      | Ok _ -> Ok ids
      | Error (Conflict _) when tries > 0 -> declare ~tries:(tries - 1) props
      | Error e -> Error e)
  in
  { view; write; declare = (fun p -> declare p); define = (fun _ -> Error (Invalid "an RDF load defines no rules")) }

let engine_err c ~id ~kind e =
  let code, m = Wire.code_of_error e in
  Core.err c ~id ~kind code "%s" (if code = "io" then Core.hidden c ~id ~kind m else m)

let load_err c ~id ~kind = function
  | Rdf_load.Syntax { line; col; msg } -> Core.err c ~id ~kind "syntax" "line %d, column %d: %s" line col msg
  | Refused e -> engine_err c ~id ~kind e
  | Failed m -> Core.err c ~id ~kind "invalid" "%s" m

(* RdfLoad's first frame: checked, then the load run until it has read every byte come (its first piece), the rest
   fed by the Pieces (Core's feeds) *)
(* The loads running, by their database (or a connection's view) and digest, with the connection that runs each: a
   document loads once at a time, as two loads of it would each write its blank nodes. A load sent again after a
   broken connection waits for the first: that one is cut when its connection's end is read, after the pieces it had. *)
let running : (string * int * int * string, int) Hashtbl.t = Hashtbl.create 8
let running_m = Mutex.create ()

(* the right to load [key] on connection [cid]: at once, after the load running ends (up to [wait] s), or an error *)
let take key ~cid ~wait =
  let deadline = Unix.gettimeofday () +. wait in
  let rec go () =
    Mutex.lock running_m;
    match Hashtbl.find_opt running key with
    | None -> Hashtbl.replace running key cid; Mutex.unlock running_m; Ok ()
    | Some c when c = cid -> Mutex.unlock running_m; Error "this connection is loading the same document already"
    | Some _ ->
      Mutex.unlock running_m;
      if Unix.gettimeofday () > deadline then Error (Printf.sprintf "another connection is loading the same document (waited %.0f s)" wait)
      else (Thread.delay 0.01; go ())
  in
  go ()

let leave key = Mutex.lock running_m; Hashtbl.remove running key; Mutex.unlock running_m

let load c ~id ~more (t : Core.rdf_target) (req : Wire.request) =
  let kind = Wire.k_rdf_load in
  match req with
  | Wire.RdfLoad l -> (
    let refuse code fmt = Printf.ksprintf (fun m -> Core.err c ~id ~kind code "%s" m) fmt in
    (* "owl": the document's first piece shows its syntax (Protégé's .owl: OWL/XML, functional or RDF/XML) *)
    match Rdf.syntax_of_document l.syntax (lazy l.data) with
    | None -> refuse "invalid" "no RDF syntax %S: nt, nq, ttl, trig, xml, jsonld, ofn, owx or owl" l.syntax
    | Some syntax -> (
      let opt = Rdf_load.default syntax in
      if Origin.has_marker l.why then refuse "invalid" "a why may not start with the server's marker"
      else if l.group < 0 || l.group > max_group then refuse "invalid" "a group of %d triples: 1 to %d (0: the server's 250,000)" l.group max_group
      else if String.length l.digest < 8 || String.length l.digest > 64 then refuse "invalid" "a document's digest has 8 to 64 characters"
      else if String.length l.data > l.size then refuse "invalid" "more bytes than the document's size (%d)" l.size
      else if syntax = Rdf.Jsonld && l.size > opt.max_json then
        refuse "too_large" "a JSON-LD document of %d bytes, past the %d it may hold (it is read whole): N-Quads or Turtle load in bounded memory" l.size opt.max_json
      else
        let replaces =
          match l.replaces with
          | None -> Ok None
          | Some r -> (
            match Core.history_source t.tdb with
            | Some h -> Ok (Some (r, h))
            | None -> Error (Printf.sprintf "%s keeps no history on this server: a new version needs its old one's groups" t.tdb.name))
        in
        let key = match t.tview with None -> t.tdb.name, -1, 0, l.digest | Some _ -> t.tdb.name, c.Core.cid, l.db, l.digest in
        match replaces, (match replaces with Ok _ -> take key ~cid:c.cid ~wait:60. | Error _ -> Ok ()) with
        | Error m, _ -> refuse "invalid" "%s" m
        | Ok _, Error m -> refuse "busy" "%s" m
        | Ok replaces, Ok () -> (
          let b = backend c t in
          match Rdf_map.setup_via b with
          | Error e -> leave key; engine_err c ~id ~kind e
          | Ok vo ->
            let graphs = match l.graphs with "keep" -> Rdf_load.Keep | "merge" -> Merge | g -> Into g in
            let opt = { opt with base = l.base; graphs; why = l.why; group = (if l.group = 0 then opt.group else l.group) } in
            (* the pieces come and not yet read, the one being read, the bytes come *)
            let q = Queue.create () and cur = ref "" and pos = ref 0 and last = ref (not more) and got = ref (String.length l.data) in
            Queue.push l.data q;
            let k = ref None in
            let rec fill buf o n =
              if !pos < String.length !cur then begin
                let m = min n (String.length !cur - !pos) in
                Bytes.blit_string !cur !pos buf o m;
                pos := !pos + m;
                m
              end
              else
                match Queue.take_opt q with
                | Some s -> cur := s; pos := 0; fill buf o n
                | None -> if !last then 0 else (Effect.perform Starved; fill buf o n)
            in
            let run () = Rdf_load.load_document_via b vo opt ?name:l.name ?replaces ~digest:l.digest ~size:l.size (Rdf_src.of_fill fill) in
            let resume f = match !k with Some kk -> k := None; f kk | None -> () in
            let push data ~more =
              resume (fun kk ->
                  got := !got + String.length data;
                  (* G16 at each piece: a token whose right to write went meanwhile ends its load (answered there) *)
                  if Core.rdf_target c ~id ~kind l.db ~write:true = None then Effect.Deep.discontinue kk Cut
                  else if !got > l.size then Effect.Deep.discontinue kk (Refused_now ("invalid", Printf.sprintf "more bytes than the document's size (%d)" l.size))
                  else if (not more) && !got <> l.size then
                    Effect.Deep.discontinue kk (Refused_now ("invalid", Printf.sprintf "the document's bytes are %d, not its size (%d)" !got l.size))
                  else begin
                    Queue.push data q;
                    if not more then last := true;
                    Effect.Deep.continue kk ()
                  end)
            in
            let stop () = resume (fun kk -> Effect.Deep.discontinue kk Cut) in
            if (not more) && !got <> l.size then (leave key; refuse "invalid" "the document's bytes are %d, not its size (%d)" !got l.size)
            else begin
              Hashtbl.replace c.feeds id { Core.push; stop };
              Effect.Deep.match_with run ()
                { retc =
                    (fun r ->
                      Hashtbl.remove c.feeds id;
                      leave key;
                      match r with
                      | Ok (o : Rdf_load.outcome) ->
                        Core.reply c ~id ~kind
                          (Wire.RdfLoaded { load = o.thing; triples = o.written; skipped = o.skipped; groups = o.doc_groups; outside = o.outside })
                      | Error (e, _) -> load_err c ~id ~kind e);
                  exnc =
                    (fun e ->
                      Hashtbl.remove c.feeds id;
                      leave key;
                      match e with
                      | Cut -> ()
                      | Refused_now (code, m) -> Core.err c ~id ~kind code "%s" m
                      | Pages.Unreadable m -> Core.err c ~id ~kind "damaged" "%s" m
                      | Resolve.Fail e -> engine_err c ~id ~kind (Engine.of_resolve e)
                      | e -> raise e);
                  effc =
                    (fun (type a) (e : a Effect.t) ->
                      match e with
                      | Starved -> Some (fun (kk : (a, unit) Effect.Deep.continuation) -> k := Some kk)
                      | _ -> None) }
            end)))
  | _ -> ()

(* RdfDump: the RDF of a database or a view, its bytes in frames of about a MiB; RdfLoads: its loads' records *)
let dump c ~id (t : Core.rdf_target) (req : Wire.request) =
  let kind = Wire.k_rdf_dump in
  match req with
  | Wire.RdfLoads _ ->
    let v = match t.tview with Some h -> Core.view_state h | None -> t.tdb.view () in
    let rs = match Rdf_map.vocab_of v with Some vo -> Rdf_load.records v vo | None -> [] in
    Core.reply c ~id ~kind:Wire.k_rdf_loads
      (Wire.Records
         (List.map
            (fun (r : Rdf_load.record) ->
              { Wire.load = r.load; name = r.name; ontology = r.ontology; version = r.version; imports = r.imports; groups = r.groups; digest = r.digest })
            rs))
  | Wire.RdfDump r -> (
    match Rdf.syntax_of_name r.syntax with
    | None -> Core.err c ~id ~kind "invalid" "no RDF syntax %S: nt, nq, ttl, trig, xml, jsonld, ofn, owx or owl" r.syntax
    | Some syntax -> (
      let v = match t.tview with Some h -> Core.view_state h | None -> t.tdb.view () in
      let b = Buffer.create 65536 in
      match Rdf_map.vocab_of v with
      | None -> Core.send_body c ~id ~kind ~flags:0 b
      | Some vo -> (
        let out s =
          Buffer.add_string b s;
          if Buffer.length b >= Core.chunk then begin
            Core.send_body c ~id ~kind ~flags:Wire.f_more b;
            Buffer.clear b;
            c.flush ();
            if c.gone () then raise Exit
          end
        in
        let header = Rdf_load.document_header v vo in
        match Rdf_dump.dump ~derived:r.derived ?things:(if r.things = [] then None else Some r.things) v vo (Rdf_out.writer ?header syntax out) with
        | _ -> Core.send_body c ~id ~kind ~flags:0 b
        | exception Exit -> ()
        | exception Rdf_out.Unwritable m -> Core.err c ~id ~kind "invalid" "%s" m
        | exception Pages.Unreadable m -> Core.err c ~id ~kind "damaged" "%s" m)))
  | _ -> ()

(** Installs the RDF requests' handlers in the server (Core.rdf): RdfLoad and RdfDump are refused until then *)
let install () = Atomic.set Core.rdf (Some { Core.rdf_load = load; rdf_dump = dump })
