(* The file vault: the bytes of files, cut into content-defined chunks (Chunker, FastCDC), each named by its keyed
   BLAKE2b-256 and stored once in its key domain, compressed (LZ4 warm, Zstandard cold) and sealed (AEGIS-256), in
   packs that are only appended to. A file is a tree of nodes over its chunks (its root names it); the facts that
   describe it (name, size, type, owner, root) live in the database, written after the vault made its bytes durable.

   On disk, in DIR/vault (0700), all through a Disk.t (the simulated disk of the tests too):
     lock             held while the vault is open (one process)
     keys             the key of each domain sealed by the master key, and the domains erased (a log)
     packs/N.pack     records, appended; a pack is closed at 64 MiB
     packs/N.idx      the index of a closed pack: written once its pack is forced, so that an open reads the indexes
                      and not the packs

   A record (64 bytes of header, then the sealed payload):
     0  u32  CRC-32C of bytes 4-63          16 u32  raw length                 32  the name (32 bytes)
     4  u8   format (1)                     20 u32  sealed length (payload)
     5  u8   kind: 1 chunk, 2 node          24 u32  CRC-32C of the payload
     6  u8   codec: 0 none, 1 LZ4, 2 Zstd   28 u32  0
     7  u8   0
     8  u64  the key domain
   The payload is AEGIS-256 under the domain's encryption key, its nonce the name, the header's bytes 4-19 and the
   name authenticated with it, of: the CRC-32C of the raw bytes (u32), then the codec's output. Deterministic: a chunk
   is sealed into the same bytes wherever it is sealed (a synthetic nonce, as SIV: Rogaway and Shrimpton, EUROCRYPT
   2006), so a copy can be checked byte for byte. The name is keyed: without the domain's key it says nothing of the
   bytes, and two domains never share a chunk (deduplication inside a domain only: the design's choice 19).

   A read checks the tag (every byte, by libsodium, in constant time), decodes, and checks the raw bytes' CRC-32C:
   a byte changed on the disk, a record moved, or a codec that went wrong is an error, never a byte served. *)

open Cepheus

type error =
  | Missing of string  (** a chunk or node that the vault does not hold *)
  | Damaged of string  (** a record that does not check *)
  | Erased of int  (** a domain whose key was erased *)
  | Io of string
  | Invalid of string
  | Busy of string

exception Fail of error

let message = function
  | Missing m | Damaged m | Io m | Invalid m | Busy m -> m
  | Erased d -> Printf.sprintf "the files of domain %d were erased (its key is destroyed)" d

let fail e = raise (Fail e)
let failf k fmt = Printf.ksprintf (fun m -> fail (k m)) fmt

(* ---- layout ---- *)

let header = 64
let format = 1
let k_chunk = 1
let k_node = 2
let c_none = 0
let c_lz4 = 1
let c_zstd = 2

(* a node lists at most [fanout] children, each a name and a varint size: under 43 KB *)
let fanout = 1024
let max_node = 1 + 9 + (fanout * (32 + 9))
let max_raw = max Chunker.max_size max_node

(* the plain text of a payload: the raw bytes' CRC, then the codec's output (never larger than raw: else raw) *)
let max_plain = 4 + max_raw
let max_record = header + max_plain + Native.tag_bytes

let pack_magic = "CPHVPACK"
let idx_magic = "CPHVIDX1"
let keys_magic = "CPHVKEYS"
let file_header = 16
(* a pack is closed when its next record would pass 64 MiB (smaller in the tests) *)
let pack_limit = ref (64 lsl 20)

(* the cold codec's level: Zstandard 9 (measured in docs/book/vault.md) *)
let zstd_level = ref 9

let u32 b o = Int32.to_int (Bytes.get_int32_le b o) land 0xFFFF_FFFF
let set_u32 b o v = Bytes.set_int32_le b o (Int32.of_int v)

(* a location in the index: the pack, the offset, the record's length *)
let loc pack off len = (pack lsl 45) lor (off lsl 19) lor len
let loc_pack l = l lsr 45
let loc_off l = (l lsr 19) land ((1 lsl 26) - 1)
let loc_len l = l land ((1 lsl 19) - 1)

let hex s = String.concat "" (List.init (String.length s) (fun i -> Printf.sprintf "%02x" (Char.code s.[i])))
let short name = String.sub (hex name) 0 16

let of_hex s =
  let v c = match c with '0' .. '9' -> Char.code c - 48 | 'a' .. 'f' -> Char.code c - 87 | _ -> -1 in
  if String.length s <> 64 then None
  else
    let b = Bytes.create 32 in
    let ok = ref true in
    for i = 0 to 31 do
      let h = v s.[2 * i] and l = v s.[(2 * i) + 1] in
      if h < 0 || l < 0 then ok := false else Bytes.set b i (Char.chr ((h lsl 4) lor l))
    done;
    if !ok then Some (Bytes.to_string b) else None

(* ---- the vault ---- *)

type keys = { kname : string; knode : string; kenc : string }

type pack_reader = { rm : Mutex.t; mutable rfd : Disk.fd option }

(* the pack being written: [synced] its bytes forced, [named] its name forced in packs/; [users] the threads forcing it
   outside the writers' lock, which keep its descriptor open: a pack closed meanwhile ([retired]) is closed by the last *)
type active = {
  num : int;
  fd : Disk.fd;
  mutable size : int;
  entries : Buffer.t;
  mutable count : int;
  mutable synced : int;
  mutable named : bool;
  mutable users : int;
  mutable retired : bool;
}

type node = { level : int; names : string; ends : int array }

type t = {
  disk : Disk.t;
  dir : string;
  packs : string;
  master : string;
  wm : Mutex.t;  (* appends, sealing a pack, the keys' file *)
  sm : Mutex.t;  (* held by the one thread forcing the pack being written, outside wm (group commit) *)
  im : Mutex.t;  (* the tables below, held for a lookup or a store *)
  index : (string, int) Hashtbl.t;
  keys : (int, keys) Hashtbl.t;
  sealed_keys : (int, string) Hashtbl.t;  (* each domain's entry of the keys' file, as written *)
  erased : (int, unit) Hashtbl.t;
  mutable keys_fd : Disk.fd;
  mutable keys_size : int;
  mutable undated : int;  (* at least the keys without a date (0: there is none) *)
  mutable newest : int;  (* no date is past it *)
  mutable since : int;  (* the entries of the keys' file after its last mark (key_mark) *)
  mutable unsaved : bool;  (* the keys' dates are not all in its file yet: its rewriting failed *)
  mutable active : active option;
  mutable next_pack : int;
  mutable failed : string option;
  readers : (int, pack_reader) Hashtbl.t;
  (* decoded nodes and chunks (raw bytes), with their domain: read again without the disk, the tag or the codec *)
  nodes : (int * node) Clock.t;
  chunks : (int * Bytes.t) Clock.t;
  dctxs : Native.dctx list Atomic.t;
  mutable closed : bool;
  (* counts, for the measures and the status *)
  written : int Atomic.t;  (* records appended *)
  stored : int Atomic.t;  (* their bytes *)
  reused : int Atomic.t;  (* chunks found stored already *)
}

let lock_ m f = Mutex.protect m f
let pack_path t n = Filename.concat t.packs (Printf.sprintf "%08d.pack" n)
let idx_path t n = Filename.concat t.packs (Printf.sprintf "%08d.idx" n)

(* ---- keys ---- *)

let derive k = { kname = Native.derive k 1; kenc = Native.derive k 2; knode = Native.derive k 3 }

(* a keys' entry: u32 CRC of bytes 4-111, u8 op (1 a key, 2 erased), u8 dated (0 or 1), 2 zero bytes, u64 domain, a
   nonce of 32, the key sealed by the master key (64: the key and its tag), the op and domain authenticated.
   A dated key's nonce starts with the u64 group the database was at when the key was made, 24 random bytes after it:
   authenticated as the whole nonce is, and carried by the entry wherever it is copied. A binary from before dates read
   and copy such an entry as any other. An erasure of group g destroys a key dated before g, never one dated g or
   later: the key was made after it (Files.erase_keys). *)
let key_entry = 112

let entry_ad op d = let b = Bytes.create 9 in Bytes.set_uint8 b 0 op; Bytes.set_int64_le b 1 (Int64.of_int d); Bytes.to_string b

let make_entry ?made master op d key =
  let b = Bytes.make key_entry '\000' in
  Bytes.set_uint8 b 4 op;
  Bytes.set_int64_le b 8 (Int64.of_int d);
  if op = 1 then begin
    let nonce = Bytes.of_string (Native.random 32) in
    Option.iter (fun g -> Bytes.set_uint8 b 5 1; Bytes.set_int64_le nonce 0 (Int64.of_int g)) made;
    Bytes.blit nonce 0 b 16 32;
    let nonce = Bytes.to_string nonce in
    Native.seal ~key:master ~nonce ~ad:(entry_ad op d) (Bytes.of_string key) 0 32 b 48
  end;
  set_u32 b 0 (Crc32c.bytes b 4 (key_entry - 4));
  Bytes.to_string b

let entry_domain e = Int64.to_int (String.get_int64_le e 8)

(* the group a key's entry is dated by. The dated byte is not authenticated: put by a fault on an entry without a date,
   it would make one of its random nonce; no group is below 0, nor past [newest] *)
let entry_made ?(newest = max_int) e =
  if String.get_uint8 e 4 = 1 && String.get_uint8 e 5 = 1 then
    let g = Int64.to_int (String.get_int64_le e 16) in
    if g >= 0 && g <= newest then Some g else None
  else None

let entry_undated ?newest e = String.get_uint8 e 4 = 1 && entry_made ?newest e = None

(* A mark: every key before it in the file has a date, [newest] at the latest, so that a start knows it from the end of
   the file, not from all of it ([undated]). It is an erased entry of a domain no thing has, its place and what it says
   in the bytes such an entry leaves at zero: a binary from before marks reads one more erased domain; one that writes
   the file again writes the entry without them, and the mark is none; one that appends keys without dates appends them
   after it. One every [mark_every] keys, in a file that has as many. *)
let mark_domain = max_int
let mark_magic = "CPHDATED"
let mark_every = 1024

let make_mark at newest =
  let b = Bytes.make key_entry '\000' in
  Bytes.set_uint8 b 4 2;
  Bytes.set_int64_le b 8 (Int64.of_int mark_domain);
  Bytes.blit_string mark_magic 0 b 16 8;
  Bytes.set_int64_le b 24 (Int64.of_int at);
  Bytes.set_int64_le b 32 (Int64.of_int newest);
  set_u32 b 0 (Crc32c.bytes b 4 (key_entry - 4));
  b

(* the entry at [o] of [b], at [at] in the file, is a mark: the newest date before it *)
let mark_at b o at =
  if Bytes.get_uint8 b (o + 4) = 2 && Bytes.get_int64_le b (o + 8) = Int64.of_int mark_domain && Bytes.sub_string b (o + 16) 8 = mark_magic
     && Bytes.get_int64_le b (o + 24) = Int64.of_int at
  then Some (Int64.to_int (Bytes.get_int64_le b (o + 32)))
  else None

let keys_file_header () =
  let b = Bytes.make file_header '\000' in
  Bytes.blit_string keys_magic 0 b 0 8;
  set_u32 b 8 format;
  set_u32 b 12 (Crc32c.bytes b 0 12);
  b

let check_file_header b magic =
  Bytes.length b >= file_header && Bytes.sub_string b 0 8 = magic && u32 b 8 = format && u32 b 12 = Crc32c.bytes b 0 12

(* a key's entry counted by its date *)
let count t e = match entry_made e with Some g -> if g > t.newest then t.newest <- g | None -> t.undated <- t.undated + 1

(* the keys' file: entries until the first that does not check; one that does not check followed by one that does is
   damage (refused: the domains after it would lose their files), a bad last one a torn tail (cut) *)
let load_keys t =
  let path = Filename.concat t.dir "keys" in
  if not (t.disk.exists path) then begin
    (* made whole or not at all (written beside, then renamed) *)
    Disk.write_file t.disk path (keys_file_header ());
    file_header
  end
  else
  let b = Disk.read_all t.disk path in
  let n = Bytes.length b in
  if not (check_file_header b keys_magic) then failf (fun m -> Damaged m) "%s: its header does not check" path
  else begin
    let good o = o + key_entry <= n && u32 b o = Crc32c.bytes b (o + 4) (key_entry - 4) in
    let rec go o =
      if o + key_entry > n then o
      else if good o then begin
        let op = Bytes.get_uint8 b (o + 4) and d = Int64.to_int (Bytes.get_int64_le b (o + 8)) in
        (match op with
         | 1 ->
           let key = Bytes.create 32 in
           if not (Native.open_ ~key:t.master ~nonce:(Bytes.sub_string b (o + 16) 32) ~ad:(entry_ad 1 d) b (o + 48) 64 key 0) then
             failf (fun m -> Invalid m) "%s: the master key does not open the key of domain %d (another vault's key?)" path d;
           Hashtbl.replace t.keys d (derive (Bytes.to_string key));
           let e = Bytes.sub_string b o key_entry in
           count t e;
           Hashtbl.replace t.sealed_keys d e
         | 2 when d = mark_domain -> if mark_at b o o <> None then t.since <- -1
         | 2 -> Hashtbl.remove t.keys d; Hashtbl.remove t.sealed_keys d; Hashtbl.replace t.erased d ()
         | _ -> failf (fun m -> Damaged m) "%s: an entry of an unknown kind at %d" path o);
        t.since <- t.since + 1;
        go (o + key_entry)
      end
      else begin
        let rec later p = p + key_entry <= n && (good p || later (p + key_entry)) in
        if later (o + key_entry) then failf (fun m -> Damaged m) "%s: the entry at %d does not check, and later ones do" path o;
        o
      end
    in
    let stop = go file_header in
    if stop < n then begin
      let fd = t.disk.openf path false in
      Fun.protect ~finally:(fun () -> t.disk.close fd) (fun () -> t.disk.truncate fd stop; t.disk.fsync fd)
    end;
    stop
  end

(* a key's entry at the end of the file, forced; then, when its turn comes, a mark: apart, since a power loss may keep a
   later write and lose an earlier one, which would be damage. Under wm *)
let append_entry t e =
  t.disk.pwrite t.keys_fd t.keys_size (Bytes.of_string e) 0 key_entry;
  t.disk.fsync t.keys_fd;
  t.keys_size <- t.keys_size + key_entry;
  t.since <- t.since + 1;
  count t e;
  if t.since >= mark_every && t.undated = 0 && not t.unsaved then
    (* one that cannot be written is written after a next key, at the same place *)
    try
      t.disk.pwrite t.keys_fd t.keys_size (make_mark t.keys_size t.newest) 0 key_entry;
      t.disk.fsync t.keys_fd;
      t.keys_size <- t.keys_size + key_entry;
      t.since <- 0
    with Disk.Io _ -> ()

(* the keys of a domain, made (and forced to the disk before any record uses them) at its first file, dated by [made],
   asked at that moment; under wm *)
let domain_keys ?made t d =
  match lock_ t.im (fun () -> Hashtbl.find_opt t.keys d) with
  | Some k -> k
  | None ->
    if lock_ t.im (fun () -> Hashtbl.mem t.erased d) then fail (Erased d);
    let key = Native.random 32 in
    let e = make_entry ?made:(Option.map (fun f -> f ()) made) t.master 1 d key in
    append_entry t e;
    let k = derive key in
    lock_ t.im (fun () -> Hashtbl.replace t.keys d k; Hashtbl.replace t.sealed_keys d e);
    k

let read_keys t d =
  match lock_ t.im (fun () -> Hashtbl.find_opt t.keys d, Hashtbl.mem t.erased d) with
  | Some k, _ -> k
  | None, true -> fail (Erased d)
  | None, false -> failf (fun m -> Damaged m) "a record of domain %d, whose key the vault does not hold" d

(* ---- records ---- *)

let ad_of (r : Bytes.t) o = Bytes.sub_string r (o + 4) 16 ^ Bytes.sub_string r (o + 32) 32

(* the record of [len] raw bytes of [src] at [off] into [r] (max_record bytes): its length. [plain] is scratch of
   max_plain bytes. *)
let encode ~kind ~codec ~domain ~(k : keys) ~name ~plain ~r ~cctx (src : Bytes.t) off len =
  set_u32 plain 0 (Crc32c.bytes src off len);
  let room = len - (len / 32) in
  let c, plen =
    let z =
      if codec = c_lz4 then Native.lz4_compress src off len plain 4 room
      else if codec = c_zstd then Native.zstd_compress (Option.get cctx) src off len plain 4 room
      else 0
    in
    if z > 0 then codec, 4 + z
    else begin
      Bytes.blit src off plain 4 len;
      c_none, 4 + len
    end
  in
  let sealed = plen + Native.tag_bytes in
  Bytes.fill r 0 header '\000';
  Bytes.set_uint8 r 4 format;
  Bytes.set_uint8 r 5 kind;
  Bytes.set_uint8 r 6 c;
  Bytes.set_int64_le r 8 (Int64.of_int domain);
  set_u32 r 16 len;
  set_u32 r 20 sealed;
  Bytes.blit_string name 0 r 32 32;
  Native.seal ~key:k.kenc ~nonce:name ~ad:(ad_of r 0) plain 0 plen r header;
  set_u32 r 24 (Crc32c.bytes r header sealed);
  set_u32 r 0 (Crc32c.bytes r 4 (header - 4));
  header + sealed

(* the header at [o] of [r] (the [n] bytes from it there) checks, and its lengths are in bounds: its record's length *)
let header_ok (r : Bytes.t) o n =
  n >= header
  && u32 r o = Crc32c.bytes r (o + 4) (header - 4)
  && Bytes.get_uint8 r (o + 4) = format
  && (let kind = Bytes.get_uint8 r (o + 5) and c = Bytes.get_uint8 r (o + 6) in
      (kind = k_chunk || kind = k_node) && c <= c_zstd)
  && u32 r (o + 16) <= max_raw
  && u32 r (o + 20) >= 4 + Native.tag_bytes
  && u32 r (o + 20) <= max_plain + Native.tag_bytes
  && header + u32 r (o + 20) <= n

let record_len r o = header + u32 r (o + 20)
let payload_ok (r : Bytes.t) o = u32 r (o + 24) = Crc32c.bytes r (o + header) (u32 r (o + 20))

let dctx t =
  let rec take () =
    match Atomic.get t.dctxs with
    | [] -> Native.dctx ()
    | d :: rest as l -> if Atomic.compare_and_set t.dctxs l rest then d else take ()
  in
  take ()

let give t d =
  let rec go () = let l = Atomic.get t.dctxs in if not (Atomic.compare_and_set t.dctxs l (d :: l)) then go () in
  go ()

(* the raw bytes of the record at [o] of [r] (checked: header, name, tag, length, CRC of the raw bytes): a fresh
   buffer of its raw length *)
let decode t (r : Bytes.t) o n ~kind ~name =
  if not (header_ok r o n) then failf (fun m -> Damaged m) "record %s: its header does not check" (short name);
  if Bytes.get_uint8 r (o + 5) <> kind || not (Bytes.sub_string r (o + 32) 32 = name) then
    failf (fun m -> Damaged m) "record %s: the record found there is another one" (short name);
  let domain = Int64.to_int (Bytes.get_int64_le r (o + 8)) and raw = u32 r (o + 16) and sealed = u32 r (o + 20) in
  let k = read_keys t domain in
  let plen = sealed - Native.tag_bytes in
  let plain = Bytes.create plen in
  if not (Native.open_ ~key:k.kenc ~nonce:name ~ad:(ad_of r o) r (o + header) sealed plain 0) then
    failf (fun m -> Damaged m) "record %s: its tag does not check (the bytes changed on the disk)" (short name);
  let out =
    match Bytes.get_uint8 r (o + 6) with
    | 0 -> if plen - 4 <> raw then failf (fun m -> Damaged m) "record %s: a raw length that does not match" (short name); Bytes.sub plain 4 raw
    | c ->
      let out = Bytes.create raw in
      let ok =
        if c = c_lz4 then Native.lz4_decompress plain 4 (plen - 4) out 0 raw
        else begin
          let d = dctx t in
          Fun.protect ~finally:(fun () -> give t d) (fun () -> Native.zstd_decompress d plain 4 (plen - 4) out 0 raw)
        end
      in
      if not ok then failf (fun m -> Damaged m) "record %s: its block does not decode" (short name);
      out
  in
  if Crc32c.bytes out 0 raw <> u32 plain 0 then failf (fun m -> Damaged m) "record %s: its bytes do not match their CRC" (short name);
  domain, out

(* ---- packs ---- *)

let reader t num =
  lock_ t.im (fun () ->
      match Hashtbl.find_opt t.readers num with
      | Some r -> r
      | None -> let r = { rm = Mutex.create (); rfd = None } in Hashtbl.replace t.readers num r; r)

(* at most this many packs open for reading: past it, those not being read are closed *)
let max_open = 64

let read_at t num off (b : Bytes.t) len =
  let r = reader t num in
  lock_ r.rm (fun () ->
      let fd =
        match r.rfd with
        | Some fd -> fd
        | None ->
          let opened = lock_ t.im (fun () -> Hashtbl.fold (fun _ x n -> if x.rfd <> None then n + 1 else n) t.readers 0) in
          if opened >= max_open then
            Hashtbl.iter
              (fun _ x ->
                if x != r && Mutex.try_lock x.rm then begin
                  (match x.rfd with Some f -> t.disk.close f; x.rfd <- None | None -> ());
                  Mutex.unlock x.rm
                end)
              (lock_ t.im (fun () -> Hashtbl.copy t.readers));
          let fd = t.disk.openf (pack_path t num) false in
          r.rfd <- Some fd;
          fd
      in
      t.disk.pread fd off b 0 len)

let read_record t l =
  let len = loc_len l in
  let b = Bytes.create len in
  read_at t (loc_pack l) (loc_off l) b len;
  b

let idx_entry = 40

(* the index of a pack, once its pack is forced: header (magic, format, the pack's checked length, the count), then
   name, offset and length a record, then the CRC of everything before *)
let write_idx t num len (entries : Buffer.t) count =
  let b = Buffer.create (24 + Buffer.length entries) in
  Buffer.add_string b idx_magic;
  let h = Bytes.create 12 in
  set_u32 h 0 format;
  set_u32 h 4 len;
  set_u32 h 8 count;
  Buffer.add_bytes b h;
  Buffer.add_buffer b entries;
  let body = Buffer.to_bytes b in
  let out = Bytes.create (Bytes.length body + 4) in
  Bytes.blit body 0 out 0 (Bytes.length body);
  set_u32 out (Bytes.length body) (Crc32c.bytes body 0 (Bytes.length body));
  Disk.write_file t.disk (idx_path t num) out

let add_entry (entries : Buffer.t) name off len =
  Buffer.add_string entries name;
  let b = Bytes.create 8 in
  set_u32 b 0 off;
  set_u32 b 4 len;
  Buffer.add_bytes entries b

let load_idx t num =
  let p = idx_path t num in
  if not (t.disk.exists p) then false
  else
    let b = Disk.read_all t.disk p in
    let n = Bytes.length b in
    n >= 24
    && Bytes.sub_string b 0 8 = idx_magic
    && u32 b (n - 4) = Crc32c.bytes b 0 (n - 4)
    && u32 b 8 = format
    && (let count = u32 b 16 in
        20 + (count * idx_entry) + 4 = n
        && (let fits i = let o = 20 + (i * idx_entry) in u32 b (o + 32) < 1 lsl 26 && u32 b (o + 36) <= max_record in
            let rec all i = i >= count || (fits i && all (i + 1)) in
            all 0)
        && begin
          for i = 0 to count - 1 do
            let o = 20 + (i * idx_entry) in
            Hashtbl.replace t.index (Bytes.sub_string b o 32) (loc num (u32 b (o + 32)) (u32 b (o + 36)))
          done;
          true
        end)

(* a pack without its index (it was being written at a crash, or its index was lost): every record read and checked,
   header and payload, those that check indexed, up to the first header that does not (the next record cannot be
   found); then the pack is forced (a process killed leaves records in the page cache that no fsync covered: a file
   that finds them stored must not cite bytes a power loss may take), and its index written: it is closed, and
   nothing is ever written to it again *)
let scan_pack t num =
  let b = Disk.read_all t.disk (pack_path t num) in
  let n = Bytes.length b in
  let entries = Buffer.create 4096 in
  let count = ref 0 in
  let stop =
    if not (check_file_header b pack_magic) then 0
    else
      let rec go o =
        if header_ok b o (n - o) then begin
          let len = record_len b o in
          if payload_ok b o then begin
            let name = Bytes.sub_string b (o + 32) 32 in
            Hashtbl.replace t.index name (loc num o len);
            add_entry entries name o len;
            incr count
          end;
          go (o + len)
        end
        else o
      in
      go file_header
  in
  let fd = t.disk.openf (pack_path t num) false in
  Fun.protect ~finally:(fun () -> t.disk.close fd) (fun () -> t.disk.fsync fd);
  write_idx t num stop entries !count

let pack_header () =
  let b = Bytes.make file_header '\000' in
  Bytes.blit_string pack_magic 0 b 0 8;
  set_u32 b 8 format;
  set_u32 b 12 (Crc32c.bytes b 0 12);
  b

(* under wm: the pack being written, made at the first record after an open or a pack closed *)
let active t =
  match t.active with
  | Some a -> a
  | None ->
    let num = t.next_pack in
    t.next_pack <- num + 1;
    let fd = t.disk.openf (pack_path t num) true in
    t.disk.truncate fd 0;
    t.disk.pwrite fd 0 (pack_header ()) 0 file_header;
    let a = { num; fd; size = file_header; entries = Buffer.create 65536; count = 0; synced = 0; named = false; users = 0; retired = false } in
    t.active <- Some a;
    a

(* under wm: the pack closed: forced with its name, its index written; the next record starts another. Its
   descriptor is closed by the last thread forcing it, if one is. *)
let close_active t =
  match t.active with
  | None -> ()
  | Some a ->
    if a.synced < a.size || not a.named then begin
      t.disk.fsync a.fd;
      if not a.named then t.disk.sync_dir t.packs;
      a.synced <- a.size;
      a.named <- true
    end;
    write_idx t a.num a.size a.entries a.count;
    t.active <- None;
    if a.users = 0 then t.disk.close a.fd else a.retired <- true

let check_writable t =
  if t.closed then fail (Invalid "the vault is closed");
  match t.failed with Some m -> failf (fun m -> Io m) "the vault stopped after a failure of the disk (%s): open it again" m | None -> ()

(* under wm: a record of [r] appended to the pack being written, and indexed *)
let append t name (r : Bytes.t) len =
  check_writable t;
  (try
     let a = active t in
     let a = if a.size + len > !pack_limit && a.count > 0 then (close_active t; active t) else a in
     t.disk.pwrite a.fd a.size r 0 len;
     add_entry a.entries name a.size len;
     a.count <- a.count + 1;
     let l = loc a.num a.size len in
     a.size <- a.size + len;
     lock_ t.im (fun () -> Hashtbl.replace t.index name l)
   with Disk.Io m as e -> t.failed <- Some m; raise e);
  Atomic.incr t.written;
  ignore (Atomic.fetch_and_add t.stored len)

(* Everything appended so far forced to the disk, with the pack's name: when it returns, every record appended before
   the call is durable. Group commit (as a database's log: Gray and Reuter, 1993, 9.4.7; Helland et al., HPTS 1987):
   the fsync is made outside wm, so that other puts append meanwhile, by one thread at a time (sm); a thread that
   waited finds its records forced by the fsync that ran meanwhile, if they were appended before it began, and
   returns without one of its own. A failed fsync stops the vault (its pages may be marked clean without reaching
   the disk: Rebello et al., ATC 2020): no later fsync is trusted. A pack closed meanwhile was forced when closed. *)
let force t =
  let target = lock_ t.wm (fun () -> check_writable t; Option.map (fun a -> a, a.size) t.active) in
  match target with
  | None -> ()
  | Some (a, size) ->
    lock_ t.sm (fun () ->
        let job =
          lock_ t.wm (fun () ->
              check_writable t;
              if a.synced >= size && a.named then None
              else begin
                a.users <- a.users + 1;
                Some (a.size, not a.named)
              end)
        in
        match job with
        | None -> ()
        | Some (upto, dir) ->
          let r = match t.disk.fsync a.fd; if dir then t.disk.sync_dir t.packs with () -> None | exception Disk.Io m -> Some m in
          lock_ t.wm (fun () ->
              a.users <- a.users - 1;
              (match r with
               | None -> a.synced <- max a.synced upto; if dir then a.named <- true
               | Some m -> t.failed <- Some m);
              if a.retired && a.users = 0 then try t.disk.close a.fd with Disk.Io _ -> ());
          Option.iter (fun m -> raise (Disk.Io m)) r)

(* the record of a name, if the vault holds it and it checks on the disk (header, name, payload CRC): read again
   before a chunk found stored is used for a new file, so that a damaged chunk is written anew, not cited *)
let holds t name =
  match lock_ t.im (fun () -> Hashtbl.find_opt t.index name) with
  | None -> false
  | Some l -> (
    match read_record t l with
    | r -> header_ok r 0 (Bytes.length r) && Bytes.sub_string r 32 32 = name && payload_ok r 0
    | exception Disk.Io _ -> false)

(* ---- sealing in parallel ---- *)

(* A put cuts its chunks in order (where a chunk ends depends on the bytes before it), then names and seals a batch of
   them on the workers, a few domains of the process shared by every put of every vault, and appends them in their
   order: the records are those of one chunk after the other, made in a fraction of the time. The calling thread
   works too. The workers are made at the first batch and live as long as the process (an idle one waits on a
   condition: it costs nothing). *)
type pool = { qm : Mutex.t; qc : Condition.t; q : (unit -> unit) Queue.t; mutable started : int }

let pool = { qm = Mutex.create (); qc = Condition.create (); q = Queue.create (); started = 0 }

let workers = ref (max 0 (min 3 (Domain.recommended_domain_count () - 1)))

let rec work p =
  Mutex.lock p.qm;
  while Queue.is_empty p.q do Condition.wait p.qc p.qm done;
  let f = Queue.pop p.q in
  Mutex.unlock p.qm;
  f ();
  work p

(* under p.qm: the workers asked for, made now if they are not yet *)
let start_workers p =
  while p.started < !workers do
    ignore (Domain.spawn (fun () -> work p));
    p.started <- p.started + 1
  done

(* every function of [fs] run, on the workers and here; the first exception raised again once all are done *)
let run_all (fs : (unit -> unit) array) =
  let n = Array.length fs in
  if n = 1 || !workers = 0 then Array.iter (fun f -> f ()) fs
  else begin
    let p = pool in
    let left = Atomic.make n and failed = Atomic.make None in
    let dm = Mutex.create () and dc = Condition.create () in
    let job f () =
      (try f () with e -> ignore (Atomic.compare_and_set failed None (Some e)));
      if Atomic.fetch_and_add left (-1) = 1 then Mutex.protect dm (fun () -> Condition.broadcast dc)
    in
    Mutex.protect p.qm (fun () -> start_workers p; Array.iter (fun f -> Queue.push (job f) p.q) fs; Condition.broadcast p.qc);
    (* this thread takes jobs too, then waits for the others *)
    let rec help () =
      match Mutex.protect p.qm (fun () -> Queue.take_opt p.q) with
      | Some f -> f (); help ()
      | None -> ()
    in
    help ();
    Mutex.protect dm (fun () -> while Atomic.get left > 0 do Condition.wait dc dm done);
    match Atomic.get failed with Some e -> raise e | None -> ()
  end

(* a context of Zstandard for each domain *)
let cctx_key = Domain.DLS.new_key (fun () -> Native.cctx !zstd_level)

(* ---- open, close ---- *)

let set_private (disk : Disk.t) dir = if disk == Disk.real then try Unix.chmod dir 0o700 with Unix.Unix_error _ -> ()

let guard f =
  match f () with
  | x -> Ok x
  | exception Fail e -> Error e
  | exception Disk.Io m -> Error (Io m)

(* [open_ disk dir ~master]: the vault in [dir] (made if missing), its keys opened by [master] (32 bytes, kept apart
   from the data: a copy of the data without it opens nothing) *)
(* ---- The vault's files checked by their CRCs, without its keys (cepheus verify, backup, restore) ----
   The keys' file: its header, its entries up to the first that does not check, which may only be a torn last one. A
   pack with an index (closed: full, or indexed by the open after a crash): every record up to the length its index
   covers walked by its header, which must check; every record the index names there, with that name and length, its
   payload's CRC checked; a record the index does not name whose payload does not check is one a crash tore before it
   was forced (the open's scan left it out: no file cites it). A pack without an index (the one being written, or the
   one a crash left): its records up to the first header that does not check, which is its torn end; one whose payload
   does not check before it, a record not forced at a crash. *)

type check = { vpacks : int; vbytes : int; vrecords : int; vdamages : string list; vnotes : string list }

let check ?(live = false) disk dir =
  let damages = ref [] and notes = ref [] and records = ref 0 and bytes = ref 0 in
  let damage fmt = Printf.ksprintf (fun m -> damages := m :: !damages) fmt in
  let note fmt = Printf.ksprintf (fun m -> notes := m :: !notes) fmt in
  let kp = Filename.concat dir "keys" in
  if disk.Disk.exists kp then begin
    let b = Disk.read_all disk kp in
    let n = Bytes.length b in
    bytes := !bytes + n;
    if not (check_file_header b keys_magic) then damage "keys: its header does not check"
    else begin
      let good o = o + key_entry <= n && u32 b o = Crc32c.bytes b (o + 4) (key_entry - 4) in
      let rec go o = if o + key_entry <= n && good o then go (o + key_entry) else o in
      let stop = go file_header in
      let rec later p = p + key_entry <= n && (good p || later (p + key_entry)) in
      if stop < n then
        if later (stop + key_entry) then damage "keys: the entry at %d does not check, and later ones do" stop
        else note "keys: a torn entry at %d, never forced (the next open cuts it)" stop
    end
  end;
  let pdir = Filename.concat dir "packs" in
  let nums =
    if disk.exists pdir then
      List.sort compare
        (List.filter_map (fun f -> if Filename.check_suffix f ".pack" then int_of_string_opt (Filename.chop_suffix f ".pack") else None) (disk.readdir pdir))
    else []
  in
  let newest = List.fold_left max 0 nums in
  List.iter
    (fun num ->
      let pname = Printf.sprintf "packs/%08d.pack" num and ipath = Filename.concat pdir (Printf.sprintf "%08d.idx" num) in
      (* the index before the pack: a pack is complete and forced before its index is written, so that a pack read
         while it is written is never taken for one shorter than its index *)
      let index_bytes = if disk.Disk.exists ipath then Some (Disk.read_all disk ipath) else None in
      match Disk.read_all disk (Filename.concat pdir (Printf.sprintf "%08d.pack" num)) with
      | exception Disk.Io m -> if live && not (disk.exists (Filename.concat pdir (Printf.sprintf "%08d.pack" num))) then () else damage "%s: %s" pname m
      | b ->
        let n = Bytes.length b in
        bytes := !bytes + n;
        let index =
          match index_bytes with
          | None -> None
          | Some x ->
            let m = Bytes.length x in
            bytes := !bytes + m;
            if m >= 24 && Bytes.sub_string x 0 8 = idx_magic && u32 x (m - 4) = Crc32c.bytes x 0 (m - 4) && u32 x 8 = format
               && 20 + (u32 x 16 * idx_entry) + 4 = m
            then Some (u32 x 12, List.init (u32 x 16) (fun i -> let o = 20 + (i * idx_entry) in Bytes.sub_string x o 32, u32 x (o + 32), u32 x (o + 36)))
            else (damage "%s: its index does not check (the next open reads the pack again)" pname; None)
        in
        if not (check_file_header b pack_magic) then begin
          if index = None && num = newest && n <= file_header then note "%s: a pack torn at its creation, holding no record" pname
          else damage "%s: its header does not check" pname
        end
        else
          match index with
          | Some (len, entries) ->
            if len > n then damage "%s: shorter than its index says (%d bytes of %d)" pname n len
            else begin
              let starts = Hashtbl.create 1024 in
              let rec walk o =
                if o < len then
                  if header_ok b o (len - o) then (Hashtbl.replace starts o (record_len b o); walk (o + record_len b o))
                  else damage "%s: the record at %d does not check" pname o
              in
              walk file_header;
              let named = Hashtbl.create 1024 in
              List.iter
                (fun (name, off, l) ->
                  Hashtbl.replace named off ();
                  if Hashtbl.find_opt starts off <> Some l || Bytes.sub_string b (off + 32) 32 <> name || not (payload_ok b off) then
                    damage "%s: the record %s at %d, which its index names, does not check" pname (short name) off
                  else incr records)
                entries;
              let torn = Hashtbl.fold (fun off _ k -> if Hashtbl.mem named off || payload_ok b off then k else k + 1) starts 0 in
              if torn > 0 then note "%s: %d record%s torn before a crash and never indexed (no file cites them)" pname torn (if torn = 1 then "" else "s")
            end
          | None ->
            let unforced = ref 0 in
            let rec walk o =
              if o >= n then o
              else if header_ok b o (n - o) then begin
                if payload_ok b o then incr records else incr unforced;
                walk (o + record_len b o)
              end
              else o
            in
            let stop = walk file_header in
            if num <> newest then note "%s: its index is missing (the next open reads the pack again and writes it)" pname;
            if !unforced > 0 then note "%s: %d record%s that do not check, never forced (no file cites them)" pname !unforced (if !unforced = 1 then "" else "s");
            if stop < n then note "%s: %s from offset %d" pname (if live then "the record being written" else "a torn end, never forced") stop)
    nums;
  { vpacks = List.length nums; vbytes = !bytes; vrecords = !records; vdamages = List.rev !damages; vnotes = List.rev !notes }

let open_ ?(cache = 96 lsl 20) disk dir ~master =
  if String.length master <> 32 then Error (Invalid "a vault's master key is 32 bytes")
  else
    guard (fun () ->
        (* each directory made, its name forced in its parent: a vault whose name a power loss took would take the
           files its facts cite *)
        let rec mkdirs d =
          if not (disk.Disk.exists d) then (mkdirs (Filename.dirname d); disk.mkdir d; set_private disk d; disk.sync_dir (Filename.dirname d))
        in
        mkdirs dir;
        let packs = Filename.concat dir "packs" in
        if not (disk.exists packs) then (disk.mkdir packs; disk.sync_dir dir);
        let lock = Filename.concat dir "lock" in
        if not (disk.lock lock) then fail (Busy (dir ^ " is open in another process"));
        match
          let t =
            { disk; dir; packs; master; wm = Mutex.create (); sm = Mutex.create (); im = Mutex.create (); index = Hashtbl.create 4096; keys = Hashtbl.create 16;
              sealed_keys = Hashtbl.create 16; erased = Hashtbl.create 16; keys_fd = -1; keys_size = 0; undated = 0; newest = 0; since = 0; unsaved = false; active = None; next_pack = 1;
              failed = None; readers = Hashtbl.create 64; nodes = Clock.create (cache / 3); chunks = Clock.create (cache - (cache / 3)); dctxs = Atomic.make []; closed = false;
              written = Atomic.make 0; stored = Atomic.make 0; reused = Atomic.make 0 }
          in
          (* the name of a keys' file that a killed process had just put in place, forced before anything is added to
             that file: a power loss would bring the file of before back, without the keys added since *)
          disk.sync_dir dir;
          t.keys_size <- load_keys t;
          t.keys_fd <- disk.openf (Filename.concat dir "keys") false;
          let nums =
            List.filter_map
              (fun f -> if Filename.check_suffix f ".pack" then int_of_string_opt (Filename.chop_suffix f ".pack") else None)
              (disk.readdir packs)
            |> List.sort compare
          in
          List.iter (fun num -> if not (load_idx t num) then scan_pack t num) nums;
          t.next_pack <- 1 + List.fold_left max 0 nums;
          t
        with
        | t -> t
        | exception e -> disk.unlock lock; raise e)

let close t =
  lock_ t.wm (fun () ->
      if not t.closed then begin
        (try close_active t with Disk.Io _ -> ());
        t.closed <- true;
        Hashtbl.iter (fun _ r -> lock_ r.rm (fun () -> Option.iter t.disk.close r.rfd; r.rfd <- None)) t.readers;
        (try t.disk.close t.keys_fd with Disk.Io _ -> ());
        t.disk.unlock (Filename.concat t.dir "lock")
      end)

(* ---- writing a file ---- *)

type level = { lnames : Buffer.t; mutable lcount : int; mutable lbytes : int }

type writer = {
  v : t;
  domain : int;
  k : keys;
  codec : int;
  cctx : Native.cctx option;
  mutable buf : Bytes.t;  (* small at first, doubled up to [buf_size] as the file comes *)
  mutable start : int;
  mutable fill : int;
  mutable levels : level array;
  mutable total : int;
  plain : Bytes.t;
  r : Bytes.t;
  mutable finished : bool;
  mutable cut : (int * int) list;  (* chunks cut, not yet stored: offset and length in [buf], newest first *)
}

let buf_size = 4 lsl 20
let buf_first = 16 lsl 10  (* most files are small: 4 MiB for each would keep the garbage collector busy *)

(* a writer of one file into a domain: [cold] for files read seldom (Zstandard, a third smaller on text than LZ4,
   slower to write); the domain's key is made at its first file. Nothing is visible until [finish]. *)
let writer ?made t ~domain ~cold =
  guard (fun () ->
      if domain < 0 then fail (Invalid "a domain is a number >= 0");
      let k = lock_ t.wm (fun () -> check_writable t; domain_keys ?made t domain) in
      { v = t; domain; k; codec = (if cold then c_zstd else c_lz4); cctx = (if cold then Some (Native.cctx !zstd_level) else None);
        buf = Bytes.create buf_first; start = 0; fill = 0; levels = [||]; total = 0; plain = Bytes.create max_plain;
        r = Bytes.create max_record; finished = false; cut = [] })

let level w i =
  if i >= Array.length w.levels then
    w.levels <- Array.append w.levels (Array.init (i + 1 - Array.length w.levels) (fun _ -> { lnames = Buffer.create 4096; lcount = 0; lbytes = 0 }));
  w.levels.(i)

(* a record written unless the vault holds it already (and it checks); sealed outside the writers' lock, which only
   the append holds (another writer may have stored the same chunk meanwhile: it is not written twice) *)
let store w ~kind name (src : Bytes.t) off len =
  if holds w.v name then Atomic.incr w.v.reused
  else begin
    let n = encode ~kind ~codec:(if kind = k_node then c_none else w.codec) ~domain:w.domain ~k:w.k ~name ~plain:w.plain ~r:w.r ~cctx:w.cctx src off len in
    lock_ w.v.wm (fun () -> if holds w.v name then Atomic.incr w.v.reused else append w.v name w.r n)
  end

let rec push w i name size =
  let l = level w i in
  Buffer.add_string l.lnames name;
  Codec.put_varint l.lnames size;
  l.lcount <- l.lcount + 1;
  l.lbytes <- l.lbytes + size;
  if l.lcount = fanout then ignore (emit w i)

(* the node of level i: [level][count][name, size ...], named by the domain's node key *)
and emit w i =
  let l = w.levels.(i) in
  let b = Buffer.create (Buffer.length l.lnames + 12) in
  Buffer.add_char b (Char.chr i);
  Codec.put_varint b l.lcount;
  Buffer.add_buffer b l.lnames;
  let node = Buffer.to_bytes b in
  let name = Native.hash ~key:w.k.knode node 0 (Bytes.length node) in
  store w ~kind:k_node name node 0 (Bytes.length node);
  let bytes = l.lbytes in
  Buffer.clear l.lnames;
  l.lcount <- 0;
  l.lbytes <- 0;
  push w (i + 1) name bytes;
  name

let chunk w len =
  w.cut <- (w.start, len) :: w.cut;
  w.start <- w.start + len

(* the chunks cut so far: named on the workers; those the vault does not hold sealed there; appended in order *)
let flush w =
  let cs = Array.of_list (List.rev w.cut) in
  w.cut <- [];
  let n = Array.length cs in
  if n > 0 then begin
    let names = Array.make n "" in
    run_all (Array.mapi (fun i (o, l) () -> names.(i) <- Native.hash ~key:w.k.kname w.buf o l) cs);
    let fresh = Array.map (fun name -> if holds w.v name then (Atomic.incr w.v.reused; false) else true) names in
    let recs = Array.make n (Bytes.empty, 0) in
    run_all
      (Array.mapi
         (fun i (o, l) () ->
           if fresh.(i) then begin
             let plain = Bytes.create (4 + l) and r = Bytes.create (header + 4 + l + Native.tag_bytes) in
             let cctx = if w.codec = c_zstd then Some (Domain.DLS.get cctx_key) else None in
             recs.(i) <- r, encode ~kind:k_chunk ~codec:w.codec ~domain:w.domain ~k:w.k ~name:names.(i) ~plain ~r ~cctx w.buf o l
           end)
         cs);
    lock_ w.v.wm (fun () ->
        Array.iteri
          (fun i name ->
            (* stored meanwhile by another put (it checks), or not: a damaged record is written anew *)
            if fresh.(i) then
              if lock_ w.v.im (fun () -> Hashtbl.mem w.v.index name) && holds w.v name then Atomic.incr w.v.reused
              else (let r, len = recs.(i) in append w.v name r len))
          names);
    Array.iteri (fun i name -> push w 0 name (snd cs.(i))) names
  end

(* the bytes of a file, in pieces of any size *)
let feed w (b : Bytes.t) off len =
  if off < 0 || len < 0 || off > Bytes.length b - len then invalid_arg "Vault.feed";
  guard (fun () ->
      if w.finished then fail (Invalid "this file is finished already");
      let o = ref off and n = ref len in
      while !n > 0 do
        let room = Bytes.length w.buf in
        if w.fill = room && room < buf_size then begin
          let b = Bytes.create (min buf_size (max (2 * room) (w.fill + !n))) in
          Bytes.blit w.buf 0 b 0 w.fill;
          w.buf <- b
        end
        else if w.fill = buf_size then begin
          Bytes.blit w.buf w.start w.buf 0 (w.fill - w.start);
          w.fill <- w.fill - w.start;
          w.start <- 0
        end;
        let k = min !n (Bytes.length w.buf - w.fill) in
        Bytes.blit b !o w.buf w.fill k;
        w.fill <- w.fill + k;
        o := !o + k;
        n := !n - k;
        while w.fill - w.start >= Chunker.max_size do chunk w (Chunker.cut w.buf w.start (w.fill - w.start)) done;
        (* the chunks cut are stored before the buffer moves: batches of about 55 chunks for the workers *)
        if w.fill = buf_size then flush w
      done;
      w.total <- w.total + len)

(* the file's root and size, once every record it needs is on the disk (forced, and its pack's name): only then may
   a fact cite it (G22) *)
let finish w =
  guard (fun () ->
      if w.finished then fail (Invalid "this file is finished already");
      w.finished <- true;
      while w.fill > w.start do chunk w (Chunker.cut w.buf w.start (w.fill - w.start)) done;
      flush w;
      if Array.length w.levels = 0 then ignore (level w 0);
      (* each level but the top one closed into the one above; the top one, unless it is a single node, is the root *)
      let rec close i =
        let top = i = Array.length w.levels - 1 in
        let l = w.levels.(i) in
        if top && i > 0 && l.lcount = 1 then String.sub (Buffer.contents l.lnames) 0 32
        else if top then emit w i
        else begin
          if l.lcount > 0 then ignore (emit w i);
          close (i + 1)
        end
      in
      let root = close 0 in
      force w.v;
      root, w.total)

(* ---- reading ---- *)

(* a node's plain text: checked whole (its tag checked already: this is against our own mistakes and for the
   fuzzer): a level, at most [fanout] children, each a name and a size > 0, a chunk's at most [Chunker.max_size] *)
let parse_node name (b : Bytes.t) =
    let bad () = failf (fun m -> Damaged m) "node %s: it does not parse" (short name) in
    let rd = Codec.reader b 0 (Bytes.length b) in
    let n =
      match
        let level = Codec.get_byte rd in
        let count = Codec.get_varint rd in
        if count > fanout || level > 8 then bad ();
        let names = Bytes.create (32 * count) and ends = Array.make count 0 in
        let total = ref 0 in
        for i = 0 to count - 1 do
          if rd.stop - rd.pos < 32 then bad ();
          Bytes.blit rd.buf rd.pos names (32 * i) 32;
          rd.pos <- rd.pos + 32;
          let s = Codec.get_varint rd in
          if s <= 0 || (level = 0 && s > Chunker.max_size) || s > max_int / 2 - !total then bad ();
          total := !total + s;
          ends.(i) <- !total
        done;
        if not (Codec.at_end rd) then bad ();
        { level; names = Bytes.to_string names; ends }
      with
      | n -> n
      | exception Codec.Short -> bad ()
    in
    n

(* a domain erased meanwhile: what the caches hold of it is not served (an erasure clears them, but a read that
   decoded before it may add to them after) *)
let live t d = if lock_ t.im (fun () -> Hashtbl.mem t.erased d) then fail (Erased d)

let node_of t name =
  match Clock.find t.nodes name with
  | Some (d, n) -> live t d; n
  | None ->
    let l = match lock_ t.im (fun () -> Hashtbl.find_opt t.index name) with Some l -> l | None -> failf (fun m -> Missing m) "node %s is not in the vault" (short name) in
    let r = read_record t l in
    let d, b = decode t r 0 (Bytes.length r) ~kind:k_node ~name in
    let n = parse_node name b in
    Clock.add t.nodes name (d, n) (Bytes.length b + 64);
    n

let node_size n = let c = Array.length n.ends in if c = 0 then 0 else n.ends.(c - 1)

(* a chunk's raw bytes, from the cache or read and checked; a reader of them never changes them *)
let chunk_of t name =
  match Clock.find t.chunks name with
  | Some (d, b) -> live t d; b
  | None ->
    let l = match lock_ t.im (fun () -> Hashtbl.find_opt t.index name) with Some l -> l | None -> failf (fun m -> Missing m) "chunk %s is not in the vault" (short name) in
    let r = read_record t l in
    let d, b = decode t r 0 (Bytes.length r) ~kind:k_chunk ~name in
    Clock.add t.chunks name (d, b) (Bytes.length b + 64);
    b

let size t root = guard (fun () -> node_size (node_of t root))

(* the bytes [from, from + len) of the file of [root], in order, in pieces given to [f b off len] (a piece is valid
   during the call only): only the chunks that cover the range are read *)
let load t root ~from ~len f =
  guard (fun () ->
      let rootn = node_of t root in
      let size = node_size rootn in
      if from < 0 || len < 0 || from > size - len then failf (fun m -> Invalid m) "the range %d+%d is outside the file (%d bytes)" from len size;
      let lo = from and hi = from + len in
      (* the node [n] of [name] starts at [base] in the file and has [expect] bytes *)
      let rec walk n name base expect =
        if node_size n <> expect then failf (fun m -> Damaged m) "node %s: its size is not the one its parent gives" (short name);
        let count = Array.length n.ends in
        (* the first child that ends after lo *)
        let rec first a b = if a >= b then a else let m = (a + b) / 2 in if base + n.ends.(m) <= lo then first (m + 1) b else first a m in
        let i = ref (first 0 count) in
        while !i < count && base + (if !i = 0 then 0 else n.ends.(!i - 1)) < hi do
          let s = base + (if !i = 0 then 0 else n.ends.(!i - 1)) in
          let e = base + n.ends.(!i) in
          let child = String.sub n.names (32 * !i) 32 in
          if n.level = 0 then begin
            let b = chunk_of t child in
            if Bytes.length b <> e - s then failf (fun m -> Damaged m) "chunk %s: its length is not the one its node gives" (short child);
            let a = max lo s and z = min hi e in
            f b (a - s) (z - a)
          end
          else begin
            let c = node_of t child in
            if c.level <> n.level - 1 then failf (fun m -> Damaged m) "node %s: a child of another level" (short child);
            walk c child s (e - s)
          end;
          incr i
        done
      in
      if len > 0 then walk rootn root 0 size)

(* ---- erasing a domain (crypto-shredding) ---- *)

(* The domain's key destroyed: its files can no longer be read anywhere its records went (copies, backups), since
   the key was only in this file, sealed by the master key. The file is written anew without it, and with a mark
   that the domain is erased (a domain is never made again). The old file's blocks may stay on a flash disk or a
   copy-on-write file system until they are reused: what destroys them for sure is a new master key (the keys
   sealed again under it), after which the old master key is destroyed. *)
(* the keys' file written again, whole, beside, and renamed: the keys [kept], then the domains [gone]; under wm *)
let rewrite_keys t kept gone =
  let entries = List.length kept + List.length gone in
  let undated = List.fold_left (fun n (_, e) -> if entry_undated e then n + 1 else n) 0 kept in
  let newest = List.fold_left (fun n (_, e) -> max n (Option.value (entry_made e) ~default:0)) 0 kept in
  let marked = entries >= mark_every && undated = 0 in
  let size = file_header + (entries * key_entry) in
  let b = Bytes.create (if marked then size + key_entry else size) in
  Bytes.blit (keys_file_header ()) 0 b 0 file_header;
  let at = ref file_header in
  let put e = Bytes.blit_string e 0 b !at key_entry; at := !at + key_entry in
  List.iter (fun (_, e) -> put e) (List.sort (fun (x, _) (y, _) -> Int.compare x y) kept);
  List.iter (fun x -> put (make_entry t.master 2 x "")) (List.sort Int.compare gone);
  if marked then Bytes.blit (make_mark size newest) 0 b size key_entry;
  let path = Filename.concat t.dir "keys" in
  (* a full disk: the file of before is whole and in use, the vault goes on with it *)
  Disk.write_beside t.disk path b;
  (try
     Disk.put_in_place t.disk path;
     let fd = t.disk.openf path false in
     t.disk.close t.keys_fd;
     t.keys_fd <- fd
   with Disk.Io m as e -> t.failed <- Some m; raise e);
  t.keys_size <- Bytes.length b;
  t.undated <- undated;
  t.newest <- newest;
  t.since <- (if marked then 0 else entries);
  t.unsaved <- false

let all_erased t = lock_ t.im (fun () -> Hashtbl.fold (fun x () l -> x :: l) t.erased [])

let erase t d =
  guard (fun () ->
      lock_ t.wm (fun () ->
          check_writable t;
          (* a mark is nobody's: a primary from before marks tells its domain as an erased one *)
          if d <> mark_domain && not (lock_ t.im (fun () -> Hashtbl.mem t.erased d)) then begin
            let kept = lock_ t.im (fun () -> Hashtbl.fold (fun x e l -> if x = d then l else (x, e) :: l) t.sealed_keys []) in
            rewrite_keys t kept (d :: all_erased t);
            lock_ t.im (fun () -> Hashtbl.remove t.keys d; Hashtbl.remove t.sealed_keys d; Hashtbl.replace t.erased d ());
            Clock.clear t.nodes;
            Clock.clear t.chunks
          end))

(* ---- the dates of keys ---- *)

type key = No_key | Undated | Made of int

let key t d =
  match lock_ t.im (fun () -> Hashtbl.find_opt t.sealed_keys d) with
  | None -> No_key
  | Some e -> ( match entry_made e with Some g -> Made g | None -> Undated)

(* the entry [e], checked, sealed again and dated [made], or left without a date; [k]: a place for its key *)
let date_entry t e ?made k =
  let d = entry_domain e in
  if not (Native.open_ ~key:t.master ~nonce:(String.sub e 16 32) ~ad:(entry_ad 1 d) (Bytes.of_string e) 48 64 k 0) then
    failf (fun m -> Invalid m) "the key of domain %d is sealed by another master key" d;
  make_entry ?made t.master 1 d (Bytes.to_string k)

(* From the end of the file back to a mark; without one near (a file a binary from before marks wrote again, or added
   many keys to), all of it, and a mark is put at its end for the next time. *)
let undated ?(newest = max_int) (disk : Disk.t) dir =
  let path = Filename.concat dir "keys" in
  disk.exists path
  &&
  let fd = disk.openf path false in
  Fun.protect ~finally:(fun () -> disk.close fd) (fun () ->
      let entries = (disk.size fd - file_header) / key_entry in
      let per = mark_every + 2 in
      let b = Bytes.create (per * key_entry) in
      let read from n = disk.pread fd (file_header + (from * key_entry)) b 0 (n * key_entry) in
      let good i = u32 b (i * key_entry) = Crc32c.bytes b ((i * key_entry) + 4) (key_entry - 4) in
      let last = ref 0 in
      (* the entry [i] of [b] holds no key, or one with a date of [newest] at the latest *)
      let dated i =
        let o = i * key_entry in
        match Bytes.get_uint8 b (o + 4) with
        | 1 ->
          let g = Int64.to_int (Bytes.get_int64_le b (o + 16)) in
          if g > !last then last := g;
          Bytes.get_uint8 b (o + 5) = 1 && g >= 0 && g <= newest
        | _ -> true
      in
      let from = max 0 (entries - per) in
      read from (max 0 (entries - from));
      (* a torn last entry is no key: the next open cuts it *)
      let entries = if entries > 0 && not (good (entries - from - 1)) then entries - 1 else entries in
      let rec back i =
        if i < 0 then if from = 0 then `Dated else `Far
        else if not (good i) then `Undated
        else
          match mark_at b (i * key_entry) (file_header + ((from + i) * key_entry)) with
          | Some m -> if m <= newest then `Dated else `Undated
          | None -> if dated i then back (i - 1) else `Undated
      in
      match back (entries - from - 1) with
      | `Dated -> false
      | `Undated -> true
      | `Far ->
        let rec all from =
          from >= entries
          ||
          let n = min per (entries - from) in
          read from n;
          let rec go i = i >= n || (good i && dated i && go (i + 1)) in
          go 0 && all (from + n)
        in
        (not (all 0))
        || begin
          let at = file_header + (entries * key_entry) in
          (try disk.pwrite fd at (make_mark at !last) 0 key_entry; disk.fsync fd with Disk.Io _ -> ());
          false
        end)

let date ?(newest = max_int) ?(keep = fun _ -> false) t ~made =
  guard (fun () ->
      if t.undated > 0 || t.newest > newest then
        lock_ t.wm (fun () ->
            check_writable t;
            let all = lock_ t.im (fun () -> Hashtbl.fold (fun x e l -> (x, e) :: l) t.sealed_keys []) in
            let k = Bytes.create 32 and changed = ref false in
            let one (x, e) =
              if entry_made ~newest e <> None then x, e
              else if not (keep x) then (changed := true; x, date_entry t e ~made k)
              else if entry_made e = None then x, e
              else (changed := true; x, date_entry t e k)
            in
            let all = List.map one all in
            (* in memory first: what is decided from here on is, whatever the disk does *)
            if !changed then begin
              lock_ t.im (fun () -> List.iter (fun (x, e) -> Hashtbl.replace t.sealed_keys x e) all);
              t.unsaved <- true;
              rewrite_keys t all (all_erased t)
            end
            else begin
              t.undated <- 0;
              t.newest <- 0;
              List.iter (fun (_, e) -> count t e) all
            end))

let unsaved t = t.unsaved

let save t =
  guard (fun () ->
      lock_ t.wm (fun () ->
          check_writable t;
          if t.unsaved then rewrite_keys t (lock_ t.im (fun () -> Hashtbl.fold (fun x e l -> (x, e) :: l) t.sealed_keys [])) (all_erased t)))

(* ---- copies: what replication needs ---- *)

(* every record's name *)
let names t = lock_ t.im (fun () -> Hashtbl.fold (fun n _ l -> n :: l) t.index [])

(* the record of a name as it is on the disk, checked (header, name, payload CRC) without its key: a copy is made of
   the sealed bytes, never of plain text *)
let raw t name =
  guard (fun () ->
      match lock_ t.im (fun () -> Hashtbl.find_opt t.index name) with
      | None -> failf (fun m -> Missing m) "record %s is not in the vault" (short name)
      | Some l ->
        let r = read_record t l in
        if not (header_ok r 0 (Bytes.length r) && Bytes.sub_string r 32 32 = name && payload_ok r 0) then
          failf (fun m -> Damaged m) "record %s does not check on the disk" (short name);
        r)

(* a record of another copy appended as it is, once its header and payload check (it is the same bytes everywhere:
   its nonce is its name), unless this vault holds it; forced with [sync] *)
let add_raw t (r : Bytes.t) =
  guard (fun () ->
      let n = Bytes.length r in
      if not (header_ok r 0 n && record_len r 0 = n && payload_ok r 0) then fail (Damaged "a record that does not check");
      let name = Bytes.sub_string r 32 32 in
      lock_ t.wm (fun () -> if not (lock_ t.im (fun () -> Hashtbl.mem t.index name)) then append t name r n))

let sync t = guard (fun () -> force t)

(* the names of every record of the file of [root]: its nodes (the root first, each before its children) and its
   chunks, to give a copy the sealed bytes of a file *)
let tree t root =
  guard (fun () ->
      let acc = ref [] in
      let rec walk name =
        acc := name :: !acc;
        let n = node_of t name in
        for i = 0 to Array.length n.ends - 1 do
          let child = String.sub n.names (32 * i) 32 in
          if n.level = 0 then acc := child :: !acc else walk child
        done
      in
      walk root;
      List.rev !acc)

(* the key entry of domain [d] (its key sealed by the master key), if the vault holds it *)
let domain_entry t d = lock_ t.im (fun () -> Hashtbl.find_opt t.sealed_keys d)

(* the keys' entries (each domain's key sealed by the master key, and the domains erased), to give a copy that has
   the same master key *)
let key_entries t =
  lock_ t.im (fun () ->
      Hashtbl.fold (fun _ e l -> e :: l) t.sealed_keys [] @ Hashtbl.fold (fun d () l -> make_entry t.master 2 d "" :: l) t.erased [])

(* another copy's entries taken: the keys this vault lacks (they must open under its master key), and the domains
   erased there erased here *)
let take_keys ?made ?newest t entries =
  guard (fun () ->
      List.iter
        (fun e ->
          let b = Bytes.of_string e in
          if String.length e <> key_entry || u32 b 0 <> Crc32c.bytes b 4 (key_entry - 4) then fail (Damaged "a key entry that does not check");
          let d = Int64.to_int (Bytes.get_int64_le b 8) in
          match Bytes.get_uint8 b 4 with
          | 2 when d = mark_domain -> ()  (* a mark, as a binary from before marks gives it *)
          | 2 -> ( match erase t d with Ok () -> () | Error x -> fail x)
          | 1 ->
            lock_ t.wm (fun () ->
                check_writable t;
                if not (lock_ t.im (fun () -> Hashtbl.mem t.keys d || Hashtbl.mem t.erased d)) then begin
                  let key = Bytes.create 32 in
                  if not (Native.open_ ~key:t.master ~nonce:(Bytes.sub_string b 16 32) ~ad:(entry_ad 1 d) b 48 64 key 0) then
                    failf (fun m -> Invalid m) "the key of domain %d is sealed by another master key" d;
                  (* another version's, without a date: it was made by now *)
                  let e = match made with Some made when entry_made ?newest e = None -> make_entry ~made t.master 1 d (Bytes.to_string key) | _ -> e in
                  append_entry t e;
                  lock_ t.im (fun () -> Hashtbl.replace t.keys d (derive (Bytes.to_string key)); Hashtbl.replace t.sealed_keys d e)
                end)
          | _ -> fail (Damaged "a key entry of an unknown kind"))
        entries)

(* the entry of domain [d] another copy takes (take_keys): its key sealed by the master key, or its erasure *)
let entry t d =
  lock_ t.im (fun () ->
      match Hashtbl.find_opt t.sealed_keys d with
      | Some e -> Some e
      | None -> if Hashtbl.mem t.erased d then Some (make_entry t.master 2 d "") else None)

(* the domains erased, in order *)
let erased t = List.sort compare (lock_ t.im (fun () -> Hashtbl.fold (fun d () l -> d :: l) t.erased []))

(* ---- a file pulled from another copy (a replica: server/replica.ml) ----
   The file's tree is walked from its root, depth first, as git's fetch and IPFS's Merkle DAG walk a tree of
   content-addressed objects: a record this vault lacks is asked of the other copy by its name (the children a node
   lacks, all at once), and taken only once it checks whole, as a read checks it (its header and payload CRCs, its
   kind and name, its AEGIS-256 tag under the domain's key with the name as nonce, its raw bytes' CRC) and its name is
   the keyed BLAKE2b of its raw bytes (its content address): a copy never takes a record its key does not open, nor
   one stored under another's name. Held nodes are walked too: a copy cut by a crash may hold a node and not every
   record under it. What it holds at a time: one record, and a node's names at each level (four levels for a TiB).
   Forced before it returns (G22: no fact cites a record not on the disk). *)
let copy_file ?made ?newest t root ~fetch ~key =
  guard (fun () ->
      let copied = ref 0 in
      let held name = lock_ t.im (fun () -> Hashtbl.mem t.index name) in
      let has_key d = lock_ t.im (fun () -> Hashtbl.mem t.keys d || Hashtbl.mem t.erased d) in
      (* the domain's key (or its erasure), taken from the other copy once *)
      let need_key d =
        if not (has_key d) then
          match key d with
          | Error e -> fail e
          | Ok e -> ( match take_keys ?made ?newest t [ e ] with Ok () -> () | Error e -> fail e)
      in
      (* a record received for [name]: checked whole and by its content address, then appended *)
      let take ~kind name (r : Bytes.t) =
        let n = Bytes.length r in
        if not (header_ok r 0 n && record_len r 0 = n && payload_ok r 0) then
          failf (fun m -> Damaged m) "record %s from the other copy does not check" (short name);
        let d = Int64.to_int (Bytes.get_int64_le r 8) in
        need_key d;
        let _, raw = decode t r 0 n ~kind ~name in
        let k = read_keys t d in
        let hkey = if kind = k_chunk then k.kname else k.knode in
        if not (Native.equal (Native.hash ~key:hkey raw 0 (Bytes.length raw)) name) then
          failf (fun m -> Damaged m) "record %s from the other copy: its bytes are not those its name hashes" (short name);
        lock_ t.wm (fun () -> if not (held name) then (append t name r n; incr copied))
      in
      (* the records of [names] this vault lacks, asked at once and taken in their order *)
      let ensure ~kind names =
        match List.filter (fun n -> not (held n)) names with
        | [] -> ()
        | missing -> (
          let left = ref missing in
          match
            fetch missing (fun r ->
                match !left with
                | [] -> fail (Damaged "the other copy gave more records than were asked")
                | name :: rest -> left := rest; take ~kind name r)
          with
          | Error e -> fail e
          | Ok () -> if !left <> [] then failf (fun m -> Missing m) "record %s: the other copy did not give it" (short (List.hd !left)))
      in
      let rec walk name level =
        let n = node_of t name in
        (match level with Some l when n.level <> l -> failf (fun m -> Damaged m) "node %s: a child of another level" (short name) | _ -> ());
        let children = List.init (Array.length n.ends) (fun i -> String.sub n.names (32 * i) 32) in
        if n.level = 0 then ensure ~kind:k_chunk children
        else begin
          ensure ~kind:k_node children;
          List.iter (fun c -> walk c (Some (n.level - 1))) children
        end
      in
      (* the root: its domain from its header, here or as the other copy gives it *)
      (match lock_ t.im (fun () -> Hashtbl.find_opt t.index root) with
       | Some l ->
         let r = read_record t l in
         if header_ok r 0 (Bytes.length r) then need_key (Int64.to_int (Bytes.get_int64_le r 8))
       | None -> ensure ~kind:k_node [ root ]);
      walk root None;
      force t;
      !copied)

(* ---- for the measures and the tests ---- *)

let records t = lock_ t.im (fun () -> Hashtbl.length t.index)
let written t = Atomic.get t.written
let stored t = Atomic.get t.stored
let reused t = Atomic.get t.reused
