(* The natives of the Cesia package cepheus (cesia/cepheus/cepheus.ce), on Cesia's native interface alone (Cesia_v1).

   A program reaches a database through a server: Connect gives a handle of the kind "cepheus.database". On the
   server's machine (its Unix socket) the reads are served from the program's own memory, followed from the server
   (Client, Follower: linearizable, G15); elsewhere, and for every write, they go to the server over TLS. A fork is a
   state in the program's memory, written with the same checks and never sent anywhere (G8): of Empty for a unit test
   that needs no server, of a database read locally, or of another fork.

   What the package keeps between calls is OCaml data: kinds, databases and forks in tables, by the numbers of their
   handles; never a value of the program. *)

module C = Cesia_v1
open Cepheus
open Cepheus_server

(* the library's module of OWL 2 RL itself (its vocabulary, its rules), not Cepheus.Owl, whose setup is the
   engine's and would link its threads into the client *)
module Owl = Cepheus__Owl

(* ---- reading the arguments: a match each, and Cesia's message for a wrong one ---- *)

let int ctx name = function C.Int i -> i | v -> C.need ctx name "an Int" v
let text ctx name = function C.Text s -> s | v -> C.need ctx name "a Text" v
let bool ctx name = function C.Bool b -> b | C.Missing -> false | v -> C.need ctx name "a Bool" v
let opt_text ctx name = function C.Missing -> None | C.Text s -> Some s | v -> C.need ctx name "a Text" v
let list_of ctx name = function C.List l -> Array.init (C.length l) (C.item ctx l) | v -> C.need ctx name "a list" v
let map_of ctx name = function C.Map m | C.Struct m -> m | v -> C.need ctx name "a map" v

(* ---- errors as values: {Kind: "cepheus", Code, Message} ---- *)

let err_keys = C.keys [| "Kind"; "Code"; "Message" |]
let failure ctx code message = C.err ctx (C.record ctx err_keys [| Text "cepheus"; Text code; Text message |])

exception Refused of string * string (* code, message: a call that gives an Err *)

let refuse code fmt = Printf.ksprintf (fun m -> raise (Refused (code, m))) fmt

let resolve_code = function
  | Resolve.Conflict m -> "conflict", m
  | Resolve.Invalid m -> "invalid", m
  | Resolve.Not_unique m -> "unique", m

(* ---- tables by number: a handle's number is its index, found without a hash ---- *)

type 'a table = { mutable items : 'a option array; mutable count : int }

let table () = { items = Array.make 8 None; count = 0 }

let add t x =
  if t.count = Array.length t.items then begin
    let a = Array.make (2 * t.count) None in
    Array.blit t.items 0 a 0 t.count;
    t.items <- a
  end;
  t.items.(t.count) <- Some x;
  t.count <- t.count + 1;
  t.count - 1

let entry t i = if i >= 0 && i < t.count then Array.unsafe_get t.items i else None

(* ---- kinds: declared by the program, the same for every database it reaches ---- *)

type field = { fname : string; pname : string; typ : Value.typ; many : bool; unique : bool; link : Schema.link option; within : string option; search : string option }

type kind = {
  kname : string;
  index : int;
  keys : C.keys;  (* "kind" and the fields: the kind's own map *)
  fkeys : C.keys;  (* the fields: a thing's map *)
  fields : field array;
  has_many : bool;
  keep : int option;  (* Kind(name, fields, keep = 30): its things erased past these days (cepheus/keep) *)
  iri : (string * string) option;
      (* a predicate (cepheus.Predicate): the kind of its one field, which the program never sees: its IRI and its
         name's suffix (" @fr", " ^^xsd:integer", "" for a link) *)
}

(* the kinds, and every field of every kind as a property (the handles "cepheus.property" of patterns) *)
let kinds : kind table = table ()
let properties : (kind * int) table = table ()
let kind_key = C.keys [| "kind" |]
let type_keys = C.keys [| "Type"; "Scale"; "Unique"; "Many"; "To"; "OnDelete"; "Within"; "Search" |]

let valid_kind_name s =
  s <> "" && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '_' || c = '-') s

let typ_of_text ctx name t scale =
  match t with
  | "text" -> Value.Ttext
  | "int" -> Tint
  | "float" -> Tfloat
  | "bool" -> Tbool
  | "date" -> Tdate
  | "link" -> Tlink
  | "money" -> (
    match scale with
    | C.Int s when s >= 0 && s <= 18 -> Tmoney s
    | v -> C.need ctx name "a scale of 0 to 18 digits for Money" v)
  | _ -> C.panic ctx (Printf.sprintf "%s: %S is not a type of property (cepheus.Text(), Int(), Float(), Bool(), Date(), Link() or Money(scale))" name t)

let kind ctx a =
  let name = "cepheus.Kind" in
  let kname = text ctx name a.(0) in
  if not (valid_kind_name kname) then
    C.panic ctx (Printf.sprintf "%s: %S is not a kind's name: small letters, digits, _ and -" name kname);
  let m = map_of ctx name a.(1) in
  let names = C.names m and descs = C.values m in
  if Array.length names = 0 then C.panic ctx (name ^ ": a kind needs at least one field");
  let fields =
    Array.mapi
      (fun i fname ->
        if fname = "kind" then C.panic ctx (name ^ ": kind is the name the package keeps for itself: name the field otherwise");
        let d = map_of ctx name descs.(i) in
        match C.fields type_keys d with
        | [| Text t; scale; unique; many; to_; od; within; search |] ->
          let pname = kname ^ "/" ^ fname in
          (* Link(to = "client", onDelete = "cascade"): the kind its things are of, by its name *)
          let link =
            match to_, od with
            | C.Missing, C.Missing -> None
            | C.Missing, _ -> C.panic ctx (Printf.sprintf "%s: %s has onDelete without to, the kind it links to: Link(to = \"client\", onDelete = \"cascade\")" name pname)
            | C.Text k, od ->
              if not (valid_kind_name k) then
                C.panic ctx (Printf.sprintf "%s: %s links to %S, which is not a kind's name: small letters, digits, _ and -" name pname k);
              let on_delete =
                match od with
                | C.Missing -> Schema.Refuse
                | C.Text s -> (
                  match Schema.on_delete_of s with
                  | Some o -> o
                  | None -> C.panic ctx (Printf.sprintf "%s: %s: onDelete is \"refuse\", \"cascade\" or \"clear\", not %S" name pname s))
                | v -> C.need ctx name "an onDelete, \"refuse\", \"cascade\" or \"clear\"" v
              in
              Some { Schema.kind = k; on_delete }
            | v, _ -> C.need ctx name "the name of a kind for to, as Link(to = \"client\")" v
          in
          let typ = typ_of_text ctx name t scale in
          if link <> None && typ <> Value.Tlink then C.panic ctx (Printf.sprintf "%s: %s: to is for a link, as Link(to = \"client\")" name pname);
          (* Date(within = "Client"): another field of the kind, by its name *)
          let within =
            match within with
            | C.Missing -> None
            | C.Text f when f <> fname && Array.mem f names -> Some (kname ^ "/" ^ f)
            | C.Text f ->
              C.panic ctx (Printf.sprintf "%s: %s is within %S, which is not another field of the kind %s: Date(within = \"Client\")" name pname f kname)
            | v -> C.need ctx name "the name of another field of the kind for within, as Date(within = \"Client\")" v
          in
          (* Text(search = "fr"): the language its values are searched in *)
          let search =
            match search with
            | C.Missing -> None
            | C.Text l when Lang.of_name l <> None && typ = Value.Ttext -> Some l
            | C.Text l when typ <> Value.Ttext -> C.panic ctx (Printf.sprintf "%s: %s: search is for a Text, not search = %S" name pname l)
            | C.Text l -> C.panic ctx (Printf.sprintf "%s: %s: search names a language, %s, not %S" name pname (String.concat ", " Lang.names) l)
            | v -> C.need ctx name "the name of a language for search, as Text(search = \"fr\")" v
          in
          { fname; pname; typ; unique = bool ctx name unique; many = bool ctx name many; link; within; search }
        | _ -> C.need ctx name "a type of property, as cepheus.Text()" descs.(i))
      names
  in
  let keep =
    match if Array.length a > 2 then a.(2) else C.Missing with
    | C.Missing -> None
    | C.Int d when d >= 1 -> Some d
    | v -> C.need ctx name "a number of days, 1 or more, for keep, as Kind(\"visit\", fields, keep = 30)" v
  in
  let index = kinds.count in
  let k = { kname; index; keys = C.keys (Array.append [| "kind" |] names); fkeys = C.keys names; fields;
            has_many = Array.exists (fun f -> f.many) fields; keep; iri = None } in
  ignore (add kinds k);
  let base = properties.count in
  Array.iteri (fun i _ -> ignore (add properties (k, i))) fields;
  C.record ctx k.keys
    (Array.append [| C.Handle ("cepheus.kind", index) |] (Array.mapi (fun i _ -> C.Handle ("cepheus.property", base + i)) fields))

let kind_of ctx name v =
  let m = map_of ctx name v in
  match C.fields kind_key m with
  | [| C.Handle ("cepheus.kind", i) |] -> (match entry kinds i with Some k -> k | None -> C.need ctx name "a kind" v)
  | _ -> C.need ctx name "a kind, as cepheus.Kind made it" v

let property_of ctx name = function
  | C.Handle ("cepheus.property", p) as v -> (match entry properties p with Some kf -> kf | None -> C.need ctx name "a property" v)
  | v -> C.need ctx name "a property of a kind, as Client.City" v

(* an item of a list of kinds (Connect, Fork, Declare): a kind, or a predicate's property (its kind of one field) *)
let item_of ctx name = function
  | C.Handle ("cepheus.property", p) as v -> (
    match entry properties p with Some (k, _) when k.iri <> None -> k | _ -> C.need ctx name "a kind, or a predicate as cepheus.Predicate gives it" v)
  | v -> kind_of ctx name v

let props_of (k : kind) = Array.to_list (Array.map (fun f -> { Schema.name = f.pname; typ = f.typ; many = f.many; unique = f.unique }) k.fields)

(* the fields of a kind ordered within another: (property's name, the other's) *)
let withins_of (k : kind) = Array.to_list (Array.of_seq (Seq.filter_map (fun f -> Option.map (fun w -> f.pname, w) f.within) (Array.to_seq k.fields)))

(* the searchable fields of a kind: (property's name, language) *)
let searches_of (k : kind) = Array.to_list (Array.of_seq (Seq.filter_map (fun f -> Option.map (fun l -> f.pname, l) f.search) (Array.to_seq k.fields)))

(* the retention of a kind, on each of its properties: (property's name, days) *)
let keeps_of (k : kind) = match k.keep with Some d -> Array.to_list (Array.map (fun f -> f.pname, d) k.fields) | None -> []

(* the links of a kind that name a kind: (property's name, link) *)
let links_of (k : kind) = Array.to_list (Array.of_seq (Seq.filter_map (fun f -> Option.map (fun l -> f.pname, l) f.link) (Array.to_seq k.fields)))

(* the links of a kind that name no kind, by name: those Connect's and Fork's outside = true mark cepheus/outside, a
   thing of another database (a tenant's database names its accounts' things) *)
let outsides_of (k : kind) =
  Array.to_list (Array.of_seq (Seq.filter_map (fun f -> if f.typ = Value.Tlink && f.link = None then Some f.pname else None) (Array.to_seq k.fields)))

(* ---- values, between Cesia and the database ---- *)

let pow10 = Array.init 19 (fun i -> let r = ref 1 in for _ = 1 to i do r := !r * 10 done; !r)

(* a date is the seconds since 1970 in Cesia (sys.Now, std/date), the milliseconds in Cepheus; money a decimal of
   [scale] digits: a Float in Cesia, minor units in Cepheus *)
let to_cesia (typ : Value.typ) (x : Value.t) : C.value =
  match x with
  | Link i when i = min_int -> C.Missing (* Value.missing: an Optional's cell with no value *)
  | Int i | Link i -> Int i
  | Float f -> Float f
  | Bool b -> Bool b
  | Text s -> Text s
  | Date ms -> Float (float_of_int ms /. 1000.)
  | Money u -> (match typ with Tmoney s -> Float (float_of_int u /. float_of_int pow10.(s)) | _ -> Int u)

(* straight from an index word: no Value.t is made for an inline type *)
let of_word (v : Store.view) (typ : Value.typ) w : C.value =
  match typ with
  | Tint | Tlink -> Int w
  | Tbool -> Bool (w <> 0)
  | Tdate -> Float (float_of_int w /. 1000.)
  | Tmoney s -> Float (float_of_int w /. float_of_int pow10.(s))
  | Ttext -> Text (Store.text v w)
  | Tfloat -> to_cesia typ (Store.value v typ w)

let describe = function
  | C.Missing -> "missing" | Bool b -> string_of_bool b | Int i -> "the number " ^ string_of_int i
  | Float x -> "the number " ^ string_of_float x | Text s -> Printf.sprintf "the text %S" s | Handle (k, _) -> "a handle " ^ k
  | List _ -> "a list" | Map _ -> "a map" | Struct _ -> "a struct" | Function _ -> "a function" | Other _ -> "a value"

let[@inline never] of_cesia (pname : string) (typ : Value.typ) (x : C.value) : Value.t =
  let wrong what = refuse "invalid" "%s needs %s, not %s" pname what (describe x) in
  match typ, x with
  | Ttext, Text s -> Text s
  | Tint, Int i -> Int i
  | Tfloat, Float f -> Float f
  | Tfloat, Int i -> Float (float_of_int i)
  | Tbool, Bool b -> Bool b
  | Tlink, Int i -> Link i
  | Tdate, (Int _ | Float _) ->
    let s = match x with Int i -> float_of_int i | Float f -> f | _ -> 0. in
    (* its milliseconds an Int: |s| below max_int / 1000 s (146 million years) *)
    if Float.is_finite s && Float.abs s < float_of_int (max_int / 1000) then Date (Float.to_int (Float.round (s *. 1000.)))
    else wrong "a date in seconds since 1970"
  | Tmoney sc, Int i ->
    (* its minor units an Int, checked without [abs], which leaves the least Int negative *)
    let m = max_int / pow10.(sc) in
    if i > -m && i < m then Money (i * pow10.(sc)) else wrong "an amount that fits"
  | Tmoney sc, Float f ->
    let u = Float.round (f *. float_of_int pow10.(sc)) in
    if Float.is_finite u && Float.abs u < 4.6e18 then Money (Float.to_int u) else wrong "an amount that fits"
  | Ttext, _ -> wrong "a Text"
  | (Tint | Tlink), _ -> wrong "an Int"
  | Tfloat, _ -> wrong "a number"
  | Tbool, _ -> wrong "a Bool"
  | Tdate, _ -> wrong "a date in seconds since 1970"
  | Tmoney _, _ -> wrong "an amount"

(* A bound of Above, Below or Between, as a word of its property's type, rounded toward the inside of the range: the
   least word at or above a low bound (above it, for Above), the greatest at or below a high bound (below it, for
   Below). So a bound between two minor units (10.005 for cents, a fraction of a millisecond) keeps exactly the values
   inside it. A bound in floats, scaled to the unit, is the unit it is within 2^-50 of, relative: a decimal written to
   the unit, as 1.1 for cents, whose double times 100 is 110.00000000000001 (a double is within 2^-53 of its decimal,
   relative, and the product adds as much again), or a sum of a few. None: no word is inside (Above the largest Int,
   Below the least). *)
let range_bound (typ : Value.typ) (x : C.value) ~low ~strict =
  let whole w =
    if not strict then Some w
    else if low then (if w = max_int then None else Some (w + 1))
    else if w = min_int then None
    else Some (w - 1)
  in
  let scaled f u what =
    let p = f *. u in
    if not (Float.is_finite p && Float.abs p < 4.6e18) then refuse "invalid" "a range needs %s, not %s" what (describe x)
    else
      let r = Float.round p in
      if Float.abs (p -. r) <= Float.abs p *. 0x1p-50 then whole (Float.to_int r)
      else Some (Float.to_int (if low then Float.ceil p else Float.floor p))
  in
  match typ, x with
  | Tdate, Float f -> scaled f 1000. "a date in seconds since 1970"
  | Tmoney sc, Float f -> scaled f (float_of_int pow10.(sc)) "an amount that fits"
  | _ -> (match of_cesia "a range" typ x with Int w | Date w | Money w | Link w -> whole w | _ -> Some 0)

(* A bound of Above, Below or Between on a float, in IEEE 754's totalOrder (the order of Sort: -NaN, -infinity, ...,
   -0, +0, ..., +infinity, NaN): the float itself, or the next one in that order for Above, the one before for Below;
   None: none is past it. A float's place in that order is its bits, the negative ones' 63 low bits flipped. *)
let total_key f = let i = Int64.bits_of_float f in if Int64.compare i 0L < 0 then Int64.logxor i Int64.max_int else i
let of_total_key k = Int64.float_of_bits (if Int64.compare k 0L < 0 then Int64.logxor k Int64.max_int else k)
let least_float = of_total_key Int64.min_int and greatest_float = of_total_key Int64.max_int

let float_bound (x : C.value) ~low ~strict =
  let f = match of_cesia "a range" Tfloat x with Float f -> f | _ -> 0. in
  if not strict then Some f
  else
    let k = total_key f in
    if low then (if k = Int64.max_int then None else Some (of_total_key (Int64.succ k)))
    else if k = Int64.min_int then None
    else Some (of_total_key (Int64.pred k))

(* ---- databases: a connection's, or a fork ---- *)

type resolved = { ids : int array; typs : Value.typ array; slot : int array (* property id -> field, or -1 *) }

(* A view (At, Suppose) is a handle of its own on the same source: at a server, the id of the view its connection holds
   there ([vid], named in place of the database; 0: the database), read only for a past one ([vro]); in a fork, a
   fork of the view, read only for a past one ([fro]). A fork keeps its groups (History.kept) for its history, from its
   first history request or load on. *)
type source =
  | Server of { conn : Conn.t; mutable cdb : Client.db; dbname : string; vid : int; vro : bool }
  | Fork of {
      mutable fv : Store.view;
      mutable fhub : Live.hub option;  (* its watches, made at the first *)
      kept : History.kept;
      fro : bool;
    }

type db = {
  src : source;
  mutable resolved : resolved option array;  (* by kind *)
  mutable vocab : Cepheus_rdf_base.Rdf_kinds.vocab option;  (* RDF's, once set up in this database (Predicate, Thing) *)
}

(* closed ones are None: their numbers are never given again *)
let dbs : db table = table ()

let new_handle src = C.Handle ("cepheus.database", add dbs { src; resolved = [||]; vocab = None })

(* a fork's watches: each of its writes is a frame, durable at once (a fork has no disk) *)
let fork_hub = function
  | Fork f -> (match f.fhub with Some h -> h | None -> let h = Live.create f.fv ~tag:f.fv.group ~durable:f.fv.group in f.fhub <- Some h; h)
  | Server _ -> invalid_arg "fork_hub"

(* the database or view a request at the server names *)
let target = function Server s when s.vid > 0 -> s.vid | Server s -> s.cdb.handle | Fork _ -> invalid_arg "target"

let past_only = "a past view is read-only"

(* what a view does not do: it holds no file, declares no kind, sets no clock: its database does *)
let not_view name d =
  match d.src with
  | Server s when s.vid > 0 -> refuse "invalid" "%s: a view's kinds, files and clock are its database's: name the database" name
  | Fork f when f.fro -> refuse "invalid" "%s: %s" name past_only
  | _ -> ()

(* handles are never given twice: one no longer in the table was closed *)
let db_of ctx name = function
  | C.Handle ("cepheus.database", i) -> (
    match entry dbs i with Some d -> d | None -> refuse "closed" "this database was closed")
  | v -> C.need ctx name "a database, as cepheus.Connect or Fork gives it" v

(* a property of the database by its name: its id and type *)
let declared d pname =
  match d.src with
  | Server s -> List.find_map (fun (p, (x : Schema.prop)) -> if x.name = pname then Some (p, x) else None) s.cdb.props
  | Fork f -> (
    match Schema.by_name f.fv.schema pname with
    | Some p -> Option.map (fun (x : Schema.prop) -> p, x) (Schema.find f.fv.schema p)
    | None -> None)

let lookup d pname = match declared d pname with Some (p, (x : Schema.prop)) -> Some (p, x.typ) | None -> None

(* the ids of a kind's properties in a database, found once *)
let resolve_kind d (k : kind) =
  match if k.index < Array.length d.resolved then Array.unsafe_get d.resolved k.index else None with
  | Some r -> r
  | None ->
    let ids =
      Array.map
        (fun f ->
          match lookup d f.pname with
          | Some (p, t) when t = f.typ -> p
          | Some (_, t) -> refuse "invalid" "%s is a %s in this database, not a %s" f.pname (Value.typ_name t) (Value.typ_name f.typ)
          | None -> refuse "invalid" "%s is not declared in this database: give its kind to Connect (or Fork)" f.pname)
        k.fields
    in
    let slot = Array.make (1 + Array.fold_left max 0 ids) (-1) in
    Array.iteri (fun i p -> slot.(p) <- i) ids;
    let r = { ids; typs = Array.map (fun f -> f.typ) k.fields; slot } in
    if k.index >= Array.length d.resolved then begin
      let a = Array.make (kinds.count + 4) None in
      Array.blit d.resolved 0 a 0 (Array.length d.resolved);
      d.resolved <- a
    end;
    d.resolved.(k.index) <- Some r;
    r

(* a value of a property in database [d]: where a link goes, a property of a kind is its id there, so that OWL's axioms
   name properties ([d, owl/Property, Person.Advisor]) *)
let[@inline never] value_in d pname (typ : Value.typ) (x : C.value) : Value.t =
  match typ, x with
  | Tlink, C.Handle ("cepheus.property", p) -> (
    match entry properties p with Some (k, i) -> Link (resolve_kind d k).ids.(i) | None -> of_cesia pname typ x)
  | _ -> of_cesia pname typ x

(* the state to read in this program: a fork's, or a database followed here; None: read at the server *)
let local_state d =
  match d.src with
  | Fork f -> Some f.fv
  | Server s when s.vid > 0 -> None
  | Server s -> Client.local_view s.conn.Conn.cl s.cdb

let park ctx f = C.suspend ctx f

let server_error (r : Wire.reply) what =
  match r with Wire.Err e -> refuse e.code "%s" e.message | _ -> refuse "protocol" "an unexpected reply to %s" what

let commit ctx d ~by ~why ?(expire = []) ops =
  match d.src with
  | Fork { fro = true; _ } | Server { vro = true; _ } -> refuse "invalid" "%s" past_only
  | Fork _ when expire <> [] ->
    refuse "invalid" "a fork is no memory database of a server: Expire is for one (memory = true, or cepheus db add --memory)"
  | Fork f -> (
    let v = f.fv in
    match Resolve.resolve v ~n:(v.group + 1) ~time:(Disk.real.now ()) ~by ~why ops with
    | Ok (v', g, temps) ->
      f.fv <- v';
      History.keep f.kept g;
      Option.iter (fun h -> Live.frame h ~tag:v'.group [ g ] v'; Live.durable h v'.group) f.fhub;
      v'.group, temps
    | Error e -> let code, m = resolve_code e in refuse code "%s" m)
  | Server s -> (
    if s.conn.cl.spoken < 4 && Client.has_incr ops then refuse "invalid" "%s" Client.no_incr;
    if s.conn.cl.spoken < 8 && Client.needs_8 ops then refuse "invalid" "%s" (Client.no_delete s.conn.cl.spoken);
    if s.conn.cl.spoken < 12 && Client.needs_12 ops then refuse "invalid" "%s" (Client.no_erase s.conn.cl.spoken);
    if s.conn.cl.spoken < 13 && expire <> [] then refuse "invalid" "%s" (Client.no_expire s.conn.cl.spoken);
    match Conn.write (park ctx) s.conn ~db:(target d.src) ~by ~why ~expire ops with
    | Wire.Receipt r -> r.group, r.things
    | rep -> server_error rep "Write")

(* the program's shared connection as Client.declare_via's transport (the calling fiber parked at each round trip) *)
let conn_via ctx (conn : Conn.t) (cdb : Client.db) : Client.via =
  let read req = Conn.read (park ctx) conn req in
  let fail what = function
    | Wire.Err e -> Error { Client.code = e.code; message = e.message }
    | _ -> Error { Client.code = "protocol"; message = "an unexpected reply to " ^ what }
  in
  { vcall = read;
    vfind =
      (fun (db : Client.db) extra order query ->
        match read (Wire.Find { db = db.handle; query; select = Wire.Give [||]; extra; order; timeout = 0 }) with
        | Wire.Rows r -> Ok r.rows
        | r -> fail "Find" r);
    vwrite =
      (fun (db : Client.db) ~why ops -> match Conn.write (park ctx) conn ~db:db.handle ~by:0 ~why ops with Wire.Receipt _ -> Ok () | r -> fail "Write" r);
    vopen =
      (fun ~local:_ name ->
        match read (Wire.Open name) with
        | Wire.Opened o -> Ok { cdb with handle = o.db; group = o.group; props = o.props }
        | r -> fail "Open" r);
    vspoken = (fun () -> conn.cl.spoken) }

(* ---- RDF from Cesia: predicates (Predicate), things by IRI (Thing, IriOf), on the mapping of rdf/base/rdf_kinds.ml.
   A database's RDF vocabulary is set up once (setup_at: idempotent), read where the database is read here (a fork,
   or a server's database followed on its machine), else by questions to the server (Find, Open): a Raft cluster, a
   program on another host, a token of rights per kind. *)

(* an error of the RDF library as a message (Cepheus.message would link the engine's writer) *)
let rdf_message : Cepheus_rdf_base.Rdf_kinds.error_ -> string = function
  | Conflict m | Invalid m | Not_unique m | Damaged m | Io m | Busy m | Timeout m -> m
  | Closed -> "the database is closed"

let rdf_view name d =
  match local_state d with
  | Some v -> v
  | None -> refuse "remote" "%s reads where the database is read here (a fork, or the server's machine)" name

let rdf_backend ctx name d : Cepheus_rdf_base.Rdf_kinds.backend =
  let view () = rdf_view name d in
  let write ~why ops =
    match commit ctx d ~by:0 ~why ops with
    | group, things -> Ok { Cepheus_rdf_base.Rdf_kinds.group; things }
    | exception Refused (code, m) -> Error (match code with "conflict" -> Cepheus_rdf_base.Rdf_kinds.Conflict m | "unique" -> Not_unique m | _ -> Invalid m)
  in
  let rec declare props =
    match Resolve.declare (view ()) props with
    | Error m -> Error (Cepheus_rdf_base.Rdf_kinds.Invalid m)
    | Ok (ids, []) -> Ok ids
    | Ok (ids, ops) -> (match write ~why:"cepheus: declare" ops with Ok _ -> Ok ids | Error (Conflict _) -> declare props | Error e -> Error e)
  in
  { view; write; declare; define = (fun _ -> Error (Invalid "no rules here")) }

(* a thing's number in a Find's row *)
let thing_cell = function Value.Link e | Value.Int e -> Some e | _ -> None

(* the RDF reads of a database read at the server: each a Find of one pattern, the properties by name from an Open
   (once a [reads ()], when asked) *)
let rdf_server_reads ctx name d conn cdb dbname () : Cepheus_rdf_base.Rdf_kinds.reads =
  let find q =
    match Conn.read (park ctx) conn (Wire.Find { db = target d.src; query = q; select = Wire.Give [| 0 |]; extra = []; order = Question.Top.none; timeout = 0 }) with
    | Wire.Rows r -> r.rows
    | rep -> server_error rep name
  in
  let props =
    lazy
      (match (conn_via ctx conn cdb).vopen ~local:false dbname with
       | Ok db -> db.props
       | Error e -> refuse e.code "%s: %s" name e.message)
  in
  { things_with = (fun p x -> List.filter_map (fun r -> thing_cell r.(0)) (find { Query.vars = 1; where = [ { e = Var 0; p; v = Val x } ]; ranges = [] }));
    values_of = (fun e p -> List.map (fun r -> r.(0)) (find { Query.vars = 1; where = [ { e = Thing e; p; v = Var 0 } ]; ranges = [] }));
    property_named = (fun n -> List.find_map (fun (p, (q : Schema.prop)) -> if q.name = n then Some p else None) (Lazy.force props)) }

(* the reads, writes and declarations of RDF's vocabulary, a predicate's description and Thing: the state here, or
   the server's. A view declares nothing: its database's vocabulary, or an Error. *)
let rdf_remote ctx name d : Cepheus_rdf_base.Rdf_kinds.remote =
  match local_state d, d.src with
  | Some _, _ | None, Fork _ -> Cepheus_rdf_base.Rdf_kinds.remote_of (rdf_backend ctx name d)
  | None, Server s ->
    let b = rdf_backend ctx name d in
    let reads () = rdf_server_reads ctx name d s.conn s.cdb s.dbname () in
    let declare props =
      if s.vid > 0 then
        let r = reads () in
        match List.find_opt (fun (q : Schema.prop) -> r.property_named q.name = None) props with
        | Some q -> Error (Cepheus_rdf_base.Rdf_kinds.Invalid (Printf.sprintf "%s: a view declares nothing, and its database has no %s: declare it there" name q.name))
        | None -> Ok (List.map (fun (q : Schema.prop) -> Option.get (r.property_named q.name)) props)
      else
        match Client.declare_via (conn_via ctx s.conn s.cdb) s.dbname props with
        | Ok (cdb, ids) -> s.cdb <- cdb; d.resolved <- [||]; Ok ids
        | Error e -> Error (match e.code with "conflict" -> Cepheus_rdf_base.Rdf_kinds.Conflict e.message | _ -> Invalid e.message)
    in
    { reads; rwrite = b.write; rdeclare = declare }

let rdf_vocab ctx name d =
  match d.vocab with
  | Some vo -> vo
  | None -> (
    match Cepheus_rdf_base.Rdf_kinds.setup_at (rdf_remote ctx name d) with
    | Ok vo -> d.vocab <- Some vo; vo
    | Error e -> refuse "invalid" "%s: RDF's vocabulary: %s" name (rdf_message e))

(* the member descriptions of the predicates among [ks], declared already *)
let rdf_describe ctx name d (ks : kind array) =
  if Array.exists (fun k -> k.iri <> None) ks then begin
    let vo = rdf_vocab ctx name d in
    Array.iter
      (fun k ->
        match k.iri with
        | Some (pred, suffix) -> (
          match Cepheus_rdf_base.Rdf_kinds.describe_at (rdf_remote ctx name d) vo ~pred ~suffix with
          | Ok () -> ()
          | Error e -> refuse "invalid" "%s: %s" name (rdf_message e))
        | None -> ())
      ks
  end

(* a server's declarations through [via], the database's handle read again *)
let server_declare via dbname (ks : kind array) ~outside =
  let props = List.concat_map props_of (Array.to_list ks) and links = List.concat_map links_of (Array.to_list ks) in
  let withins = List.concat_map withins_of (Array.to_list ks) in
  let searches = List.concat_map searches_of (Array.to_list ks) in
  let keeps = List.concat_map keeps_of (Array.to_list ks) in
  let outside = if outside then List.concat_map outsides_of (Array.to_list ks) else [] in
  Client.declare_via ~links ~withins ~searches ~keeps ~outside via dbname props

(* ---- Connect ---- *)

(* cepheus://HOST:PORT/DATABASE, or ?socket=DIR for a Unix socket in another directory than /run/cepheus; several
   servers of one cluster separated by commas, cepheus://HOST1:PORT1,HOST2:PORT2/DATABASE, as libpq's multi-host
   strings: the connection goes to the one that takes writes and follows it (Client.seek); ?read=follower (with
   &socket=DIR if need be): its reads at any member of a Raft cluster, the first server that answers (Client.Follower) *)
let parse_url ctx url =
  let name = "cepheus.Connect" in
  let bad why =
    C.panic ctx (Printf.sprintf "%s: %S is not a database's address (%s): cepheus://host:port/database, or cepheus://host1:port1,host2:port2/database" name url why)
  in
  let pre = "cepheus://" in
  let lp = String.length pre in
  if String.length url <= lp || String.sub url 0 lp <> pre then bad "it starts with cepheus://";
  let rest = String.sub url lp (String.length url - lp) in
  let rest, query =
    match String.index_opt rest '?' with Some i -> String.sub rest 0 i, Some (String.sub rest (i + 1) (String.length rest - i - 1)) | None -> rest, None
  in
  let hostport, db =
    match String.index_opt rest '/' with Some i -> String.sub rest 0 i, String.sub rest (i + 1) (String.length rest - i - 1) | None -> bad "a database is named after /"
  in
  if not (Config.valid_name db) then bad "a database's name is small letters, digits, _ and -";
  let one hostport =
    match Config.host_port "the address" (if String.contains hostport ':' && not (String.ends_with ~suffix:"]" hostport) then hostport else hostport ^ ":7400") with
    | hp -> hp
    | exception Config.Bad _ -> bad "host:port"
  in
  let hosts = List.map one (String.split_on_char ',' hostport) in
  if List.length hosts > 16 then bad "16 servers at most";
  let socket = ref None and read = ref None in
  List.iter
    (fun q ->
      match String.index_opt q '=' with
      | Some i when String.sub q 0 i = "socket" && i + 1 < String.length q && !socket = None -> socket := Some (String.sub q (i + 1) (String.length q - i - 1))
      | Some i when String.sub q 0 i = "read" && !read = None -> (
        match String.sub q (i + 1) (String.length q - i - 1) with
        | "follower" -> read := Some Client.Follower
        | "leader" -> read := Some Client.Leader
        | _ -> bad "read=leader or read=follower")
      | _ -> bad "the parameters are socket=DIR and read=leader|follower")
    (match query with None | Some "" -> [] | Some q -> String.split_on_char '&' q);
  hosts, db, !socket, !read

(* is this host one of this machine's addresses? a UDP socket binds only to a local one *)
let is_local host =
  match Unix.getaddrinfo host "0" [ Unix.AI_SOCKTYPE Unix.SOCK_DGRAM ] with
  | exception Unix.Unix_error _ -> false
  | ais ->
    List.exists
      (fun (ai : Unix.addr_info) ->
        let s = Unix.socket ~cloexec:true ai.ai_family Unix.SOCK_DGRAM 0 in
        Fun.protect ~finally:(fun () -> Unix.close s) (fun () -> match Unix.bind s ai.ai_addr with () -> true | exception Unix.Unix_error _ -> false))
      ais

(* [f ()], blocking work, on a domain of its own while the calling fiber is parked; its exceptions come back here. If
   the fiber is cancelled meanwhile, the result is dropped by [drop] when it comes. *)
type 'a run = Waiting | Done of ('a, exn) result | Abandoned

let off_domain ctx f ~drop =
  let state = Atomic.make Waiting in
  match
    C.suspend ctx (fun resume ->
        ignore
          (Pool.spawn (fun () ->
               let r = try Ok (f ()) with e -> Error e in
               if Atomic.compare_and_set state Waiting (Done r) then resume ()
               else match r with Ok x -> drop x | Error _ -> ())))
  with
  | () -> ( match Atomic.get state with Done (Ok x) -> x | Done (Error e) -> raise e | Waiting | Abandoned -> assert false)
  | exception e ->
    (* cancelled: whatever comes later is dropped *)
    if not (Atomic.compare_and_set state Waiting Abandoned) then
      (match Atomic.get state with Done (Ok x) -> drop x | _ -> ());
    raise e

(* "auth: the token is unknown" from the client's Hello: its code, when it has one *)
let split_reason m =
  match String.index_opt m ':' with
  | Some i when List.mem (String.sub m 0 i) [ "auth"; "version"; "denied"; "too_many_connections"; "stopping" ] ->
    String.sub m 0 i, String.trim (String.sub m (i + 1) (String.length m - i - 1))
  | _ -> "unreachable", m

let connect ctx a =
  let name = "cepheus.Connect" in
  let url = text ctx name a.(0) in
  let ks = Array.map (item_of ctx name) (list_of ctx name a.(1)) in
  let token = Option.value (opt_text ctx name a.(2)) ~default:"" in
  let ca = opt_text ctx name a.(3) in
  let hosts, dbname, socket, url_read = parse_url ctx url in
  (* where the reads go: Connect's read, else the address's ?read=, else the leader *)
  let read =
    match if Array.length a > 4 then opt_text ctx name a.(4) else None with
    | Some "follower" -> Client.Follower
    | Some "leader" -> Client.Leader
    | Some x -> refuse "invalid" "%s: read is \"leader\" or \"follower\", not %S" name x
    | None -> Option.value url_read ~default:Client.Leader
  in
  let sock dir port = Filename.concat dir (Config.socket_name port) in
  (* each server through its Unix socket when it is on this machine (socket=DIR: there), else TLS *)
  let address (host, port) =
    match socket with
    | Some dir when List.length hosts = 1 || is_local host -> Client.Unix_socket (sock dir port)
    | None when Sys.file_exists (sock "/run/cepheus" port) && is_local host -> Client.Unix_socket (sock "/run/cepheus" port)
    | _ -> Client.Tcp (host, port)
  in
  let addresses = List.map address hosts in
  let address = List.hd addresses in
  let tcp = List.find_map (function Client.Tcp (h, _) -> Some h | Client.Unix_socket _ -> None) addresses in
  Option.iter (C.need_read ctx) ca;
  let outside = Array.length a > 5 && bool ctx name a.(5) in
  (* the handshake, the declarations (a write: an fsync) and the Opens wait at the server: in a domain of their own,
     the calling fiber parked meanwhile, so that the program's other fibers run (a silent peer holds only this call,
     for the handshake's time) *)
  let made () =
    let cl =
      match tcp, ca with
      | Some host, None -> refuse "invalid" "%s is reached over the network: give the cluster's certificate authority, ca = \"/etc/cepheus/ca.pem\"" host
      | _ -> (
        match Client.connect ~program:"cesia" ?ca ~also:(List.tl addresses) ~read address token with
        | Ok cl -> cl
        | Error m -> (
          match split_reason m with
          | "unreachable", m ->
            let where = String.concat ", " (List.map Client.string_of_address addresses) in
            refuse "unreachable" "no Cepheus server answers at %s: %s" where m
          | code, m -> refuse code "%s" m))
    in
    let fail code m = Client.close cl; refuse code "%s" m in
    (* declare reads the schema at the server, and opens the database to read it here once it wrote *)
    let cdb =
      match server_declare (Client.via_of cl) dbname ks ~outside with
      | Ok (db, _) when db.wants_local -> db
      | Ok _ -> (match Client.open_db cl dbname with Ok d -> d | Error e -> fail e.code e.message)
      | Error e -> fail e.code e.message
      | exception Client.Broken m -> fail "unreachable" ("the server stopped answering: " ^ m)
    in
    cl, cdb
  in
  match off_domain ctx made ~drop:(fun (cl, _) -> Client.close cl) with
  | cl, cdb -> (
    let conn = Conn.start cl in
    let h = new_handle (Server { conn; cdb; dbname; vid = 0; vro = false }) in
    match rdf_describe ctx name (db_of ctx name h) ks with
    | () -> C.ok ctx h
    | exception e ->
      (* what Connect opened is closed: the program gets no handle to close *)
      (match h with C.Handle (_, i) -> dbs.items.(i) <- None | _ -> ());
      Conn.close conn;
      (match e with Refused (code, m) -> failure ctx code m | e -> raise e))
  | exception Refused (code, m) -> failure ctx code m

(* ---- Get ---- *)

(* an array of [n] Missing, made inline up to 6 (Array.make calls C) *)
let missing n =
  match n with
  | 1 -> [| C.Missing |]
  | 2 -> [| C.Missing; C.Missing |]
  | 3 -> [| C.Missing; C.Missing; C.Missing |]
  | 4 -> [| C.Missing; C.Missing; C.Missing; C.Missing |]
  | 5 -> [| C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |]
  | 6 -> [| C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |]
  | n -> Array.make n C.Missing

(* a kind's map of a thing, from its facts given by [iter] as (field, value); a field of many values is a list;
   missing when it has none of the kind's facts *)
let record_of ctx (k : kind) iter =
  let n = Array.length k.fields in
  let vals = missing n and found = ref false in
  if not k.has_many then iter (fun i x -> found := true; Array.unsafe_set vals i x)
  else begin
    let many = Array.make n [] in
    iter (fun i x -> found := true; if k.fields.(i).many then many.(i) <- x :: many.(i) else vals.(i) <- x);
    Array.iteri (fun i f -> if f.many then vals.(i) <- C.list ctx (Array.of_list (List.rev many.(i)))) k.fields
  end;
  if !found then C.record ctx k.fkeys vals else C.Missing

(* a thing read as its class's representative, as Cepheus.get reads it (the facts of things the rules made the same are
   kept on one of them): the server's Get does the same *)
let get_thing ctx d (k : kind) thing =
  let r = resolve_kind d k in
  let slot = r.slot and typs = r.typs in
  let ns = Array.length slot in
  match local_state d with
  | Some v -> (
    try
      record_of ctx k (fun f ->
          Store.iter_facts v (Query.rep v thing) (fun p w ->
              if p < ns then begin
                let i = Array.unsafe_get slot p in
                if i >= 0 && not (Schema.retired v.schema p) then f i (of_word v (Array.unsafe_get typs i) w)
              end))
    with Pages.Unreadable m -> refuse "damaged" "%s" m)
  | None -> (
    match d.src with
    | Fork _ -> assert false
    | Server s -> (
      match Conn.read (park ctx) s.conn (Wire.Get { db = target d.src; thing }) with
      | Wire.Facts fs ->
        record_of ctx k (fun f ->
            List.iter (fun (p, x) -> if p < ns then (let i = slot.(p) in if i >= 0 then f i (to_cesia typs.(i) x))) fs.facts)
      | rep -> server_error rep "Get"))

let get ctx a =
  let name = "cepheus.Get" in
  try
    let d = db_of ctx name a.(0) in
    let k = kind_of ctx name a.(1) in
    C.ok ctx (get_thing ctx d k (int ctx name a.(2)))
  with Refused (code, m) -> failure ctx code m

(* ---- writing ---- *)

let receipt_keys = C.keys [| "Group"; "Things" |]

(* a kind's fields, as a map, into operations on [thing] *)
let field_ops ctx name d (k : kind) thing fields ~update =
  let r = resolve_kind d k in
  let m = map_of ctx name fields in
  let given = C.fields k.fkeys m in
  let ops = ref [] in
  Array.iteri
    (fun i (f : field) ->
      match given.(i) with
      | C.Missing -> ()
      | x when f.many ->
        if update then refuse "invalid" "%s holds several values: change them with Write, Add and Retract" f.pname;
        let xs = match x with C.List l -> Array.init (C.length l) (C.item ctx l) | x -> [| x |] in
        Array.iter (fun x -> ops := Resolve.Add (thing, r.ids.(i), value_in d f.pname f.typ x) :: !ops) xs
      | x -> ops := Resolve.Add (thing, r.ids.(i), value_in d f.pname f.typ x) :: !ops)
    k.fields;
  (* a field the kind does not have is a mistake of the program, said rather than dropped *)
  Array.iter
    (fun n -> if not (Array.exists (fun f -> f.fname = n) k.fields) then refuse "invalid" "the kind %s has no field %s" k.kname n)
    (C.names m);
  List.rev !ops

(* a time to live in seconds: an Int, or missing for none *)
let seconds ctx name = function
  | C.Missing -> None
  | v -> Some (int ctx name v)

(* Insert(kind, fields, db, by, why[, expire]): [expire] seconds, the new thing's time to live (a memory database's) *)
let insert ctx a =
  let name = "cepheus.Insert" in
  try
    let d = db_of ctx name a.(0) in
    let k = kind_of ctx name a.(1) in
    let ops = field_ops ctx name d k (-1) a.(2) ~update:false in
    if ops = [] then refuse "invalid" "Insert needs at least one field of %s" k.kname;
    let expire = match seconds ctx name (if Array.length a > 5 then a.(5) else C.Missing) with Some s -> [ -1, s ] | None -> [] in
    let _, things = commit ctx d ~by:(int ctx name a.(3)) ~why:(text ctx name a.(4)) ~expire ops in
    C.ok ctx (Int (List.assoc (-1) things))
  with Refused (code, m) -> failure ctx code m

(* Expire(db, id, seconds): the thing's time to live in a memory database (Redis's EXPIRE), gone from every answer
   once it passed; a negative number takes it away (PERSIST). An Ok of missing. *)
let expire ctx a =
  let name = "cepheus.Expire" in
  try
    let d = db_of ctx name a.(0) in
    let thing = int ctx name a.(1) in
    if thing <= 0 then refuse "invalid" "Expire needs the id of a thing, not %d" thing;
    let s = int ctx name a.(2) in
    ignore (commit ctx d ~by:0 ~why:"" ~expire:[ thing, s ] []);
    C.ok ctx C.Missing
  with Refused (code, m) -> failure ctx code m

(* AddDatabase(db, name, memory), DropDatabase(db, name, force): a database added to or dropped from the server of
   [db]'s connection while it runs (an admin token; Net's "db add", "db drop"). An Ok of missing. *)
let admin_db ctx name what d =
  let conn, _ = match d.src with Server s -> s.conn, s.cdb | Fork _ -> refuse "invalid" "%s: a fork is no server" name in
  match Conn.call (park ctx) conn (Wire.Admin what) with
  | Wire.Status _ -> C.ok ctx C.Missing
  | rep -> server_error rep name

let add_database ctx a =
  let name = "cepheus.AddDatabase" in
  try
    let d = db_of ctx name a.(0) in
    let n = text ctx name a.(1) in
    if not (Config.valid_name n) then refuse "invalid" "a database's name is of lower-case letters, digits, '_' and '-', 64 at most";
    admin_db ctx name ("db add " ^ n ^ if bool ctx name a.(2) then " memory" else "") d
  with Refused (code, m) -> failure ctx code m

let drop_database ctx a =
  let name = "cepheus.DropDatabase" in
  try
    let d = db_of ctx name a.(0) in
    let n = text ctx name a.(1) in
    if not (Config.valid_name n) then refuse "invalid" "a database's name is of lower-case letters, digits, '_' and '-', 64 at most";
    admin_db ctx name ("db drop " ^ n ^ if bool ctx name a.(2) then " force" else "") d
  with Refused (code, m) -> failure ctx code m

(* ClusterAdd(db, address), ClusterRemove(db, name): a Raft cluster's member added (as a learner, a voter once it
   caught up) or removed (cepheus cluster add, remove; an admin token; the leader does it, the connection moves there);
   an Ok of a map of what the server says. ClusterStatus(db): the members as the connected server sees them, an Ok of
   a map ("member.NAME": "voter, leader, peer HOST:PORT, ...") *)
let admin_lines ctx name what d =
  let conn = match d.src with Server s -> s.conn | Fork _ -> refuse "invalid" "%s: a fork is no server" name in
  match Conn.call (park ctx) conn (Wire.Admin what) with
  | Wire.Status l -> C.ok ctx (C.record ctx (C.keys (Array.of_list (List.map fst l))) (Array.of_list (List.map (fun (_, v) -> C.Text v) l)))
  | rep -> server_error rep name

let cluster_add ctx a =
  let name = "cepheus.ClusterAdd" in
  try
    let d = db_of ctx name a.(0) in
    let address = text ctx name a.(1) in
    (match Config.host_port "the address" address with _ -> () | exception Config.Bad m -> refuse "invalid" "%s: %s" name m);
    admin_lines ctx name ("cluster add " ^ address) d
  with Refused (code, m) -> failure ctx code m

let cluster_remove ctx a =
  let name = "cepheus.ClusterRemove" in
  try
    let d = db_of ctx name a.(0) in
    let member = text ctx name a.(1) in
    if not (Config.valid_name member) then refuse "invalid" "%s: %S is not a member's name" name member;
    admin_lines ctx name ("cluster remove " ^ member) d
  with Refused (code, m) -> failure ctx code m

let cluster_status ctx a =
  let name = "cepheus.ClusterStatus" in
  try admin_lines ctx name "cluster status" (db_of ctx name a.(0)) with Refused (code, m) -> failure ctx code m

(* the databases of the server, open and closed, each with its state, last use, size and last backup (an admin token) *)
let list_databases ctx a =
  let name = "cepheus.ListDatabases" in
  try admin_lines ctx name "db list details" (db_of ctx name a.(0)) with Refused (code, m) -> failure ctx code m

let update ctx a =
  let name = "cepheus.Update" in
  try
    let d = db_of ctx name a.(0) in
    let k = kind_of ctx name a.(1) in
    let thing = int ctx name a.(2) in
    if thing <= 0 then refuse "invalid" "Update needs the id of a thing, not %d" thing;
    let ops = field_ops ctx name d k thing a.(3) ~update:true in
    if ops = [] then refuse "invalid" "Update needs at least one field of %s" k.kname;
    let group, _ = commit ctx d ~by:(int ctx name a.(4)) ~why:(text ctx name a.(5)) ops in
    C.ok ctx (Int group)
  with Refused (code, m) -> failure ctx code m

let op_keys = C.keys [| "Op"; "Thing"; "Property"; "Value"; "Into" |]

let write ctx a =
  let name = "cepheus.Write" in
  try
    let d = db_of ctx name a.(0) in
    let what = "an operation, as cepheus.Add, Retract, Expect or Incr makes it" in
    let op v =
      match C.fields op_keys (map_of ctx name v) with
      | [| Text o; thing; prop; x; into |] -> (
        let thing = int ctx name thing in
        let k, i = property_of ctx name prop in
        let f = k.fields.(i) in
        let p = (resolve_kind d k).ids.(i) in
        match o with
        | "add" -> Resolve.Add (thing, p, value_in d f.pname f.typ x)
        | "retract" -> Resolve.Retract (thing, p, value_in d f.pname f.typ x)
        | "expect" -> Resolve.Expect (thing, p, if x = C.Missing then None else Some (value_in d f.pname f.typ x))
        | "incr" ->
          (* into: [thing, property], or missing *)
          let into =
            match into with
            | C.Missing -> None
            | C.List l when C.length l = 2 ->
              let t = int ctx name (C.item ctx l 0) in
              let k', i' = property_of ctx name (C.item ctx l 1) in
              Some (t, (resolve_kind d k').ids.(i'))
            | v -> C.need ctx name "Incr's into: [thing, property], as [cepheus.New(1), Invoice.Number]" v
          in
          Resolve.Incr (thing, p, int ctx name x, into)
        | _ -> C.need ctx name what v)
      | _ -> C.need ctx name what v
    in
    let ops = Array.to_list (Array.map op (list_of ctx name a.(1))) in
    if ops = [] then refuse "invalid" "a group needs at least one operation";
    let group, things = commit ctx d ~by:(int ctx name a.(2)) ~why:(text ctx name a.(3)) ops in
    let things = List.sort compare (List.map (fun (t, e) -> -t, e) things) in
    C.ok ctx (C.record ctx receipt_keys [| Int group; C.list ctx (Array.of_list (List.map (fun (_, e) -> C.Int e) things)) |])
  with Refused (code, m) -> failure ctx code m

(* ---- files: a file kind's things, their bytes in the server's vault ---- *)

let file_fields = [ "Name", Value.Ttext; "Size", Value.Tint; "Type", Value.Ttext; "Owner", Value.Tlink; "Content", Value.Ttext ]

(* the field of this name of a file kind (cepheus.Files made it): its index *)
let file_field ctx name (k : kind) f =
  let ok = List.for_all (fun (n, t) -> Array.exists (fun (x : field) -> x.fname = n && x.typ = t && not x.many) k.fields) file_fields in
  if not ok then C.panic ctx (Printf.sprintf "%s: %s is not a kind of files: make it with cepheus.Files(%S)" name k.kname k.kname);
  let rec find i = if k.fields.(i).fname = f then i else find (i + 1) in
  find 0

let server_of name d =
  not_view name d;
  match d.src with Server s -> s.conn, s.cdb | Fork _ -> refuse "invalid" "%s: a fork holds no file: files are kept in a server's vault" name

let put ctx a =
  let name = "cepheus.Put" in
  try
    let d = db_of ctx name a.(0) in
    let k = kind_of ctx name a.(1) in
    ignore (file_field ctx name k "Content");
    let fname = text ctx name a.(2) and data = text ctx name a.(3) and typ = text ctx name a.(4) in
    let owner = match a.(5) with C.Missing -> 0 | x -> int ctx name x in
    let cold = bool ctx name a.(6) and by = int ctx name a.(7) and why = text ctx name a.(8) in
    if owner < 0 then refuse "invalid" "an owner is the id of a thing, not %d" owner;
    let conn, cdb = server_of name d in
    ignore (resolve_kind d k);
    match Conn.put (park ctx) conn ~db:cdb.handle ~kind:k.kname ~name:fname ~typ ~owner ~cold ~by ~why data with
    | Wire.Receipt r -> C.ok ctx (Int (List.assoc (-1) r.things))
    | rep -> server_error rep "Put"
  with Refused (code, m) -> failure ctx code m

let read ctx a =
  let name = "cepheus.Read" in
  try
    let d = db_of ctx name a.(0) in
    let k = kind_of ctx name a.(1) in
    let content = file_field ctx name k "Content" in
    let thing = int ctx name a.(2) and from = int ctx name a.(3) in
    let len = match a.(4) with C.Missing -> -1 | x -> int ctx name x in
    if thing <= 0 then refuse "invalid" "Read needs the id of a thing, not %d" thing;
    if from < 0 || len < -1 then refuse "invalid" "a range of a file starts at 0 or after and has a length of 0 or more";
    let conn, cdb = server_of name d in
    let prop = (resolve_kind d k).ids.(content) in
    match Conn.read (park ctx) conn (Wire.Load { db = cdb.handle; thing; prop; from; len }) with
    | Wire.Data b -> C.ok ctx (Text b)
    | rep -> server_error rep "Read"
  with Refused (code, m) -> failure ctx code m

(* a thing of a kind deleted: the operation Delete, at the writer (its facts of the kind, and the links that name the
   kind followed); a file's facts retracted, its Content expected unchanged, as before: its bytes stay where the history
   cites them *)
let is_files (k : kind) = List.for_all (fun (n, t) -> Array.exists (fun (x : field) -> x.fname = n && x.typ = t && not x.many) k.fields) file_fields

let delete ctx a =
  let name = "cepheus.Delete" in
  try
    let d = db_of ctx name a.(0) in
    let k = kind_of ctx name a.(1) in
    let thing = int ctx name a.(2) in
    if thing <= 0 then refuse "invalid" "Delete needs the id of a thing, not %d" thing;
    if not (is_files k) then begin
      ignore (resolve_kind d k);
      let group, _ = commit ctx d ~by:(int ctx name a.(3)) ~why:(text ctx name a.(4)) [ Resolve.Delete (thing, k.kname) ] in
      C.ok ctx (Int group)
    end
    else
    let content = file_field ctx name k "Content" in
    let conn, cdb = server_of name d in
    let r = resolve_kind d k in
    match Conn.read (park ctx) conn (Wire.Get { db = cdb.handle; thing }) with
    | Wire.Facts fs -> (
      let mine = List.filter (fun (p, _) -> Array.mem p r.ids) fs.facts in
      match List.assoc_opt r.ids.(content) mine with
      | None -> refuse "missing" "thing %d is not a file of the kind %s" thing k.kname
      | Some c ->
        let ops = Resolve.Expect (thing, r.ids.(content), Some c) :: List.map (fun (p, x) -> Resolve.Retract (thing, p, x)) mine in
        let group, _ = commit ctx d ~by:(int ctx name a.(3)) ~why:(text ctx name a.(4)) ops in
        C.ok ctx (Int group))
    | rep -> server_error rep "Delete"
  with Refused (code, m) -> failure ctx code m

(* Erase(owner, db): the owner's vault key destroyed. Erase(thing, db, kind): the operation Erase, at the writer (a
   Delete whose things are erased: their facts of the kind leave the history at the next compaction, and the server
   destroys the vault key of each that owns files) *)
let erase ctx a =
  let name = "cepheus.Erase" in
  try
    let d = db_of ctx name a.(0) in
    let owner = int ctx name a.(1) in
    match if Array.length a > 2 then a.(2) else C.Missing with
    | C.Missing -> (
      if owner <= 0 then refuse "invalid" "Erase needs an owner, the id of a thing, not %d: the database's own key is never erased" owner;
      let conn, cdb = server_of name d in
      match Conn.call (park ctx) conn (Wire.Erase { db = cdb.handle; owner }) with
      | Wire.Erased -> C.ok ctx C.Missing
      | rep -> server_error rep "Erase")
    | kv ->
      let k = kind_of ctx name kv in
      if owner <= 0 then refuse "invalid" "Erase needs the id of a thing, not %d" owner;
      ignore (resolve_kind d k);
      let by = if Array.length a > 3 then int ctx name a.(3) else 0 and why = if Array.length a > 4 then text ctx name a.(4) else "" in
      let group, _ = commit ctx d ~by ~why [ Resolve.Erase (owner, k.kname) ] in
      C.ok ctx (Int group)
  with Refused (code, m) -> failure ctx code m

(* ---- Find: a question as data, its variables the handles "cepheus.variable" ---- *)

let variables ctx a =
  let n = int ctx "cepheus.Find" a.(0) in
  C.list ctx (Array.init n (fun k -> C.Handle ("cepheus.variable", k)))

(* a formula as the package formula makes it: a value, a variable, or a call, a name or a lambda *)
let bind_keys = C.keys [| "Bind"; "Expr"; "Error" |]
let test_keys = C.keys [| "Test" |]
let call_keys = C.keys [| "Call"; "Args" |]
let name_keys = C.keys [| "Name" |]
let lambda_keys = C.keys [| "Lambda"; "Body" |]
let over_keys = C.keys [| "Over"; "Fn" |]

(* the expression of a formula, its variables numbered by [var] *)
let rec expr_of ctx name (var : C.value -> int option) v : Expr.t =
  match var v with
  | Some j -> Expr.Var j
  | None -> (
    let what = "a formula: a value, a variable, or formula.Call, formula.Name or formula.Lambda" in
    match v with
    | C.Missing -> Expr.Blank
    | C.Int n -> Lit (Value.Int n, Value.Tint)
    | C.Float f -> Lit (Float f, Tfloat)
    | C.Text t -> Lit (Text t, Ttext)
    | C.Bool b -> Lit (Bool b, Tbool)
    | C.Map m | C.Struct m -> (
      match C.fields call_keys m, C.fields name_keys m, C.fields lambda_keys m with
      | [| C.Text f; args |], _, _ ->
        let args = match args with C.List l -> List.init (C.length l) (C.item ctx l) | C.Missing -> [] | v -> C.need ctx name "a list of arguments for formula.Call" v in
        Call (String.uppercase_ascii f, List.map (expr_of ctx name var) args)
      | _, [| C.Text n |], _ -> Name n
      | _, _, [| C.List ps; body |] ->
        let ps = List.init (C.length ps) (fun i -> match C.item ctx ps i with C.Text n -> n | v -> C.need ctx name "a parameter's name for formula.Lambda" v) in
        Lambda (ps, expr_of ctx name var body)
      | _ -> C.need ctx name what v)
    | v -> C.need ctx name what v)

(* a Bind or a Test of a Where: a rule's, a question's *)
let is_step = function
  | C.Map m | C.Struct m -> (match C.fields bind_keys m, C.fields test_keys m with [| C.Missing; _; _ |], [| C.Missing |] -> false | _ -> true)
  | _ -> false

(* a formula's variables numbered again *)
let rec renumber r (e : Expr.t) : Expr.t =
  match e with
  | Var j -> Var (r j)
  | Call (f, args) -> Call (f, List.map (renumber r) args)
  | Lambda (ps, b) -> Lambda (ps, renumber r b)
  | Lit _ | Blank | Name _ -> e

(* a program's value as a formula's: a number, a text or a bool (a cell of a Bind's column, a variable of Evaluate) *)
let any_value ctx name : C.value -> Value.t = function
  | C.Int n -> Int n
  | C.Float f -> Float f
  | C.Text t -> Text t
  | C.Bool b -> Bool b
  | v -> C.need ctx name "a number, a text or a bool" v

let question_keys = C.keys [| "Where"; "Give"; "Sort"; "Limit"; "After"; "Each" |]
let desc_keys = C.keys [| "Desc" |]
let op_keys = C.keys [| "Not"; "Or"; "And"; "In"; "Values"; "Prefix"; "Text" |]
let less_keys = C.keys [| "Less"; "Than"; "Equal" |]
let optional_keys = C.keys [| "Optional" |]
let match_keys = C.keys [| "Match"; "Fields"; "Query"; "Score" |]
let range_keys = C.keys [| "Range"; "Low"; "High"; "Open" |]
let aggregate_keys = C.keys [| "Sum"; "Min"; "Max"; "Count" |]

(* the aggregates of reports (protocol 9) and Trunc, as the package's functions make them *)
let report_keys = C.keys [| "Avg"; "Count"; "Values"; "Quantile"; "At"; "Discrete"; "Variance"; "Stddev"; "Population"; "Trunc"; "Unit"; "Zone" |]

(* the windows (protocol 10), as the package's Running, Rank and Prev make them *)
let window_keys = C.keys [| "Running"; "Last"; "Rank"; "Dense"; "Prev"; "Back" |]

(* a field of Give: a variable, an aggregate, a date truncated (a key, computed: Ask.Trunc), or a window, whose
   columns are fields of Give (their places in it), made columns of the answer once they are known *)
type column = Var of int | Agg of Wire.agg | Trunc of int * string * string | Win of Wire.window

(* the variable of a column, if it has one *)
let col_var = function Var j | Trunc (j, _, _) -> Some j | Agg a -> Agg.var_of a | Win _ -> None

(* a column with its variable renumbered *)
let col_map f = function
  | Var j -> Var (f j)
  | Trunc (j, u, z) -> Trunc (f j, u, z)
  | Win w -> Win w
  | Agg a ->
    Agg
      (match a with
       | Wire.Count -> Count | Sum x -> Sum (f x) | Min x -> Min (f x) | Max x -> Max (f x) | Avg x -> Avg (f x)
       | Distinct x -> Distinct (f x) | Values x -> Values (f x) | Quantile (x, p, d) -> Quantile (f x, p, d)
       | Variance (x, b) -> Variance (f x, b) | Stddev (x, b) -> Stddev (f x, b))

(* a question as the program gives it: its patterns and ranges, its select, and for each field of Give its name, its
   column in the answer and its type *)
type question = {
  query : Query.t;
  extra : Question.Ask.item list;  (* Not, Or and In *)
  select : Wire.select;
  qkeys : C.keys;
  at : int array;
  typs : Value.typ array;
  order : Question.Top.order;
  ren : int array;  (* each variable's number in [query], -1 when left out (in no item) *)
  lists : bool array;  (* the fields of Give that are Values: lists *)
}

let question ?(uses = []) ctx name d qv nvars =
    let q = map_of ctx name qv in
    let where, give, sort, limit, after, each =
      match C.fields question_keys q with
      | [| C.List w; (C.Map g | C.Struct g); sort; limit; after; each |] -> Array.init (C.length w) (C.item ctx w), g, sort, limit, after, each
      | _ -> C.need ctx name "a question {Where: [patterns], Give: {Name: variable}}" qv
    in
    let var = function C.Handle ("cepheus.variable", k) when k < nvars -> Some k | _ -> None in
    let vtyp = Array.make nvars None in
    let what = "a pattern [thing, property, value], or Above, Below, Between, In, Prefix, Less, LessOrEqual, Not, Or, Optional or Match" in
    let pattern_of l =
      let e = C.item ctx l 0 and p = C.item ctx l 1 and x = C.item ctx l 2 in
      let k, i = property_of ctx name p in
      let f = k.fields.(i) in
      let pid = (resolve_kind d k).ids.(i) in
      let e = match var e, e with Some j, _ -> vtyp.(j) <- Some Value.Tlink; Query.Var j | None, C.Int t -> Query.Thing t | _ -> C.need ctx name "a variable or a thing's id first in a pattern" e in
      let x = match var x with Some j -> vtyp.(j) <- Some f.typ; Query.Var j | None -> Query.Val (value_in d f.pname f.typ x) in
      { Query.e; p = pid; v = x }
    in
    (* a list's items; Not, Or and And give their four arguments, those left out missing *)
    let list_of v = match v with C.List l -> List.filter (fun x -> x <> C.Missing) (List.init (C.length l) (C.item ctx l)) | C.Missing -> [] | v -> C.need ctx name "a list" v in
    (* patterns first, nested ones too: they give the variables their types, which ranges and In need *)
    (* a Match's fields: a field, or a list of fields and [field, weight] pairs; its property ids and weights *)
    let match_fields v =
      let one x =
        match x with
        | C.List l when C.length l = 2 -> (
          let k, i = property_of ctx name (C.item ctx l 0) in
          let w = match C.item ctx l 1 with C.Int n -> float_of_int n | C.Float f -> f | v -> C.need ctx name "a weight, a number above 0, as [Invoice.Title, 2]" v in
          (resolve_kind d k).ids.(i), w)
        | x -> let k, i = property_of ctx name x in (resolve_kind d k).ids.(i), 1.
      in
      match v with C.List l -> List.init (C.length l) (fun i -> one (C.item ctx l i)) | x -> [ one x ]
    in
    let is_match m = match C.fields match_keys m with [| C.Missing; _; _; _ |] -> false | _ -> true in
    (* a Bind's variables, its value's and its error's: columns of values (Ask.formula_rows), whatever their type *)
    let computed = Array.make nvars false in
    let rec walk item =
      match item with
      | (C.Map m | C.Struct m) when is_step item -> (
        match C.fields bind_keys m with
        | [| x; _; err |] ->
          List.iter (fun v -> match var v with Some j -> vtyp.(j) <- Some Value.Ttext; computed.(j) <- true | None -> ()) [ x; err ]
        | _ -> ())
      | (C.Map m | C.Struct m) when is_match m -> (
        match C.fields match_keys m with
        | [| x; _; _; sc |] ->
          (match var x with Some j -> vtyp.(j) <- Some Value.Tlink | None -> ());
          (match var sc with Some j -> vtyp.(j) <- Some (Value.Tmoney Fulltext.score_digits) | None -> ())
        | _ -> ())
      | C.List l when C.length l = 3 -> ignore (pattern_of l)
      | (C.Map m | C.Struct m) when (match C.fields optional_keys m with [| C.List l |] -> C.length l = 3 | _ -> false) ->
        (match C.fields optional_keys m with [| C.List l |] -> ignore (pattern_of l) | _ -> ())
      | C.Map m | C.Struct m -> (
        match C.fields op_keys m with
        | [| n; o; a; _; _; _; _ |] -> List.iter walk (list_of n @ list_of a); List.iter walk (list_of o)
        | _ -> ())
      | _ -> ()
    in
    Array.iter walk where;
    let range_of m =
      match C.fields range_keys m with
      | [| x; lo; hi; strict |] -> (
        match var x with
        | Some j -> (
          match vtyp.(j) with
          | Some ((Tint | Tdate | Tmoney _ | Tlink) as t) ->
            (* Above and Below are strict; each bound rounded toward the inside of the range; no word inside, an empty
               range. A thing's bounds are ids (Ints), the order of Sort on things: the join reads its things from the
               range's first (Query) *)
            let lo = if lo = C.Missing then Some min_int else range_bound t lo ~low:true ~strict:(strict = C.Text "low") in
            let hi = if hi = C.Missing then Some max_int else range_bound t hi ~low:false ~strict:(strict = C.Text "high") in
            let lo, hi = match lo, hi with Some lo, Some hi -> lo, hi | _ -> 1, 0 in
            let mk w = match t with Tdate -> Value.Date w | Tmoney _ -> Money w | Tlink -> Link w | _ -> Int w in
            j, mk lo, mk hi
          | Some Tfloat ->
            (* in totalOrder; Above and Below strict, the next float past the bound; none past it, an empty range *)
            let lo = if lo = C.Missing then Some least_float else float_bound lo ~low:true ~strict:(strict = C.Text "low") in
            let hi = if hi = C.Missing then Some greatest_float else float_bound hi ~low:false ~strict:(strict = C.Text "high") in
            let lo, hi = match lo, hi with Some lo, Some hi -> lo, hi | _ -> greatest_float, least_float in
            j, Value.Float lo, Value.Float hi
          | Some t -> refuse "invalid" "Above, Below and Between are for ints, floats, dates, money and things, not a %s" (Value.typ_name t)
          | None -> refuse "invalid" "a variable of Above, Below or Between appears in no pattern")
        | None -> C.need ctx name "a variable first in Above, Below or Between" x)
      | _ -> C.need ctx name what (C.Map m)
    in
    (* an item: [top] at the top of Where; [alt] an alternative of Or, which And may write *)
    let rec item_of ~top ~alt it : Question.Ask.item list =
      match it with
      | (C.Map m | C.Struct m) when is_step it -> (
        if not top then refuse "invalid" "%s" Question.Ask.formula_top;
        match C.fields bind_keys m, C.fields test_keys m with
        | [| x; e; err |], [| C.Missing |] -> (
          let error = match err with C.Missing -> None | v -> (match var v with Some k -> Some k | None -> C.need ctx name "a variable for formula.Bind's error" v) in
          match var x with
          | Some j -> [ Question.Ask.Bind (j, error, expr_of ctx name var e) ]
          | None -> C.need ctx name "a variable first in formula.Bind" x)
        | _, [| e |] -> [ Question.Ask.Test (expr_of ctx name var e) ]
        | _ -> C.need ctx name "formula.Bind or formula.Test" it)
      | (C.Map m | C.Struct m) when is_match m -> (
        if not top then refuse "invalid" "Match is at the top of Where: no Match inside Not or Or";
        match C.fields match_keys m with
        | [| x; fs; C.Text q; sc |] -> (
          match var x with
          | Some j ->
            (* the score: the program's variable, numbered with the computed ones below (Ask.computed) *)
            let s = match sc with C.Missing -> -1 | v -> (match var v with Some k -> k | None -> C.need ctx name "a variable for Match's score" v) in
            [ Question.Ask.Match (s, j, match_fields fs, q) ]
          | None -> C.need ctx name "a variable first in Match" x)
        | [| _; _; v; _ |] -> C.need ctx name "a query, a Text, third in Match" v
        | _ -> C.need ctx name what it)
      | C.List l when C.length l = 3 -> [ Question.Ask.Pattern (pattern_of l) ]
      | (C.Map m | C.Struct m) when (match C.fields optional_keys m with [| C.Missing |] -> false | _ -> true) -> (
        if not top then refuse "invalid" "Optional is at the top of Where: no Optional inside Not or Or";
        match C.fields optional_keys m with
        | [| C.List l |] when C.length l = 3 -> [ Question.Ask.Optional (pattern_of l) ]
        | v -> C.need ctx name "a pattern [thing, property, value] for Optional" v.(0))
      | (C.Map m | C.Struct m) when (match C.fields less_keys m with [| C.Missing; _; _ |] -> false | _ -> true) -> (
        match C.fields less_keys m with
        | [| x; y; eq |] -> (
          match var x, var y with
          | Some i, Some j -> [ (if eq = C.Bool true then Question.Ask.Less_or_equal (i, j) else Question.Ask.Less (i, j)) ]
          | None, _ -> C.need ctx name "a variable first in Less" x
          | _, None -> C.need ctx name "a variable second in Less" y)
        | _ -> C.need ctx name what it)
      | C.Map m | C.Struct m -> (
        match C.fields op_keys m with
        | [| C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |] -> let j, lo, hi = range_of m in [ Question.Ask.Range (j, lo, hi) ]
        | [| C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; x; t |] -> (
          match var x, t with
          | Some j, C.Text p -> [ Question.Ask.Prefix (j, p) ]
          | Some _, v -> C.need ctx name "a text for Prefix" v
          | None, _ -> C.need ctx name "a variable first in Prefix" x)
        | [| n; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |] ->
          if not top then refuse "invalid" "Not takes patterns and conditions: no Not or Or inside it";
          [ Question.Ask.Not (List.concat_map (item_of ~top:false ~alt:false) (list_of n)) ]
        | [| C.Missing; o; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |] ->
          if not top then refuse "invalid" "Or takes patterns, conditions and And: no Not or Or inside it";
          [ Question.Ask.Or (List.map (fun a -> item_of ~top:false ~alt:true a) (list_of o)) ]
        | [| C.Missing; C.Missing; a; C.Missing; C.Missing; C.Missing; C.Missing |] ->
          if not alt then refuse "invalid" "And is for an alternative of Or: Where is already all of its items";
          List.concat_map (item_of ~top:false ~alt:false) (list_of a)
        | [| C.Missing; C.Missing; C.Missing; x; vs; C.Missing; C.Missing |] -> (
          match var x with
          | Some j -> (
            match vtyp.(j) with
            | Some t -> [ Question.Ask.In (j, List.map (value_in d "In" t) (list_of vs)) ]
            | None -> refuse "invalid" "a variable of In appears in no pattern")
          | None -> C.need ctx name "a variable first in In" x)
        | _ -> C.need ctx name what it)
      | v -> C.need ctx name what v
    in
    let patterns = ref [] and ranges = ref [] and extra = ref [] in
    Array.iter
      (fun it ->
        List.iter
          (function
            | Question.Ask.Pattern p -> patterns := p :: !patterns
            | Range (j, lo, hi) -> ranges := (j, lo, hi) :: !ranges
            | x -> extra := x :: !extra)
          (item_of ~top:true ~alt:false it))
      where;
    let names = C.names give and gvals = C.values give in
    let what_col = "a variable, or Sum, Min, Max, Count, Avg, Values, Quantile, Median, Variance, Stddev or Trunc" in
    (* a field of Give, None when it is none of them *)
    let column_of g =
      match var g with
      | Some j -> Some (Var j)
      | None -> (
        match g with
        | C.Map m | C.Struct m -> (
          match C.fields aggregate_keys m with
          | [| s; C.Missing; C.Missing; C.Missing |] when var s <> None -> Some (Agg (Wire.Sum (Option.get (var s))))
          | [| C.Missing; s; C.Missing; C.Missing |] when var s <> None -> Some (Agg (Wire.Min (Option.get (var s))))
          | [| C.Missing; C.Missing; s; C.Missing |] when var s <> None -> Some (Agg (Wire.Max (Option.get (var s))))
          | [| C.Missing; C.Missing; C.Missing; C.Bool true |] -> Some (Agg Wire.Count)
          | _ -> (
            let flag = function C.Missing | C.Bool false -> Some false | C.Bool true -> Some true | _ -> None in
            let at = function C.Int i -> Some (float_of_int i) | C.Float f -> Some f | _ -> None in
            match C.fields report_keys m with
            | [| x; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |] ->
              Option.map (fun j -> Agg (Wire.Avg j)) (var x)
            | [| C.Missing; x; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |] ->
              Option.map (fun j -> Agg (Wire.Distinct j)) (var x)
            | [| C.Missing; C.Missing; x; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |] ->
              Option.map (fun j -> Agg (Wire.Values j)) (var x)
            | [| C.Missing; C.Missing; C.Missing; x; p; d; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |] -> (
              match var x, at p, flag d with
              | Some j, Some p, Some d -> Some (Agg (Wire.Quantile (j, p, d)))
              | Some _, None, _ -> C.need ctx name "a fraction from 0 to 1 for Quantile" p
              | _ -> None)
            | [| C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; x; C.Missing; pop; C.Missing; C.Missing; C.Missing |] -> (
              match var x, flag pop with Some j, Some pop -> Some (Agg (Wire.Variance (j, pop))) | _ -> None)
            | [| C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; x; pop; C.Missing; C.Missing; C.Missing |] -> (
              match var x, flag pop with Some j, Some pop -> Some (Agg (Wire.Stddev (j, pop))) | _ -> None)
            | [| C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; x; u; z |] -> (
              match var x, u, z with
              | Some j, C.Text u, C.Text z -> Some (Trunc (j, u, z))
              | Some _, C.Text _, _ -> C.need ctx name "a time zone's name for Trunc, as \"Europe/Paris\"" z
              | Some _, _, _ -> C.need ctx name "a unit for Trunc, as \"month\"" u
              | None, _, _ -> None)
            | _ -> None))
        | _ -> None)
    in
    (* a window: a map of Running, Rank or Prev *)
    let window_of g = match g with (C.Map m | C.Struct m) -> (match C.fields window_keys m with [| C.Missing; _; C.Missing; _; C.Missing; _ |] -> None | f -> Some f) | _ -> None in
    let cols0 = Array.map (fun g -> if window_of g <> None then None else match column_of g with Some c -> Some c | None -> C.need ctx name what_col g) gvals in
    (* a window's argument: a field of Give that is no window, by its expression (as Sort's keys); the place of the
       field in Give, made a column of the answer below *)
    let field_of_arg what x =
      let no () = refuse "invalid" "%s takes a field of Give (a variable, an aggregate or a Trunc that Give gives): give it too, as Amount: t" what in
      match column_of x with
      | None -> if window_of x <> None then refuse "invalid" "%s takes a field of Give, not another window" what else no ()
      | Some c -> (match List.find_opt (fun i -> cols0.(i) = Some c) (List.init (Array.length cols0) Fun.id) with Some i -> i | None -> no ())
    in
    let count_of n what = function C.Missing -> n | C.Int k -> k | v -> C.need ctx name what v in
    let win g =
      match window_of g with
      | Some [| f; last; C.Missing; _; C.Missing; _ |] ->
        let running = "Running takes Sum, Avg, Min or Max of a field of Give, or Count()" in
        let a =
          match f with
          | C.Map m | C.Struct m -> (
            match C.fields aggregate_keys m, C.fields report_keys m with
            | [| C.Missing; C.Missing; C.Missing; C.Bool true |], _ -> Wire.Count
            | [| x; C.Missing; C.Missing; C.Missing |], _ when x <> C.Missing -> Sum (field_of_arg "Running's Sum" x)
            | [| C.Missing; x; C.Missing; C.Missing |], _ when x <> C.Missing -> Min (field_of_arg "Running's Min" x)
            | [| C.Missing; C.Missing; x; C.Missing |], _ when x <> C.Missing -> Max (field_of_arg "Running's Max" x)
            | _, [| x; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing; C.Missing |] when x <> C.Missing ->
              Avg (field_of_arg "Running's Avg" x)
            | _ -> refuse "invalid" "%s" running)
          | _ -> refuse "invalid" "%s" running
        in
        Win (Wire.Running (a, count_of 0 "a number of rows for Running's last" last))
      | Some [| C.Missing; _; C.Bool true; dense; C.Missing; _ |] ->
        Win (Wire.Rank (0, (match dense with C.Bool b -> b | C.Missing -> false | v -> C.need ctx name "true or false for Rank's dense" v)))
      | Some [| C.Missing; _; C.Missing; _; x; back |] -> Win (Wire.Prev (field_of_arg "Prev" x, count_of 1 "a number of rows for Prev's back" back))
      | _ -> C.need ctx name "Running, Rank or Prev" C.Missing
    in
    let cols = Array.mapi (fun i c -> match c with Some c -> c | None -> win gvals.(i)) cols0 in
    (* a variable in no item of Where, of Give, or of [uses] (a rule's Then), as an optional filter left out, is left
       out: the others numbered again in their order; with every variable used, the question as it is *)
    Array.iteri
      (fun i c -> match col_var c with
        | Some j when vtyp.(j) = None -> refuse "invalid" "Give's %s is a variable in no pattern of Where" names.(i)
        | _ -> ())
      cols;
    let used = Array.make nvars false in
    let use j = if j >= 0 && j < nvars then used.(j) <- true in
    let use_t = function Query.Var j -> use j | _ -> () in
    let rec use_item = function
      | Question.Ask.Pattern (q : Query.pattern) -> use_t q.e; use_t q.v
      | Range (j, _, _) | In (j, _) | Prefix (j, _) -> use j
      | Less (i, j) | Less_or_equal (i, j) -> use i; use j
      | Optional (q : Query.pattern) -> use_t q.e; use_t q.v
      | Not l -> List.iter use_item l
      | Or alts -> List.iter (List.iter use_item) alts
      | Trunc (_, j, _, _) -> use j (* made below, from Give: not in Where *)
      | Match (_, j, _, _) -> use j (* its score is computed, not a variable of the question *)
      | Bind (y, e, f) -> use y; Option.iter use e; List.iter use (Expr.vars f)
      | Test f -> List.iter use (Expr.vars f)
    in
    List.iter (fun (q : Query.pattern) -> use_t q.e; use_t q.v) !patterns;
    List.iter (fun (j, _, _) -> use j) !ranges;
    List.iter use_item !extra;
    (* the Matches' scores, the program's variables: computed after the question's (nvars', ...), first among the
       computed ones, in the order of Where (Ask.computed) *)
    let scores = List.filter_map (function Question.Ask.Match (s, _, _, _) when s >= 0 -> Some s | _ -> None) (List.rev !extra) in
    let is_score j = List.mem j scores in
    Array.iter (fun c -> Option.iter (fun j -> if not (is_score j) then use j) (col_var c)) cols;
    let rec use_v v = match var v with Some j -> use j | None -> (match v with C.List l -> for i = 0 to C.length l - 1 do use_v (C.item ctx l i) done | C.Map m | C.Struct m -> Array.iter use_v (C.values m) | _ -> ()) in
    List.iter use_v uses;
    let ren = Array.make nvars (-1) in
    let nv = ref 0 in
    Array.iteri (fun j u -> if u then (ren.(j) <- !nv; incr nv)) used;
    let score_var j = let rec at i = function [] -> -1 | s :: rest -> if s = j then i else at (i + 1) rest in !nv + at 0 scores in
    let nvars', patterns, ranges, extra, wcols =
      if !nv = nvars && scores = [] then nvars, List.rev !patterns, !ranges, List.rev !extra, cols
      else begin
        let r j = if is_score j then score_var j else ren.(j) in
        let rt = function Query.Var j -> Query.Var (r j) | t -> t in
        let rp (q : Query.pattern) = { q with e = rt q.e; v = rt q.v } in
        let rec ri = function
          | Question.Ask.Pattern q -> Question.Ask.Pattern (rp q)
          | Range (j, lo, hi) -> Range (r j, lo, hi)
          | In (j, l) -> In (r j, l)
          | Prefix (j, p) -> Prefix (r j, p)
          | Less (i, j) -> Less (r i, r j)
          | Less_or_equal (i, j) -> Less_or_equal (r i, r j)
          | Optional q -> Optional (rp q)
          | Not l -> Not (List.map ri l)
          | Or alts -> Or (List.map (List.map ri) alts)
          | Trunc (y, j, u, z) -> Trunc (y, r j, u, z)
          | Match (sc, j, fs, q) -> Match ((if sc >= 0 then score_var sc else -1), r j, fs, q)
          | Bind (y, e, f) -> Bind (r y, Option.map r e, renumber r f)
          | Test f -> Test (renumber r f)
        in
        !nv, List.rev_map rp !patterns, List.map (fun (j, lo, hi) -> r j, lo, hi) !ranges, List.rev_map ri !extra, Array.map (col_map r) cols
      end
    in
    let query = { Query.vars = nvars'; where = patterns; ranges } in
    (* each Trunc a variable after the question's (nvars', nvars' + 1, ...), in the order of Give: Ask.Trunc *)
    let truncs = ref [] in
    let keys_v =
      List.filter_map
        (function
          | Var j -> Some j
          | Trunc (j, u, z) -> let y = nvars' + List.length scores + List.length !truncs in truncs := !truncs @ [ Question.Ask.Trunc (y, j, u, z) ]; Some y
          | Agg _ | Win _ -> None)
        (Array.to_list wcols)
    in
    let extra = extra @ !truncs in
    let aggs = List.filter_map (function Agg g -> Some g | Var _ | Trunc _ | Win _ -> None) (Array.to_list wcols) in
    let base = if aggs = [] then Wire.Give (Array.of_list keys_v) else Wire.Group (Array.of_list keys_v, Array.of_list aggs) in
    (* the column of the answer for each field of Give: keys first, then aggregates, in their order, then windows *)
    let nk = List.length keys_v in
    let na = List.length aggs in
    let at = Array.make (Array.length cols) 0 in
    let ki = ref 0 and ai = ref 0 and wi = ref 0 in
    Array.iteri (fun i c -> match c with Var _ | Trunc _ -> at.(i) <- !ki; incr ki | Agg _ -> at.(i) <- nk + !ai; incr ai | Win _ -> at.(i) <- nk + na + !wi; incr wi) cols;
    let vt j = match vtyp.(j) with Some t -> t | None -> Value.Tint in
    let rec ctyp i =
      match cols.(i) with
      | Var j -> vt j
      | Trunc _ -> Value.Tdate
      | Agg a -> Agg.typ a (match Agg.var_of a with Some j -> vt j | None -> Value.Tint)
      | Win w -> Window.typ ctyp w (* its columns are still fields of Give here *)
    in
    let typs = Array.init (Array.length cols) ctyp in
    (* the columns of Values: lists, a row of the answer a value (the package folds them back: records) *)
    let lists = Array.map (function Agg (Wire.Values _) -> true | _ -> false) cols in
    (* Sort: each key a field of Give (its variable or its aggregate), Desc for descending; then every other field by
       name, so that rows equal in the order are the same row. After: a row with every field of Give. *)
    let field_of k =
      let col_of = column_of in
      let desc, g = match k with (C.Map m | C.Struct m) when (match C.fields desc_keys m with [| C.Missing |] -> false | _ -> true) -> true, (C.fields desc_keys m).(0) | _ -> false, k in
      match col_of g with
      | Some c -> (match List.find_opt (fun i -> cols.(i) = c) (List.init (Array.length cols) Fun.id) with
          | Some i -> i, desc
          | None -> refuse "invalid" "Sort's keys are fields of Give: a variable or an aggregate that Give gives")
      | None when window_of g <> None -> refuse "invalid" "Sort's keys are not windows: a window's value is computed from the order"
      | None -> C.need ctx name "a key of Sort: a variable or an aggregate of Give, or Desc of one" k
    in
    let order =
      if sort = C.Missing && limit = C.Missing && after = C.Missing then Question.Top.none
      else begin
        (* a question that uses the newer keys is newer code: a key the package does not know is a mistake there (a
           misspelt After would give the first page for ever), and no question that worked before is refused *)
        Array.iter
          (fun k -> if not (List.mem k [ "Where"; "Give"; "Sort"; "Limit"; "After"; "Each" ]) then refuse "invalid" "a question has no key %s: Where, Give, Sort, Limit, After and Each" k)
          (C.names q);
        let user = match sort with C.Missing -> [] | C.List l -> List.init (C.length l) (fun i -> field_of (C.item ctx l i)) | v -> C.need ctx name "a list of keys for Sort" v in
        let keys =
          if user = [] then []
          else begin
            (* a Values field is a list: no key of the order *)
            let rest = List.filter (fun i -> not (List.mem_assoc i user) && not lists.(i) && (match cols.(i) with Win _ -> false | _ -> true)) (List.init (Array.length cols) Fun.id) in
            let rest = List.sort (fun a b -> compare names.(a) names.(b)) rest in
            List.map (fun (i, desc) -> { Question.Top.col = at.(i); desc }) user @ List.map (fun i -> { Question.Top.col = at.(i); desc = false }) rest
          end
        in
        let limit = match limit with C.Missing -> 0 | C.Int k when k >= 1 -> k | v -> C.need ctx name "a Limit of 1 row or more" v in
        let after =
          match after with
          | C.Missing -> None
          | C.Map m | C.Struct m ->
            if user = [] then refuse "invalid" "After needs Sort: the rows after a row, in an order";
            let vals = C.fields (C.keys names) m in
            (* the row's columns but its windows', computed from the order *)
            let a = Array.make (nk + na) (Value.Int 0) in
            (* an Optional's field may be missing: the row's cell is then missing too *)
            let optional i = match wcols.(i) with Var j | Trunc (j, _, _) -> List.exists (function Question.Ask.Optional { v = Query.Var y; _ } -> y = j | _ -> false) extra | Agg _ | Win _ -> false in
            (* a Bind's column: any value of a formula, or missing (a blank, an error) *)
            let formula_col i = match cols.(i) with Var j -> computed.(j) | _ -> false in
            (* a cell a report may leave missing: a sample's variance of one value *)
            let may_miss i = match wcols.(i) with Agg (Wire.Variance (_, false) | Stddev (_, false)) -> true | _ -> false in
            Array.iteri
              (fun i x ->
                if (match cols.(i) with Win _ -> true | _ -> false) then () (* a window: no part of the order *)
                else if lists.(i) then a.(at.(i)) <- Value.Int 0 (* a list: no part of the order *)
                else if x = C.Missing && (optional i || may_miss i || formula_col i) then a.(at.(i)) <- Value.missing
                else if formula_col i then a.(at.(i)) <- any_value ctx name x
                else begin
                  if x = C.Missing then refuse "invalid" "After needs every field of Give: %s is missing" names.(i);
                  a.(at.(i)) <- of_cesia names.(i) typs.(i) x
                end)
              vals;
            Some a
          | v -> C.need ctx name "a row of Give for After" v
        in
        { Question.Top.keys; limit; after }
      end
    in
    (* Each: fields of Give that are keys (a variable or a Trunc), its columns of the answer *)
    let each =
      match each with
      | C.Missing -> [||]
      | C.List l ->
        Array.init (C.length l) (fun k ->
            let x = C.item ctx l k in
            match column_of x with
            | Some ((Var _ | Trunc _) as c) -> (
              match List.find_opt (fun i -> cols.(i) = c) (List.init (Array.length cols) Fun.id) with
              | Some i -> at.(i)
              | None -> refuse "invalid" "Each takes fields of Give: give the variable too, as Client: c")
            | Some _ -> refuse "invalid" "Each takes the keys of the rows (a variable or a Trunc of Give), not an aggregate"
            | None -> C.need ctx name "a variable of Give for Each" x)
      | v -> C.need ctx name "a list of variables for Each" v
    in
    (* the windows, their fields of Give made columns of the answer; Rank by the keys Sort was given *)
    let users = match sort with C.List l -> C.length l | _ -> 0 in
    let windows =
      List.filter_map
        (function
          | Win (Wire.Running (a, last)) ->
            let a = match a with Wire.Count -> Wire.Count | Sum i -> Sum at.(i) | Avg i -> Avg at.(i) | Min i -> Min at.(i) | Max i -> Max at.(i) | a -> a in
            Some (Wire.Running (a, last))
          | Win (Rank (_, dense)) -> Some (Wire.Rank (users, dense))
          | Win (Prev (i, back)) -> Some (Wire.Prev (at.(i), back))
          | _ -> None)
        (Array.to_list cols)
    in
    let select = if windows = [] && each = [||] then base else Wire.Over (base, each, Array.of_list windows) in
    { query; extra; select; qkeys = C.keys names; at; typs; order; ren; lists }

(* a row of the answer (values) as the program's map *)
let record_of_row ctx qn (row : Value.t array) = C.record ctx qn.qkeys (Array.init (Array.length qn.at) (fun i -> to_cesia qn.typs.(i) row.(qn.at.(i))))

(* the rows of an answer as the program's maps: with Values, a group's rows (one a value: their other cells the
   same) folded into one map whose Values fields are lists, in the order of their first row *)
let records ctx qn (rows : Value.t array list) =
  if not (Array.exists Fun.id qn.lists) then Array.of_list (List.map (record_of_row ctx qn) rows)
  else begin
    let n = Array.length qn.at in
    let key (row : Value.t array) =
      let b = Buffer.create 32 in
      Array.iteri (fun i j -> if not qn.lists.(i) then Value.encode b row.(j)) qn.at;
      Buffer.contents b
    in
    let groups = Hashtbl.create 16 and order = ref [] in
    List.iter
      (fun row ->
        let k = key row in
        match Hashtbl.find_opt groups k with
        | Some (first, acc) -> Hashtbl.replace groups k (first, row :: acc)
        | None -> Hashtbl.replace groups k (row, [ row ]); order := k :: !order)
      rows;
    Array.of_list
      (List.rev_map
         (fun k ->
           let first, rs = Hashtbl.find groups k in
           let rs = List.rev rs in
           C.record ctx qn.qkeys
             (Array.init n (fun i ->
                  if qn.lists.(i) then
                    C.list ctx (Array.of_list (List.filter_map (fun (r : Value.t array) -> let x = r.(qn.at.(i)) in if Value.is_missing x then None else Some (to_cesia qn.typs.(i) x)) rs))
                  else to_cesia qn.typs.(i) first.(qn.at.(i)))))
         !order)
  end

(* a call's timeout = seconds: missing, or a number above 0 *)
let timeout_of ctx name = function
  | C.Missing -> None
  | C.Int i when i > 0 -> Some (float_of_int i)
  | C.Float f when f > 0. && not (Float.is_nan f) -> Some f
  | v -> C.need ctx name "a timeout, a number of seconds above 0" v

let find ctx a =
  let name = "cepheus.Find" in
  try
    let d = db_of ctx name a.(0) in
    let nvars = int ctx name a.(2) in
    let timeout = timeout_of ctx name (if Array.length a > 3 then a.(3) else C.Missing) in
    let qn = question ctx name d a.(1) nvars in
    let query = qn.query and select = qn.select and at = qn.at and typs = qn.typs and keys = qn.qkeys in
    let ncols = Array.length at in
    let rows =
      match local_state d with
      | Some v -> (
        match Answer.answer ~order:qn.order ~extra:qn.extra ?stop:(Client.local_stop timeout) v query select with
        | ans when Array.exists Fun.id qn.lists -> records ctx qn (List.init ans.n (fun r -> Array.init ans.cols (fun j -> Answer.value v ans r j)))
        | ans ->
          Array.init ans.n (fun r ->
              C.record ctx keys
                (Array.init ncols (fun i ->
                     if ans.missing r at.(i) then C.Missing
                     else if ans.computed at.(i) then to_cesia typs.(i) (ans.cell r at.(i))
                     else of_word v typs.(i) (ans.word r at.(i)))))
        | exception Query.Bad m -> refuse "invalid" "%s" m
        | exception Query.Timeout t -> refuse "timeout" "%s" (Query.timeout_message t)
        | exception Pages.Unreadable m -> refuse "damaged" "%s" m)
      | None -> (
        match d.src with
        | Fork _ -> assert false
        | Server s when (qn.extra <> [] || qn.order <> Question.Top.none) && s.conn.cl.spoken < 2 -> refuse "invalid" "%s" Client.older
        | Server s when timeout <> None && s.conn.cl.spoken < 6 -> refuse "invalid" "%s" (Client.no_timeout s.conn.cl.spoken)
        | Server s when s.conn.cl.spoken < 7 && Wire.needs_7 qn.extra -> refuse "invalid" "%s" (Client.no_less s.conn.cl.spoken)
        | Server s when s.conn.cl.spoken < 16 && Wire.needs_16 qn.extra -> refuse "invalid" "%s" (Client.no_formula s.conn.cl.spoken)
        | Server s when s.conn.cl.spoken < 9 && Wire.needs_9 qn.extra qn.select -> refuse "invalid" "%s" (Client.no_report s.conn.cl.spoken)
        | Server s when s.conn.cl.spoken < 10 && Wire.needs_10 qn.select -> refuse "invalid" "%s" (Client.no_window s.conn.cl.spoken)
        | Server _ when List.length query.where > Wire.max_patterns -> refuse "invalid" "%s" (Client.too_many_patterns query)
        | Server s -> (
          match Conn.read (park ctx) s.conn (Wire.Find { db = target d.src; query; select; extra = qn.extra; order = qn.order; timeout = Client.timeout_ms timeout }) with
          | Wire.Rows rw -> records ctx qn rw.rows
          | rep -> server_error rep "Find"))
    in
    C.pay ctx (Array.length rows);
    C.ok ctx (C.list ctx rows)
  with Refused (code, m) -> failure ctx code m

(* ---- Watch: a live question; its messages taken one at a time by the package's fiber (cepheus.ce) ---- *)

type watch = { c : Conn.consumer; wdb : db; qn : question }

let watches : watch table = table ()

(* every watch of the program, by its database and question: one source each *)
let shared : (string, Conn.shared) Hashtbl.t = Hashtbl.create 16

(* both messages have the four fields: an answer's Rows, a change's Added and Removed; the others missing *)
let message_keys = C.keys [| "Group"; "Rows"; "Added"; "Removed" |]

(* a new source for a watch: the local reader's hub, the fork's, or the server; from the group of its last message *)
let find_source d (sh : Conn.shared) =
  let from = if sh.started then sh.group else 0 in
  let local hub =
    match Live.subscribe ~extra:sh.extra ~order:sh.order ?stop:(Client.local_stop sh.timeout) hub sh.query sh.select ~from ~emit:(fun m -> Conn.deliver sh m; true) with
    | sub -> Mutex.protect sh.sm (fun () -> sh.src <- Local (hub, sub)); true
    | exception Query.Bad m -> Conn.finish sh "invalid" m; true
    | exception Query.Timeout t -> Conn.finish sh "timeout" (Query.timeout_message t); true
    | exception Query.Over_budget n -> Conn.finish sh "too_large" (Printf.sprintf "the question passed the budget of %d candidates" n); true
    | exception Pages.Unreadable m -> Conn.finish sh "damaged" m; true
    | exception Failure _ -> false
  in
  match d.src with
  | Fork _ -> local (fork_hub d.src)
  | Server s -> (
    match if s.vid > 0 then None else Client.local_hub s.conn.cl s.cdb with
    | Some hub when local hub -> true
    | _ when sh.extra <> [] && s.conn.cl.spoken < 2 -> Conn.finish sh "invalid" Client.older; true
    | _ when sh.order <> Question.Top.none && s.conn.cl.spoken < 5 -> Conn.finish sh "invalid" (Client.no_sorted_watch s.conn.cl.spoken); true
    | _ when sh.timeout <> None && s.conn.cl.spoken < 6 -> Conn.finish sh "invalid" (Client.no_timeout s.conn.cl.spoken); true
    | _ when s.conn.cl.spoken < 7 && Wire.needs_7 sh.extra -> Conn.finish sh "invalid" (Client.no_less s.conn.cl.spoken); true
    | _ when s.conn.cl.spoken < 9 && Wire.needs_9 sh.extra sh.select -> Conn.finish sh "invalid" (Client.no_report s.conn.cl.spoken); true
    | _ when s.conn.cl.spoken < 16 && Wire.needs_16 sh.extra -> Conn.finish sh "invalid" (Client.no_formula s.conn.cl.spoken); true
    | _ when List.length sh.query.where > Wire.max_patterns -> Conn.finish sh "invalid" (Client.too_many_patterns sh.query); true
    | _ ->
      Mutex.protect sh.sm (fun () -> sh.src <- Remote);
      Conn.watch s.conn sh (Wire.Watch { db = target d.src; query = sh.query; select = sh.select; from; wextra = sh.extra; worder = sh.order; wtimeout = Client.timeout_ms sh.timeout }))

(* a watch's source stops: the server's watch, or the hub's *)
let stop_source d (sh : Conn.shared) =
  Hashtbl.remove shared sh.key;
  match Mutex.protect sh.sm (fun () -> let s = sh.src in sh.src <- Nothing; s) with
  | Local (hub, sub) -> Live.unsubscribe hub sub
  | Remote -> (match d.src with Server s -> Conn.unwatch s.conn sh | Fork _ -> ())
  | Nothing -> ()

let message ctx qn = function
  | Conn.M_answer (g, rows) ->
    C.pay ctx (List.length rows);
    C.ok ctx (C.record ctx message_keys [| Int g; C.list ctx (records ctx qn rows); C.Missing; C.Missing |])
  | M_change (g, added, removed) ->
    C.pay ctx (List.length added + List.length removed);
    let l rows = C.list ctx (records ctx qn rows) in
    C.ok ctx (C.record ctx message_keys [| Int g; C.Missing; l added; l removed |])
  | M_end (code, m) -> failure ctx code m

let watch ctx a =
  let name = "cepheus.Watch" in
  try
    let d = db_of ctx name a.(0) in
    let nvars = int ctx name a.(2) in
    let timeout = timeout_of ctx name (if Array.length a > 3 then a.(3) else C.Missing) in
    let qn = question ctx name d a.(1) nvars in
    (* windows and Each: no watch's, whatever the source (Live) *)
    if Wire.needs_10 qn.select then (try Live.refuse_over () with Query.Bad m -> refuse "invalid" "%s" m);
    let b = Buffer.create 64 in
    Wire.put_query b qn.query;
    Wire.put_select b qn.select;
    if qn.extra <> [] || qn.order <> Question.Top.none then Wire.put_order b ~extra:qn.extra qn.order;
    let key = string_of_int (match a.(0) with C.Handle (_, i) -> i | _ -> -1) ^ ":" ^ Buffer.contents b in
    let sh =
      match Hashtbl.find_opt shared key with
      | Some sh when sh.ended = None -> sh
      | _ -> let sh = Conn.new_shared ~extra:qn.extra ~order:qn.order ?timeout key qn.query qn.select in Hashtbl.replace shared key sh; sh
    in
    let c = Conn.join sh in
    (* the first message waited for here: the answer, or why there is none; it is given again by the first next *)
    match Conn.next (park ctx) (find_source d) c with
    | Conn.M_end (code, m) -> if Conn.leave c then stop_source d sh; refuse code "%s" m
    | first ->
      Conn.push_front c first;
      C.ok ctx (C.Handle ("cepheus.watch", add watches { c; wdb = d; qn }))
  with Refused (code, m) -> failure ctx code m

let watch_of ctx name = function
  | C.Handle ("cepheus.watch", i) as v -> (match entry watches i with Some w -> w | None -> C.need ctx name "a watch" v)
  | v -> C.need ctx name "a watch, as cepheus.Watch made it" v

let next ctx a =
  let w = watch_of ctx "cepheus.Watch" a.(0) in
  message ctx w.qn (Conn.next (park ctx) (find_source w.wdb) w.c)

let close_watch i =
  match entry watches i with
  | Some w ->
    watches.items.(i) <- None;
    if Conn.leave w.c then stop_source w.wdb w.c.sh
  | None -> ()

(* ---- forks and Close ---- *)

(* ---- declaring kinds: Connect, Fork and Declare, one code each side ----
   A fork's declarations are the operations of one group on its state (none when every kind is declared); a server's
   are made there by Client.declare_via, through Connect's own connection before it is shared, or through the
   program's shared one (Declare). [outside]: the links of no kind may name a thing of another database. *)

let fork_declare_ops ctx name (from : Store.view) (ks : kind array) ~outside =
  let props = List.concat_map props_of (Array.to_list ks) and links = List.concat_map links_of (Array.to_list ks) in
  let withins = List.concat_map withins_of (Array.to_list ks) in
  let searches = List.concat_map searches_of (Array.to_list ks) in
  ignore ctx;
  ignore name;
  match Resolve.declare from props with
  | Error m -> refuse "invalid" "%s" m
  | Ok (ids, ops) -> (
    (* the links and the pairs, in the same group: by the id each property has now, in the fork or in this group *)
    let id_of n = List.assoc n (List.combine (List.map (fun (d : Schema.prop) -> d.name) props) ids) in
    let name_of p = match Schema.find from.schema p with Some d -> d.name | None -> string_of_int p in
    match Resolve.link_ops (Schema.link from.schema) (List.map (fun (n, l) -> id_of n, n, l) links) with
    | Error m -> refuse "invalid" "%s" m
    | Ok lops -> (
      match
        Resolve.within_ops (fun p2 -> Option.map (fun p1 -> p1, name_of p1) (Schema.within from.schema p2))
          (List.map (fun (n2, n1) -> id_of n2, n2, id_of n1, n1) withins)
      with
      | Error m -> refuse "invalid" "%s" m
      | Ok wops -> (
        let typ_of n = (List.find (fun (d : Schema.prop) -> d.name = n) props).typ in
        match
          Resolve.search_ops (fun p -> Option.map Lang.name (Schema.search from.schema p))
            (List.map (fun (n, l) -> id_of n, n, typ_of n, l) searches)
        with
        | Error m -> refuse "invalid" "%s" m
        | Ok sops ->
          (* the retentions: kept on a fork as in a database (a fork has no files to expire) *)
          let kops =
            List.concat_map
              (fun (n, d) ->
                let p = id_of n in
                let cur = ref None in
                Store.iter_values from p Schema.p_keep (fun w -> cur := Some (Store.value from Value.Tint w));
                if !cur = Some (Value.Int d) then [] else [ Resolve.Add (p, Schema.p_keep, Int d) ])
              (List.concat_map keeps_of (Array.to_list ks))
          in
          (* the links of no kind that name a thing of another database, with outside = true *)
          let oops =
            if outside then
              List.concat_map
                (fun n ->
                  let p = id_of n in
                  let cur = ref false in
                  Store.iter_values from p Schema.p_outside (fun w -> if w <> 0 then cur := true);
                  if !cur then [] else [ Resolve.Add (p, Schema.p_outside, Bool true) ])
                (List.concat_map outsides_of (Array.to_list ks))
            else []
          in
          ops @ lops @ wops @ sops @ kops @ oops)))

(* kinds declared in database [d], a fork or a server's: the same declarations Connect and Fork make; RDF's vocabulary
   first when a predicate is among them, so that what refuses it refuses before any kind is declared *)
let declare_items ctx name d (ks : kind array) ~outside =
  if Array.exists (fun k -> k.iri <> None) ks then ignore (rdf_vocab ctx name d);
  (match d.src with
   | Fork f -> (
     match fork_declare_ops ctx name f.fv ks ~outside with
     | [] -> ()
     | ops -> ignore (commit ctx d ~by:0 ~why:"cepheus: declare" ops))
   | Server s -> (
     match server_declare (conn_via ctx s.conn s.cdb) s.dbname ks ~outside with
     | Ok (cdb, _) -> s.cdb <- cdb
     | Error e -> refuse e.code "%s" e.message));
  d.resolved <- [||];
  rdf_describe ctx name d ks

(* ---- forks and Close ---- *)

let fork ctx a =
  let name = "cepheus.Fork" in
  try
    let from =
      match a.(0) with
      | C.Text "cepheus.Empty" -> Store.fork Resolve.empty
      | v -> (
        let d = db_of ctx name v in
        match local_state d with
        | Some s -> Store.fork s
        | None -> refuse "invalid" "a fork starts from Empty, another fork, or a database read on the server's machine; this one is read at the server")
    in
    let ks = Array.map (item_of ctx name) (list_of ctx name a.(1)) in
    let d = { src = Fork { fv = from; fhub = None; kept = History.kept_from from.group; fro = false }; resolved = [||]; vocab = None } in
    declare_items ctx name d ks ~outside:(Array.length a > 2 && bool ctx name a.(2));
    C.ok ctx (C.Handle ("cepheus.database", add dbs d))
  with Refused (code, m) -> failure ctx code m

(* ---- Declare: kinds on a running database; Schema: its room ---- *)

let declare ctx a =
  let name = "cepheus.Declare" in
  try
    let d = db_of ctx name a.(0) in
    not_view name d;
    let ks = Array.map (item_of ctx name) (list_of ctx name a.(1)) in
    declare_items ctx name d ks ~outside:(Array.length a > 2 && bool ctx name a.(2));
    C.ok ctx C.Missing
  with Refused (code, m) -> failure ctx code m

(* ---- Why: the proof of a fact ---- *)

(* a fact as Cesia reads it, [thing, property's name, value]; a property this handle has not seen declared: its
   number, its value as it comes (money in minor units) *)
let fact_of ctx (prop : int -> Schema.prop option) e p (x : Value.t) =
  let unknown = match x with Value.Float _ -> Value.Tfloat | Bool _ -> Tbool | Text _ -> Ttext | Date _ -> Tdate | Link _ -> Tlink | Int _ | Money _ -> Tint in
  let pname, typ = match prop p with Some (pd : Schema.prop) -> pd.name, pd.typ | None -> Printf.sprintf "#%d" p, unknown in
  C.list ctx [| Int e; Text pname; to_cesia typ x |]

let given_keys = C.keys [| "Fact"; "Given" |]
let by_keys = C.keys [| "Fact"; "Rule"; "From" |]
let hidden_keys = C.keys [| "Hidden" |]
let more_keys = C.keys [| "More" |]

(* Why(fact, db, limit): the proof of a fact [thing, property, value], or of each of a list of them: a map a node,
   {Fact, Given: true} an asserted fact, {Fact, Rule, From} a fact a rule gave from the proofs of From, {Hidden: true}
   one the token may not read, {More: n} in place of the n premises past the limit (0: some, not counted); a Fact's
   property is its name. Where the
   database is read here (a fork, a server's database on its machine) by Reason.why, else at the server
   (protocol 16) *)
let why ctx a =
  let name = "cepheus.Why" in
  try
    let d = db_of ctx name a.(0) in
    let limit = match a.(2) with C.Missing -> 1000 | v -> int ctx name v in
    if limit < 1 || limit > Wire.why_limit then refuse "invalid" "%s: the limit is 1 to 100,000 nodes, not %d" name limit;
    let fact v =
      match v with
      | C.List l when C.length l = 3 ->
        let e = int ctx name (C.item ctx l 0) in
        let k, i = property_of ctx name (C.item ctx l 1) in
        let f = k.fields.(i) in
        let p = (resolve_kind d k).ids.(i) in
        e, p, value_in d f.pname f.typ (C.item ctx l 2)
      | v -> C.need ctx name "a fact, [thing, property, value], or a list of them" v
    in
    let many, facts =
      match a.(1) with
      | C.List l when C.length l > 0 && (match C.item ctx l 0 with C.List _ -> true | _ -> false) ->
        true, List.init (C.length l) (fun j -> fact (C.item ctx l j))
      | v -> false, [ fact v ]
    in
    let proofs, prop =
      match local_state d with
      | Some v -> (
        match Wire.proofs v ~limit facts with
        | l -> l, Schema.find v.schema
        | exception Failure m -> refuse "invalid" "%s: %s" name m
        | exception Pages.Unreadable m -> refuse "damaged" "%s" m)
      | None -> (
        match d.src with
        | Fork _ -> assert false
        | Server s -> (
          if s.conn.cl.spoken < 16 then refuse "invalid" "%s" (Client.no_why s.conn.cl.spoken);
          match Conn.read (park ctx) s.conn (Wire.Why { db = target d.src; view = 0; facts; limit }) with
          | Wire.Proofs l -> l, fun p -> List.assoc_opt p s.cdb.props
          | rep -> server_error rep "Why"))
    in
    let fact = fact_of ctx prop in
    let rec node : Wire.proof -> C.value = function
      | Given g -> C.record ctx given_keys [| fact g.e g.p g.v; Bool true |]
      | By y -> C.record ctx by_keys [| fact y.e y.p y.v; Text y.rule; C.list ctx (Array.of_list (List.map node y.from)) |]
      | Hidden -> C.record ctx hidden_keys [| Bool true |]
      | Cut c -> C.record ctx more_keys [| Int c.more |]
    in
    let one = function Some pr -> node pr | None -> C.Missing in
    C.ok ctx (if many then C.list ctx (Array.of_list (List.map one proofs)) else one (List.hd proofs))
  with Refused (code, m) -> failure ctx code m

(* ---- the history: Groups, At, Suppose, Revert, Restore (protocol 16 at a server) ---- *)

let filter_keys = C.keys [| "By"; "Why"; "From"; "Until"; "After"; "Before"; "Things"; "Limit"; "Changes" |]
let group_keys = C.keys [| "Group"; "Time"; "By"; "Why"; "Count"; "Changes" |]
let change_keys_h = C.keys [| "Kind"; "Fact" |]
let groups_keys = C.keys [| "Groups"; "Before" |]
let reverted_keys = C.keys [| "Group"; "Reverted"; "Skipped"; "Kept" |]
let receipt_keys = C.keys [| "Group" |]
let skipped_keys = C.keys [| "Fact"; "Group" |]

let change_word : Group.kind -> string = function
  | Added -> "added" | Retracted -> "retracted" | Derived -> "derived" | Underived -> "underived"
  | Now_asserted -> "asserted" | Now_derived -> "unasserted" | Erased -> "erased"

(* the history at a server: of a database, not of a view; protocol 16 *)
let history_at name (s : Conn.t) vid =
  if vid > 0 then refuse "invalid" "%s: a view's history is its database's: name the database" name;
  if s.cl.spoken < 16 then refuse "invalid" "%s" (Client.no_history s.cl.spoken)

(* the properties a handle knows, by number: its state's schema, or the server's declarations *)
let prop_of d =
  match local_state d, d.src with
  | Some v, _ -> Schema.find v.schema
  | None, Server s -> fun p -> List.assoc_opt p s.cdb.props
  | None, Fork _ -> fun _ -> None

let history_failure = function
  | History.Too_old m -> refuse "too_old" "the history reaches back to group %d here (at most %d changes are undone)" m !History.cap
  | History.Failed e -> let code, m = resolve_code e in refuse code "%s" m
  | History.Refused (code, m) -> refuse code "%s" m

(* Groups(db, filter, things): the groups that pass the filter, the newest first, {Group, Time, By, Why, Count,
   Changes} each, Changes ({Kind, Fact} each) missing unless the filter asks them, or [things] (History: only the
   things' changes) *)
let groups ctx a =
  let name = "cepheus.Groups" in
  try
    let d = db_of ctx name a.(0) in
    let only = bool ctx name a.(2) in
    let fs = C.fields filter_keys (map_of ctx name a.(1)) in
    let opt_int = function C.Missing -> None | v -> Some (int ctx name v) in
    let secs = function
      | C.Missing -> None
      | C.Int i -> Some (float_of_int i)
      | C.Float f -> Some f
      | v -> C.need ctx name "a time, in seconds since 1970" v
    in
    let things = match fs.(6) with C.Missing -> [] | C.Int e -> [ e ] | v -> Array.to_list (Array.map (int ctx name) (list_of ctx name v)) in
    let limit = match fs.(7) with C.Missing -> 50 | v -> int ctx name v in
    if limit < 1 || limit > Wire.max_groups then refuse "invalid" "%s: a limit of %d groups: 1 to %d" name limit Wire.max_groups;
    if only && things = [] then refuse "invalid" "%s: the history of no thing" name;
    let filter =
      { History.by = opt_int fs.(0); why_prefix = opt_text ctx name fs.(1); from_ = secs fs.(2); until = secs fs.(3); after = opt_int fs.(4);
        before = opt_int fs.(5); things; limit }
    in
    let changes = if only then Wire.Of_things else if bool ctx name fs.(8) then Wire.Whole else Wire.Without in
    let gs, before =
      match d.src with
      | Fork f -> (
        match History.groups (History.kept_source f.kept f.fv) filter with
        | Error e -> let code, m = resolve_code e in refuse code "%s" m
        | Ok (gs, before) ->
          let mine (c : Group.change) = changes <> Wire.Of_things || List.mem c.e things in
          List.map (fun (g : Group.t) -> let l = List.filter mine (Array.to_list g.changes) in { g with changes = Array.of_list l }, List.length l) gs, before)
      | Server s -> (
        history_at name s.conn s.vid;
        match Conn.read (park ctx) s.conn (Wire.Groups { db = s.cdb.handle; filter; changes }) with
        | Wire.Grouped g -> g.groups, g.before
        | rep -> server_error rep name)
    in
    let prop = prop_of d in
    let one ((g : Group.t), count) =
      let cs =
        if changes = Wire.Without then C.Missing
        else C.list ctx (Array.map (fun (c : Group.change) -> C.record ctx change_keys_h [| Text (change_word c.kind); fact_of ctx prop c.e c.p c.v |]) g.changes)
      in
      C.record ctx group_keys [| C.Int g.n; to_cesia Tdate (Date g.time); Int g.by; Text g.why; Int count; cs |]
    in
    C.ok ctx (C.record ctx groups_keys [| C.list ctx (Array.of_list (List.map one gs)); (match before with Some b -> Int b | None -> Missing) |])
  with Refused (code, m) -> failure ctx code m

(* a new handle on the same source, its kinds resolved as its database's *)
let view_handle d src = C.Handle ("cepheus.database", add dbs { src; resolved = Array.copy d.resolved; vocab = d.vocab })

(* At(db, group): the database as it was after the group, read only *)
let at ctx a =
  let name = "cepheus.At" in
  try
    let d = db_of ctx name a.(0) in
    let n = int ctx name a.(1) in
    match d.src with
    | Fork f -> (
      match History.at (History.kept_source f.kept f.fv) n with
      | Ok v -> C.ok ctx (view_handle d (Fork { fv = v; fhub = None; kept = History.kept_from v.group; fro = true }))
      | Error e -> history_failure e
      | exception Resolve.Fail e -> let code, m = resolve_code e in refuse code "%s" m)
    | Server s -> (
      history_at name s.conn s.vid;
      match Conn.call (park ctx) s.conn (Wire.View { db = s.cdb.handle; at = Some n; ops = []; rules = [] }) with
      | Wire.Viewed id -> C.ok ctx (view_handle d (Server { conn = s.conn; cdb = s.cdb; dbname = s.dbname; vid = id; vro = true }))
      | rep -> server_error rep name)
  with Refused (code, m) -> failure ctx code m

(* suppose(db): a fork of the database now, where writes and rules stay (Suppose defines and writes through it) *)
let suppose ctx a =
  let name = "cepheus.Suppose" in
  try
    let d = db_of ctx name a.(0) in
    match d.src with
    | Fork f -> C.ok ctx (view_handle d (Fork { fv = Store.fork f.fv; fhub = None; kept = History.kept_from f.fv.group; fro = false }))
    | Server s -> (
      if s.conn.cl.spoken < 16 then refuse "invalid" "%s" (Client.no_history s.conn.cl.spoken);
      if s.vid > 0 then refuse "invalid" "%s: a view of a view: name the database" name;
      match Conn.call (park ctx) s.conn (Wire.View { db = s.cdb.handle; at = None; ops = []; rules = [] }) with
      | Wire.Viewed id -> C.ok ctx (view_handle d (Server { conn = s.conn; cdb = s.cdb; dbname = s.dbname; vid = id; vro = false }))
      | rep -> server_error rep name)
  with Refused (code, m) -> failure ctx code m

(* a thing or a group, or a list of them *)
let ints ctx name = function C.Int i -> [ i ] | v -> Array.to_list (Array.map (int ctx name) (list_of ctx name v))

(* Revert(db, groups, partial, by, why): a write that undoes the groups' asserted changes; {Group, Reverted, Skipped,
   Kept}, Skipped the facts a later group changed (with partial), [thing, property, value] and Group each *)
let revert ctx a =
  let name = "cepheus.Revert" in
  try
    let d = db_of ctx name a.(0) in
    let ns = ints ctx name a.(1) in
    let partial = bool ctx name a.(2) and by = int ctx name a.(3) and why = text ctx name a.(4) in
    if ns = [] then refuse "invalid" "%s: a revert of no group" name;
    let (receipt : Engine.receipt), (r : History.revert_report) =
      match d.src with
      | Fork f -> (
        match History.revert (History.kept_source f.kept f.fv) ns ~partial with
        | Error e -> history_failure e
        | Ok (ops, r) -> let group, things = commit ctx d ~by ~why ops in { group; things }, r
        | exception Resolve.Fail e -> let code, m = resolve_code e in refuse code "%s" m)
      | Server s -> (
        history_at name s.conn s.vid;
        match Conn.call (park ctx) s.conn (Wire.Revert { db = s.cdb.handle; groups = ns; partial; by; why }) with
        | Wire.Reverted v -> v.receipt, { reverted = v.reverted; skipped = v.skipped; kept = v.kept }
        | rep -> server_error rep name)
    in
    let prop = prop_of d in
    let skipped =
      List.map (fun (e, p, x, g) -> C.record ctx skipped_keys [| fact_of ctx prop e p x; Int g |]) r.skipped
    in
    C.ok ctx (C.record ctx reverted_keys [| Int receipt.group; Int r.reverted; C.list ctx (Array.of_list skipped); Int r.kept |])
  with Refused (code, m) -> failure ctx code m

(* Restore(db, things, group, by, why): a write that gives the things the facts they had after the group; {Group} *)
let restore ctx a =
  let name = "cepheus.Restore" in
  try
    let d = db_of ctx name a.(0) in
    let things = ints ctx name a.(1) in
    let n = int ctx name a.(2) and by = int ctx name a.(3) and why = text ctx name a.(4) in
    if things = [] then refuse "invalid" "%s: a restore of no thing" name;
    let group =
      match d.src with
      | Fork f -> (
        match History.restore (History.kept_source f.kept f.fv) things n with
        | Error e -> history_failure e
        | Ok ops -> fst (commit ctx d ~by ~why ops)
        | exception Resolve.Fail e -> let code, m = resolve_code e in refuse code "%s" m)
      | Server s -> (
        history_at name s.conn s.vid;
        match Conn.call (park ctx) s.conn (Wire.Restore { db = s.cdb.handle; things; group = n; by; why }) with
        | Wire.Receipt r -> r.group
        | rep -> server_error rep name)
    in
    C.ok ctx (C.record ctx receipt_keys [| Int group |])
  with Refused (code, m) -> failure ctx code m

(* ---- RDF documents: Load, Loads, Dump; at a server they run there (protocol 16), in a fork here ---- *)

module Rdf = Cepheus_rdf_base.Rdf
module Rdf_load = Cepheus_rdf_base.Rdf_load
module Rdf_dump = Cepheus_rdf_base.Rdf_dump
module Rdf_out = Cepheus_rdf_base.Rdf_out
module Rdf_src = Cepheus_rdf_base.Rdf_src
module Rdf_module = Cepheus_rdf_base.Rdf_module

let loaded_keys = C.keys [| "Load"; "Triples"; "Groups"; "Skipped"; "Outside" |]
let outside_keys = C.keys [| "What"; "Count"; "Examples" |]
let record_keys_l = C.keys [| "Load"; "Name"; "Ontology"; "Version"; "Imports"; "Groups"; "Digest" |]
let path_keys = C.keys [| "Path" |]

(* a file's path given as {Path} *)
let path_of ctx name v = match (C.fields path_keys (map_of ctx name v)).(0) with C.Text p -> p | v -> C.need ctx name "{Path: a Text}" v

(* a document's bytes: a Text, or {Path}, a file the program may read *)
let document ctx name = function
  | C.Text s -> s
  | v ->
    let p = path_of ctx name v in
    C.need_read ctx p;
    (try In_channel.with_open_bin p In_channel.input_all with Sys_error m -> refuse "io" "%s: %s" name m)

(* a document's syntax by its format's name, its head read for "owl" (Protégé's .owl: OWL/XML, functional or
   RDF/XML); a dump's by its name ("owl" writes RDF/XML) *)
let syntax_named ?(head = lazy "") name format =
  match Rdf.syntax_of_document format head with
  | Some s -> s
  | None -> refuse "invalid" "%s: no RDF syntax %S: nt, nq, ttl, trig, xml, jsonld, ofn, owx or owl" name format

(* the RDF requests at a server: protocol 16 *)
let rdf_at name (s : Conn.t) = if s.cl.spoken < 16 then refuse "invalid" "%s: %s" name (Client.no_rdf s.cl.spoken)

let load_failure name : Rdf_load.error -> 'a = function
  | Syntax { line; col; msg } -> refuse "syntax" "%s: line %d, column %d: %s" name line col msg
  | Refused (Conflict m) -> refuse "conflict" "%s" m
  | Refused (Not_unique m) -> refuse "unique" "%s" m
  | Refused e -> refuse "invalid" "%s" (rdf_message e)
  | Failed m -> refuse "invalid" "%s: %s" name m

(* rdfLoad(db, source, format, base, graphs, why, name, replaces): {Load, Triples, Groups, Skipped, Outside} *)
let rdf_load ctx a =
  let name = "cepheus.Load" in
  try
    let d = db_of ctx name a.(0) in
    let data = document ctx name a.(1) in
    let format = text ctx name a.(2) in
    let syntax = syntax_named ~head:(lazy data) name format in
    let base = Option.value (opt_text ctx name a.(3)) ~default:"" in
    let graphs = Option.value (opt_text ctx name a.(4)) ~default:"keep" in
    let why = Option.value (opt_text ctx name a.(5)) ~default:"rdf load" in
    let lname = opt_text ctx name a.(6) in
    let replaces = match a.(7) with C.Missing -> None | v -> Some (int ctx name v) in
    let digest = Client.rdf_digest data and size = String.length data in
    let load, triples, skipped, groups, outside =
      match d.src with
      | Server s -> (
        if s.vro then refuse "invalid" "%s: a past view is read-only" name;
        rdf_at name s.conn;
        match
          Conn.call (park ctx) s.conn
            (Wire.RdfLoad { db = target d.src; syntax = format; base; graphs; why; name = lname; digest; size; replaces; group = 0; data })
        with
        | Wire.RdfLoaded l -> l.load, l.triples, l.skipped, l.groups, l.outside
        | rep -> server_error rep name)
      | Fork f -> (
        if f.fro then refuse "invalid" "%s: a past view is read-only" name;
        let vo = rdf_vocab ctx name d in
        let graphs = match graphs with "keep" -> Rdf_load.Keep | "merge" -> Merge | g -> Into g in
        let opt = { (Rdf_load.default syntax) with base; graphs; why } in
        (* a load's record names its groups, for its Revert and its next version: the fork's history starts here *)
        History.keep_from f.kept f.fv;
        let replaces = Option.map (fun l -> l, History.kept_source f.kept f.fv) replaces in
        match
          Rdf_load.load_document_via (rdf_backend ctx name d) vo opt ?name:lname ?replaces ~digest ~size (Rdf_src.of_string data)
        with
        | Ok o -> o.thing, o.written, o.skipped, o.doc_groups, o.outside
        | Error (e, _) -> load_failure name e
        | exception Resolve.Fail e -> let code, m = resolve_code e in refuse code "%s" m)
    in
    let texts l = C.list ctx (Array.of_list (List.map (fun s -> C.Text s) l)) in
    let outside = List.map (fun (what, n, ex) -> C.record ctx outside_keys [| Text what; Int n; texts ex |]) outside in
    C.ok ctx
      (C.record ctx loaded_keys
         [| Int load; Int triples; C.list ctx (Array.of_list (List.map (fun g -> C.Int g) groups)); Int skipped; C.list ctx (Array.of_list outside) |])
  with Refused (code, m) -> failure ctx code m

(* rdfLoads(db): the records of the documents loaded, {Load, Name, Ontology, Version, Imports, Groups, Digest} each *)
let rdf_loads ctx a =
  let name = "cepheus.Loads" in
  try
    let d = db_of ctx name a.(0) in
    let rs =
      match d.src with
      | Server s -> (
        rdf_at name s.conn;
        match Conn.read (park ctx) s.conn (Wire.RdfLoads (target d.src)) with Wire.Records l -> l | rep -> server_error rep name)
      | Fork f -> (
        match Cepheus_rdf_base.Rdf_kinds.vocab_of f.fv with
        | None -> []
        | Some vo ->
          List.map
            (fun (r : Rdf_load.record) ->
              { Wire.load = r.load; name = r.name; ontology = r.ontology; version = r.version; imports = r.imports; groups = r.groups; digest = r.digest })
            (Rdf_load.records f.fv vo))
    in
    let opt = function Some s -> C.Text s | None -> C.Missing in
    let one (r : Wire.rdf_record) =
      C.record ctx record_keys_l
        [| Int r.load; opt r.name; opt r.ontology; opt r.version; C.list ctx (Array.of_list (List.map (fun s -> C.Text s) r.imports));
           C.list ctx (Array.of_list (List.map (fun g -> C.Int g) r.groups)); Text r.digest |]
    in
    C.ok ctx (C.list ctx (Array.of_list (List.map one rs)))
  with Refused (code, m) -> failure ctx code m

(* rdfDump(db, format, things, derived, to): the RDF as a Text, or written to the file {Path} (then missing) *)
let rdf_dump ctx a =
  let name = "cepheus.Dump" in
  try
    let d = db_of ctx name a.(0) in
    let format = text ctx name a.(1) in
    let syntax = syntax_named name format in
    let things = match a.(2) with C.Missing -> None | v -> Some (ints ctx name v) in
    let derived = bool ctx name a.(3) in
    let dest = match a.(4) with C.Missing -> None | v -> let p = path_of ctx name v in C.need_write ctx p; Some p in
    let out =
      match things, d.src with
      | Some [], _ -> ""
      | _, Server s -> (
        rdf_at name s.conn;
        match Conn.read (park ctx) s.conn (Wire.RdfDump { db = target d.src; syntax = format; things = Option.value things ~default:[]; derived }) with
        | Wire.Data x -> x
        | rep -> server_error rep name)
      | _, Fork f -> (
        match Cepheus_rdf_base.Rdf_kinds.vocab_of f.fv with
        | None -> ""
        | Some vo -> (
          let b = Buffer.create 4096 in
          match Rdf_dump.dump ~derived ?things f.fv vo (Rdf_out.writer ?header:(Rdf_load.document_header f.fv vo) syntax (Buffer.add_string b)) with
          | _ -> Buffer.contents b
          | exception Rdf_out.Unwritable m -> refuse "invalid" "%s: %s" name m))
    in
    match dest with
    | None -> C.ok ctx (C.Text out)
    | Some p -> (
      match Out_channel.with_open_bin p (fun oc -> Out_channel.output_string oc out) with
      | () -> C.ok ctx C.Missing
      | exception Sys_error m -> refuse "io" "%s: %s" name m)
  with Refused (code, m) -> failure ctx code m

(* rdfModule(db, signature, data, format): the ⊥-module of a signature (Rdf_module), {Signature, Axioms, Rules, Text};
   the signature's items are IRIs, things (by their IRIs) and properties (a kind's field, a predicate) *)
let module_keys = C.keys [| "Signature"; "Axioms"; "Rules"; "Text" |]

let rdf_module ctx a =
  let name = "cepheus.Module" in
  try
    let d = db_of ctx name a.(0) in
    let items = match a.(1) with C.List _ as v -> Array.to_list (list_of ctx name v) | v -> [ v ] in
    let names = ref [] and things = ref [] in
    List.iter
      (function
        | C.Text s -> names := s :: !names
        | C.Int e -> things := e :: !things
        | C.Handle ("cepheus.property", _) as v -> let k, i = property_of ctx name v in names := k.fields.(i).pname :: !names
        | v -> C.need ctx name "an IRI (a Text), a thing or a property" v)
      items;
    let signature = List.rev !names and things = List.rev !things in
    let data = bool ctx name a.(2) in
    let format = opt_text ctx name a.(3) in
    let syntax = Option.map (syntax_named name) format in
    let x : Wire.extracted =
      match d.src with
      | Server s -> (
        rdf_at name s.conn;
        match Conn.read (park ctx) s.conn (Wire.Module { db = target d.src; signature; things; data; syntax = format }) with
        | Wire.Extracted x -> x
        | rep -> server_error rep name)
      | Fork f -> (
        match Cepheus_rdf_base.Rdf_kinds.vocab_of f.fv with
        | None ->
          if things <> [] then refuse "invalid" "%s: thing %d has no IRI: the database holds no RDF" name (List.hd things);
          { signature = List.sort_uniq compare signature; axioms = []; rules = []; text = Option.map (fun _ -> "") syntax }
        | Some vo -> (
          let iri e =
            match Cepheus_rdf_base.Rdf_kinds.term_of_thing f.fv vo e with
            | Cepheus_rdf_base.Rdf_term.Iri s -> s
            | _ -> refuse "invalid" "%s: thing %d has no IRI" name e
          in
          let signature = signature @ List.map iri things in
          match
            let m = Rdf_module.module_of f.fv vo ~signature ~data in
            { Wire.signature = m.signature; axioms = Rdf_module.axiom_texts m; rules = m.rules; text = Option.map (Rdf_module.text m) syntax }
          with
          | x -> x
          | exception Cepheus_rdf_base.Owl_struct.Unprintable m -> refuse "invalid" "%s: %s" name m
          | exception Rdf_out.Unwritable m -> refuse "invalid" "%s: %s" name m))
    in
    let texts l = C.list ctx (Array.of_list (List.map (fun s -> C.Text s) l)) in
    C.ok ctx
      (C.record ctx module_keys
         [| texts x.signature; texts x.axioms; texts x.rules; (match x.text with Some t -> C.Text t | None -> C.Missing) |])
  with Refused (code, m) -> failure ctx code m

(* ---- Predicate, Thing, IriOf: RDF's facts written by a program ---- *)

(* the predicates made, by their property's name: the same handle for the same predicate *)
let predicates : (string, int) Hashtbl.t = Hashtbl.create 16

let predicate ctx a =
  let name = "cepheus.Predicate" in
  try
    let iri = text ctx name a.(0) in
    if iri = "" || String.exists (fun c -> c = ' ' || c = '<' || c = '>' || c = '"') iri then refuse "invalid" "%s: %S is no IRI" name iri;
    let d = map_of ctx name a.(1) in
    let lang = opt_text ctx name a.(2) and datatype = opt_text ctx name a.(3) in
    match C.fields type_keys d with
    | [| Text t; scale; unique; many; to_; od; within; search |] ->
      if bool ctx name unique || bool ctx name many then
        refuse "invalid"
          "%s: a predicate's property takes many values and is not unique, as RDF's: give the field's defaults, and say a one-valued attribute in OWL (owl:FunctionalProperty)"
          name;
      if to_ <> C.Missing || od <> C.Missing || within <> C.Missing then refuse "invalid" "%s: to, onDelete and within are a kind's: a predicate takes none" name;
      let typ = typ_of_text ctx name t scale in
      let search =
        match search with
        | C.Missing -> None
        | C.Text l when Lang.of_name l <> None && typ = Value.Ttext -> Some l
        | v -> C.need ctx name "the name of a language for search, on a Text" v
      in
      let pname =
        match Cepheus_rdf_base.Rdf_kinds.prop_name_of ~pred:iri ~typ ?lang ?datatype () with
        | Ok n -> n
        | Error m -> refuse "invalid" "%s: %s: %s" name iri m
      in
      let h =
        match Hashtbl.find_opt predicates pname with
        | Some h -> h
        | None ->
          let suffix = String.sub pname (4 + String.length iri) (String.length pname - 4 - String.length iri) in
          let f = { fname = "Value"; pname; typ; many = true; unique = false; link = None; within = None; search } in
          let k = { kname = "rdf"; index = kinds.count; keys = C.keys [| "kind"; "Value" |]; fkeys = C.keys [| "Value" |]; fields = [| f |];
                    has_many = true; keep = None; iri = Some (iri, suffix) } in
          ignore (add kinds k);
          let h = add properties (k, 0) in
          Hashtbl.replace predicates pname h;
          h
      in
      C.ok ctx (C.Handle ("cepheus.property", h))
    | _ -> C.need ctx name "a type of property, as cepheus.Text()" a.(1)
  with Refused (code, m) -> failure ctx code m

(* the thing of an IRI, made in a group of its own when missing; two programs that make it at once make two, and
   both then read the same one: the smaller number (Rdf_kinds.thing_of) *)
let thing_iri ctx a =
  let name = "cepheus.Thing" in
  try
    let iri = text ctx name a.(0) in
    let d = db_of ctx name a.(1) in
    let vo = rdf_vocab ctx name d in
    let r = rdf_remote ctx name d in
    match Cepheus_rdf_base.Rdf_kinds.thing_in (r.reads ()) vo iri with
    | Some t -> C.ok ctx (Int t)
    | None -> (
      ignore (commit ctx d ~by:0 ~why:"cepheus: thing" [ Resolve.Add (-1, vo.iri, Text iri) ]);
      match Cepheus_rdf_base.Rdf_kinds.thing_in (r.reads ()) vo iri with
      | Some t -> C.ok ctx (Int t)
      | None -> refuse "conflict" "%s: the thing of %s was made and is not read back" name iri)
  with Refused (code, m) -> failure ctx code m

(* a thing's IRI: missing for a thing that has none (a blank node, or a thing no RDF names) *)
let iri_of ctx a =
  let name = "cepheus.IriOf" in
  try
    let e = int ctx name a.(0) in
    let d = db_of ctx name a.(1) in
    let named = function Some (Value.Text s) when not (String.length s > 2 && s.[0] = '_' && s.[1] = ':') -> C.ok ctx (Text s) | _ -> C.ok ctx C.Missing in
    match local_state d, d.src with
    | Some v, _ -> (
      match Schema.by_name v.schema "rdf/iri" with
      | None -> C.ok ctx C.Missing
      | Some p ->
        let r = ref None in
        Store.iter_values_st v e p (fun x st -> if st = 1 || !r = None then r := Some x);
        named (Option.map (fun x -> Store.value v Value.Ttext x) !r))
    | None, Fork _ -> C.ok ctx C.Missing
    | None, Server s -> (
      (* at the server: its IRIs, the first one (a thing made one with another holds both) *)
      let r = rdf_server_reads ctx name d s.conn s.cdb s.dbname () in
      match r.property_named "rdf/iri" with
      | None -> C.ok ctx C.Missing
      | Some p -> named (match r.values_of e p with x :: _ -> Some x | [] -> None))
  with Refused (code, m) -> failure ctx code m

(* ---- Change: the schema's changes (Migrate, src/migrate.ml), a step a call: the program's function converts the
   values between them (cepheus.ce's Change), since a native calls no function of the program ---- *)

type change_run = { run : Migrate.t; cur : C.ctx ref; cd : db }

let changes : change_run table = table ()
let change_keys = C.keys [| "Change"; "From"; "To"; "Field"; "Kind" |]
let step_keys = C.keys [| "Wait"; "Values" |]

(* where a change reads and writes: a fork's state; a server's, through questions (as Client.migrate) *)
let change_source d (cur : C.ctx ref) change =
  (* at the start, and at each write: a program connected again may have found an older server *)
  let check () =
    match d.src with
    | Server s when Client.fills_from change && s.conn.cl.spoken < 16 -> refuse "invalid" "%s" (Client.no_migrate_from s.conn.cl.spoken)
    | _ -> ()
  in
  check ();
  let write ~why ops = match check (); commit !cur d ~by:0 ~why ops with _ -> Ok () | exception Refused (code, message) -> Error { Migrate.code; message } in
  match d.src with
  | Fork f -> Migrate.local ~view:(fun () -> f.fv) ~write
  | Server s ->
    let find query extra order =
      match
        if Client.unknown_there s.conn.cl.spoken query then Wire.Rows { group = 0; cols = 0; rows = [] }
        else Conn.read (park !cur) s.conn (Wire.Find { db = target d.src; query; select = Wire.Give [||]; extra; order; timeout = 0 })
      with
      | Wire.Rows rw -> rw.rows
      | Wire.Err e -> raise (Migrate.Failed { code = e.code; message = e.message })
      | _ -> raise (Migrate.Failed { code = "protocol"; message = "an unexpected reply to Find" })
    in
    Migrate.remote ~find ~write

let change_start ctx a =
  let name = "cepheus.Change" in
  try
    let d = db_of ctx name a.(0) in
    let field v = let k, i = property_of ctx name v in k, k.fields.(i) in
    let change =
      match C.fields change_keys (map_of ctx name a.(1)) with
      | [| Text "rename"; from; to_; _; _ |] -> (
        let k, f = field to_ in
        match from with
        | C.Text s when String.contains s '/' -> Migrate.Rename (s, f.pname)
        | C.Text s -> Migrate.Rename (k.kname ^ "/" ^ s, f.pname)
        | v -> C.need ctx name "the field's former name, as Rename(\"Name\", Client.FullName)" v)
      | [| Text "migrate"; C.Missing; _; v; _ |] -> let _, f = field v in Migrate.Retype { name = f.pname; typ = f.typ; many = f.many; unique = f.unique }
      | [| Text "migrate"; from; _; v; _ |] ->
        (* Migrate(field, fn, from = old): the old one's values into this one, another property *)
        let _, f = field v and _, o = field from in
        Migrate.Into (o.pname, { name = f.pname; typ = f.typ; many = f.many; unique = f.unique })
      | [| Text "drop"; _; _; C.Missing; (C.Handle ("cepheus.property", _) as p) |] -> let _, f = field p in Migrate.Drop f.pname
      | [| Text "drop"; _; _; fname; k |] -> let k = kind_of ctx name k in Migrate.Drop (k.kname ^ "/" ^ text ctx name fname)
      | [| Text "alter"; _; _; v; _ |] ->
        let _, f = field v in
        Migrate.Alter (f.pname, { unique = f.unique; link = f.link; within = f.within; search = f.search })
      | _ -> C.need ctx name "a change, as cepheus.Rename, Migrate, Drop or Alter gives it" a.(1)
    in
    let cur = ref ctx in
    C.ok ctx (C.Handle ("cepheus.change", add changes { run = Migrate.start (change_source d cur change) change; cur; cd = d }))
  with Refused (code, m) -> failure ctx code m

let change_of ctx name = function
  | C.Handle ("cepheus.change", i) as v -> (match entry changes i with Some c -> i, c | None -> C.need ctx name "a change under way" v)
  | v -> C.need ctx name "a change under way" v

(* its next step: Ok missing once done (a fork's retired facts then swept), {Wait} seconds, or {Values}: a list of
   each thing's values to convert *)
let change_step ctx a =
  let name = "cepheus.Change" in
  let i, c = change_of ctx name a.(0) in
  c.cur := ctx;
  let finish () = changes.items.(i) <- None in
  try
    match Migrate.step c.run with
    | Ok Migrate.Finished -> (
      finish ();
      c.cd.resolved <- [||];
      match c.cd.src with
      | Fork f -> (
        let write ~why ops = match commit ctx c.cd ~by:0 ~why ops with _ -> Ok () | exception Refused (code, message) -> Error { Migrate.code; message } in
        match Migrate.sweep ~view:(fun () -> f.fv) ~write with Ok _ -> C.ok ctx C.Missing | Error e -> failure ctx e.code e.message)
      | Server _ -> C.ok ctx C.Missing)
    | Ok (Migrate.Wait s) -> C.ok ctx (C.record ctx step_keys [| Float s; Missing |])
    | Ok (Migrate.Convert rows) ->
      let typ = match Migrate.converting c.run with Some (t, _) -> t | None -> Value.Ttext in
      C.pay ctx (List.length rows);
      let rows = Array.of_list (List.map (fun (_, vs) -> C.list ctx (Array.of_list (List.map (to_cesia typ) vs))) rows) in
      C.ok ctx (C.record ctx step_keys [| Missing; C.list ctx rows |])
    | Error e -> finish (); failure ctx e.code e.message
  with Refused (code, m) -> finish (); failure ctx code m

(* the new values of the things the last step gave, each thing's in its order: missing, no value *)
let change_give ctx a =
  let name = "cepheus.Change" in
  let i, c = change_of ctx name a.(0) in
  c.cur := ctx;
  try
    let outs =
      match Migrate.converting c.run with
      | None -> refuse "invalid" "no values were asked for"
      | Some (_, (d : Schema.prop)) ->
        Array.to_list
          (Array.map
             (fun vs -> Array.to_list (Array.map (function C.Missing -> None | x -> Some (of_cesia d.name d.typ x)) (list_of ctx name vs)))
             (list_of ctx name a.(1)))
    in
    match Migrate.give c.run outs with Ok () -> C.ok ctx C.Missing | Error e -> changes.items.(i) <- None; failure ctx e.code e.message
  with Refused (code, m) -> changes.items.(i) <- None; failure ctx code m

(* ---- Define: rules, written as Cepheus.define writes them (a rule is a schema thing: its name and its text) ---- *)

let rule_keys = C.keys [| "Rule"; "Vars"; "Body" |]
let body_keys = C.keys [| "Where"; "Then"; "Errors" |]
let where_give = C.keys [| "Where"; "Give" |]

(* the schema's named things of a database: (id, name), and the rules' texts: (id, text); read where Find reads *)
let named ctx d =
  let rows p =
    let q = { Query.vars = 2; where = [ { Query.e = Var 0; p; v = Var 1 } ]; ranges = [] } in
    match local_state d with
    | Some v ->
      let a = Answer.answer v q (Wire.Give [| 0; 1 |]) in
      List.init a.n (fun r -> a.word r 0, Store.text v (a.word r 1))
    | None -> (
      match d.src with
      | Fork _ -> []
      | Server s -> (
        match Conn.read (park ctx) s.conn (Wire.Find { db = target d.src; query = q; select = Wire.Give [| 0; 1 |]; extra = []; order = Question.Top.none; timeout = 0 }) with
        | Wire.Rows rw -> List.filter_map (function [| Value.Link e; Value.Text t |] | [| Value.Int e; Value.Text t |] -> Some (e, t) | _ -> None) rw.rows
        | rep -> server_error rep "Define"))
  in
  rows Schema.p_name, rows Schema.p_rule

let rule_of ctx name d v =
  match C.fields rule_keys (map_of ctx name v) with
  | [| C.Text rname; C.Int n; body |] -> (
    match C.fields body_keys (map_of ctx name body) with
    | [| C.List wl; head; errs |] ->
      (* the Binds and Tests apart: the question reads the patterns, Not and Optional; their variables numbered with
         the question's (each one it uses) *)
      let items = List.init (C.length wl) (C.item ctx wl) in
      let steps = List.filter is_step items in
      let w = C.list ctx (Array.of_list (List.filter (fun x -> not (is_step x)) items)) in
      let qn = question ~uses:(head :: steps) ctx name d (C.record ctx where_give [| w; C.record ctx (C.keys [||]) [||] |]) n in
      let var_of = function C.Handle ("cepheus.variable", k) when k < n && qn.ren.(k) >= 0 -> Some qn.ren.(k) | _ -> None in
      let steps =
        List.map
          (fun st ->
            match st with
            | C.Map m | C.Struct m -> (
              match C.fields bind_keys m, C.fields test_keys m with
              | [| x; e; err |], [| C.Missing |] -> (
                let error = match err with C.Missing -> None | v -> (match var_of v with Some k -> Some k | None -> C.need ctx name "a variable for formula.Bind's error" v) in
                match var_of x with
                | Some j -> Rules.bind ?error j (expr_of ctx name var_of e)
                | None -> C.need ctx name "a variable first in formula.Bind" x)
              | _, [| e |] -> Rules.test (expr_of ctx name var_of e)
              | _ -> C.need ctx name "formula.Bind or formula.Test" st)
            | v -> C.need ctx name "formula.Bind or formula.Test" v)
          steps
      in
      (* a Not of Where is the rule's k-th Not: its patterns' properties [Rules.absent k p], its conditions the ranges
         of its own variables *)
      let nots = ref 0 and npats = ref [] and nranges = ref [] and opts = ref [] in
      List.iter
        (function
          | Question.Ask.Optional q -> opts := Rules.optional q :: !opts
          | Question.Ask.Not items ->
            let k = !nots in
            incr nots;
            List.iter
              (function
                | Question.Ask.Pattern (q : Query.pattern) -> npats := { q with p = Rules.absent k q.p } :: !npats
                | Range (j, lo, hi) ->
                  (* a condition inside Not is on one of its own variables: on another, it would hold for the rule *)
                  if List.exists (fun (q : Query.pattern) -> q.e = Query.Var j || q.v = Query.Var j) qn.query.where then
                    refuse "invalid" "rule %s: a condition inside Not is on a variable of its own (in no pattern outside Not)" rname;
                  nranges := (j, lo, hi) :: !nranges
                | _ -> refuse "invalid" "rule %s: a Not of a rule holds patterns, Above, Below and Between" rname)
              items
          | _ -> refuse "invalid" "rule %s: a rule's Where holds patterns, Not, Optional, Above, Below, Between, formula.Bind and formula.Test; Or, In, Prefix, Less and Match are for questions" rname)
        qn.extra;
      if !nots > Rules.max_nots then refuse "invalid" "rule %s: at most %d Nots" rname Rules.max_nots;
      let head =
        match head with
        | C.Text "cepheus.Never" -> Rules.Never
        | C.List l when C.length l = 3 ->
          let var = function C.Handle ("cepheus.variable", k) when k < n -> Some qn.ren.(k) | _ -> None in
          let e = C.item ctx l 0 and p = C.item ctx l 1 and x = C.item ctx l 2 in
          let k, i = property_of ctx name p in
          let f = k.fields.(i) in
          let e = match var e, e with Some j, _ -> Query.Var j | None, C.Int t -> Query.Thing t | _ -> C.need ctx name "a variable or a thing's id first in Then" e in
          let pid = (resolve_kind d k).ids.(i) in
          (* Sum, Min, Max of a variable, or Count: the head gives the property that aggregate of its answers; Over
             of a variable and a function: the function of their values *)
          let agg f = Some f in
          (match x with
          | (C.Map m | C.Struct m) when (match C.fields over_keys m with [| C.Missing; _ |] -> false | _ -> true) -> (
            match C.fields over_keys m with
            | [| s; fn |] when var s <> None -> Rules.Give (Rules.over_head e pid ~var:(Option.get (var s)) (expr_of ctx name (fun _ -> None) fn))
            | _ -> C.need ctx name "Over: a variable of the rule and a formula.Lambda of one parameter" x)
          | _ ->
          let a, v =
            match x with
            | C.Map m | C.Struct m -> (
              match C.fields aggregate_keys m with
              | [| s; C.Missing; C.Missing; C.Missing |] when var s <> None -> agg `Sum, Query.Var (Option.get (var s))
              | [| C.Missing; s; C.Missing; C.Missing |] when var s <> None -> agg `Min, Query.Var (Option.get (var s))
              | [| C.Missing; C.Missing; s; C.Missing |] when var s <> None -> agg `Max, Query.Var (Option.get (var s))
              | [| C.Missing; C.Missing; C.Missing; C.Bool true |] -> agg `Count, Query.Val (Value.Int 0)
              | _ -> C.need ctx name "a value of Then: a variable, a value, or Sum, Min, Max of a variable, or Count()" x)
            | _ -> None, (match var x with Some j -> Query.Var j | None -> Query.Val (value_in d f.pname f.typ x))
          in
          Rules.Give { Query.e; p = (match a with Some g -> Rules.aggregate g pid | None -> pid); v })
        | v -> C.need ctx name "Then: a pattern [thing, property, value], or cepheus.Never" v
      in
      (* Errors: the property the rule's errors go to *)
      let errs =
        match errs with
        | C.Missing -> []
        | p -> let k, i = property_of ctx name p in [ Rules.errors_into (resolve_kind d k).ids.(i) ]
      in
      { Rules.name = rname; vars = qn.query.vars; where = qn.query.where @ List.rev !opts @ steps @ List.rev !npats @ errs;
        ranges = qn.query.ranges @ List.rev !nranges; head }
    | _ -> C.need ctx name "a rule {Where: [patterns], Then: pattern, Errors: property}" body)
  | _ -> C.need ctx name "a rule, as cepheus.Rule makes it" v

(* ---- a question of the package's own, whose answers are things: their ids, read where Find reads ---- *)

let ask_ids ctx d (q : Query.t) extra =
  let cols = Array.init q.vars Fun.id in
  match local_state d with
  | Some v -> (
    match Answer.answer ~extra v q (Wire.Give cols) with
    | a -> List.init a.n (fun r -> Array.map (fun c -> a.word r c) cols)
    | exception Pages.Unreadable m -> refuse "damaged" "%s" m)
  | None -> (
    match d.src with
    | Fork _ -> []
    | Server s -> (
      match Conn.read (park ctx) s.conn (Wire.Find { db = target d.src; query = q; select = Wire.Give cols; extra; order = Question.Top.none; timeout = 0 }) with
      | Wire.Rows rw -> List.map (Array.map (function Value.Link e | Value.Int e -> e | _ -> refuse "protocol" "an unexpected row")) rw.rows
      | rep -> server_error rep "a question"))

(* ---- Same: the class of a thing, the things the rules made the same as it (cepheus/same) ---- *)

let same_of ctx a =
  let name = "cepheus.Same" in
  try
    let d = db_of ctx name a.(0) in
    let x = int ctx name a.(1) in
    let ids =
      match local_state d with
      | Some v -> Query.same v x
      | None -> (
        (* at the server: the things whose cepheus/same is x's representative (a question reads a thing it names as
           its representative); then, when x is one of them, the representative, x's own cepheus/same: the question
           names x by a range of one link, which is read as written (a link of In or of a pattern would be read as
           the representative, which has none) *)
        let pat e v : Query.pattern = { e; p = Schema.p_same; v } in
        let one q = List.map (fun r -> r.(0)) (ask_ids ctx d q []) in
        match one { Query.vars = 1; where = [ pat (Var 0) (Thing x) ]; ranges = [] } with
        | [] -> [ x ]
        | members when not (List.mem x members) -> List.sort compare (x :: members)
        | members -> (
          match one { Query.vars = 2; where = [ pat (Var 1) (Var 0) ]; ranges = [ 1, Value.Link x, Value.Link x ] } with
          | [ r ] -> List.sort compare (r :: members)
          | _ -> refuse "conflict" "%s: the class of %d changed while it was read: read it again" name x))
    in
    C.ok ctx (C.list ctx (Array.of_list (List.map (fun e -> C.Int e) ids)))
  with Refused (code, m) -> failure ctx code m

(* ---- the library OWL 2 RL (the package cesia/cepheus/owl): owl.Rl() names its rules, {Rule: "owl/cax-sco",
   Library: "owl"}, and Define takes them from the engine's library (Cepheus.Owl.rl), for this database ---- *)

let library_keys = C.keys [| "Rule"; "Library" |]

(* the library and name of a rule of a library (OWL 2 RL's "owl", the EL reasoner's "dl"), or None for a rule of the
   program's own *)
let library_rule ctx name v =
  match v with
  | C.Map m | C.Struct m -> (
    match C.fields library_keys m with
    | [| _; C.Missing |] -> None
    | [| C.Text r; C.Text ("owl" | "dl" as l) |] -> Some (l, r)
    | _ -> C.need ctx name "a rule of a library, as owl.Rl() or dl.El() gives it" v)
  | _ -> None

(* the ids of OWL 2 RL's vocabulary in this database (declared by owl.Vocabulary, a kind given to Connect or Fork, as
   Cepheus.Owl.setup declares it), and owl:Thing and owl:Nothing, made once in a group of their own *)
let owl_of ctx d =
  let ids =
    List.map
      (fun (n, typ, many, unique) ->
        match declared d n with
        | Some (p, (x : Schema.prop)) when x.typ = typ && x.many = many && x.unique = unique -> p
        | Some _ -> refuse "invalid" "%s is declared in this database otherwise than in OWL 2 RL's vocabulary" n
        | None -> refuse "invalid" "OWL 2 RL's rules need its vocabulary: give owl.Vocabulary to Connect (or Fork)")
      Owl.vocabulary
  in
  let builtin = List.nth ids (List.length ids - 1) in
  let find s =
    match ask_ids ctx d { Query.vars = 1; where = [ { e = Var 0; p = builtin; v = Val (Text s) } ]; ranges = [] } [] with
    | r :: _ -> Some r.(0)
    | [] -> None
  in
  let rec go tries =
    match find "Thing", find "Nothing" with
    | Some thing, Some nothing -> Owl.make ids ~thing ~nothing
    | t, n ->
      if tries = 0 then refuse "conflict" "owl:Thing and owl:Nothing could not be made: Define again";
      let ops = (if t = None then [ Resolve.Add (-1, builtin, Text "Thing") ] else []) @ if n = None then [ Resolve.Add (-2, builtin, Text "Nothing") ] else [] in
      (* another program that made them at once: read again *)
      (match commit ctx d ~by:0 ~why:"cepheus: owl" ops with _ -> () | exception Refused (("unique" | "conflict"), _) -> ());
      go (tries - 1)
  in
  go 3

(* the EL reasoner's rule (Cepheus.Dl.el) for this database: its vocabulary declared (dl.Vocabulary and
   owl.Vocabulary, kinds given to Connect or Fork, as Cepheus.Dl.setup declares them; dl.Inputs when given), owl:Thing
   made *)
let dl_rule ctx d =
  let ids =
    List.filter_map
      (fun ((n, typ, many, unique) as v) ->
        match declared d n with
        | Some (p, (x : Schema.prop)) when x.typ = typ && x.many = many && x.unique = unique -> Some p
        | Some _ -> refuse "invalid" "%s is declared in this database otherwise than in the EL reasoner's vocabulary" n
        | None when List.mem v El_hook.self_inputs -> None
        | None -> refuse "invalid" "the EL reasoner needs its vocabulary: give owl.Vocabulary and dl.Vocabulary to Connect (or Fork)")
      El_hook.vocabulary
  in
  let owl = owl_of ctx d in
  El_hook.rule ~thing:owl.thing ~reasoner:(List.hd ids)

(* the new rules and the changed ones in one group, as Cepheus.define: a name taken by a property is refused, a race
   for a free id (another program defining at once) is read again *)
let define ctx a =
  let name = "cepheus.Define" in
  try
    let d = db_of ctx name a.(0) in
    let items = list_of ctx name a.(1) in
    (* the program's rules first, then those of the library, which may write owl:Thing and owl:Nothing *)
    let own = Array.map (fun v -> match library_rule ctx name v with Some r -> Error r | None -> Ok (rule_of ctx name d v)) items in
    let library = lazy (Owl.rl (owl_of ctx d)) in
    let rules =
      Array.to_list
        (Array.map
           (function
             | Ok r -> r
             | Error ("dl", "dl/el") -> dl_rule ctx d
             | Error ("dl", n) -> refuse "invalid" "%s is no rule of the EL reasoner: dl.El() gives its rule" n
             | Error (_, n) -> (
               match List.find_opt (fun (r : Rules.t) -> r.name = n) (Lazy.force library) with
               | Some r -> r
               | None -> refuse "invalid" "%s is no rule of OWL 2 RL: owl.Rl() gives its rules" n))
           own)
    in
    let rec go tries =
      let names, texts = named ctx d in
      let next = ref Schema.first_prop in
      let free () =
        while List.mem_assoc !next names do incr next done;
        let p = !next in
        incr next;
        p
      in
      let ops =
        List.concat_map
          (fun (r : Rules.t) ->
            let text = Rules.to_text r in
            match List.find_opt (fun (_, n) -> n = r.name) names with
            | Some (id, _) when List.mem_assoc id texts -> if List.assoc id texts = text then [] else [ Resolve.Add (id, Schema.p_rule, Text text) ]
            | Some _ -> refuse "invalid" "%s is the name of a property" r.name
            | None ->
              let id = free () in
              [ Resolve.Expect (id, Schema.p_name, None); Add (id, Schema.p_name, Text r.name); Add (id, Schema.p_rule, Text text) ])
          rules
      in
      if ops <> [] then
        match commit ctx d ~by:0 ~why:"cepheus: rules" ops with
        | _ -> ()
        | exception Refused ("conflict", _) when tries > 0 -> go (tries - 1)
    in
    go 8;
    C.ok ctx C.Missing
  with Refused (code, m) -> failure ctx code m

(* ---- Locale: the zone and language of a database's formulas, and its clock's day (Formula_clock) ---- *)

(* the clock of a database read at its server: the things that hold the clock's properties (ids given) *)
let server_clock ctx (s : Conn.t) (cdb : Client.db) ~today_p ~locale_p =
  let rows p =
    let q = { Query.vars = 2; where = [ { Query.e = Var 0; p; v = Var 1 } ]; ranges = [] } in
    match Conn.read (park ctx) s (Wire.Find { db = cdb.handle; query = q; select = Wire.Give [| 0; 1 |]; extra = []; order = Question.Top.none; timeout = 0 }) with
    | Wire.Rows rw -> List.sort compare (List.filter_map (function [| Value.Link e; x |] | [| Value.Int e; x |] -> Some (e, x) | _ -> None) rw.rows)
    | rep -> server_error rep "cepheus.Locale"
  in
  let locs = rows locale_p and days = rows today_p in
  let thing = match locs, days with (e, _) :: _, _ -> e | [], (e, _) :: _ -> e | [], [] -> -1 in
  if thing < 0 then Formula_clock.none, false
  else
    let zone, language = match List.assoc_opt thing locs with Some (Value.Text t) -> Formula_clock.parse_locale t | _ -> "UTC", "en" in
    let today = match List.assoc_opt thing days with Some (Value.Date ms) -> Some ms | _ -> None in
    { Formula_clock.thing; zone; language; today }, List.mem_assoc thing locs

(* the locale and today's clock fact, in one group (Resolve.clock_ops; at a server read here or there); a race for
   a new property is read again *)
let locale ctx a =
  let name = "cepheus.Locale" in
  try
    let d = db_of ctx name a.(0) in
    not_view name d;
    let l = text ctx name a.(1), text ctx name a.(2) in
    (match Formula_clock.check_locale l with Error m -> refuse "invalid" "%s" m | Ok () -> ());
    let now = Formula_hook.now_ms () in
    let rec go tries =
      let ops =
        match local_state d, d.src with
        | Some v, _ -> (match Resolve.clock_ops ~locale:l v ~now with Ok ops -> ops | Error m -> refuse "invalid" "%s" m)
        | None, Server s -> (
          match Client.declare_via (conn_via ctx s.conn s.cdb) s.dbname [ Schema.today_prop; Schema.locale_prop ] with
          | Error e -> refuse e.code "%s" e.message
          | Ok (cdb, ids) ->
            s.cdb <- cdb;
            let today_p, locale_p = match ids with [ a; b ] -> a, b | _ -> refuse "protocol" "an unexpected reply to a declaration" in
            let c, has_locale = server_clock ctx s.conn cdb ~today_p ~locale_p in
            List.map (fun (e, p, x) -> Resolve.Add (e, p, x)) (Formula_clock.facts ~locale:l c ~has_locale ~today_p ~locale_p ~now))
        | None, Fork _ -> []
      in
      if ops <> [] then
        match commit ctx d ~by:0 ~why:"cepheus: locale" ops with
        | _ -> ()
        | exception Refused ("conflict", _) when tries > 0 -> go (tries - 1)
    in
    go 8;
    C.ok ctx C.Missing
  with Refused (code, m) -> failure ctx code m

(* FormulaSteps: the steps a formula may take in a database (Formula_clock.steps), in one group (Resolve.steps_ops; at a
   server read here or there) *)
let steps_there ctx (s : Conn.t) (cdb : Client.db) p =
  let q = { Query.vars = 2; where = [ { Query.e = Var 0; p; v = Var 1 } ]; ranges = [] } in
  match Conn.read (park ctx) s (Wire.Find { db = cdb.handle; query = q; select = Wire.Give [| 0; 1 |]; extra = []; order = Question.Top.none; timeout = 0 }) with
  | Wire.Rows rw -> List.sort compare (List.filter_map (function [| Value.Link e; Value.Int n |] | [| Value.Int e; Value.Int n |] -> Some (e, n) | _ -> None) rw.rows)
  | rep -> server_error rep "cepheus.FormulaSteps"

let formula_steps ctx a =
  let name = "cepheus.FormulaSteps" in
  try
    let d = db_of ctx name a.(0) in
    not_view name d;
    let n = match a.(1) with C.Int n -> n | v -> C.need ctx name "a number of steps" v in
    (match Formula_clock.check_steps n with Error m -> refuse "invalid" "%s" m | Ok () -> ());
    let rec go tries =
      let ops =
        match local_state d, d.src with
        | Some v, _ -> (match Resolve.steps_ops v n with Ok ops -> ops | Error m -> refuse "invalid" "%s" m)
        | None, Server s -> (
          match Client.declare_via (conn_via ctx s.conn s.cdb) s.dbname [ Schema.steps_prop ] with
          | Error e -> refuse e.code "%s" e.message
          | Ok (cdb, ids) -> (
            s.cdb <- cdb;
            let p = List.hd ids in
            match steps_there ctx s.conn cdb p with
            | (_, m) :: _ when m = n -> []
            | (e, _) :: _ -> [ Resolve.Add (e, p, Value.Int n) ]
            | [] -> [ Resolve.Add (-1, p, Value.Int n) ]))
        | None, Fork _ -> []
      in
      if ops <> [] then
        match commit ctx d ~by:0 ~why:"cepheus: formula steps" ops with
        | _ -> ()
        | exception Refused ("conflict", _) when tries > 0 -> go (tries - 1)
    in
    go 8;
    C.ok ctx C.Missing
  with Refused (code, m) -> failure ctx code m

(* ---- the formula language: its functions, and a formula evaluated for a preview ---- *)

let function_keys = C.keys [| "Name"; "Category"; "Min"; "Max"; "Volatile" |]
let error_keys = C.keys [| "Error" |]

(* a value as a formula's literal *)
let lit (x : Value.t) : Expr.t =
  Lit (x, match x with Int _ -> Tint | Float _ -> Tfloat | Bool _ -> Tbool | Date _ -> Tdate | Link _ -> Tlink | Money _ -> Tmoney 2 | Text _ -> Ttext)

(* every function of the library (Formula_hook.catalog), by name: [{Name, Category, Min, Max, Volatile}] *)
let functions ctx _ =
  match Formula_hook.catalog () with
  | l ->
    let l = List.sort (fun (a : Formula_hook.entry) b -> compare a.name b.name) l in
    C.ok ctx
      (C.list ctx
         (Array.of_list
            (List.map
               (fun (e : Formula_hook.entry) -> C.record ctx function_keys [| Text e.name; Text e.category; Int e.min_args; Int e.max_args; Bool e.volatile |])
               l)))
  | exception Formula_hook.Refused m -> failure ctx "invalid" m

(* the clock of a database (its day, its zone, its language), where its formulas read it: none without one *)
let clock_of ctx (d : db) =
  match local_state d, d.src with
  | Some v, _ -> Formula_clock.read v
  | None, Server s -> (
    match Client.prop s.cdb Schema.today_name, Client.prop s.cdb Schema.locale_name with
    | Some today_p, Some locale_p -> fst (server_clock ctx s.conn s.cdb ~today_p ~locale_p)
    | _ -> Formula_clock.none)
  | None, Fork _ -> Formula_clock.none

(* the steps a formula may take in a database *)
let steps_of ctx (d : db) =
  match local_state d, d.src with
  | Some v, _ -> Formula_clock.steps v
  | None, Server s -> (
    match Client.prop s.cdb Schema.steps_name with
    | Some p -> (match steps_there ctx s.conn s.cdb p with (_, n) :: _ -> max 1 (min Formula_hook.max_steps n) | [] -> Formula_hook.default_steps)
    | None -> Formula_hook.default_steps)
  | None, Fork _ -> Formula_hook.default_steps

(* A formula evaluated here, a preview of a rule's column: [vars] the values of its names (formula.Name), as LET
   gives them; [db] the clock and the locale it reads (TODAY: its day; without a database, or a clock, TODAY is
   #N/A, the zone UTC, the language "en"). Ok of its value (a list for an array, missing for a blank), or of
   {Error: code}. NOW and RAND are as in Find: the time and the chance of the call. *)
let evaluate ctx a =
  let name = "cepheus.Evaluate" in
  try
    let f = expr_of ctx name (fun _ -> None) a.(0) in
    let lets =
      match a.(1) with
      | C.Missing -> []
      | v ->
        let m = map_of ctx name v in
        let ks = C.names m and vs = C.values m in
        List.concat (List.init (Array.length ks) (fun i -> [ Expr.Name ks.(i); (match vs.(i) with C.Missing -> Expr.Blank | x -> lit (any_value ctx name x)) ]))
    in
    let f = if lets = [] then f else Expr.Call ("LET", lets @ [ f ]) in
    (match Formula_hook.check f with Ok () -> () | Error m -> refuse "invalid" "%s" m | exception Formula_hook.Refused m -> refuse "invalid" "%s" m);
    let c, steps =
      match a.(2) with
      | C.Missing -> Formula_clock.none, Formula_hook.default_steps
      | v -> let d = db_of ctx name v in clock_of ctx d, steps_of ctx d
    in
    let env = { Formula_hook.var = (fun _ -> None); today = c.today; zone = Formula_clock.zone_of c.zone; language = c.language } in
    let out (x, ty) = to_cesia ty (Question.Ask.cell_of (x, ty)) in
    let r =
      match Formula_hook.eval ~steps env f with
      | Value (x, ty) -> out (x, ty)
      | Values l -> C.list ctx (Array.of_list (List.map out l))
      | Blank -> C.Missing
      | Error code -> C.record ctx error_keys [| Text code |]
    in
    C.ok ctx r
  with Refused (code, m) -> failure ctx code m

(* ---- Schema: the room of a database's schema ---- *)

let schema_keys = C.keys [| "Properties"; "Rules"; "Free" |]

let schema ctx a =
  let name = "cepheus.Schema" in
  try
    let d = db_of ctx name a.(0) in
    let u =
      match local_state d with
      | Some v -> Resolve.schema_use v
      | None -> (
        (* at the server: the numbers held by a name (properties, rules), and the rules among them *)
        let names, rules = named ctx d in
        let props = match d.src with Server s -> s.cdb.props | Fork _ -> [] in
        let held = Hashtbl.create 64 in
        let room e = e >= Schema.first_prop && e < Schema.first_thing in
        List.iter (fun (e, _) -> if room e then Hashtbl.replace held e ()) names;
        List.iter (fun (e, _) -> if room e then Hashtbl.replace held e ()) props;
        { Schema.properties = List.length (List.filter (fun (e, _) -> room e) props); rules = List.length (List.filter (fun (e, _) -> room e) rules);
          free = Schema.room - Hashtbl.length held })
    in
    C.ok ctx (C.record ctx schema_keys [| Int u.properties; Int u.rules; Int u.free |])
  with Refused (code, m) -> failure ctx code m

(* ---- Snippet: a text's best window for a search, and its matched words, here (no server) ---- *)

let snippet_keys = C.keys [| "Text"; "Marks" |]

let snippet ctx a =
  let name = "cepheus.Snippet" in
  let text = text ctx name a.(0) and q = text ctx name a.(1) and lang = text ctx name a.(2) in
  let width = match a.(3) with C.Missing -> 200 | C.Int w when w >= 1 -> w | v -> C.need ctx name "a width of 1 byte or more" v in
  match Lang.of_name lang with
  | None -> failure ctx "invalid" (Printf.sprintf "the languages of a search are %s, not %S" (String.concat ", " Lang.names) lang)
  | Some l -> (
    match (Fulltext.get ()).snippet ~width l q text with
    | t, marks ->
      C.ok ctx (C.record ctx snippet_keys [| C.Text t; C.list ctx (Array.of_list (List.map (fun (s, e) -> C.list ctx [| C.Int s; C.Int e |]) marks)) |])
    | exception Query.Bad m -> failure ctx "invalid" m
    | exception Search_hook.Unavailable m -> failure ctx "invalid" m)

(* ---- SPARQL 1.1 over the database's RDF (Cepheus_sparql): a query and an update where the database is read here (a
   fork, or the server's machine); from elsewhere, the server's HTTP endpoint ([sparql] in cluster.toml) ---- *)

module Sq = Cepheus_sparql.Sparql_query
module Su = Cepheus_sparql.Sparql_update
module St = Cepheus_sparql.Sparql_term

let iri_keys = C.keys [| "Iri" |]
let blank_keys = C.keys [| "Blank" |]
let lit_keys = C.keys [| "Literal"; "Lang"; "Datatype" |]
let triple_keys = C.keys [| "S"; "P"; "O" |]
let rows_keys = C.keys [| "Vars"; "Rows" |]
let summary_keys = C.keys [| "Group"; "Added"; "Removed" |]

(* a term of an answer as a value of Cesia: a string a Text, an xsd:integer an Int, an xsd:double a Float, a boolean
   a Bool; an IRI {Iri}, a blank node {Blank}, any other literal {Literal, Lang} or {Literal, Datatype} *)
let cesia_term ctx (t : St.t) : C.value =
  match t with
  | St.Iri s -> C.record ctx iri_keys [| Text s |]
  | St.Bnode b -> C.record ctx blank_keys [| Text b |]
  | St.Thing x -> C.record ctx blank_keys [| Text ("b" ^ string_of_int x) |]
  | St.Lit l when l.lang <> "" -> C.record ctx lit_keys [| Text l.lex; Text l.lang; Missing |]
  | St.Lit l when l.dt = St.xsd_string -> Text l.lex
  | St.Lit l -> (
    match St.value_of_lit l with
    | St.Vnum (St.I n) when l.dt = St.xsd_integer -> Int n
    | St.Vnum (St.Db f) -> Float f
    | St.Vbool b -> Bool b
    | _ -> C.record ctx lit_keys [| Text l.lex; Missing; Text l.dt |])

(* a parameter: a value of Cesia as a term, the same mapping back; never text pasted into the query *)
let param_term ctx name (v : C.value) : St.t =
  match v with
  | C.Text s -> St.str s
  | C.Int n -> St.int n
  | C.Float f -> St.of_num (St.Db f)
  | C.Bool b -> St.bool b
  | C.Map m | C.Struct m -> (
    let ks = C.names m and vs = C.values m in
    let get k = let r = ref C.Missing in Array.iteri (fun i n -> if n = k then r := vs.(i)) ks; !r in
    match get "Iri", get "Literal" with
    | C.Text s, C.Missing -> St.Iri s
    | C.Missing, C.Text lex -> (
      match get "Lang", get "Datatype" with
      | C.Text l, C.Missing -> St.lit ~lang:l lex
      | C.Missing, C.Text dt -> St.Lit { lex; dt; lang = "" }
      | C.Missing, C.Missing -> St.str lex
      | _ -> refuse "invalid" "%s: a literal has a Lang or a Datatype, not both" name)
    | _ -> refuse "invalid" "%s: a parameter is a Text, an Int, a Float, a Bool, cepheus.Iri(...) or cepheus.Literal(...)" name)
  | v -> C.need ctx name "a Text, an Int, a Float, a Bool, an Iri or a Literal" v

let sparql_view name d =
  match local_state d with
  | Some v -> v
  | None -> refuse "remote" "%s reads where the database is read here (a fork, or the server's machine); from elsewhere, the server's SPARQL endpoint over HTTP ([sparql] in its cluster.toml)" name

let sparql ctx a =
  let name = "cepheus.Sparql" in
  try
    let d = db_of ctx name a.(0) in
    let text = text ctx name a.(1) in
    let params =
      match a.(2) with
      | C.Missing -> []
      | C.Map m | C.Struct m -> Array.to_list (Array.map2 (fun k v -> k, param_term ctx name v) (C.names m) (C.values m))
      | v -> C.need ctx name "a map of parameters" v
    in
    let timeout = timeout_of ctx name (if Array.length a > 3 then a.(3) else C.Missing) in
    let v = sparql_view name d in
    let opts = { Sq.default_options with timeout } in
    let parsed = try Cepheus_sparql.Sparql_parse.query text with Cepheus_sparql.Sparql_parse.Syntax (l, c, m) -> refuse "syntax" "%d:%d: %s" l c m in
    let q = if params = [] then parsed else { parsed with where = Cepheus_sparql.Sparql_ast.Values (List.map fst params, [ List.map (fun (_, t) -> Some t) params ]) :: parsed.where } in
    match Sq.run_parsed ~opts v q with
    | Ok (Sq.Rows r) ->
      let keys = C.keys (Array.of_list r.vars) in
      let rows = Array.of_list (List.map (fun row -> C.record ctx keys (Array.of_list (List.map (function Some t -> cesia_term ctx t | None -> C.Missing) row))) r.rows) in
      C.pay ctx (Array.length rows);
      C.ok ctx (C.record ctx rows_keys [| C.list ctx (Array.of_list (List.map (fun v -> C.Text v) r.vars)); C.list ctx rows |])
    | Ok (Sq.Bool b) -> C.ok ctx (Bool b)
    | Ok (Sq.Graph ts) ->
      let l = Array.of_list (List.map (fun (s, p, o) -> C.record ctx triple_keys [| cesia_term ctx s; cesia_term ctx p; cesia_term ctx o |]) ts) in
      C.pay ctx (Array.length l);
      C.ok ctx (C.list ctx l)
    | Error (Sq.Syntax (l, c, m)) -> refuse "syntax" "%d:%d: %s" l c m
    | Error Sq.Timeout -> refuse "timeout" "the query passed its time"
    | Error e -> refuse "invalid" "%s" (Sq.error_message e)
  with Refused (code, m) -> failure ctx code m

(* an update: worked out on a fork of the state read here, written as one group (through the server for a database
   of a server, with the program's token and rights) *)
let sparql_update ctx a =
  let name = "cepheus.SparqlUpdate" in
  try
    let d = db_of ctx name a.(0) in
    let text = text ctx name a.(1) in
    let why = match a.(2) with C.Text w -> w | C.Missing -> "sparql update" | v -> C.need ctx name "a Text" v in
    ignore (sparql_view name d);
    let view () = sparql_view name d in
    let write ~why ops =
      match commit ctx d ~by:0 ~why ops with
      | group, things -> Ok { Cepheus_rdf_base.Rdf_kinds.group; things }
      | exception Refused (code, m) -> Error (match code with "conflict" -> Cepheus_rdf_base.Rdf_kinds.Conflict m | "unique" -> Not_unique m | _ -> Invalid m)
    in
    let rec declare props =
      match Resolve.declare (view ()) props with
      | Error m -> Error (Cepheus_rdf_base.Rdf_kinds.Invalid m)
      | Ok (ids, []) -> Ok ids
      | Ok (ids, ops) -> (match write ~why:"cepheus: declare" ops with Ok _ -> Ok ids | Error (Conflict _) -> declare props | Error e -> Error e)
    in
    let backend = { Cepheus_rdf_base.Rdf_kinds.view; write; declare; define = (fun _ -> Error (Invalid "no rules over SPARQL")) } in
    match Su.run ~opts:{ Su.default_options with why } backend text with
    | Ok s -> C.ok ctx (C.record ctx summary_keys [| (match s.group with Some g -> Int g | None -> Missing); Int s.added; Int s.removed |])
    | Error (Su.Syntax (l, c, m)) -> refuse "syntax" "%d:%d: %s" l c m
    | Error e -> refuse "invalid" "%s" (Su.error_message e)
  with Refused (code, m) -> failure ctx code m

let watch_field = C.keys [| "Watch" |]

(* Close of a database (its watches end too), or of a watch: "watch" then, so that the package's code takes what the
   watch's channel holds (its fiber ends) *)
let close ctx a =
  match a.(0) with
  | C.Handle ("cepheus.database", i) -> (
    match entry dbs i with
    | Some d ->
      dbs.items.(i) <- None;
      for k = 0 to watches.count - 1 do
        match entry watches k with
        | Some w when w.wdb == d -> Conn.finish w.c.sh "closed" "the database was closed"; watches.items.(k) <- None; ignore (Conn.leave w.c); stop_source d w.c.sh
        | _ -> ()
      done;
      (match d.src with
       | Server s when s.vid > 0 -> (try ignore (Conn.call (park ctx) s.conn (Wire.Unview s.vid)) with Refused _ -> ())
       | Server s -> Conn.close s.conn
       | Fork _ -> ());
      C.Missing
    | None -> C.Missing)
  | C.Handle ("cepheus.watch", i) -> close_watch i; C.Text "watch"
  | (C.Map m | C.Struct m) as v -> (
    match C.fields watch_field m with
    | [| C.Handle ("cepheus.watch", i) |] -> close_watch i; C.Text "watch"
    | _ -> C.need ctx "cepheus.Close" "a database or a watch" v)
  | v -> C.need ctx "cepheus.Close" "a database or a watch" v

let () =
  C.register
    [ "kind", 2, 3, kind; "connect", 4, 6, connect; "get", 3, 3, get; "insert", 5, 6, insert; "update", 6, 6, update;
      "expire", 3, 3, expire; "addDatabase", 3, 3, add_database; "dropDatabase", 3, 3, drop_database;
      "clusterAdd", 2, 2, cluster_add; "clusterRemove", 2, 2, cluster_remove; "clusterStatus", 1, 1, cluster_status;
      "listDatabases", 1, 1, list_databases;
      "write", 4, 4, write; "variables", 1, 1, variables; "find", 3, 4, find; "fork", 2, 3, fork; "close", 1, 1, close;
      "watch", 3, 4, watch; "next", 1, 1, next; "define", 2, 2, define; "put", 9, 9, put; "read", 5, 5, read;
      "delete", 5, 5, delete; "erase", 2, 5, erase; "same", 2, 2, same_of; "snippet", 4, 4, snippet; "sparql", 3, 4, sparql;
      "sparqlUpdate", 3, 3, sparql_update; "changeStart", 2, 2, change_start; "changeStep", 1, 1, change_step;
      "changeGive", 2, 2, change_give; "declare", 2, 3, declare; "schema", 1, 1, schema; "locale", 3, 3, locale; "formulaSteps", 2, 2, formula_steps; "functions", 0, 0, functions; "evaluate", 3, 3, evaluate;
      "predicate", 4, 4, predicate; "thingOf", 2, 2, thing_iri; "iriOf", 2, 2, iri_of; "why", 3, 3, why;
      "groups", 3, 3, groups; "at", 2, 2, at; "suppose", 1, 1, suppose; "revert", 5, 5, revert; "restore", 5, 5, restore;
      "rdfLoad", 8, 8, rdf_load; "rdfLoads", 1, 1, rdf_loads; "rdfDump", 5, 5, rdf_dump;
      "rdfModule", 4, 4, rdf_module ]
