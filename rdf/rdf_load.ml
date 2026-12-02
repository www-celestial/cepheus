(* A load: an RDF file into a database, streaming, in groups of [group] triples cut between statements, each group
   atomic (G2) and holding the offset of the file it reached ([L rdf/loaded N], L the load's thing, named by the scope:
   the digest of the file's bytes). So a load that stopped (a crash, an error) goes on from its last group when run
   again, and a file loaded twice changes nothing: the same IRIs are the same things (the table [t rdf/iri "IRI"]), the
   same blank nodes the same skolem names, and an Add of a fact that holds is nothing.

   Memory is bounded whatever the file: the parser's buffer, one group's operations, and the IRIs the load keeps
   (two generations of at most [cache] each; an IRI found in neither is looked up in the view). *)

open Cepheus
module T = Rdf_term
module M = Rdf_map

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
type flight = { names : (string, int) Hashtbl.t; mutable result : (Cepheus.receipt, Cepheus.error) result option; mutable took : float; count : int; at : int option; parity : int }

(* [src] read from [resume] on ([skip]: the bytes before it parsed again but not written, for the syntaxes whose state
   (prefixes, base) a seek would lose) *)
let run (b : M.backend) (vo : M.vocab) (opt : options) ~scope ~(src : Rdf_src.t) ~resume ~skip (rep : report) =
  let view _ = b.view () and declare _ props = b.declare props and write _ ~why ops = b.write ~why ops in
  let db = () in
  let v0 = view db in
  let o = vo.o in
  let load_thing = ref (match things v0 vo.source (Text scope) with t :: _ -> Some t | [] -> None) in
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
  let ops = ref [] and count = ref 0 and next = ref 0 in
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
  let graph_suffix (q : T.quad) =
    match opt.graphs, q.g with
    | Merge, _ -> None
    | Into g, None -> Some g
    | Keep, None -> None
    | (Keep | Into _), Some (T.Iri g) -> Some g
    | (Keep | Into _), Some (T.Blank l) -> Some (skolem l)
    | _, Some (T.Literal _) -> raise (Stop (Failed "a literal as a graph's name"))
  in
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
    if (not skip) || Rdf_src.offset src > resume then begin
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
         add (Add (s, p, value))
       | o ->
         let x = node o in
         let p = property_k q.p M.Link g Tlink in
         add (Add (s, p, Link x)));
      incr count
    end
  in
  (* the group before, written: its receipt's ids given to its names; a function patching its ids in this group's *)
  let settle () =
    match !inflight with
    | None -> Fun.id
    | Some (th, f) ->
      Thread.join th;
      inflight := None;
      let r = match f.result with Some (Ok r) -> r | Some (Error e) -> raise (Stop (Refused e)) | None -> raise (Stop (Failed "the group's write stopped")) in
      rep.writing <- rep.writing +. f.took;
      let ids = Hashtbl.create (List.length r.things + 1) in
      List.iter (fun (k, id) -> Hashtbl.replace ids k id) r.things;
      let real k = if k < 0 then (match Hashtbl.find_opt ids k with Some id -> id | None -> k) else k in
      Hashtbl.iter (fun name k -> cache_add name (real k)) f.names;
      rep.things <- rep.things + List.length r.things;
      (if !load_thing = None && f.at <> None then match things (view db) vo.source (Text scope) with t :: _ -> load_thing := Some t | [] -> ());
      rep.triples <- rep.triples + f.count;
      rep.groups <- r.group :: rep.groups;
      Option.iter (fun off -> rep.offset <- off) f.at;
      view_now := view db;
      let lo = if f.parity = 1 then min_int else -(1 lsl 40) in
      let hi = if f.parity = 1 then -(1 lsl 40) - 1 else -1 in
      (fun e -> if e >= lo && e <= hi then real e else e)
  in
  let flush ~at =
    if !ops <> [] || at <> None then begin
      let prev_id = settle () in
      last_name := "";
      let ops_now = schema_first prev_id in
      let ops_now =
        match at with
        | None -> ops_now
        | Some off -> (
          match !load_thing with
          | Some l -> Add (l, vo.loaded, Int off) :: ops_now
          | None -> let k = fresh () in Add (k, vo.source, Text scope) :: Add (k, vo.loaded, Int off) :: ops_now)
      in
      (* a group cut inside a statement: its anonymous blank nodes named, for the statement's next triples *)
      let named_anon = if at = None then Hashtbl.fold (fun l k acc -> (skolem l, k) :: acc) anon [] else [] in
      List.iter (fun (name, k) -> Hashtbl.replace !gnew name k; cache_add name k) named_anon;
      let ops_now = List.map (fun (name, k) -> Add (k, vo.iri, Text name)) named_anon @ ops_now in
      let f = { names = !gnew; result = None; took = 0.; count = !count; at; parity = !parity } in
      let th =
        Thread.create
          (fun ops ->
            let tw = Unix.gettimeofday () in
            f.result <- Some (try write db ~why:opt.why ops with e -> Error (Invalid ("the write failed: " ^ Printexc.to_string e)));
            f.took <- Unix.gettimeofday () -. tw)
          ops_now
      in
      inflight := Some (th, f);
      gnew := Hashtbl.create 65536; Hashtbl.reset anon;
      ops := []; count := 0; next := 0; parity := 1 - !parity
    end
  in
  let boundary () =
    if (not skip) || Rdf_src.offset src > resume then
      if !count >= opt.group then flush ~at:(Some (Rdf_src.offset src))
  in
  let quad q = quad q; if !count >= 4 * opt.group then flush ~at:None in
  match
    Rdf.parse ~base:opt.base ~max_depth:opt.max_depth ~jsonld:opt.jsonld opt.syntax src ~quad ~boundary;
    flush ~at:(Some (Rdf_src.offset src))
  with
  | () -> let (_patch : int -> int) = settle () in ()
  | exception e ->
    (* the group in flight is the database's or not: its outcome counted before the error goes up *)
    (try let (_patch : int -> int) = settle () in () with Stop _ -> ());
    raise e

(* load a file (a path) into db, whose vocabulary [vo] Rdf_map.setup made *)
let load_file_via (b : M.backend) (vo : M.vocab) (opt : options) path : (report, error * report) result =
  let view _ = b.view () in
  let db = b in
  let t0 = Unix.gettimeofday () in
  let rep = { triples = 0; things = 0; properties = 0; groups = []; offset = 0; resumed = 0; already = false; seconds = 0.; writing = 0. } in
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
          let done_to = match things v vo.source (Text scope) with l :: _ -> List.fold_left (fun m x -> match x with Value.Int n -> max m n | _ -> m) 0 (values v l vo.loaded) | [] -> 0 in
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
            run db vo opt ~scope ~src ~resume ~skip:(resume > 0 && not seekable) rep;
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
  let rep = { triples = 0; things = 0; properties = 0; groups = []; offset = 0; resumed = 0; already = false; seconds = 0.; writing = 0. } in
  let finish r = rep.seconds <- Unix.gettimeofday () -. t0; match r with Ok () -> Ok rep | Error e -> Error (e, rep) in
  match Unix.openfile file [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 with
  | exception Unix.Unix_error (e, _, _) -> finish (Error (Failed (file ^ ": " ^ Unix.error_message e)))
  | fd ->
    let scope = Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> match opt.scope with Some s -> s | None -> digest_fd fd) in
    let v = view db in
    let done_to = match things v vo.source (Text scope) with l :: _ -> List.fold_left (fun m x -> match x with Value.Int n -> max m n | _ -> m) 0 (values v l vo.loaded) | [] -> 0 in
    let ic = Unix.open_process_args_in argv.(0) argv in
    let r =
      try
        (* the decompressed size is unknown before the end: a load whole is one whose last group says so *)
        let src = Rdf_src.of_channel ic in
        let resume = if opt.again then 0 else done_to in
        rep.resumed <- resume;
        run db vo opt ~scope ~src ~resume ~skip:(resume > 0) rep;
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
  let rep = { triples = 0; things = 0; properties = 0; groups = []; offset = 0; resumed = 0; already = false; seconds = 0.; writing = 0. } in
  let scope = match opt.scope with Some sc -> sc | None -> String.sub (Digest.BLAKE128.to_hex (Digest.BLAKE128.string s)) 0 16 in
  let r =
    try run db vo opt ~scope ~src:(Rdf_src.of_string s) ~resume:0 ~skip:false rep; Ok rep with
    | Stop e -> Error (e, rep)
    | Rdf_src.Error { line; col; msg } -> Error (Syntax { line; col; msg }, rep)
  in
  rep.seconds <- Unix.gettimeofday () -. t0;
  r

let load_file db = load_file_via (M.backend db)
let load_command db = load_command_via (M.backend db)
let load_string db = load_string_via (M.backend db)
