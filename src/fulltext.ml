(* Full-text search as the core above Store sees it: what a question's Match gives (its things and their scores), what
   a merge's search section is, and the plugin's functions for them (Search_hook says how the plugin comes). *)

(* the things a Match finds, sorted, and their scores *)
type scored = { es : int array; sc : float array }

(* the score as a question gives it: Money of 6 digits (millionths), whose words keep its order *)
let score_digits = 6
let score_word s = Float.to_int (Float.round (s *. 1e6))

(* the bytes of a Match's query, at most *)
let max_query = 1024

(* a run part's search section, made by a merge (run format 11): its size, its bytes into a writer (bytes, offset,
   length), and its spool closed *)
type part = { size : int; emit : (Bytes.t -> int -> int -> unit) -> unit; close : unit -> unit }

let no_part = { size = 0; emit = ignore; close = ignore }

(* what the plugin gives the core above Store *)
type impl = {
  build : Disk.t -> dir:string -> name:string -> Store.view -> Store.run array -> bottom:bool -> Bulk.t -> part * part;
      (* a merge's two search sections (additions, retractions) of view v over the runs merged *)
  parse : string -> unit;  (* a query read; Query.Bad says why it is malformed *)
  run : ?stop:Query.stop -> Store.view -> (int * float) list -> string -> scored;
      (* a Match in a view: its fields with their weights, its query *)
  snippet : ?width:int -> Lang.lang -> string -> string -> string * (int * int) list;
      (* the window of a text that holds the most words a query matches, and their byte spans in it *)
  check : Store.view -> unit;  (* every index read whole; one that does not read is marked, for the next full merge *)
}

let impl : impl option Atomic.t = Atomic.make None
let install i = Atomic.set impl (Some i)

(* the plugin's functions, the plugin loaded at the first call (Search_hook.load); [Search_hook.Unavailable] says why
   not *)
let get () =
  match Atomic.get impl with
  | Some i -> i
  | None -> (
    Search_hook.load ();
    match Atomic.get impl with
    | Some i -> i
    | None -> raise (Search_hook.Unavailable (Search_hook.refusal "it loaded but gave no search")))

(* the free pages of malloc's arenas given back to the system (src/trim_stubs.c): a merge's search build calls it after
   its full collections *)
external malloc_trim : unit -> unit = "cepheus_malloc_trim"
