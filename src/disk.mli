(** The file system as the engine sees it. Every read and write of the engine goes through a [Disk.t], so that the
    same engine runs on the real disk and on {!Sim_disk}, a simulated disk that loses, tears and damages data on
    purpose. A file is durable only after [fsync]; a created, renamed or removed name is durable only after
    [sync_dir] of its directory. Every failure raises {!Io}. *)

type fd = int
(** An open file, a number given by the disk. *)

exception Io of string
(** A failed system call; the message names the call and the file. *)

exception Killed
(** The process dies here: raised by {!Sim_disk} alone (its [Crash]), never by a machine's disk. What handles any
    exception lets this one go. *)

type t = {
  exists : string -> bool;
  mkdir : string -> unit;
  readdir : string -> string list;  (** the names in a directory, sorted *)
  openf : string -> bool -> fd;  (** [openf path create]: read and write; [create] makes a missing file *)
  size : fd -> int;
  pread : fd -> int -> Bytes.t -> int -> int -> unit;  (** [pread fd off buf pos len]: exactly [len] bytes *)
  pwrite : fd -> int -> Bytes.t -> int -> int -> unit;  (** [pwrite fd off buf pos len] *)
  truncate : fd -> int -> unit;
  fsync : fd -> unit;
  close : fd -> unit;
  rename : string -> string -> unit;  (** atomic replacement of the target *)
  remove : string -> unit;
  sync_dir : string -> unit;  (** makes the names of a directory durable *)
  lock : string -> bool;
      (** an exclusive lock on a file, held until [unlock] or the process ends; refused if another process holds it,
          or this process under any path that names the same file (on the real disk: the same device and inode) *)
  unlock : string -> unit;  (** releases the lock taken under this path *)
  now : unit -> int;  (** the time in milliseconds since 1970; simulated on {!Sim_disk} *)
  parallel : bool;
      (** calls may come from several domains at once, each on its own files (the real disk); [false]: one call at a
          time, in an order a seed replays ({!Sim_disk}), so the engine makes them one after the other *)
}

val real : t
(** The machine's file system. Reads and writes go through [lseek] and [read] or [write]. *)

val close_when_gone : fd -> 'a -> unit
(** [close_when_gone fd v]: a descriptor of {!real} or {!read_only} closed once [v] is garbage (a run's pages), by the
    process's next call of those disks on any file, never by the finaliser itself: a finaliser runs at whatever
    allocation its thread is at, inside the disk's own lock too, which it could not take again. *)

val read_only : t
(** The machine's file system for a reader that changes nothing (cepheus verify): files opened read-only and never
    made; every call that would write raises {!Io}. *)

val read_all : t -> string -> Bytes.t
(** A whole file. *)

val write_beside : t -> string -> Bytes.t -> unit
(** The bytes a file is to hold written beside it, forced; an error leaves the file of before as it is. *)

val put_in_place : t -> string -> unit
(** The file written beside takes the file's place: rename over, fsync of the directory. *)

val write_file : t -> string -> Bytes.t -> unit
(** Writes a whole file durably and atomically: beside it, fsync, rename over, fsync of the directory. *)
