(* Changes of the schema while the database serves (proposal A2): a property renamed, given another type (its values
   converted by a function, in groups, while writes go on), dropped, or altered in place (the kind a link names, its
   on_delete, the property it is ordered within, its unique flag, its search).

   Built from the designs of:
   - Online, Asynchronous Schema Change in F1 (Rae, Rollins, Shute, Sodhi, Vingralek, VLDB 2013): the schema goes
     through states in which the old and the new coexist, every write checked against the state it is written in, so
     that no state lets a write leave data the next state reads wrong;
   - pgroll (xataio/pgroll, Apache-2.0): expand, then contract, both versions served meanwhile;
   - gh-ost (github/gh-ost, MIT): the copy made in batches while the writes go on, the rows the writes changed
     meanwhile copied again, then a cut-over;
   - Django's migrations, RenameField, AlterField, RemoveField (BSD): the operations, each idempotent by the state it
     finds;
   - Datomic's schema alteration: a rename keeps the attribute, its facts unchanged; and Protocol Buffers' reserved
     names: a name a property had is never given to another.
   The code is ours.

   The states, as facts of the property things (Schema.state):
   - Rename: one group, the name replaced and the old one kept (cepheus/was). The facts do not move: a program that
     resolved the property before reads and writes it still; one that declares the old name is refused, told what
     became of it (Resolve.declare).
   - Retype (Cepheus.Migrate): a new property Q ("N~new", the new type) and a stamp S ("N~stamp", an int, of no kind),
     in one group, Q's fact cepheus/migration "fill P S HOLDER UNTIL CURSOR". From that group on, every group that
     changes a thing's facts of P sets the thing's S to its number and retracts its Q (Resolve: the writer). The filler
     walks P's things by id (CURSOR), each batch converted by the function and written in one group that expects each
     thing's S as read and retracts it, adds the Q values, and moves the cursor; then it converts the things that have
     an S (changed since). The switch, one group, is refused while some thing has an S: P becomes "N~P", retired
     ("migrated Q", its old name in cepheus/was), Q takes the name N, S is undeclared. Old and new are both readable
     until it: P by its name, Q by "N~new". HOLDER and UNTIL are a lease: a second program that starts the same
     change waits while the first holds it, and takes it over once it lapses (the first was killed).
   - Into (Cepheus.Migrate_into): the fill of a Retype, from P into a property Q of its own name. Its switch is one group
     that moves the cursor to [emptying], refused while some thing has an S; from it on Q's values are the things'. P's
     facts are then retracted, a batch a group (each expects its things without an S), and a thing P is written on
     meanwhile has its values moved to Q; the last group, refused while some thing has an S, ends the fill.
   - Drop: one group, the property retired ("dropped", renamed "N~P", N in cepheus/was): no write gives it a value,
     no question names it, Get leaves it out; its facts are retracted by the sweep, in groups (they stay in the
     history, as every retraction's).
   - Alter: one group; the writer checks what it always checks (every value of a link of the kind it names now, two
     things that share a value of a property become unique...). *)

type alter = {
  unique : bool;
  link : Schema.link option;  (** the kind its values are things of, and their on_delete; None: any thing *)
  within : string option;  (** the property it is ordered within, by name; None: none *)
  search : string option;  (** the language its values are searched in; None: not searchable *)
}

type change =
  | Rename of string * string  (** the old name, the new *)
  | Retype of Schema.prop  (** the property of this name becomes this declaration, its values converted *)
  | Drop of string
  | Alter of string * alter
  | Into of string * Schema.prop
      (** the values of the property of this name converted into another property (declared by the change when
          missing): its fill as a Retype's; from the switch on, its facts are retracted, a batch a
          group, and what is still written to it is moved; it stays declared *)

type failure = { code : string; message : string }

(* a source that could not read (a server's question refused, a broken connection): the change's error *)
exception Failed of failure

let refused code fmt = Printf.ksprintf (fun message -> Error { code; message }) fmt

(* the seconds a fill's holder keeps it without a group, and the things a batch converts at most: refs for the tests *)
let lease = ref 30.
let batch = ref 500

let describe = function
  | Rename (a, b) -> Printf.sprintf "rename %s %s" a b
  | Retype d -> Printf.sprintf "migrate %s" d.name
  | Drop n -> Printf.sprintf "drop %s" n
  | Alter (n, _) -> Printf.sprintf "alter %s" n
  | Into (n, d) -> Printf.sprintf "migrate %s into %s" n d.name

(* ---- reading the schema's facts ---- *)

let one (v : Store.view) x q = let r = ref None in Store.iter_values v x q (fun w -> r := Some w); !r
let text_of (v : Store.view) x q = Option.map (Store.text v) (one v x q)
let name_of (v : Store.view) p = match Schema.find v.schema p with Some d -> d.name | None -> string_of_int p
let was (v : Store.view) x = let l = ref [] in Store.iter_values v x Schema.p_was (fun w -> l := Store.text v w :: !l); !l

exception Found of int

(* the property that had the name [n], if one *)
let had (v : Store.view) n =
  match Store.word v (Value.Text n) with
  | None -> None
  | Some w -> (match Store.iter_things v Schema.p_was w (fun x -> raise_notrace (Found x)) with () -> None | exception Found x -> Some x)

(* the rules that name p (a variable property names none in particular) *)
let rules_naming (v : Store.view) p =
  List.filter_map
    (fun (_, (name, text)) ->
      match Rules.of_text name text with
      | Error _ -> None
      | Ok r ->
        let head = match r.head with Rules.Give h when h.p >= 0 -> [ Rules.head_prop h.p ] | _ -> [] in
        if List.mem p (head @ List.map (fun (q : Query.pattern) -> if q.p < 0 then -1 else Rules.base_prop q.p) r.where) then Some name else None)
    (Schema.rules v.schema)

(* the properties ordered within p *)
let within_it (v : Store.view) p = List.filter_map (fun (p2, p1) -> if p1 = p && p2 <> p then Some p2 else None) (Schema.pairs v.schema)

(* ids free for new property things, in order *)
let free (v : Store.view) k =
  let next = ref Schema.first_prop and out = ref [] in
  for _ = 1 to k do
    while Schema.find v.schema !next <> None || Store.has_value v !next Schema.p_name do incr next done;
    out := !next :: !out;
    incr next
  done;
  List.rev !out

(* ---- a fill's record: Q's fact cepheus/migration ---- *)

type fill = { q : int; p : int; s : int; holder : string; until : int; cursor : int; text : string; target : Schema.prop }

let fill_text ~p ~s ~holder ~until ~cursor = Printf.sprintf "fill %d %d %s %d %d" p s holder until cursor

let fill_of (v : Store.view) q =
  match text_of v q Schema.p_migration, Schema.find v.schema q with
  | Some text, Some d -> (
    match String.split_on_char ' ' text with
    | [ "fill"; p; s; holder; until; cursor ] -> (
      match int_of_string_opt p, int_of_string_opt s, int_of_string_opt until, int_of_string_opt cursor with
      | Some p, Some s, Some until, Some cursor -> Some { q; p; s; holder; until; cursor; text; target = { d with name = Schema.retired_name d.name } }
      | _ -> None)
    | _ -> None)
  | _ -> None

let with_record f ~holder ~until ~cursor = { f with holder; until; cursor; text = fill_text ~p:f.p ~s:f.s ~holder ~until ~cursor }

(* ---- the plan: what a change needs, from the state it finds ---- *)

(* the cursors past the walk (Schema.cursor_of_text): all converted; an Into switched, its source being emptied; an Into
   whose target held values, moved value by value *)
let converted = -1
let emptying = -2
let moving = -3

type plan =
  | Done
  | Ops of string * Resolve.op list  (** a group that moves the change on (why, operations); then the plan again *)
  | Filling of fill  (** a fill under way *)
  | Refused of failure

let refuse code fmt = Printf.ksprintf (fun message -> Refused { code; message }) fmt

(* a property a change may touch: none of the database's, none in another change *)
let movable (v : Store.view) p what =
  let n = name_of v p in
  if Schema.is_system p then Some (refuse "invalid" "%s: %s is the database's own" what n)
  else
    match Schema.state v.schema p with
    | Schema.Retired _ -> Some (refuse "invalid" "%s: %s" what (Schema.retired_message v.schema p))
    | Schema.Fill _ -> Some (refuse "invalid" "%s: %s is the new property of a change under way" what n)
    | Schema.Live when Schema.is_stamp v.schema p -> Some (refuse "invalid" "%s: %s is the stamp of a change under way" what n)
    | Schema.Live when Schema.fill_of v.schema p <> None -> Some (refuse "invalid" "%s: a change of %s is under way (Migrate)" what n)
    | Schema.Live -> None

let plan_rename (v : Store.view) a b =
  let what = Printf.sprintf "rename %s %s" a b in
  match Schema.by_name v.schema a, Schema.by_name v.schema b with
  | _, Some q when List.mem a (was v q) -> Done
  | Some p, None -> (
    match movable v p what with
    | Some r -> r
    | None ->
      if String.contains b '~' then refuse "invalid" "%s: a name with ~ is the database's, for its changes" what
      else if b = "" then refuse "invalid" "%s: a name is not empty" what
      else if Schema.rule_by_name v.schema b <> None then refuse "invalid" "%s: %s is the name of a rule" what b
      else
        match had v b with
        | Some x when x <> p ->
          refuse "invalid" "%s: %s was the name of %s; a name is never given to another property (a program that has it would read the wrong one)" what b (name_of v x)
        | _ ->
          let ka = Schema.kind_of a and kb = Schema.kind_of b in
          if ka <> kb && List.exists (fun (_, (l : Schema.link)) -> l.kind = ka) (Schema.links v.schema) then
            refuse "invalid" "%s: the property would leave the kind %s, which links name" what ka
          else if ka <> kb && Schema.paired v.schema p then refuse "invalid" "%s: the property would leave the kind %s, of the pair it is in" what ka
          else Ops ("cepheus: " ^ what, [ Resolve.Expect (p, Schema.p_name, Some (Value.Text a)); Add (p, Schema.p_name, Text b); Add (p, Schema.p_was, Text a) ]))
  | Some _, Some _ -> refuse "invalid" "%s: both are properties; a rename gives a name no property has" what
  | None, _ -> Done

let now_ms () = int_of_float (Unix.gettimeofday () *. 1000.)

let plan_retype (v : Store.view) ~holder (d : Schema.prop) =
  let n = d.name in
  let what = "migrate " ^ n in
  match Schema.by_name v.schema n with
  | None -> Done
  | Some p -> (
    let cur = Option.get (Schema.find v.schema p) in
    match Schema.fill_of v.schema p with
    | Some (q, _) -> (
      match fill_of v q with
      | Some f when f.target.typ = d.typ && f.target.many = d.many && f.target.unique = d.unique -> Filling f
      | Some f ->
        refuse "invalid" "%s: a change of %s into %s is under way: it ends before another starts" what n (Schema.a_typ f.target.many f.target.typ)
      | None -> refuse "damaged" "%s: the record of its fill does not read" what)
    | None -> (
      match movable v p what with
      | Some r -> r
      | None ->
        if cur.typ = d.typ && cur.many = d.many then
          if cur.unique = d.unique then Done else Ops ("cepheus: " ^ what, [ Resolve.Add (p, Schema.p_unique, Bool d.unique) ])
        else
          match rules_naming v p, within_it v p, Schema.within v.schema p with
          | r :: _, _, _ -> refuse "invalid" "%s: the rule %s names it; undefine it first, and define it again for the new type" what r
          | [], p2 :: _, _ -> refuse "invalid" "%s: %s is ordered within it; alter it first (within none)" what (name_of v p2)
          | [], [], Some _ when not (Value.inline d.typ) || d.many ->
            refuse "invalid" "%s: it is ordered within another property, which a %s cannot be; alter it first (within none)" what (Schema.a_typ d.many d.typ)
          | [], [], within -> (
            let qn = n ^ "~new" and sn = n ^ "~stamp" in
            match Schema.by_name v.schema qn, Schema.by_name v.schema sn with
            | Some _, _ | _, Some _ -> refuse "invalid" "%s: %s or %s is taken: they are the change's own" what qn sn
            | None, None ->
              let[@warning "-8"] [ q; s ] = free v 2 in
              let until = now_ms () + int_of_float (!lease *. 1000.) in
              let add (e, q, x) = Resolve.Add (e, q, x) in
              let link =
                match Schema.link v.schema p with
                | Some l when d.typ = Value.Tlink -> [ Resolve.Add (q, Schema.p_to, Text l.kind); Add (q, Schema.p_delete, Text (Schema.on_delete_name l.on_delete)) ]
                | _ -> []
              in
              let search = match Schema.search v.schema p with Some l when d.typ = Value.Ttext -> [ Resolve.Add (q, Schema.p_search, Text (Lang.name l)) ] | _ -> [] in
              let keep = match one v p Schema.p_keep with Some w -> [ Resolve.Add (q, Schema.p_keep, Store.value v Value.Tint w) ] | None -> [] in
              let within = match within with Some p1 -> [ Resolve.Add (q, Schema.p_within, Link p1) ] | None -> [] in
              Ops
                ( "cepheus: " ^ what,
                  [ Resolve.Expect (p, Schema.p_name, Some (Value.Text n)); Expect (q, Schema.p_name, None); Expect (s, Schema.p_name, None) ]
                  @ List.map add (Schema.facts q { d with name = qn })
                  @ List.map add (Schema.facts s { Schema.name = sn; typ = Value.Tint; many = false; unique = false })
                  @ link @ search @ keep @ within
                  @ [ Resolve.Add (q, Schema.p_migration, Text (fill_text ~p ~s ~holder ~until ~cursor:0)) ] ))))

let plan_drop (v : Store.view) n =
  let what = "drop " ^ n in
  match Schema.by_name v.schema n with
  | None -> Done
  | Some p -> (
    match movable v p what with
    | Some r -> r
    | None -> (
      match rules_naming v p, within_it v p with
      | r :: _, _ -> refuse "invalid" "%s: the rule %s names it; undefine it first" what r
      | [], p2 :: _ -> refuse "invalid" "%s: %s is ordered within it; alter it first (within none)" what (name_of v p2)
      | [], [] ->
        let within = match Schema.within v.schema p with Some p1 -> [ Resolve.Retract (p, Schema.p_within, Link p1) ] | None -> [] in
        Ops
          ( "cepheus: " ^ what,
            [ Resolve.Expect (p, Schema.p_name, Some (Value.Text n)); Add (p, Schema.p_name, Text (Printf.sprintf "%s~%d" n p));
              Add (p, Schema.p_was, Text n); Add (p, Schema.p_migration, Text "dropped") ]
            @ within )))

let plan_alter (v : Store.view) n (a : alter) =
  let what = "alter " ^ n in
  match Schema.by_name v.schema n with
  | None -> Done
  | Some p -> (
    match movable v p what with
    | Some r -> r
    | None -> (
      let d = Option.get (Schema.find v.schema p) in
      let unique = if d.unique <> a.unique then [ Resolve.Add (p, Schema.p_unique, Bool a.unique) ] else [] in
      let link =
        match Schema.link v.schema p, a.link with
        | None, None -> Ok []
        | Some l0, Some l when l0 = l -> Ok []
        | _, Some _ when d.typ <> Value.Tlink -> Error (Printf.sprintf "%s: it is %s; a kind to link to is a link's" what (Schema.a_typ d.many d.typ))
        | _, Some l ->
          if l.kind = "" || String.contains l.kind '/' then Error (Printf.sprintf "%s: a kind's name has no '/': %S" what l.kind)
          else Ok [ Resolve.Add (p, Schema.p_to, Text l.kind); Add (p, Schema.p_delete, Text (Schema.on_delete_name l.on_delete)) ]
        | Some l0, None ->
          Ok
            (Resolve.Retract (p, Schema.p_to, Text l0.kind)
            :: (match text_of v p Schema.p_delete with Some t -> [ Resolve.Retract (p, Schema.p_delete, Text t) ] | None -> []))
      in
      let within =
        match Schema.within v.schema p, a.within with
        | None, None -> Ok []
        | Some p1, None -> Ok [ Resolve.Retract (p, Schema.p_within, Link p1) ]
        | cur, Some n1 -> (
          match Schema.by_name v.schema n1 with
          | Some p1 when cur = Some p1 -> Ok []
          | Some p1 -> Ok [ Resolve.Add (p, Schema.p_within, Link p1) ]
          | None -> Error (Printf.sprintf "%s: within %s, which is no property" what n1))
      in
      let search =
        match Schema.search v.schema p, a.search with
        | None, None -> Ok []
        | Some l0, None -> Ok [ Resolve.Retract (p, Schema.p_search, Text (Lang.name l0)) ]
        | cur, Some l -> (
          match Lang.of_name l with
          | None -> Error (Printf.sprintf "%s: the languages of a search are %s, not %S" what (String.concat ", " Lang.names) l)
          | Some l' when Option.map Lang.code cur = Some (Lang.code l') -> Ok []
          | Some _ -> Ok [ Resolve.Add (p, Schema.p_search, Text l) ])
      in
      match link, within, search with
      | Error m, _, _ | _, Error m, _ | _, _, Error m -> Refused { code = "invalid"; message = m }
      | Ok l, Ok w, Ok s -> (
        match unique @ l @ w @ s with [] -> Done | ops -> Ops ("cepheus: " ^ what, Resolve.Expect (p, Schema.p_name, Some (Value.Text n)) :: ops))))

(* Into: the property [n]'s values filled into [d] (by its name), as a Retype fills its new one, the stamp "N~stamp".
   Its target is the property of d's name when it is declared (of d's type, many and unique flag, empty, in no change),
   else declared by the first group. A target that holds values already ([filled]) keeps them: the fill only adds, so
   each thing's values are moved in one group (the cursor [moving]), and no write of the source retracts them. Done when no fill from it is under way and it holds no value (Into_empty, read by
   {!step}: a mirror of a server's schema holds no fact of the data). *)
let plan_into (v : Store.view) ~filled ~holder n (d : Schema.prop) =
  let what = Printf.sprintf "migrate %s into %s" n d.name in
  match Schema.by_name v.schema n with
  | None -> Done
  | Some p -> (
    match Schema.fill_of v.schema p with
    | Some (q, _) -> (
      match fill_of v q, Schema.find v.schema q with
      | Some f, Some qd when qd.name = d.name -> Filling f
      | Some _, Some qd -> refuse "invalid" "%s: a change of %s into %s is under way: it ends before another starts" what n qd.name
      | _ -> refuse "damaged" "%s: the record of its fill does not read" what)
    | None -> (
      match movable v p what with
      | Some r -> r
      | None -> (
        match rules_naming v p, within_it v p with
        | r :: _, _ -> refuse "invalid" "%s: the rule %s names it; undefine it first, and define it again for the new property" what r
        | [], p2 :: _ -> refuse "invalid" "%s: %s is ordered within it; alter it first (within none)" what (name_of v p2)
        | [], [] -> (
          let sn = n ^ "~stamp" in
          match Schema.by_name v.schema sn with
          | Some _ -> refuse "invalid" "%s: %s is taken: it is the change's own" what sn
          | None -> (
            let target =
              match Schema.by_name v.schema d.name with
              | None -> Ok None
              | Some q when q = p -> Error (Printf.sprintf "%s: a property is filled into another one" what)
              | Some q -> (
                let qd = Option.get (Schema.find v.schema q) in
                if qd.typ <> d.typ || qd.many <> d.many || qd.unique <> d.unique then
                  Error (Printf.sprintf "%s: %s is %s, not %s" what d.name (Schema.a_typ qd.many qd.typ) (Schema.a_typ d.many d.typ))
                else match movable v q what with Some _ -> Error (Printf.sprintf "%s: %s is in a change, or the database's own" what d.name) | None -> Ok (Some q))
            in
            match target with
            | Error m -> Refused { code = "invalid"; message = m }
            | Ok target ->
              let q, s, declare_q =
                match target with
                | Some q -> let[@warning "-8"] [ s ] = free v 1 in q, s, [ Resolve.Expect (q, Schema.p_name, Some (Value.Text d.name)) ]
                | None ->
                  let[@warning "-8"] [ q; s ] = free v 2 in
                  q, s, Resolve.Expect (q, Schema.p_name, None) :: List.map (fun (e, x, y) -> Resolve.Add (e, x, y)) (Schema.facts q d)
              in
              let until = now_ms () + int_of_float (!lease *. 1000.) in
              let cursor = match target with Some q when filled q -> moving | _ -> 0 in
              Ops
                ( "cepheus: " ^ what,
                  [ Resolve.Expect (p, Schema.p_name, Some (Value.Text n)); Expect (s, Schema.p_name, None) ]
                  @ declare_q
                  @ List.map (fun (e, x, y) -> Resolve.Add (e, x, y)) (Schema.facts s { Schema.name = sn; typ = Value.Tint; many = false; unique = false })
                  @ [ Resolve.Add (q, Schema.p_migration, Text (fill_text ~p ~s ~holder ~until ~cursor)) ] ))))))

let plan (v : Store.view) ~filled ~holder = function
  | Rename (a, b) -> plan_rename v a b
  | Retype d -> plan_retype v ~holder d
  | Drop n -> plan_drop v n
  | Alter (n, a) -> plan_alter v n a
  | Into (n, d) -> plan_into v ~filled ~holder n d

(* ---- where a change reads and writes ---- *)

(* a thing to convert: its values of the old property, and its stamp as read (with them, in one state) *)
type row = { thing : int; values : Value.t list; stamp : int option }

type source = {
  view : unit -> Store.view;  (** the schema now: the database's newest view, or a mirror of its schema ({!mirror}) *)
  walk : p:int -> s:int -> after:int -> limit:int -> row list;
      (** the things above [after] that hold p, in the order of their ids, at most [limit] of them (each with all its
          values), with their stamps (s) *)
  stamped : p:int -> s:int -> limit:int -> row list;  (** at most [limit] things that have a stamp (s) *)
  write : why:string -> Resolve.op list -> (unit, failure) result;
}

(* the source of a view and a writer in this process: a database, or a fork *)
let local ~(view : unit -> Store.view) ~write =
  let row (v : Store.view) typ p s e =
    let vs = ref [] in
    Store.iter_values v e p (fun w -> vs := Store.value v typ w :: !vs);
    let st = match one v e s with Some w -> (match Store.value v Value.Tint w with Value.Int n -> Some n | _ -> None) | None -> None in
    { thing = e; values = List.rev !vs; stamp = st }
  in
  let typ (v : Store.view) p = match Schema.find v.schema p with Some d -> d.typ | None -> Value.Tint in
  let walk ~p ~s ~after ~limit =
    let v = view () in
    let next = Store.holders_from v p ~desc:false ~from:(after + 1) () in
    let t = typ v p in
    let rec go k acc = if k = 0 then List.rev acc else match next () with -1 -> List.rev acc | e -> go (k - 1) (row v t p s e :: acc) in
    go limit []
  in
  let stamped ~p ~s ~limit =
    let v = view () in
    let next = Store.holders_from v s ~desc:false ~from:0 () in
    let t = typ v p in
    let rec go k acc = if k = 0 then List.rev acc else match next () with -1 -> List.rev acc | e -> go (k - 1) (row v t p s e :: acc) in
    go limit []
  in
  { view; walk; stamped; write }

(* the system properties whose facts describe the schema: what a mirror holds *)
let schema_props =
  [ Schema.p_name; Schema.p_type; Schema.p_many; Schema.p_unique; Schema.p_rule; Schema.p_to; Schema.p_delete; Schema.p_within; Schema.p_search;
    Schema.p_keep; Schema.p_was; Schema.p_migration; Schema.p_outside ]

(* A view that holds only the facts of the schema things (properties, rules), given as (thing, system property,
   value): read at a server, where this program holds no view of the database; its schema is the database's. *)
let mirror (facts : (int * int * Value.t) list) =
  let ops = List.filter_map (fun (e, p, x) -> if Schema.is_prop_space e && List.mem p schema_props then Some (Resolve.Add (e, p, x)) else None) facts in
  (* no rule runs on it: the schema's facts are what it is for *)
  match Resolve.resolve ~reason:(fun ~v0:_ v changes _ -> v, changes) Resolve.empty ~n:2 ~time:0 ~by:0 ~why:"mirror" ops with
  | Ok (v, _, _) -> Ok v
  | Error (Resolve.Invalid m | Resolve.Conflict m | Resolve.Not_unique m) -> Error { code = "damaged"; message = "the schema read from the server: " ^ m }

(* A source read through questions, for a program that holds no view of the database (a server's, reached over the
   network): [find query extra order] answers as a server does (Wire.Find), each row its variables' values
   (Value.missing for an Optional without one), or raises [Failed]. The schema is a mirror read at each step. *)
let read_schema ~find =
  let facts =
    List.concat_map
      (fun sp ->
        List.filter_map
          (function [| Value.Link e; x |] -> Some (e, sp, x) | _ -> None)
          (find { Query.vars = 2; where = [ { e = Var 0; p = sp; v = Var 1 } ]; ranges = [] } [] Top.none))
      schema_props
  in
  mirror facts

let remote ~find ~write =
  let view () = match read_schema ~find with Ok v -> v | Error f -> raise (Failed f) in
  (* the things that hold p above [after], their values and stamps: rows by thing, a page of [limit] rows at a time
     (a thing of many values holds several); a page that ends inside a thing leaves it to the next, unless it is the
     page's only thing (then a page twice as long) *)
  let rows ~p ~s ~after ~limit ~(held : int) =
    let rec page limit =
      let q = { Query.vars = 3; where = [ { e = Var 0; p = held; v = Var 1 } ]; ranges = [ (0, Value.Link (after + 1), Value.Link max_int) ] } in
      let extra = (if held = p then [ Question.Optional { e = Var 0; p = s; v = Var 2 } ] else [ Question.Optional { e = Var 0; p; v = Var 2 } ]) in
      let order = { Top.keys = [ { col = 0; desc = false } ]; limit; after = None } in
      let got = find q extra order in
      let by = Hashtbl.create 64 and order_ = ref [] in
      List.iter
        (fun (r : Value.t array) ->
          match r.(0) with
          | Value.Link e ->
            if not (Hashtbl.mem by e) then (Hashtbl.replace by e (ref [], ref None); order_ := e :: !order_);
            let vs, st = Hashtbl.find by e in
            let value, stamp = if held = p then r.(1), r.(2) else r.(2), r.(1) in
            if not (Value.is_missing value) && not (List.mem value !vs) then vs := value :: !vs;
            (match stamp with Value.Int n -> st := Some n | _ -> ())
          | _ -> ())
        got;
      let things = List.rev !order_ in
      let full = List.length got >= limit in
      match things with
      | [ _ ] when full -> page (2 * limit)
      | _ ->
        let things = if full then List.filteri (fun i _ -> i < List.length things - 1) things else things in
        List.map (fun e -> let vs, st = Hashtbl.find by e in { thing = e; values = List.rev !vs; stamp = !st }) things
    in
    page limit
  in
  let walk ~p ~s ~after ~limit = rows ~p ~s ~after ~limit ~held:p in
  let stamped ~p ~s ~limit = rows ~p ~s ~after:0 ~limit ~held:s in
  { view; walk; stamped; write }

(* ---- a change under way ---- *)

(* a program's holder of the fills it runs: its own for its life, so that it goes on at once with a fill it left (a
   function that failed); another program waits for the lease to lapse *)
let holder =
  lazy (let r = Random.State.make_self_init () in Printf.sprintf "%d-%08x%08x" (Unix.getpid ()) (Random.State.bits r) (Random.State.bits r))

type pending = { rows : row list; walking : bool; fill : fill; typ : Value.typ (* the old property's *) }

type t = { src : source; change : change; holder : string; mutable pending : pending option }

type step =
  | Convert of (int * Value.t list) list
  | Wait of float  (** another program converts: these seconds, then {!step} again *)
  | Finished

let start ?holder:h src change = { src; change; holder = (match h with Some h -> h | None -> Lazy.force holder); pending = None }

let conflict = function { code = "conflict"; _ } -> true | _ -> false

let old_typ (v : Store.view) (f : fill) = match Schema.find v.schema f.p with Some d -> d.typ | None -> Value.Ttext

(* the type of the values {!step} gave to convert *)
let converting t = Option.map (fun pd -> pd.typ, pd.fill.target) t.pending

(* the switch: the fill's end, refused by the writer while a thing has a stamp *)
let switch (v : Store.view) (f : fill) =
  let n = name_of v f.p in
  let s = Option.get (Schema.find v.schema f.s) in
  [ Resolve.Expect (f.q, Schema.p_migration, Some (Value.Text f.text)); Retract (f.q, Schema.p_migration, Text f.text);
    Expect (f.p, Schema.p_name, Some (Text n)); Add (f.p, Schema.p_name, Text (Printf.sprintf "%s~%d" n f.p)); Add (f.p, Schema.p_was, Text n);
    Add (f.p, Schema.p_migration, Text (Printf.sprintf "migrated %d" f.q)); Add (f.q, Schema.p_name, Text n) ]
  @ List.map (fun (e, q, x) -> Resolve.Retract (e, q, x)) (Schema.facts f.s s)

(* the end of an Into, once every fact of the property filled from is retracted (kept in the history, a batch a group
   before it) and no thing has a stamp: the fill's end and the stamp undeclared; the property stays declared, and the
   target keeps its name *)
let end_into (v : Store.view) (f : fill) =
  let s = Option.get (Schema.find v.schema f.s) in
  [ Resolve.Expect (f.q, Schema.p_migration, Some (Value.Text f.text)); Retract (f.q, Schema.p_migration, Text f.text) ]
  @ List.map (fun (e, q, x) -> Resolve.Retract (e, q, x)) (Schema.facts f.s s)

(* What the change does next: its groups, until it needs values converted (Convert: the things and their old
   values, in order; {!give} takes their new ones) or it is finished. A lease another program holds is waited for. *)
let rec step_ t =
  t.pending <- None;
  let v = t.src.view () in
  let write why ops = match t.src.write ~why ops with Ok () -> step_ t | Error e when conflict e -> step_ t | Error e -> Error e in
  let filled q = t.src.walk ~p:q ~s:q ~after:0 ~limit:1 <> [] in
  match plan v ~filled ~holder:t.holder t.change with
  | Refused f -> Error f
  | Done -> Ok Finished
  | Ops _ when (match t.change with Into (n, _) -> (match Schema.by_name v.schema n with Some p -> t.src.walk ~p ~s:p ~after:0 ~limit:1 = [] | None -> true) | _ -> false) ->
    (* an Into whose property holds no value: nothing to fill *)
    Ok Finished
  | Ops (why, ops) -> write why ops
  | Filling f ->
    let now = now_ms () and ms = int_of_float (!lease *. 1000.) in
    let why = "cepheus: migrate " ^ f.target.name in
    if f.holder <> t.holder && f.until > now then begin
      (* another program converts: wait for it, or for its lease to lapse *)
      Ok (Wait (Float.min 0.25 (float_of_int (f.until - now) /. 1000.)))
    end
    else if f.holder <> t.holder || f.until - now < ms / 2 then
      (* take the lease, or renew it *)
      let g = with_record f ~holder:t.holder ~until:(now + ms) ~cursor:f.cursor in
      write why [ Resolve.Expect (f.q, Schema.p_migration, Some (Value.Text f.text)); Add (f.q, Schema.p_migration, Text g.text) ]
    else if f.cursor >= 0 then
      match t.src.walk ~p:f.p ~s:f.s ~after:f.cursor ~limit:!batch with
      | [] ->
        let g = with_record f ~holder:f.holder ~until:f.until ~cursor:converted in
        write why [ Resolve.Expect (f.q, Schema.p_migration, Some (Value.Text f.text)); Add (f.q, Schema.p_migration, Text g.text) ]
      | rows ->
        t.pending <- Some { rows; walking = true; fill = f; typ = old_typ v f };
        Ok (Convert (List.map (fun r -> r.thing, r.values) rows))
    else
      match t.src.stamped ~p:f.p ~s:f.s ~limit:!batch with
      | [] -> (
        match t.change with
        | Into _ when f.cursor = converted ->
          (* the switch, one small group, refused by the writer while a thing has a stamp: every value filled from is
             converted, and the target's are the things' from now on *)
          let g = with_record f ~holder:f.holder ~until:f.until ~cursor:emptying in
          write why [ Resolve.Expect (f.q, Schema.p_migration, Some (Value.Text f.text)); Add (f.q, Schema.p_migration, Text g.text) ]
        | Into _ -> (
          (* the facts filled from, retracted a batch a group: the filler's groups (they expect its record), which
             stamp nothing. Each expects its things without a stamp: a write meanwhile gives one, and what it wrote is
             converted and moved to the target ({!give}), never retracted unread; then the end *)
          match t.src.walk ~p:f.p ~s:f.s ~after:0 ~limit:!batch with
          | [] -> write why (end_into v f)
          | rows when f.cursor = moving ->
            t.pending <- Some { rows; walking = false; fill = f; typ = old_typ v f };
            Ok (Convert (List.map (fun r -> r.thing, r.values) rows))
          | rows -> (
            match List.filter (fun r -> r.stamp = None) rows with
            | [] -> step_ t
            | rows ->
              write why
                (Resolve.Expect (f.q, Schema.p_migration, Some (Value.Text f.text))
                 :: List.concat_map (fun r -> Resolve.Expect (r.thing, f.s, None) :: List.map (fun x -> Resolve.Retract (r.thing, f.p, x)) r.values) rows)))
        | _ -> write why (switch v f))
      | rows ->
        t.pending <- Some { rows; walking = false; fill = f; typ = old_typ v f };
        Ok (Convert (List.map (fun r -> r.thing, r.values) rows))

let step t = try step_ t with Failed f -> Error f

(* The new values of the things {!step} gave, in its order: each old value's new one, or None (no value). One group:
   it expects each thing's stamp as read (a write since refuses it, and the things are read again), retracts it, adds
   the new values, and moves the cursor. *)
let give t (outs : Value.t option list list) =
  match t.pending with
  | None -> refused "invalid" "no values were asked for"
  | Some pd -> (
    t.pending <- None;
    let f = pd.fill and d = pd.fill.target in
    if List.length outs <> List.length pd.rows then refused "invalid" "%d things were given to convert, and %d came back" (List.length pd.rows) (List.length outs)
    else
      let bad = ref None in
      let say m = if !bad = None then bad := Some m in
      let ops =
        List.concat
          (List.map2
             (fun (r : row) out ->
               if List.length out <> List.length r.values then say (Printf.sprintf "migrate %s: #%d has %d values and %d came back" d.name r.thing (List.length r.values) (List.length out))
               else
                 List.iter2
                   (fun old x ->
                     match x with
                     | Some x when not (Value.has_type d.typ x) ->
                       say (Printf.sprintf "migrate %s: the function gave %s for #%d (its value %s), which is not %s" d.name (Value.to_string x) r.thing (Value.to_string old) (Schema.a_typ false d.typ))
                     | _ -> ())
                   r.values out;
               let news = List.sort_uniq Value.compare (List.filter_map Fun.id out) in
               if (not d.many) && List.length news > 1 then
                 say (Printf.sprintf "migrate %s: #%d would have %d values (%s) of a property of one value" d.name r.thing (List.length news) (String.concat ", " (List.map Value.to_string news)));
               (match r.stamp with
                | Some n -> [ Resolve.Expect (r.thing, f.s, Some (Value.Int n)); Retract (r.thing, f.s, Int n) ]
                | None -> [ Resolve.Expect (r.thing, f.s, None) ])
               (* past an Into's switch the values are moved: out of the source, into the target beside its own *)
               @ (if f.cursor <= emptying then List.map (fun x -> Resolve.Retract (r.thing, f.p, x)) r.values else [])
               @ List.map (fun x -> Resolve.Add (r.thing, f.q, x)) news)
             pd.rows outs)
      in
      match !bad with
      | Some m -> Error { code = "invalid"; message = m }
      | None -> (
        let cursor = if pd.walking then (List.nth pd.rows (List.length pd.rows - 1)).thing else f.cursor in
        let g = with_record f ~holder:f.holder ~until:f.until ~cursor in
        let head = Resolve.Expect (f.q, Schema.p_migration, Some (Value.Text f.text)) :: (if pd.walking then [ Resolve.Add (f.q, Schema.p_migration, Text g.text) ] else []) in
        match t.src.write ~why:("cepheus: migrate " ^ d.name) (head @ ops) with
        | Ok () -> Ok ()
        | Error e when conflict e -> Ok () (* a write changed one meanwhile, or another program took the lease: read again *)
        | Error e -> Error e))

(* Each change to its end, the values of a Retype converted by its function (None: the thing has no value of the
   new property). An exception of the function is the change's error. *)
let run ?holder src (changes : (change * (Value.t -> Value.t option)) list) =
  let rec one t convert =
    match step t with
    | Error e -> Error e
    | Ok Finished -> Ok ()
    | Ok (Wait s) -> Unix.sleepf s; one t convert
    | Ok (Convert rows) -> (
      match List.map (fun (_, vs) -> List.map convert vs) rows with
      | outs -> (match give t outs with Ok () -> one t convert | Error e -> Error e)
      | exception e -> Error { code = "invalid"; message = Printf.sprintf "%s: the function raised %s" (describe t.change) (Printexc.to_string e) })
  in
  List.fold_left (fun acc (c, f) -> match acc with Error _ -> acc | Ok () -> one (start ?holder src c) f) (Ok ()) changes

(* ---- the sweep: a retired property's facts retracted ---- *)

let sweep_batch = 1000

(* The facts of every retired property retracted, in groups of at most [sweep_batch] (why "cepheus: sweep N", by 0);
   they stay in the history, as every retraction's. A thing a link refuses to lose (on_delete refuse) keeps them, its
   batch retracted one thing at a time; once only such facts are left, the property's state says " left", and the
   sweep leaves it. The number of facts retracted. *)
let sweep ~(view : unit -> Store.view) ~write =
  let v = view () in
  let total = ref 0 in
  let rec prop p =
    let v = view () in
    match text_of v p Schema.p_migration, Schema.find v.schema p with
    | Some state, Some d when Schema.retired v.schema p && not (String.ends_with ~suffix:" left" state) ->
      let why = Schema.sweep_why ^ " " ^ Schema.retired_name d.name in
      let left = ref [] in
      let rec go from =
        let v = view () in
        let next = Store.holders_from v p ~desc:false ~from () in
        let facts = ref [] and n = ref 0 and last = ref (-1) in
        let rec take () =
          if !n < sweep_batch then
            match next () with
            | -1 -> ()
            | e ->
              last := e;
              Store.iter_values_st v e p (fun w st -> if st = 1 then (facts := Resolve.Retract (e, p, Store.value v d.typ w) :: !facts; incr n));
              take ()
        in
        take ();
        if !facts = [] then Ok ()
        else
          match write ~why (List.rev !facts) with
          | Ok () -> total := !total + !n; go (!last + 1)
          | Error { code = "invalid"; _ } ->
            (* a link refuses: thing by thing, those refused left *)
            let by = Hashtbl.create 16 in
            List.iter (function Resolve.Retract (e, _, _) as o -> Hashtbl.replace by e (o :: (try Hashtbl.find by e with Not_found -> [])) | _ -> ()) !facts;
            let things = List.sort_uniq compare (Hashtbl.fold (fun e _ l -> e :: l) by []) in
            let r =
              List.fold_left
                (fun acc e ->
                  match acc with
                  | Error _ -> acc
                  | Ok () -> (
                    match write ~why (List.rev (Hashtbl.find by e)) with
                    | Ok () -> total := !total + List.length (Hashtbl.find by e); Ok ()
                    | Error { code = "invalid"; _ } -> left := e :: !left; Ok ()
                    | Error e -> Error e))
                (Ok ()) things
            in
            (match r with Ok () -> go (!last + 1) | Error e -> Error e)
          | Error e when conflict e -> go from
          | Error e -> Error e
      in
      (match go 0 with
       | Error e -> Error e
       | Ok () when !left = [] -> Ok ()
       | Ok () -> (
         match write ~why:("cepheus: swept " ^ Schema.retired_name d.name) [ Resolve.Expect (p, Schema.p_migration, Some (Value.Text state)); Add (p, Schema.p_migration, Text (state ^ " left")) ] with
         | Ok () -> Ok ()
         | Error e when conflict e -> prop p
         | Error e -> Error e))
    | _ -> Ok ()
  in
  match
    List.fold_left
      (fun acc (p, _) -> match acc with Error _ -> acc | Ok () -> if Store.count_prop v p > 0 then prop p else Ok ())
      (Ok ()) (Schema.retireds v.schema)
  with
  | Ok () -> Ok !total
  | Error e -> Error e

(* Has some retired property facts the sweep will retract: one count a retired property *)
let sweepable (v : Store.view) =
  Schema.has_retired v.schema
  && List.exists
       (fun (p, _) -> Store.count_prop v p > 0 && match text_of v p Schema.p_migration with Some s -> not (String.ends_with ~suffix:" left" s) | None -> false)
       (Schema.retireds v.schema)
