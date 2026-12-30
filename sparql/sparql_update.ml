(* SPARQL 1.1 Update (W3C Recommendation, 2013) as ONE Cepheus group a request: its operations, in order, each seeing
   the ones before it, are worked out on a fork of the database's newest view (the same checks as the database's),
   then their changes are written to the database as one group, all or nothing, with its who and why, in the journal
   for ever (a time travel reads the dataset as it was before it). Cepheus stays the only store of the triples.

   - A predicate (or a kind of object, or a graph) the database has no property for yet: the properties are declared
     first, in a group of their own, with their members (their descriptions for OWL, as a load makes them), and the
     request is worked out again; if the data's group is then refused, those properties stay, empty.
   - The WHERE of a DELETE/INSERT reads the view the request started from, and the fork's changes of the operations
     before it: a write by another program between the start and the group is not seen (the read is a snapshot).
   - What the spec skips is skipped: a template's triple with an unbound variable, a literal as a subject or a graph,
     a deletion of a triple that is not there. A deletion of a derived triple deletes nothing (the rules derive it).
   - Limits: the operations a request may change ([max_changes], 1,000,000 by default: a DELETE of a whole graph past it
     is refused, nothing written), LOAD only through [load] (none by default: no file, no network). *)

open Sparql_ast
module R = Cepheus_rdf_base
module M = R.Rdf_kinds
module T = R.Rdf_term
module S = Sparql_term
module D = Sparql_data
module E = Sparql_eval
module Q = Sparql_query
module Store = Cepheus.Store
module Value = Cepheus.Value
module Resolve = Cepheus.Resolve
module Schema = Cepheus.Schema

type view = Cepheus.view
type value = Value.t = Int of int | Float of float | Bool of bool | Text of string | Date of int | Money of int | Link of int
type op = M.op = Add of int * int * Value.t | Retract of int * int * Value.t | Expect of int * int * Value.t option
  | Incr of int * int * int * (int * int) option | Delete of int * string | Erase of int * string
type cerror = M.error_ = Conflict of string | Invalid of string | Not_unique of string | Damaged of string | Io of string | Busy of string | Closed | Timeout of string

let values = M.values
let property = M.property
let prop = M.prop
let describe (v : view) p = Schema.find v.schema p
let message = function
  | Conflict m | Invalid m | Not_unique m | Damaged m | Io m | Busy m | Timeout m -> m
  | Closed -> "the database is closed"

(* a fork of a view, written with the database's checks, in this process only (as Cepheus.fork) *)
type fork = { mutable fv : view }

let fork_write f ~why ops : (M.receipt, cerror) result =
  match Resolve.resolve f.fv ~n:(f.fv.group + 1) ~time:(Cepheus.Disk.real.now ()) ~by:0 ~why ops with
  | Ok (v', _, temps) -> f.fv <- v'; Ok { M.group = v'.group; things = temps }
  | Error (Resolve.Conflict m) -> Error (Conflict m)
  | Error (Resolve.Invalid m) -> Error (Invalid m)
  | Error (Resolve.Not_unique m) -> Error (Not_unique m)
  | exception Cepheus.Pages.Unreadable m -> Error (Damaged m)

exception Bad of string

type error =
  | Syntax of int * int * string
  | Refused of string  (* an operation that may not be done: a graph that exists (CREATE), that does not (DROP)... *)
  | Write of M.error  (* the database refused the group *)
  | Timeout
  | Limit of string

let error_message = function
  | Syntax (l, c, m) -> Printf.sprintf "syntax error at %d:%d: %s" l c m
  | Refused m -> m
  | Write e -> message e
  | Timeout -> "the update passed its time"
  | Limit m -> "a limit: " ^ m

type options = {
  base : string;
  timeout : float option;
  max_changes : int;
  load : string -> (T.quad list, string) result;
      (* LOAD's reader: an IRI to its quads, read and parsed by the caller (so that the RDF parsers stay out of a
         program that links SPARQL alone, as the engine of Cesia's package); its Error, the message LOAD gives *)
  who : int option;
  why : string;
  may_write_graph : string option -> bool;  (* rights: a graph the writer may change (None: the default graph) *)
  prefixes : (string * string) list;
  using : string list option;  (* the protocol's using-graph-uri: every WHERE's default graph *)
  using_named : string list option;  (* using-named-graph-uri *)
}

let default_options =
  { base = ""; timeout = None; max_changes = 1_000_000; load = (fun iri -> Error (Printf.sprintf "LOAD <%s>: this database reads no document (LOAD is off)" iri));
    who = None; why = "sparql update"; may_write_graph = (fun _ -> true); prefixes = []; using = None; using_named = None }

type summary = { group : int option;  (* None: nothing changed, nothing written *) added : int; removed : int }


(* the checks no grammar rule makes: none beyond the parser's for now *)
let check (u : update) = u

exception Stop of error

let stop e = raise (Stop e)

(* ---- the work on the fork ---- *)

type work = {
  vo : M.vocab;
  fork : fork;  (* the fork the operations are applied to *)
  base_max : int;  (* the things of the database's view: higher ids are the fork's own *)
  mutable ops : op list;  (* every change, in order, newest first, things of the fork *)
  mutable count : int;
  mutable added : int;
  mutable removed : int;
  missing : (string * string, Value.typ) Hashtbl.t;  (* properties to declare: (predicate, suffix) *)
  opts : options;
}

let view w = w.fork.fv

let gname_of_node = function Some (Const t) -> (match t with S.Iri s -> Some s | _ -> None) | _ -> None

(* the property of a triple's predicate, object kind and graph; recorded as missing when there is none *)
let prop_for w ~pred kind graph =
  let suffix = M.suffix_of kind graph in
  match M.property_of (view w) w.vo ~pred ~suffix with
  | Some p -> Some p
  | None -> Hashtbl.replace w.missing (pred, suffix) (M.typ_of kind); None

(* one group of changes on the fork: its new things' ids *)
let apply w (ops : op list) =
  if ops <> [] then begin
    w.count <- w.count + List.length ops;
    if w.count > w.opts.max_changes then stop (Limit (Printf.sprintf "an update of more than %d changes (its group would be too large)" w.opts.max_changes));
    match fork_write w.fork ~why:w.opts.why ops with
    | Ok r ->
      (* a table: read in the list for each change, the new things of a group cost their square *)
      let made = Hashtbl.create (List.length r.things) in
      List.iter (fun (k, x) -> if not (Hashtbl.mem made k) then Hashtbl.replace made k x) r.things;
      let real k = if k < 0 then (match Hashtbl.find_opt made k with Some x -> x | None -> k) else k in
      let fix = function
        | Add (e, p, x) -> Add (real e, p, (match x with Link t -> Link (real t) | x -> x))
        | Retract (e, p, x) -> Retract (real e, p, (match x with Link t -> Link (real t) | x -> x))
        | op -> op
      in
      w.ops <- List.rev_append (List.map fix ops) w.ops
    | Error e -> stop (Write e)
  end

(* a builder of one group's operations: new things for new IRIs and blank nodes *)
type batch = { mutable bops : op list; mutable next : int; iris : (string, int) Hashtbl.t; blanks : (string, int) Hashtbl.t }

let batch () = { bops = []; next = 0; iris = Hashtbl.create 16; blanks = Hashtbl.create 16 }

let thing_for w b (t : S.t) =
  match t with
  | S.Thing x -> Some x
  | S.Iri s -> (
    match M.thing_of (view w) w.vo s with
    | Some x -> Some x
    | None -> (
      match Hashtbl.find_opt b.iris s with
      | Some k -> Some k
      | None ->
        b.next <- b.next - 1;
        Hashtbl.replace b.iris s b.next;
        b.bops <- Add (b.next, w.vo.iri, Text s) :: b.bops;
        Some b.next))
  | S.Bnode l -> (
    match Hashtbl.find_opt b.blanks l with
    | Some k -> Some k
    | None -> b.next <- b.next - 1; Hashtbl.replace b.blanks l b.next; Some b.next)
  | S.Lit _ -> None

(* an existing thing of a term (deletions touch only what is there) *)
let existing w (t : S.t) = match t with S.Thing x -> Some x | S.Iri s -> M.thing_of (view w) w.vo s | _ -> None

let pred_iri w p = match p with S.Iri x -> Some x | S.Thing x -> (match values (view w) x w.vo.iri with Text s :: _ -> Some s | _ -> None) | _ -> None

let insert w b (s, p, o, g) =
  let subject_ok = match s with S.Lit _ -> false | _ -> true in
  if subject_ok && w.opts.may_write_graph g then
    match pred_iri w p with
    | None -> ()
    | Some pred -> (
      let kind = match o with S.Lit _ -> D.kind_of_term o | _ -> Some M.Link in
      match Option.bind kind (fun k -> Option.map (fun p -> k, p) (prop_for w ~pred k g)) with
      | None -> ()
      | Some (kind, prop) -> (
        match thing_for w b s with
        | None -> ()
        | Some e -> (
          let value = match o with S.Lit _ -> D.value_of_term kind o | _ -> Option.map (fun x -> Value.Link x) (thing_for w b o) in
          match value with
          | Some x -> b.bops <- Add (e, prop, x) :: b.bops; w.added <- w.added + 1
          | None -> ())))

let delete w b (s, p, o, g) =
  if w.opts.may_write_graph g then
    let v = view w in
    match existing w s, pred_iri w p with
    | Some e, Some pred -> (
      let kind = match o with S.Iri _ -> Some M.Link | _ -> D.kind_of_term o in
      let value = match o with S.Iri s -> Option.map (fun x -> Value.Link x) (M.thing_of v w.vo s) | S.Thing x -> Some (Link x) | _ -> Option.bind kind (fun k -> D.value_of_term k o) in
      match kind, value with
      | Some kind, Some x -> (
        match M.property_of v w.vo ~pred ~suffix:(M.suffix_of kind g) with
        | Some prop ->
          (* asserted facts only: a derived one comes back from its rule *)
          let asserted = ref false in
          Store.iter_values_st v e prop (fun word st -> if st = 1 && Value.equal (Store.value v (match describe v prop with Some d -> d.typ | None -> Tlink) word) x then asserted := true);
          if !asserted then (b.bops <- Retract (e, prop, x) :: b.bops; w.removed <- w.removed + 1)
        | None -> ())
      | _ -> ())
    | _ -> ()

let flush w b = apply w (List.rev b.bops); b.bops <- []

(* the triples of a graph of the fork's view: (s, p, o) terms *)
let graph_triples w (g : string option) =
  let d = D.make (view w) in
  let out = ref [] in
  D.triples d [ g ] (fun s p o -> out := (s, p, o) :: !out);
  List.rev !out

let graph_exists w g = D.graph_exists (D.make (view w)) g

let created_prop w = match property (view w) "rdf/graph" with Some p -> p | None -> stop (Refused "rdf/graph is not declared")

let mark w g on =
  let b = batch () in
  match thing_for w b (S.Iri g) with
  | Some t ->
    let gp = created_prop w in
    if on then b.bops <- Add (t, gp, Bool true) :: b.bops
    else if List.exists (fun x -> Value.equal x (Bool true)) (values (view w) t gp) then b.bops <- Retract (t, gp, Bool true) :: b.bops;
    flush w b
  | None -> ()

let clear_graph w (g : string option) =
  let b = batch () in
  List.iter (fun (s, p, o) -> delete w b (s, p, o, g)) (graph_triples w g);
  flush w b

(* the dataset of a WHERE: USING / USING NAMED, else WITH's graph as the default *)
let where_opts w ~with_ ~using ~using_named =
  let q = Q.default_options in
  ignore w;
  if using <> [] || using_named <> [] then { q with default_graphs = Some using; named_graphs = Some using_named }
  else match with_ with Some g -> { q with default_graphs = Some [ g ] } | None -> q

(* the solutions of a pattern on the fork's view *)
let solve w (opts : Q.options) (pattern : alg) =
  let d = D.make ?timeout:w.opts.timeout (view w) in
  let env = Q.make_env { opts with timeout = w.opts.timeout; base = w.opts.base } d pattern ~from:[] ~from_named:[] in
  let sols = E.eval env env.ds.default pattern in
  env, sols

let instantiate env (s : E.sol) k (n : node) : S.t option =
  match n with
  | Var v -> (match Hashtbl.find_opt env.E.vars v with Some i -> s.(i) | None -> None)
  | Const t -> Some (D.resolve env.E.d t)
  | Blank l -> Some (S.Bnode (Printf.sprintf "%s_%d" l k))

let quad_of env s k ~default (q : quad_pattern) =
  match instantiate env s k q.qt.s, instantiate env s k q.qt.p, instantiate env s k q.qt.o with
  | Some a, Some b, Some c -> (
    let g : D.gkey option = match q.qg with None -> Some default | Some n -> (match instantiate env s k n with Some t -> D.key_of_term env.E.d t | None -> None) in
    match g with
    | Some g -> Some (a, b, c, g)
    | None -> None)
  | _ -> None

(* a quad pattern as a group graph pattern (DELETE WHERE) *)
let as_group (qs : quad_pattern list) : group =
  let tp (q : quad_pattern) = Tp q.qt in
  let dflt = List.filter (fun q -> q.qg = None) qs in
  let named = List.filter (fun q -> q.qg <> None) qs in
  let graphs = List.sort_uniq compare (List.filter_map (fun q -> q.qg) named) in
  (if dflt = [] then [] else [ Triples (List.map tp dflt) ])
  @ List.map (fun g -> Graph (g, [ Triples (List.map tp (List.filter (fun q -> q.qg = Some g) named)) ])) graphs

let graph_key = function Default -> None | Named g -> Some g | _ -> None

let rec do_op w (op : update_op) =
  match op with
  | Insert_data qs ->
    let b = batch () in
    List.iter
      (fun (q : quad_pattern) ->
        let term = function Const t -> Some t | Blank l -> Some (S.Bnode l) | Var _ -> None in
        match term q.qt.s, term q.qt.p, term q.qt.o with
        | Some s, Some p, Some o -> insert w b (s, p, o, gname_of_node q.qg)
        | _ -> ())
      qs;
    flush w b
  | Delete_data qs ->
    let b = batch () in
    List.iter
      (fun (q : quad_pattern) ->
        match q.qt.s, q.qt.p, q.qt.o with
        | Const s, Const p, Const o -> delete w b (s, p, o, gname_of_node q.qg)
        | _ -> ())
      qs;
    flush w b
  | Delete_where qs -> do_op w (Modify { with_ = None; delete = qs; insert = []; using = []; using_named = []; where = as_group qs })
  | Modify { with_; delete = dels; insert = ins; using; using_named; where } ->
    (* the protocol's using-graph-uri and using-named-graph-uri: refused beside USING or WITH (SPARQL 1.1 Protocol, 2.2.3) *)
    if (w.opts.using <> None || w.opts.using_named <> None) && (using <> [] || using_named <> [] || with_ <> None) then
      stop (Refused "using-graph-uri or using-named-graph-uri beside USING or WITH");
    let using = match w.opts.using with Some l -> l | None -> using and using_named = match w.opts.using_named with Some l -> l | None -> using_named in
    let pattern = Sparql_alg.pattern where in
    let env, sols = solve w (where_opts w ~with_ ~using ~using_named) pattern in
    let default = with_ in
    let b = batch () in
    List.iteri (fun k s -> List.iter (fun q -> match quad_of env s k ~default q with Some x -> delete w b x | None -> ()) dels) sols;
    flush w b;
    let b = batch () in
    List.iteri (fun k s -> List.iter (fun q -> match quad_of env s k ~default q with Some x -> insert w b x | None -> ()) ins) sols;
    flush w b
  | Load { silent; src; into } -> (
    match w.opts.load src with
    | Error m -> if not silent then stop (Refused m)
    | Ok quads ->
      let b = batch () in
      let term = function T.Iri i -> S.Iri i | T.Blank l -> S.Bnode ("load_" ^ l) | T.Literal l -> S.Lit { lex = l.lex; dt = l.dt; lang = l.lang } in
      List.iter
        (fun (q : T.quad) ->
          let g = match into, q.g with Some g, _ -> Some g | None, Some (T.Iri g) -> Some g | _ -> None in
          insert w b (term q.s, S.Iri q.p, term q.o, g))
        quads;
      flush w b)
  | Clear (silent, r) -> (
    match r with
    | Default -> clear_graph w None
    | Named g -> if graph_exists w g then clear_graph w (Some g) else if not silent then stop (Refused (Printf.sprintf "CLEAR: no graph <%s>" g))
    | All_named -> List.iter (fun g -> clear_graph w (Some g)) (D.named_graphs (D.make (view w)))
    | All -> clear_graph w None; List.iter (fun g -> clear_graph w (Some g)) (D.named_graphs (D.make (view w))))
  | Drop (silent, r) -> (
    let drop g = clear_graph w (Some g); mark w g false in
    match r with
    | Default -> clear_graph w None
    | Named g -> if graph_exists w g then drop g else if not silent then stop (Refused (Printf.sprintf "DROP: no graph <%s>" g))
    | All_named -> List.iter drop (D.named_graphs (D.make (view w)))
    | All -> clear_graph w None; List.iter drop (D.named_graphs (D.make (view w))))
  | Create (silent, g) -> if graph_exists w g then (if not silent then stop (Refused (Printf.sprintf "CREATE: the graph <%s> exists" g))) else mark w g true
  | Add_ (silent, a, b') -> copy_into w ~silent a b' ~clear:false ~drop_source:false
  | Copy (silent, a, b') -> copy_into w ~silent a b' ~clear:true ~drop_source:false
  | Move (silent, a, b') -> copy_into w ~silent a b' ~clear:true ~drop_source:true

and copy_into w ~silent a b' ~clear ~drop_source =
  let src = graph_key a and dst = graph_key b' in
  if src = dst then ()
  else if (match src with Some g -> not (graph_exists w g) | None -> false) then (if not silent then stop (Refused "the source graph does not exist"))
  else begin
    let triples = graph_triples w src in
    if clear then clear_graph w dst;
    (match dst with Some g -> mark w g true | None -> ());
    let b = batch () in
    List.iter (fun (s, p, o) -> insert w b (s, p, o, dst)) triples;
    flush w b;
    if drop_source then (clear_graph w src; match src with Some g -> mark w g false | None -> ())
  end

(* the properties a pass found missing, declared with their members (as a load makes them) *)
let declare_missing (target : M.backend) vo missing =
  let props = Hashtbl.fold (fun (pred, suffix) typ acc -> (pred, suffix, typ) :: acc) missing [] in
  let ( let* ) = Result.bind in
  let* ids = target.declare (List.map (fun (pred, suffix, typ) -> prop ~many:true (M.name_of ~pred ~suffix) typ) props) in
  let v = target.view () in
  let ops = ref [] and next = ref 0 and made = Hashtbl.create 8 in
  List.iter2
    (fun (pred, suffix, _) p ->
      let _, graph = M.split_suffix suffix in
      if graph = None && M.member_of v vo p = None then begin
        let t =
          match M.thing_of v vo pred with
          | Some t -> t
          | None -> (
            match Hashtbl.find_opt made pred with
            | Some k -> k
            | None -> decr next; Hashtbl.replace made pred !next; ops := Add (!next, vo.iri, Text pred) :: !ops; !next)
        in
        decr next;
        let m = !next in
        ops := Add (m, vo.o.property, Link p) :: Add (m, vo.kind, Text suffix) :: Add (m, vo.predicate, Link t) :: !ops
      end)
    props ids;
  if !ops = [] then Ok () else Result.map ignore (target.write ~why:"rdf: members" (List.rev !ops))

let run ?(opts = default_options) (target : M.backend) (text : string) : (summary, error) result =
  try
    let u = check (Sparql_parse.update ~base:opts.base ~prefixes:opts.prefixes text) in
    let vo = match M.setup_via target with Ok vo -> vo | Error e -> stop (Write e) in
    (match property (target.view ()) "rdf/graph" with
     | Some _ -> ()
     | None -> (match target.declare [ prop "rdf/graph" Tbool ] with Ok _ -> () | Error e -> stop (Write e)));
    let rec pass k =
      let v = target.view () in
      let w =
        { vo; fork = { fv = Store.fork v }; base_max = Store.max_thing v; ops = []; count = 0; added = 0; removed = 0; missing = Hashtbl.create 4; opts }
      in
      (* an operation refused while properties are missing may only be refused for want of them (a graph its
         operation before did not fill): declared, the request is worked out again *)
      (try List.iter (do_op w) u with Stop (Refused _) when Hashtbl.length w.missing > 0 -> ());
      if Hashtbl.length w.missing > 0 then begin
        if k >= 4 then stop (Refused "the properties of this update could not be declared");
        (match declare_missing target vo w.missing with Ok () -> () | Error e -> stop (Write e));
        pass (k + 1)
      end
      else w
    in
    let w = pass 0 in
    (* the fork's changes, its own things back to new things of the group *)
    let ops = List.rev w.ops in
    if ops = [] then Ok { group = None; added = 0; removed = 0 }
    else begin
      let fresh = Hashtbl.create 16 and n = ref 0 in
      let back x = if x > w.base_max then (match Hashtbl.find_opt fresh x with Some k -> k | None -> decr n; Hashtbl.replace fresh x !n; !n) else x in
      let ops =
        List.map
          (function
            | Add (e, p, x) -> Add (back e, p, (match x with Link t -> Link (back t) | x -> x))
            | Retract (e, p, x) -> Retract (back e, p, (match x with Link t -> Link (back t) | x -> x))
            | op -> op)
          ops
      in
      match target.write ~why:opts.why ops with
      | Ok r -> Ok { group = Some r.group; added = w.added; removed = w.removed }
      | Error e -> Error (Write e)
    end
  with
  | Sparql_parse.Syntax (l, c, m) -> Error (Syntax (l, c, m))
  | Sparql_alg.Bad m -> Error (Refused m)
  | Stop e -> Error e
  | D.Timeout | D.Cancelled -> Error Timeout
  | E.Limit m -> Error (Limit m)
  | D.Too_many_rows n -> Error (Limit (Printf.sprintf "more than %d solutions in one step" n))
  | S.Error m -> Error (Refused m)
