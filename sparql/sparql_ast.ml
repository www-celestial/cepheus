(* SPARQL 1.1's syntax tree (what the parser gives: SPARQL 1.1 Query Language, section 19, and Update, section 3) and
   its algebra (section 18): the translation of a query is Sparql_alg's, its evaluation Sparql_eval's. *)

type term = Sparql_term.t

(* a place of a triple pattern: a variable, a constant term, or (in a template) a blank node made fresh for each
   solution. In a WHERE, a blank node of the query is a variable no one can name (its name starts with '_'). *)
type node = Var of string | Const of term | Blank of string

type path =
  | Link of string  (* an IRI *)
  | Inv of path
  | Seq of path * path
  | Alt of path * path
  | Star of path  (* p* *)
  | Plus of path  (* p+ *)
  | Opt of path  (* p? *)
  | Neg of (bool * string) list  (* !(p | ^q): (inverse, IRI) *)

type triple = { s : node; p : node; o : node }

type agg_fn = Count | Sum | Min | Max | Avg | Sample | Group_concat

type expr =
  | Evar of string
  | Econst of term
  | Eor of expr * expr
  | Eand of expr * expr
  | Ecmp of [ `Eq | `Ne | `Lt | `Gt | `Le | `Ge ] * expr * expr
  | Ein of expr * expr list * bool  (* true: NOT IN *)
  | Earith of [ `Add | `Sub | `Mul | `Div ] * expr * expr
  | Eneg of expr
  | Eplus of expr
  | Enot of expr
  | Ecall of string * expr list  (* a built-in, by its name in capitals: STR, REGEX, IF, COALESCE ... *)
  | Efunc of string * expr list  (* a function by IRI: an XSD cast, or an extension *)
  | Eexists of bool * group  (* false: NOT EXISTS *)
  | Eagg of agg_fn * bool * expr option * string  (* function, DISTINCT, argument (None: COUNT( * )), separator *)
  | Xexists of bool * alg  (* EXISTS once translated (Sparql_alg) *)

(* a group graph pattern's elements, in order (section 18.2.2) *)
and elt =
  | Triples of tp list
  | Optional of group
  | Minus of group
  | Graph of node * group
  | Service of bool * node * group * string  (* SILENT, the remote query's text *)
  | Filter of expr
  | Bind of expr * string
  | Values of string list * term option list list
  | Union of group list
  | Group of group
  | Subselect of query

and group = elt list

(* a triple pattern of the syntax: its predicate a node or a path *)
and tp = Tp of triple | Tpath of node * path * node

and projection = Star | Vars of (string * expr option) list

and form =
  | Select of { modifier : [ `None | `Distinct | `Reduced ]; proj : projection }
  | Construct of triple list
  | Describe of node list option  (* None: DESCRIBE * *)
  | Ask

and query = {
  form : form;
  from : string list;
  from_named : string list;
  where : group;
  group_by : (expr * string option) list;
  having : expr list;
  order_by : (bool * expr) list;  (* true: DESC *)
  limit : int option;
  offset : int;
  values : (string list * term option list list) option;  (* trailing VALUES *)
  qbase : string;  (* the base IRI after the prologue (IRI() resolves against it) *)
}

(* the algebra (section 18.2) *)
and alg =
  | Bgp of triple list
  | Path of node * path * node
  | Join of alg * alg
  | Leftjoin of alg * alg * expr option
  | Afilter of expr list * alg
  | Aunion of alg * alg
  | Agraph of node * alg
  | Extend of alg * string * expr
  | Aminus of alg * alg
  | Table of string list * term option list list
  | Aservice of node * alg * bool * string  (* the endpoint, the pattern, SILENT, the pattern's text for the remote *)
  | Agroup of (expr * string option) list * (string * expr) list * alg
      (* the keys (each an expression and the variable it binds, if any), the aggregates (a variable each: its
         Eagg), the pattern *)
  | Project of alg * string list
  | Distinct of alg
  | Reduced of alg
  | Orderby of alg * (bool * expr) list
  | Slice of alg * int * int option

(* ---- Update (SPARQL 1.1 Update, section 3) ---- *)

type quad_pattern = { qt : triple; qg : node option }  (* qg: GRAPH's node, None: the default graph (or WITH's) *)

type graph_ref = Default | Named of string | All_named | All  (* DEFAULT, GRAPH <g>, NAMED, ALL *)

type update_op =
  | Insert_data of quad_pattern list
  | Delete_data of quad_pattern list
  | Delete_where of quad_pattern list
  | Modify of {
      with_ : string option;
      delete : quad_pattern list;
      insert : quad_pattern list;
      using : string list;
      using_named : string list;
      where : group;
    }
  | Load of { silent : bool; src : string; into : string option }
  | Clear of bool * graph_ref
  | Drop of bool * graph_ref
  | Create of bool * string
  | Add_ of bool * graph_ref * graph_ref  (* source, destination: DEFAULT or GRAPH <g> *)
  | Move of bool * graph_ref * graph_ref
  | Copy of bool * graph_ref * graph_ref

type update = update_op list

(* the variables a pattern may bind: those that are in scope (section 18.2.1) *)
let node_vars acc = function Var v -> if List.mem v acc then acc else v :: acc | _ -> acc

let rec vars acc = function
  | Bgp ts -> List.fold_left (fun acc t -> node_vars (node_vars (node_vars acc t.s) t.p) t.o) acc ts
  | Path (s, _, o) -> node_vars (node_vars acc s) o
  | Join (a, b) | Leftjoin (a, b, _) | Aunion (a, b) -> vars (vars acc a) b
  | Aminus (a, _) -> vars acc a
  | Afilter (_, a) | Distinct a | Reduced a | Orderby (a, _) | Slice (a, _, _) -> vars acc a
  | Agraph (g, a) -> vars (node_vars acc g) a
  | Extend (a, v, _) -> let acc = vars acc a in if List.mem v acc then acc else v :: acc
  | Table (vs, _) -> List.fold_left (fun acc v -> if List.mem v acc then acc else v :: acc) acc vs
  | Aservice (_, a, _, _) -> vars acc a
  | Agroup (keys, aggs, _) ->
    let acc = List.fold_left (fun acc (e, v) -> match v, e with Some v, _ | None, Evar v -> if List.mem v acc then acc else v :: acc | _ -> acc) acc keys in
    List.fold_left (fun acc (v, _) -> if List.mem v acc then acc else v :: acc) acc aggs
  | Project (_, vs) -> List.fold_left (fun acc v -> if List.mem v acc then acc else v :: acc) acc vs

let in_scope a = List.rev (vars [] a)

(* ---- the algebra as text, for EXPLAIN and the figures: one operator a line, its operands indented ---- *)

let show_term (t : term) =
  match t with
  | Sparql_term.Iri s -> "<" ^ s ^ ">"
  | Sparql_term.Thing x -> "#" ^ string_of_int x
  | Sparql_term.Bnode b -> "_:" ^ b
  | Sparql_term.Lit l -> Printf.sprintf "%S%s" l.lex (if l.lang <> "" then "@" ^ l.lang else if l.dt = Sparql_term.xsd_string then "" else "^^<" ^ l.dt ^ ">")

let show_node = function Var v -> "?" ^ v | Const t -> show_term t | Blank b -> "_:" ^ b

let rec show_path = function
  | Link i -> "<" ^ i ^ ">"
  | Inv p -> "^" ^ show_path p
  | Seq (a, b) -> show_path a ^ "/" ^ show_path b
  | Alt (a, b) -> "(" ^ show_path a ^ "|" ^ show_path b ^ ")"
  | Star p -> "(" ^ show_path p ^ ")*"
  | Plus p -> "(" ^ show_path p ^ ")+"
  | Opt p -> "(" ^ show_path p ^ ")?"
  | Neg l -> "!(" ^ String.concat "|" (List.map (fun (i, p) -> (if i then "^" else "") ^ "<" ^ p ^ ">") l) ^ ")"

let rec show_expr = function
  | Evar v -> "?" ^ v
  | Econst t -> show_term t
  | Eor (a, b) -> "(" ^ show_expr a ^ " || " ^ show_expr b ^ ")"
  | Eand (a, b) -> "(" ^ show_expr a ^ " && " ^ show_expr b ^ ")"
  | Ecmp (o, a, b) -> "(" ^ show_expr a ^ (match o with `Eq -> " = " | `Ne -> " != " | `Lt -> " < " | `Gt -> " > " | `Le -> " <= " | `Ge -> " >= ") ^ show_expr b ^ ")"
  | Ein (a, l, n) -> show_expr a ^ (if n then " NOT IN (" else " IN (") ^ String.concat ", " (List.map show_expr l) ^ ")"
  | Earith (o, a, b) -> "(" ^ show_expr a ^ (match o with `Add -> " + " | `Sub -> " - " | `Mul -> " * " | `Div -> " / ") ^ show_expr b ^ ")"
  | Eneg a -> "-" ^ show_expr a
  | Eplus a -> "+" ^ show_expr a
  | Enot a -> "!" ^ show_expr a
  | Ecall (n, l) | Efunc (n, l) -> n ^ "(" ^ String.concat ", " (List.map show_expr l) ^ ")"
  | Eexists (b, _) | Xexists (b, _) -> if b then "EXISTS {...}" else "NOT EXISTS {...}"
  | Eagg (f, d, a, _) ->
    (match f with Count -> "COUNT" | Sum -> "SUM" | Min -> "MIN" | Max -> "MAX" | Avg -> "AVG" | Sample -> "SAMPLE" | Group_concat -> "GROUP_CONCAT")
    ^ "(" ^ (if d then "DISTINCT " else "") ^ (match a with Some e -> show_expr e | None -> "*") ^ ")"

let show_alg (a : alg) =
  let b = Buffer.create 256 in
  let line d s = Buffer.add_string b (String.make (2 * d) ' '); Buffer.add_string b s; Buffer.add_char b '\n' in
  let rec go d = function
    | Bgp ts -> line d "bgp"; List.iter (fun t -> line (d + 1) (show_node t.s ^ " " ^ show_node t.p ^ " " ^ show_node t.o)) ts
    | Path (s, p, o) -> line d ("path " ^ show_node s ^ " " ^ show_path p ^ " " ^ show_node o)
    | Join (x, y) -> line d "join"; go (d + 1) x; go (d + 1) y
    | Leftjoin (x, y, e) -> line d ("leftjoin" ^ match e with Some e -> " " ^ show_expr e | None -> ""); go (d + 1) x; go (d + 1) y
    | Afilter (es, x) -> line d ("filter " ^ String.concat " && " (List.map show_expr es)); go (d + 1) x
    | Aunion (x, y) -> line d "union"; go (d + 1) x; go (d + 1) y
    | Agraph (g, x) -> line d ("graph " ^ show_node g); go (d + 1) x
    | Extend (x, v, e) -> line d ("extend ?" ^ v ^ " = " ^ show_expr e); go (d + 1) x
    | Aminus (x, y) -> line d "minus"; go (d + 1) x; go (d + 1) y
    | Table (vs, rows) -> line d (Printf.sprintf "values (%s): %d rows" (String.concat " " (List.map (fun v -> "?" ^ v) vs)) (List.length rows))
    | Aservice (g, x, s, _) -> line d ("service " ^ (if s then "silent " else "") ^ show_node g); go (d + 1) x
    | Agroup (keys, aggs, x) ->
      line d ("group by (" ^ String.concat ", " (List.map (fun (e, v) -> show_expr e ^ match v with Some v -> " as ?" ^ v | None -> "") keys) ^ ") "
              ^ String.concat ", " (List.map (fun (v, e) -> "?" ^ v ^ " = " ^ show_expr e) aggs));
      go (d + 1) x
    | Project (x, vs) -> line d ("project " ^ String.concat " " (List.map (fun v -> "?" ^ v) vs)); go (d + 1) x
    | Distinct x -> line d "distinct"; go (d + 1) x
    | Reduced x -> line d "reduced"; go (d + 1) x
    | Orderby (x, l) -> line d ("order by " ^ String.concat ", " (List.map (fun (desc, e) -> (if desc then "desc " else "") ^ show_expr e) l)); go (d + 1) x
    | Slice (x, o, l) -> line d (Printf.sprintf "slice %d %s" o (match l with Some n -> string_of_int n | None -> "all")); go (d + 1) x
  in
  go 0 a;
  Buffer.contents b
