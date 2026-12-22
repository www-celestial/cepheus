(* The wire protocol, versions 1 to 16. Version 2 adds the question's extension (Not, Or, In, Prefix, Sort, Limit,
   After: below), version 3 the files of the vault (Put, Piece, Load: below), version 4 the operation Incr (tag 4 of
   put_op), version 5 a Watch's Sort and Limit (its extension's order, which an older server refuses), version 6 a
   question's time (a Find's or a Watch's, after its extension), version 7 the operators Less, Less_or_equal and
   Optional (tags 6, 7 and 8 of put_item; a missing cell of a row is Value.missing, the link -2^62, which no thing
   has), version 8 the operation Delete (tag 5 of put_op) and the links that name a kind (the facts of cepheus/to and
   cepheus/delete, properties 7 and 8, in a Write), version 9 the aggregates of reports (Avg, Distinct, Values,
   Quantile, Variance and Stddev: tags 4 to 9 of put_select's aggregates) and Trunc (tag 9 of put_item), version 10
   the windows and Each (Over, tag 2 of put_select), version 11 the searches (Match, tag 10 of put_item) and the
   searchable properties (the facts of cepheus/search, property 10, in a Write), version 12 the operation Erase (tag 6
   of put_op) and the retention of a kind (the facts of cepheus/keep, property 12, in a Write), version 13 the times
   to live of a memory database's things (a Write's expire list, after its operations: Expire), version 14 Reads (a
   connection's reads served by any member of a Raft cluster, kind 18), version 15 the links that name a thing of
   another database (the facts of cepheus/outside, property 15, in a Write), version 16 Why (kind 19: the proofs of
   facts, Proofs, each node of a property the token may not read Hidden, past a number of nodes Cut) and the formulas
   of a question (Bind and Test, tags 11 and 12 of put_item: a formula as its canonical text, Expr), the views a
   connection holds (View, kind 20, and Unview, 21: a past group's view, read only, or a fork of the database where
   writes stay; its id, from 2^30 up, is named in place of a database in Get, Find, Watch, Why and Write), the history
   (Groups, kind 22, Revert, 23, Restore, 24), RDF documents in and out (RdfLoad, kind 25, its bytes in Pieces as a
   Put's, RdfDump, 26, and the loads' records, RdfLoads, 28) and the ⊥-module of a signature (Module, 27): a server
   speaks all sixteen, a program says in
   Hello the version it speaks, and against an older server a program speaks that server's version (Client.hello)
   and asks nothing that version lacks. A connection carries frames both ways:

     frame  = length u32 LE (the bytes after this field, at most 16 MiB) | id u32 LE | kind u8 | flags u8 | body
     flags  = bit 0: more (a reply in several frames: the rows of a Find), bit 1: error (the body is an error)

   A reply carries its request's id and kind; replies may come out of order (choice 7), matched by id. A value is
   coded alone by Value.encode (a tag byte, then varints and strings), as a value is everywhere one goes alone (the
   journal codes a group's values in columns, Group). *)

open Cepheus
module Ask = Question.Ask
module Top = Question.Top

let version = 16

(* the oldest version a server still speaks *)
let oldest = 1
let header = 10
let max_frame = 16 lsl 20

(* request kinds; a reply has its request's kind *)
let k_hello = 1
let k_open = 2
let k_get = 3
let k_find = 4
let k_write = 5
let k_ping = 6
let k_admin = 7

(* the follow stream (local readers, over the Unix socket only): Follow's reply carries the visibility page's and the
   runs' descriptors (SCM_RIGHTS), then the server pushes (request id 0) frames and runs *)
let k_follow = 8
let k_frame = 9
let k_runs = 10

(* live questions: Watch's reply is a stream of pushes on its id (an answer, or same, then changes), until Unwatch, or
   an error that ends it; the follow stream's Durable says up to which visibility number the frames are durable *)
let k_watch = 11
let k_unwatch = 12
let k_durable = 13

(* files (version 3): a Put (its description and its first bytes), then Pieces on the same id, each frame but the
   last with the flag more; the reply (on the Put's id and kind) is the receipt of the group that describes the file,
   written once its bytes are on the disk. A Load's reply is the bytes, in frames of the flag more but the last. *)
let k_put = 14
let k_piece = 15
let k_load = 16

(* the key of an owner destroyed: its files can no longer be read, anywhere their bytes went *)
let k_erase = 17

(* version 14: where the connection's reads may be served: 0 at the leader only (as before), 1 at any member of a Raft
   cluster, each read first waiting for an index the leader confirms (ReadIndex, Ongaro's thesis 6.4); its reply is a
   Status ("reads", "follower" or "leader": what the server will do) *)
let k_reads = 18

(* version 16: the proofs of facts (Why's reply, Proofs: each a node in preorder, below) *)
let k_why = 19

(* version 16: views held by a connection, and the history *)

(** The changes a Groups reply gives of each group: none, all of them (Cepheus.groups), or those of the filter's
    things (Cepheus.history) *)
type changes = Without | Whole | Of_things
let k_view = 20
let k_unview = 21
let k_groups = 22
let k_revert = 23
let k_restore = 24

(* version 16: an RDF document loaded at the server (its bytes in Pieces after it, as a Put's; the reply RdfLoaded),
   and a database's RDF (the reply's bytes in Data frames of the flag more but the last) *)
let k_rdf_load = 25
let k_rdf_dump = 26
let k_module = 27
let k_rdf_loads = 28

(** A load's record (RdfLoads' reply, Rdf_load.record): its thing, its name, its owl:Ontology IRI and version IRI, its
    owl:imports, the groups that wrote its facts, its digest *)
type rdf_record = {
  load : int;
  name : string option;
  ontology : string option;
  version : string option;
  imports : string list;
  groups : int list;
  digest : string;
}

(* the first id of a connection's views: no database's index reaches it *)
let view_base = 1 lsl 30

let f_more = 1
let f_error = 2

type agg =
  | Count
  | Sum of int
  | Min of int
  | Max of int
  | Avg of int  (** version 9: the mean, from the exact sum *)
  | Distinct of int  (** the number of different values of the variable (Cesia's Count(x), SQL's COUNT(DISTINCT x)) *)
  | Values of int  (** the different values, in Sort's order: the group's row once a value, its other cells repeated *)
  | Quantile of int * float * bool  (** the variable, the fraction p (0 to 1), discrete (one of the values) *)
  | Variance of int * bool  (** of the sample (n - 1), or of the population when true *)
  | Stddev of int * bool

(** A window of version 10: a column computed from the rows of the answer in Sort's order, within each group of
    Each (Window, docs/book/cesia.md "Windows"); its columns are those of the answer it is over, as Sort's keys. *)
type window =
  | Running of agg * int
      (** [Running (a, last)]: the aggregate [a] (Count, Sum c, Avg c, Min c or Max c: c a column of the answer) over
          the rows from the group's first to this one ([last] 0, SQL's ROWS UNBOUNDED PRECEDING), or over this row and
          the [last - 1] before it (ROWS BETWEEN last - 1 PRECEDING AND CURRENT ROW) *)
  | Rank of int * bool
      (** [Rank (keys, dense)]: the row's place, rows equal in the first [keys] keys of Sort sharing it: rank(), or
          dense_rank() when [dense] *)
  | Prev of int * int  (** [Prev (c, back)]: column c of the row [back] rows before this one in its group (lag) *)

type select =
  | Give of int array  (** the variables to give, in this order; empty: all of them *)
  | Group of int array * agg array  (** one row a distinct key: the key's variables, then the aggregates *)
  | Over of select * int array * window array
      (** version 10: the rows of a Give or a Group, each with its windows' columns after its own; [each]: columns of
          those rows (its keys), Limit and the windows then each group's (SQL's PARTITION BY, LATERAL ... LIMIT k) *)

type request =
  | Hello of { version : int; token : string; program : string; session : int }
  | Open of string
  | Get of { db : int; thing : int }
  | Find of { db : int; query : Query.t; select : select; extra : Ask.item list; order : Top.order; timeout : int }
      (** [extra]: Not, Or and In; [order]: Sort, Limit and After; with neither, the request is coded as before them;
          [timeout]: the milliseconds the program gives the question (version 6; 0: the server's question_timeout),
          coded after the extension when not 0 *)
  | Write of { db : int; serial : int; floor : int; by : int; why : string; ops : Resolve.op list; expire : (int * int) list }
      (* [expire] (version 13): (thing, seconds) pairs, a thing of the write's operations (a new one by its negative
         number) or one that exists; its time to live from the write's commit, taken away by a negative number of
         seconds. A memory database's only (Expiry). *)
  | Ping of string
  | Admin of string
  | Follow of int  (** a database: this connection becomes its follow stream *)
  | Watch of { db : int; query : Query.t; select : select; from : int; wextra : Ask.item list; worder : Top.order; wtimeout : int }
      (** the question kept answered; [from]: the group whose answer the program holds (0: none); [worder]: Sort and
          Limit (version 5), coded as Find's order; with neither it nor [wextra], the request is coded as before them;
          [wtimeout]: the milliseconds its first answer may take (version 6), as Find's *)
  | Unwatch of int  (** the id of the Watch *)
  | Put of {
      db : int;
      serial : int;
      floor : int;
      by : int;
      why : string;
      kind : string;  (** the file kind: its facts are kind/Name, kind/Size, kind/Type, kind/Owner, kind/Content *)
      name : string;
      typ : string;  (** a media type, as "application/pdf" *)
      owner : int;  (** the thing whose key the file is sealed with (0: the database's own) *)
      cold : bool;
      data : string;  (** its first bytes *)
    }
  | Piece of string  (** more bytes of the Put of this id *)
  | Load of { db : int; thing : int; prop : int; from : int; len : int  (** -1: to the end *) }
  | Erase of { db : int; owner : int }
  | Reads of bool  (** version 14: true, the reads at any member of a Raft cluster; false, at the leader *)
  | Why of { db : int; view : int; facts : (int * int * Value.t) list; limit : int }
      (** version 16: the proofs of facts (thing, property, value) in the database, at most [limit] nodes in all (1 to
          100,000), the ones past it Cut; [view] is 0 (a view's id is named in place of the database, as for any
          read) *)
  | View of { db : int; at : int option; ops : Resolve.op list; rules : (string * string) list }
      (** version 16: a view held for the connection: [at], the database as it was after that group, read only; none,
          a fork of the database now (Suppose), these rules (name, text) defined in it then these operations written:
          its writes stay in it. Its id (Viewed) is named in place of the database *)
  | Unview of int  (** a view's id: closed, its watches ended *)
  | Groups of { db : int; filter : History.filter; changes : changes }
      (** the groups that pass the filter, the newest first, with their changes as asked *)
  | Revert of { db : int; groups : int list; partial : bool; by : int; why : string }
      (** a write that undoes the groups' asserted changes (History.revert_ops) *)
  | Restore of { db : int; things : int list; group : int; by : int; why : string }
      (** a write that gives the things the facts they had after the group *)
  | RdfLoad of {
      db : int;
      syntax : string;
      base : string;
      graphs : string;
      why : string;
      name : string option;
      digest : string;
      size : int;
      replaces : int option;
      group : int;
      data : string;
    }
      (** version 16: an RDF document into the database, in groups, resumable (Rdf_load.load_document_via): its
          syntax's name (Rdf.syntax_of_name), the base IRI of its relative IRIs ("" none), its graphs ("keep", "merge",
          or the IRI of the graph its default graph goes to), its record's name, its digest (Rdf_load's: the scope of
          its blank nodes) and size, the record of the load it is a new version of, the triples of a group (0: the
          server's 250,000); its first bytes ([data]), the rest in Pieces on the same id *)
  | RdfDump of { db : int; syntax : string; things : int list; derived : bool }
      (** version 16: the database's RDF (Rdf_dump): every subject's, or these things' and the blank nodes they reach;
          the derived facts too with [derived] *)
  | RdfLoads of int  (** version 16: the records of the RDF documents loaded into this database (or view) *)
  | Module of { db : int; signature : string list; things : int list; data : bool; syntax : string option }
      (** version 16: the ⊥-module of a signature (Rdf_module): its IRIs and properties' names, and these things'
          IRIs; the assertions about individuals too with [data]; its triples written in [syntax] when given *)

(* a node of a proof as the wire carries it (version 16): an asserted fact, a fact a rule derived from its premises, a
   node the token may not read (nothing of it said), and the premises left past the answer's limit: their number (0:
   some, not counted), in one node in place of them *)
type proof =
  | Given of { e : int; p : int; v : Value.t }
  | By of { rule : string; e : int; p : int; v : Value.t; from : proof list }
  | Hidden
  | Cut of { more : int }

(** A ⊥-module (Module's reply, Rdf_module.module_): its final signature, its axioms in the functional syntax, its
    rules' names, its triples in the syntax asked (none when none was) *)
type extracted = { signature : string list; axioms : string list; rules : string list; text : string option }

type reply =
  | Welcome of { server : string; cluster : string; session : int; frame : int; inflight : int }
  | Opened of { db : int; group : int; props : (int * Schema.prop) list }
  | Facts of { group : int; facts : (int * Value.t) list }
  | Rows of { group : int; cols : int; rows : Value.t array list }
  | Receipt of Engine.receipt
  | Pong of string
  | Status of (string * string) list
  | Start of { id : string; vseq : int; runs : (int * int) list }
      (** Follow's reply: the database's id, the visibility number and the runs (lo, hi) of the state visible under
          it, newest first; the descriptors of the page and of the runs, in that order, ride on its first byte *)
  | Unwatched
  | Data of string  (** bytes of a file (a Load's reply joins its frames') *)
  | Erased
  | Err of { code : string; message : string }
  | Proofs of proof option list  (** version 16: Why's reply, a proof a fact asked, None for one that is no fact *)
  | Viewed of int  (** View's reply: the view's id *)
  | Unviewed
  | Grouped of { groups : (Group.t * int) list; before : int option }
      (** Groups' reply: each group with its number of changes (its changes given at most [max_changes], none when
          not asked); [before], the next ones' *)
  | Reverted of { receipt : Engine.receipt; reverted : int; skipped : (int * int * Value.t * int) list; kept : int }
  | RdfLoaded of { load : int; triples : int; skipped : int; groups : int list; outside : (string * int * string list) list }
      (** RdfLoad's reply: the record's thing, the triples written, those not written (written by an earlier run, or
          held already), the groups that wrote the document's facts, what no rule reasons on (what, how many, the
          first examples) *)
  | Records of rdf_record list  (** RdfLoads' reply *)
  | Extracted of extracted
      (** Module's reply. One too long for a frame comes in parts of about a MiB, all but the last with the flag more,
          that join end to end (Client.join) *)

exception Malformed of string

(* ---- frames ---- *)

let u32 b o = Int32.to_int (Bytes.get_int32_le b o) land 0xFFFF_FFFF

(* the frame header and an already coded body: whole or not at all (a buffer that cannot grow, memory, leaves [out]
   as it was: half a frame would make the peer read the next frame as its body) *)
let add_frame out ~id ~kind ~flags body =
  let n = Buffer.length out in
  try
    Buffer.add_int32_le out (Int32.of_int (6 + Buffer.length body));
    Buffer.add_int32_le out (Int32.of_int id);
    Buffer.add_uint8 out kind;
    Buffer.add_uint8 out flags;
    Buffer.add_buffer out body
  with e -> Buffer.truncate out n; raise e

(* ---- codings ---- *)

let put_term b = function
  | Query.Var i -> Buffer.add_char b '\000'; Codec.put_varint b i
  | Query.Thing e -> Buffer.add_char b '\001'; Codec.put_varint b e
  | Query.Val v -> Buffer.add_char b '\002'; Value.encode b v

let get_term r =
  match Codec.get_byte r with
  | 0 -> Query.Var (Codec.get_varint r)
  | 1 -> Query.Thing (Codec.get_varint r)
  | 2 -> Query.Val (Value.decode r)
  | _ -> raise Codec.Short

let put_query b (q : Query.t) =
  Codec.put_varint b q.vars;
  Codec.put_varint b (List.length q.where);
  List.iter (fun (p : Query.pattern) -> put_term b p.e; Codec.put_varint b p.p; put_term b p.v) q.where;
  Codec.put_varint b (List.length q.ranges);
  List.iter (fun (x, lo, hi) -> Codec.put_varint b x; Value.encode b lo; Value.encode b hi) q.ranges

(* a count read from the wire, bounded by the bytes left (each item takes one byte at least): a frame cannot make the
   reader allocate more than it holds *)
let count r =
  let n = Codec.get_varint r in
  if n > r.Codec.stop - r.Codec.pos then raise Codec.Short;
  n

(* an optional int, a byte 0 (none) or 1 then the int; an optional text the same *)
let put_opt b = function None -> Buffer.add_char b '\000' | Some x -> Buffer.add_char b '\001'; Codec.put_int b x
let get_opt r = match Codec.get_byte r with 0 -> None | 1 -> Some (Codec.get_int r) | _ -> raise (Malformed "an option is 0 or 1")
let put_opt_string b = function None -> Buffer.add_char b '\000' | Some x -> Buffer.add_char b '\001'; Codec.put_string b x
let get_opt_string r = match Codec.get_byte r with 0 -> None | 1 -> Some (Codec.get_string r) | _ -> raise (Malformed "an option is 0 or 1")

(* a list of texts: its count, then each *)
let put_strings b l = Codec.put_varint b (List.length l); List.iter (Codec.put_string b) l
let get_strings r = List.init (count r) (fun _ -> Codec.get_string r)

(* the changes of a group a Grouped reply gives at most *)
let max_changes = 1000

(* the patterns of a question over the wire, at most: as many as its variables may be (64), so that the planner and
   the join's lookups (each candidate is looked up in every other pattern of its variable) stay in proportion to a
   question a program writes; refused before they are decoded *)
let max_patterns = 64

let get_query r : Query.t =
  let vars = Codec.get_varint r in
  if vars > 64 then raise (Malformed "a question has at most 64 variables");
  let n = count r in
  if n > max_patterns then raise (Malformed (Printf.sprintf "a question has at most %d patterns, not %d" max_patterns n));
  let where = List.init n (fun _ -> let e = get_term r in let p = Codec.get_varint r in let v = get_term r in { Query.e; p; v }) in
  let ranges = List.init (count r) (fun _ -> let x = Codec.get_varint r in let lo = Value.decode r in let hi = Value.decode r in x, lo, hi) in
  { vars; where; ranges }

let rec put_select b : select -> unit = function
  | Give give -> Buffer.add_char b '\000'; Codec.put_varint b (Array.length give); Array.iter (Codec.put_varint b) give
  | Group (keys, aggs) ->
    Buffer.add_char b '\001';
    Codec.put_varint b (Array.length keys);
    Array.iter (Codec.put_varint b) keys;
    Codec.put_varint b (Array.length aggs);
    Array.iter (put_agg b) aggs
  (* version 10: the select it is over, Each's columns, then each window: 0 Running (its aggregate, coded as a
     Group's, and last), 1 Rank (keys, a byte 1 when dense), 2 Prev (column, back) *)
  | Over (base, each, windows) ->
    Buffer.add_char b '\002';
    put_select b base;
    Codec.put_varint b (Array.length each);
    Array.iter (Codec.put_varint b) each;
    Codec.put_varint b (Array.length windows);
    Array.iter
      (function
        | Running (a, last) -> Buffer.add_char b '\000'; put_agg b a; Codec.put_varint b last
        | Rank (keys, dense) -> Buffer.add_char b '\001'; Codec.put_varint b keys; Buffer.add_char b (if dense then '\001' else '\000')
        | Prev (c, back) -> Buffer.add_char b '\002'; Codec.put_varint b c; Codec.put_varint b back)
      windows

and put_agg b = function
  | Count -> Buffer.add_char b '\000'
  | Sum x -> Buffer.add_char b '\001'; Codec.put_varint b x
  | Min x -> Buffer.add_char b '\002'; Codec.put_varint b x
  | Max x -> Buffer.add_char b '\003'; Codec.put_varint b x
  (* version 9 *)
  | Avg x -> Buffer.add_char b '\004'; Codec.put_varint b x
  | Distinct x -> Buffer.add_char b '\005'; Codec.put_varint b x
  | Values x -> Buffer.add_char b '\006'; Codec.put_varint b x
  | Quantile (x, p, d) -> Buffer.add_char b '\007'; Codec.put_varint b x; Codec.put_u64 b (Int64.bits_of_float p); Buffer.add_char b (if d then '\001' else '\000')
  | Variance (x, pop) -> Buffer.add_char b '\008'; Codec.put_varint b x; Buffer.add_char b (if pop then '\001' else '\000')
  | Stddev (x, pop) -> Buffer.add_char b '\009'; Codec.put_varint b x; Buffer.add_char b (if pop then '\001' else '\000')

let get_vars r = Array.init (count r) (fun _ -> Codec.get_varint r)

(* What a question asks beyond its patterns, ranges and select, after them in a Find (and a Watch): a byte 1, then its
   operators (a count, then each: 0 a pattern, 1 a range, 2 In (variable, count, values), 3 Not (count, items), 4 Or
   (count of alternatives, each a count and its items), 5 Prefix (variable, text), 6 Less (two variables), 7
   Less_or_equal (two variables), 8 Optional (a pattern), 9 Trunc (its variable, the date's, the unit and the zone,
   two texts), 10 Match (its score's variable, zigzag (-1: none), its thing's, a count of fields, each a property and
   its weight (u64, the float's bits), the query, a text)), its Sort (a count, then each key's column and a byte 1 when
   descending), its Limit (0: none) and its After (a byte 0, or 1 then a count and the values). A question without
   them is coded as before them, so that a server that does not know them reads every other question as it did, and
   refuses this one (bytes after the request). *)
let rec put_item b = function
  | Ask.Pattern (p : Query.pattern) -> Buffer.add_char b '\000'; put_term b p.e; Codec.put_varint b p.p; put_term b p.v
  | Range (x, lo, hi) -> Buffer.add_char b '\001'; Codec.put_varint b x; Value.encode b lo; Value.encode b hi
  | In (x, l) -> Buffer.add_char b '\002'; Codec.put_varint b x; Codec.put_varint b (List.length l); List.iter (Value.encode b) l
  | Prefix (x, p) -> Buffer.add_char b '\005'; Codec.put_varint b x; Codec.put_string b p
  | Not l -> Buffer.add_char b '\003'; Codec.put_varint b (List.length l); List.iter (put_item b) l
  | Or alts -> Buffer.add_char b '\004'; Codec.put_varint b (List.length alts); List.iter (fun a -> Codec.put_varint b (List.length a); List.iter (put_item b) a) alts
  | Less (x, y) -> Buffer.add_char b '\006'; Codec.put_varint b x; Codec.put_varint b y
  | Less_or_equal (x, y) -> Buffer.add_char b '\007'; Codec.put_varint b x; Codec.put_varint b y
  | Optional p -> Buffer.add_char b '\008'; put_term b p.e; Codec.put_varint b p.p; put_term b p.v
  | Trunc (y, x, u, z) -> Buffer.add_char b '\009'; Codec.put_varint b y; Codec.put_varint b x; Codec.put_string b u; Codec.put_string b z
  | Match (s, x, fields, q) ->
    Buffer.add_char b '\010';
    Codec.put_int b s;
    Codec.put_varint b x;
    Codec.put_varint b (List.length fields);
    List.iter (fun (p, w) -> Codec.put_varint b p; Codec.put_u64 b (Int64.bits_of_float w)) fields;
    Codec.put_string b q
  | Bind (y, e, f) ->
    Buffer.add_char b '\011';
    Codec.put_varint b y;
    Codec.put_varint b (match e with Some e -> e + 1 | None -> 0);
    Codec.put_string b (Expr.text f)
  | Test f -> Buffer.add_char b '\012'; Codec.put_string b (Expr.text f)

(* the longest text of a formula a question carries: a formula is typed by a person, or made by a program from one *)
let max_formula = 65_536

(* a formula read: its text, at most max_formula bytes, then read as Expr reads it (a wrong one is a bad message) *)
let get_formula r =
  let t = Codec.get_string r in
  if String.length t > max_formula then raise (Malformed "a formula's text is too long");
  match Expr.of_text t with Ok f -> f | Error m -> raise (Malformed ("a formula: " ^ m))

let rec get_item depth r =
  if depth > 2 then raise (Malformed "operators nested too deep");
  match Codec.get_byte r with
  | 0 -> let e = get_term r in let p = Codec.get_varint r in let v = get_term r in Ask.Pattern { Query.e; p; v }
  | 1 -> let x = Codec.get_varint r in let lo = Value.decode r in let hi = Value.decode r in Range (x, lo, hi)
  | 2 -> let x = Codec.get_varint r in In (x, List.init (count r) (fun _ -> Value.decode r))
  | 3 -> Not (List.init (count r) (fun _ -> get_item (depth + 1) r))
  | 4 -> Or (List.init (count r) (fun _ -> List.init (count r) (fun _ -> get_item (depth + 1) r)))
  | 5 -> let x = Codec.get_varint r in Prefix (x, Codec.get_string r)
  | 6 -> let x = Codec.get_varint r in Less (x, Codec.get_varint r)
  | 7 -> let x = Codec.get_varint r in Less_or_equal (x, Codec.get_varint r)
  | 8 -> let e = get_term r in let p = Codec.get_varint r in let v = get_term r in Optional { Query.e; p; v }
  | 9 ->
    let y = Codec.get_varint r in
    let x = Codec.get_varint r in
    let u = Codec.get_string r in
    let z = Codec.get_string r in
    if String.length u > 16 || String.length z > 255 then raise (Malformed "a Trunc's unit or zone is too long");
    Trunc (y, x, u, z)
  | 10 ->
    let s = Codec.get_int r in
    let x = Codec.get_varint r in
    let n = Codec.get_varint r in
    if n < 1 || n > 16 then raise (Malformed "a Match names 1 to 16 fields");
    let fields = List.init n (fun _ -> let p = Codec.get_varint r in p, Int64.float_of_bits (Codec.get_u64 r)) in
    let q = Codec.get_string r in
    if String.length q > Fulltext.max_query then raise (Malformed "a Match's query is too long");
    Match (s, x, fields, q)
  | 11 ->
    let y = Codec.get_varint r in
    let e = Codec.get_varint r in
    let f = get_formula r in
    Bind (y, (if e = 0 then None else Some (e - 1)), f)
  | 12 -> Test (get_formula r)
  | _ -> raise (Malformed "an operator this server does not know")

(* does a question's extension hold an operator of version 7 (Less, Less_or_equal, Optional), which a server of an
   earlier version does not know *)
let rec newer = function Ask.Less _ | Less_or_equal _ | Optional _ -> true | Not l -> List.exists newer l | Or alts -> List.exists (List.exists newer) alts | _ -> false

let needs_7 extra = List.exists newer extra

(* does a question hold what version 9 adds: Trunc, or an aggregate of a report *)
let rec has_trunc = function Ask.Trunc _ -> true | Not l -> List.exists has_trunc l | Or alts -> List.exists (List.exists has_trunc) alts | _ -> false

let rec needs_9 extra (sel : select) =
  List.exists has_trunc extra
  || match sel with
     | Give _ -> false
     | Group (_, aggs) -> Array.exists (function Count | Sum _ | Min _ | Max _ -> false | _ -> true) aggs
     | Over (base, _, _) -> needs_9 [] base

(* does a question hold what version 11 adds: a Match *)
let needs_11 extra = List.exists (function Ask.Match _ -> true | _ -> false) extra

(* does a question hold what version 16 adds: a Bind or a Test *)
let needs_16 extra = Ask.has_forms extra

(* does a question hold what version 10 adds: windows or Each *)
let needs_10 (sel : select) = match sel with Over _ -> true | Give _ | Group _ -> false

let put_order b ?(extra = []) (o : Top.order) =
  Buffer.add_char b '\001';
  Codec.put_varint b (List.length extra);
  List.iter (put_item b) extra;
  Codec.put_varint b (List.length o.keys);
  List.iter (fun (k : Top.key) -> Codec.put_varint b k.col; Buffer.add_char b (if k.desc then '\001' else '\000')) o.keys;
  Codec.put_varint b o.limit;
  match o.after with
  | None -> Buffer.add_char b '\000'
  | Some a -> Buffer.add_char b '\001'; Codec.put_varint b (Array.length a); Array.iter (Value.encode b) a

let get_order r : Ask.item list * Top.order =
  if Codec.at_end r then [], Top.none
  else begin
    if Codec.get_byte r <> 1 then raise (Malformed "an unknown extension of a question");
    let extra = List.init (count r) (fun _ -> get_item 0 r) in
    let keys =
      List.init (count r) (fun _ ->
          let col = Codec.get_varint r in
          let desc = match Codec.get_byte r with 0 -> false | 1 -> true | _ -> raise Codec.Short in
          { Top.col; desc })
    in
    let limit = Codec.get_varint r in
    let after = match Codec.get_byte r with 0 -> None | 1 -> Some (Array.init (count r) (fun _ -> Value.decode r)) | _ -> raise Codec.Short in
    extra, { keys; limit; after }
  end

(* a question's time in milliseconds after its extension (version 6), at most a week; none: 0 *)
let max_timeout = 604_800_000

let get_timeout r =
  if Codec.at_end r then 0
  else
    let t = Codec.get_varint r in
    if t < 1 || t > max_timeout then raise (Malformed "a question's time is 1 ms to a week") else t

(* the windows of a select at most, and the columns of its Each: as many as a question's variables may be *)
let max_windows = 64

let get_agg r : agg =
  match Codec.get_byte r with
  | 0 -> Count
  | 1 -> Sum (Codec.get_varint r)
  | 2 -> Min (Codec.get_varint r)
  | 3 -> Max (Codec.get_varint r)
  | 4 -> Avg (Codec.get_varint r)
  | 5 -> Distinct (Codec.get_varint r)
  | 6 -> Values (Codec.get_varint r)
  | 7 ->
    let x = Codec.get_varint r in
    let p = Int64.float_of_bits (Codec.get_u64 r) in
    let d = match Codec.get_byte r with 0 -> false | 1 -> true | _ -> raise Codec.Short in
    Quantile (x, p, d)
  | 8 | 9 as t ->
    let x = Codec.get_varint r in
    let pop = match Codec.get_byte r with 0 -> false | 1 -> true | _ -> raise Codec.Short in
    if t = 8 then Variance (x, pop) else Stddev (x, pop)
  | _ -> raise Codec.Short

let get_plain r : select =
  match Codec.get_byte r with
  | 0 -> Give (get_vars r)
  | 1 -> let keys = get_vars r in Group (keys, Array.init (count r) (fun _ -> get_agg r))
  | 2 -> raise (Malformed "windows over windows: Over takes a Give or a Group")
  | _ -> raise Codec.Short

let get_select r : select =
  if Codec.at_end r then raise Codec.Short;
  if Bytes.get r.Codec.buf r.Codec.pos <> '\002' then get_plain r
  else begin
    ignore (Codec.get_byte r);
    let base = get_plain r in
    let each = get_vars r in
    let n = count r in
    if n > max_windows || Array.length each > max_windows then raise (Malformed (Printf.sprintf "a select has at most %d windows and %d columns of Each" max_windows max_windows));
    let windows =
      Array.init n (fun _ ->
          match Codec.get_byte r with
          | 0 -> let a = get_agg r in Running (a, Codec.get_varint r)
          | 1 ->
            let keys = Codec.get_varint r in
            let dense = match Codec.get_byte r with 0 -> false | 1 -> true | _ -> raise Codec.Short in
            Rank (keys, dense)
          | 2 -> let c = Codec.get_varint r in Prev (c, Codec.get_varint r)
          | _ -> raise (Malformed "a window this server does not know"))
    in
    Over (base, each, windows)
  end

let put_op b = function
  | Resolve.Add (e, p, v) -> Buffer.add_char b '\000'; Codec.put_int b e; Codec.put_varint b p; Value.encode b v
  | Resolve.Retract (e, p, v) -> Buffer.add_char b '\001'; Codec.put_int b e; Codec.put_varint b p; Value.encode b v
  | Resolve.Expect (e, p, Some v) -> Buffer.add_char b '\002'; Codec.put_int b e; Codec.put_varint b p; Value.encode b v
  | Resolve.Expect (e, p, None) -> Buffer.add_char b '\003'; Codec.put_int b e; Codec.put_varint b p
  (* version 4: by (zigzag), then a byte 0, or 1 and into's thing (zigzag) and property *)
  | Resolve.Incr (e, p, by, into) -> (
    Buffer.add_char b '\004'; Codec.put_int b e; Codec.put_varint b p; Codec.put_int b by;
    match into with
    | None -> Buffer.add_char b '\000'
    | Some (t, q) -> Buffer.add_char b '\001'; Codec.put_int b t; Codec.put_varint b q)
  (* version 8: the thing (zigzag), then the kind's name *)
  | Resolve.Delete (e, k) -> Buffer.add_char b '\005'; Codec.put_int b e; Codec.put_string b k
  (* version 12: as Delete *)
  | Resolve.Erase (e, k) -> Buffer.add_char b '\006'; Codec.put_int b e; Codec.put_string b k

let get_op r =
  let tag = Codec.get_byte r in
  let e = Codec.get_int r in
  if tag = 5 then Resolve.Delete (e, Codec.get_string r)
  else if tag = 6 then Resolve.Erase (e, Codec.get_string r)
  else
  let p = Codec.get_varint r in
  match tag with
  | 0 -> Resolve.Add (e, p, Value.decode r)
  | 1 -> Resolve.Retract (e, p, Value.decode r)
  | 2 -> Resolve.Expect (e, p, Some (Value.decode r))
  | 3 -> Resolve.Expect (e, p, None)
  | 4 -> (
    let by = Codec.get_int r in
    match Codec.get_byte r with
    | 0 -> Resolve.Incr (e, p, by, None)
    | 1 -> let t = Codec.get_int r in let q = Codec.get_varint r in Resolve.Incr (e, p, by, Some (t, q))
    | _ -> raise Codec.Short)
  | _ -> raise Codec.Short

let request_kind = function
  | Hello _ -> k_hello
  | Open _ -> k_open
  | Get _ -> k_get
  | Find _ -> k_find
  | Write _ -> k_write
  | Ping _ -> k_ping
  | Admin _ -> k_admin
  | Follow _ -> k_follow
  | Watch _ -> k_watch
  | Unwatch _ -> k_unwatch
  | Put _ -> k_put
  | Piece _ -> k_piece
  | Load _ -> k_load
  | Erase _ -> k_erase
  | Reads _ -> k_reads
  | Why _ -> k_why
  | View _ -> k_view
  | Unview _ -> k_unview
  | Groups _ -> k_groups
  | Revert _ -> k_revert
  | Restore _ -> k_restore
  | RdfLoad _ -> k_rdf_load
  | RdfDump _ -> k_rdf_dump
  | RdfLoads _ -> k_rdf_loads
  | Module _ -> k_module

let put_request b = function
  | Hello h ->
    Codec.put_varint b h.version; Codec.put_string b h.token; Codec.put_string b h.program; Codec.put_varint b h.session
  | Open name -> Codec.put_string b name
  | Get g -> Codec.put_varint b g.db; Codec.put_varint b g.thing
  | Find f ->
    Codec.put_varint b f.db; put_query b f.query; put_select b f.select;
    if f.extra <> [] || f.order <> Top.none || f.timeout > 0 then put_order b ~extra:f.extra f.order;
    if f.timeout > 0 then Codec.put_varint b f.timeout
  | Write w ->
    Codec.put_varint b w.db;
    Codec.put_varint b w.serial;
    Codec.put_varint b w.floor;
    Codec.put_int b w.by;
    Codec.put_string b w.why;
    Codec.put_varint b (List.length w.ops);
    List.iter (put_op b) w.ops;
    (* version 13: the times to live, after the operations, when there are some (an older server reads none) *)
    if w.expire <> [] then begin
      Codec.put_varint b (List.length w.expire);
      List.iter (fun (x, s) -> Codec.put_int b x; Codec.put_int b s) w.expire
    end
  | Ping s -> Buffer.add_string b s
  | Admin what -> Codec.put_string b what
  | Follow db -> Codec.put_varint b db
  | Watch w ->
    Codec.put_varint b w.db; put_query b w.query; put_select b w.select; Codec.put_varint b w.from;
    if w.wextra <> [] || w.worder <> Top.none || w.wtimeout > 0 then put_order b ~extra:w.wextra w.worder;
    if w.wtimeout > 0 then Codec.put_varint b w.wtimeout
  | Unwatch id -> Codec.put_varint b id
  | Put p ->
    Codec.put_varint b p.db;
    Codec.put_varint b p.serial;
    Codec.put_varint b p.floor;
    Codec.put_int b p.by;
    Codec.put_string b p.why;
    Codec.put_string b p.kind;
    Codec.put_string b p.name;
    Codec.put_string b p.typ;
    Codec.put_varint b p.owner;
    Buffer.add_char b (if p.cold then '\001' else '\000');
    Buffer.add_string b p.data
  | Piece s -> Buffer.add_string b s
  | Load l -> Codec.put_varint b l.db; Codec.put_varint b l.thing; Codec.put_varint b l.prop; Codec.put_varint b l.from; Codec.put_int b l.len
  | Erase e -> Codec.put_varint b e.db; Codec.put_varint b e.owner
  | Reads f -> Codec.put_varint b (if f then 1 else 0)
  | Why w ->
    Codec.put_varint b w.db; Codec.put_varint b w.view; Codec.put_varint b w.limit; Codec.put_varint b (List.length w.facts);
    List.iter (fun (e, p, v) -> Codec.put_varint b e; Codec.put_varint b p; Value.encode b v) w.facts
  | View v ->
    Codec.put_varint b v.db;
    put_opt b v.at;
    Codec.put_varint b (List.length v.rules);
    List.iter (fun (n, t) -> Codec.put_string b n; Codec.put_string b t) v.rules;
    Codec.put_varint b (List.length v.ops);
    List.iter (put_op b) v.ops
  | Unview id -> Codec.put_varint b id
  | Groups g ->
    let f = g.filter in
    let ms = Option.map (fun t -> Float.to_int (Float.round (t *. 1000.))) in
    Codec.put_varint b g.db; put_opt b f.by; put_opt_string b f.why_prefix; put_opt b (ms f.from_); put_opt b (ms f.until);
    put_opt b f.after; put_opt b f.before; Codec.put_varint b (List.length f.things); List.iter (Codec.put_varint b) f.things;
    Codec.put_varint b f.limit; Buffer.add_char b (match g.changes with Without -> '\000' | Whole -> '\001' | Of_things -> '\002')
  | Revert v ->
    Codec.put_varint b v.db; Codec.put_varint b (List.length v.groups); List.iter (Codec.put_varint b) v.groups;
    Buffer.add_char b (if v.partial then '\001' else '\000'); Codec.put_int b v.by; Codec.put_string b v.why
  | Restore v ->
    Codec.put_varint b v.db; Codec.put_varint b (List.length v.things); List.iter (Codec.put_varint b) v.things;
    Codec.put_varint b v.group; Codec.put_int b v.by; Codec.put_string b v.why
  | RdfLoad l ->
    Codec.put_varint b l.db; Codec.put_string b l.syntax; Codec.put_string b l.base; Codec.put_string b l.graphs;
    Codec.put_string b l.why; put_opt_string b l.name; Codec.put_string b l.digest; Codec.put_varint b l.size;
    put_opt b l.replaces; Codec.put_varint b l.group; Buffer.add_string b l.data
  | RdfDump d ->
    Codec.put_varint b d.db; Codec.put_string b d.syntax; Codec.put_varint b (List.length d.things);
    List.iter (Codec.put_varint b) d.things; Buffer.add_char b (if d.derived then '\001' else '\000')
  | RdfLoads db -> Codec.put_varint b db
  | Module m ->
    Codec.put_varint b m.db; put_strings b m.signature; Codec.put_varint b (List.length m.things);
    List.iter (Codec.put_varint b) m.things; Buffer.add_char b (if m.data then '\001' else '\000'); put_opt_string b m.syntax

(* the at most [max_views] views of a connection, and the groups a request asks at most *)
let max_views = 16
let max_groups = 1000

let get_bool r = match Codec.get_byte r with 0 -> false | 1 -> true | _ -> raise (Malformed "a bool is 0 or 1")

(* the rest of a frame's body *)
let rest (r : Codec.reader) = let s = Bytes.sub_string r.buf r.pos (r.stop - r.pos) in r.pos <- r.stop; s

let get_request kind (r : Codec.reader) =
  let req =
    if kind = k_hello then
      let version = Codec.get_varint r in
      let token = Codec.get_string r in
      let program = Codec.get_string r in
      let session = Codec.get_varint r in
      Hello { version; token; program; session }
    else if kind = k_open then Open (Codec.get_string r)
    else if kind = k_get then
      let db = Codec.get_varint r in
      let thing = Codec.get_varint r in
      Get { db; thing }
    else if kind = k_find then
      let db = Codec.get_varint r in
      let query = get_query r in
      let select = get_select r in
      let extra, order = get_order r in
      let timeout = get_timeout r in
      Find { db; query; select; extra; order; timeout }
    else if kind = k_write then
      let db = Codec.get_varint r in
      let serial = Codec.get_varint r in
      let floor = Codec.get_varint r in
      let by = Codec.get_int r in
      let why = Codec.get_string r in
      let ops = List.init (count r) (fun _ -> get_op r) in
      let expire = if r.pos < r.stop then List.init (count r) (fun _ -> let x = Codec.get_int r in x, Codec.get_int r) else [] in
      Write { db; serial; floor; by; why; ops; expire }
    else if kind = k_ping then (
      let s = Bytes.sub_string r.buf r.pos (r.stop - r.pos) in
      r.pos <- r.stop;
      Ping s)
    else if kind = k_admin then Admin (Codec.get_string r)
    else if kind = k_follow then Follow (Codec.get_varint r)
    else if kind = k_watch then
      let db = Codec.get_varint r in
      let query = get_query r in
      let select = get_select r in
      let from = Codec.get_varint r in
      let wextra, worder = get_order r in
      let wtimeout = get_timeout r in
      Watch { db; query; select; from; wextra; worder; wtimeout }
    else if kind = k_unwatch then Unwatch (Codec.get_varint r)
    else if kind = k_put then
      let db = Codec.get_varint r in
      let serial = Codec.get_varint r in
      let floor = Codec.get_varint r in
      let by = Codec.get_int r in
      let why = Codec.get_string r in
      let kind = Codec.get_string r in
      let name = Codec.get_string r in
      let typ = Codec.get_string r in
      let owner = Codec.get_varint r in
      let cold = match Codec.get_byte r with 0 -> false | 1 -> true | _ -> raise Codec.Short in
      Put { db; serial; floor; by; why; kind; name; typ; owner; cold; data = rest r }
    else if kind = k_piece then Piece (rest r)
    else if kind = k_load then
      let db = Codec.get_varint r in
      let thing = Codec.get_varint r in
      let prop = Codec.get_varint r in
      let from = Codec.get_varint r in
      let len = Codec.get_int r in
      if len < -1 then raise (Malformed "a Load's length is -1 (to the end) or more");
      Load { db; thing; prop; from; len }
    else if kind = k_erase then
      let db = Codec.get_varint r in
      let owner = Codec.get_varint r in
      Erase { db; owner }
    else if kind = k_reads then (
      match Codec.get_varint r with
      | 0 -> Reads false
      | 1 -> Reads true
      | _ -> raise (Malformed "Reads is 0 (the leader) or 1 (any member)"))
    else if kind = k_why then
      let db = Codec.get_varint r in
      let view = Codec.get_varint r in
      let limit = Codec.get_varint r in
      let facts = List.init (count r) (fun _ -> let e = Codec.get_varint r in let p = Codec.get_varint r in let v = Value.decode r in e, p, v) in
      Why { db; view; facts; limit }
    else if kind = k_view then
      let db = Codec.get_varint r in
      let at = get_opt r in
      let rules = List.init (count r) (fun _ -> let n = Codec.get_string r in n, Codec.get_string r) in
      let ops = List.init (count r) (fun _ -> get_op r) in
      View { db; at; ops; rules }
    else if kind = k_unview then Unview (Codec.get_varint r)
    else if kind = k_groups then
      let db = Codec.get_varint r in
      let by = get_opt r in
      let why_prefix = get_opt_string r in
      let secs = Option.map (fun ms -> float_of_int ms /. 1000.) in
      let from_ = secs (get_opt r) in
      let until = secs (get_opt r) in
      let after = get_opt r in
      let before = get_opt r in
      let things = List.init (count r) (fun _ -> Codec.get_varint r) in
      let limit = Codec.get_varint r in
      let changes =
        match Codec.get_byte r with 0 -> Without | 1 -> Whole | 2 -> Of_things | _ -> raise (Malformed "a Groups' changes are 0, 1 or 2")
      in
      Groups { db; filter = { by; why_prefix; from_; until; after; before; things; limit }; changes }
    else if kind = k_revert then
      let db = Codec.get_varint r in
      let groups = List.init (count r) (fun _ -> Codec.get_varint r) in
      let partial = get_bool r in
      let by = Codec.get_int r in
      let why = Codec.get_string r in
      Revert { db; groups; partial; by; why }
    else if kind = k_restore then
      let db = Codec.get_varint r in
      let things = List.init (count r) (fun _ -> Codec.get_varint r) in
      let group = Codec.get_varint r in
      let by = Codec.get_int r in
      let why = Codec.get_string r in
      Restore { db; things; group; by; why }
    else if kind = k_rdf_load then
      let db = Codec.get_varint r in
      let syntax = Codec.get_string r in
      let base = Codec.get_string r in
      let graphs = Codec.get_string r in
      let why = Codec.get_string r in
      let name = get_opt_string r in
      let digest = Codec.get_string r in
      let size = Codec.get_varint r in
      let replaces = get_opt r in
      let group = Codec.get_varint r in
      RdfLoad { db; syntax; base; graphs; why; name; digest; size; replaces; group; data = rest r }
    else if kind = k_rdf_dump then
      let db = Codec.get_varint r in
      let syntax = Codec.get_string r in
      let things = List.init (count r) (fun _ -> Codec.get_varint r) in
      RdfDump { db; syntax; things; derived = get_bool r }
    else if kind = k_rdf_loads then RdfLoads (Codec.get_varint r)
    else if kind = k_module then
      let db = Codec.get_varint r in
      let signature = get_strings r in
      let things = List.init (count r) (fun _ -> Codec.get_varint r) in
      let data = get_bool r in
      Module { db; signature; things; data; syntax = get_opt_string r }
    else raise (Malformed (Printf.sprintf "unknown request kind %d" kind))
  in
  if not (Codec.at_end r) then raise (Malformed "bytes after the request");
  req

(* ---- replies ---- *)

let put_prop b (id, (d : Schema.prop)) =
  Codec.put_varint b id;
  Codec.put_string b d.name;
  Codec.put_varint b (Value.code d.typ);
  Buffer.add_char b (if d.many then '\001' else '\000');
  Buffer.add_char b (if d.unique then '\001' else '\000')

let get_prop r =
  let id = Codec.get_varint r in
  let name = Codec.get_string r in
  let typ = match Value.of_code (Codec.get_varint r) with Some t -> t | None -> raise Codec.Short in
  let many = Codec.get_byte r = 1 in
  let unique = Codec.get_byte r = 1 in
  id, { Schema.name; typ; many; unique }

let put_runs b runs = Codec.put_varint b (List.length runs); List.iter (fun (lo, hi) -> Codec.put_varint b lo; Codec.put_varint b hi) runs

let get_runs r = List.init (count r) (fun _ -> let lo = Codec.get_varint r in let hi = Codec.get_varint r in lo, hi)

let rec put_reply b = function
  | Welcome w ->
    Codec.put_string b w.server; Codec.put_string b w.cluster; Codec.put_varint b w.session; Codec.put_varint b w.frame;
    Codec.put_varint b w.inflight
  | Opened o ->
    Codec.put_varint b o.db; Codec.put_varint b o.group; Codec.put_varint b (List.length o.props); List.iter (put_prop b) o.props
  | Facts f ->
    Codec.put_varint b f.group;
    Codec.put_varint b (List.length f.facts);
    List.iter (fun (p, v) -> Codec.put_varint b p; Value.encode b v) f.facts
  | Rows rw ->
    Codec.put_varint b rw.group;
    Codec.put_varint b rw.cols;
    Codec.put_varint b (List.length rw.rows);
    List.iter (Array.iter (Value.encode b)) rw.rows
  | Receipt r ->
    Codec.put_varint b r.group;
    Codec.put_varint b (List.length r.things);
    List.iter (fun (t, e) -> Codec.put_int b t; Codec.put_varint b e) r.things
  | Pong s -> Buffer.add_string b s
  | Status l -> Codec.put_varint b (List.length l); List.iter (fun (k, v) -> Codec.put_string b k; Codec.put_string b v) l
  | Start st -> Codec.put_string b st.id; Codec.put_varint b st.vseq; put_runs b st.runs
  | Unwatched -> ()
  | Data s -> Buffer.add_string b s
  | Erased -> ()
  | Err e -> Codec.put_string b e.code; Codec.put_string b e.message
  | Proofs l ->
    Codec.put_varint b (List.length l);
    List.iter (function None -> Buffer.add_char b '\000' | Some n -> Buffer.add_char b '\001'; put_proof b n) l
  | Viewed id -> Codec.put_varint b id
  | Unviewed -> ()
  | Grouped g ->
    Codec.put_varint b (List.length g.groups);
    List.iter (fun (x, n) -> put_group b x n) g.groups;
    put_opt b g.before
  | Reverted v ->
    put_reply b (Receipt v.receipt);
    Codec.put_varint b v.reverted;
    Codec.put_varint b v.kept;
    Codec.put_varint b (List.length v.skipped);
    List.iter (fun (e, p, x, h) -> Codec.put_varint b e; Codec.put_varint b p; Value.encode b x; Codec.put_varint b h) v.skipped
  | RdfLoaded l ->
    Codec.put_varint b l.load; Codec.put_varint b l.triples; Codec.put_varint b l.skipped;
    Codec.put_varint b (List.length l.groups); List.iter (Codec.put_varint b) l.groups;
    Codec.put_varint b (List.length l.outside);
    List.iter
      (fun (what, n, ex) -> Codec.put_string b what; Codec.put_varint b n; Codec.put_varint b (List.length ex); List.iter (Codec.put_string b) ex)
      l.outside
  | Records l ->
    Codec.put_varint b (List.length l);
    List.iter
      (fun (x : rdf_record) ->
        Codec.put_varint b x.load; put_opt_string b x.name; put_opt_string b x.ontology; put_opt_string b x.version;
        Codec.put_varint b (List.length x.imports); List.iter (Codec.put_string b) x.imports;
        Codec.put_varint b (List.length x.groups); List.iter (Codec.put_varint b) x.groups; Codec.put_string b x.digest)
      l
  | Extracted x -> put_strings b x.signature; put_strings b x.axioms; put_strings b x.rules; put_opt_string b x.text

(* a group of Grouped: its number, time, author and reason, its number of changes, then those given *)
and put_group b (g : Group.t) n =
  Codec.put_varint b g.n; Codec.put_int b g.time; Codec.put_int b g.by; Codec.put_string b g.why; Codec.put_varint b n;
  Codec.put_varint b (Array.length g.changes);
  Array.iter (fun (c : Group.change) -> Buffer.add_char b (Char.chr (Group.code c.kind)); Codec.put_varint b c.e; Codec.put_varint b c.p; Value.encode b c.v) g.changes

(* a proof in preorder: a tag (0 Given, 1 By, 2 Hidden, 3 Cut), then the fact (thing, property, value) for Given and
   By, then for By the rule's name and the number of its premises, each coded after it; for Cut the number of the
   premises it stands for *)
and put_proof b = function
  | Given g -> Buffer.add_char b '\000'; Codec.put_varint b g.e; Codec.put_varint b g.p; Value.encode b g.v
  | By y ->
    Buffer.add_char b '\001'; Codec.put_varint b y.e; Codec.put_varint b y.p; Value.encode b y.v; Codec.put_string b y.rule;
    Codec.put_varint b (List.length y.from); List.iter (put_proof b) y.from
  | Hidden -> Buffer.add_char b '\002'
  | Cut c -> Buffer.add_char b '\003'; Codec.put_varint b c.more

(* an error that names where to ask instead (a Raft cluster's not_leader): the address after the message, which
   [get_reply] skips (as every decoder since protocol 1 does: none checks an error's end); [moved] reads it *)
let put_moved b ~code ~message ~address =
  Codec.put_string b code;
  Codec.put_string b message;
  if address <> "" then Codec.put_string b address

(* a Raft cluster's Welcome: the members' addresses for programs after its fields, which every client's decoder since
   protocol 1 skips; [members] reads them (none from a single server) *)
let put_members b l = Codec.put_varint b (List.length l); List.iter (Codec.put_string b) l

let members (r : Codec.reader) =
  match
    let _ = Codec.get_string r in
    let _ = Codec.get_string r in
    let _ = Codec.get_varint r in
    let _ = Codec.get_varint r in
    let _ = Codec.get_varint r in
    if Codec.at_end r then []
    else
      let n = Codec.get_varint r in
      if n > 64 then [] else List.init n (fun _ -> Codec.get_string r)
  with
  | l -> l
  | exception Codec.Short -> []

(* What a server says of its place after Welcome's fields and the members (any server of this version; every older
   decoder skips it, as it skips the members): whether it takes writes ([r_writes]: a single server, a primary, a Raft
   leader), or not ([r_replica], [r_follower]: a Raft member that does not lead now), the address for programs where
   writes go then ("" when it does not know), and the addresses for programs of the cluster's other servers (a client
   given one address learns there where else to go, as etcd's client syncs its endpoints from the members) *)
let r_writes = 0
let r_replica = 1
let r_follower = 2

let put_place b ~members ~role ~writes_to ~peers =
  put_members b members;
  Codec.put_varint b role;
  Codec.put_string b writes_to;
  put_members b peers

(* the role, where writes go and the other servers, read after a Welcome's fields; None from a server that does not
   say them (an older one) *)
let place (r : Codec.reader) =
  match
    let _ = Codec.get_string r in
    let _ = Codec.get_string r in
    let _ = Codec.get_varint r in
    let _ = Codec.get_varint r in
    let _ = Codec.get_varint r in
    if Codec.at_end r then None
    else begin
      let n = Codec.get_varint r in
      if n > 64 then raise Codec.Short;
      for _ = 1 to n do ignore (Codec.get_string r) done;
      if Codec.at_end r then None
      else
        let role = Codec.get_varint r in
        let writes_to = Codec.get_string r in
        let k = Codec.get_varint r in
        if k > 64 then raise Codec.Short;
        Some (role, writes_to, List.init k (fun _ -> Codec.get_string r))
    end
  with
  | x -> x
  | exception Codec.Short -> None

let moved flags (r : Codec.reader) =
  if flags land f_error = 0 then None
  else
    match
      let _ = Codec.get_string r in
      let _ = Codec.get_string r in
      if Codec.at_end r then None else Some (Codec.get_string r)
    with
    | x -> x
    | exception Codec.Short -> None

(* a proof, its depth bounded as a question's items are (a peer's bytes never overflow the stack) *)
let rec get_proof depth (r : Codec.reader) =
  if depth > 100_000 then raise (Malformed "a proof deeper than 100,000 nodes");
  let fact () = let e = Codec.get_varint r in let p = Codec.get_varint r in let v = Value.decode r in e, p, v in
  match Codec.get_byte r with
  | 0 -> let e, p, v = fact () in Given { e; p; v }
  | 1 ->
    let e, p, v = fact () in
    let rule = Codec.get_string r in
    let from = List.init (count r) (fun _ -> get_proof (depth + 1) r) in
    By { rule; e; p; v; from }
  | 2 -> Hidden
  | 3 -> Cut { more = Codec.get_varint r }
  | _ -> raise Codec.Short

(* ---- Why: the proofs of facts of a view, as the wire carries them ---- *)

let why_limit = 100_000

(* the bytes of the facts of one Proofs reply: 8 MiB, half a frame *)
let max_proof_bytes = 8 lsl 20

(* the proofs of [facts] in [v] (Reason.why_within: a thing, and a thing as the value, read as its class's
   representative), at most [limit] nodes and max_proof_bytes of facts in all, in preorder: a node's premises past
   either, one Cut of their number; a node whose property [hidden] says is not to be read Hidden, and nothing below
   it. A token that may not read cepheus/same learns no equality: a fact asked of a thing (or a value) that another
   stands for, and a rewriting by an equality (cepheus/same), are Hidden. *)
let proofs ?(hidden = fun _ -> false) (v : Store.view) ~limit (facts : (int * int * Value.t) list) =
  let left = ref limit and bytes = ref max_proof_bytes in
  let same = not (hidden Schema.p_same) in
  let size (x : Value.t) = 24 + match x with Text s -> String.length s | _ -> 8 in
  (* the premises of a list: a bounded proof's own more_rule node counts as its number; 0 when one is not counted *)
  let count l =
    let unknown = ref false in
    let n = List.fold_left (fun n (pr : Reason.proof) -> match pr with By { rule; e; _ } when rule = Reason.more_rule -> (if e = 0 then unknown := true); n + e | _ -> n + 1) 0 l in
    if !unknown then 0 else n
  in
  let rec node (pr : Reason.proof) =
    match pr with
    | By { rule; e; _ } when rule = Reason.more_rule -> Some (Cut { more = e })
    | Given { p; _ } | By { p; _ } when hidden p -> if !left <= 0 then None else (decr left; Some Hidden)
    | By { rule = "cepheus/same"; _ } when not same -> if !left <= 0 then None else (decr left; Some Hidden)
    | Given g -> if !left <= 0 || !bytes < size g.v then None else (decr left; bytes := !bytes - size g.v; Some (Given { e = g.e; p = g.p; v = g.v }))
    | By y ->
      let n = size y.v + String.length y.rule in
      if !left <= 0 || !bytes < n then None
      else (decr left; bytes := !bytes - n; Some (By { rule = y.rule; e = y.e; p = y.p; v = y.v; from = premises y.from }))
  and premises = function
    | [] -> []
    | pr :: rest as l -> (match node pr with Some x -> x :: premises rest | None -> [ Cut { more = count l } ])
  in
  List.map
    (fun (e, p, x) ->
      let re = Query.rep v e and rx = match x with Value.Link t -> Value.Link (Query.rep v t) | x -> x in
      if hidden p || ((not same) && (re <> e || rx <> x)) then (decr left; Some Hidden)
      else
        match Store.word v rx with
        | None -> None
        | Some w -> (
          match Reason.why_within ~limit:(max 1 !left) v re p w with
          | None -> None
          | Some pr -> (match node pr with Some n -> Some n | None -> Some (Cut { more = 1 }))))
    facts

(* a group of Grouped, as put_group codes it *)
let get_group r =
  let n = Codec.get_varint r in
  let time = Codec.get_int r in
  let by = Codec.get_int r in
  let why = Codec.get_string r in
  let total = Codec.get_varint r in
  let changes =
    Array.init (count r) (fun _ ->
        let kind = match Group.of_code (Codec.get_byte r) with Some k -> k | None -> raise (Malformed "a change's kind") in
        let e = Codec.get_varint r in
        let p = Codec.get_varint r in
        let v = Value.decode r in
        { Group.kind; e; p; v })
  in
  { Group.n; time; by; why; first_new = 0; count_new = 0; changes }, total

let get_reply kind flags (r : Codec.reader) =
  if flags land f_error <> 0 then
    let code = Codec.get_string r in
    let message = Codec.get_string r in
    Err { code; message }
  else if kind = k_hello then
    let server = Codec.get_string r in
    let cluster = Codec.get_string r in
    let session = Codec.get_varint r in
    let frame = Codec.get_varint r in
    let inflight = Codec.get_varint r in
    Welcome { server; cluster; session; frame; inflight }
  else if kind = k_open then
    let db = Codec.get_varint r in
    let group = Codec.get_varint r in
    let props = List.init (count r) (fun _ -> get_prop r) in
    Opened { db; group; props }
  else if kind = k_get then
    let group = Codec.get_varint r in
    let facts = List.init (count r) (fun _ -> let p = Codec.get_varint r in let v = Value.decode r in p, v) in
    Facts { group; facts }
  else if kind = k_find then
    let group = Codec.get_varint r in
    let cols = Codec.get_varint r in
    let n = count r in
    let rows = List.init n (fun _ -> Array.init cols (fun _ -> Value.decode r)) in
    Rows { group; cols; rows }
  else if kind = k_write then
    let group = Codec.get_varint r in
    let things = List.init (count r) (fun _ -> let t = Codec.get_int r in let e = Codec.get_varint r in t, e) in
    Receipt { group; things }
  else if kind = k_ping then (
    let s = Bytes.sub_string r.buf r.pos (r.stop - r.pos) in
    r.pos <- r.stop;
    Pong s)
  else if kind = k_admin then
    Status (List.init (count r) (fun _ -> let k = Codec.get_string r in let v = Codec.get_string r in k, v))
  else if kind = k_follow then
    let id = Codec.get_string r in
    let vseq = Codec.get_varint r in
    Start { id; vseq; runs = get_runs r }
  else if kind = k_unwatch then Unwatched
  else if kind = k_put then
    let group = Codec.get_varint r in
    let things = List.init (count r) (fun _ -> let t = Codec.get_int r in let e = Codec.get_varint r in t, e) in
    Receipt { group; things }
  else if kind = k_load then Data (rest r)
  else if kind = k_erase then Erased
  else if kind = k_reads then
    Status (List.init (count r) (fun _ -> let k = Codec.get_string r in let v = Codec.get_string r in k, v))
  else if kind = k_why then
    Proofs (List.init (count r) (fun _ -> match Codec.get_byte r with 0 -> None | 1 -> Some (get_proof 0 r) | _ -> raise Codec.Short))
  else if kind = k_view then Viewed (Codec.get_varint r)
  else if kind = k_unview then Unviewed
  else if kind = k_groups then
    let groups = List.init (count r) (fun _ -> get_group r) in
    Grouped { groups; before = get_opt r }
  else if kind = k_revert then
    let group = Codec.get_varint r in
    let things = List.init (count r) (fun _ -> let t = Codec.get_int r in let e = Codec.get_varint r in t, e) in
    let reverted = Codec.get_varint r in
    let kept = Codec.get_varint r in
    let skipped = List.init (count r) (fun _ -> let e = Codec.get_varint r in let p = Codec.get_varint r in let x = Value.decode r in e, p, x, Codec.get_varint r) in
    Reverted { receipt = { group; things }; reverted; skipped; kept }
  else if kind = k_restore then
    let group = Codec.get_varint r in
    let things = List.init (count r) (fun _ -> let t = Codec.get_int r in let e = Codec.get_varint r in t, e) in
    Receipt { group; things }
  else if kind = k_rdf_load then
    let load = Codec.get_varint r in
    let triples = Codec.get_varint r in
    let skipped = Codec.get_varint r in
    let groups = List.init (count r) (fun _ -> Codec.get_varint r) in
    let outside =
      List.init (count r) (fun _ ->
          let what = Codec.get_string r in
          let n = Codec.get_varint r in
          what, n, List.init (count r) (fun _ -> Codec.get_string r))
    in
    RdfLoaded { load; triples; skipped; groups; outside }
  else if kind = k_rdf_dump then Data (rest r)
  else if kind = k_rdf_loads then
    Records
      (List.init (count r) (fun _ ->
           let load = Codec.get_varint r in
           let name = get_opt_string r in
           let ontology = get_opt_string r in
           let version = get_opt_string r in
           let imports = List.init (count r) (fun _ -> Codec.get_string r) in
           let groups = List.init (count r) (fun _ -> Codec.get_varint r) in
           { load; name; ontology; version; imports; groups; digest = Codec.get_string r }))
  else if kind = k_module then
    let signature = get_strings r in
    let axioms = get_strings r in
    let rules = get_strings r in
    Extracted { signature; axioms; rules; text = get_opt_string r }
  else raise (Malformed (Printf.sprintf "unknown reply kind %d" kind))

(* ---- the follow stream's pushes (request id 0) ----
     frame = vseq | first | count | the groups' bytes (the journal's coding); a long one continues in frames of the
             flag more that carry bytes only
     runs  = vseq | runs (lo, hi), newest first; their descriptors ride on its first byte *)

let put_frame_head b ~vseq ~first ~count = Codec.put_varint b vseq; Codec.put_varint b first; Codec.put_varint b count
let get_frame_head r = let vseq = Codec.get_varint r in let first = Codec.get_varint r in let count = Codec.get_varint r in vseq, first, count
let put_runs_push b ~vseq runs = Codec.put_varint b vseq; put_runs b runs
let get_runs_push r = let vseq = Codec.get_varint r in vseq, get_runs r

(* ---- a watch's pushes: on the Watch's id, kind k_watch ----
     answer = 0 | group | cols | n | rows                     the whole answer at group
     change = 1 | group | cols | added: n | rows | removed: n | rows
     same   = 2 | group                                       the answer at group is the one at from
   A long answer or change continues in frames of the flag more, each of the same form (its rows added to the
   message's); an error (the flag error) ends the watch: "lagging" asks the program to watch again from its group. *)

type push =
  | Answer of { group : int; cols : int; rows : Value.t array list }
  | Change of { group : int; cols : int; added : Value.t array list; removed : Value.t array list }
  | Same of int

let push_chunk = 1 lsl 20

(* a row of a push whose coding would pass the frame limit by itself: its watch ends (Core) *)
exception Row_too_large of int

let put_rows b rows = Codec.put_varint b (List.length rows); List.iter (Array.iter (Value.encode b)) rows

(* the push as frames of about a MiB *)
let add_push out ~id (p : push) =
  let body = Buffer.create 256 in
  let frame ~more = add_frame out ~id ~kind:k_watch ~flags:(if more then f_more else 0) body; Buffer.clear body in
  (* rows taken while the chunk is under its size, one at least; a row that would take the chunk past a frame goes
     to the next *)
  let rec cut acc size = function
    | r :: rest when size < push_chunk || acc = [] ->
      let rb = Buffer.create 64 in
      Array.iter (Value.encode rb) r;
      let k = Buffer.length rb in
      if k > max_frame - 64 then raise (Row_too_large k);
      if size > 0 && size + k > max_frame - 64 then List.rev acc, r :: rest, size else cut (r :: acc) (size + k) rest
    | rest -> List.rev acc, rest, size
  in
  match p with
  | Same g -> Buffer.add_char body '\002'; Codec.put_varint body g; frame ~more:false
  | Answer a ->
    let rec go rows =
      let now, rest, _ = cut [] 0 rows in
      Buffer.add_char body '\000'; Codec.put_varint body a.group; Codec.put_varint body a.cols; put_rows body now;
      frame ~more:(rest <> []);
      if rest <> [] then go rest
    in
    go a.rows
  | Change c ->
    let rec go added removed =
      let na, ra, size = cut [] 0 added in
      let nr, rr, _ = if ra = [] then cut [] size removed else [], removed, size in
      Buffer.add_char body '\001'; Codec.put_varint body c.group; Codec.put_varint body c.cols; put_rows body na; put_rows body nr;
      let more = ra <> [] || rr <> [] in
      frame ~more;
      if more then go ra rr
    in
    go c.added c.removed

let get_rows r cols = let n = count r in List.init n (fun _ -> Array.init cols (fun _ -> Value.decode r))

(* one frame of a push *)
let get_push (r : Codec.reader) =
  match Codec.get_byte r with
  | 0 -> let group = Codec.get_varint r in let cols = Codec.get_varint r in Answer { group; cols; rows = get_rows r cols }
  | 1 ->
    let group = Codec.get_varint r in
    let cols = Codec.get_varint r in
    let added = get_rows r cols in
    let removed = get_rows r cols in
    Change { group; cols; added; removed }
  | 2 -> Same (Codec.get_varint r)
  | _ -> raise Codec.Short

(* the frames of one push joined *)
let join_push a b =
  match a, b with
  | Answer x, Answer y -> Answer { x with rows = x.rows @ y.rows }
  | Change x, Change y -> Change { x with added = x.added @ y.added; removed = x.removed @ y.removed }
  | _, y -> y

(* ---- errors as values: the API's codes and the server's ---- *)

let code_of_error = function
  | Engine.Conflict m -> "conflict", m
  | Engine.Invalid m -> "invalid", m
  | Engine.Not_unique m -> "unique", m
  | Engine.Damaged m -> "damaged", m
  | Engine.Io m -> "io", m
  | Engine.Busy m -> "busy", m
  | Engine.Closed -> "closed", "the database is closed"
  | Engine.Timeout m -> "timeout", m
