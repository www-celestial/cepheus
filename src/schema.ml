(* Properties are things too: a property is the thing [p] in [16, 65536) with the facts [p cepheus/name "..."],
   [p cepheus/type code], [p cepheus/many bool], [p cepheus/unique bool]. The four system properties (1 to 4) are
   fixed; their own facts are written by the first group of every database, so the schema can be queried like
   anything else. A schema value is persistent: changing it copies the small table. *)

type prop = { name : string; typ : Value.typ; many : bool; unique : bool }

let p_name = 1
let p_type = 2
let p_many = 3
let p_unique = 4
let p_rule = 5
let p_same = 6
let p_to = 7
let p_delete = 8
let p_within = 9
let p_search = 10
let p_erase = 11
let p_keep = 12
let p_was = 13
let p_migration = 14
let p_outside = 15
let first_prop = 16
let first_thing = 65536

(* The clock and the locale of a database's formulas (cepheus.Locale, Formula_clock): two ordinary properties, declared on
   their first use, so that the system's numbers stay 1 to 15 and every file keeps its own. The clock is a thing of
   its own: [clock cepheus/locale "Europe/Paris|fr"], its zone (an IANA name) and its language, and [clock
   cepheus/today day], the instant its local day started (TODAY in a rule reads it). *)
let today_name = "cepheus/today"
let locale_name = "cepheus/locale"
let steps_name = "cepheus/steps"  (* the steps a formula may take (cepheus.FormulaSteps), a fact of the clock too *)
let clock_names = [ today_name; locale_name; steps_name ]
let today_prop = { name = today_name; typ = Value.Tdate; many = false; unique = false }
let locale_prop = { name = locale_name; typ = Value.Ttext; many = false; unique = false }
let steps_prop = { name = steps_name; typ = Value.Tint; many = false; unique = false }

let last_thing = (1 lsl 31) - 1

(* a wide database's (Store.view.wide): 2^46 - 1, the widest the reasoner holds (Reason keys a fact by its thing and
   property in one int: thing lsl 16 + property, 46 bits and 16 below the sign); the runs (format 12), the journal
   (Pack, varints), the wire (zigzag varints) and Bulk hold OCaml's 63-bit int *)
let last_wide = (1 lsl 46) - 1

(* the schema's room: properties and rules share the numbers [first_prop, first_thing), 16 to 65,535 *)
let room = first_thing - first_prop

type use = { properties : int; rules : int; free : int }

let full_message u what =
  Printf.sprintf
    "schema full: %d properties and %d rules hold the numbers 16 to 65,535, which properties and rules share (%d of them, none free): %s has none"
    u.properties u.rules room what

let system =
  [| None;
     Some { name = "cepheus/name"; typ = Value.Ttext; many = false; unique = true };
     Some { name = "cepheus/type"; typ = Value.Tint; many = false; unique = false };
     Some { name = "cepheus/many"; typ = Value.Tbool; many = false; unique = false };
     Some { name = "cepheus/unique"; typ = Value.Tbool; many = false; unique = false };
     Some { name = "cepheus/rule"; typ = Value.Ttext; many = false; unique = false };
     Some { name = "cepheus/same"; typ = Value.Tlink; many = false; unique = false };
     Some { name = "cepheus/to"; typ = Value.Ttext; many = false; unique = false };
     Some { name = "cepheus/delete"; typ = Value.Ttext; many = false; unique = false };
     Some { name = "cepheus/within"; typ = Value.Tlink; many = false; unique = false };
     Some { name = "cepheus/search"; typ = Value.Ttext; many = false; unique = false };
     Some { name = "cepheus/erase"; typ = Value.Ttext; many = true; unique = false };
     Some { name = "cepheus/keep"; typ = Value.Tint; many = false; unique = false };
     Some { name = "cepheus/was"; typ = Value.Ttext; many = true; unique = false };
     Some { name = "cepheus/migration"; typ = Value.Ttext; many = false; unique = false };
     Some { name = "cepheus/outside"; typ = Value.Tbool; many = false; unique = false } |]

(* ---- links that name a kind: Link(to = "client") ----
   A property's kind is its name before its first '/' (the whole name without one): client/City is of the kind
   client. A thing is of a kind while it has a fact of one of the kind's properties that a write asserted. A link
   property may name a kind ([p cepheus/to "client"]): each of its values is then a thing of that kind, and what its
   facts do when such a thing stops being one is its [cepheus/delete] (refuse when none). *)

type on_delete = Refuse | Cascade | Clear

type link = { kind : string; on_delete : on_delete }

let on_delete_name = function Refuse -> "refuse" | Cascade -> "cascade" | Clear -> "clear"
let on_delete_of = function "refuse" -> Some Refuse | "cascade" -> Some Cascade | "clear" -> Some Clear | _ -> None

let kind_of name = match String.index_opt name '/' with Some i -> String.sub name 0 i | None -> name

(* what the writer reads at each write that touches links, made once a schema: by property id, its kind's number
   (kinds numbered from 0, -1 for no property) and whether some link names it; by kind, its properties and the
   links that name it *)
type index = {
  pkind : int array;
  named : Bytes.t;  (* by property: 1 when its kind is named by a link *)
  pto : int array;  (* by property: the number of the kind its link names, -1 none *)
  kinds : string array;
  kind_ids : (string, int) Hashtbl.t;
  members : int array array;  (* by kind: its properties, by id *)
  linkers : (int * on_delete) array array;  (* by kind: the link properties that name it, by id *)
}

(* ---- a property in a change of the schema (Migrate): its fact cepheus/migration ----
   A property being filled from another (Migrate, its fill under way): [Fill { from; stamp }], with the property whose
   facts mark the things changed since their conversion. A retired property (dropped, or the old one of a Migrate):
   [Retired successor], the property that took its name and its values (None: dropped); it keeps a name of its own
   ("N~id"), takes no new value, and loses its facts as the sweep retracts them (Migrate.sweep). The text of the fact:
   "fill FROM STAMP HOLDER UNTIL CURSOR", "dropped" or "migrated Q", the last two followed by " left" once the sweep
   left the facts a link refuses to lose. *)

type state = Live | Fill of { from : int; stamp : int } | Retired of int option

let state_of_text t =
  let num s = match int_of_string_opt s with Some n when n >= 0 -> Some n | _ -> None in
  match String.split_on_char ' ' t with
  | [ "fill"; f; s; h; u; c ] -> (
    match num f, num s, int_of_string_opt u, int_of_string_opt c with
    | Some from, Some stamp, Some _, Some _ when h <> "" -> Some (Fill { from; stamp })
    | _ -> None)
  | [ "dropped" ] | [ "dropped"; "left" ] -> Some (Retired None)
  | [ "migrated"; q ] | [ "migrated"; q; "left" ] -> (match num q with Some q -> Some (Retired (Some q)) | None -> None)
  | _ -> None

(* a fill's CURSOR *)
let cursor_of_text t =
  match String.split_on_char ' ' t with [ "fill"; _; _; _; _; c ] -> Option.value (int_of_string_opt c) ~default:0 | _ -> 0

module SM = Map.Make (String)

module IM = Map.Make (Int)

(* rules: rule thing -> (name, definition) *)
type t = {
  props : prop option array;
  names : int SM.t;
  rules : (string * string) IM.t;
  rkey : int;
  links : link IM.t;
  within : int IM.t;  (* p2 -> p1: the declared pairs (p2 cepheus/within p1) *)
  paired : Bytes.t;  (* by property id: 1 when it is the p1 or the p2 of a declared pair; empty when none *)
  search : Lang.lang IM.t;  (* p -> its analyzer: the searchable properties (p cepheus/search "fr") *)
  searched : Bytes.t;  (* by property id: 1 when it is searchable; empty when none is *)
  states : state IM.t;  (* the properties in a change (Migrate): those not Live *)
  fills : (int * int) IM.t;  (* a fill's source -> (its target, its stamp) *)
  retired : Bytes.t;  (* by property id: 1 retired, 2 a fill's stamp; empty when none is either *)
  ix : index option Atomic.t;  (* made at the first use, for this table of properties and links *)
}

let keys = Atomic.make 0

let initial =
  let names = ref SM.empty in
  Array.iteri (fun i -> function Some p -> names := SM.add p.name i !names | None -> ()) system;
  { props = Array.append system (Array.make (first_prop - Array.length system) None); names = !names; rules = IM.empty; rkey = 0;
    links = IM.empty; within = IM.empty; paired = Bytes.empty; search = IM.empty; searched = Bytes.empty;
    states = IM.empty; fills = IM.empty; retired = Bytes.empty; ix = Atomic.make None }

let find s p = if p >= 0 && p < Array.length s.props then Array.unsafe_get s.props p else None
let by_name s n = SM.find_opt n s.names
let is_system p = p > 0 && p < first_prop
let is_prop_space e = e >= first_prop && e < first_thing
let count s = Array.length s.props

let set s p d =
  let props =
    if p < Array.length s.props then Array.copy s.props
    else begin
      let a = Array.make (max (p + 1) (2 * Array.length s.props)) None in
      Array.blit s.props 0 a 0 (Array.length s.props);
      a
    end
  in
  let names = match props.(p) with Some old -> SM.remove old.name s.names | None -> s.names in
  props.(p) <- d;
  let names = match d with Some d -> SM.add d.name p names | None -> names in
  { s with props; names; ix = Atomic.make None }

let rules s = IM.bindings s.rules
let rules_key s = s.rkey
let has_rules s = not (IM.is_empty s.rules)
let rule s p = IM.find_opt p s.rules
let rule_by_name s n = IM.fold (fun p (n', _) acc -> if n' = n then Some p else acc) s.rules None

let set_rule s p r =
  match IM.find_opt p s.rules, r with
  | Some a, Some b when a = b -> s
  | None, None -> s
  | _ ->
    let rules = match r with Some r -> IM.add p r s.rules | None -> IM.remove p s.rules in
    { s with rules; rkey = 1 + Atomic.fetch_and_add keys 1 }

let link s p = if IM.is_empty s.links then None else IM.find_opt p s.links
let has_links s = not (IM.is_empty s.links)
let links s = IM.bindings s.links

let set_link s p l =
  match IM.find_opt p s.links, l with
  | None, None -> s
  | Some a, Some b when a = b -> s
  | _ -> { s with links = (match l with Some l -> IM.add p l s.links | None -> IM.remove p s.links); ix = Atomic.make None }

(* ---- pairs: p2 cepheus/within p1 ----
   A declared pair: the things of p1's values in the order of their p2 values, an index of two properties (Store,
   run format 10). p1 and p2 one-valued properties of one kind, p2 of an inline type. *)
let within s p2 = if IM.is_empty s.within then None else IM.find_opt p2 s.within
let has_pairs s = not (IM.is_empty s.within)
let pairs s = IM.bindings s.within
let iter_pairs s f = if not (IM.is_empty s.within) then IM.iter f s.within
let[@inline] paired s p = p >= 0 && p < Bytes.length s.paired && Bytes.unsafe_get s.paired p <> '\000'

let set_within s p2 p1 =
  match IM.find_opt p2 s.within, p1 with
  | None, None -> s
  | Some a, Some b when a = b -> s
  | _ ->
    let within = match p1 with Some p1 -> IM.add p2 p1 s.within | None -> IM.remove p2 s.within in
    let paired =
      if IM.is_empty within then Bytes.empty
      else begin
        let top = IM.fold (fun p2 p1 m -> max m (max p1 p2)) within 0 in
        let b = Bytes.make (top + 1) '\000' in
        IM.iter (fun p2 p1 -> Bytes.set b p1 '\001'; Bytes.set b p2 '\001') within;
        b
      end
    in
    { s with within; paired }

(* ---- search: p cepheus/search "fr" ----
   A searchable text property: its values' words are an index of the runs and of the delta (Postings, run format 11),
   analysed by its language (Analyze). *)
let search s p = if IM.is_empty s.search then None else IM.find_opt p s.search
let has_search s = not (IM.is_empty s.search)
let searches s = IM.bindings s.search
let[@inline] searched s p = p >= 0 && p < Bytes.length s.searched && Bytes.unsafe_get s.searched p <> '\000'

let set_search s p lang =
  match IM.find_opt p s.search, lang with
  | None, None -> s
  | Some a, Some b when Lang.code a = Lang.code b -> s
  | _ ->
    let search = match lang with Some l -> IM.add p l s.search | None -> IM.remove p s.search in
    let searched =
      if IM.is_empty search then Bytes.empty
      else begin
        let top = IM.fold (fun p _ m -> max m p) search 0 in
        let b = Bytes.make (top + 1) '\000' in
        IM.iter (fun p _ -> Bytes.set b p '\001') search;
        b
      end
    in
    { s with search; searched }

(* ---- changes of the schema under way (Migrate) ---- *)
let state s p = if IM.is_empty s.states then Live else match IM.find_opt p s.states with Some st -> st | None -> Live
let has_fills s = not (IM.is_empty s.fills)
let fill_of s p = if IM.is_empty s.fills then None else IM.find_opt p s.fills
let fills s = IM.bindings s.fills
let fills_list s = List.filter (fun (_, st) -> match st with Fill _ -> true | _ -> false) (IM.bindings s.states)
let[@inline] retired s p = p >= 0 && p < Bytes.length s.retired && Bytes.unsafe_get s.retired p = '\001'
let[@inline] is_stamp s p = p >= 0 && p < Bytes.length s.retired && Bytes.unsafe_get s.retired p = '\002'
let has_retired s = IM.exists (fun _ -> function Retired _ -> true | _ -> false) s.states
let retireds s = List.filter_map (fun (p, st) -> match st with Retired q -> Some (p, q) | _ -> None) (IM.bindings s.states)

let set_state s p st =
  match IM.find_opt p s.states, st with
  | None, Live -> s
  | Some a, b when a = b -> s
  | _ ->
    let states = match st with Live -> IM.remove p s.states | st -> IM.add p st s.states in
    let fills = IM.fold (fun q st m -> match st with Fill { from; stamp } -> IM.add from (q, stamp) m | _ -> m) states IM.empty in
    let retired =
      if IM.is_empty states then Bytes.empty
      else begin
        let top = IM.fold (fun q st m -> match st with Fill { stamp; _ } -> max m (max q stamp) | _ -> max m q) states 0 in
        let b = Bytes.make (top + 1) '\000' in
        IM.iter (fun q -> function Retired _ -> Bytes.set b q '\001' | Fill { stamp; _ } -> Bytes.set b stamp '\002' | Live -> ()) states;
        b
      end
    in
    { s with states; fills; retired; ix = Atomic.make None }

(* the name a retired property had: its own is "N~id" *)
let retired_name n = match String.rindex_opt n '~' with Some i -> String.sub n 0 i | None -> n

let older = "this program's schema is older than the database's: start it with the new one"

(* the why of the sweep's groups, which alone retract the facts of retired properties *)
let sweep_why = "cepheus: sweep"

let a_typ many (t : Value.typ) =
  let n = Value.typ_name t in
  if many then "many values of " ^ n else (match n.[0] with 'a' | 'e' | 'i' | 'o' | 'u' -> "an " | _ -> "a ") ^ n

(* what a program that uses a retired property is told *)
let retired_message s p =
  let n = match find s p with Some d -> retired_name d.name | None -> string_of_int p in
  match state s p with
  | Retired (Some q) -> (
    match find s p, find s q with
    | Some a, Some b when a.typ <> b.typ || a.many <> b.many ->
      Printf.sprintf "%s is %s since a change of the schema (it was %s): %s" n (a_typ b.many b.typ) (a_typ a.many a.typ) older
    | _ -> Printf.sprintf "%s changed (a change of the schema): %s" n older)
  | _ -> Printf.sprintf "%s was dropped (a change of the schema): %s" n older

let make_index s =
  let n = Array.length s.props in
  let kind_ids = Hashtbl.create 16 and kinds = ref [] and nk = ref 0 in
  let id k = match Hashtbl.find_opt kind_ids k with Some i -> i | None -> let i = !nk in Hashtbl.add kind_ids k i; kinds := k :: !kinds; incr nk; i in
  let pkind = Array.make n (-1) in
  (* a fill's stamp (Migrate) is of no kind: its facts make no thing of one, and no Delete retracts them *)
  for p = first_prop to n - 1 do match s.props.(p) with Some d when not (is_stamp s p) -> pkind.(p) <- id (kind_of d.name) | _ -> () done;
  (* a kind a link names that has no property yet: numbered all the same *)
  IM.iter (fun _ l -> ignore (id l.kind)) s.links;
  let members = Array.make !nk [] and linkers = Array.make !nk [] in
  for p = n - 1 downto first_prop do if pkind.(p) >= 0 then members.(pkind.(p)) <- p :: members.(pkind.(p)) done;
  List.iter (fun (p, l) -> let k = id l.kind in linkers.(k) <- (p, l.on_delete) :: linkers.(k)) (List.rev (IM.bindings s.links));
  let pto = Array.make n (-1) in
  IM.iter (fun p l -> if p < n then pto.(p) <- id l.kind) s.links;
  let named = Bytes.make n '\000' in
  for p = first_prop to n - 1 do if pkind.(p) >= 0 && linkers.(pkind.(p)) <> [] then Bytes.set named p '\001' done;
  { pkind; named; pto; kinds = Array.of_list (List.rev !kinds); kind_ids; members = Array.map Array.of_list members;
    linkers = Array.map Array.of_list linkers }

let index s =
  match Atomic.get s.ix with
  | Some i -> i
  | None -> let i = make_index s in Atomic.set s.ix (Some i); i

let kind_id ix k = match Hashtbl.find_opt ix.kind_ids k with Some i -> i | None -> -1
let named ix p = p >= 0 && p < Bytes.length ix.named && Bytes.unsafe_get ix.named p <> '\000'

(* The facts that declare property [p]. *)
let facts p d =
  [ p, p_name, Value.Text d.name; p, p_type, Value.Int (Value.code d.typ); p, p_many, Value.Bool d.many;
    p, p_unique, Value.Bool d.unique ]
