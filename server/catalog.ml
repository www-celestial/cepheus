(* The databases added and dropped while the server runs (cepheus db add NAME [--memory], cepheus db drop NAME
   [--force]: Wire's Admin "db add NAME", "db drop NAME"). cluster.toml stays what the server holds at start; what
   changed since is the server's own file DATA/databases.toml (mode 0600, written beside, forced, renamed over: the
   commit point of each change), never cluster.toml, which an operator writes and may keep in a configuration tool:

     [[database]]               a database added while the server ran
     name = "t1"
     memory = true              held in memory only
     id = "9f0c..."             in a Raft cluster: its id (hex), the same on every server (from the log's entry that added it)

     [[dropped]]                a database dropped while the server ran: never opened again, its folder removed at
     name = "old"               the next start if a crash left it; added again, it leaves this list

   At start the server holds cluster.toml's databases less the dropped ones, then the added ones (Config.load reads
   this file: cepheus backup and the other commands see the same databases): a database that cluster.toml declares
   later as well is the same one. PostgreSQL keeps its databases in a catalog of
   its own (pg_database) that CREATE DATABASE and DROP DATABASE change while it runs, a database a folder of its own
   (base/OID): the same here, with the static declarations of cluster.toml kept as they were. *)

let ( // ) = Filename.concat

type entry = { name : string; memory : bool; id : string  (* its id, 16 bytes; "" but in a Raft cluster *) }

type t = {
  added : entry list;
  dropped : string list;
  applied : int;  (* in a Raft cluster: the index of the last entry of the log that changed this file (0: none) *)
  retired : string list;
      (* the ids (16 bytes) of the databases dropped, whose frames the Raft log or the commit buffer may still hold:
         skipped *)
}

let empty = { added = []; dropped = []; applied = 0; retired = [] }

let valid_name s =
  s <> "" && String.length s <= 64
  && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '_' || c = '-') s
let path data = data // "databases.toml"

let hex s = String.concat "" (List.map (fun c -> Printf.sprintf "%02x" (Char.code c)) (List.of_seq (String.to_seq s)))

let unhex s =
  if String.length s <> 32 || not (String.for_all (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) s) then None
  else Some (String.init 16 (fun i -> Char.chr (int_of_string ("0x" ^ String.sub s (2 * i) 2))))

let quote s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter (function '"' -> Buffer.add_string b "\\\"" | '\\' -> Buffer.add_string b "\\\\" | c -> Buffer.add_char b c) s;
  Buffer.add_char b '"';
  Buffer.contents b

let to_string t =
  let b = Buffer.create 256 in
  Buffer.add_string b "# Written by the server: the databases added and dropped while it ran (cepheus db add, cepheus db drop).\n";
  Buffer.add_string b "# cluster.toml declares the others. Not to be edited while the server runs.\n";
  if t.applied > 0 then Printf.bprintf b "applied = %d\n" t.applied;
  if t.retired <> [] then Printf.bprintf b "retired = [%s]\n" (String.concat ", " (List.map (fun i -> quote (hex i)) t.retired));
  List.iter
    (fun e ->
      Printf.bprintf b "\n[[database]]\nname = %s\n" (quote e.name);
      if e.memory then Buffer.add_string b "memory = true\n";
      if e.id <> "" then Printf.bprintf b "id = %s\n" (quote (hex e.id)))
    t.added;
  List.iter (fun n -> Printf.bprintf b "\n[[dropped]]\nname = %s\n" (quote n)) t.dropped;
  Buffer.contents b

let of_toml file (doc : (string * Toml.value) list) =
  let bad fmt = Printf.ksprintf (fun m -> failwith (Printf.sprintf "%s: %s" file m)) fmt in
  let tables k =
    match List.assoc_opt k doc with
    | Some (Toml.Array l) -> List.map (function Toml.Table t -> t | _ -> bad "[[%s]] must be tables" k) l
    | Some _ -> bad "%s must be written [[%s]]" k k
    | None -> []
  in
  List.iter (fun (k, _) -> if not (List.mem k [ "database"; "dropped"; "applied"; "retired" ]) then bad "unknown key %s" k) doc;
  let name t =
    match List.assoc_opt "name" t with
    | Some (Toml.String n) when valid_name n -> n
    | _ -> bad "a name of lower-case letters, digits, '_' and '-' is expected"
  in
  let added =
    List.map
      (fun t ->
        List.iter (fun (k, _) -> if not (List.mem k [ "name"; "memory"; "id" ]) then bad "[[database]] has an unknown key %s" k) t;
        let memory = match List.assoc_opt "memory" t with Some (Toml.Bool b) -> b | None -> false | Some _ -> bad "memory = true or false" in
        let id = match List.assoc_opt "id" t with Some (Toml.String s) when unhex s <> None -> Option.get (unhex s) | None -> "" | Some _ -> bad "an id of 32 hexadecimal digits" in
        { name = name t; memory; id })
      (tables "database")
  in
  let applied = match List.assoc_opt "applied" doc with Some (Toml.Int n) when n >= 0 -> n | None -> 0 | Some _ -> bad "applied = an index" in
  let retired =
    match List.assoc_opt "retired" doc with
    | Some (Toml.Array l) -> List.map (function Toml.String s when unhex s <> None -> Option.get (unhex s) | _ -> bad "retired = ids of 32 hexadecimal digits") l
    | None -> []
    | Some _ -> bad "retired = [ids]"
  in
  { added; dropped = List.map name (tables "dropped"); applied; retired }

let of_string file s =
  match Toml.parse s with
  | doc -> ( try Ok (of_toml file doc) with Failure m -> Error m)
  | exception Toml.Error (line, m) -> Error (Printf.sprintf "%s, line %d: %s" file line m)

let load data =
  let p = path data in
  if not (Sys.file_exists p) then Ok empty
  else
    match In_channel.with_open_bin p In_channel.input_all with
    | s -> of_string p s
    | exception Sys_error m -> Error m

(* written beside (never through a name planted there: O_EXCL), forced, renamed over, the directory forced *)
let write_file p s =
  let tmp = p ^ ".tmp" in
  (try Unix.unlink tmp with Unix.Unix_error (Unix.ENOENT, _, _) -> ());
  let fd = Unix.openfile tmp [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC ] 0o600 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
      let rec go o = if o < String.length s then go (o + Unix.write_substring fd s o (String.length s - o)) in
      go 0;
      Unix.fsync fd);
  Unix.rename tmp p;
  Cepheus.Disk.real.sync_dir (Filename.dirname p)

let save data t = write_file (path data) (to_string t)

let add t (e : entry) = { t with added = List.filter (fun x -> x.name <> e.name) t.added @ [ e ]; dropped = List.filter (( <> ) e.name) t.dropped }

(* [id]: a Raft cluster's database's id, retired (its frames still in the log are skipped) *)
let drop ?id t name =
  { t with
    added = List.filter (fun x -> x.name <> name) t.added;
    dropped = (if List.mem name t.dropped then t.dropped else t.dropped @ [ name ]);
    retired = (match id with Some i when not (List.mem i t.retired) -> t.retired @ [ i ] | _ -> t.retired) }

let find t name = List.find_opt (fun e -> e.name = name) t.added

