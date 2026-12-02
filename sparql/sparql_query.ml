(* A query from its text to its answer over a view: parsed, translated, evaluated; SELECT's rows, ASK's boolean,
   CONSTRUCT's and DESCRIBE's triples, every term named (an IRI, a blank node "b<thing>", a literal). *)

open Sparql_ast
module S = Sparql_term
module D = Sparql_data
module E = Sparql_eval

type answer = Rows of Sparql_results.rows | Bool of bool | Graph of (S.t * S.t * S.t) list

type error =
  | Syntax of int * int * string  (* line, column, what *)
  | Refused of string  (* a query the grammar's notes refuse, or a function's or a SERVICE's refusal *)
  | Timeout
  | Cancelled  (* the asker went away *)
  | Limit of string
  | Failed of string

let error_message = function
  | Syntax (l, c, m) -> Printf.sprintf "syntax error at %d:%d: %s" l c m
  | Refused m -> m
  | Timeout -> "the query passed its time"
  | Cancelled -> "the query's asker went away"
  | Limit m -> "a limit: " ^ m
  | Failed m -> m

type options = {
  base : string;
  timeout : float option;
  limits : E.limits;
  service : E.service option;
  default_graphs : string list option;  (* the protocol's default-graph-uri: overrides FROM *)
  named_graphs : string list option;  (* named-graph-uri: overrides FROM NAMED *)
  may_read_graph : string option -> bool;  (* rights: a graph the reader may read (None: the default graph) *)
  may_read_prop : (int -> bool) option;  (* rights: a property the reader may read; any other is no property to it *)
  gone : unit -> bool;  (* the asker is gone (its connection closed): the query stops, Cancelled *)
  prefixes : (string * string) list;
}

let default_options =
  { base = ""; timeout = None; limits = E.default_limits; service = None; default_graphs = None; named_graphs = None; may_read_graph = (fun _ -> true);
    may_read_prop = None; gone = (fun () -> false); prefixes = [] }

(* ---- every variable of an algebra, numbered ---- *)

let collect (a : alg) =
  let h = Hashtbl.create 32 and n = ref 0 in
  let add v = if not (Hashtbl.mem h v) then (Hashtbl.replace h v !n; incr n) in
  let node = function Var v -> add v | Blank l -> add ("_:" ^ l) | Const _ -> () in
  let rec expr = function
    | Evar v -> add v
    | Econst _ | Eexists _ -> ()
    | Eor (a, b) | Eand (a, b) | Ecmp (_, a, b) | Earith (_, a, b) -> expr a; expr b
    | Ein (a, l, _) -> expr a; List.iter expr l
    | Eneg a | Eplus a | Enot a -> expr a
    | Ecall (_, l) | Efunc (_, l) -> List.iter expr l
    | Eagg (_, _, a, _) -> Option.iter expr a
    | Xexists (_, a) -> alg a
  and alg = function
    | Bgp ts -> List.iter (fun (t : triple) -> node t.s; node t.p; node t.o) ts
    | Path (s, _, o) -> node s; node o
    | Join (a, b) | Aunion (a, b) | Aminus (a, b) -> alg a; alg b
    | Leftjoin (a, b, e) -> alg a; alg b; Option.iter expr e
    | Afilter (es, a) -> List.iter expr es; alg a
    | Agraph (g, a) -> node g; alg a
    | Extend (a, v, e) -> alg a; add v; expr e
    | Table (vs, _) -> List.iter add vs
    | Aservice (g, a, _, _) -> node g; alg a
    | Agroup (keys, aggs, a) -> alg a; List.iter (fun (e, v) -> expr e; Option.iter add v) keys; List.iter (fun (v, e) -> add v; expr e) aggs
    | Project (a, vs) -> alg a; List.iter add vs
    | Distinct a | Reduced a | Slice (a, _, _) -> alg a
    | Orderby (a, l) -> alg a; List.iter (fun (_, e) -> expr e) l
  in
  alg a;
  h, !n

let make_env (opts : options) (d : D.t) (a : alg) ~from ~from_named =
  let vars, nv = collect a in
  let default = match opts.default_graphs with Some l -> l | None -> from in
  let named = match opts.named_graphs with Some l -> Some l | None -> if from_named <> [] then Some from_named else if from <> [] then Some [] else None in
  (* FROM NAMED alone: the default graph is empty *)
  let default_keys = if default = [] && (opts.named_graphs <> None || from_named <> []) && opts.default_graphs = None then [] else if default = [] then [ None ] else List.map Option.some default in
  let default_keys = List.filter opts.may_read_graph default_keys in
  let named = match named with Some l -> Some (List.filter (fun g -> opts.may_read_graph (Some g)) l) | None -> None in
  let fctx =
    { Sparql_func.resolve = D.resolve d; base = opts.base;
      now = S.Lit { lex = (let t = Unix.gettimeofday () in let ms = int_of_float (t *. 1000.) in Cepheus_rdf_base.Rdf_kinds.date_text ~time:true ms "Z"); dt = S.xsd_date_time; lang = "" };
      bnodes = Hashtbl.create 8; fresh = 0; is_iri = D.is_iri d; is_blank = D.is_blank d; iri_text = D.iri_of d; rand = Random.State.make_self_init () }
  in
  { E.d; gs = default_keys; vars; nv; fctx; ds = { default = default_keys; named }; fixed = None; limits = opts.limits; service = opts.service }
  |> fun env ->
  if opts.may_read_graph None && named = None then env
  else
    (* rights: the named graphs the reader may read, listed now (a graph it may not read is no graph to it) *)
    let named = match named with Some l -> l | None -> List.filter (fun g -> opts.may_read_graph (Some g)) (D.named_graphs d) in
    { env with ds = { env.ds with named = Some named } }

(* ---- the forms ---- *)

let rows_of env vars (sols : E.sol list) =
  let idx = List.map (fun v -> match Hashtbl.find_opt env.E.vars v with Some i -> i | None -> -1) vars in
  { Sparql_results.vars; rows = List.map (fun s -> List.map (fun i -> if i < 0 then None else Option.map (D.out env.d) s.(i)) idx) sols }

let instantiate env (template : triple list) (sols : E.sol list) =
  let seen = Hashtbl.create 256 and out = ref [] in
  List.iteri
    (fun k s ->
      let term = function
        | Var v -> (match Hashtbl.find_opt env.E.vars v with Some i -> Option.map (D.out env.d) s.(i) | None -> None)
        | Const t -> Some t
        | Blank l -> Some (S.Bnode (Printf.sprintf "%s_%d" l k))
      in
      List.iter
        (fun (t : triple) ->
          match term t.s, term t.p, term t.o with
          | Some (S.Iri _ | S.Bnode _ as a), Some (S.Iri _ as b), Some c ->
            let tr = a, b, c in
            if not (Hashtbl.mem seen tr) then (Hashtbl.replace seen tr (); out := tr :: !out)
          | _ -> ())
        template)
    sols;
  List.rev !out

(* DESCRIBE: each resource's triples as subject, and those of the blank nodes they reach (a concise bounded
   description) *)
let describe env (what : S.t list) =
  let d = env.E.d in
  let seen = Hashtbl.create 64 and out = ref [] and todo = Queue.create () in
  List.iter (fun t -> Queue.add (D.resolve d t) todo) what;
  while not (Queue.is_empty todo) do
    let r = Queue.pop todo in
    if not (Hashtbl.mem seen r) then begin
      Hashtbl.replace seen r ();
      D.triples d env.E.ds.default ~s:r (fun s p o ->
          out := (D.out d s, D.out d p, D.out d o) :: !out;
          if D.is_blank d o then Queue.add o todo)
    end
  done;
  List.rev !out

let rec run ?(opts = default_options) (v : Cepheus.view) (text : string) : (answer, error) result =
  match Sparql_parse.query ~base:opts.base ~prefixes:opts.prefixes text with
  | q -> run_parsed ~opts v q
  | exception Sparql_parse.Syntax (l, c, m) -> Error (Syntax (l, c, m))

and run_parsed ?(opts = default_options) (v : Cepheus.view) (q : query) : (answer, error) result =
  try
    let a, vars = Sparql_alg.query q in
    let d = D.make ?timeout:opts.timeout ?read:opts.may_read_prop ~graph_ok:(fun g -> opts.may_read_graph (Some g)) ~max_rows:opts.limits.max_rows ~gone:opts.gone v in
    let env = make_env { opts with base = (if q.qbase <> "" then q.qbase else opts.base) } d a ~from:q.from ~from_named:q.from_named in
    let sols = E.eval env env.ds.default a in
    match q.form with
    | Select _ -> Ok (Rows (rows_of env vars sols))
    | Ask -> Ok (Bool (sols <> []))
    | Construct t -> Ok (Graph (instantiate env t sols))
    | Describe what ->
      let resources =
        match what with
        | None -> List.concat_map (fun s -> List.filter_map Fun.id (Array.to_list s)) sols
        | Some l ->
          List.concat_map
            (function
              | Const t -> [ t ]
              | Var v -> (match Hashtbl.find_opt env.vars v with Some i -> List.filter_map (fun s -> s.(i)) sols | None -> [])
              | Blank _ -> [])
            l
      in
      Ok (Graph (describe env (List.sort_uniq compare resources)))
  with
  | Sparql_parse.Syntax (l, c, m) -> Error (Syntax (l, c, m))
  | Sparql_alg.Bad m -> Error (Refused m)
  | D.Timeout -> Error Timeout
  | D.Cancelled -> Error Cancelled
  | E.Limit m -> Error (Limit m)
  | D.Too_many_rows n -> Error (Limit (Printf.sprintf "more than %d solutions in one step" n))
  | S.Error m -> Error (Refused m)
  | Failure m -> Error (Failed m)
  | Cepheus.Pages.Unreadable m -> Error (Failed m)
