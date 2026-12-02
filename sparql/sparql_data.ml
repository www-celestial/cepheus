(* The RDF dataset of a Cepheus view, as SPARQL reads it: its graphs, a predicate's properties in a graph (one a kind
   of object: Rdf_map), terms to values and back, and the triple patterns asked of Cepheus' engine: a basic graph
   pattern is Cepheus questions (Generic Join over the indexes, the engine's own planner), one for each choice of
   kinds of objects that agree on the variables they share. Nothing is copied out of the database: a query reads the
   view, an immutable state, so that it sees one group's state from start to end. *)

module R = Cepheus_rdf_base
module M = R.Rdf_kinds
module S = Sparql_term
module Store = Cepheus.Store
module Schema = Cepheus.Schema
module Query = Cepheus.Query
module Value = Cepheus.Value

type view = Cepheus.view
type value = Value.t = Int of int | Float of float | Bool of bool | Text of string | Date of int | Money of int | Link of int

let values = M.values
let things = M.things
let property = M.property

(* more rows than a step may hold ([max_rows]): the question stops at once, its rows never all made *)
exception Too_many_rows of int

(* a question's rows (as Cepheus.find): its stop by the deadline, at most [cap] rows a domain of the engine *)
let rows_capped ?stop ~cap (v : view) (q : Query.t) =
  match Query.compile v q with
  | exception Query.No_answer -> []
  | ty, _, _, _ ->
    let n, rows =
      Query.fold ?stop v q
        ~init:(fun () -> 0, [])
        ~merge:(fun (na, a) (nb, b) -> na + nb, b @ a)
        ~step:(fun (n, acc) env -> if n >= cap then raise (Too_many_rows cap); n + 1, Array.mapi (fun i w -> Store.value v ty.(i) w) env :: acc)
    in
    if n > cap then raise (Too_many_rows cap);
    List.rev rows

(* the same with conditions beside the patterns (a Prefix: the texts of one language), through the engine's Ask *)
let rows_ask ?stop ~cap (v : view) (q : Query.t) (extra : Cepheus.Question.Ask.item list) =
  let module A = Cepheus.Question.Ask in
  match A.compile v q extra with
  | exception Query.No_answer -> []
  | t ->
    let ty = A.typs_of t in
    let n, rows =
      A.fold ?stop v t
        ~init:(fun () -> 0, [])
        ~merge:(fun (na, a) (nb, b) -> na + nb, b @ a)
        ~step:(fun (n, acc) env -> if n >= cap then raise (Too_many_rows cap); n + 1, Array.init q.vars (fun i -> Store.value v ty.(i) env.(i)) :: acc)
    in
    if n > cap then raise (Too_many_rows cap);
    List.rev rows

let find ?timeout ?(cap = max_int) ?(extra = []) ?(gone = fun () -> false) (v : view) (q : Query.t) =
  let stop = match timeout with Some t -> Some (Query.stop ~gone t) | None -> Some (Query.stop ~gone 0.) in
  try Ok (if extra = [] then rows_capped ?stop ~cap v q else rows_ask ?stop ~cap v q extra) with
  | Query.Timeout _ -> Error `Timeout
  | Query.Cancelled -> Error `Cancelled
  | Query.Bad m -> Error (`Failed m)
  | Cepheus.Pages.Unreadable m -> Error (`Failed m)

exception Timeout

(* a property of the dataset: its predicate's IRI, the kind of its objects, its graph (None: the default graph) *)
type prop = { id : int; pred : string; kind : M.okind; graph : string option }

type schema = {
  props : prop list;
  by_key : (string option * string, prop list) Hashtbl.t;  (* (graph, predicate) -> its properties *)
  by_graph : (string option, prop list) Hashtbl.t;
  of_id : (int, prop) Hashtbl.t;
  graphs : string list;  (* the named graphs that hold a property *)
}

type t = {
  view : view;
  vo : M.vocab option;  (* None: no RDF in this database (nothing is a triple) *)
  sch : schema;
  internal : (int, unit) Hashtbl.t;  (* the mapping's own things (members, loads): never a term *)
  iris : (string, int option) Hashtbl.t;  (* IRI -> thing, looked up once *)
  names : (int, S.t) Hashtbl.t;  (* thing -> Iri or Bnode, for output *)
  graph_prop : int option;  (* rdf/graph: a CREATEd graph's mark *)
  timeout : float option;
  deadline : float;  (* Unix time past which the query stops *)
  gone : unit -> bool;  (* its asker is gone (a connection closed): the query stops *)
  mutable looks : int;
  graph_ok : string -> bool;  (* rights: a named graph the reader may read (any other is no graph to it) *)
  max_rows : int;  (* the rows a question of a basic graph pattern may give *)
}

(* the query stops past its deadline, or once its asker is gone (looked at once every 64 checks) *)
exception Cancelled

let check_time d =
  if d.deadline < infinity && Unix.gettimeofday () > d.deadline then raise Timeout;
  d.looks <- d.looks + 1;
  if d.looks land 63 = 0 && d.gone () then raise Cancelled

(* the vocabulary of the mapping, read from a view (no write: a database that never loaded RDF has none) *)
let vocab_of_view (v : view) : M.vocab option =
  let p n = property v n in
  match p "rdf/iri", p "rdf/predicate", p "rdf/kind", p "rdf/source", p "rdf/loaded", p "rdf/disjointPair", p "rdf/differentPair", p "rdf/disjointPropertyPair" with
  | Some iri, Some predicate, Some kind, Some source, Some loaded, Some disjoint_pair, Some different_pair, Some pdw_pair -> (
    let ids = List.map (fun (n, _, _, _) -> p n) Cepheus__Owl.vocabulary in
    if List.exists Option.is_none ids then None
    else
      let ids = List.map Option.get ids in
      let builtin = List.nth ids (List.length ids - 1) in
      match things v builtin (Text "Thing"), things v builtin (Text "Nothing") with
      | thing :: _, nothing :: _ ->
        let o = Cepheus__Owl.make ids ~thing ~nothing in
        Some { M.o; iri; predicate; kind; source; loaded; disjoint_pair; different_pair; pdw_pair }
      | _ -> None)
  | _ -> None

let schema_cache : (Schema.t * M.vocab option * schema) option Atomic.t = Atomic.make None

let schema_of (v : view) (vo : M.vocab option) =
  match Atomic.get schema_cache with
  | Some (s, vo', r) when s == v.schema && vo' = vo -> r
  | _ ->
    let sch = v.schema in
    let props = ref [] in
    for p = Schema.first_prop to Schema.count sch - 1 do
      match Schema.find sch p with
      | Some d -> (
        match M.parse_name d.name with
        | Some (pred, suffix) -> let kind, graph = M.split_suffix suffix in props := { id = p; pred; kind; graph } :: !props
        | None -> ())
      | None -> ()
    done;
    (match vo with
     | Some vo -> List.iter (fun (pred, p) -> props := { id = p; pred; kind = M.Link; graph = None } :: !props) (M.mapped vo.o)
     | None -> ());
    let props = List.rev !props in
    let by_key = Hashtbl.create 1024 and by_graph = Hashtbl.create 16 and of_id = Hashtbl.create 1024 in
    List.iter
      (fun pr ->
        let k = pr.graph, pr.pred in
        Hashtbl.replace by_key k (pr :: Option.value (Hashtbl.find_opt by_key k) ~default:[]);
        Hashtbl.replace by_graph pr.graph (pr :: Option.value (Hashtbl.find_opt by_graph pr.graph) ~default:[]);
        Hashtbl.replace of_id pr.id pr)
      props;
    let graphs = Hashtbl.fold (fun g _ acc -> match g with Some g -> g :: acc | None -> acc) by_graph [] in
    let r = { props; by_key; by_graph; of_id; graphs = List.sort compare graphs } in
    Atomic.set schema_cache (Some (v.schema, vo, r));
    r

let internal_cache : (view * (int, unit) Hashtbl.t) option Atomic.t = Atomic.make None

let internal_of (v : view) (vo : M.vocab option) =
  match vo with
  | None -> Hashtbl.create 1
  | Some vo -> (
    match Atomic.get internal_cache with
    | Some (v', h) when v' == v -> h
    | _ ->
      let h = Hashtbl.create 1024 in
      List.iter
        (fun p ->
          match find v { vars = 2; where = [ { e = Var 0; p; v = Var 1 } ]; ranges = [] } with
          | Ok rows -> List.iter (fun r -> match r.(0) with Link t -> Hashtbl.replace h t () | _ -> ()) rows
          | Error _ -> ())
        [ vo.predicate; vo.source ];
      Atomic.set internal_cache (Some (v, h));
      h)

(* the schema as a reader sees it: only the properties it may read (its rights, before any output) *)
let filtered (s : schema) read =
  let props = List.filter (fun pr -> read pr.id) s.props in
  let by_key = Hashtbl.create 1024 and by_graph = Hashtbl.create 16 and of_id = Hashtbl.create 1024 in
  List.iter
    (fun pr ->
      let k = pr.graph, pr.pred in
      Hashtbl.replace by_key k (pr :: Option.value (Hashtbl.find_opt by_key k) ~default:[]);
      Hashtbl.replace by_graph pr.graph (pr :: Option.value (Hashtbl.find_opt by_graph pr.graph) ~default:[]);
      Hashtbl.replace of_id pr.id pr)
    (List.rev props);
  { props; by_key; by_graph; of_id; graphs = List.filter (fun g -> Hashtbl.mem by_graph (Some g)) s.graphs }

let make ?timeout ?read ?(graph_ok = fun _ -> true) ?(max_rows = 1_000_000) ?(gone = fun () -> false) (v : view) =
  let vo = vocab_of_view v in
  let deadline = match timeout with Some s -> Unix.gettimeofday () +. s | None -> infinity in
  let sch = match read with Some f -> filtered (schema_of v vo) f | None -> schema_of v vo in
  { view = v; vo; sch; internal = internal_of v vo; iris = Hashtbl.create 64; names = Hashtbl.create 256;
    graph_prop = property v "rdf/graph"; timeout; deadline; graph_ok; max_rows; gone; looks = 0 }

(* ---- terms and things ---- *)

let thing_of_iri d iri =
  match Hashtbl.find_opt d.iris iri with
  | Some r -> r
  | None ->
    let r = match d.vo with Some vo -> M.thing_of d.view vo iri | None -> None in
    let r = match r with Some t when Hashtbl.mem d.internal t -> None | r -> r in
    if Hashtbl.length d.iris > 100_000 then Hashtbl.reset d.iris;
    Hashtbl.replace d.iris iri r;
    r

(* a term as the query holds it: an IRI the view has a thing for is that thing *)
let resolve d = function S.Iri s as t -> (match thing_of_iri d s with Some x -> S.Thing x | None -> t) | t -> t

(* a thing as an IRI or a blank node *)
let name d t =
  match Hashtbl.find_opt d.names t with
  | Some x -> x
  | None ->
    let x =
      match d.vo with
      | Some vo -> (match M.term_of_thing d.view vo t with R.Rdf_term.Iri s -> S.Iri s | _ -> S.Bnode ("b" ^ string_of_int t))
      | None -> S.Bnode ("b" ^ string_of_int t)
    in
    if Hashtbl.length d.names > 1_000_000 then Hashtbl.reset d.names;
    Hashtbl.replace d.names t x;
    x

(* a term with its thing named: what goes out *)
let out d = function S.Thing t -> name d t | x -> x

(* the IRI of a term, if it is one *)
let iri_of d = function S.Iri s -> Some s | S.Thing t -> (match name d t with S.Iri s -> Some s | _ -> None) | _ -> None

let is_iri d t = match t with S.Iri _ -> true | S.Thing x -> (match name d x with S.Iri _ -> true | _ -> false) | _ -> false
let is_blank d t = match t with S.Bnode _ -> true | S.Thing x -> (match name d x with S.Bnode _ -> true | _ -> false) | _ -> false

(* a value of a property of that kind as a term; None for a mapping record *)
let term_of_value d (kind : M.okind) (x : Value.t) : S.t option =
  match kind, x with
  | M.Link, Link t -> if Hashtbl.mem d.internal t then None else Some (S.Thing t)
  | _, x -> (
    match M.to_literal kind x with
    | R.Rdf_term.Literal { lex; dt; lang } -> Some (S.Lit { lex; dt; lang })
    | _ -> None)

(* a term as the value of a property of a kind: Some value when that kind holds it *)
let value_of_term (kind : M.okind) (t : S.t) : Value.t option =
  match kind, t with
  | M.Link, S.Thing x -> Some (Link x)
  | M.Link, _ -> None
  | _, S.Lit l -> (
    match M.of_literal ~lex:l.lex ~dt:l.dt ~lang:l.lang with
    | k, _, v when k = kind -> Some v
    | _ -> None
    | exception M.Bad_tag _ -> None)
  | _ -> None

(* the kind a literal term is stored as *)
let kind_of_term (t : S.t) : M.okind option =
  match t with
  | S.Thing _ -> Some M.Link
  | S.Lit l -> (match M.of_literal ~lex:l.lex ~dt:l.dt ~lang:l.lang with k, _, _ -> Some k | exception M.Bad_tag _ -> None)
  | _ -> None

(* ---- graphs ---- *)

(* a graph of the dataset: the default graph (None) or a named one by its name in the properties (an IRI, or a
   blank node's skolem name) *)
type gkey = string option

let graph_name d (g : string) : S.t =
  if String.length g > 2 && g.[0] = '_' && g.[1] = ':' then (match thing_of_iri d g with Some t -> S.Thing t | None -> S.Bnode g) else resolve d (S.Iri g)

(* the key of a graph term *)
let key_of_term d (t : S.t) : gkey option =
  match t with
  | S.Iri s -> Some (Some s)
  | S.Thing x -> (
    match name d x with
    | S.Iri s -> Some (Some s)
    | _ -> (match d.vo with Some vo -> (match values d.view x vo.iri with Text s :: _ -> Some (Some s) | _ -> None) | None -> None))
  | _ -> None

(* the named graphs: those that hold a property with a fact, and those CREATEd *)
let named_graphs d =
  let created =
    match d.graph_prop, d.vo with
    | Some gp, Some vo -> (
      match find d.view { vars = 1; where = [ { e = Var 0; p = gp; v = Val (Bool true) } ]; ranges = [] } with
      | Ok rows -> List.filter_map (fun r -> match r.(0) with Link t -> (match values d.view t vo.iri with Text s :: _ -> Some s | _ -> None) | _ -> None) rows
      | Error _ -> [])
    | _ -> []
  in
  let has_fact g =
    List.exists
      (fun pr -> match find d.view { vars = 2; where = [ { e = Var 0; p = pr.id; v = Var 1 } ]; ranges = [] } with Ok (_ :: _) -> true | _ -> false)
      (Option.value (Hashtbl.find_opt d.sch.by_graph (Some g)) ~default:[])
  in
  List.filter d.graph_ok (List.sort_uniq compare (created @ List.filter has_fact d.sch.graphs))

let graph_exists d g = List.mem g (named_graphs d)

let props_of d (g : gkey) pred = Option.value (Hashtbl.find_opt d.sch.by_key (g, pred)) ~default:[]
let props_in d (g : gkey) = Option.value (Hashtbl.find_opt d.sch.by_graph g) ~default:[]

(* ---- triples one at a time (variable predicates, paths) ---- *)

let pred_term d pred = resolve d (S.Iri pred)

let rows_of_find ?(extra = []) d q =
  check_time d;
  match find ?timeout:(Option.map (fun _ -> Float.max 0.001 (d.deadline -. Unix.gettimeofday ())) d.timeout) ~cap:d.max_rows ~extra ~gone:d.gone d.view q with
  | Ok rows -> rows
  | Error `Timeout -> raise Timeout
  | Error `Cancelled -> raise Cancelled
  | Error (`Failed m) -> failwith m

(* every triple (s, p, o) of the graphs that matches the given parts *)
let triples d (gs : gkey list) ?s ?p ?o (f : S.t -> S.t -> S.t -> unit) =
  let s = match s with Some (S.Thing x) -> `Thing x | Some _ -> `None | None -> `Any in
  if s <> `None then begin
    let props =
      match p with
      | None -> List.concat_map (props_in d) gs
      | Some pt -> (match iri_of d pt with Some pred -> List.concat_map (fun g -> props_of d g pred) gs | None -> [])
    in
    let props = match o with Some ot -> (match kind_of_term ot with Some k -> List.filter (fun pr -> pr.kind = k) props | None -> []) | None -> props in
    let seen = if List.length gs > 1 then Some (Hashtbl.create 64) else None in
    let emit st pt ot =
      match seen with
      | Some h -> if not (Hashtbl.mem h (st, pt, ot)) then (Hashtbl.replace h (st, pt, ot) (); f st pt ot)
      | None -> f st pt ot
    in
    List.iter
      (fun pr ->
        let pt = match p with Some pt -> pt | None -> pred_term d pr.pred in
        match s, o with
        | `Thing x, Some ot -> (
          match value_of_term pr.kind ot with
          | Some v -> if List.exists (fun y -> Value.equal y v) (values d.view x pr.id) then emit (S.Thing x) pt ot
          | None -> ())
        | `Thing x, None ->
          List.iter (fun y -> match term_of_value d pr.kind y with Some ot -> emit (S.Thing x) pt ot | None -> ()) (values d.view x pr.id)
        | _, Some ot -> (
          match value_of_term pr.kind ot with
          | Some v -> List.iter (fun x -> if not (Hashtbl.mem d.internal x) then emit (S.Thing x) pt ot) (things d.view pr.id v)
          | None -> ())
        | _, None ->
          let rows = rows_of_find d { vars = 2; where = [ { e = Var 0; p = pr.id; v = Var 1 } ]; ranges = [] } in
          List.iter
            (fun r ->
              match r.(0) with
              | Link x when not (Hashtbl.mem d.internal x) -> (match term_of_value d pr.kind r.(1) with Some ot -> emit (S.Thing x) pt ot | None -> ())
              | _ -> ())
            rows)
      props
  end

(* ---- a basic graph pattern: Cepheus questions ---- *)

(* a place of a pattern once the query's constants are resolved *)
type place = V of int | C of S.t

type pat = { ps : place; pp : place; po : place }

(* what a variable is: a thing, or a literal of one kind *)
type vkind = Kany | Kthing | Klit of M.okind

(* the solutions of the patterns, over [nv] variables (each solution an array, unbound None), in the graphs [gs] *)
let max_combinations = ref 256

(* EXPLAIN: told each Cepheus question a basic graph pattern asks, with its rows (the command's --explain) *)
let explain : (string -> unit) option ref = ref None

let explain_question d (q : Query.t) nrows ~ms =
  match !explain with
  | None -> ()
  | Some f ->
    let name p = match Schema.find d.view.schema p with Some x -> x.name | None -> string_of_int p in
    let term = function Query.Var x -> "?" ^ string_of_int x | Query.Thing t -> "#" ^ string_of_int t | Query.Val v -> Value.to_string v in
    f (Printf.sprintf "question %s: %d rows in %.3f ms" (String.concat " " (List.map (fun (pt : Query.pattern) -> Printf.sprintf "[%s %s %s]" (term pt.e) (name pt.p) (term pt.v)) q.where)) nrows ms)

(* [langs]: variables whose values the query keeps only in one language ([FILTER(lang(?x) = "en")], the evaluator's
   pushdown): a choice of kinds where such a variable is no text in a language gives nothing, and the question asks
   the language's texts alone, a Prefix "en@" of the property's sorted texts *)
let bgp ?(langs = []) d (gs : gkey list) nv (pats : pat list) : S.t option array list =
  check_time d;
  (* a constant subject or object that no thing or value can be: nothing matches *)
  let impossible = List.exists (fun pt -> match pt.ps with C (S.Thing _) | V _ -> false | C _ -> true) pats in
  if impossible then []
  else begin
    let const_pred, var_pred = List.partition (fun pt -> match pt.pp with C _ -> true | V _ -> false) pats in
    (* the candidates of each constant-predicate pattern *)
    let cands =
      List.map
        (fun pt ->
          let pred = match pt.pp with C t -> iri_of d t | V _ -> None in
          let props = match pred with Some pr -> List.concat_map (fun g -> props_of d g pr) gs | None -> [] in
          let props = match pt.po with C ot -> (match kind_of_term ot with Some k -> List.filter (fun pr -> pr.kind = k) props | None -> []) | V _ -> props in
          pt, props)
        const_pred
    in
    if List.exists (fun (_, l) -> l = []) cands then []
    else begin
      (* the choices of a property for each pattern whose variables agree on their kinds *)
      let kinds = Array.make nv Kany in
      let combos = ref [] and count = ref 0 in
      let set x k =
        match kinds.(x), k with
        | Kany, _ -> kinds.(x) <- k; true
        | a, b -> a = b
      in
      let rec choose acc = function
        | [] ->
          incr count;
          if !count > !max_combinations then raise Exit;
          combos := (List.rev acc, Array.copy kinds) :: !combos
        | (pt, props) :: rest ->
          List.iter
            (fun pr ->
              let saved = Array.copy kinds in
              let ok =
                (match pt.ps with V x -> set x Kthing | _ -> true)
                && match pt.po with V x -> set x (if pr.kind = M.Link then Kthing else Klit pr.kind) | _ -> true
              in
              if ok then choose ((pt, pr) :: acc) rest;
              Array.blit saved 0 kinds 0 nv)
            props
      in
      (* variables that var-predicate patterns put in a subject's place are things *)
      List.iter (fun pt -> match pt.ps with V x -> kinds.(x) <- Kthing | _ -> ()) var_pred;
      let overflow = (try choose [] cands; false with Exit -> true) in
      let core =
        if overflow then None
        else
          Some
            (List.concat_map
               (fun (chosen, kinds) ->
                 (* the Cepheus question: the variables that the chosen patterns name, numbered densely *)
                 let local = Array.make nv (-1) and n = ref 0 in
                 let var x = if local.(x) < 0 then (local.(x) <- !n; incr n); Query.Var local.(x) in
                 let ground = ref [] and ok = ref true in
                 let where =
                   List.filter_map
                     (fun ((pt : pat), pr) ->
                       let e = match pt.ps with V x -> Some (var x) | C (S.Thing t) -> Some (Query.Thing t) | C _ -> None in
                       let v =
                         match pt.po with
                         | V x -> Some (var x)
                         | C ot -> (match value_of_term pr.kind ot with Some (Link t) -> Some (Query.Thing t) | Some x -> Some (Query.Val x) | None -> None)
                       in
                       match e, v with
                       | Some (Query.Thing a), Some (Query.Thing b) -> ground := (a, pr.id, Value.Link b) :: !ground; None
                       | Some (Query.Thing a), Some (Query.Val x) -> ground := (a, pr.id, x) :: !ground; None
                       | Some e, Some v -> Some { Query.e; p = pr.id; v }
                       | _ -> ok := false; None)
                     chosen
                 in
                 let ground_ok () = List.for_all (fun (a, p, x) -> List.exists (fun y -> Value.equal x y) (values d.view a p)) !ground in
                 (* a variable of the question only (one a variable predicate binds is read later, unfiltered) *)
                 let lang_kinds_ok = List.for_all (fun (x, _) -> local.(x) < 0 || kinds.(x) = Klit M.Lang) langs in
                 (* not for a text of a given thing (a constant subject: a bind join's row, a VALUES): the engine would
                    gather every text of the prefix first (5.5 ms for the French labels of Wikidata's 3 M triples),
                    where the thing's few texts, filtered after, take microseconds *)
                 let of_a_thing l = List.exists (fun (pt : Query.pattern) -> pt.v = Query.Var l && (match pt.e with Query.Thing _ -> true | _ -> false)) where in
                 let extra =
                   List.filter_map
                     (fun (x, tag) -> if local.(x) >= 0 && not (of_a_thing local.(x)) then Some (Cepheus.Question.Ask.Prefix (local.(x), String.lowercase_ascii tag ^ "@")) else None)
                     langs
                 in
                 if (not !ok) || (not lang_kinds_ok) || not (ground_ok ()) then []
                 else if where = [] then [ Array.make nv None ]
                 else begin
                   let t0 = if !explain = None then 0. else Unix.gettimeofday () in
                   let rows = rows_of_find ~extra d { vars = !n; where; ranges = [] } in
                   explain_question d { vars = !n; where; ranges = [] } (List.length rows) ~ms:((Unix.gettimeofday () -. t0) *. 1000.);
                   let back = Array.make !n (-1) in
                   Array.iteri (fun x l -> if l >= 0 then back.(l) <- x) local;
                   List.filter_map
                     (fun (r : Value.t array) ->
                       let sol = Array.make nv None in
                       let good = ref true in
                       Array.iteri
                         (fun l x ->
                           if !good then
                             let kind = match kinds.(x) with Klit k -> k | _ -> M.Link in
                             match term_of_value d kind r.(l) with Some t -> sol.(x) <- Some t | None -> good := false)
                         back;
                       if !good then Some sol else None)
                     rows
                 end)
               !combos)
      in
      let core =
        match core with
        | Some l -> if List.length gs > 1 then List.sort_uniq compare l else l
        | None ->
          (* too many choices: the patterns one at a time, by index lookups *)
          let sols = ref [ Array.make nv None ] in
          List.iter
            (fun (pt, _) ->
              sols :=
                List.concat_map
                  (fun sol ->
                    let get = function V x -> sol.(x) | C t -> Some t in
                    let out = ref [] in
                    triples d gs ?s:(get pt.ps) ?p:(get pt.pp) ?o:(get pt.po) (fun s p o ->
                        let r = Array.copy sol in
                        let ok = ref true in
                        let bind pl t = match pl with V x -> (match r.(x) with None -> r.(x) <- Some t | Some u -> if u <> t then ok := false) | C _ -> () in
                        bind pt.ps s; bind pt.pp p; bind pt.po o;
                        if !ok then out := r :: !out);
                    List.rev !out)
                  !sols)
            cands;
          !sols
      in
      (* the patterns of a variable predicate, by index lookups from each solution *)
      List.fold_left
        (fun sols pt ->
          check_time d;
          List.concat_map
            (fun sol ->
              let get = function V x -> sol.(x) | C t -> Some t in
              let out = ref [] in
              triples d gs ?s:(get pt.ps) ?p:(get pt.pp) ?o:(get pt.po) (fun s p o ->
                  let r = Array.copy sol in
                  let ok = ref true in
                  let bind pl t = match pl with V x -> (match r.(x) with None -> r.(x) <- Some t | Some u -> if u <> t then ok := false) | C _ -> () in
                  bind pt.ps s; bind pt.pp p; bind pt.po o;
                  if !ok then out := r :: !out);
              List.rev !out)
            sols)
        core var_pred
    end
  end
