(* The EL reasoner as a plugin (src/el_hook.ml): this program does not link the reasoner (the library cepheus_dl), so it
   reasons through lib/cepheus/cepheus_dl.cmxs, found from its own file, as `cepheus serve` does.
     - a program that does not classify never maps the plugin: groups with OWL 2 RL's rules, the reasoner's vocabulary
       and an ontology without its rule, the open of a database whose reasoner is on, its derived facts read;
     - the first group that needs it maps it, once, the same answers as the linked reasoner; four domains that need it
       at once load it once, and agree;
     - copies of this program in folders laid out as an install (PREFIX/bin/, PREFIX/lib/cepheus/): the plugin
       missing (the program starts and writes; the group that defines the reasoner is refused, saying where it looked;
       the plugin installed then is taken at the next group), writable by everyone, in a folder writable by everyone
       (refused, never mapped), of another build (an interface's CRC changed: refused, never run), of another OCaml
       (its magic number);
     - a copy of `cepheus` (bin/main.exe) installed so, serving a database: the definition of the reasoner refused
       while the plugin is missing, the server going on; the plugin installed, the reasoner defined, the server
       classifies.
     dl_plugin.exe                 the whole test
     dl_plugin.exe child KIND ...  one case, in a copy of this program
     dl_plugin.exe cost            the plugin's load at a first classify: its time and memory, as JSON *)

open Cepheus
open Cepheus_server
module C = Check

let ( // ) = Filename.concat
let up = Filename.dirname (Filename.dirname (Unix.realpath Sys.executable_name))
(* the build's plugin; a copy of this program is given its path *)
let built = ref (up // "lib" // "cepheus" // "cepheus_dl.cmxs")
let main_exe = up // "bin" // "main.exe"
let tmp = match Sys.getenv_opt "CEPHEUS_TMP" with Some d -> d | None -> Filename.get_temp_dir_name ()

let contains s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

(* is the plugin's file mapped into this process *)
let mapped () =
  if not (Sys.file_exists "/proc/self/maps") then false
  else contains (In_channel.with_open_bin "/proc/self/maps" In_channel.input_all) "cepheus_dl.cmxs"

let rss_kb () =
  let l = In_channel.with_open_bin "/proc/self/status" In_channel.input_lines in
  match List.find_opt (fun l -> String.starts_with ~prefix:"VmRSS:" l) l with
  | Some l -> Scanf.sscanf l "VmRSS: %d" Fun.id
  | None -> 0

let copy src dst perm =
  let b = In_channel.with_open_bin src In_channel.input_all in
  (try Sys.remove dst with Sys_error _ -> ());
  Out_channel.with_open_gen [ Open_wronly; Open_creat; Open_trunc; Open_binary ] 0o600 dst (fun oc -> output_string oc b);
  Unix.chmod dst perm

let rec mkdirs d perm =
  if not (Sys.file_exists d) then begin
    mkdirs (Filename.dirname d) perm;
    Unix.mkdir d perm;
    Unix.chmod d perm
  end

(* ---- the reasoner's first ontology (docs/book/reasoner.md) ---- *)

type onto = { d : Dl.t; c : string -> int }

let ontology db =
  let d = Result.get_ok (Dl.setup db) in
  let o = d.owl in
  let[@warning "-8"] (Ok [ label; site; part_of ]) =
    declare db [ prop "med/label" Ttext; prop ~many:true "med/findingSite" Tlink; prop ~many:true "med/partOf" Tlink ]
  in
  let names = [ "Heart"; "Organ"; "Endocardium"; "Disease"; "Inflammation"; "HeartDisease"; "Endocarditis" ] in
  let r = Result.get_ok (write db (List.mapi (fun i n -> Add (-(i + 1), label, Text n)) names)) in
  let c n = thing r (-(1 + Option.get (List.find_index (( = ) n) names))) in
  ignore
    (Result.get_ok
       (write db
          [ Add (c "Heart", o.sub_class_of, Link (c "Organ")); Add (c "Inflammation", o.sub_class_of, Link (c "Disease"));
            Add (-1, o.on_property, Link part_of); Add (-1, o.some_values_from, Link (c "Heart"));
            Add (c "Endocardium", o.sub_class_of, Link (-1));
            Add (-2, o.on_property, Link site); Add (-2, o.some_values_from, Link (c "Heart"));
            Add (-3, o.intersection_of, Link (c "Disease")); Add (-3, o.intersection_of, Link (-2));
            Add (c "HeartDisease", o.equivalent_class, Link (-3));
            Add (-4, o.on_property, Link site); Add (-4, o.some_values_from, Link (c "Endocardium"));
            Add (c "Endocarditis", o.sub_class_of, Link (c "Inflammation")); Add (c "Endocarditis", o.sub_class_of, Link (-4));
            Add (-5, o.property, Link part_of); Add (-5, o.transitive, Bool true);
            Add (-6, o.chain_of, Link site); Add (-6, o.first, Link site); Add (-6, o.second, Link part_of) ]));
  { d; c }

let classified db t =
  let v = view db in
  List.sort compare (List.map (function Link y -> y | _ -> -1) (values v (t.c "Endocarditis") t.d.sub_class_of))
  = List.sort compare [ t.c "Disease"; t.c "HeartDisease"; t.c "Inflammation" ]

let message = function Ok _ -> "ok" | Error e -> Cepheus.message e

(* ---- the cases run in a copy of this program ---- *)

(* the program's globals map (src/plugin.ml), for the CRC of an interface the plugin was compiled against *)
type global = { gname : string; crc_intf : string option; crc_impl : string option; syms : string list }

external getmap : unit -> global list = "caml_natdynlink_getmap"

let find_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = if i + m > n then None else if String.sub s i m = sub then Some i else go (i + 1) in
  go 0

(* the plugin copied to its place, its bytes at [sub] (first found) changed to [by] *)
let patched place sub by =
  let b = Bytes.of_string (In_channel.with_open_bin !built In_channel.input_all) in
  match find_sub (Bytes.to_string b) sub with
  | None -> C.fail "the plugin holds no %S" (String.escaped sub)
  | Some i ->
    Bytes.blit_string by 0 b i (String.length by);
    Out_channel.with_open_gen [ Open_wronly; Open_creat; Open_trunc; Open_binary ] 0o600 place (fun oc -> output_bytes oc b);
    Unix.chmod place 0o644

let child kind =
  let place = up // "lib" // "cepheus" // "cepheus_dl.cmxs" in
  let db = fork empty in
  let t = ontology db in
  (* refused: never mapped when the file is not trusted; mapped but none of its code run when it is of another build *)
  let refused ?(opened = false) what r =
    match r with
    | Ok _ -> C.fail "%s: the reasoner defined" what
    | Error e ->
      let m = Cepheus.message e in
      C.check (contains m "needs its plugin cepheus_dl.cmxs" && contains m (up // "lib")) "%s: refused, naming the plugin and its place (%s)" what m;
      C.check (contains m what) "%s: says why (%s)" what m;
      if opened then C.check (Atomic.get El_hook.impl = None) "%s: none of its code run" what
      else C.check (not (mapped ())) "%s: nothing mapped" what
  in
  let defined what =
    let r = define db [ Dl.el t.d ] in
    C.check (Result.is_ok r) "%s: the reasoner defined (%s)" what (message r);
    C.check (classified db t) "%s: classified" what
  in
  (match kind with
   | "missing" ->
     C.check (not (mapped ())) "the program started and wrote its groups, nothing mapped";
     refused "missing" (define db [ Dl.el t.d ]);
     C.check (Result.is_ok (write db [ Add (t.c "Heart", t.d.owl.sub_class_of, Link (t.c "Organ")) ])) "the database goes on after the refusal";
     (* installed now: the next group takes it *)
     mkdirs (Filename.dirname place) 0o755;
     copy !built place 0o644;
     defined "installed after the start"
   | "everyone" ->
     mkdirs (Filename.dirname place) 0o755;
     copy !built place 0o666;
     refused "writable by everyone" (define db [ Dl.el t.d ]);
     Unix.chmod place 0o644;
     defined "made not writable by everyone"
   | "folder" ->
     mkdirs (Filename.dirname place) 0o755;
     copy !built place 0o644;
     Unix.chmod (Filename.dirname place) 0o777;
     refused "is writable by everyone" (define db [ Dl.el t.d ]);
     Unix.chmod (Filename.dirname place) 0o755;
     Unix.chmod (Filename.dirname (Filename.dirname place)) 0o777;
     refused "is writable by everyone (mode 777)" (define db [ Dl.el t.d ]);
     (* the sticky bit, as /tmp: no one may rename or remove what another made *)
     Unix.chmod (Filename.dirname (Filename.dirname place)) 0o1777;
     defined "a folder above it sticky"
   | "crc" -> (
     mkdirs (Filename.dirname place) 0o755;
     match List.find_opt (fun g -> g.gname = "Cepheus__Store") (getmap ()) with
     | Some { crc_intf = Some crc; _ } ->
       let by = Bytes.of_string crc in
       Bytes.set by 0 (Char.chr (Char.code crc.[0] lxor 0xff));
       patched place crc (Bytes.to_string by);
       refused ~opened:true "the interface of Cepheus__Store differs from the program's: it is not of this build of Cepheus" (define db [ Dl.el t.d ]);
       (* refused before any of its code ran: said again, never mapped twice *)
       copy !built place 0o644;
       refused ~opened:true "it is not of this build of Cepheus" (define db [ Dl.el t.d ])
     | _ -> C.fail "the program's map holds no CRC of Cepheus__Store")
   | "magic" ->
     mkdirs (Filename.dirname place) 0o755;
     patched place "Caml1999D037" "Caml1999D036";
     refused ~opened:true "made by another OCaml: it is not of this build of Cepheus" (define db [ Dl.el t.d ])
   | k -> C.fail "no case %s" k);
  ignore t;
  C.finish ("dl_plugin child " ^ kind)

(* ---- the whole test ---- *)

let run_child prefix kind =
  let exe = prefix // "bin" // "dl_plugin.exe" in
  mkdirs (Filename.dirname exe) 0o755;
  copy Sys.executable_name exe 0o755;
  let out = prefix // "out.txt" in
  let code = Sys.command (Printf.sprintf "%s child %s %s > %s 2>&1" (Filename.quote exe) kind (Filename.quote !built) (Filename.quote out)) in
  let s = In_channel.with_open_bin out In_channel.input_all in
  String.split_on_char '\n' s |> List.iter (fun l -> if String.starts_with ~prefix:"FAIL" l then print_endline l);
  C.check (code = 0) "a copy of the program, the plugin %s: its checks pass (%s)" kind (String.trim s)

let in_process () =
  C.check (not (mapped ())) "at the start, nothing mapped";
  (* OWL 2 RL's rules, the reasoner's vocabulary and an ontology: no group needs the reasoner *)
  let db = fork empty in
  let o = Result.get_ok (Owl.setup db) in
  ignore (Result.get_ok (define db (Owl.rl o)));
  let t = ontology db in
  C.check (not (mapped ())) "OWL 2 RL's rules, the vocabulary and an ontology: nothing mapped";
  (* the first group that needs it *)
  let rss0 = rss_kb () in
  let t0 = Unix.gettimeofday () in
  let r = define db [ Dl.el t.d ] in
  let s = Unix.gettimeofday () -. t0 in
  C.check (Result.is_ok r) "the reasoner defined through its plugin (%s)" (message r);
  C.check (mapped ()) "the plugin mapped by the first group that needs it";
  C.check (classified db t) "Endocarditis: Disease, HeartDisease, Inflammation";
  C.check (!El_hook.load_seconds > 0.) "its load timed";
  Printf.printf "the plugin: loaded in %.2f ms, the first group %.2f ms, resident memory %+d KB\n%!" (!El_hook.load_seconds *. 1000.) (s *. 1000.)
    (rss_kb () - rss0);
  (match why (view db) (t.c "Endocarditis") t.d.sub_class_of (Link (t.c "HeartDisease")) with
   | Some (By { rule = "dl/el"; from; _ }) -> C.check (from <> []) "why: a justification of %d facts, through the plugin" (List.length from)
   | _ -> C.fail "why: no proof by dl/el");
  (* a second database: the plugin already there *)
  let db2 = fork empty in
  let t2 = ontology db2 in
  C.check (Result.is_ok (define db2 [ Dl.el t2.d ]) && classified db2 t2) "a second database classified, the plugin loaded once"

(* a database on disk whose reasoner is on, opened by a new process: its open and its reads map nothing *)
let reopen dir =
  match open_ dir with
  | Error e -> C.fail "open: %s" (Cepheus.message e)
  | Ok db ->
    let v = view db in
    let n = match Schema.by_name v.schema "dl/SubClassOf" with Some p -> let k = ref 0 in Store.iter_prop v p (fun _ _ -> incr k); !k | None -> 0 in
    C.check (n > 0) "its reasoner's facts read (%d)" n;
    C.check (not (mapped ())) "the open of a database whose reasoner is on, its derived facts read: nothing mapped";
    close db

let concurrent () =
  let ds = List.init 4 (fun _ -> Domain.spawn (fun () -> let db = fork empty in let t = ontology db in Result.is_ok (define db [ Dl.el t.d ]) && classified db t)) in
  let ok = List.map Domain.join ds in
  C.check (List.for_all Fun.id ok) "four domains that need the reasoner at once: each classified";
  C.check (mapped ()) "the plugin mapped"

(* ---- a copy of cepheus installed, serving ---- *)

let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)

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

let server prefix =
  let bin = prefix // "bin" // "cepheus" in
  mkdirs (Filename.dirname bin) 0o755;
  copy main_exe bin 0o755;
  let place = prefix // "lib" // "cepheus" // "cepheus_dl.cmxs" in
  let dir = prefix // "c" in
  Unix.mkdir dir 0o700;
  Unix.mkdir (dir // "run") 0o700;
  let cfg = dir // "cluster.toml" in
  write_file cfg
    (Printf.sprintf
       "[cluster]\nname = \"dl\"\nid = \"cph-c-00000000000000d1\"\nme = \"srv1\"\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:%d\"\n\
        [clients]\nsocket = \"run\"\ndomains = 2\n[storage]\ndata = \"data\"\ncache = \"64M\"\n[[database]]\nname = \"kb\"\n"
       (free_port ()));
  let wtext, whash = Tokens.generate () in
  Tokens.save (dir // "tokens.toml")
    (Tokens.with_tokens Tokens.empty [ { Tokens.name = "w"; hash = whash; databases = [ "kb", Tokens.Write ]; admin = false } ]);
  let sock = dir // "run/.s.cepheus.7400" in
  let pid = Serve.start bin cfg in
  wait_ready sock;
  let c = Result.get_ok (Client.connect (Client.Unix_socket sock) wtext) in
  let props = List.map (fun (n, typ, many, unique) -> prop ~many ~unique n typ) (Owl.vocabulary @ Dl.vocabulary) in
  let props = props @ [ prop "t/label" Ttext; prop ~many:true "t/r" Tlink ] in
  let db, ids = Result.get_ok (Client.declare c "kb" props) in
  let id n = List.assoc n (List.combine (List.map (fun (p : Schema.prop) -> p.name) props) ids) in
  let ok what = function Ok (r : Engine.receipt) -> r | Error (e : Client.error) -> failwith (what ^ ": " ^ e.code ^ " " ^ e.message) in
  let r =
    ok "things"
      (Client.write c db
         [ Resolve.Add (-1, id "owl/Builtin", Text "Thing"); Add (-2, id "owl/Builtin", Text "Nothing"); Add (-3, id "t/label", Text "A");
           Add (-4, id "t/label", Text "B"); Add (-5, id "t/label", Text "C"); Add (-6, id "t/label", Text "D") ])
  in
  let th k = List.assoc k r.things in
  let thing_ = th (-1) and a = th (-3) and b = th (-4) and c_ = th (-5) and d = th (-6) in
  (* A ⊑ B, B ⊑ ∃r.C, D ≡ ∃r.C: A ⊑ D and B ⊑ D *)
  ignore
    (ok "axioms"
       (Client.write c db
          [ Resolve.Add (a, id "owl/SubClassOf", Link b); Add (-1, id "owl/OnProperty", Link (id "t/r")); Add (-1, id "owl/SomeValuesFrom", Link c_);
            Add (b, id "owl/SubClassOf", Link (-1)); Add (-2, id "owl/OnProperty", Link (id "t/r")); Add (-2, id "owl/SomeValuesFrom", Link c_);
            Add (d, id "owl/EquivalentClass", Link (-2)) ]));
  let rid = List.fold_left max 0 ids + 1 in
  let el : Rules.t = { name = "dl/el"; vars = 0; where = []; ranges = []; head = Give { e = Thing thing_; p = id "dl/Reasoner"; v = Val (Text "el") } } in
  let define () = Client.write c db [ Resolve.Expect (rid, Schema.p_name, None); Add (rid, Schema.p_name, Text "dl/el"); Add (rid, Schema.p_rule, Text (Rules.to_text el)) ] in
  (match define () with
   | Ok _ -> C.fail "the server defined the reasoner without its plugin"
   | Error e ->
     C.check (contains e.message "needs its plugin cepheus_dl.cmxs" && contains e.message place && contains e.message "missing")
       "the server, its plugin missing: the reasoner's definition refused, naming its place (%s %s)" e.code e.message);
  C.check (Result.is_ok (Client.write c db [ Resolve.Add (-1, id "t/label", Text "E") ])) "the server goes on";
  mkdirs (Filename.dirname place) 0o755;
  copy !built place 0o644;
  (match define () with
   | Ok _ -> C.check true "the plugin installed: the reasoner defined"
   | Error e -> C.fail "the plugin installed: %s %s" e.code e.message);
  let subs x = match Client.get c db x with Ok (_, f) -> List.filter_map (fun (p, (v : Value.t)) -> match v with Link y when p = id "dl/SubClassOf" -> Some y | _ -> None) f | Error _ -> [] in
  let t0 = Unix.gettimeofday () in
  while List.sort compare (subs a) <> List.sort compare [ b; d ] && Unix.gettimeofday () -. t0 < 30. do Thread.delay 0.01 done;
  C.check (List.sort compare (subs a) = List.sort compare [ b; d ]) "the server classified: A ⊑ B, A ⊑ D";
  C.check (subs b = [ d ]) "B ⊑ D";
  Client.close c;
  ignore (Sys.command (Printf.sprintf "%s stop --config %s > /dev/null 2>&1" (Filename.quote bin) (Filename.quote cfg)));
  ignore (Serve.wait pid)

let () =
  match Array.to_list Sys.argv with
  | [ _; "child"; kind; b ] -> built := b; child kind
  | [ _; "concurrent" ] -> concurrent (); C.finish "dl_plugin concurrent"
  | [ _; "reopen"; dir ] -> reopen dir; C.finish "dl_plugin reopen"
  | [ _; "cost" ] ->
    (* the plugin's load at the first classify: its time, the resident memory it adds, then the group's time *)
    let db = fork empty in
    let t = ontology db in
    let rss0 = rss_kb () in
    let t0 = Unix.gettimeofday () in
    ignore (El_hook.get ());
    let load = Unix.gettimeofday () -. t0 in
    let rss1 = rss_kb () in
    let t1 = Unix.gettimeofday () in
    let ok = Result.is_ok (define db [ Dl.el t.d ]) && classified db t in
    let group = Unix.gettimeofday () -. t1 in
    Printf.printf "{\"load_ms\":%.3f,\"mapped_ms\":%.3f,\"load_rss_kb\":%d,\"group_ms\":%.3f,\"group_rss_kb\":%d,\"ok\":%b}\n" (load *. 1000.)
      (!El_hook.load_seconds *. 1000.) (rss1 - rss0) (group *. 1000.) (rss_kb () - rss1) ok;
    exit (if ok then 0 else 1)
  | [ _ ] ->
    C.check (Sys.file_exists !built) "the build's plugin at %s" !built;
    in_process ();
    let base = Filename.temp_dir ~temp_dir:tmp "cepheus-dl-plugin" "" in
    (* a database on disk, its reasoner on, then opened by another process *)
    let dir = base // "db" in
    (match open_ dir with
     | Error e -> C.fail "open: %s" (Cepheus.message e)
     | Ok db ->
       let t = ontology db in
       C.check (Result.is_ok (define db [ Dl.el t.d ]) && classified db t) "on disk: classified";
       close db);
    let self k args = Sys.command (String.concat " " (List.map Filename.quote (Sys.executable_name :: k :: args))) in
    C.check (self "reopen" [ dir ] = 0) "another process: the open of a database whose reasoner is on maps nothing";
    C.check (self "concurrent" [] = 0) "another process: four domains load the plugin once";
    List.iter (fun k -> run_child (base // k) k) [ "missing"; "everyone"; "folder"; "crc"; "magic" ];
    server (base // "server");
    C.rmrf base;
    C.finish "dl_plugin"
  | _ -> prerr_endline "dl_plugin.exe"; exit 2
