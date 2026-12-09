(** A disk held in memory: the files of a memory database (a server's [[database]] with [memory = true]). The real
    disk's calls, under one lock, from any domain; [fsync] and [sync_dir] do nothing, and everything is gone with the
    process. The engine runs on it unchanged. *)

type t

val create : unit -> t
(** An empty disk: only its roots, ["/"] and ["."], exist. *)

val with_dir : string -> t
(** An empty disk where the folder and its parents exist. *)

val disk : t -> Disk.t
(** The [Disk.t] the engine uses. *)

val bytes : t -> int
(** The bytes its files hold. *)
