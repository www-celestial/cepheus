(* A native plugin (a .cmxs) loaded into the running program, through the primitives of OCaml's runtime that Dynlink
   uses, as Cesia loads its own plugins: the Dynlink library itself, linked in, would cost every program its
   initialisation and its code. The types are those of OCaml 5.5 (Cmxs_format and the globals map of the link), checked
   by the plugin's magic number before anything else is read. The plugin is checked against the program before any of
   its code runs: every interface it was compiled with and every implementation it calls must be the program's own
   (their CRCs), so a plugin of another build, or of another version, is refused, never run. *)

type handle

type unit_ = {
  name : string;
  crc : string;
  imports_cmi : (string * string option) list;
  imports_cmx : (string * string option) list;
  defines : string list;
}

type header = { magic : string; units : unit_ list }
type global = { gname : string; crc_intf : string option; crc_impl : string option; syms : string list }

external ndl_open : string -> bool -> handle * header = "caml_natdynlink_open"
external ndl_register : handle -> string array -> unit = "caml_natdynlink_register"
external ndl_run : handle -> string -> unit = "caml_natdynlink_run"
external ndl_getmap : unit -> global list = "caml_natdynlink_getmap"

(** The core's units that only plugins call, linked with this loader so that every program that can load a plugin
    holds them: the regex engine of SPARQL and of the formula language. A plugin binds to the program's core, never to
    a copy of its own, and the core is not linked whole (Cesia's engine leaves out Engine and its threads). *)
let plugins_call = Regex.make

(* Config.cmxs_magic_number of OCaml 5.5: another OCaml writes other headers, which this reading would get wrong *)
let magic = "Caml1999D037"

(* why a plugin did not load: made by another build (or OCaml), or it failed, or the program does not carry it *)
type error = Other_build of string | Failed of string | Not_carried

(* the units of the plugins loaded so far, and the file of each: a later plugin is checked against them too *)
let loaded : (string, global * string) Hashtbl.t = Hashtbl.create 16

(* the units of the library that loads the plugins when it is not the program (Cesia's engine, which Cesia's own loader
   brought: no map of the runtime holds its units), read from its header by [beside_of]; [] in a program *)
let library : global list ref = ref []

(* the plugin's units against the program's: each interface it was compiled with, and each implementation it calls, the
   program's own, else the plugin is of another build *)
let consistent units =
  let program = Hashtbl.create 1024 in
  List.iter (fun g -> Hashtbl.replace program g.gname g) (ndl_getmap ());
  List.iter (fun g -> Hashtbl.replace program g.gname g) !library;
  Hashtbl.iter (fun name (g, _) -> Hashtbl.replace program name g) loaded;
  let ours = Hashtbl.create 16 in
  List.iter (fun u -> Hashtbl.replace ours u.name u.crc) units;
  let intf (name, crc) =
    match crc, Hashtbl.find_opt program name with
    | Some c, Some { crc_intf = Some c'; _ } when c <> c' -> Error (Other_build ("the interface of " ^ name ^ " differs from the program's"))
    | _ -> Ok ()
  in
  let impl (name, crc) =
    match crc, Hashtbl.find_opt ours name, Hashtbl.find_opt program name with
    | None, _, _ -> Ok ()
    | Some c, Some c', _ -> if c = c' then Ok () else Error (Other_build ("the implementation of " ^ name ^ " differs"))
    | Some c, None, Some { crc_impl = Some c'; _ } -> if c = c' then Ok () else Error (Other_build ("the implementation of " ^ name ^ " differs from the program's"))
    | Some _, None, _ -> Error (Failed ("it calls " ^ name ^ ", which the program does not link"))
  in
  let rec all f = function [] -> Ok () | x :: rest -> (match f x with Ok () -> all f rest | e -> e) in
  all
    (fun u ->
      match Hashtbl.find_opt loaded u.name with
      | Some (_, path) -> Error (Failed (u.name ^ " came already with " ^ path))
      | None when Hashtbl.mem program u.name -> Error (Failed (u.name ^ " is in the program already"))
      | None -> (match all intf u.imports_cmi with Ok () -> all impl u.imports_cmx | e -> e))
    units

(* [load path]: the plugin's units checked, registered and initialised, in their order; [Error] says why not *)
let load path =
  match ndl_open path false with
  | exception e -> Error (Failed (Printexc.to_string e))
  | handle, header ->
    if header.magic <> magic then Error (Other_build "made by another OCaml")
    else begin
      match consistent header.units with
      | Error _ as e -> e
      | Ok () ->
        ndl_register handle (Array.of_list ("_shared_startup" :: List.concat_map (fun u -> u.defines) header.units));
        List.iter
          (fun u ->
            let g = { gname = u.name; crc_intf = Option.join (List.assoc_opt u.name u.imports_cmi); crc_impl = Some u.crc; syms = [] } in
            Hashtbl.replace loaded u.name (g, path))
          header.units;
        (match
           ndl_run handle "_shared_startup";
           List.iter (fun u -> List.iter (ndl_run handle) u.defines) header.units
         with
         | () -> Ok ()
         | exception e -> Error (Failed ("its initialisation raised " ^ Printexc.to_string e)))
    end

(* ---- the plugins a program carries: the one way a plugin comes to it ----

   A plugin's bytes are inside the program that uses it (the cepheus command carries the EL reasoner's, SPARQL's and
   full-text search's engines: the library cepheus_plugins, plugins/), in its read-only data, which no start touches.
   At its first use the plugin becomes a file for the loader (Linux: a memfd sealed against any write; elsewhere a file
   of the temporary folder, mode 0600, removed once loaded), then [load] checks and runs it. So nothing is installed beside the program,
   no file another user could change is ever mapped, and no plugin of another build can be found: a program carries
   those of its own build. A program that carries none (an OCaml program of yours, most tests) has none, and the code
   that needs one says so. Cesia's engine, which Cesia fingerprints whole at each program's first call, carries the
   digests of its plugins instead of their bytes ([beside], below): the same file for the loader, made from the bytes
   of a file beside it once they match the digest. *)

(* by name ("cepheus_dl", "cepheus_sparql", "cepheus_search"): the plugin's file, made now, and what to do once it is loaded; set by a
   program that carries plugins, as it starts *)
let carried : (string -> (string * (unit -> unit)) option) ref = ref (fun _ -> None)

exception Refused of string

external of_string : string -> string -> string * bool = "cepheus_plugin_of_string"
external self : unit -> string option = "cepheus_plugin_self"

(* a plugin's file made, (path, temporary): its path, and what to do once it is loaded (a temporary file removed; a
   memfd kept open, src/plugin_stubs.c) *)
let made (path, temporary) = path, fun () -> if temporary then try Sys.remove path with Sys_error _ -> ()

(* ---- the plugins beside a library: Cesia's engine ----

   Cesia loads its engine (cesia/native) with its own loader, RTLD_LOCAL, and fingerprints the whole file at the first
   call of each program that uses Cepheus: every byte of it costs that call (about 6 ms a MB). So the engine carries
   no plugin's bytes, only their digests (BLAKE2b-256, in the engine, which Cesia's lock checks): a plugin's file sits
   beside the engine's (NAME-TAG.cmxs beside cepheus-TAG.cmxs), read at its first use, checked against its digest,
   and only the bytes checked become the sealed file the loader maps: the file beside is never mapped, so a change to
   it after its check changes nothing. For the plugin's units to bind to the engine's, the engine is made global (it
   exports the symbols the plugin binds to, no other: cesia/native/dune), and its units, which no map of the runtime
   holds, are read from its own header, so that the plugin is checked against them as against a program's. *)

(* the largest plugin read from beside a library *)
let beside_limit = 64 * 1024 * 1024

(* the whole of a regular file (opened before it is looked at: never a FIFO's wait), at most [beside_limit] bytes *)
let read_plugin file =
  match Unix.openfile file [ O_RDONLY; O_CLOEXEC; O_NONBLOCK ] 0 with
  | exception Unix.Unix_error (ENOENT, _, _) -> raise (Refused (file ^ " is missing"))
  | exception Unix.Unix_error (e, _, _) -> raise (Refused (file ^ ": " ^ Unix.error_message e))
  | fd ->
    Fun.protect
      ~finally:(fun () -> Unix.close fd)
      (fun () ->
        match Unix.fstat fd with
        | { st_kind = S_REG; st_size = n; _ } when n <= beside_limit ->
          let b = Bytes.create n in
          let rec go o = if o >= n then o else match Unix.read fd b o (n - o) with 0 -> o | k -> go (o + k) in
          let got = go 0 in
          if got = n then Bytes.unsafe_to_string b else Bytes.sub_string b 0 got
        | { st_kind = S_REG; _ } -> raise (Refused (file ^ " is larger than a plugin can be (64 MB)"))
        | _ -> raise (Refused (file ^ " is not a regular file"))
        | exception Unix.Unix_error (e, _, _) -> raise (Refused (file ^ ": " ^ Unix.error_message e)))

(* [beside_of lib digests name]: the plugin [name] of [digests] (name, hex BLAKE2b-256), from its file beside the
   library [lib]: NAME then the library's name from its first '-' (else NAME.cmxs) *)
let beside_of lib digests name =
  match List.assoc_opt name digests with
  | None -> None
  | Some digest ->
    let base = Filename.basename lib in
    let tag = match String.index_opt base '-' with Some i -> String.sub base i (String.length base - i) | None -> ".cmxs" in
    let file = Filename.concat (Filename.dirname lib) (name ^ tag) in
    let bytes = read_plugin file in
    if not (String.equal (Digest.BLAKE256.to_hex (Digest.BLAKE256.string bytes)) digest) then
      raise (Refused (file ^ " is not the plugin " ^ base ^ " was built with (their BLAKE2 digests differ)"));
    Some (made (of_string name bytes))

(* the units of the library [lib], from its header: it is loaded already, so the loader maps nothing again *)
let units_of lib =
  match ndl_open lib false with
  | exception e -> raise (Refused (Filename.basename lib ^ ": its units could not be read (" ^ Printexc.to_string e ^ ")"))
  | _, header when header.magic <> magic -> raise (Refused (Filename.basename lib ^ " was made by another OCaml"))
  | _, header ->
    List.map
      (fun u -> { gname = u.name; crc_intf = Option.join (List.assoc_opt u.name u.imports_cmi); crc_impl = Some u.crc; syms = [] })
      header.units

(* [beside digests]: [carried] for a library that Cesia loads (its engine), whose plugins are those of [digests] *)
let beside digests name =
  if not (List.mem_assoc name digests) then None
  else
    match self () with
    | None -> raise (Refused "the file of the library that loads it is unknown")
    | Some lib ->
      if !library = [] then library := units_of lib;
      beside_of lib digests name

let m = Mutex.create ()
let results : (string, (unit, error) result * float) Hashtbl.t = Hashtbl.create 4

(* [ensure name]: the plugin loaded, once a process whatever domain or thread asks, and the seconds its load took; a
   refusal is kept and said again, never a second load *)
let ensure name =
  Mutex.protect m (fun () ->
      match Hashtbl.find_opt results name with
      | Some r -> r
      | None ->
        let t0 = Unix.gettimeofday () in
        let r =
          match !carried name with
          | exception Refused m -> Error (Failed m)
          | exception e -> Error (Failed ("its file could not be made: " ^ Printexc.to_string e))
          | None -> Error Not_carried
          | Some (path, release) -> Fun.protect ~finally:release (fun () -> load path)
        in
        let r = r, Unix.gettimeofday () -. t0 in
        Hashtbl.replace results name r;
        r)

let message = function
  | Not_carried -> "this program does not carry it"
  | Other_build m -> m ^ ": it is not of this build of Cepheus"
  | Failed m -> m
