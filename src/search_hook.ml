(* Full-text search's place in the core. Its code (the library cepheus_search, in search/: the analyzer and its Unicode
   tables, the stemmers, the entries' coding, the index's reading and its build at a merge, the queries, the
   highlights) is a plugin, loaded at its first use: the first group that writes a searchable property, the first merge
   of one, the first Match, the first snippet. A program that never searches maps none of its code (about 4,200 frame
   descriptors, which every start-up would relocate and hash: past 65,536 the runtime's table doubles). A program that
   links cepheus_search itself (its tests and benches, an OCaml program that searches) has it installed when it
   starts, and loads nothing.

   The plugin comes the way a plugin of Cepheus comes (Plugin.ensure): inside the program that uses it (the cepheus
   command carries it: the library cepheus_plugins), or beside Cesia's engine, which carries its digest
   (Plugin.beside: Cesia fingerprints the engine's every byte at each program's first call), made a sealed file in
   memory at its first use, checked to be of this very build, then run. A program that has it neither carried nor linked refuses what needs it, and says so: a
   group (Resolve), an open whose journal needs it (Engine), a Match (Ask).

   Here, below Store: the shapes of the delta's search entries, which the core's views hold, and the plugin's functions
   that make them (a field's document, the delta's entries changed by it). The code that codes, reads and merges the
   entries (the plugin's Postings, Sread, Sbuild) is the plugin's alone. Fulltext holds the rest (above Store). *)

exception Unavailable of string

let name = "cepheus_search"

(* ---- the shapes (the plugin's Postings says what they hold) ---- *)

(* a document: a thing's field analysed *)
type doc = {
  dl : int;  (* the indexed words *)
  terms : string array;  (* sorted by bytes, "" (the norm) first *)
  pays : string array;  (* each term's payload *)
}

module SMap = Map.Make (String)
module IMap = Map.Make (Int)

(* an entry of the delta: the payload in the view and in the runs, "" when absent there; never both equal *)
type ent = { vp : string; rp : string }

type dterm = {
  na : int;  (* entries with a payload in the view *)
  nt : int;  (* entries with a payload in the runs *)
  fe : ent IMap.t;  (* by thing *)
}

(* the delta's entries of a searchable property *)
type dprop = {
  lang : Lang.lang;
  terms : dterm SMap.t;
  docs : (doc option * doc option) IMap.t;  (* by thing whose field changed: its document in the runs, in the view *)
  nent : int;  (* the entries of [terms]: what the delta's size counts *)
  ndocs : int;  (* documents in the view minus documents in the runs, of the things of [docs] *)
  nsum : int;  (* the same for the sum of their dl *)
}

let dprop lang = { lang; terms = SMap.empty; docs = IMap.empty; nent = 0; ndocs = 0; nsum = 0 }

(* what the plugin gives the core below Store: a field's document, and the delta's entries of a property after thing
   e's field became a document (Postings.update: its runs' document asked once, the entries changed counted) *)
type low = {
  analyze : Lang.lang -> string list -> doc option;
  update : dprop -> int -> rdoc:(unit -> doc option) -> doc option -> dprop * int;
}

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

(* the document of a field's values: its terms, payloads and words; [None] for no value *)
let analyze lang values = (get ()).analyze lang values

let update pd e ~rdoc vdoc = (get ()).update pd e ~rdoc vdoc
