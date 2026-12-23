(* The vault keys of erased things, on a real server: an erasure destroys only a key that existed when it was applied.
   Three things own files or will: Zeb, erased in one kind before he owns a file; Carl, erased whole, then written again
   under the same number; Bob, who owns a file when he is erased in one kind. Then Zeb and Carl get their first file, and
   the erasure is told again: by the compaction of the running server, by a kill and a start, by a clean stop and a
   start. Their files load, Alice's too; Bob's never again.
   Then an unreadable vault.key with an erasure waiting (the server starts, says why, the erasure waits), and, with OLD
   (the cepheus of another version), databases that go from one to the other and back.

     erase_keys_server.exe DIR [OLD] *)

open Cepheus
open Cepheus_server
module C = Check

let dir, old = match Sys.argv with [| _; d |] -> d, None | [| _; d; o |] -> d, Some o | _ -> prerr_endline "erase_keys_server.exe DIR [OLD]"; exit 2
let bin =
  match Sys.getenv_opt "CEPHEUS_BIN" with
  | Some b -> b
  | None -> Filename.concat (Filename.dirname (Filename.dirname Sys.executable_name)) "bin/main.exe"

let run args = Sys.command (String.concat " " (List.map Filename.quote (bin :: args)) ^ " > /dev/null 2>&1")
let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)
let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error _ -> ""

let contains hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  go 0

let wait_for what f =
  let t0 = Unix.gettimeofday () in
  let rec go () = if f () then () else if Unix.gettimeofday () -. t0 > 60. then failwith ("timed out: " ^ what) else (Thread.delay 0.05; go ()) in
  go ()

type server = { cfg : string; sock : string; tok : string; d : string }

let count = ref 0

(* a server's folder: its certificates, its configuration, a token *)
let make ~within =
  incr count;
  let d = Printf.sprintf "%s/s%d" dir !count in
  Unix.mkdir d 0o700;
  let ca = d ^ "/ca" in
  if run [ "cluster"; "init"; "er"; "--dir"; ca ] <> 0 then failwith "cluster init";
  let id =
    List.find_map
      (fun l -> if String.starts_with ~prefix:"id = " l then Some (String.sub l 5 (String.length l - 5)) else None)
      (String.split_on_char '\n' (read (ca ^ "/cluster.toml")))
    |> Option.get
  in
  Unix.mkdir (d ^ "/run") 0o700;
  write_file (d ^ "/cluster.toml")
    (Printf.sprintf
       "[cluster]\nname = \"er\"\nid = %s\nme = \"srv1\"\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:%d\"\n[clients]\nsocket = \"run\"\n\
        domains = 1\n[tls]\nca = \"%s/ca.pem\"\ncert = \"%s/srv1.pem\"\nkey = \"%s/srv1.key\"\n[storage]\ndata = \"data\"\ncache = \"64M\"\n\
        erase_within = %d\n[[database]]\nname = \"main\"\n"
       id (20000 + (Unix.getpid () mod 15000)) ca ca ca within);
  let tok, hash = Tokens.generate () in
  Tokens.save (d ^ "/tokens.toml") (Tokens.with_tokens Tokens.empty [ { Tokens.name = "w"; hash; databases = [ "main", Tokens.Write ]; admin = false } ]);
  { cfg = d ^ "/cluster.toml"; sock = d ^ "/run/.s.cepheus.7400"; tok; d }

let answers s =
  let k = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> Unix.close k) (fun () -> match Unix.connect k (Unix.ADDR_UNIX s.sock) with () -> true | exception Unix.Unix_error _ -> false)

let start ?(bin = bin) s = let p = Serve.start bin s.cfg in wait_for "the server's socket" (fun () -> answers s); p
let stop p signal = (try Unix.kill p signal with Unix.Unix_error _ -> ()); ignore (Serve.wait p)
let ok what = function Ok x -> x | Error (e : Client.error) -> failwith (what ^ ": " ^ e.code ^ " " ^ e.message)

let props =
  [ prop "person/name" Ttext; prop "account/login" Ttext; prop "pic/Name" Ttext; prop "pic/Size" Tint; prop "pic/Type" Ttext; prop "pic/Owner" Tlink;
    prop "pic/Content" Ttext ]

(* [f] with a connection, the database and its properties *)
let using s f =
  let c = match Client.connect (Client.Unix_socket s.sock) s.tok with Ok c -> c | Error m -> failwith m in
  Fun.protect ~finally:(fun () -> Client.close c) (fun () -> let db, ps = ok "declare" (Client.declare c "main" props) in f c db (Array.of_list ps))

let data = String.make 5000 'q'
let put s owner = using s (fun c db _ -> Result.map (fun (r : Engine.receipt) -> List.assoc (-1) r.things) (Client.put c db ~kind:"pic" ~name:"p" ~owner data))
let picture s owner = ok "put" (put s owner)
let loads s pic = using s (fun c db ps -> match Client.load c db ~thing:pic ~prop:ps.(6) () with Ok b -> b = data | Error _ -> false)
let write s ops = using s (fun c db ps -> ok "write" (Client.write c db (ops ps)))
let erase s x kind = ignore (write s (fun _ -> [ Resolve.Erase (x, kind) ]))
let person s name = List.assoc (-1) (write s (fun ps -> [ Resolve.Add (-1, ps.(0), Text name); Add (-1, ps.(1), Text name) ])).things
let waiting s = Sys.file_exists (s.d ^ "/data/main/erasures")
let keys s = s.d ^ "/data/main/vault/keys"
let log s = read (s.d ^ "/serve.log")

(* the erasures, then the files; [again]: how the erasure is told again *)
let told_again name ~within again =
  let s = make ~within in
  let p = ref (start s) in
  let zeb = person s "zeb" and alice = person s "alice" and bob = person s "bob" in
  let carl = List.assoc (-1) (write s (fun ps -> [ Resolve.Add (-1, ps.(0), Text "carl") ])).things in
  let alices = picture s alice and bobs = picture s bob in
  List.iter (fun x -> erase s x "person") [ zeb; bob; carl ];
  ignore (write s (fun ps -> [ Resolve.Add (carl, ps.(0), Text "carl again") ]));
  let zebs = picture s zeb and carls = picture s carl in
  C.check (loads s zebs && loads s carls && loads s alices) "%s: the files put after the erasures load" name;
  C.check (not (loads s bobs)) "%s: the file put before its owner's erasure does not" name;
  for time = 1 to 2 do
    again s p;
    C.check (loads s zebs) "%s, time %d: the first file of a thing erased in one kind before it loads" name time;
    C.check (loads s carls) "%s, time %d: the first file of a thing erased whole, then written again, loads" name time;
    C.check (loads s alices) "%s, time %d: another owner's file loads" name time;
    C.check (not (loads s bobs)) "%s, time %d: the erased owner's file does not" name time
  done;
  C.check (List.for_all (fun x -> match put s x with Ok pic -> loads s pic | Error _ -> false) [ zeb; carl ]) "%s: they take other files" name;
  C.check (match put s bob with Error { code = "erased"; _ } -> true | _ -> false) "%s: the owner whose key was destroyed takes none" name;
  (* an erasure that finds the new key destroys it *)
  erase s zeb "account";
  C.check (not (loads s zebs) && loads s carls) "%s: erased once more, the file that was there no longer loads" name;
  stop !p Sys.sigkill

let () =
  C.rmrf dir;
  Unix.mkdir dir 0o700;
  told_again "a live compaction" ~within:1 (fun s _ ->
      wait_for "the compaction" (fun () -> not (waiting s));
      ignore (person s "one more"));
  told_again "a kill and a start" ~within:3600 (fun s p -> stop !p Sys.sigkill; p := start s);
  told_again "a clean stop and a start" ~within:3600 (fun s p -> stop !p Sys.sigterm; p := start s)

(* vault.key that cannot be read, an erasure waiting *)
let () =
  if Unix.geteuid () <> 0 then begin
    let s = make ~within:3600 in
    let p = start s in
    let alice = person s "alice" and bob = person s "bob" in
    let alices = picture s alice and bobs = picture s bob in
    let before = read (keys s) in
    erase s bob "person";
    stop p Sys.sigkill;
    (* the server died before it destroyed the key *)
    write_file (keys s) before;
    Unix.chmod (s.d ^ "/vault.key") 0;
    let p = start s in
    C.check (contains (log s) "vault keys of erased things were not destroyed") "an unreadable vault.key: the server starts, and says why the keys stay";
    C.check (waiting s) "the erasure waits";
    C.check (match put s bob with Error _ -> true | Ok _ -> false) "no file goes under the old key";
    Unix.chmod (s.d ^ "/vault.key") 0o600;
    C.check (match put s bob with Error { code = "erased"; _ } -> true | _ -> false) "the key readable again: still none, the owner is erased";
    stop p Sys.sigkill;
    let p = start s in
    C.check (loads s alices && not (loads s bobs)) "at the next start the old key is destroyed, another's stays";
    C.check (not (waiting s)) "and the erasure waits no more";
    stop p Sys.sigkill
  end

(* a database that another version wrote, and one that goes to it and back *)
let () =
  Option.iter
    (fun old ->
      let s = make ~within:3600 in
      let p = start ~bin:old s in
      let zeb = person s "zeb" and alice = person s "alice" and bob = person s "bob" and dan = person s "dan" in
      let alices = picture s alice and bobs = picture s bob and dans = picture s dan in
      let before = read (keys s) in
      List.iter (fun x -> erase s x "person") [ zeb; bob ];
      stop p Sys.sigkill;
      (* it died before it destroyed bob's key; started again, it gives zeb his first file, and dies *)
      write_file (keys s) before;
      Sys.rename (s.d ^ "/data/main/erasures") (s.d ^ "/aside");
      let p = start ~bin:old s in
      let zebs = picture s zeb in
      stop p Sys.sigkill;
      if not (waiting s) then Sys.rename (s.d ^ "/aside") (s.d ^ "/data/main/erasures");
      let p = start s in
      C.check (loads s zebs && loads s alices && loads s dans) "another version's database: the newer key stays";
      C.check (contains (log s) (Printf.sprintf "vault key of erased thing %d is kept" zeb) && contains (log s) (Printf.sprintf "vault key of erased thing %d is kept" bob))
        "without a sure sign the keys are kept, and the log says so";
      C.check (loads s bobs) "the old one too";
      C.check (not (waiting s)) "the erasures wait no more";
      (* the keys of the other version are known from then on *)
      let now = read (keys s) in
      erase s dan "person";
      C.check (not (loads s dans)) "an erasure of this version destroys a key of the other";
      stop p Sys.sigkill;
      write_file (keys s) now;
      let p = start s in
      C.check (not (loads s dans) && loads s zebs && loads s alices) "and at the next start, when the server died before it did";
      let eve = person s "eve" and fay = person s "fay" and guy = person s "guy" in
      let eves = picture s eve and fays = picture s fay in
      stop p Sys.sigterm;
      let p = start ~bin:old s in
      C.check (loads s eves && loads s fays && loads s zebs && loads s alices && not (loads s dans)) "the other version opens it, and reads its files";
      let k = read (keys s) in
      List.iter (fun x -> erase s x "person") [ eve; guy ];
      let guys = picture s guy in
      let k' = read (keys s) in
      stop p Sys.sigkill;
      (* eve's key back, as if the other version had died before it destroyed it, with guy's *)
      write_file (keys s) (k ^ String.sub k' (String.length k' - 112) 112);
      let p = start s in
      C.check (not (loads s eves)) "back: a key of this version that the other's erasure left is destroyed";
      C.check (loads s guys && loads s fays && loads s zebs) "the others load";
      stop p Sys.sigterm;
      let p = start ~bin:old s in
      C.check (loads s guys && loads s fays && loads s zebs && not (loads s eves)) "and the other version once more";
      stop p Sys.sigterm)
    old;
  C.finish "erase_keys_server"
