(* Full-text search's place in the core. Its code (the library cepheus_search, in search/: the analyzer and its Unicode
   tables, the stemmers, the index's build at a merge, the queries, the highlights) is a plugin, loaded at its first
   use: the first group that writes a searchable property, the first merge of one, the first Match, the first snippet.
   A program that never searches maps none of its code (it held 2,900 of the cepheus command's frame descriptors, which
   every start-up relocates and hashes: past 65,536 the runtime's table doubles). A program that links cepheus_search
   itself (its tests and benches, an OCaml program that searches) has it installed when it starts, and loads nothing.

   The plugin comes the way a plugin of Cepheus comes (Plugin.ensure): inside the program that uses it (the cepheus
   command carries it: the library cepheus_plugins), or beside Cesia's engine, which carries its digest
   (Plugin.beside: Cesia fingerprints the engine's every byte at each program's first call), made a sealed file in
   memory at its first use, checked to be of this very build, then run. A program that has it neither carried nor linked refuses what needs it, and says so: a
   group (Resolve), an open whose journal needs it (Engine), a Match (Ask).

   Here, below Store: what the delta needs, a field's document. Fulltext holds the rest (above Store). *)

exception Unavailable of string

let name = "cepheus_search"

(* what the plugin gives the core below Store *)
type low = { analyze : Lang.lang -> string list -> Postings.doc option }

let low : low option Atomic.t = Atomic.make None
let install l = Atomic.set low (Some l)

(* the seconds the plugin's load took, once a process (0. when it was linked in or never needed) *)
let load_seconds = ref 0.

let refusal e = "full-text search needs its plugin " ^ name ^ ", which did not load: " ^ e

(* the plugin loaded, once a process whatever domain or thread asks (Plugin.ensure); [Unavailable] says why not *)
let load () =
  match Plugin.ensure name with
  | Ok (), s -> load_seconds := s
  | Error Plugin.Not_carried, _ ->
    raise
      (Unavailable
         (refusal
            "this program does not carry it (the cepheus command does; an OCaml program links the library cepheus_search to have it from its start, or cepheus_plugins to carry it)"))
  | Error e, _ -> raise (Unavailable (refusal (Plugin.message e)))

let get () =
  match Atomic.get low with
  | Some l -> l
  | None -> (
    load ();
    match Atomic.get low with Some l -> l | None -> raise (Unavailable (refusal "it loaded but gave no analyzer")))

(* the plugin ready, or why not: for the code that refuses cleanly before it starts *)
let ready () = match get () with _ -> Ok () | exception Unavailable m -> Error m

(* the document of a field's values (Postings.doc): its terms, payloads and words; [None] for no value *)
let analyze lang values = (get ()).analyze lang values
