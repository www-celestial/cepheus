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

(* Config.cmxs_magic_number of OCaml 5.5: another OCaml writes other headers, which this reading would get wrong *)
let magic = "Caml1999D037"

(* why a plugin did not load: made by another build (or OCaml), or it failed, or the program does not carry it *)
type error = Other_build of string | Failed of string | Not_carried

(* the units of the plugins loaded so far, and the file of each: a later plugin is checked against them too *)
let loaded : (string, global * string) Hashtbl.t = Hashtbl.create 16

(* the plugin's units against the program's: each interface it was compiled with, and each implementation it calls, the
   program's own, else the plugin is of another build *)
let consistent units =
  let program = Hashtbl.create 1024 in
  List.iter (fun g -> Hashtbl.replace program g.gname g) (ndl_getmap ());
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

   A plugin's bytes are inside the program that uses it (the cepheus command carries the EL reasoner's and SPARQL's
   engine: the library cepheus_plugins, plugins/), in its read-only data, which no start touches. At its first use the
   plugin becomes a file for the loader (Linux: a memfd sealed against any write; elsewhere a file of the temporary
   folder, mode 0600, removed once loaded), then [load] checks and runs it. So nothing is installed beside the program,
   no file another user could change is ever mapped, and no plugin of another build can be found: a program carries
   those of its own build. A program that carries none (an OCaml program of yours, most tests) has none, and the code
   that needs one says so. *)

(* by name ("cepheus_dl", "cepheus_sparql"): the plugin's file, made now, and what to do once it is loaded; set by a
   program that carries plugins, as it starts *)
let carried : (string -> (string * (unit -> unit)) option) ref = ref (fun _ -> None)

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
