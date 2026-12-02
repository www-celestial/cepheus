(* Full-text search as a plugin (src/search_hook.ml, src/fulltext.ml, src/plugin.ml): this program does not link the
   search engine (the library cepheus_search); it carries its plugin as the cepheus command does (the library
   cepheus_plugins), and searches through it.
     - a program that does not search never maps the plugin: a text property written and read, a database on disk
       written, merged and opened again, none of them searchable;
     - the first group that leaves a searchable property maps it, once; the scores of tutorial 16 as the engine linked
       in gives them (docs/book/internals.md: 1.801 and 1.675), a snippet; a second database searches with the plugin
       already there, never loaded again; four domains that search at once load it once, and agree;
     - a searchable database on disk, merged, opened by another process: its open and its reads map nothing, its first
       Match maps it, the same scores; another whose journal holds its groups: its open maps it (the groups' analysis);
     - in a process of its own each: the program carrying no plugin (a property made searchable, a Match, a snippet, a
       group of a searchable database made by another process, the open of one whose journal needs the plugin: each
       refused, saying why; the database's reads and its other writes going on), the plugin's file in memory sealed
       (no write to it), a plugin of another build (an interface's CRC changed: refused, none of its code run, said
       again, never loaded twice), of another OCaml (its magic number); the three plugins the command carries loaded one
       after the other (each from its own memfd, its own name to the loader);
     - `cepheus` (bin/main.exe) copied alone into a folder, serving a database: the plugin not mapped in the server
       until a property is made searchable; then a client that carries it follows the database and answers its Match
       itself, and a client that carries none (another process) sends its Match to the server and stops following the
       database at its searchable groups: the same scores.
     search_plugin.exe                 the whole test
     search_plugin.exe child KIND ...  one case, in a process of its own
     search_plugin.exe cost            the plugin's load at a first search: its time and memory, as JSON *)

open Cepheus
open Cepheus_server
module C = Check

let ( // ) = Filename.concat
let up = Filename.dirname (Filename.dirname (Unix.realpath Sys.executable_name))
let main_exe = up // "bin" // "main.exe"
let tmp = match Sys.getenv_opt "CEPHEUS_TMP" with Some d -> d | None -> Filename.get_temp_dir_name ()

let contains s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

(* is the plugin mapped into a process (its memfd, /memfd:cepheus_search, on Linux) *)
let mapped_in maps = Sys.file_exists maps && contains (In_channel.with_open_bin maps In_channel.input_all) "cepheus_search"
let mapped () = mapped_in "/proc/self/maps"

let rss_kb () =
  let l = In_channel.with_open_bin "/proc/self/status" In_channel.input_lines in
  match List.find_opt (fun l -> String.starts_with ~prefix:"VmRSS:" l) l with
  | Some l -> Scanf.sscanf l "VmRSS: %d" Fun.id
  | None -> 0

let ok = function Ok r -> r | Error e -> failwith (Cepheus.message e)

(* ---- tutorial 16: six notes, invoice/notes searchable in English ---- *)

let notes =
  [ "Paid late: the bank transfer arrived two weeks after the due date.";
    "Delivery delayed by the carrier; the client asks for a discount on the next order.";
    "Late payment again. Third reminder sent, and a late fee of 40 euros added to the next invoice.";
    "Paid on time by bank transfer.";
    "The client disputes the delivery date: the parcel was left with a neighbour.";
    "Payment promised for next week, after a late validation by the bank." ]

type t = { db : db; p : int; ids : int array }

(* the notes written; invoice/notes made searchable first when [searchable] *)
let notes_db ?(searchable = true) db =
  let[@warning "-8"] [ p ] = ok (declare db [ prop "invoice/notes" Ttext ]) in
  if searchable then ok (search db [ (p, "en") ]);
  let r = ok (write db (List.mapi (fun i n -> Add (-1 - i, p, Text n)) notes)) in
  { db; p; ids = Array.of_list (List.mapi (fun i _ -> thing r (-1 - i)) notes) }

(* the things "late payment" matches, best first, with their scores in thousandths *)
let scores_in v p =
  let q =
    { Question.vars = 1; items = [ Question.Match (1, 0, [ (p, 1.) ], "late payment") ]; give = [| 0; 1 |];
      sort = [ { Question.col = 1; desc = true } ]; limit = 10; after = None }
  in
  match ask v q with
  | Ok rows -> Ok (List.filter_map (function [| Value.Link e; Value.Money m |] -> Some (e, (m + 500) / 1000) | _ -> None) rows)
  | Error e -> Error (Cepheus.message e)

(* the scores of the docs (the figure the engine draws): the sixth note 1.801, the third 1.675 *)
let expected t = [ (t.ids.(5), 1801); (t.ids.(2), 1675) ]

let scored what t v =
  let r = scores_in v t.p in
  C.check (r = Ok (expected t)) "%s: \"late payment\" finds the sixth note (1.801) and the third (1.675) (%s)" what
    (match r with Ok l -> String.concat ", " (List.map (fun (e, s) -> Printf.sprintf "#%d %d" e s) l) | Error m -> m)

(* the things of p in a database opened again, in the order they were made: the notes' order *)
let things v p =
  let l = ref [] in
  Store.iter_prop v p (fun e _ -> l := e :: !l);
  Array.of_list (List.sort_uniq compare !l)

let en = Option.get (Lang.of_name "en")

let snippet_marks () =
  match snippet en "late payment" "Late payment again: a late fee." with
  | text, marks -> Ok (text, marks)
  | exception Search_hook.Unavailable m -> Error m

(* ---- the cases run in a process of their own ---- *)

let find_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = if i + m > n then None else if String.sub s i m = sub then Some i else go (i + 1) in
  go 0

(* the plugin this program carries, its bytes at [sub] (first found) changed to [by], as a file of its own *)
let patched sub by =
  let path, release = Option.get (!Plugin.carried "cepheus_search") in
  let b = Bytes.of_string (In_channel.with_open_bin path In_channel.input_all) in
  release ();
  let out = Filename.temp_file ~temp_dir:tmp "cepheus-search-other" ".cmxs" in
  (match find_sub (Bytes.to_string b) sub with
   | None -> C.fail "the plugin holds no %S" (String.escaped sub)
   | Some i -> Bytes.blit_string by 0 b i (String.length by));
  Out_channel.with_open_bin out (fun oc -> output_bytes oc b);
  out

let none_run () = Atomic.get Search_hook.low = None && Atomic.get Fulltext.impl = None

let child kind args =
  (* refused: nothing mapped when the program carries none; mapped but none of its code run when of another build *)
  let refused ?(opened = false) ~why what (r : (_, string) result) =
    match r with
    | Ok _ -> C.fail "%s: done without the plugin" what
    | Error m ->
      C.check (contains m "needs its plugin cepheus_search") "%s: refused, naming the plugin (%s)" what m;
      C.check (contains m why) "%s: says why (%s)" what m;
      if opened then C.check (none_run ()) "%s: none of its code run" what
      else C.check (not (mapped ())) "%s: nothing mapped" what
  in
  let errs = function Ok x -> Ok x | Error e -> Error (Cepheus.message e) in
  (match kind, args with
   | "missing", [ merged; journal ] ->
     Plugin.carried := (fun _ -> None);
     let why = "this program does not carry it" in
     let db = fork empty in
     let t = notes_db ~searchable:false db in
     C.check (not (mapped ())) "the program started and wrote its notes, nothing mapped";
     refused ~why "a property made searchable" (errs (search db [ (t.p, "en") ]));
     C.check (Result.is_ok (write db [ Add (t.ids.(0), t.p, Text "Paid late, again.") ])) "the database goes on after the refusal";
     refused ~why "a Match" (scores_in (view db) t.p);
     refused ~why "a snippet" (snippet_marks ());
     (* a searchable database made by another process, merged: opened, read; a group and a Match refused *)
     (match open_ merged with
      | Error e -> C.fail "the open of a merged searchable database: %s" (Cepheus.message e)
      | Ok db ->
        let v = view db in
        let p = match Schema.by_name v.schema "invoice/notes" with Some p -> p | None -> -1 in
        let n = ref 0 in
        Store.iter_prop v p (fun _ _ -> incr n);
        C.check (!n = 6) "a merged searchable database: opened, its notes read (%d), nothing mapped %b" !n (not (mapped ()));
        refused ~why "a group of a searchable database" (errs (write db [ Add (-1, p, Text "A late payment.") ]));
        refused ~why "a Match in it" (scores_in (view db) p);
        let n' = ref 0 in
        Store.iter_prop (view db) p (fun _ _ -> incr n');
        C.check (!n' = 6) "its reads go on after the refusals";
        close db);
     (* one whose journal holds its groups: the open needs the analysis *)
     refused ~why "the open of a database whose journal needs it" (errs (open_ journal))
   | "sealed", [] ->
     (* the plugin's file in memory takes no write once made (F_SEAL_WRITE), not even from this process *)
     let path, release = Option.get (!Plugin.carried "cepheus_search") in
     (match
        let fd = Unix.openfile path [ Unix.O_WRONLY; Unix.O_CLOEXEC ] 0 in
        Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> Unix.write_substring fd "x" 0 1)
      with
      | _ -> C.fail "the plugin's file was written"
      | exception Unix.Unix_error (e, call, _) -> C.check true "the plugin's file refuses a write (%s: %s)" call (Unix.error_message e));
     release ();
     let t = notes_db (fork empty) in
     scored "then searched through it" t (view t.db)
   | "three", [] ->
     (* the three plugins the command carries, loaded one after the other in one process: each memfd is its own name to
        the runtime's loader (dlopen knows a library by the name it was opened by: a memfd closed once loaded would
        give its number, so its name, to the next plugin's, taken then for the plugin already loaded) *)
     let t = notes_db (fork empty) in
     scored "searched first" t (view t.db);
     List.iter
       (fun name ->
         match Plugin.ensure name with
         | Ok (), _ -> C.check true "then %s loaded" name
         | Error e, _ -> C.fail "then %s: %s" name (Plugin.message e))
       [ "cepheus_dl"; "cepheus_sparql" ];
     let maps = In_channel.with_open_bin "/proc/self/maps" In_channel.input_all in
     List.iter
       (fun name -> C.check (contains maps ("/memfd:" ^ name ^ " ")) "%s mapped from its own memfd" name)
       [ "cepheus_search"; "cepheus_dl"; "cepheus_sparql" ];
     scored "searched again" t (view t.db)
   | "beside", [] ->
     (* the plugin from a file beside a library, as Cesia's engine loads it (Plugin.beside_of): the file read, checked
        against the digest the library carries, and only the bytes checked loaded (a sealed file in memory); a file
        missing, changed, a FIFO or a folder: refused before anything is mapped *)
     let path, release = Option.get (!Plugin.carried "cepheus_search") in
     let bytes = In_channel.with_open_bin path In_channel.input_all in
     release ();
     let dir = Filename.temp_dir ~temp_dir:tmp "cepheus-beside" "" in
     let lib = dir // "cepheus-1-test.cmxs" and file = dir // "cepheus_search-1-test.cmxs" in
     let digests = [ ("cepheus_search", Digest.BLAKE256.to_hex (Digest.BLAKE256.string bytes)) ] in
     let refused_by what why =
       match Plugin.beside_of lib digests "cepheus_search" with
       | _ -> C.fail "%s: not refused" what
       | exception Plugin.Refused m -> C.check (contains m why) "%s: refused (%s), nothing mapped %b" what m (not (mapped ()))
     in
     C.check (Plugin.beside_of lib digests "cepheus_other" = None) "a plugin whose digest the library does not carry: none";
     refused_by "the file missing" (file ^ " is missing");
     let changed = Bytes.of_string bytes in
     Bytes.set changed 4096 (Char.chr (Char.code bytes.[4096] lxor 1));
     Out_channel.with_open_bin file (fun oc -> output_bytes oc changed);
     refused_by "one byte changed" "is not the plugin cepheus-1-test.cmxs was built with (their BLAKE2 digests differ)";
     Sys.remove file;
     Unix.mkfifo file 0o600;
     refused_by "a FIFO, with no writer" "is not a regular file";
     Sys.remove file;
     Unix.mkdir file 0o700;
     refused_by "a folder" "is not a regular file";
     Unix.rmdir file;
     Out_channel.with_open_bin file (fun oc -> output_string oc bytes);
     Plugin.carried := Plugin.beside_of lib digests;
     let t = notes_db (fork empty) in
     scored "the file as built: searched through it" t (view t.db);
     let maps = In_channel.with_open_bin "/proc/self/maps" In_channel.input_all in
     C.check (mapped () && not (contains maps file)) "the bytes checked mapped, from memory, never the file beside";
     Sys.remove file;
     Unix.rmdir dir
   | "crc", [] -> (
     match List.find_opt (fun (g : Plugin.global) -> g.gname = "Cepheus__Store") (Plugin.ndl_getmap ()) with
     | Some { crc_intf = Some crc; _ } ->
       let by = Bytes.of_string crc in
       Bytes.set by 0 (Char.chr (Char.code crc.[0] lxor 0xff));
       let other = patched crc (Bytes.to_string by) in
       Plugin.carried := (fun _ -> Some (other, ignore));
       let db = fork empty in
       let t = notes_db ~searchable:false db in
       let why = "the interface of Cepheus__Store differs from the program's: it is not of this build of Cepheus" in
       refused ~opened:true ~why "a property made searchable" (errs (search db [ (t.p, "en") ]));
       (* refused before any of its code ran: said again, never loaded twice *)
       Plugin.carried := (fun _ -> C.fail "loaded twice"; None);
       refused ~opened:true ~why:"it is not of this build of Cepheus" "a Match" (scores_in (view db) t.p);
       Sys.remove other
     | _ -> C.fail "the program's map holds no CRC of Cepheus__Store")
   | "magic", [] ->
     let other = patched "Caml1999D037" "Caml1999D036" in
     Plugin.carried := (fun _ -> Some (other, ignore));
     let db = fork empty in
     let t = notes_db ~searchable:false db in
     refused ~opened:true ~why:"made by another OCaml: it is not of this build of Cepheus" "a property made searchable" (errs (search db [ (t.p, "en") ]));
     Sys.remove other
   | "concurrent", [] ->
     let ds = List.init 4 (fun _ -> Domain.spawn (fun () -> let t = notes_db (fork empty) in scores_in (view t.db) t.p = Ok (expected t))) in
     C.check (List.for_all Fun.id (List.map Domain.join ds)) "four domains that search at once: each finds the same scores";
     C.check (mapped ()) "the plugin mapped"
   | "reopen", [ dir ] -> (
     match open_ dir with
     | Error e -> C.fail "open: %s" (Cepheus.message e)
     | Ok db ->
       let v = view db in
       let p = Option.get (Schema.by_name v.schema "invoice/notes") in
       let n = ref 0 in
       Store.iter_prop v p (fun _ _ -> incr n);
       C.check (!n = 6) "its notes read (%d)" !n;
       C.check (not (mapped ())) "the open of a merged searchable database, its notes read: nothing mapped";
       scored "its first Match" { db; p; ids = things v p } v;
       C.check (mapped ()) "the plugin mapped by the first Match";
       close db)
   | "journal", [ dir ] -> (
     match open_ dir with
     | Error e -> C.fail "open: %s" (Cepheus.message e)
     | Ok db ->
       C.check (mapped ()) "the open of a database whose journal holds its searchable groups maps the plugin";
       let v = view db in
       let p = Option.get (Schema.by_name v.schema "invoice/notes") in
       scored "after its open" { db; p; ids = things v p } v;
       close db)
   | "client", [ sock; token; notes_p; a; b ] ->
     (* a client that carries no plugin: the server answers its Match; its follower stops at the searchable groups *)
     Plugin.carried := (fun _ -> None);
     let c = Result.get_ok (Client.connect (Client.Unix_socket sock) token) in
     let db = match Client.open_db c "kb" with Ok db -> db | Error e -> failwith e.message in
     let p = int_of_string notes_p in
     (match Client.find c db ~select:(Wire.Give [| 0; 2 |]) ~extra:[ Question.Match (2, 0, [ (p, 1.) ], "late payment") ]
              ~order:{ Question.Top.keys = [ { col = 1; desc = true } ]; limit = 10; after = None }
              { Query.vars = 2; where = [ { e = Var 0; p; v = Var 1 } ]; ranges = [] } with
      | Ok (_, rows) ->
        let got = List.filter_map (function [| Value.Link e; Value.Money m |] -> Some (e, (m + 500) / 1000) | _ -> None) rows in
        C.check (got = [ (int_of_string a, 1801); (int_of_string b, 1675) ]) "a client carrying no plugin: the server answers its Match, the same scores";
        C.check (Client.local_hub c db = None) "it no longer follows the database, whose groups write a searchable property";
        C.check (not (mapped ())) "nothing mapped in it"
      | Error e -> C.fail "a client carrying no plugin: %s %s" e.code e.message);
     Client.close c
   | k, _ -> C.fail "no case %s" k);
  C.finish ("search_plugin child " ^ kind)

(* ---- the whole test ---- *)

let run_child kind args =
  let out = Filename.temp_file ~temp_dir:tmp "cepheus-search-child" ".txt" in
  let code =
    Sys.command
      (Printf.sprintf "%s > %s 2>&1" (String.concat " " (List.map Filename.quote (Sys.executable_name :: "child" :: kind :: args))) (Filename.quote out))
  in
  let s = In_channel.with_open_bin out In_channel.input_all in
  Sys.remove out;
  String.split_on_char '\n' s |> List.iter (fun l -> if String.starts_with ~prefix:"FAIL" l then print_endline l);
  C.check (code = 0) "in a process of its own, %s: its checks pass (%s)" kind (String.trim s)

let in_process () =
  C.check (not (mapped ())) "at the start, nothing mapped";
  let db = fork empty in
  let t = notes_db ~searchable:false db in
  C.check (List.length (values (view db) t.ids.(2) t.p) = 1) "a text property, its notes written and read";
  C.check (not (mapped ())) "a text property written and read: nothing mapped";
  (* the first group that leaves a searchable property *)
  let rss0 = rss_kb () in
  let t0 = Unix.gettimeofday () in
  let r = search db [ (t.p, "en") ] in
  let s = Unix.gettimeofday () -. t0 in
  C.check (Result.is_ok r) "invoice/notes made searchable through the plugin (%s)" (match r with Ok () -> "ok" | Error e -> Cepheus.message e);
  C.check (mapped ()) "the plugin mapped by the first group that leaves a searchable property";
  C.check (!Search_hook.load_seconds > 0.) "its load timed";
  Printf.printf "the plugin: loaded in %.2f ms, the first group %.2f ms, resident memory %+d KB\n%!" (!Search_hook.load_seconds *. 1000.)
    (s *. 1000.) (rss_kb () - rss0);
  scored "the notes made searchable after their writes" t (view db);
  (match snippet_marks () with
   | Ok (text, marks) -> C.check (text = "Late payment again: a late fee." && List.length marks = 3) "a snippet: the text, its three matched words (%d)" (List.length marks)
   | Error m -> C.fail "a snippet: %s" m);
  (* a second database: the plugin already there, never loaded again *)
  let carried = !Plugin.carried in
  Plugin.carried := (fun _ -> C.fail "loaded twice"; None);
  let t2 = notes_db (fork empty) in
  scored "a second database, searchable before its writes" t2 (view t2.db);
  Plugin.carried := carried

(* ---- a copy of cepheus, serving ---- *)

let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)

let copy src dst perm =
  let b = In_channel.with_open_bin src In_channel.input_all in
  (try Sys.remove dst with Sys_error _ -> ());
  Out_channel.with_open_gen [ Open_wronly; Open_creat; Open_trunc; Open_binary ] 0o600 dst (fun oc -> output_string oc b);
  Unix.chmod dst perm

let wait_ready sock =
  let t0 = Unix.gettimeofday () in
  let rec go () =
    let s = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
    match Unix.connect s (Unix.ADDR_UNIX sock) with
    | () -> Unix.close s
    | exception Unix.Unix_error _ ->
      Unix.close s;
      if Unix.gettimeofday () -. t0 > 30. then failwith "the server did not start";
      Thread.delay 0.005;
      go ()
  in
  go ()

let free_port () =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  let p = match Unix.getsockname s with Unix.ADDR_INET (_, p) -> p | _ -> 0 in
  Unix.close s;
  p

let server base =
  let bin = base // "bin" // "cepheus" in
  Unix.mkdir (base // "bin") 0o755;
  copy main_exe bin 0o755;
  let dir = base // "c" in
  Unix.mkdir dir 0o700;
  Unix.mkdir (dir // "run") 0o700;
  let cfg = dir // "cluster.toml" in
  write_file cfg
    (Printf.sprintf
       "[cluster]\nname = \"search\"\nid = \"cph-c-00000000000000e1\"\nme = \"srv1\"\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:%d\"\n\
        [clients]\nsocket = \"run\"\ndomains = 2\n[storage]\ndata = \"data\"\ncache = \"64M\"\n[[database]]\nname = \"kb\"\n"
       (free_port ()));
  let wtext, whash = Tokens.generate () in
  Tokens.save (dir // "tokens.toml")
    (Tokens.with_tokens Tokens.empty [ { Tokens.name = "w"; hash = whash; databases = [ "kb", Tokens.Write ]; admin = false } ]);
  let sock = dir // "run/.s.cepheus.7400" in
  let pid = Search_serve.start bin cfg in
  wait_ready sock;
  let in_server () = mapped_in (Printf.sprintf "/proc/%d/maps" pid) in
  let c = Result.get_ok (Client.connect (Client.Unix_socket sock) wtext) in
  let fail what (e : Client.error) = failwith (what ^ ": " ^ e.code ^ " " ^ e.message) in
  let props = [ prop "invoice/notes" Ttext ] in
  let db, p = match Client.declare c "kb" props with Ok (db, [ p ]) -> db, p | Ok _ -> failwith "declare" | Error e -> fail "declare" e in
  let r = match Client.write c db (List.mapi (fun i n -> Resolve.Add (-1 - i, p, Text n)) notes) with Ok r -> r | Error e -> fail "notes" e in
  let th k = List.assoc k r.things in
  C.check (not (in_server ())) "the server, its notes written: nothing mapped";
  let db = match Client.declare ~searches:[ ("invoice/notes", "en") ] c "kb" props with Ok (db, _) -> db | Error e -> fail "searchable" e in
  C.check (in_server ()) "invoice/notes made searchable: the plugin mapped in the server";
  let a = th (-6) and b = th (-3) in
  (match Client.find c db ~select:(Wire.Give [| 0; 2 |]) ~extra:[ Question.Match (2, 0, [ (p, 1.) ], "late payment") ]
           ~order:{ Question.Top.keys = [ { col = 1; desc = true } ]; limit = 10; after = None }
           { Query.vars = 2; where = [ { e = Var 0; p; v = Var 1 } ]; ranges = [] } with
   | Ok (_, rows) ->
     let got = List.filter_map (function [| Value.Link e; Value.Money m |] -> Some (e, (m + 500) / 1000) | _ -> None) rows in
     C.check (got = [ (a, 1801); (b, 1675) ]) "a client carrying the plugin: its Match, the same scores";
     C.check (Client.local_hub c db <> None) "it follows the searchable database (its reads here)"
   | Error e -> fail "a Match" e);
  run_child "client" [ sock; wtext; string_of_int p; string_of_int a; string_of_int b ];
  Client.close c;
  ignore (Sys.command (Printf.sprintf "%s stop --config %s > /dev/null 2>&1" (Filename.quote bin) (Filename.quote cfg)));
  ignore (Search_serve.wait pid)

let () =
  match Array.to_list Sys.argv with
  | _ :: "child" :: kind :: args -> child kind args
  | [ _; "cost" ] ->
    (* the plugin's load at the first search: its time, the resident memory it adds, then the group's time *)
    let db = fork empty in
    let t = notes_db ~searchable:false db in
    let rss0 = rss_kb () in
    let t0 = Unix.gettimeofday () in
    let ready = Search_hook.ready () in
    let load = Unix.gettimeofday () -. t0 in
    let rss1 = rss_kb () in
    let t1 = Unix.gettimeofday () in
    let ok = Result.is_ok ready && Result.is_ok (search db [ (t.p, "en") ]) && scores_in (view db) t.p = Ok (expected t) in
    let group = Unix.gettimeofday () -. t1 in
    Printf.printf "{\"load_ms\":%.3f,\"mapped_ms\":%.3f,\"load_rss_kb\":%d,\"group_ms\":%.3f,\"group_rss_kb\":%d,\"ok\":%b}\n" (load *. 1000.)
      (!Search_hook.load_seconds *. 1000.) (rss1 - rss0) (group *. 1000.) (rss_kb () - rss1) ok;
    exit (if ok then 0 else 1)
  | [ _ ] ->
    C.check (Sys.file_exists main_exe) "the command at %s" main_exe;
    in_process ();
    let base = Filename.temp_dir ~temp_dir:tmp "cepheus-search-plugin" "" in
    (* on disk: one searchable database merged, one whose journal holds its groups *)
    let merged = base // "merged" and journal = base // "journal" in
    (match open_ merged with
     | Error e -> C.fail "open: %s" (Cepheus.message e)
     | Ok db ->
       let t = notes_db db in
       scored "on disk" t (view db);
       C.check (Result.is_ok (snapshot db)) "merged";
       close db);
    (match open_ journal with
     | Error e -> C.fail "open: %s" (Cepheus.message e)
     | Ok db -> ignore (notes_db db); close db);
    run_child "reopen" [ merged ];
    run_child "journal" [ journal ];
    run_child "concurrent" [];
    run_child "missing" [ merged; journal ];
    List.iter (fun k -> run_child k []) [ "sealed"; "crc"; "magic"; "three"; "beside" ];
    Unix.mkdir (base // "server") 0o755;
    server (base // "server");
    C.rmrf base;
    C.finish "search_plugin"
  | _ -> prerr_endline "search_plugin.exe"; exit 2
