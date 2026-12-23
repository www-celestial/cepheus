(* Files in the server: each database's vault (DIR/vault), opened at its first use, and the master key that opens
   every vault of the server, in vault.key beside cluster.toml (the cluster's folder, 0700): never in the data, so
   that a copy of the data (a backup, a stolen disk) opens nothing without it. The key is made at the first use when
   the file is missing, readable by the server's user only, and never logged.

   A file is a thing of a file kind K, with five facts: K/Name (a text), K/Size (an int), K/Type (a text: a media
   type), K/Owner (a link: the thing whose key seals the bytes; none for the database's own key) and K/Content (the
   root of its bytes in the vault, 64 hexadecimal digits). Their rights are the kind's (G16): to put a file, a right
   to add to K; to load one, a right to read K. *)

open Cepheus
open Cepheus_vault

(* how the keys without a date take one (ready) *)
type dating = {
  made : int;  (* their date *)
  latest : int;  (* a date past this group is none *)
  keep : int -> bool;  (* the things whose keys stay without: which side of an erasure they were made on is not known *)
}

type cell = {
  m : Mutex.t;
  mutable vault : Vault.t option;
  dir : string;
  disk : Disk.t;
  master : unit -> (string, string) result;
  existing : unit -> (string, string) result;  (* the master key, never made (a Raft follower's) *)
  mutable closed : bool;  (* the server stops: never opened again *)
  say : string -> unit;  (* the server's log *)
  (* the erasures of its things (erase_keys, below) *)
  em : Mutex.t;
  mutable told : (int, int) Hashtbl.t;  (* under [em]: the things whose erasure was told here, and its newest group *)
  mutable told' : (int, int) Hashtbl.t;  (* under [em]: those before them ([max_told] a table) *)
  left : (int, int) Hashtbl.t;  (* under [em]: those whose key may be left *)
  newest : int Atomic.t;  (* the newest of these groups, written under [em]; 0: none was told *)
  mutable at : unit -> int;  (* the database's group *)
  mutable dating : dating option;  (* once the database is open; done when the vault opens, before anything uses it *)
  mutable tried : int;  (* the last time the dates were to be saved (Disk.now) *)
  mutable undated : int;  (* a key without a date was made at this group at the latest *)
  mutable follows : bool;  (* a replica that did not reach its primary yet: an undated key is for the primary to say *)
}

let cell ?(disk = Disk.real) ?existing ?(say = ignore) ?(follows = false) ~master dir =
  { m = Mutex.create (); vault = None; dir; disk; master; existing = Option.value existing ~default:master; closed = false; say;
    em = Mutex.create (); told = Hashtbl.create 8; told' = Hashtbl.create 1; left = Hashtbl.create 1; newest = Atomic.make 0; at = (fun () -> 0); dating = None; tried = 0; undated = max_int; follows }

let not_dated c m = c.say ("the vault's keys made by an older version could not be dated yet: " ^ m)

(* nothing to do, most often: the vault knows it (Vault.date) *)
let date_keys c v =
  match c.dating with
  | None -> ()
  | Some d -> ( match Vault.date ~newest:d.latest ~keep:d.keep v ~made:d.made with Ok () -> () | Error e -> not_dated c (Vault.message e))

(* the vault, opened at its first use; [make] false: with a master key that exists, never one made (a Raft cluster's
   servers share one: a follower that lacks it must not make another) *)
let vault ?(make = true) c =
  Mutex.protect c.m (fun () ->
      match c.vault with
      | Some v -> Ok v
      | None when c.closed -> Error "the server is stopping"
      | None -> (
        match (if make then c.master else c.existing) () with
        | Error m -> Error m
        | Ok key -> (
          match Vault.open_ c.disk c.dir ~master:key with
          | Ok v -> date_keys c v; c.vault <- Some v; Ok v
          | Error e -> Error (Vault.message e))))

let close c = Mutex.protect c.m (fun () -> Option.iter Vault.close c.vault; c.vault <- None; c.closed <- true)

(* the vault if it is open, or if it is on the disk (opened then with the master key that exists, never one made);
   None for a database that never had a file *)
let on_disk c =
  match Mutex.protect c.m (fun () -> c.vault) with
  | Some v -> Some v
  | None -> if c.disk.exists (Filename.concat c.dir "keys") then Result.to_option (vault ~make:false c) else None

(* ---- the vault keys of erased things ----
   An erasure of group g destroys the vault key of each thing it erases, if the key existed when it was applied, on
   every server that applies the group; a key made after it is never touched, however often the erasure is told again
   (before its compaction, at every start until then, all of the journal's when DIR/erasures is damaged). The sign is
   in the key's entry: the group the database was at when the key was made (Vault.key), so that nothing has to be
   written when an erasure is dealt with, and that a replica, a follower or a restored copy, which take the entries as
   they are, decide as the server that made the key.

   A key dated g or later was made after the erasure. For that a new key is dated by the newest group published or told
   here, read under the vault's lock when the key is made (Files.writer), and the engine tells an erasure before it
   confirms it: a key is either there when the erasure is told, and destroyed, or dated after it.

   The keys a binary from before dates made have none. They are dated when the server starts ([ready]), once the
   erasures waiting were told: by the group the database is at. An erasure told after that finds them older; one that
   waited there since the older binary cannot know: the key stays (a lost file cannot be given back), and the log says
   so. A Raft member's and a replica's vault may be ahead of its groups (a file's key comes before its facts): a key
   of a thing that an erasure of its log, not applied here yet, names (of any thing, for a replica behind its primary)
   may be older than the erasure or not. It stays without a date, on the disk, until that erasure is applied: kept
   then, and said, by whichever process applies it.

   An erasure whose key could not be destroyed (no master key, a failed disk) stays recorded (false), and is told again
   before the thing's next file: no file goes under a key that is to be destroyed. *)

let kept c x g =
  c.say
    (Printf.sprintf
       "the vault key of erased thing %d is kept: it was made by an older version, and nothing says whether before the erasure of group %d or after it; if its files are to go too, cepheus.Erase(thing, db), without kind, destroys it"
       x g)

(* the key of [x], erased at group [g] at the latest; false when it may be left *)
let settle c vt x g =
  match Vault.key vt x with
  | No_key -> true
  | Made m when m >= g -> true
  | Undated when g <= c.undated -> if c.follows then false else (kept c x g; true)
  | Made _ | Undated -> (
    match Vault.erase vt x with
    | Ok () -> true
    | Error e ->
      c.say (Printf.sprintf "the vault key of erased thing %d was not destroyed, it will be at the next start: %s" x (Vault.message e));
      false)

(* the erasures kept in memory: those of a key left, and the last ones, for a key older than its erasure that comes from
   another copy after it *)
let max_told = 65_536

(* under [em] *)
let told_ c x = match Hashtbl.find_opt c.left x with Some _ as g -> g | None -> ( match Hashtbl.find_opt c.told x with Some _ as g -> g | None -> Hashtbl.find_opt c.told' x)
let told c x = Mutex.protect c.em (fun () -> told_ c x)

let settled c vt x g =
  let done_ = settle c vt x g in
  Mutex.protect c.em (fun () -> if done_ then Hashtbl.remove c.left x else Hashtbl.replace c.left x g);
  done_

(* The vault keys of the things erased, each with the group of its erasure (Engine's on_erase). False when one may be
   left, the log told why: the engine keeps the erasure recorded, and tells it again. *)
let erase_keys c erased =
  let things =
    Mutex.protect c.em (fun () ->
        let l = Hashtbl.create 8 in
        List.iter
          (fun (g, x, _) ->
            let g = max g (Option.value (told_ c x) ~default:0) in
            Atomic.set c.newest (max (Atomic.get c.newest) g);
            if Hashtbl.length c.told >= max_told then (c.told' <- c.told; c.told <- Hashtbl.create 8);
            Hashtbl.replace c.told x g;
            Hashtbl.replace l x g)
          erased;
        List.sort compare (Hashtbl.fold (fun x g l -> (x, g) :: l) l []))
  in
  things = []
  || (not (c.disk.exists (Filename.concat c.dir "keys")))
  ||
  match vault ~make:false c with
  | Error m -> c.say (Printf.sprintf "the vault keys of erased things were not destroyed, they will be at the next start: %s" m);
    Mutex.protect c.em (fun () -> List.iter (fun (x, g) -> Hashtbl.replace c.left x g) things);
    false
  | Ok vt ->
    let all = List.fold_left (fun all (x, g) -> settled c vt x g && all) true things in
    (* those kept in doubt are not any more: their dates say it from here on *)
    (match c.dating with
     | Some _ when (not c.follows) && List.exists (fun (x, _) -> Vault.key vt x = Undated) things -> (
       let told = Hashtbl.create 8 in
       List.iter (fun (x, _) -> Hashtbl.replace told x ()) things;
       match Vault.date ~keep:(fun x -> not (Hashtbl.mem told x)) vt ~made:c.undated with
       | Ok () -> ()
       | Error e -> not_dated c (Vault.message e))
     | _ -> ());
    all

let date_now c () = Mutex.protect c.em (fun () -> max (Atomic.get c.newest) (c.at ()))

(* a date past any group the server it came from can be at: a random number (Vault.entry_made). Between two servers the
   one that made the key may be ahead, never by so much *)
let far = 1 lsl 32

(* the dates that a full disk refused, tried again: once in [retry_ms], each time writes the keys' file whole *)
let retry_ms = ref 5_000

let save c vt =
  let now = c.disk.now () in
  if abs (now - c.tried) >= !retry_ms then begin
    c.tried <- now;
    match Vault.save vt with Ok () -> () | Error e -> not_dated c (Vault.message e)
  end

(* The database is open, at group [at ()], its waiting erasures told: the keys without a date take one, and those a
   copy of a database that went further holds (a backup restored) come back to this group. [ahead]: the newest group
   the vault of a Raft member or of a replica may have keys from; [doubt]: the things that a group past [at ()], up to
   it, may erase. A vault whose keys all have dates is not opened for that. *)
let ready ?ahead ?(doubt = fun _ -> true) c at =
  let g = at () in
  let bound = match ahead with Some a -> max a g | None -> g in
  c.at <- at;
  let d = { made = g; latest = (if ahead = None then g else bound + far); keep = (if bound > g then doubt else fun _ -> false) } in
  c.undated <- bound;
  c.follows <- false;
  match
    Mutex.protect c.m (fun () ->
        c.dating <- Some d;
        match c.vault with Some v -> date_keys c v; false | None -> Vault.undated ~newest:d.latest c.disk c.dir)
  with
  | exception Disk.Io m -> not_dated c m
  | false -> ()
  | true -> ( match vault ~make:false c with Ok _ -> () | Error m -> not_dated c m)

(* the groups applied reached the bound of the keys in doubt: the erasures up to it were told, what is left takes a date *)
let caught_up c = match c.dating with Some d when d.made < c.undated && c.at () >= c.undated -> ready ~ahead:c.undated c c.at | _ -> ()

(* a replica promoted: its groups are the database's from here on *)
let promoted c at =
  c.follows <- false;
  let l = Mutex.protect c.em (fun () -> Hashtbl.fold (fun x g l -> (g, x, "") :: l) c.left []) in
  ignore (erase_keys c l);
  ready c at

let unsettled x = Error (Vault.Io (Printf.sprintf "the key of thing %d, erased, could not be destroyed yet" x))

(* a file of [domain] begun, in the vault [vt] of [c]. The erasures told of it are looked at once its key is in hand: an
   older key they left is destroyed now, or the file refused *)
let writer c vt ~domain ~cold =
  if Vault.unsaved vt then save c vt;
  match Vault.writer ~made:(date_now c) vt ~domain ~cold with
  | Error _ as e -> e
  | Ok _ as w when Atomic.get c.newest = 0 -> w  (* no erasure was told: most often *)
  | Ok _ as w -> (
    match told c domain with
    | None -> w
    | Some g -> if not (settled c vt domain g) then unsettled domain else if Vault.key vt domain = No_key then Error (Vault.Erased domain) else w)

(* the keys that came from another copy, by their entries, settled with the erasures told before they came *)
let settle_entries c vt ~newest entries =
  List.fold_left
    (fun r e ->
      let x = Vault.entry_domain e in
      match r, told c x with
      | Ok (), Some g ->
        if Vault.entry_undated ~newest e then (if Vault.key vt x <> No_key then kept c x g; r) else if settled c vt x g then r else unsettled x
      | _ -> r)
    (Ok ()) entries

(* a Raft follower's: the keys of a file committed before its facts *)
let take_keys c vt entries =
  let fresh = List.filter (fun e -> Vault.key vt (Vault.entry_domain e) = No_key) entries in
  let made = date_now c () in
  let newest = made + far in
  match Vault.take_keys ~made ~newest vt entries with Ok () -> settle_entries c vt ~newest fresh | e -> e

(* a replica's: the file of [root] and its key, cited by a group up to [upto] *)
let copy_file c vt root ~upto ~fetch ~key =
  let came = ref [] in
  let key d = Result.map (fun e -> came := e :: !came; e) (key d) in
  let newest = max upto (date_now c ()) + far in
  match Vault.copy_file ~made:upto ~newest vt root ~fetch ~key with
  | Ok n -> Result.map (fun () -> n) (settle_entries c vt ~newest !came)
  | e -> e

(* ---- the master key ---- *)

let log_made = ref (fun (_ : string) -> ())

(* the 32 bytes of [path], made when missing (written beside and renamed: whole or not at all) unless [make] is false;
   refused when it is a link, has another size, or is readable by anyone but its owner *)
let master_file ?(make = true) path =
  let read () =
    match Unix.lstat path with
    | st when st.st_kind <> Unix.S_REG -> Error (path ^ " is not a plain file")
    | st when st.st_perm land 0o077 <> 0 -> Error (Printf.sprintf "%s is readable by others (mode %o): chmod 600 it" path st.st_perm)
    | st when st.st_size <> 32 -> Error (path ^ " is not a vault key (32 bytes)")
    | _ -> (
      (* a file its mode or its disk does not let read (Sys_error), or cut meanwhile: said, never raised *)
      try Ok (In_channel.with_open_bin path (fun ic -> really_input_string ic 32)) with
      | Sys_error m -> Error m
      | End_of_file -> Error (path ^ " is not a vault key (32 bytes)"))
  in
  match Unix.lstat path with
  | _ -> read ()
  | exception Unix.Unix_error (Unix.ENOENT, _, _) when not make ->
    Error (path ^ " is missing: the servers of a Raft cluster share one vault key; copy the leader's here (mode 0600)")
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> (
    let tmp = path ^ ".tmp" in
    match
      (try Unix.unlink tmp with Unix.Unix_error _ -> ());
      let fd = Unix.openfile tmp [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC ] 0o600 in
      Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
          let k = Native.random 32 in
          if Unix.write_substring fd k 0 32 <> 32 then failwith "short write";
          Unix.fsync fd);
      Unix.rename tmp path;
      let d = Unix.openfile (Filename.dirname path) [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
      Fun.protect ~finally:(fun () -> Unix.close d) (fun () -> Unix.fsync d)
    with
    | () -> !log_made path; read ()
    | exception Unix.Unix_error (e, call, _) -> Error (Printf.sprintf "%s: %s: %s" path call (Unix.error_message e))
    | exception Failure m -> Error (path ^ ": " ^ m))
  | exception Unix.Unix_error (e, _, _) -> Error (Printf.sprintf "%s: %s" path (Unix.error_message e))

(* ---- a file kind ---- *)

let fields = [ "Name"; "Size"; "Type"; "Owner"; "Content" ]

type props = { pname : int; psize : int; ptype : int; powner : int; pcontent : int }

(* the five properties of kind [k], declared with their types, or why not *)
let props_of (v : Store.view) k =
  let p f typ =
    match Schema.by_name v.schema (k ^ "/" ^ f) with
    | Some id -> (
      match Schema.find v.schema id with
      | Some d when d.typ = typ && not d.many -> Ok id
      | _ -> Error (Printf.sprintf "%s/%s is not a file kind's property (%s, one value)" k f (Value.typ_name typ)))
    | None -> Error (Printf.sprintf "%s is not a file kind of this database: declare %s/%s first" k k f)
  in
  match p "Name" Ttext, p "Size" Tint, p "Type" Ttext, p "Owner" Tlink, p "Content" Ttext with
  | Ok pname, Ok psize, Ok ptype, Ok powner, Ok pcontent -> Ok { pname; psize; ptype; powner; pcontent }
  | (Error m, _, _, _, _) | (_, Error m, _, _, _) | (_, _, Error m, _, _) | (_, _, _, Error m, _) | (_, _, _, _, Error m) -> Error m

(* the facts of a new file *)
let facts p ~name ~typ ~owner ~size ~root =
  [ Resolve.Add (-1, p.pname, Text name); Add (-1, p.psize, Int size); Add (-1, p.ptype, Text typ); Add (-1, p.pcontent, Text (Vault.hex root)) ]
  @ if owner > 0 then [ Resolve.Add (-1, p.powner, Link owner) ] else []

(* the root of a file: the value of its Content, a property whose name ends with /Content *)
let root_of (v : Store.view) thing prop =
  match Schema.find v.schema prop with
  | Some d when d.typ = Ttext && Filename.check_suffix d.name "/Content" -> (
    match Cepheus.values v thing prop with
    | [ Text h ] -> ( match Vault.of_hex h with Some r -> Ok r | None -> Error ("invalid", "this value is not the root of a file"))
    | _ -> Error ("missing", Printf.sprintf "thing %d has no file of this kind" thing))
  | _ -> Error ("invalid", "a file is loaded by the Content property of its kind")

(* ---- bounds ---- *)

let max_name = 4096
let max_type = 255

(* a connection's files being put at once *)
let max_puts = 4

(* the largest file (1 TiB): a Put that sends more is refused, its bytes already stored left to the vault's cleaning *)
let max_size = ref (1 lsl 40)

let code_of (e : Vault.error) =
  match e with
  | Missing m -> "missing", m
  | Damaged m -> "damaged", m
  | Erased _ -> "erased", Vault.message e
  | Io m -> "io", m
  | Invalid m -> "invalid", m
  | Busy m -> "busy", m

(* a file being put on a connection *)
type put = { w : Vault.writer; p : props; meta : Wire.request; mutable bytes : int }
