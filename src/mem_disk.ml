(* A disk held in memory, for a memory database (a server's [[database]] memory = true): its journal, its runs and
   its other files are byte buffers in a table, never on a file system, gone with the process. Every call is the
   real disk's (names, sizes, reads of exactly the bytes asked, an [Io] naming the call and the file), under one
   lock, from any domain; fsync and sync_dir do nothing (nothing is ever durable, nothing needs to be), a lock is
   this table's own. A file removed while open stays readable through its descriptor until it is closed, as an
   unlinked file does. So the engine runs unchanged on it, as it runs on Sim_disk. *)

type file = { mutable data : Bytes.t; mutable size : int }

type t = {
  m : Mutex.t;
  files : (string, file) Hashtbl.t;
  dirs : (string, unit) Hashtbl.t;
  fds : (int, file * string) Hashtbl.t;
  locks : (string, unit) Hashtbl.t;
  mutable next : int;
}

let io fmt = Printf.ksprintf (fun m -> raise (Disk.Io m)) fmt

(* the roots exist: Engine.mkdirs climbs to them *)
let create () =
  let t = { m = Mutex.create (); files = Hashtbl.create 16; dirs = Hashtbl.create 8; fds = Hashtbl.create 16; locks = Hashtbl.create 2; next = 3 } in
  Hashtbl.replace t.dirs "/" ();
  Hashtbl.replace t.dirs "." ();
  t

(* the bytes its files hold, for cepheus status *)
let bytes t = Mutex.protect t.m (fun () -> Hashtbl.fold (fun _ f n -> n + f.size) t.files 0)

let parent p = Filename.dirname p

let disk t =
  let lk f = Mutex.protect t.m f in
  let fd_of call fd = match Hashtbl.find_opt t.fds fd with Some x -> x | None -> io "%s: descriptor %d is not open" call fd in
  let room f n =
    if n > Bytes.length f.data then begin
      let b = Bytes.make (max n (min (2 * Bytes.length f.data) (Bytes.length f.data + (64 lsl 20)))) '\000' in
      Bytes.blit f.data 0 b 0 f.size;
      f.data <- b
    end
  in
  {
    Disk.exists = (fun p -> lk (fun () -> Hashtbl.mem t.files p || Hashtbl.mem t.dirs p));
    mkdir =
      (fun p ->
        lk (fun () ->
            if Hashtbl.mem t.files p || Hashtbl.mem t.dirs p then io "mkdir %s: it exists" p;
            Hashtbl.replace t.dirs p ()));
    readdir =
      (fun d ->
        lk (fun () ->
            if not (Hashtbl.mem t.dirs d) then io "readdir %s: no such directory" d;
            let names = ref [] in
            let take p = if parent p = d then names := Filename.basename p :: !names in
            Hashtbl.iter (fun p _ -> take p) t.files;
            Hashtbl.iter (fun p () -> take p) t.dirs;
            List.sort compare !names));
    openf =
      (fun p create ->
        lk (fun () ->
            let f =
              match Hashtbl.find_opt t.files p with
              | Some f -> f
              | None ->
                if not create then io "open %s: no such file" p;
                if not (Hashtbl.mem t.dirs (parent p)) then io "open %s: no such directory" p;
                let f = { data = Bytes.create 0; size = 0 } in
                Hashtbl.replace t.files p f;
                f
            in
            let fd = t.next in
            t.next <- fd + 1;
            Hashtbl.replace t.fds fd (f, p);
            fd));
    size = (fun fd -> lk (fun () -> (fst (fd_of "size" fd)).size));
    pread =
      (fun fd off buf pos len ->
        lk (fun () ->
            let f, p = fd_of "pread" fd in
            if off < 0 || off + len > f.size then io "pread %s: %d bytes at %d, past its end (%d)" p len off f.size;
            Bytes.blit f.data off buf pos len));
    pwrite =
      (fun fd off buf pos len ->
        lk (fun () ->
            let f, _ = fd_of "pwrite" fd in
            room f (off + len);
            if off > f.size then Bytes.fill f.data f.size (off - f.size) '\000';
            Bytes.blit buf pos f.data off len;
            if off + len > f.size then f.size <- off + len));
    truncate =
      (fun fd n ->
        lk (fun () ->
            let f, _ = fd_of "truncate" fd in
            if n > f.size then (room f n; Bytes.fill f.data f.size (n - f.size) '\000');
            f.size <- n;
            (* a file cut to little gives its memory back *)
            if Bytes.length f.data > 2 * (n + 4096) then f.data <- Bytes.sub f.data 0 n));
    fsync = (fun fd -> lk (fun () -> ignore (fd_of "fsync" fd)));
    close = (fun fd -> lk (fun () -> ignore (fd_of "close" fd); Hashtbl.remove t.fds fd));
    rename =
      (fun a b ->
        lk (fun () ->
            match Hashtbl.find_opt t.files a with
            | Some f -> Hashtbl.remove t.files a; Hashtbl.replace t.files b f
            | None -> io "rename %s: no such file" a));
    remove =
      (fun p ->
        lk (fun () ->
            if Hashtbl.mem t.files p then Hashtbl.remove t.files p
            else if Hashtbl.mem t.dirs p then Hashtbl.remove t.dirs p
            else io "remove %s: no such file" p));
    sync_dir = (fun d -> lk (fun () -> if not (Hashtbl.mem t.dirs d) then io "sync_dir %s: no such directory" d));
    lock = (fun p -> lk (fun () -> if Hashtbl.mem t.locks p then false else (Hashtbl.replace t.locks p (); true)));
    unlock = (fun p -> lk (fun () -> Hashtbl.remove t.locks p));
    now = (fun () -> int_of_float (Unix.gettimeofday () *. 1000.));
    parallel = true;
  }

(* a database's folder made at once, with its parents, in a new disk: what Engine.open_ makes on the real disk *)
let with_dir dir =
  let t = create () in
  let rec make d = if not (Hashtbl.mem t.dirs d) then (make (parent d); Hashtbl.replace t.dirs d ()) in
  make dir;
  t
