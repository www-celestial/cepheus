(* The EL reasoner's place in the core. Its code (the library cepheus_dl, in dl/) is a plugin, loaded at its first use:
   the first group, or `why`, of a view whose rules name the reasoner (its rule dl/el: no body, the head
   [owl:Thing dl/Reasoner "el"], Rules.is_reasoner). A program that never reasons maps none of its code. A program
   that links cepheus_dl itself (the reasoner's tests and benches) has it installed when it starts, and loads nothing.

   The plugin comes the one way every plugin of Cepheus comes (Plugin.ensure): inside the program that uses it (the
   cepheus command carries it: the library cepheus_plugins), made a sealed file in memory at its first use, checked to
   be of this very build (every interface and implementation it was compiled against, the program's own), then run.
   Nothing is installed beside the program, and no file is looked for. A program that does not carry it refuses a
   group that needs the reasoner, and says so. *)

let reasoner_prop = "dl/Reasoner"
let el = "el"

(* the reasoner's outputs, in the order of Dl.vocabulary *)
let outputs = [ "dl/SubClassOf"; "dl/DirectSubClassOf"; "dl/EquivalentClass"; "dl/Type"; "dl/DirectType" ]

(* two inputs beyond Owl's vocabulary, which a database may lack (the Cesia package's dl.Inputs): the reasoner reads
   no reflexive property and no self restriction without them *)
let self_inputs = [ ("owl/Reflexive", Value.Tbool, false, false); ("owl/HasSelf", Value.Tbool, false, false) ]

(* the properties the reasoner needs beside Owl's (Cepheus.Dl.vocabulary, the Cesia package's dl.Vocabulary), then
   self_inputs: name, type, many, unique *)
let vocabulary =
  let l n = n, Value.Tlink, true, false in
  [ (reasoner_prop, Value.Ttext, false, false) ] @ List.map l outputs @ self_inputs

(* the reasoner's rule, dl/el: no body, the head [owl:Thing dl/Reasoner "el"] *)
let rule ~thing ~reasoner =
  { Rules.name = "dl/el"; vars = 0; where = []; ranges = []; head = Give { e = Thing thing; p = reasoner; v = Val (Text el) } }

(* a group the reasoner refuses: past its caps, a write of its outputs, its plugin missing or refused *)
exception Refused of string

(* what the plugin gives the core *)
type impl = {
  tbox_change : Store.view -> Group.change array -> bool;  (* a group's changes touch the ontology's axioms *)
  after : v0:Store.view -> limit:int -> Store.view -> Group.change array -> Store.view * Group.change array;
  justification : Store.view -> int -> int -> int -> (int * int * int) list;
}

let impl : impl option Atomic.t = Atomic.make None
let install i = Atomic.set impl (Some i)

(* the properties the reasoner reads in a view: the owl/ vocabulary's, the object properties the axioms name, and
   an RDF load's own (El_view.inputs); a rule above the reasoner may give none of them. Set by the plugin, beside
   [impl] *)
let inputs_fn : (Store.view -> int list) Atomic.t = Atomic.make (fun _ -> [])
let install_inputs f = Atomic.set inputs_fn f

(* the seconds the plugin's load took, once a process (0. when it was linked in or not needed) *)
let load_seconds = ref 0.

let name = "cepheus_dl"

let refusal e = "the reasoner dl/el needs its plugin " ^ name ^ ", which did not load: " ^ e

(* the reasoner, its plugin loaded at the first call (once, whatever domain or thread asks: Plugin.ensure) *)
let get () =
  match Atomic.get impl with
  | Some i -> i
  | None -> (
    match Plugin.ensure name with
    | Ok (), s -> (
      load_seconds := s;
      match Atomic.get impl with Some i -> i | None -> raise (Refused (refusal "it loaded but gave no reasoner")))
    | Error Plugin.Not_carried, _ ->
      raise
        (Refused
           (refusal
              "this program does not carry it (the cepheus command does; an OCaml program links the library cepheus_plugins to carry it, or cepheus_dl and calls Cepheus_dl.El_view.install ())"))
    | Error e, _ -> raise (Refused (refusal (Plugin.message e))))

(* ---- is the reasoner on: in the core, so that a view without it never loads the plugin ---- *)

let rules_on : (int * bool) option Atomic.t = Atomic.make None

let enabled (v : Store.view) =
  let key = Schema.rules_key v.schema in
  match Atomic.get rules_on with
  | Some (k, b) when k = key -> b
  | _ ->
    let b =
      List.exists
        (fun (_, (name, text)) -> match Rules.of_text name text with Ok r -> Rules.is_reasoner v r | Error _ -> false)
        (Schema.rules v.schema)
    in
    Atomic.set rules_on (Some (key, b));
    b

let is_output (v : Store.view) p =
  p >= 0 && match Schema.find v.schema p with Some d -> List.mem d.name outputs | None -> false

(* the reasoner's inputs in a view, its plugin loaded *)
let inputs (v : Store.view) = ignore (get ()); (Atomic.get inputs_fn) v

(* the rules of a view's rule list above the reasoner (Rules.upper), each with the output it reads *)
let upper (v : Store.view) (rules : Rules.t list) =
  let a = Array.of_list rules in
  let reads = Rules.upper ~out:(is_output v) a in
  List.filter_map (fun (r, o) -> Option.map (fun o -> r, o) o) (List.combine rules (Array.to_list reads))
