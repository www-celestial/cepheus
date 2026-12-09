(* Erasure end to end, on two real servers: srv1 a primary, srv2 its replica (mutual TLS on loopback), with
   [storage] erase_within = 0 (an erasure compacted at the next tick). A program writes a person (a name, a mail, a
   file they own, a document of theirs that a link with on_delete cascade ties to them) among others, srv2 copies the
   database, the program erases the person; then:
   - on both servers the person and their document have no fact, the others keep theirs;
   - the file's bytes no longer load on srv1 (their owner's vault key destroyed);
   - no file of srv1's database directory, of srv2's, nor of a backup taken after holds a byte of the person's texts;
   - the backup restores, and its copy holds the others' facts.

     erase_server.exe DIR *)

open Cepheus
open Cepheus_server
module C = Check

let bin = Filename.concat (Filename.dirname (Filename.dirname Sys.executable_name)) "bin/main.exe"
let run args = Sys.command (String.concat " " (List.map Filename.quote (bin :: args)) ^ " > /dev/null 2>&1")
let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)

let wait_for what f =
  let t0 = Unix.gettimeofday () in
  let rec go () = if f () then () else if Unix.gettimeofday () -. t0 > 60. then failwith ("timed out: " ^ what) else (Thread.delay 0.05; go ()) in
  go ()

let wait_socket sock =
  wait_for "the server's socket" (fun () ->
      let s = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
      let ok = match Unix.connect s (Unix.ADDR_UNIX sock) with () -> true | exception Unix.Unix_error _ -> false in
      Unix.close s;
      ok)

let rec files d = if Sys.is_directory d then List.concat_map (fun n -> files (Filename.concat d n)) (Array.to_list (Sys.readdir d)) else [ d ]

let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error _ -> ""

let contains hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  go 0

(* the files under [d] that hold one of [ss] *)
let holding d ss = List.filter (fun f -> let b = read f in List.exists (contains b) ss) (files d)

let secrets = [ "Zebulon Quixotic"; "zq-secret@example.org"; "zebulon-passport.pdf"; "a note about Zebulon" ]

let () =
  let dir = match Sys.argv with [| _; d |] -> d | _ -> prerr_endline "erase_server.exe DIR"; exit 2 in
  C.rmrf dir;
  Unix.mkdir dir 0o700;
  let ca = Filename.concat dir "ca" in
  C.check (run [ "cluster"; "init"; "er"; "--dir"; ca ] = 0) "cluster init";
  C.check (run [ "cluster"; "cert"; "srv2"; "--dir"; ca ] = 0) "cluster cert srv2";
  let id = String.trim (List.hd (List.filter (fun l -> String.length l > 5 && String.sub l 0 5 = "id = ") (String.split_on_char '\n' (In_channel.with_open_bin (Filename.concat ca "cluster.toml") In_channel.input_all)))) in
  let id = String.sub id 6 (String.length id - 7) in
  let base = 20000 + (Unix.getpid () mod 15000) in
  let config me =
    let d = Filename.concat dir me in
    Unix.mkdir d 0o700;
    Unix.mkdir (Filename.concat d "run") 0o700;
    let f = Filename.concat d "cluster.toml" in
    write_file f
      (Printf.sprintf
         "[cluster]\nname = \"er\"\nid = %S\nme = %S\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:%d\"\n[[peer]]\nname = \"srv2\"\naddress = \"127.0.0.1:%d\"\n\
          [clients]\nsocket = \"run\"\ndomains = 1\n[tls]\nca = \"%s/ca.pem\"\ncert = \"%s/%s.pem\"\nkey = \"%s/%s.key\"\n\
          [storage]\ndata = \"data\"\ncache = \"64M\"\nerase_within = 0\n[[database]]\nname = \"main\"\n"
         id me base (base + 1) ca ca me ca me);
    f
  in
  let cfg1 = config "srv1" and cfg2 = config "srv2" in
  let data me = Filename.concat dir (me ^ "/data/main") in
  let wtext, whash = Tokens.generate () and atext, ahash = Tokens.generate () in
  let toks = Tokens.with_tokens Tokens.empty
      [ { Tokens.name = "w"; hash = whash; databases = [ "main", Tokens.Write ]; admin = false };
        { Tokens.name = "a"; hash = ahash; databases = []; admin = true } ] in
  List.iter (fun c -> Tokens.save (Filename.concat (Filename.dirname c) "tokens.toml") toks) [ cfg1; cfg2 ];
  let sock me = Filename.concat dir (me ^ "/run/.s.cepheus.7400") in
  let status me =
    match Client.connect (Client.Unix_socket (sock me)) atext with
    | Error m -> failwith m
    | Ok c -> Fun.protect ~finally:(fun () -> Client.close c) (fun () -> match Client.status c with Ok l -> l | Error e -> failwith e.message)
  in
  let group me = int_of_string (match List.assoc_opt "database.main.group" (status me) with Some v -> v | None -> "0") in
  let pid1 = Serve.start bin cfg1 in
  wait_socket (sock "srv1");
  let w = Result.get_ok (Client.connect (Client.Unix_socket (sock "srv1")) wtext) in
  let mdb, ps =
    match
      Client.declare w "main" ~links:[ ("doc/Owner", { Schema.kind = "person"; on_delete = Schema.Cascade }) ]
        [ prop "person/name" Ttext; prop "person/mail" Ttext; prop "doc/Name" Ttext; prop "doc/Size" Tint; prop "doc/Type" Ttext;
          prop "doc/Owner" Tlink; prop "doc/Content" Ttext; prop "note/text" Ttext; prop "k" Tint; prop "pic/Name" Ttext; prop "pic/Size" Tint;
          prop "pic/Type" Ttext; prop "pic/Owner" Tlink; prop "pic/Content" Ttext ]
    with
    | Ok (db, ps) -> db, ps
    | Error e -> failwith ("declare: " ^ e.message)
  in
  let[@warning "-8"] [ pname; pmail; _; _; _; _; pcontent; ptext; pk; _; _; _; _; pic_content ] = ps in
  let write ops = match Client.write w mdb ops with Ok r -> r | Error e -> failwith (e.code ^ " " ^ e.message) in
  let r = write [ Resolve.Add (-1, pname, Text "Alice Keeper"); Resolve.Add (-1, pmail, Text "alice@keep.example");
                  Resolve.Add (-2, pname, Text "Zebulon Quixotic"); Resolve.Add (-2, pmail, Text "zq-secret@example.org") ] in
  let alice = List.assoc (-1) r.things and zeb = List.assoc (-2) r.things in
  let note = List.assoc (-1) (write [ Resolve.Add (-1, ptext, Text "a note about Zebulon") ]).things in
  let data_bytes = String.init 5000 (fun i -> Char.chr (65 + (i mod 26))) in
  let doc =
    match Client.put w mdb ~kind:"doc" ~name:"zebulon-passport.pdf" ~owner:zeb data_bytes with
    | Ok r -> List.assoc (-1) r.things
    | Error e -> failwith ("put: " ^ e.code ^ " " ^ e.message)
  in
  C.check (match Client.load w mdb ~thing:doc ~prop:pcontent () with Ok s -> s = data_bytes | Error _ -> false) "the file loads before";
  (* a file of theirs in a kind no link ties to them: its facts stay, its bytes are sealed by their key *)
  let pic =
    match Client.put w mdb ~kind:"pic" ~name:"a picture" ~owner:zeb data_bytes with
    | Ok r -> List.assoc (-1) r.things
    | Error e -> failwith ("put: " ^ e.code ^ " " ^ e.message)
  in
  for i = 1 to 50 do ignore (write [ Resolve.Add (-1, pk, Int i) ]) done;
  (* the replica copies the database, and the files with srv1's vault.key beside its cluster.toml *)
  C.check (run [ "replicate"; "srv1"; "--config"; cfg2 ] = 0) "cepheus replicate srv1";
  let key2 = Filename.concat (Filename.dirname cfg2) "vault.key" in
  write_file key2 (In_channel.with_open_bin (Filename.concat (Filename.dirname cfg1) "vault.key") In_channel.input_all);
  Unix.chmod key2 0o600;
  let pid2 = Serve.start bin cfg2 in
  wait_socket (sock "srv2");
  wait_for "the replica copies" (fun () -> group "srv2" = group "srv1");
  C.check (holding (data "srv2") [ "Zebulon Quixotic" ] <> []) "the replica's files hold the person before";
  let load_at me thing prop =
    let c = Result.get_ok (Client.connect (Client.Unix_socket (sock me)) wtext) in
    let db = Result.get_ok (Client.open_db c "main") in
    let r = Client.load c db ~thing ~prop () in
    Client.close c;
    r
  in
  C.check (load_at "srv2" pic pic_content = Ok data_bytes) "the replica took the picture and loads it before";
  (* the erasure: the person, and their document (cascade); the note is another kind's thing, erased apart *)
  let g = (match Client.write w mdb ~why:"a request to be forgotten" [ Resolve.Erase (zeb, "person"); Resolve.Erase (note, "note") ] with
           | Ok r -> r.group
           | Error e -> failwith ("erase: " ^ e.code ^ " " ^ e.message)) in
  ignore (write [ Resolve.Add (-1, pk, Int 1000) ]);
  wait_for "the replica applies the erasure" (fun () -> group "srv2" = group "srv1");
  C.check (g > 0) "the erasure is group %d" g;
  let facts me thing =
    let c = Result.get_ok (Client.connect (Client.Unix_socket (sock me)) wtext) in
    let db = Result.get_ok (Client.open_db c "main") in
    let r = match Client.get c db thing with Ok (_, fs) -> fs | Error e -> failwith e.message in
    Client.close c;
    r
  in
  List.iter
    (fun me ->
      C.check (facts me zeb = [] && facts me doc = [] && facts me note = []) "%s: the person, their document and the note have no fact" me;
      C.check (facts me alice <> []) "%s: the others keep theirs" me)
    [ "srv1"; "srv2" ];
  C.check (match Client.load w mdb ~thing:doc ~prop:pcontent () with Ok _ -> false | Error _ -> true) "the document's bytes no longer load";
  C.check (facts "srv1" pic <> []) "the picture of another kind keeps its facts";
  wait_for "the vault key of the person goes" (fun () -> match Client.load w mdb ~thing:pic ~prop:pic_content () with Ok _ -> false | Error _ -> true);
  C.check true "the picture's bytes no longer load: their owner's vault key is erased";
  wait_for "the replica's vault key of the person goes" (fun () -> match load_at "srv2" pic pic_content with Ok _ -> false | Error _ -> true);
  C.check true "on the replica too";
  (* the compaction, at the next tick of each server *)
  wait_for "the primary compacts" (fun () -> holding (data "srv1") secrets = []);
  C.check true "no file of the primary's database holds the person's texts";
  wait_for "the replica compacts" (fun () -> holding (data "srv2") secrets = []);
  C.check true "no file of the replica's database holds the person's texts";
  C.check (holding (data "srv1") [ "Alice Keeper" ] <> [] && holding (data "srv2") [ "Alice Keeper" ] <> []) "the others' texts stay on both";
  (* a backup taken after *)
  let dest = Filename.concat dir "backup" in
  C.check (run [ "backup"; "--config"; cfg1; dest ] = 0) "cepheus backup of the primary";
  C.check (holding dest secrets = []) "no file of the backup holds the person's texts: %s" (String.concat ", " (holding dest secrets));
  let folder = List.find (fun n -> n <> "cepheus-backup.lock") (Array.to_list (Sys.readdir dest)) in
  let restored = Filename.concat dir "restored" in
  C.check (run [ "restore"; Filename.concat (Filename.concat dest folder) "main"; restored ] = 0) "the backup restores";
  (match Cepheus.open_ restored with
   | Error e -> C.fail "the restored copy: %s" (Cepheus.message e)
   | Ok d ->
     let v = Cepheus.view d in
     C.check (Cepheus.get v zeb = [] && Cepheus.get v alice <> []) "the restored copy: the person erased, the others there";
     Cepheus.close d);
  Client.close w;
  List.iter (fun pid -> Unix.kill pid Sys.sigterm; ignore (Serve.wait pid)) [ pid2; pid1 ];
  C.check (holding (data "srv1") secrets = [] && holding (data "srv2") secrets = []) "after the stops, still none";
  C.finish "erase_server"
