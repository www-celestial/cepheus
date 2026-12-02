(* The plugins this program carries (carried.c): linking this library is carrying them. Each is made a file and handed
   to the runtime's loader at its first use (Cepheus.Plugin.ensure), by name. *)

external open_ : string -> (string * int * bool) option = "cepheus_plugin_open"

let () = Cepheus.Plugin.carried := fun name -> Option.map Cepheus.Plugin.made (open_ name)
