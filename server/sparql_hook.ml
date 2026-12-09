(* SPARQL's place in the server and the command, filled when its engine is loaded. The engine (the SPARQL library, the
   HTTP endpoint and cepheus sparql) is a plugin that the cepheus command carries (Cepheus.Plugin, the library
   cepheus_plugins), loaded only when it is used: by cepheus sparql, and by a server whose cluster.toml has a [sparql]
   section. Every other command, and a server without [sparql], never maps it: their start and their memory are those
   of a program without SPARQL (the runtime's work at a start grows with the code a program links: its table of frame
   descriptors). *)

type db = { name : string; view : unit -> Cepheus.Store.view; live : Cepheus.Engine.live }

(* The endpoint started: stop closes its listener and waits for its accepting thread. *)
type endpoint = { stop : unit -> unit }

type start =
  Config.sparql ->
  tls:Tls.ctx option ->
  dbs:(unit -> db list) ->  (* the databases now: some are added and dropped while the server runs *)
  tokens:(unit -> Tokens.t) ->
  timeout:float ->
  reads:(unit -> string option) ->
  writes:(unit -> string option) ->
  endpoint

(* Set by the engine as it loads. *)
let start : start option ref = ref None
let command : (string list -> unit) option ref = ref None

let name = "cepheus_sparql"

(* the engine loaded, once a process; a program that does not carry it says so *)
let load () =
  match Cepheus.Plugin.ensure name with
  | Ok (), _ -> if !start = None || !command = None then Error "SPARQL's engine loaded without its parts" else Ok ()
  | Error e, _ -> Error ("SPARQL's engine (the plugin " ^ name ^ ") did not load: " ^ Cepheus.Plugin.message e)

(* HTTP on the loopback, HTTPS elsewhere *)
let loopback host = host = "127.0.0.1" || host = "::1" || host = "localhost"
