(* SPARQL's engine, loaded on its first use: its plugin's bytes are inside this program (bin/sparql_blob.c), the runtime
   loads them as a native plugin through its own primitives, as Dynlink does (the library, linked in, would cost every
   start its initialisation), and the plugin's modules fill Cepheus_server.Sparql_hook as they start. The plugin and
   this program come from one build: its units are this build's SPARQL library and endpoint (bin/dune), none of this
   program's, and every unit it calls is here (else the system's loader refuses it, naming the symbol). *)

type handle

(* the plugin's header: its magic first (Cmxs_format), the rest never read here *)
type opaque
type header = { magic : string; units : opaque }

external ndl_open : string -> bool -> handle * header = "caml_natdynlink_open"
external ndl_register : handle -> string array -> unit = "caml_natdynlink_register"
external ndl_run : handle -> string -> unit = "caml_natdynlink_run"
external plugin_open : unit -> string * int * bool = "cepheus_sparql_plugin_open"
external plugin_close : int -> unit = "cepheus_sparql_plugin_close"

let loaded : (unit, string) result option ref = ref None

let load () =
  match plugin_open () with
  | exception Unix.Unix_error (e, call, _) -> Error (Printf.sprintf "SPARQL's engine: %s: %s" call (Unix.error_message e))
  | exception Failure m -> Error ("SPARQL's engine: " ^ m)
  | path, fd, temporary ->
    let done_ () = if fd >= 0 then plugin_close fd; if temporary then try Sys.remove path with Sys_error _ -> () in
    let r =
      match ndl_open path false with
      | exception e -> Error ("SPARQL's engine does not load: " ^ Printexc.to_string e)
      | _, header when header.magic <> Sparql_units.magic -> Error "SPARQL's engine was made by another OCaml"
      | handle, _ -> (
        match
          ndl_register handle (Array.of_list ("_shared_startup" :: Sparql_units.units));
          ndl_run handle "_shared_startup";
          List.iter (ndl_run handle) Sparql_units.units
        with
        | () -> Ok ()
        | exception e -> Error ("SPARQL's engine: its start raised " ^ Printexc.to_string e))
    in
    done_ ();
    r

(* once a process: the first call loads, the others find its result *)
let ensure () =
  match !loaded with
  | Some r -> r
  | None ->
    let r = load () in
    loaded := Some r;
    r
