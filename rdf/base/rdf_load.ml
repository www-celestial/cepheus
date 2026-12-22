(* A load: an RDF file into a database, streaming, in groups of [group] triples cut between statements, each group
   atomic (G2) and holding the offset of the file it reached ([L rdf/loaded N], L the load's thing, named by the scope:
   the digest of the file's bytes). So a load that stopped (a crash, an error, a connection cut) goes on from its last
   group when run again, and a file loaded twice changes nothing: the same IRIs are the same things (the table
   [t rdf/iri "IRI"]), the same blank nodes the same skolem names, and an Add of a fact that holds is nothing.

   Memory is bounded whatever the file: the parser's buffer, one group's operations, and the IRIs the load keeps
   (two generations of at most [cache] each; an IRI found in neither is looked up in the view).

   A document loaded whole ([load_document_via]) keeps a record on L, what Loads lists: its name, its owl:Ontology IRI
   and version IRI and its owl:imports (kept, never followed: W3C OWL 2 Structural Specification 3.4 leaves the
   import closure to the tool), and the groups that wrote its facts (rdf/groups, so that a Revert of them takes the
   document away). [replaces] loads a new version of a document as the difference from the old: the facts the old
   version's groups added that hold asserted now, against the new version's triples, their blank nodes matched by
   their colours (Rdf_iso's refinement, on both versions at once), so that a blank node whose triples stay the same
   (a restriction) stays the same thing, untouched. *)

open Rdf_kinds

(* Value's constructors in front of the mapping's kinds: [Link x] a value, [M.Link] a kind of object *)
type value = Value.t = Int of int | Float of float | Bool of bool | Text of string | Date of int | Money of int | Link of int
module T = Rdf_term
module M = Rdf_kinds

type graphs = Keep | Merge | Into of string

type options = {
  syntax : Rdf.syntax;
  base : string;  (* the base IRI of relative IRIs ("" for none) *)
  graphs : graphs;
  group : int;  (* triples a group *)
  scope : string option;  (* the blank nodes' scope; None: the digest of the file *)
  again : bool;  (* load from the start even when the database holds the load whole *)
  cache : int;  (* IRIs a generation of the cache holds *)
  max_depth : int;
  why : string;
  jsonld : Rdf_json.options;  (* JSON-LD: the loader of remote contexts (none by default), the processing mode *)
  max_json : int;  (* the bytes a JSON-LD document may hold (it is read whole) *)
}

let default syntax =
  { syntax; base = ""; graphs = Keep; group = 250_000; scope = None; again = false; cache = 1_000_000; max_depth = 256; why = "rdf load";
    jsonld = { Rdf_json.loader = Rdf_json.no_loader; mode11 = true; generalized = false; rdf_direction = None; expand_context = None };
    max_json = 256 lsl 20 }

type report = {
  mutable triples : int;  (* the triples written (those of the groups confirmed) *)
  mutable things : int;  (* things made *)
  mutable properties : int;  (* properties made *)
  mutable groups : int list;  (* the groups, newest first *)
  mutable offset : int;  (* the offset of the file the confirmed groups reach *)
  mutable resumed : int;  (* the offset the load started from (0, or where an earlier one stopped) *)
  mutable already : bool;  (* the database held the load whole: nothing done *)
  mutable seconds : float;
  mutable writing : float;  (* of them, the seconds the database's writes took (the groups, durable) *)
}

type error =
  | Syntax of { line : int; col : int; msg : string }
  | Refused of Cepheus.error  (* the database refused a group *)
  | Failed of string  (* the file, a limit *)

let error_message = function
  | Syntax { line; col; msg } -> Printf.sprintf "line %d, column %d: %s" line col msg
  | Refused e -> message e
  | Failed m -> m

exception Stop of error

(* How a group's write runs while the next group is read: [!start f] runs [f] and gives the function that waits for
   its end. In place here (a program that links no threads, as Cesia's engine); Cepheus_rdf runs it in a thread of its
   own, so that the parse goes on meanwhile. *)
let start : ((unit -> unit) -> unit -> unit) ref = ref (fun f -> f (); fun () -> ())

(* ---- a load's record ---- *)

let record_vocabulary =
  [ prop "rdf/name" Ttext; prop "rdf/ontology" Ttext; prop "rdf/version" Ttext; prop ~many:true "rdf/imports" Ttext;
    prop ~many:true "rdf/groups" Tint; prop ~many:true "rdf/also" Ttext; prop ~many:true "rdf/gave" Ttext ]

(* the record's properties, by name; [ralso] the facts the document states that the database held when it came (each
   by its key, fact_key), [rgave] those its groups wrote and it no longer states while another document does *)
type record_props = { rname : int; rontology : int; rversion : int; rimports : int; rgroups : int; ralso : int; rgave : int }

let record_props (b : backend) =
  match b.declare record_vocabulary with
  | Ok [ rname; rontology; rversion; rimports; rgroups; ralso; rgave ] -> { rname; rontology; rversion; rimports; rgroups; ralso; rgave }
  | Ok _ -> raise (Stop (Failed "the load record's properties: not declared"))
  | Error e -> raise (Stop (Refused e))

(* A fact's key, a text: its thing, its property and its value, the value's type a letter before it; a text of more
   than 256 bytes by its BLAKE2b digest (the value then found among the thing's values of the property) *)
let fact_key (e, p, x) =
  let w =
    match x with
    | Link n -> "L" ^ string_of_int n
    | Int n -> "I" ^ string_of_int n
    | Date n -> "D" ^ string_of_int n
    | Money n -> "M" ^ string_of_int n
    | Bool b -> if b then "B1" else "B0"
    | Float f -> Printf.sprintf "F%h" f
    | Text s when String.length s <= 256 -> "T" ^ s
    | Text s -> "H" ^ Digest.BLAKE128.to_hex (Digest.BLAKE128.string s)
  in
  Printf.sprintf "%d %d %s" e p w

(* whether the view asserts (e p x) *)
let asserted (v : view) e p x = match Store.word v x with Some w -> Store.state v e p w = 1 | None -> false

(* the fact a key names, when the view asserts it *)
let held_fact (v : view) k =
  let int s = int_of_string_opt s in
  match String.split_on_char ' ' k with
  | es :: ps :: _ -> (
    match int es, int ps with
    | Some e, Some p -> (
      let at = String.length es + String.length ps + 2 in
      let w = if at < String.length k then String.sub k at (String.length k - at) else "" in
      let rest = if w = "" then "" else String.sub w 1 (String.length w - 1) in
      let x =
        match if w = "" then ' ' else w.[0] with
        | 'L' -> Option.map (fun n -> Link n) (int rest)
        | 'I' -> Option.map (fun n -> Int n) (int rest)
        | 'D' -> Option.map (fun n -> Date n) (int rest)
        | 'M' -> Option.map (fun n -> Money n) (int rest)
        | 'B' -> Some (Bool (rest = "1"))
        | 'F' -> Option.map (fun f -> Float f) (float_of_string_opt rest)
        | 'T' -> Some (Text rest)
        | 'H' -> List.find_opt (fun x -> fact_key (e, p, x) = k) (match typ_of_prop v p with Some Ttext -> (let l = ref [] in Store.iter_values v e p (fun w -> l := Store.value v Ttext w :: !l); !l) | _ -> [])
        | _ -> None
      in
      match x with Some x when asserted v e p x -> Some (e, p, x) | _ -> None)
    | _ -> None)
  | _ -> None

(* A load's record, as Loads lists it: its thing, its name, its owl:Ontology IRI and version IRI, its owl:imports, the
   groups that wrote its facts (oldest first) and its digest (the scope of its blank nodes) *)
type record = {
  load : int;
  name : string option;
  ontology : string option;
  version : string option;
  imports : string list;
  groups : int list;
  digest : string;
}

(* every load's record in a view, by digest *)
let records (v : view) (vo : vocab) =
  let text p e = match Option.map (fun p -> values v e p) (property v p) with Some (Text s :: _) -> Some s | _ -> None in
  let all p e = match property v p with Some p -> values v e p | None -> [] in
  let l = ref [] in
  Store.iter_prop v vo.source (fun e w ->
      match Store.value v Ttext w with
      | Text digest ->
        l :=
          { load = e; name = text "rdf/name" e; ontology = text "rdf/ontology" e; version = text "rdf/version" e;
            imports = List.sort compare (List.filter_map (function Text s -> Some s | _ -> None) (all "rdf/imports" e));
            groups = List.sort compare (List.filter_map (function Int g -> Some g | _ -> None) (all "rdf/groups" e)); digest }
          :: !l
      | _ -> ());
  List.sort (fun a b -> compare a.digest b.digest) !l

(** The header of the database's one loaded document (its owl:Ontology IRI, version IRI and imports), when it holds
    exactly one: what a dump in the functional syntax writes when the dumped triples hold no header *)
let document_header (v : view) (vo : vocab) =
  match records v vo with
  | [ (r : record) ] -> Some { Owl_struct.iri = r.ontology; version = r.version; imports = r.imports; annotations = []; axioms = [] }
  | _ -> None

(* what a document says of itself: its owl:Ontology IRI, its version IRI, its imports (default graph) *)
type header = { mutable ontology : string option; mutable version : string option; mutable imports : string list }

let owl_ontology = T.owl ^ "Ontology" and owl_version = T.owl ^ "versionIRI" and owl_imports = T.owl ^ "imports"

let note_header h (q : T.quad) =
  if q.g = None then
    match q.s, q.o with
    | T.Iri s, T.Iri o when q.p = T.rdf_type && o = owl_ontology -> if h.ontology = None then h.ontology <- Some s
    | _, T.Iri o when q.p = owl_version -> if h.version = None then h.version <- Some o
    | _, T.Iri o when q.p = owl_imports -> if not (List.mem o h.imports) then h.imports <- o :: h.imports
    | _ -> ()

(* the operations that give record [l] these values of [p], and no other (as read in [v]) *)
let set_values (v : view) l p (xs : value list) =
  let now = if l < 0 then [] else values v l p in
  List.filter_map (fun x -> if List.mem x xs then None else Some (Retract (l, p, x))) now
  @ List.filter_map (fun x -> if List.mem x now then None else Some (Add (l, p, x))) xs

(* the scope of a file's blank nodes: its digest's first 16 hexadecimal digits (BLAKE2b, 128 bits) *)
let digest_fd fd =
  ignore (Unix.lseek fd 0 Unix.SEEK_SET);
  let ic = Unix.in_channel_of_descr fd in
  let d = Digest.BLAKE128.channel ic (-1) in
  ignore (Unix.lseek fd 0 Unix.SEEK_SET);
  String.sub (Digest.BLAKE128.to_hex d) 0 16

(* the lines before an offset (a resumed load's errors name the file's lines) *)
let lines_before fd off =
  ignore (Unix.lseek fd 0 Unix.SEEK_SET);
  let b = Bytes.create 65536 and n = ref 0 and left = ref off in
  while !left > 0 do
    let k = Unix.read fd b 0 (min !left 65536) in
    if k = 0 then left := 0
    else begin
      for i = 0 to k - 1 do if Bytes.unsafe_get b i = '\n' then incr n done;
      left := !left - k
    end
  done;
  !n

let provisional = 1 lsl 40

(* a group being written: its new names, its outcome, its size, its offset, its range of new things *)
type flight = { names : (string, int) Hashtbl.t; mutable result : (Cepheus.receipt, Cepheus.error) result option; mutable took : float; count : int; at : int option; parity : int; record : bool (* it writes the record's thing *) }

(* [src] read from [resume] on ([skip]: the bytes before it parsed again but not written, for the syntaxes whose state
   (prefixes, base) a seek would lose) *)
(* the graph a quad goes to, by [opt.graphs]: None for the default graph *)
let graph_of (opt : options) ~scope (g : T.t option) =
  match opt.graphs, g with
  | Merge, _ -> None
  | Into g, None -> Some g
  | Keep, None -> None
  | (Keep | Into _), Some (T.Iri g) -> Some g
  | (Keep | Into _), Some (T.Blank l) -> Some ("_:" ^ scope ^ ":" ^ l)
  | _, Some (T.Literal _) -> raise (Stop (Failed "a literal as a graph's name"))

(* [feed ~quad ~boundary] gives the document's quads, [offset ()] where it is; [resume]: the offset an earlier run
   reached, the quads before it read again but not written ([skip]; counted in [skipped]). [known]: blank nodes' labels
   given things already (a new version's, matched to the old one's); [first]: operations of the first group; [load]:
   the record's thing when not found by the scope; [ops_at l]: the operations a group that records the offset adds
   ([l], the record's thing or its new number); [close l]: those of the last group *)
let run (b : M.backend) (vo : M.vocab) (opt : options) ~scope ~feed ~offset ~resume ~skip ?(known = Hashtbl.create 1) ?(first = [])
    ?load ?(ops_at = fun _ -> []) ?(close = fun _ -> []) ?(skipped = ref 0) ?header ?also (rep : report) =
  let view _ = b.view () and declare _ props = b.declare props and write _ ~why ops = b.write ~why ops in
  let db = () in
  let v0 = view db in
  let o = vo.o in
  let load_thing = ref (match load with Some l -> Some l | None -> match things v0 vo.source (Text scope) with t :: _ -> Some t | [] -> None) in
  (* ---- the properties of predicates: key pred ^ suffix -> id (or a provisional id of this group) ---- *)
  let members = Hashtbl.create 1024 in
  let sch = v0.schema in
  for p = Schema.first_prop to Schema.count sch - 1 do
    match Schema.find sch p with
    | Some d -> (match M.parse_name d.name with Some (pred, suffix) -> Hashtbl.replace members (pred ^ suffix) p | None -> ())
    | None -> ()
  done;
  List.iter (fun (pred, p) -> Hashtbl.replace members pred p) (M.mapped o);
  let checked = Hashtbl.create 1024 in  (* the properties whose member this load has seen *)
  (* ---- the IRI cache ---- *)
  let cur = ref (Hashtbl.create 65536) and prev = ref (Hashtbl.create 1) in
  let exact = ref true in
  (* the IRIs of the database, if few: then an IRI the cache lacks is new, with no lookup *)
  (try
     Store.iter_prop v0 vo.iri (fun e w ->
         if Hashtbl.length !cur >= opt.cache then raise Exit;
         match Store.value v0 Ttext w with Text s -> Hashtbl.replace !cur s e | _ -> ())
   with Exit -> exact := false; Hashtbl.reset !cur);
  let cache_add name id =
    if Hashtbl.length !cur >= opt.cache then begin prev := !cur; cur := Hashtbl.create 65536; exact := false end;
    Hashtbl.replace !cur name id
  in
  let cache_find name =
    match Hashtbl.find_opt !cur name with
    | Some _ as r -> r
    | None -> (match Hashtbl.find_opt !prev name with Some id -> cache_add name id; Some id | None -> None)
  in
  (* ---- the group being built ---- *)
  let ops = ref (List.rev first) and count = ref 0 and next = ref 0 in
  (* two groups at once: this one built while the one before it is written by a thread of its own (the writer is
     another domain: parsing and the merge run in parallel); their new things' numbers in two ranges, the one
     before's patched to its real ids once its receipt is in *)
  let parity = ref 0 in
  let gnew = ref (Hashtbl.create 65536) in  (* names made in this group: name -> -k *)
  let inflight = ref None in
  let anon = Hashtbl.create 1024 in  (* anonymous blank nodes of this group: label -> -k *)
  let pending = ref [] and npending = ref 0 in  (* properties to declare: (provisional id, prop, pred, suffix, default graph) *)
  let fresh () = decr next; !next - (if !parity = 1 then 1 lsl 40 else 0) in
  let add op = ops := op :: !ops in
  let view_now = ref v0 in
  (* [also]: the facts this document states that the view held already (another document's, a program's), their
     keys written to the record (its property [also]) with its next group *)
  let also_seen = Hashtbl.create 64 and also_keys = ref [] in  (* this group's *)
  let note_also s p x =
    match also with
    | Some _ when s >= 0 && p < provisional && (match x with Link t -> t >= 0 | _ -> true) && asserted !view_now s p x ->
      let k = fact_key (s, p, x) in
      if not (Hashtbl.mem also_seen k) then begin Hashtbl.replace also_seen k (); also_keys := k :: !also_keys end
    | _ -> ()
  in
  let also_ops l = match also with Some a -> let ks = !also_keys in also_keys := []; Hashtbl.reset also_seen; List.rev_map (fun k -> Add (l, a, Text k)) ks | None -> [] in
  (* a name's thing: the cache holds this group's new names too (their -k until the group is written), so that the
     usual case is one lookup; the last name asked is kept (a subject's triples come together) *)
  let last_name = ref "" and last_id = ref 0 in
  let name_thing name =
    if name == !last_name || (String.length name = String.length !last_name && name = !last_name) then !last_id
    else begin
      let id =
        match cache_find name with
        | Some id -> id
        | None ->
          let found =
            match !inflight with
            | Some (_, f) when Hashtbl.mem f.names name -> Some (Hashtbl.find f.names name)
            | _ -> if !exact then None else M.thing_of !view_now vo name
          in
          match found with
          | Some id -> cache_add name id; id
          | None -> let k = fresh () in Hashtbl.replace !gnew name k; cache_add name k; add (Add (k, vo.iri, Text name)); k
      in
      last_name := name; last_id := id;
      id
    end
  in
  let skolem l = "_:" ^ scope ^ ":" ^ l in
  let node = function
    | T.Iri s -> name_thing s
    | T.Blank l when Hashtbl.mem known l -> Hashtbl.find known l
    | T.Blank l when String.length l > 0 && l.[0] = '#' -> (
      match Hashtbl.find_opt anon l with
      | Some k -> k
      | None -> (
        (* named already when a group was cut inside its statement *)
        match Hashtbl.find_opt !gnew (skolem l) with
        | Some k -> k
        | None -> (
          match cache_find (skolem l) with
          | Some id -> id
          | None -> let k = fresh () in Hashtbl.replace anon l k; k)))
    | T.Blank l -> name_thing (skolem l)
    | T.Literal _ -> raise (Stop (Failed "a literal in a subject's place"))
  in
  (* the member things this group needs (a property of the default graph without one): written in a group of their own
     before the data's, with the properties' declaration, so that a data group writes no fact the rules were unfolded
     on (a change of the ontology is a change of the rules, reasoned the slow way for its whole group) *)
  let need_members = ref [] in
  (* (predicate) -> its kinds seen in this load: (object kind, graph, property) *)
  let by_pred : (string, (M.okind * string option * int) list ref) Hashtbl.t = Hashtbl.create 1024 in
  let rec property_k pred kind g typ =
    let l = match Hashtbl.find_opt by_pred pred with Some l -> l | None -> let l = ref [] in Hashtbl.replace by_pred pred l; l in
    match List.find_opt (fun (k, g', _) -> k = kind && g' = g) !l with
    | Some (_, _, p) when p < provisional -> p
    | _ ->
      let p = property pred (M.suffix_of kind g) ~default_graph:(g = None) typ in
      l := (kind, g, p) :: List.filter (fun (k, g', _) -> not (k = kind && g' = g)) !l;
      ignore property_k;
      p
  and property pred suffix ~default_graph typ =
    let key = pred ^ suffix in
    match Hashtbl.find_opt members key with
    | Some p ->
      if default_graph && p < provisional && not (Hashtbl.mem checked p) then begin
        Hashtbl.replace checked p ();
        if M.member_of !view_now vo p = None then need_members := (pred, suffix, p) :: !need_members
      end;
      p
    | None ->
      if !npending + Schema.count !view_now.schema >= 65536 - 64 then
        raise (Stop (Failed (Printf.sprintf "the predicate <%s> needs a property, and the database's properties and rules are at their limit (65,520)" pred)));
      let p = provisional + !npending in
      incr npending;
      pending := (p, prop ~many:true (M.name_of ~pred ~suffix) typ, pred, suffix, default_graph) :: !pending;
      Hashtbl.replace members key p;
      p
  in
  (* the properties declared and the members written; the data's operations patched (provisional properties, and
     the predicates' things this group would have made, made by the members' group instead) *)
  let schema_first (prev_id : int -> int) =
    if !pending = [] && !need_members = [] && prev_id == Fun.id then List.rev !ops
    else begin
      let premap = Hashtbl.create 64 in
      (* a new property of a predicate under others (rdfs:subPropertyOf, owl:equivalentProperty, owl:inverseOf,
         owl:propertyDisjointWith, as the database holds them): their properties of the same kind made with it, so
         that the rules have where to give its facts, in this one group (each group of members is a change of the
         rules, unfolded again over the whole ontology) *)
      let v = !view_now in
      let rels =
        List.filter_map (fun (pr, links) -> Option.map (fun p -> p, links) (M.property_of v vo ~pred:pr ~suffix:""))
          [ T.rdfs ^ "subPropertyOf", false; T.owl ^ "equivalentProperty", false; T.owl ^ "inverseOf", true; T.owl ^ "propertyDisjointWith", false ]
      in
      let iri_of t = match values v t vo.iri with Text s :: _ -> Some s | _ -> None in
      let rec up seen pred suffix =
        match M.thing_of v vo pred with
        | None -> ()
        | Some t ->
          List.iter
            (fun (rel, links) ->
              if (not links) || suffix = "" then
                List.iter
                  (fun q ->
                    match iri_of q with
                    | Some qp when not (List.mem qp seen) ->
                      if not (Hashtbl.mem members (qp ^ suffix)) then ignore (property qp suffix ~default_graph:true (M.typ_of (fst (M.split_suffix suffix))));
                      up (qp :: seen) qp suffix
                    | _ -> ())
                  (List.filter_map (function Link q -> Some q | _ -> None) (values v t rel) @ (if rel <> fst (List.hd rels) then things v rel (Link t) else [])))
            rels
      in
      if rels <> [] then List.iter (fun (_, _, pred, suffix, dg) -> if dg then up [ pred ] pred suffix) !pending;
      if !pending <> [] then begin
        let ps = List.rev !pending in
        let ids = match declare db (List.map (fun (_, d, _, _, _) -> d) ps) with Ok ids -> ids | Error e -> raise (Stop (Refused e)) in
        rep.properties <- rep.properties + List.length ps;
        List.iter2
          (fun (pv, _, pred, suffix, dg) id ->
            Hashtbl.replace premap pv id;
            Hashtbl.replace members (pred ^ suffix) id;
            Hashtbl.replace checked id ();
            if dg then need_members := (pred, suffix, id) :: !need_members)
          ps ids;
        pending := []; npending := 0
      end;
      let tremap = Hashtbl.create 16 in
      if !need_members <> [] then begin
        let mops = ref [] and mnext = ref 0 and made = Hashtbl.create 16 in
        let mfresh () = decr mnext; !mnext in
        let pred_thing pred =
          match Hashtbl.find_opt made pred with
          | Some j -> j
          | None -> (
            (* a thing this group makes (its -k in the cache) is made by the members' group instead *)
            match cache_find pred with
            | Some id when id >= 0 -> id
            | _ ->
              let known = if !exact then None else M.thing_of !view_now vo pred in
              match known with
              | Some id -> cache_add pred id; id
              | None -> let j = mfresh () in Hashtbl.replace made pred j; mops := Add (j, vo.iri, Text pred) :: !mops; j)
        in
        List.iter
          (fun (pred, suffix, p) ->
            let t = pred_thing pred in
            let m = mfresh () in
            mops := Add (m, o.property, Link p) :: Add (m, vo.kind, Text suffix) :: Add (m, vo.predicate, Link t) :: !mops)
          (List.rev !need_members);
        need_members := [];
        let r = match write db ~why:(opt.why ^ ": properties") (List.rev !mops) with Ok r -> r | Error e -> raise (Stop (Refused e)) in
        rep.things <- rep.things + List.length r.things;
        Hashtbl.iter
          (fun pred j ->
            let id = List.assoc j r.things in
            cache_add pred id;
            (* the data's own new thing for this IRI, if it made one, is this one *)
            match Hashtbl.find_opt !gnew pred with Some k -> Hashtbl.replace tremap k id; Hashtbl.remove !gnew pred | None -> ())
          made;
        view_now := view db
      end;
      let fp p = if p >= provisional then Hashtbl.find premap p else p in
      let ft e = if e < 0 then (match Hashtbl.find_opt tremap e with Some id -> id | None -> prev_id e) else e in
      List.rev
        (List.fold_left
           (fun acc op ->
             match op with
             | Add (e, p, _) when p = vo.iri && Hashtbl.mem tremap e -> acc
             | Add (e, p, Link x) -> Add (ft e, fp p, Link (ft x)) :: acc
             | Add (e, p, x) -> Add (ft e, fp p, x) :: acc
             | op -> op :: acc)
           [] !ops)
    end
  in
  let graph_suffix (q : T.quad) = graph_of opt ~scope q.g in
  (* the properties of links an ontology names (an object property's axioms, a restriction's property): made as soon
     as named, so that the facts that use them later reason in their own groups, unfolded, never in a late group of
     the ontology that every restriction would then answer (each such group is reasoned with the generic rules) *)
  let names_property = Hashtbl.create 16 in
  List.iter (fun p -> Hashtbl.replace names_property p `Both) [ T.rdfs ^ "subPropertyOf"; T.owl ^ "equivalentProperty"; T.owl ^ "inverseOf"; T.owl ^ "propertyDisjointWith" ];
  Hashtbl.replace names_property (T.owl ^ "onProperty") `Object;
  let object_property_classes =
    List.map (fun c -> T.owl ^ c)
      [ "ObjectProperty"; "TransitiveProperty"; "SymmetricProperty"; "AsymmetricProperty"; "IrreflexiveProperty"; "ReflexiveProperty";
        "InverseFunctionalProperty" ]
  in
  let eager (q : T.quad) =
    if q.g = None then
      match q.o with
      | T.Iri o -> (
        let link p = if T.is_absolute p then ignore (property_k p M.Link None Tlink) in
        match Hashtbl.find_opt names_property q.p with
        | Some `Both -> (match q.s with T.Iri s -> link s | _ -> ()); link o
        | Some `Object -> link o
        | None -> if q.p = T.rdf_type && List.mem o object_property_classes then match q.s with T.Iri s -> link s | _ -> ())
      | _ -> ()
  in
  let quad (q : T.quad) =
    Option.iter (fun h -> note_header h q) header;
    if (not skip) || offset () > resume then begin
      let g = graph_suffix q in
      eager q;
      let s = node q.s in
      (match q.o with
       | T.Literal { lex; dt; lang } ->
         let kind, typ, value =
           try M.of_literal ~lex ~dt ~lang
           with M.Bad_tag l -> raise (Stop (Failed (Printf.sprintf "the language tag %S is not BCP 47's letters, digits and '-'" l)))
         in
         let p = property_k q.p kind g typ in
         note_also s p value;
         add (Add (s, p, value))
       | o ->
         let x = node o in
         let p = property_k q.p M.Link g Tlink in
         note_also s p (Link x);
         add (Add (s, p, Link x)));
      incr count
    end
    else incr skipped
  in
  (* the group before, written: its receipt's ids given to its names; a function patching its ids in this group's *)
  let settle () =
    match !inflight with
    | None -> Fun.id
    | Some (join, f) ->
      join ();
      inflight := None;
      let r = match f.result with Some (Ok r) -> r | Some (Error e) -> raise (Stop (Refused e)) | None -> raise (Stop (Failed "the group's write stopped")) in
      rep.writing <- rep.writing +. f.took;
      let ids = Hashtbl.create (List.length r.things + 1) in
      List.iter (fun (k, id) -> Hashtbl.replace ids k id) r.things;
      let real k = if k < 0 then (match Hashtbl.find_opt ids k with Some id -> id | None -> k) else k in
      Hashtbl.iter (fun name k -> cache_add name (real k)) f.names;
      rep.things <- rep.things + List.length r.things;
      (if !load_thing = None && f.record then match things (view db) vo.source (Text scope) with t :: _ -> load_thing := Some t | [] -> ());
      rep.triples <- rep.triples + f.count;
      rep.groups <- r.group :: rep.groups;
      Option.iter (fun off -> rep.offset <- off) f.at;
      view_now := view db;
      let lo = if f.parity = 1 then min_int else -(1 lsl 40) in
      let hi = if f.parity = 1 then -(1 lsl 40) - 1 else -1 in
      (fun e -> if e >= lo && e <= hi then real e else e)
  in
  let flush ~at ~last =
    if !ops <> [] || at <> None then begin
      let prev_id = settle () in
      last_name := "";
      let ops_now = schema_first prev_id in
      let made_record = !also_keys <> [] in
      let ops_now =
        match at with
        | None -> (
          match !load_thing with
          | Some l -> also_ops l @ ops_now
          (* a document's first group cut inside a statement: its record made with it when there are keys to write to
             it, so that they are not held until the statement ends *)
          | None -> if !also_keys = [] then ops_now else (let k = fresh () in Add (k, vo.source, Text scope) :: also_ops k @ ops_now))
        | Some off -> (
          let mine l = ops_at l @ also_ops l @ (if last then close l else []) in
          match !load_thing with
          | Some l -> (Add (l, vo.loaded, Int off) :: mine l) @ ops_now
          | None -> let k = fresh () in (Add (k, vo.source, Text scope) :: Add (k, vo.loaded, Int off) :: mine k) @ ops_now)
      in
      (* a group cut inside a statement: its anonymous blank nodes named, for the statement's next triples *)
      let named_anon = if at = None then Hashtbl.fold (fun l k acc -> (skolem l, k) :: acc) anon [] else [] in
      List.iter (fun (name, k) -> Hashtbl.replace !gnew name k; cache_add name k) named_anon;
      let ops_now = List.map (fun (name, k) -> Add (k, vo.iri, Text name)) named_anon @ ops_now in
      let f = { names = !gnew; result = None; took = 0.; count = !count; at; parity = !parity; record = !load_thing = None && (at <> None || made_record) } in
      let join =
        !start (fun () ->
            let tw = Unix.gettimeofday () in
            f.result <- Some (try write db ~why:opt.why ops_now with e -> Error (Invalid ("the write failed: " ^ Printexc.to_string e)));
            f.took <- Unix.gettimeofday () -. tw)
      in
      inflight := Some (join, f);
      gnew := Hashtbl.create 65536; Hashtbl.reset anon;
      ops := []; count := 0; next := 0; parity := 1 - !parity
    end
  in
  let boundary () =
    if (not skip) || offset () > resume then
      if !count >= opt.group then flush ~at:(Some (offset ())) ~last:false
  in
  (* a document without a boundary for long: a group flushed at 4 groups' triples, 1,000,000 at most (the group's own
     size when larger), so that the triples held stay bounded *)
  let most = min (4 * opt.group) (max opt.group 1_000_000) in
  let quad q = quad q; if !count >= most then flush ~at:None ~last:false in
  match
    feed ~quad ~boundary;
    flush ~at:(Some (offset ())) ~last:true
  with
  | () -> let (_patch : int -> int) = settle () in ()
  | exception e ->
    (* the group in flight is the database's or not: its outcome counted before the error goes up *)
    (try let (_patch : int -> int) = settle () in () with Stop _ -> ());
    raise e

(* a document's quads, from its source *)
let parse (opt : options) src ~quad ~boundary = Rdf.parse ~base:opt.base ~max_depth:opt.max_depth ~jsonld:opt.jsonld opt.syntax src ~quad ~boundary

let new_report () = { triples = 0; things = 0; properties = 0; groups = []; offset = 0; resumed = 0; already = false; seconds = 0.; writing = 0. }

(* the offset a load of [scope] reached, by its record (0: none) *)
let done_to (v : view) (vo : vocab) scope =
  match things v vo.source (Text scope) with
  | l :: _ -> List.fold_left (fun m x -> match x with Value.Int n -> max m n | _ -> m) 0 (values v l vo.loaded)
  | [] -> 0

(* load a file (a path) into db, whose vocabulary [vo] Rdf_map.setup made *)
let load_file_via (b : M.backend) (vo : M.vocab) (opt : options) path : (report, error * report) result =
  let view _ = b.view () in
  let db = b in
  let t0 = Unix.gettimeofday () in
  let rep = new_report () in
  let finish r = rep.seconds <- Unix.gettimeofday () -. t0; match r with Ok () -> Ok rep | Error e -> Error (e, rep) in
  match Unix.openfile path [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 with
  | exception Unix.Unix_error (e, _, _) -> finish (Error (Failed (path ^ ": " ^ Unix.error_message e)))
  | fd ->
    Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
        try
          let size = (Unix.fstat fd).st_size in
          if opt.syntax = Rdf.Jsonld && size > opt.max_json then
            raise (Stop (Failed (Printf.sprintf "a JSON-LD document of %d bytes, past the %d it may hold (JSON-LD is read whole): N-Quads or Turtle load in bounded memory" size opt.max_json)));
          let scope = match opt.scope with Some s -> s | None -> digest_fd fd in
          let v = view db in
          let done_to = done_to v vo scope in
          if done_to >= size && done_to > 0 && not opt.again then (rep.already <- true; rep.offset <- done_to; finish (Ok ()))
          else begin
            let resume = if opt.again then 0 else done_to in
            rep.resumed <- resume;
            let seekable = match opt.syntax with Rdf.Ntriples | Nquads -> true | _ -> false in
            let src =
              if seekable && resume > 0 then begin
                let line = lines_before fd resume + 1 in
                ignore (Unix.lseek fd resume Unix.SEEK_SET);
                let s = Rdf_src.of_fd fd in
                Rdf_src.set_offset s ~offset:resume ~line;
                s
              end
              else (ignore (Unix.lseek fd 0 Unix.SEEK_SET); Rdf_src.of_fd fd)
            in
            run db vo opt ~scope ~feed:(parse opt src) ~offset:(fun () -> Rdf_src.offset src) ~resume ~skip:(resume > 0 && not seekable) rep;
            finish (Ok ())
          end
        with
        | Stop e -> finish (Error e)
        | Rdf_src.Error { line; col; msg } -> finish (Error (Syntax { line; col; msg }))
        | Unix.Unix_error (e, f, _) -> finish (Error (Failed (path ^ ": " ^ f ^ ": " ^ Unix.error_message e))))

(* load what a command prints (a decompressor: argv, reading [file]): the scope the digest of [file]'s bytes, a
   resumed load parsing again up to where the last one stopped *)
let load_command_via (b : M.backend) (vo : M.vocab) (opt : options) ~file argv : (report, error * report) result =
  let view _ = b.view () in
  let db = b in
  let t0 = Unix.gettimeofday () in
  let rep = new_report () in
  let finish r = rep.seconds <- Unix.gettimeofday () -. t0; match r with Ok () -> Ok rep | Error e -> Error (e, rep) in
  match Unix.openfile file [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 with
  | exception Unix.Unix_error (e, _, _) -> finish (Error (Failed (file ^ ": " ^ Unix.error_message e)))
  | fd ->
    let scope = Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> match opt.scope with Some s -> s | None -> digest_fd fd) in
    let v = view db in
    let done_to = done_to v vo scope in
    let ic = Unix.open_process_args_in argv.(0) argv in
    let r =
      try
        (* the decompressed size is unknown before the end: a load whole is one whose last group says so *)
        let src = Rdf_src.of_channel ic in
        let resume = if opt.again then 0 else done_to in
        rep.resumed <- resume;
        run db vo opt ~scope ~feed:(parse opt src) ~offset:(fun () -> Rdf_src.offset src) ~resume ~skip:(resume > 0) rep;
        if rep.triples = 0 && resume > 0 && rep.offset <= resume then rep.already <- true;
        Ok ()
      with
      | Stop e -> Error e
      | Rdf_src.Error { line; col; msg } -> Error (Syntax { line; col; msg })
    in
    let status = Unix.close_process_in ic in
    match r, status with
    | Ok (), Unix.WEXITED 0 -> finish (Ok ())
    | Ok (), _ -> finish (Error (Failed (argv.(0) ^ " failed on " ^ file)))
    | Error e, _ -> finish (Error e)

(* load a string (for tests and small documents): no resume, the scope given or the string's digest *)
let load_string_via (b : M.backend) (vo : M.vocab) (opt : options) s : (report, error * report) result =
  let db = b in
  let t0 = Unix.gettimeofday () in
  let rep = new_report () in
  let scope = match opt.scope with Some sc -> sc | None -> String.sub (Digest.BLAKE128.to_hex (Digest.BLAKE128.string s)) 0 16 in
  let r =
    try let src = Rdf_src.of_string s in run db vo opt ~scope ~feed:(parse opt src) ~offset:(fun () -> Rdf_src.offset src) ~resume:0 ~skip:false rep; Ok rep with
    | Stop e -> Error (e, rep)
    | Rdf_src.Error { line; col; msg } -> Error (Syntax { line; col; msg }, rep)
  in
  rep.seconds <- Unix.gettimeofday () -. t0;
  r


(* ---- a document whole, with its record ---- *)

(* what a load of a document did *)
type outcome = {
  report : report;
  thing : int;  (* the record's *)
  written : int;  (* the triples written: added, and for a new version (replaces) retracted *)
  skipped : int;  (* the document's triples not written: before the offset an earlier run reached, or held already *)
  doc_groups : int list;  (* the groups that wrote the document's facts in this load, oldest first *)
  outside : (string * int * string list) list;  (* what no rule reasons on (Rdf_owl): what, how many, the first examples *)
}

(* a new version is read whole, as the old one's facts are: at most so many triples *)
let max_replace = 1_000_000

let resolve_message : Cepheus.Resolve.error -> string = function Conflict m | Invalid m | Not_unique m -> m

(* The facts the groups [gs] wrote and did not take back, each with the group that wrote it last: read oldest first, a
   retraction forgets the fact (a version that dropped it is its writer no more, though another writes it again) *)
let written_by (gs : Cepheus.Group.t list) =
  let wrote = Hashtbl.create 1024 in
  List.iter
    (fun (g : Cepheus.Group.t) ->
      Array.iter
        (fun (c : Cepheus.Group.change) ->
          match c.kind with
          | Added | Now_asserted -> Hashtbl.replace wrote (c.e, c.p, c.v) g.n
          | Retracted | Now_derived | Erased -> Hashtbl.remove wrote (c.e, c.p, c.v)
          | Derived | Underived -> ())
        g.changes)
    (List.sort (fun (a : Cepheus.Group.t) (b : Cepheus.Group.t) -> Int.compare a.n b.n) gs);
  wrote

(* the facts a document's old version states (of triples' properties) that hold asserted in [v]: those of [own], and
   [also]: (quad, fact), the quad's blank nodes "b" and the thing's number *)
let old_triples (v : view) (vo : vocab) ~own ~also =
  let what = triple_props v vo in
  let n = Array.length what in
  let added = Hashtbl.create 1024 in
  Hashtbl.iter (fun ((_, p, _) as f) _ -> if p < n && what.(p) <> None then Hashtbl.replace added f ()) own;
  List.iter (fun ((_, p, _) as f) -> if p < n && what.(p) <> None then Hashtbl.replace added f ()) also;
  Hashtbl.fold
    (fun (e, p, x) () acc ->
      match what.(p) with
      | Some (pred, kind, g, _) when asserted v e p x ->
        let o = match kind, x with M.Link, Link t -> term_of_thing v vo t | k, x -> to_literal k x in
        ({ T.s = term_of_thing v vo e; p = pred; o; g = Option.map (fun g -> T.Iri g) g }, (e, p, x)) :: acc
      | _ -> acc)
    added []

(* A new version's difference from the old one's facts: the operations that retract the old facts it lacks, the quads
   it adds (as read), the things its blank nodes' labels take (those matched to the old version's), and how many of
   its triples the old version holds already. Blank nodes are matched by their colours, refined on both versions at
   once (Rdf_iso.colours): a blank node whose triples, and those of the blank nodes it reaches, stay the same keeps
   its thing. *)
let difference (opt : options) ~scope old (news : T.quad list) =
  let canon (t : T.t) =
    match t with
    | T.Blank l -> T.Blank ("n" ^ l)
    | T.Literal _ -> (try canonical t with Bad_tag l -> raise (Stop (Failed (Printf.sprintf "the language tag %S is not BCP 47's letters, digits and '-'" l))))
    | t -> t
  in
  let norm (q : T.quad) = { T.s = canon q.s; p = q.p; o = canon q.o; g = Option.map (fun g -> T.Iri g) (graph_of opt ~scope q.g) } in
  let news = List.map (fun q -> norm q, q) news in
  let blank = function T.Blank _ -> true | _ -> false in
  let has_blank (q : T.quad) = blank q.s || blank q.o in
  let col = Rdf_iso.colours (List.filter has_blank (List.map fst old) @ List.filter has_blank (List.map fst news)) in
  (* the old blank nodes by colour, taken by the new ones in the order of their labels *)
  let pool = Hashtbl.create 64 and fresh = ref [] in
  Hashtbl.iter (fun l c -> if l.[0] = 'b' then Hashtbl.replace pool c (l :: Option.value (Hashtbl.find_opt pool c) ~default:[]) else fresh := l :: !fresh) col;
  Hashtbl.filter_map_inplace (fun _ l -> Some (List.sort compare l)) pool;
  let map = Hashtbl.create 64 in
  List.iter
    (fun l -> match Hashtbl.find_opt pool (Hashtbl.find col l) with Some (o :: rest) -> Hashtbl.replace pool (Hashtbl.find col l) rest; Hashtbl.replace map l o | _ -> ())
    (List.sort compare !fresh);
  let tr = function T.Blank l -> (match Hashtbl.find_opt map l with Some o -> T.Blank o | None -> T.Blank l) | t -> t in
  let olds = Hashtbl.create 1024 in
  List.iter (fun (q, f) -> Hashtbl.replace olds q f) old;
  let kept = Hashtbl.create 1024 and same = ref 0 in
  let adds =
    List.filter_map
      (fun ((q : T.quad), orig) ->
        let q = { q with s = tr q.s; o = tr q.o } in
        if Hashtbl.mem olds q then (Hashtbl.replace kept q (); incr same; None) else Some orig)
      news
  in
  let retracts = Hashtbl.fold (fun q (e, p, x) acc -> if Hashtbl.mem kept q then acc else Retract (e, p, x) :: acc) olds [] in
  let known = Hashtbl.create 64 in
  Hashtbl.iter (fun nl ol -> Hashtbl.replace known (String.sub nl 1 (String.length nl - 1)) (int_of_string (String.sub ol 1 (String.length ol - 1)))) map;
  List.sort compare retracts, adds, known, !same

(* The retractions of a document's old facts ([l]'s record, [own] those its groups wrote), as the documents still
   loaded state them: a fact [l] wrote that another document states (rdf/also) stays, [l] noting it gave it up
   (rdf/gave); a fact [l] found held when it came goes when no other document states it and the document that wrote it
   gave it up (a program's fact stays). The keys of a fact that goes are taken from every record *)
let shared_retracts (v : view) (r : record_props) l ~own retracts =
  List.concat_map
    (function
      | Retract (e, p, x) as op ->
        let k = fact_key (e, p, x) in
        let stating = things v r.ralso (Text k) in
        let others = List.filter (fun t -> t <> l) stating and givers = things v r.rgave (Text k) in
        let tidy = List.map (fun t -> Retract (t, r.rgave, Text k)) givers @ List.map (fun t -> Retract (t, r.ralso, Text k)) stating in
        let mine = if List.mem l stating then [ Retract (l, r.ralso, Text k) ] else [] in
        if own (e, p, x) then if others <> [] then Add (l, r.rgave, Text k) :: mine else op :: tidy
        else if others = [] && givers <> [] then op :: tidy
        else mine
      | op -> [ op ])
    retracts

(* A revert of loads' groups as the documents still loaded state their facts (History.revert_adjust): a fact a reverted
   load wrote that another document states stays, the load noting it gave it up (rdf/gave); a fact a reverted load
   found held (its rdf/also, reverted with its groups) goes when no other document states it and the document that
   wrote it gave it up. A database with no load's record: the operations as they are *)
let shared_revert (v : view) (gs : Cepheus.Group.t list) ops =
  match property v "rdf/also", property v "rdf/gave", property v "rdf/groups", property v "rdf/iri" with
  | Some ralso, Some rgave, Some rgroups, Some riri ->
    let load_of = Hashtbl.create 16 in
    List.iter (fun (g : Cepheus.Group.t) -> match things v rgroups (Int g.n) with l :: _ -> Hashtbl.replace load_of g.n l | [] -> ()) gs;
    let writer = written_by (List.filter (fun (g : Cepheus.Group.t) -> Hashtbl.mem load_of g.n) gs) in
    Hashtbl.filter_map_inplace (fun _ n -> Hashtbl.find_opt load_of n) writer;
    (* the keys this revert takes from records *)
    let leaving = Hashtbl.create 16 in
    List.iter (function Retract (t, p, Text k) when p = ralso || p = rgave -> Hashtbl.replace leaving (t, p, k) () | _ -> ()) ops;
    let holders p k = List.filter (fun t -> not (Hashtbl.mem leaving (t, p, k))) (things v p (Text k)) in
    let ungive k = List.map (fun t -> Retract (t, rgave, Text k)) (holders rgave k) in
    (* the things of the facts that stay keep their names *)
    let named = Hashtbl.create 16 in
    let adjusted =
      List.concat_map
        (function
          | Retract (e, p, x) as op when p <> riri && p <> ralso && p <> rgave && Hashtbl.mem writer (e, p, x) ->
            let l = Hashtbl.find writer (e, p, x) and k = fact_key (e, p, x) in
            if List.exists (fun t -> t <> l) (holders ralso k) then begin
              Hashtbl.replace named e ();
              (match x with Link t -> Hashtbl.replace named t () | _ -> ());
              [ Add (l, rgave, Text k) ]
            end
            else op :: ungive k
          | Retract (t, p, Text k) as op when p = ralso -> (
            match held_fact v k with
            | Some (e, q, x) when (not (Hashtbl.mem writer (e, q, x))) && List.for_all (fun u -> u = t) (holders ralso k) && holders rgave k <> [] ->
              op :: Retract (e, q, x) :: ungive k
            | _ -> [ op ])
          | op -> [ op ])
        ops
    in
    let seen = Hashtbl.create 64 in
    List.filter
      (fun op ->
        match op with
        | Retract (t, p, _) when p = riri && Hashtbl.mem named t -> false
        | op -> if Hashtbl.mem seen op then false else (Hashtbl.replace seen op (); true))
      adjusted
  | _ -> ops

let () = Cepheus.History.revert_adjust := shared_revert

(* Load a document whole ([src] from its first byte; [digest], the scope of its blank nodes: Rdf_load's digest of its
   bytes; [size] its bytes), its record kept: Ok of what it did. A document loaded whole already is not read again
   ([opt.again] reads it again); one an earlier run stopped in goes on from its last group. [replaces] (l, history):
   the document is a new version of load [l]'s, loaded as the difference from what that load's groups (read in
   [history]) added and holds asserted, its record then this document's. The OWL constructs the rules cannot map are
   mapped after (Rdf_owl), and the groups that wrote the document's facts are kept in the record (rdf/groups) *)
let load_document_via (b0 : backend) (vo : vocab) (opt : options) ?name ?replaces ~digest ~size (src : Rdf_src.t) :
    (outcome, error * report) result =
  let t0 = Unix.gettimeofday () in
  let rep = new_report () in
  (* the groups written through [b] (the declarations' are the schema's, no document's), newest first *)
  let wm = Mutex.create () and written = ref [] in
  let b =
    { b0 with
      write =
        (fun ~why ops ->
          let r = b0.write ~why ops in
          (match r with Ok (r : receipt) -> Mutex.protect wm (fun () -> written := r.group :: !written) | Error _ -> ());
          r) }
  in
  let groups () = List.rev (Mutex.protect wm (fun () -> !written)) in
  let rp = ref None in
  (* the groups written and not yet in record [l]'s, as its operations *)
  let record_groups (v : view) l =
    match !rp with
    | None -> []
    | Some rp ->
      (* a table of those it has: linear in the groups *)
      let have = Hashtbl.create 64 in
      if l >= 0 then List.iter (function Value.Int g -> Hashtbl.replace have g () | _ -> ()) (values v l rp.rgroups);
      List.filter_map (fun g -> if Hashtbl.mem have g then None else Some (Add (l, rp.rgroups, Int g))) (groups ())
  in
  (* the record's last write: the groups not in it yet (not counted: no fact of the document) *)
  let close_record () =
    let v = b0.view () in
    match things v vo.source (Text digest) with
    | l :: _ -> (match record_groups v l with [] -> () | ops -> ignore (b0.write ~why:(opt.why ^ ": record") ops))
    | [] -> ()
  in
  let text = function Some s -> [ Text s ] | None -> [] in
  (* what the record says of the document, read when its last group is made *)
  let record_ops rp (h : header) l =
    let v = b0.view () in
    (match name with Some n -> set_values v l rp.rname [ Text n ] | None -> [])
    @ set_values v l rp.rontology (text h.ontology)
    @ set_values v l rp.rversion (text h.version)
    @ set_values v l rp.rimports (List.map (fun s -> Text s) (List.sort compare h.imports))
  in
  let ops_at l = record_groups (b0.view ()) l in
  let h = { ontology = None; version = None; imports = [] } in
  let body () =
    let r = record_props b in
    rp := Some r;
    let v = b.view () in
    match replaces with
    | None ->
      let reached = done_to v vo digest in
      if reached >= size && reached > 0 && not opt.again then (rep.already <- true; rep.offset <- reached; 0, 0)
      else begin
        let resume = if opt.again then 0 else reached in
        rep.resumed <- resume;
        let skipped = ref 0 in
        run b vo opt ~scope:digest ~feed:(parse opt src) ~offset:(fun () -> Rdf_src.offset src) ~resume ~skip:(resume > 0) ~ops_at
          ~close:(record_ops r h) ~skipped ~header:h ?also:(if opt.again then None else Some r.ralso) rep;
        rep.triples, !skipped
      end
    | Some (l, history) ->
      if values v l vo.source = [] then raise (Stop (Failed (Printf.sprintf "%d is no load's record (Loads lists them)" l)));
      let olds = List.filter_map (function Value.Int g -> Some g | _ -> None) (values v l r.rgroups) in
      if olds = [] then
        raise (Stop (Failed (Printf.sprintf "load %d keeps no groups (loaded before loads kept them, or reverted): load the new version without replaces" l)));
      let gs =
        match Cepheus.History.by_numbers history olds with
        | Ok gs -> gs
        | Error (Too_old first) ->
          raise (Stop (Failed (Printf.sprintf "the history no longer reaches the groups of load %d (it reaches back to group %d)" l first)))
        | Error (Failed e) -> raise (Stop (Failed (resolve_message e)))
        | Error (Refused (_, m)) -> raise (Stop (Failed m))
      in
      (* its old facts: those its groups wrote, but those it gave up, and those it found held *)
      let key_set p = let h = Hashtbl.create 16 in List.iter (function Text k -> Hashtbl.replace h k () | _ -> ()) (values v l p); h in
      let gave = key_set r.rgave in
      let also = Hashtbl.fold (fun k () acc -> match held_fact v k with Some f -> f :: acc | None -> acc) (key_set r.ralso) [] in
      (* those its groups wrote, no later version of it dropped and it did not give up: it is their writer *)
      let own = written_by gs in
      if Hashtbl.length gave > 0 then Hashtbl.filter_map_inplace (fun f g -> if Hashtbl.mem gave (fact_key f) then None else Some g) own;
      let old = old_triples v vo ~own ~also in
      let news = ref [] and count = ref 0 in
      parse opt src
        ~quad:(fun q ->
          incr count;
          if !count > max_replace then raise (Stop (Failed (Printf.sprintf "a new version of more than %d triples: replaces reads it whole; load it without replaces" max_replace)));
          note_header h q;
          news := q :: !news)
        ~boundary:ignore;
      let retracts, adds, known, same = difference opt ~scope:digest old (List.rev !news) in
      let retracts = shared_retracts v r l ~own:(Hashtbl.mem own) retracts in
      (* the record now this document's: its digest, its offset, what it says *)
      let close l =
        let v = b0.view () in
        set_values v l vo.source [ Text digest ]
        @ List.filter_map (fun x -> if x = Value.Int size then None else Some (Retract (l, vo.loaded, x))) (values v l vo.loaded)
        @ record_ops r h l
      in
      run b vo opt ~scope:digest ~feed:(fun ~quad ~boundary:_ -> List.iter quad adds) ~offset:(fun () -> size) ~resume:0 ~skip:false ~known
        ~first:retracts ~load:l ~ops_at ~close ~also:r.ralso rep;
      let facts = List.filter (function Retract (_, p, _) -> p <> r.ralso && p <> r.rgave | _ -> false) retracts in
      rep.triples + List.length facts, same
  in
  let finish r = rep.seconds <- Unix.gettimeofday () -. t0; r in
  let closing () = try close_record () with _ -> () in
  match body () with
  | written, skipped -> (
    match Rdf_owl.map_via b vo with
    | Error e -> closing (); finish (Error (Refused e, rep))
    | Ok o ->
      close_record ();
      let thing = match things (b0.view ()) vo.source (Text digest) with l :: _ -> l | [] -> 0 in
      let outside = Hashtbl.fold (fun what (n, ex) acc -> (what, n, ex) :: acc) o.outside [] |> List.sort compare in
      finish (Ok { report = rep; thing; written; skipped; doc_groups = groups (); outside }))
  | exception Stop e -> closing (); finish (Error (e, rep))
  | exception Rdf_src.Error { line; col; msg } -> closing (); finish (Error (Syntax { line; col; msg }, rep))
  | exception e -> closing (); raise e
