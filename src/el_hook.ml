(* The EL reasoner's place in the core. Its code (the library cepheus_dl, in dl/) is a plugin, cepheus_dl.cmxs, loaded
   at its first use: the first group, or `why`, of a view whose rules name the reasoner (its rule dl/el: no body, the
   head [owl:Thing dl/Reasoner "el"], Rules.is_reasoner). A program that never reasons maps none of its code. A program
   that links cepheus_dl itself (the reasoner's tests and benches) has it installed when it starts, and loads nothing.

   The plugin has one place, found from the program's own file, its links followed: lib/cepheus/ in the folder above
   the program's folder. That is the layout of an install (PREFIX/bin/cepheus, PREFIX/lib/cepheus/cepheus_dl.cmxs) and
   of a build (_build/default/bin/main.exe, _build/default/lib/cepheus/cepheus_dl.cmxs). Never a path from the data,
   the working folder or the environment. Before it is mapped: a regular file, neither it nor its folder writable by
   everyone, owned by root, by the user the program runs as, or by the owner of the program's file; then Plugin.load
   checks it is of this very build (every interface and implementation it was compiled against, the program's own).
   Without it, a group that needs the reasoner is refused, and says where it looked and why. *)

let reasoner_prop = "dl/Reasoner"
let el = "el"

(* the reasoner's outputs, in the order of Dl.vocabulary *)
let outputs = [ "dl/SubClassOf"; "dl/DirectSubClassOf"; "dl/EquivalentClass"; "dl/Type"; "dl/DirectType" ]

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

(* the seconds the plugin's load took, once a process (0. when it was linked in or not needed) *)
let load_seconds = ref 0.

let file = "cepheus_dl.cmxs"

(* the plugin's place for a program's file (its links followed) *)
let place_of exe = Filename.concat (Filename.concat (Filename.concat (Filename.dirname (Filename.dirname exe)) "lib") "cepheus") file

let place () =
  let exe = Sys.executable_name in
  if Filename.is_relative exe then Error ("the program's own file is not known (" ^ exe ^ ")")
  else match Unix.realpath exe with exe -> Ok (exe, place_of exe) | exception Unix.Unix_error (e, _, _) -> Error (exe ^ ": " ^ Unix.error_message e)

(* the plugin's file, if the program may map it: its links followed, a regular file not writable by everyone, and no
   folder above it writable by everyone but with the sticky bit (as /tmp: no one may rename or remove what another
   made there); each owned by root, by the user the program runs as or by the owner of the program's file. On
   Windows none of this means anything: the CRCs alone check the plugin *)
let trusted ~exe path =
  if not Sys.unix then Ok path
  else
    match Unix.stat exe, Unix.realpath path with
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Error (path ^ ": missing")
    | exception Unix.Unix_error (e, _, a) -> Error (path ^ ": " ^ a ^ ": " ^ Unix.error_message e)
    | x, real ->
      let owner (s : Unix.stats) = s.st_uid = 0 || s.st_uid = Unix.geteuid () || s.st_uid = x.st_uid in
      let owned what (s : Unix.stats) =
        Printf.sprintf "%s is owned by the user %d: neither root, nor this program's user, nor the owner of %s" what s.st_uid exe
      in
      let rec folders d =
        match Unix.stat d with
        | exception Unix.Unix_error (e, _, _) -> Error (d ^ ": " ^ Unix.error_message e)
        | s when s.st_perm land 0o002 <> 0 && s.st_perm land 0o1000 = 0 ->
          Error (Printf.sprintf "%s is writable by everyone (mode %o): chmod o-w it" d s.st_perm)
        | s when not (owner s) -> Error (owned d s)
        | _ -> let p = Filename.dirname d in if p = d then Ok real else folders p
      in
      match Unix.stat real with
      | exception Unix.Unix_error (e, _, _) -> Error (real ^ ": " ^ Unix.error_message e)
      | f when f.st_kind <> Unix.S_REG -> Error (real ^ ": not a regular file")
      | f when f.st_perm land 0o002 <> 0 -> Error (Printf.sprintf "%s is writable by everyone (mode %o): chmod o-w it" real f.st_perm)
      | f when not (owner f) -> Error (owned real f)
      | _ -> folders (Filename.dirname real)

let m = Mutex.create ()

(* a plugin mapped but refused or failed: said again at each call, never mapped twice. A plugin missing or not
   trusted is looked for again at the next call (an install after the start is taken) *)
let failed : string option ref = ref None

let refusal e = "the reasoner dl/el needs its plugin " ^ file ^ ", which did not load: " ^ e

(* the reasoner, its plugin loaded at the first call (once, whatever domain or thread asks) *)
let get () =
  match Atomic.get impl with
  | Some i -> i
  | None ->
    Mutex.protect m (fun () ->
        match Atomic.get impl, !failed with
        | Some i, _ -> i
        | None, Some e -> raise (Refused e)
        | None, None -> (
          match place () with
          | Error e -> raise (Refused (refusal e))
          | Ok (exe, path) -> (
            match trusted ~exe path with
            | Error e -> raise (Refused (refusal e))
            | Ok path -> (
              let t0 = Unix.gettimeofday () in
              let r = Plugin.load path in
              load_seconds := Unix.gettimeofday () -. t0;
              match r, Atomic.get impl with
              | Ok (), Some i -> i
              | Ok (), None -> failed := Some (refusal (path ^ ": it loaded but gave no reasoner")); raise (Refused (Option.get !failed))
              | Error e, _ ->
                let e =
                  match e with
                  | Plugin.Other_build e -> e ^ ": it is not of this build of Cepheus; install the " ^ file ^ " built with this program"
                  | Plugin.Failed e -> e
                  | Plugin.Not_carried -> Plugin.message Plugin.Not_carried
                in
                failed := Some (refusal (path ^ ": " ^ e));
                raise (Refused (Option.get !failed))))))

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
