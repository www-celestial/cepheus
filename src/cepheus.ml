module Bulk = Bulk
module Fulltext = Fulltext
module Lang = Lang
module Search_hook = Search_hook
module Codec = Codec
module Crc32c = Crc32c
module Disk = Disk
module El_hook = El_hook
module Expr = Expr
module Formula_hook = Formula_hook
module Regex = Regex
module Utf8 = Utf8
module Plugin = Plugin
module Engine = Engine
module Group = Group
module Pack = Pack
module Pages = Pages
module Pool = Pool
module Writers = Writers
module Histogram = Histogram
module Journal = Journal
module Migrate = Migrate
module Query = Query
module Reason = Reason
module Resolve = Resolve
module Rules = Rules
module Rng = Rng
module Schema = Schema
module Sim_disk = Sim_disk
module Mem_disk = Mem_disk
module Snapshot = Snapshot
module Store = Store
module Value = Value
module Wal = Wal
module Zone = Zone
module Formula_clock = Formula_clock
module History = History

type value = Value.t = Int of int | Float of float | Bool of bool | Text of string | Date of int | Money of int | Link of int
type typ = Value.typ = Tint | Tfloat | Tbool | Ttext | Tdate | Tmoney of int | Tlink

type error = Engine.error =
  | Conflict of string
  | Invalid of string
  | Not_unique of string
  | Damaged of string
  | Io of string
  | Busy of string
  | Closed
  | Timeout of string

let message = Engine.message

(* a fork's history is its groups, kept in memory, the newest first: at most History.cap changes (and a quarter more
   before the oldest go); [oldest] the oldest view it reaches *)
type fork = { mutable fv : Store.view; fm : Mutex.t; mutable past : Group.t list; mutable past_n : int; mutable oldest : int }
type db = Durable of Engine.live | Temporary of fork
type view = Store.view

let open_on disk dir = Result.map (fun e -> Durable (Engine.start e)) (Engine.open_ disk dir)
let open_ dir = open_on Disk.real dir
let jump_next db n = match db with Durable l -> Engine.jump_next l n | Temporary _ -> ()
let close = function Durable l -> Engine.stop l | Temporary _ -> ()
let view = function Durable l -> Atomic.get l.e.published | Temporary f -> f.fv
let group (v : view) = v.group
let fork v = Temporary { fv = Store.fork v; fm = Mutex.create (); past = []; past_n = 0; oldest = v.group }

(* a group a fork wrote, kept: the oldest groups past History.cap changes go *)
let keep_group f (g : Group.t) =
  f.past <- g :: f.past;
  f.past_n <- f.past_n + Array.length g.changes;
  if f.past_n > !History.cap + (!History.cap / 4) then begin
    let rec take acc n = function
      | [] -> List.rev acc, n, None
      | (x : Group.t) :: r ->
        let n' = n + Array.length x.changes in
        if n' > !History.cap && acc <> [] then List.rev acc, n, Some x.n else take (x :: acc) n' r
    in
    let kept, n, cut = take [] 0 f.past in
    f.past <- kept;
    f.past_n <- n;
    Option.iter (fun m -> f.oldest <- m) cut
  end
let empty = Resolve.empty

type op = Resolve.op =
  | Add of int * int * value
  | Retract of int * int * value
  | Expect of int * int * value option
  | Incr of int * int * int * (int * int) option
  | Delete of int * string
  | Erase of int * string
type receipt = Engine.receipt = { group : int; things : (int * int) list }

let write db ?(by = 0) ?(why = "") ops =
  match db with
  | Durable l -> Engine.write l ops by why
  | Temporary f ->
    Mutex.protect f.fm (fun () ->
        let v = f.fv in
        match Resolve.resolve v ~n:(v.group + 1) ~time:(Disk.real.now ()) ~by ~why ops with
        | Ok (v', g, temps) ->
          f.fv <- v';
          keep_group f g;
          Ok { group = v'.group; things = temps }
        | Error e -> Error (Engine.of_resolve e))

let thing r k = List.assoc k r.things

exception Found of int

type prop = Schema.prop = { name : string; typ : typ; many : bool; unique : bool }

let prop ?(many = false) ?(unique = false) name typ = { name; typ; many; unique }
let property (v : view) n = Schema.by_name v.schema n
let describe (v : view) p = Schema.find v.schema p

type schema_use = Schema.use = { properties : int; rules : int; free : int }

let schema_use = Resolve.schema_use

type on_delete = Schema.on_delete = Refuse | Cascade | Clear

let link (v : view) p = match Schema.link v.schema p with Some l -> Some (l.kind, l.on_delete) | None -> None

let rec link_to db links =
  let v = view db in
  match List.find_opt (fun (p, _, _) -> Schema.find v.schema p = None) links with
  | Some (p, _, _) -> Error (Invalid (Printf.sprintf "no property %d" p))
  | None -> (
    let named = List.map (fun (p, kind, on_delete) -> p, (Option.get (Schema.find v.schema p)).name, { Schema.kind; on_delete }) links in
    match Resolve.link_ops (Schema.link v.schema) named with
    | Error m -> Error (Invalid m)
    | Ok [] -> Ok ()
    | Ok ops -> (
      match write db ~why:"cepheus: links" ops with
      | Ok _ -> Ok ()
      | Error (Conflict _) -> link_to db links (* another writer named a kind for one of them meanwhile: read again *)
      | Error e -> Error e))

(* [within db [ (date, client) ]]: each p2 ordered within its p1, in one group (Resolve.within_ops); a declaration
   that lost a race is read again *)
let rec within db pairs =
  let v = view db in
  let name p = match Schema.find v.schema p with Some d -> d.name | None -> string_of_int p in
  match List.find_opt (fun p -> Schema.find v.schema p = None || Schema.is_system p) (List.concat_map (fun (p2, p1) -> [ p2; p1 ]) pairs) with
  | Some p -> Error (Invalid (Printf.sprintf "no property %d" p))
  | None -> (
    match Resolve.within_ops (fun p2 -> Option.map (fun p1 -> p1, name p1) (Schema.within v.schema p2)) (List.map (fun (p2, p1) -> p2, name p2, p1, name p1) pairs) with
    | Error m -> Error (Invalid m)
    | Ok [] -> Ok ()
    | Ok ops -> (
      match write db ~why:"cepheus: within" ops with
      | Ok _ -> Ok ()
      | Error (Conflict _) -> within db pairs (* another writer declared one of them meanwhile: read again *)
      | Error e -> Error e))

(* [search db [ (notes, "fr") ]]: each text property made searchable in its language, in one group (Resolve.search_ops);
   a declaration that lost a race is read again *)
let rec search db props =
  let v = view db in
  match List.find_opt (fun (p, _) -> Schema.find v.schema p = None || Schema.is_system p) props with
  | Some (p, _) -> Error (Invalid (Printf.sprintf "no property %d" p))
  | None -> (
    let d p = Option.get (Schema.find v.schema p) in
    match Resolve.search_ops (fun p -> Option.map Lang.name (Schema.search v.schema p)) (List.map (fun (p, l) -> p, (d p).name, (d p).typ, l) props) with
    | Error m -> Error (Invalid m)
    | Ok [] -> Ok ()
    | Ok ops -> (
      match write db ~why:"cepheus: search" ops with
      | Ok _ -> Ok ()
      | Error (Conflict _) -> search db props (* another writer declared one of them meanwhile: read again *)
      | Error e -> Error e))

let snippet ?width lang q text = (Fulltext.get ()).snippet ?width lang q text

(* [keep db [ ("visit", 30) ]]: each property of each kind holds [p cepheus/keep days] (0: none), in one group (those
   already so are left; a race lost is read again) *)
let retention (v : view) = Engine.retention v

let rec keep db kinds =
  let v = view db in
  let ix = Schema.index v.schema in
  match List.find_opt (fun (k, d) -> d < 0 || Schema.kind_id ix k < 0) kinds with
  | Some (k, d) when d < 0 -> Error (Invalid (Printf.sprintf "keep %s: %d days; a retention is 1 day or more (0: none)" k d))
  | Some (k, _) -> Error (Invalid (Printf.sprintf "keep: the kind %s has no property in this database" k))
  | None -> (
    let ops =
      List.concat_map
        (fun (k, d) ->
          List.concat_map
            (fun p ->
              let old = ref [] in
              Store.iter_values v p Schema.p_keep (fun w -> old := Store.value v Value.Tint w :: !old);
              match !old, d with
              | [ Int o ], d when o = d -> []
              | [], 0 -> []
              | old, 0 -> List.map (fun x -> Retract (p, Schema.p_keep, x)) old
              | [], d -> [ Add (p, Schema.p_keep, Int d); Expect (p, Schema.p_keep, None) ]
              | old, d -> Add (p, Schema.p_keep, Int d) :: List.map (fun x -> Expect (p, Schema.p_keep, Some x)) old)
            (Array.to_list ix.members.(Schema.kind_id ix k)))
        kinds
    in
    if ops = [] then Ok ()
    else
      match write db ~why:"cepheus: keep" ops with
      | Ok _ -> Ok ()
      | Error (Conflict _) -> keep db kinds (* another writer changed one meanwhile: read again *)
      | Error e -> Error e)

let rec declare db props =
  match Resolve.declare (view db) props with
  | Error m -> Error (Invalid m)
  | Ok (ids, []) -> Ok ids
  | Ok (ids, ops) -> (
    match write db ~why:"cepheus: declare" ops with
    | Ok _ -> Ok ids
    | Error (Conflict _) -> declare db props (* another writer took the id meanwhile: read again *)
    | Error e -> Error e)

(* ---- rules ---- *)

type term = Query.term = Var of int | Thing of int | Val of value
type pattern = Query.pattern = { e : term; p : int; v : term }
type head = Rules.head = Give of pattern | Never

let prop_var = Rules.prop_var
let every = Rules.every
let absent = Rules.absent
let aggregate = Rules.aggregate
let bind = Rules.bind
let test = Rules.test
let optional = Rules.optional
let errors_into = Rules.errors_into
let over_head = Rules.over_head
type rule = Rules.t = { name : string; vars : int; where : pattern list; ranges : (int * value * value) list; head : head }

let rec define db (rules : rule list) =
  let v = view db in
  let next = ref Schema.first_prop in
  let ops = ref [] and ids = ref [] and bad = ref None in
  List.iter
    (fun (r : rule) ->
      let text = Rules.to_text r in
      match Schema.rule_by_name v.schema r.name with
      | Some id ->
        ids := id :: !ids;
        (match Schema.rule v.schema id with
         | Some (_, t) when t = text -> ()
         | _ -> ops := Add (id, Schema.p_rule, Text text) :: !ops)
      | None ->
        if Schema.by_name v.schema r.name <> None then bad := Some (Invalid (Printf.sprintf "%s is the name of a property" r.name))
        else if !bad = None then (
          match Resolve.free_number v next r.name with
          | Error m -> bad := Some (Invalid m)
          | Ok id ->
            ids := id :: !ids;
            ops := Add (id, Schema.p_rule, Text text) :: Add (id, Schema.p_name, Text r.name) :: Expect (id, Schema.p_name, None) :: !ops))
    rules;
  match !bad with
  | Some e -> Error e
  | None ->
    if !ops = [] then Ok (List.rev !ids)
    else (
      match write db ~why:"cepheus: rules" (List.rev !ops) with
      | Ok _ -> Ok (List.rev !ids)
      | Error (Conflict _) -> define db rules
      | Error e -> Error e)

let undefine db names =
  let v = view db in
  let ops =
    List.concat_map
      (fun n ->
        match Schema.rule_by_name v.schema n with
        | Some id -> (
          match Schema.rule v.schema id with
          | Some (_, t) -> [ Retract (id, Schema.p_rule, Text t); Retract (id, Schema.p_name, Text n) ]
          | None -> [])
        | None -> [])
      names
  in
  if ops = [] then Ok () else Result.map (fun _ -> ()) (write db ~why:"cepheus: rules" ops)

(* ---- OWL 2 RL, a library of rules (src/owl.ml) ---- *)

module Owl = struct
  include Owl

  (* the vocabulary declared, and owl:Thing and owl:Nothing made, once: what is there already is kept *)
  let rec setup db =
    match declare db (List.map (fun (n, typ, many, unique) -> prop ~many ~unique n typ) vocabulary) with
    | Error e -> Error e
    | Ok ids -> (
      let builtin = List.nth ids (List.length ids - 1) in
      let v = view db in
      let find s = match Store.word v (Value.Text s) with Some w -> (match Store.iter_things v builtin w (fun e -> raise_notrace (Found e)) with () -> None | exception Found e -> Some e) | None -> None in
      match find "Thing", find "Nothing" with
      | Some thing, Some nothing -> Ok (make ids ~thing ~nothing)
      | t, n -> (
        let ops = (match t with None -> [ Add (-1, builtin, Text "Thing") ] | Some _ -> []) @ (match n with None -> [ Add (-2, builtin, Text "Nothing") ] | Some _ -> []) in
        match write db ~why:"cepheus: owl" ops with
        | Ok _ | Error (Not_unique _) -> setup db
        | Error e -> Error e))

  (* the description thing of a property: the thing whose owl/Property is p, if one *)
  let description (t : t) (v : view) p = match Store.iter_things v t.property p (fun e -> raise_notrace (Found e)) with () -> None | exception Found e -> Some e
end

(* ---- the EL reasoner: its vocabulary and its rule (its code: dl/, a plugin, El_hook) ---- *)

module Dl = struct
  type t = {
    owl : Owl.t;
    reasoner : int;
    sub_class_of : int;
    direct_sub_class_of : int;
    equivalent_class : int;
    type_ : int;
    direct_type : int;
    reflexive : int;
    has_self : int;
  }

  let vocabulary = El_hook.vocabulary

  let setup db =
    match Owl.setup db with
    | Error e -> Error e
    | Ok owl -> (
      match declare db (List.map (fun (n, typ, many, unique) -> prop ~many ~unique n typ) vocabulary) with
      | Ok [ reasoner; sub_class_of; direct_sub_class_of; equivalent_class; type_; direct_type; reflexive; has_self ] ->
        Ok { owl; reasoner; sub_class_of; direct_sub_class_of; equivalent_class; type_; direct_type; reflexive; has_self }
      | Ok _ -> Error (Invalid "Dl.setup: the vocabulary")
      | Error e -> Error e)

  let el t = El_hook.rule ~thing:t.owl.thing ~reasoner:t.reasoner
end

type proof = Reason.proof =
  | Given of { e : int; p : int; v : value }
  | By of { rule : string; e : int; p : int; v : value; from : proof list }

(* a thing named, and a thing as the value, read as their classes' representatives (as get and values read them) *)
let why (v : view) e p x =
  let e = Query.rep v e and x = match x with Link t -> Link (Query.rep v t) | x -> x in
  match Store.word v x with None -> None | Some w -> Reason.why v e p w

let sources = Reason.sources
let rule_budget = Reason.budget_base, Reason.budget_per
let change_budget = Reason.change_per
let work_budget = Reason.work_per

let typ_of (v : view) p = match Schema.find v.schema p with Some d -> Some d.typ | None -> None

(* ---- classes of equal things ---- *)

let same (v : view) x = Query.same v x

let get (v : view) e =
  let e = Query.rep v e in
  let out = ref [] in
  (* a retired property's facts (a change of the schema), left for the sweep, are no longer the thing's *)
  Store.iter_facts v e (fun p w -> match typ_of v p with Some t when not (Schema.retired v.schema p) -> out := (p, Store.value v t w) :: !out | _ -> ());
  List.sort compare !out

let values (v : view) e p =
  let e = Query.rep v e in
  match typ_of v p with
  | None -> []
  | Some t ->
    let out = ref [] in
    Store.iter_values v e p (fun w -> out := Store.value v t w :: !out);
    List.rev !out

let things (v : view) p x =
  let x = match x with Link t -> Link (Query.rep v t) | x -> x in
  match Store.word v x with
  | None -> []
  | Some w ->
    let out = ref [] in
    Store.iter_things v p w (fun e -> out := e :: !out);
    List.sort compare !out

type query = Query.t = { vars : int; where : pattern list; ranges : (int * value * value) list }

(* a question's time, in seconds: its stop (none when not given) *)
let stop_of = function
  | None -> None
  | Some t ->
    if Float.is_nan t || t <= 0. then invalid_arg (Printf.sprintf "Cepheus: a question's timeout is a number of seconds above 0, not %g" t);
    Some (Query.stop t)

let find ?timeout v q =
  let stop = stop_of timeout in
  try Ok (Query.rows ?stop v q)
  with Query.Bad m -> Error (Invalid m) | Pages.Unreadable m -> Error (Damaged m) | Query.Timeout t -> Error (Timeout (Query.timeout_message t))

module Question = Question

(* a domain's rows of [ask], in chunks: the newest [cur] with [n] rows, then the full ones and those of the domains
   merged into it ([full], the newest first, each with its count); the word and value of each column in its row
   before. The list of the answer is made once at the end, from the last row back: a row costs one cell of a chunk
   and one of the list, where a list a domain then joined cost two cells of a list *)
type rows = { mutable cur : Value.t array array; mutable n : int; mutable full : (Value.t array array * int) list; word : int array; last : Value.t array }

(* a chunk of 256 rows is a block of the minor heap (its 256 words, Max_young_wosize); the first ones smaller, so that
   a small answer makes a small chunk *)
let chunk_max = 256

let push_row a (r : Value.t array) =
  if a.n = Array.length a.cur then begin
    if a.n > 0 then a.full <- (a.cur, a.n) :: a.full;
    a.cur <- Array.make (min chunk_max (max 8 (2 * a.n))) [||];
    a.n <- 0
  end;
  Array.unsafe_set a.cur a.n r;
  a.n <- a.n + 1

let rows_list a =
  let l = ref [] in
  let add (c, n) = for i = n - 1 downto 0 do l := Array.unsafe_get c i :: !l done in
  add (a.cur, a.n);
  List.iter add a.full;
  !l

let ask ?timeout v (q : Question.t) =
  let stop = stop_of timeout in
  try
    let where = List.filter_map (function Ask.Pattern p -> Some p | _ -> None) q.items in
    let ranges = List.filter_map (function Ask.Range (x, lo, hi) -> Some (x, lo, hi) | _ -> None) q.items in
    let extra = List.filter (function Ask.Pattern _ | Ask.Range _ -> false | _ -> true) q.items in
    if Ask.has_forms extra then begin
      (* its formulas (Bind, Test): rows of values *)
      let order = { Top.keys = q.sort; limit = q.limit; after = q.after } in
      let _, _, rows = Ask.formula_answer ?stop v { Query.vars = q.vars; where; ranges } extra ~give:q.give ~order in
      Ok (Array.to_list rows)
    end
    else
    (* its Truncs: columns computed from a date as a row is given *)
    let computed = Ask.computed extra in
    let _, extra = Ask.truncs extra in
    let base = { Query.vars = q.vars; where; ranges } in
    let t = Ask.compile v base extra in
    let found = if Array.length t.matches > 0 then Some (fun () -> Ask.found_of t v) else None in
    let derived = Ask.derived ~name:(fun x -> Ask.var_name v (Ask.patterns base extra) x) ?found ~vars:q.vars ~outer:(fun x -> t.outer.(x)) (Ask.typs_of t) computed in
    let ctyps = Ask.computed_typs computed in
    let nd = Array.length derived in
    let give = if Array.length q.give = 0 then Array.of_list (List.filter (fun x -> t.outer.(x)) (List.init q.vars Fun.id)) else q.give in
    Array.iter (fun x -> if x < 0 || x >= q.vars + nd || (x < q.vars && not t.outer.(x)) then Query.bad "give: variable %d is not one of the question's" x) give;
    let ty = Ask.typs_of t in
    let typs = Array.map (fun x -> if x < q.vars then ty.(x) else ctyps.(x - q.vars)) give in
    let masked = Array.length t.opts > 0 in
    let src =
      { Top.fold =
          (fun window ~seq ~init ~step ~merge ->
            match window with
            | None -> Ask.fold ~seq ~shared:true ?stop v t ~init ~step ~merge
            | Some (Top.Range (x, lo, hi)) -> Ask.fold ~seq ~shared:true ?stop ~range:(x, lo, hi) v t ~init ~step ~merge
            | Some (Top.Words (x, ws)) -> Ask.fold ~seq ~shared:true ?stop ~words:(x, ws) v t ~init ~step ~merge);
        project = (if nd = 0 then Ask.projector t give else Ask.derived_projector ~vars:q.vars ~mask:masked derived give);
        var = (fun c -> if give.(c) < q.vars then Some give.(c) else None);
        lead = Top.lead v base;
        ranked = (fun c -> Ask.ranked ?stop t v ~vars:q.vars computed give.(c));
        estimate = (fun () -> Ask.estimate v t) }
    in
    let order = { Top.keys = q.sort; limit = q.limit; after = q.after } in
    let k = Array.length give in
    let values r = Array.init k (fun i -> if masked && Top.missing k r i then Value.missing else Store.value v typs.(i) r.(i)) in
    if order = Top.none then begin
      (* each row's values made in the step, by the domain that found it, from its binding (no row of words between);
         a domain's rows in a list, newest first, and the lists of the domains joined at the end in their order *)
      (* a column's value made again only when its word changes from the domain's row before (the outer variables of
         a join repeat over the inner ones): the same immutable value shared, one allocation the less a cell *)
      let cell a (b : int array) i =
        let x = Array.unsafe_get give i in
        if masked && (Array.unsafe_get b q.vars lsr x) land 1 = 1 then Value.missing
        else begin
          let w = Array.unsafe_get b x in
          let last = Array.unsafe_get a.last i in
          if last != Value.missing && Array.unsafe_get a.word i = w then last
          else begin
            let y = Store.value v (Array.unsafe_get typs i) w in
            Array.unsafe_set a.word i w;
            Array.unsafe_set a.last i y;
            y
          end
        end
      in
      (* a row of up to 4 columns made as an array literal (allocated in place, no call to the runtime) *)
      let row =
        if nd > 0 then fun _ b -> values (src.project b)
        else
          match k with
          | 0 -> fun _ _ -> [||]
          | 1 -> fun a b -> [| cell a b 0 |]
          | 2 -> fun a b -> let c0 = cell a b 0 in let c1 = cell a b 1 in [| c0; c1 |]
          | 3 -> fun a b -> let c0 = cell a b 0 in let c1 = cell a b 1 in let c2 = cell a b 2 in [| c0; c1; c2 |]
          | 4 -> fun a b -> let c0 = cell a b 0 in let c1 = cell a b 1 in let c2 = cell a b 2 in let c3 = cell a b 3 in [| c0; c1; c2; c3 |]
          | _ -> fun a b -> let r = Array.make k Value.missing in for i = 0 to k - 1 do Array.unsafe_set r i (cell a b i) done; r
      in
      let acc =
        Ask.fold ~shared:true ?stop v t ~init:(fun () -> { cur = [||]; n = 0; full = []; word = Array.make k 0; last = Array.make k Value.missing })
          ~merge:(fun a b -> a.full <- b.full @ (if a.n > 0 then (a.cur, a.n) :: a.full else a.full); a.cur <- b.cur; a.n <- b.n; a)
          ~step:(fun a b -> push_row a (row a b); a)
      in
      Ok (rows_list acc)
    end
    else Ok (List.map values (Array.to_list (Top.give ~masked v ~typs src order)))
  with Query.Bad m -> Error (Invalid m) | Pages.Unreadable m -> Error (Damaged m) | Query.Timeout t -> Error (Timeout (Query.timeout_message t))

let fold ?timeout v q ~init ~step ~merge =
  let stop = stop_of timeout in
  try Ok (Query.fold ?stop v q ~init ~step ~merge)
  with Query.Bad m -> Error (Invalid m) | Pages.Unreadable m -> Error (Damaged m) | Query.Timeout t -> Error (Timeout (Query.timeout_message t))

(* the type of variable x comes from the question, as find decodes its words *)
let decode (v : view) (q : query) x w =
  if x < 0 || x >= q.vars then invalid_arg (Printf.sprintf "Cepheus.decode: variable %d out of range" x);
  match Query.types v q with
  | ty -> Store.value v ty.(x) w
  | exception Query.Bad m -> invalid_arg ("Cepheus.decode: " ^ m)

exception Unreadable = Pages.Unreadable

let set_cache = Pages.set_capacity

let snapshot = function
  | Durable l -> Result.map (fun _ -> ()) (Engine.snapshot_live l)
  | Temporary _ -> Error (Invalid "a fork has no files")

let expire = function Durable l -> Engine.expire l | Temporary _ -> Error (Invalid "a fork has no files")

(* ---- changes of the schema (Migrate: src/migrate.ml) ---- *)

type change =
  | Rename of string * string
  | Migrate of prop * (value -> value option)
  | Drop of string
  | Alter of { name : string; unique : bool; link : (string * on_delete) option; within : string option; search : string option }
  | Migrate_into of { from : string; into : prop; fn : value -> value option }

let source db =
  Migrate.local ~view:(fun () -> view db) ~write:(fun ~why ops -> match write db ~why ops with Ok _ -> Ok () | Error e -> Error (Engine.to_failure e))

let sweep db =
  match db with
  | Durable l -> Engine.sweep l
  | Temporary _ -> (
    match Migrate.sweep ~view:(fun () -> view db) ~write:(fun ~why ops -> match write db ~why ops with Ok _ -> Ok () | Error e -> Error (Engine.to_failure e)) with
    | Ok n -> Ok n
    | Error f -> Error (Engine.of_failure f))

let change_of = function
  | Rename (a, b) -> Migrate.Rename (a, b), fun _ -> None
  | Migrate (d, f) -> Migrate.Retype d, f
  | Drop n -> Migrate.Drop n, fun _ -> None
  | Alter a ->
    ( Migrate.Alter (a.name, { unique = a.unique; link = Option.map (fun (kind, on_delete) -> { Schema.kind; on_delete }) a.link; within = a.within; search = a.search }),
      fun _ -> None )
  | Migrate_into m -> Migrate.Into (m.from, m.into), m.fn

let migrate db changes =
  match Migrate.run (source db) (List.map change_of changes) with
  | Error f -> Error (Engine.of_failure f)
  | Ok () -> Result.map ignore (sweep db)

let compact db = match expire db with Error e -> Error e | Ok _ -> snapshot db

let erasures = function Durable l -> List.length l.e.erasures | Temporary _ -> 0

let verify dir =
  try
    let id = Engine.read_meta Disk.real dir in
    Ok (Journal.verify Disk.real (Filename.concat dir "journal") id)
  with
  | Journal.Damaged m -> Error (Damaged m)
  | Engine.Too_new m -> Error (Invalid m)
  | Disk.Io m -> Error (Io m)

let notes = function Durable l -> l.e.notes | Temporary _ -> []

(* ---- the history (History) ---- *)

type filter = History.filter = {
  by : int option;
  why_prefix : string option;
  from_ : float option;
  until : float option;
  after : int option;
  before : int option;
  things : int list;
  limit : int;
}

let any_group = History.all

type revert_report = History.revert_report = { reverted : int; skipped : (int * int * value * int) list; kept : int }

let past_source = function
  | Durable l ->
    let j = l.e.journal in
    { History.newest = Atomic.get l.e.published; first = Journal.first_group j; back = (fun ~before f -> Journal.read_backwards j ~before f) }
  | Temporary f ->
    Mutex.protect f.fm (fun () ->
        let past = f.past in
        let back ~before g =
          let rec go = function
            | [] -> ()
            | (x : Group.t) :: r -> if x.n >= before then go r else (match g x with `Go -> go r | `Stop -> ())
          in
          go past
        in
        { History.newest = f.fv; first = f.oldest + 1; back })

let history_error = function
  | Journal.Damaged m -> Some (Damaged m)
  | Disk.Io m -> Some (Io m)
  | Resolve.Fail e -> Some (Engine.of_resolve e)
  | _ -> None

let at db n =
  match History.at (past_source db) n with
  | Ok v -> Ok v
  | Error (Too_old m) -> Error (`Too_old m)
  | Error (Failed e) -> Error (`Failed (Engine.of_resolve e))
  | exception e -> (match history_error e with Some e -> Error (`Failed e) | None -> raise e)

let read_groups f = match f () with Ok r -> Ok r | Error e -> Error (Engine.of_resolve e) | exception e -> (match history_error e with Some e -> Error e | None -> raise e)
let groups db filter = read_groups (fun () -> History.groups (past_source db) filter)
let history db things ~limit ~before = read_groups (fun () -> History.history (past_source db) things ~limit ~before)

let revert_ops v gs ~later ~partial = Result.map_error Engine.of_resolve (History.revert_ops v gs ~later ~partial)
let restore_ops v ~past things = History.restore_ops v ~past things
