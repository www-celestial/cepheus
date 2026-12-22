(* The server's RDF requests (protocol 16): RdfLoad, a document loaded into a database or a Suppose view in groups,
   resumable, its record kept (Rdf_load.load_document_via), its bytes coming in Pieces; RdfDump, a database's or a
   view's RDF (Rdf_dump) in Data frames; RdfLoads, its loads' records; Module, the ⊥-module of a signature
   (Rdf_module). Installed in Core by the command's main ([install]): a library apart, so that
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

(* BLAKE2b of 128 bits read piece by piece, as the document's bytes come: the runtime's own functions, those of
   Digest.BLAKE128, which the standard library gives only for a whole string *)
module Blake = struct
  type state

  external create : int -> string -> state = "caml_blake2_create"
  external update : state -> bytes -> int -> int -> unit = "caml_blake2_update"
  external final : state -> int -> string = "caml_blake2_final"

  let add st s = update st (Bytes.unsafe_of_string s) 0 (String.length s)

  (* Client.rdf_digest's form: the first 16 hexadecimal digits *)
  let digest st = String.sub (Digest.BLAKE128.to_hex (final st 16)) 0 16
end

(* a digest as a client gives it: 16 lowercase hexadecimal digits *)
let digest_ok d = String.length d = 16 && String.for_all (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) d

let max_group = 1_000_000

(* the loads a connection runs at once (their pieces still coming) *)
let max_loads = 2

(* where a load or a dump reads and writes: the database (its writes through its writer, waited for) or a view *)
let backend c (t : Core.rdf_target) : Rdf_map.backend =
  let view () = match t.tview with Some h -> Core.view_state h | None -> t.tdb.view () in
  let write ~why ops : (Cepheus.receipt, Cepheus.error) result =
    match t.tview with
    | Some h -> ( try Core.view_resolve c h ~by:0 ~why ops with Pages.Unreadable m -> Error (Damaged m) | Core.View_full m -> raise (Refused_now ("too_large", m)))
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

(* a reply in parts, each a frame, all but the last with the flag more (the client joins them, Client.join) *)
let send_parts c ~id ~kind parts =
  let rec go = function
    | [] -> ()
    | p :: rest ->
      let b = Buffer.create 4096 in
      Wire.put_reply b p;
      Core.send_body c ~id ~kind ~flags:(if rest = [] then 0 else Wire.f_more) b;
      go rest
  in
  go parts

(* a list cut into pieces of about [bytes] (each item's [size] counted), none empty but when the list is *)
let pieces ~bytes ~size l =
  let rec go acc cur n = function
    | [] -> List.rev (if cur = [] && acc <> [] then acc else List.rev cur :: acc)
    | x :: rest -> let k = size x in if cur <> [] && n + k > bytes then go (List.rev cur :: acc) [ x ] k rest else go acc (x :: cur) (n + k) rest
  in
  go [] [] 0 l

(* RdfLoaded's reply: its groups in parts of about a MiB (a load of small groups has many) *)
let loaded_parts (o : Rdf_load.outcome) =
  match pieces ~bytes:Core.chunk ~size:(fun _ -> 10) o.doc_groups with
  | [] | [ _ ] -> [ Wire.RdfLoaded { load = o.thing; triples = o.written; skipped = o.skipped; groups = o.doc_groups; outside = o.outside } ]
  | first :: rest ->
    Wire.RdfLoaded { load = o.thing; triples = o.written; skipped = o.skipped; groups = first; outside = o.outside }
    :: List.map (fun gs -> Wire.RdfLoaded { load = o.thing; triples = o.written; skipped = o.skipped; groups = gs; outside = [] }) rest

let send_loaded c ~id ~kind o = send_parts c ~id ~kind (loaded_parts o)

(* Records' reply in parts of about a MiB: a record of many groups cut into several of the same load, the client
   joins them back *)
let records_parts (rs : Wire.rdf_record list) =
  let opt = function Some s -> String.length s | None -> 0 in
  let cut (r : Wire.rdf_record) =
    match pieces ~bytes:(Core.chunk / 2) ~size:(fun _ -> 10) r.groups with
    | [] | [ _ ] -> [ r ]
    | first :: rest -> { r with groups = first } :: List.map (fun gs -> { r with groups = gs; imports = [] }) rest
  in
  let size (r : Wire.rdf_record) =
    64 + opt r.name + opt r.ontology + opt r.version + String.length r.digest + List.fold_left (fun n s -> n + 8 + String.length s) 0 r.imports + (10 * List.length r.groups)
  in
  match pieces ~bytes:Core.chunk ~size (List.concat_map cut rs) with
  | [] | [ _ ] -> [ Wire.Records rs ]
  | parts -> List.map (fun l -> Wire.Records l) parts

let send_records c ~id rs = send_parts c ~id ~kind:Wire.k_rdf_loads (records_parts rs)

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
      else if more && Hashtbl.length c.feeds >= max_loads then refuse "too_large" "a connection runs %d loads at once at most: wait for one to end" max_loads
      else if not (digest_ok l.digest) then refuse "invalid" "a document's digest is 16 lowercase hexadecimal digits (BLAKE2b's first, Client.rdf_digest)"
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
          (* the groups this run writes, for a document whose bytes do not give its digest *)
          let mine = ref [] in
          let b0 = backend c t in
          let b = { b0 with write = (fun ~why ops -> let r = b0.write ~why ops in (match r with Ok rc -> mine := rc.group :: !mine | Error _ -> ()); r) } in
          let hash = Blake.create 16 "" in
          Blake.add hash l.data;
          (* a view keeps no history of its own: a load made in it (its groups after the view's start) has no old
             version to read, the journal's groups of those numbers being the database's *)
          let made_in_view vo =
            match l.replaces, t.tview with
            | Some r, Some h ->
              List.exists (fun (x : Rdf_load.record) -> x.load = r && List.exists (fun g -> g > h.hfrom) x.groups) (Rdf_load.records (Core.view_state h) vo)
            | _ -> false
          in
          match Rdf_map.setup_via b with
          | Error e -> leave key; engine_err c ~id ~kind e
          | Ok vo when made_in_view vo ->
            leave key;
            refuse "invalid" "load %d was made in this view, which keeps no history of its own: load its new version without replaces"
              (Option.get l.replaces)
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
            (* the load, then the rest of the document read to its end (a load done already, or refused, reads no
               more of it), so that every byte is hashed: the digest is the server's, the client's a name to find
               the record by *)
            let run () =
              let r = Rdf_load.load_document_via b vo opt ?name:l.name ?replaces ~digest:l.digest ~size:l.size (Rdf_src.of_fill ~limit:Rdf_src.served fill) in
              let buf = Bytes.create 65536 in
              while fill buf 0 65536 > 0 do () done;
              r
            in
            (* a document whose bytes give another digest: refused, what this run wrote taken back *)
            let mismatch () =
              let d = Blake.digest hash in
              if d = l.digest then None
              else begin
                let back =
                  match !mine, t.tview, Core.history_source t.tdb with
                  | [], _, _ -> "nothing was written"
                  | _ :: _, Some _, _ -> "what it wrote stays in the view: close it"
                  | gs, None, Some src -> (
                    match History.revert src gs ~partial:true with
                    | Ok (ops, _) -> (match Core.write_wait c t.tdb ~why:(l.why ^ ": taken back") ops with Ok _ -> "its groups were taken back" | Error _ -> "its groups could not be taken back: revert them")
                    | Error _ -> "its groups could not be taken back: revert them")
                  | gs, None, None -> Printf.sprintf "its %d groups stay: revert them" (List.length gs)
                in
                Some (Printf.sprintf "the document's bytes give the digest %s, not %s: %s" d l.digest back)
              end
            in
            let resume f = match !k with Some kk -> k := None; f kk | None -> () in
            let push data ~more =
              resume (fun kk ->
                  got := !got + String.length data;
                  Blake.add hash data;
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
                      match mismatch (), r with
                      | Some m, _ -> Core.err c ~id ~kind "invalid" "%s" m
                      | None, Ok (o : Rdf_load.outcome) -> send_loaded c ~id ~kind o
                      | None, Error (e, _) -> load_err c ~id ~kind e);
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

(* Module's reply: one frame when it fits, else parts of about a MiB, each an Extracted holding whole texts of the
   lists and a slice of the triples' text, all but the last with the flag more; a text of a list too long for a frame
   by itself refuses it *)
let send_module c ~id (x : Wire.extracted) =
  let kind = Wire.k_module in
  let b = Buffer.create 4096 in
  Wire.put_reply b (Wire.Extracted x);
  if Buffer.length b + 32 <= Wire.max_frame then Core.send_body c ~id ~kind ~flags:0 b
  else
    match List.find_opt (fun s -> String.length s + 64 > Wire.max_frame) (x.signature @ x.axioms @ x.rules) with
    | Some s -> Core.err c ~id ~kind "too_large" "a module's axiom of %d bytes passes the frame limit of %d bytes" (String.length s) Wire.max_frame
    | None -> (
      let parts = ref [] and size = ref 0 in
      let empty = { Wire.signature = []; axioms = []; rules = []; text = None } in
      let cur = ref empty in
      let flush () = if !cur <> empty then (parts := !cur :: !parts; cur := empty; size := 0) in
      let add s f = if !size + String.length s + 16 > Core.chunk then flush (); size := !size + String.length s + 8; cur := f !cur in
      List.iter (fun s -> add s (fun p -> { p with signature = s :: p.signature })) x.signature;
      List.iter (fun s -> add s (fun p -> { p with axioms = s :: p.axioms })) x.axioms;
      List.iter (fun s -> add s (fun p -> { p with rules = s :: p.rules })) x.rules;
      cur := { !cur with signature = List.rev !cur.signature; axioms = List.rev !cur.axioms; rules = List.rev !cur.rules };
      parts := List.map (fun (p : Wire.extracted) -> { p with signature = List.rev p.signature; axioms = List.rev p.axioms; rules = List.rev p.rules }) !parts;
      (match x.text with
       | None -> ()
       | Some t ->
         let n = String.length t in
         let room = max 0 (Core.chunk - !size) in
         let first = min n room in
         cur := { !cur with text = Some (String.sub t 0 first) };
         let o = ref first in
         while !o < n do
           flush ();
           let k = min Core.chunk (n - !o) in
           cur := { empty with text = Some (String.sub t !o k) };
           size := k;
           o := !o + k
         done);
      flush ();
      let rec send = function
        | [] -> ()
        | p :: rest ->
          Buffer.clear b;
          Wire.put_reply b (Wire.Extracted p);
          Core.send_body c ~id ~kind ~flags:(if rest = [] then 0 else Wire.f_more) b;
          c.flush ();
          if not (c.gone ()) then send rest
      in
      send (List.rev !parts))

(* Module: the ⊥-module of a signature in a database or a view (Rdf_module), its things named by their IRIs *)
let extract c ~id (t : Core.rdf_target) (r : Wire.request) =
  let kind = Wire.k_module in
  match r with
  | Wire.Module r -> (
    let v = match t.tview with Some h -> Core.view_state h | None -> t.tdb.view () in
    match Option.map (fun s -> s, Rdf.syntax_of_name s) r.syntax with
    | Some (s, None) -> Core.err c ~id ~kind "invalid" "no RDF syntax %S: nt, nq, ttl, trig, xml, jsonld, ofn, owx or owl" s
    | syntax -> (
      let syntax = Option.bind syntax snd in
      match Rdf_map.vocab_of v with
      | None ->
        if r.things <> [] then Core.err c ~id ~kind "invalid" "thing %d has no IRI: the database holds no RDF" (List.hd r.things)
        else
          send_module c ~id
            { signature = List.sort_uniq compare r.signature; axioms = []; rules = []; text = Option.map (fun _ -> "") syntax }
      | Some vo -> (
        let iri e = match Rdf_map.term_of_thing v vo e with Rdf_term.Iri s -> Some s | _ -> None in
        match List.find_opt (fun e -> iri e = None) r.things with
        | Some e -> Core.err c ~id ~kind "invalid" "thing %d has no IRI" e
        | None -> (
          match
            let m = Rdf_module.module_of ~max:Rdf_out.max_owl_triples v vo ~signature:(r.signature @ List.filter_map iri r.things) ~data:r.data in
            { Wire.signature = m.signature; axioms = Rdf_module.axiom_texts m; rules = m.rules; text = Option.map (Rdf_module.text m) syntax }
          with
          | x -> send_module c ~id x
          | exception Owl_struct.Unprintable m -> Core.err c ~id ~kind "invalid" "%s" m
          | exception Rdf_out.Unwritable m -> Core.err c ~id ~kind "invalid" "%s" m
          | exception Rdf_out.Too_large m -> Core.err c ~id ~kind "too_large" "%s" m
          | exception Pages.Unreadable m -> Core.err c ~id ~kind "damaged" "%s" m))))
  | _ -> ()

(* RdfDump: the RDF of a database or a view, its bytes in frames of about a MiB; RdfLoads: its loads' records; Module:
   a ⊥-module (extract) *)
let dump c ~id (t : Core.rdf_target) (req : Wire.request) =
  let kind = Wire.k_rdf_dump in
  match req with
  | Wire.Module _ -> extract c ~id t req
  | Wire.RdfLoads _ ->
    let v = match t.tview with Some h -> Core.view_state h | None -> t.tdb.view () in
    let rs = match Rdf_map.vocab_of v with Some vo -> Rdf_load.records v vo | None -> [] in
    send_records c ~id
      (List.map
         (fun (r : Rdf_load.record) ->
           { Wire.load = r.load; name = r.name; ontology = r.ontology; version = r.version; imports = r.imports; groups = r.groups; digest = r.digest })
         rs)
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
        match Rdf_dump.dump ~derived:r.derived ?things:(if r.things = [] then None else Some r.things) v vo (Rdf_out.writer ~max:Rdf_out.max_owl_triples ?header syntax out) with
        | _ -> Core.send_body c ~id ~kind ~flags:0 b
        | exception Exit -> ()
        | exception Rdf_out.Unwritable m -> Core.err c ~id ~kind "invalid" "%s" m
        | exception Rdf_out.Too_large m -> Core.err c ~id ~kind "too_large" "%s" m
        | exception Pages.Unreadable m -> Core.err c ~id ~kind "damaged" "%s" m)))
  | _ -> ()

(** Installs the RDF requests' handlers in the server (Core.rdf): RdfLoad and RdfDump are refused until then *)
let install () = Atomic.set Core.rdf (Some { Core.rdf_load = load; rdf_dump = dump })
