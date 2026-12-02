(* SPARQL's place in the server and the command, filled when its engine is loaded. The engine (the SPARQL library, the
   HTTP endpoint and cepheus sparql) is a plugin that the cepheus command carries inside itself and loads only when it
   is used: by cepheus sparql, and by a server whose cluster.toml has a [sparql] section. Every other command, and a
   server without [sparql], never maps it: their start and their memory are those of a program without SPARQL (the
   runtime's work at a start grows with the code a program links: its table of frame descriptors). *)

type db = { name : string; view : unit -> Cepheus.Store.view; live : Cepheus.Engine.live }

(* The endpoint started: stop closes its listener and waits for its accepting thread. *)
type endpoint = { stop : unit -> unit }

type start =
  Config.sparql ->
  tls:Tls.ctx option ->
  dbs:db list ->
  tokens:(unit -> Tokens.t) ->
  timeout:float ->
  reads:(unit -> string option) ->
  writes:(unit -> string option) ->
  endpoint

(* Set by the engine as it loads. *)
let start : start option ref = ref None
let command : (string list -> unit) option ref = ref None

(* Loads the engine once (the cepheus command sets it); a program that holds none says so. *)
let load : (unit -> (unit, string) result) ref = ref (fun () -> Error "this program holds no SPARQL engine")

(* HTTP on the loopback, HTTPS elsewhere *)
let loopback host = host = "127.0.0.1" || host = "::1" || host = "localhost"
