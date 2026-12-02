(* The plugins this program carries (carried.c): linking this library is carrying them. Each is made a file and handed
   to the runtime's loader at its first use (Cepheus.Plugin.ensure), by name. *)

external open_ : string -> (string * int * bool) option = "cepheus_plugin_open"
external close_ : int -> unit = "cepheus_plugin_close"

let () =
  Cepheus.Plugin.carried :=
    fun name ->
      Option.map
        (fun (path, fd, temporary) ->
          path, fun () -> if fd >= 0 then close_ fd; if temporary then try Sys.remove path with Sys_error _ -> ())
        (open_ name)
