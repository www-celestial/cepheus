(** The file vault: the bytes of files cut into content-defined chunks ({!Chunker}, FastCDC), each named by its
    BLAKE2b-256 keyed by its domain and stored once there, compressed (LZ4 warm, Zstandard cold), sealed by AEGIS-256
    under the domain's key, in packs that are only appended to; a file is a tree of nodes over its chunks, named by
    its root. Every read checks what it gives. The whole design, the formats and the guarantees (G22 to G24):
    [docs/book/vault.md]. *)

type t

type error =
  | Missing of string  (** a chunk or node that the vault does not hold *)
  | Damaged of string  (** a record that does not check *)
  | Erased of int  (** a domain whose key was erased *)
  | Io of string
  | Invalid of string
  | Busy of string

val message : error -> string

val open_ : ?cache:int -> Cepheus.Disk.t -> string -> master:string -> (t, error) result
(** [open_ disk dir ~master]: the vault in [dir], made if missing (0700), its domains' keys opened by [master] (32
    bytes, kept apart from the data). [cache]: the bytes of decoded nodes (a third) and chunks kept (96 MiB in all,
    by CLOCK): a chunk read again is served from memory, checked when it was read. One process at a time
    ({!Busy}). *)

val close : t -> unit

(** {1 Writing a file} *)

type writer

val writer : ?made:(unit -> int) -> t -> domain:int -> cold:bool -> (writer, error) result
(** A file of a domain (>= 0: the thing whose key seals it); the domain's key is made at its first file, dated by
    [made] (the group the database is at, asked when the key is made; without it, no date); {!Erased} for an erased
    one. [cold]: Zstandard, for a file read seldom. *)

val feed : writer -> Bytes.t -> int -> int -> (unit, error) result
(** [feed w b off len]: the next bytes of the file, in pieces of any size. *)

val finish : writer -> (string * int, error) result
(** The file's root (32 bytes) and size, once every record it needs is forced to the disk (G22). *)

(** {1 Reading} *)

val size : t -> string -> (int, error) result

val load : t -> string -> from:int -> len:int -> (Bytes.t -> int -> int -> unit) -> (unit, error) result
(** [load t root ~from ~len f]: the bytes [from, from + len) in order, in pieces [f b off n] valid during the call
    and never to be changed (they may be the cache's); only the chunks under the range are read, each checked before
    a byte of it is given (G23). *)

(** {1 Erasing} *)

val erase : t -> int -> (unit, error) result
(** The domain's key destroyed: its files are unreadable wherever their records went (G24); the domain is never made
    again. *)

val mark_domain : int
(** No thing's number: the domain of the marks in the keys' file, which a binary from before marks counts among the
    erased ones; {!erase} does nothing for it. *)

(** {1 The dates of keys}

    A key carries the group its database was at when it was made: an erasure of a later group finds a key that existed
    when it was applied, one of that group or an earlier one a key made after it. Keys made before dates have none; a
    date below 0 or past the newest group possible is none either (the byte that says a key is dated is not
    authenticated). *)

type key =
  | No_key  (** no key: no file yet, or erased *)
  | Undated  (** a key of a binary from before dates *)
  | Made of int  (** made when the database was at this group *)

val key : t -> int -> key

val undated : ?newest:int -> Cepheus.Disk.t -> string -> bool
(** [undated disk dir]: the keys' file of the vault in [dir], not open, may hold a key without a date, or dated past
    [newest]. Without the master key, and without reading the whole file: marks say that all the keys before them have
    dates, one every 1024 keys. The first time after a binary from before dates or marks wrote, all of it is read. *)

val date : ?newest:int -> ?keep:(int -> bool) -> t -> made:int -> (unit, error) result
(** Every key without a date takes [made], one dated past [newest] too (a copy of a database that went further), but
    those of the domains [keep], left without a date. The file is written again, whole, if any changes; if that fails,
    the dates hold in memory, the vault goes on, and {!save} tries again. *)

val unsaved : t -> bool
(** The dates given by {!date} are not on the disk yet. *)

val save : t -> (unit, error) result

val entry_domain : string -> int
(** The domain of an entry ([key_entries], [entry]). *)

val entry_undated : ?newest:int -> string -> bool
(** An entry that holds a key without a date, or dated past [newest]. *)

(** {1 Copies: what replication needs} *)

val names : t -> string list
(** Every record's name. *)

val raw : t -> string -> (Bytes.t, error) result
(** A record as it is on the disk (sealed), checked by its CRCs. *)

val add_raw : t -> Bytes.t -> (unit, error) result
(** A record of another copy appended as it is, once it checks; nothing if this vault holds it. *)

val sync : t -> (unit, error) result
(** What [add_raw] appended, forced. *)

val tree : t -> string -> (string list, error) result
(** [tree t root]: the names of every record of the file of [root], its nodes (the root first, each before its
    children) and its chunks: what [raw] gives a copy (a Raft cluster's follower). *)

val domain_entry : t -> int -> string option
(** The entry of the key of domain [d], sealed by the master key, if the vault holds it: what [take_keys] takes. *)

val key_entries : t -> string list
(** The domains' keys sealed by the master key, and the domains erased. *)

val take_keys : ?made:int -> ?newest:int -> t -> string list -> (unit, error) result
(** Another copy's entries: the keys this vault lacks (sealed by the same master key), the erasures. A key keeps its
    date; one without, or dated past [newest], takes [made]. *)

val entry : t -> int -> string option
(** The entry of domain [d] for another copy's [take_keys]: its key sealed by the master key, or its erasure; None
    for a domain this vault never had. *)

val erased : t -> int list
(** The domains erased, in order. *)

val copy_file :
  ?made:int -> ?newest:int -> t -> string -> fetch:(string list -> (Bytes.t -> unit) -> (unit, error) result) -> key:(int -> (string, error) result) ->
  (int, error) result
(** [copy_file t root ~fetch ~key]: the file of [root] made whole here from another copy (a replica's pull): its tree
    walked from the root, depth first; the records this vault lacks asked by [fetch names give] (each node's missing
    children at once), which gives them, in the order asked, to [give]; each taken only once it checks whole as a read
    checks it (CRCs, kind, name, the tag under its domain's key) and its name is the keyed hash of its bytes. The
    domain's key, when this vault lacks it, is [key domain]'s entry (sealed by the same master key, or an erasure).
    Forced before it returns: the records copied. Errors of [fetch] and [key] come back as they are; their
    exceptions pass through. *)

(** {1 Checks} *)

type check = { vpacks : int; vbytes : int; vrecords : int; vdamages : string list; vnotes : string list }

val check : ?live:bool -> Cepheus.Disk.t -> string -> check
(** [check disk dir]: the vault's files checked by their CRCs, without its keys (cepheus verify): the keys' file, every
    record of every pack (headers walked up to the length its index covers, every record the index names checked
    whole), the packs without an index up to their torn end. [live]: a process writes it meanwhile. Changes nothing. *)

(** {1 Roots in facts} *)

val hex : string -> string
val of_hex : string -> string option

(** {1 Settings, counts, and internals for the tests} *)

val workers : int ref
(** The domains that name and seal a put's chunks beside its thread (up to 3; 0: one after the other). *)

val pack_limit : int ref
(** A pack is closed when its next record would pass this (64 MiB). *)

val zstd_level : int ref
(** The cold codec's level (9). *)

val fanout : int
(** A node's children, at most (1,024). *)

val records : t -> int
val written : t -> int
val stored : t -> int
val reused : t -> int

exception Fail of error

type node = { level : int; names : string; ends : int array }

val parse_node : string -> Bytes.t -> node
(** A node's plain text, checked whole; raises [Fail (Damaged _)]. *)

val decode : t -> Bytes.t -> int -> int -> kind:int -> name:string -> int * Bytes.t
(** [decode t r o n ~kind ~name]: the domain and the raw bytes of the record at [o] (with [n] bytes from there),
    checked whole; raises [Fail _]. *)
