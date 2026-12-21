(* What Celestial's knowledge tool asks of a server, on a real one (`cepheus serve`, which carries the EL reasoner's
   plugin): Why on the wire (protocol 16), a proof two rules deep, the reasoner's proof from its axioms, a premise a
   token of other kinds may not read Hidden, a fact that does not hold, the limit's Cut nodes, a client of
   protocol 15 unchanged, a rule that computes (the formula language's plugin, which the server carries), the clock
   TODAY reads, moved by the server at each local midnight (its time driven by CEPHEUS_CLOCK_FILE), and the views a
   connection holds (a past group's, read only; a Suppose fork, its writes inside; 16 at most, closed unused 600 s by
   that clock) and the history read from the journal (Groups, Revert, Restore), with a token's rights per kind.

     server_know.exe DIR *)

open Cepheus
open Cepheus_server
module C = Check

let bin = Filename.concat (Filename.dirname (Filename.dirname Sys.executable_name)) "bin/main.exe"
let run args = Sys.command (String.concat " " (List.map Filename.quote (bin :: args)) ^ " > /dev/null 2>&1")
let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error _ -> ""
let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)

let wait_for ?(limit = 60.) what f =
  let t0 = Unix.gettimeofday () in
  let rec go () = if f () then true else if Unix.gettimeofday () -. t0 > limit then (C.fail "timed out: %s" what; false) else (Thread.delay 0.02; go ()) in
  go ()

let ok what = function Ok x -> x | Error (e : Client.error) -> failwith (Printf.sprintf "%s: %s %s" what e.code e.message)

let replace_line s prefix line =
  String.concat "\n" (List.map (fun l -> if String.length l >= String.length prefix && String.sub l 0 (String.length prefix) = prefix then line else l) (String.split_on_char '\n' s))

(* rules written as the schema's things, as Cepheus.define writes them: a free number each *)
let define c db (rules : Rules.t list) ~from =
  let ops =
    List.concat
      (List.mapi
         (fun i (r : Rules.t) ->
           let id = from + i in
           [ Resolve.Expect (id, Schema.p_name, None); Add (id, Schema.p_name, Text r.name); Add (id, Schema.p_rule, Text (Rules.to_text r)) ])
         rules)
  in
  ignore (ok "define" (Client.write c db ops))

let rule name vars where head = { Rules.name; vars; where; ranges = []; head = Give head }
let pat e p v = { Query.e; p; v }

let () =
  let dir = Sys.argv.(1) in
  let s = Filename.concat dir "s" in
  C.check (run [ "cluster"; "init"; "know"; "--dir"; s ] = 0) "cluster init";
  let cfg = Filename.concat s "cluster.toml" in
  let port = 20000 + (Unix.getpid () mod 20000) in
  let text = read cfg in
  let text = replace_line text "listen = " (Printf.sprintf "listen = \"127.0.0.1:%d\"" port) in
  let text = replace_line text "socket = " "socket = \"r\"" in
  let text = replace_line text "cache = " "cache = \"64M\"" in
  (* its databases: know alone *)
  let text =
    let lines = String.split_on_char '\n' text in
    let rec upto = function [] -> [] | l :: _ when String.trim l = "[[database]]" -> [] | l :: r -> l :: upto r in
    String.concat "\n" (upto lines) ^ "\n[[database]]\nname = \"know\"\n"
  in
  (* SPARQL's endpoint: its plugin loaded by this server, beside the core's regex engine *)
  let hport = if port + 1 < 40000 then port + 1 else port - 1 in
  let text = text ^ Printf.sprintf "\n[sparql]\nlisten = \"127.0.0.1:%d\"\n" hport in
  write_file cfg text;
  Unix.mkdir (Filename.concat s "r") 0o700;
  (* the server's clock of formulas: the milliseconds this file holds, 2027-03-27T22:00Z to start *)
  let utc y m d h mi = (Zone.days_from_civil y m d * 86_400_000) + (h * 3_600_000) + (mi * 60_000) in
  let clock_file = Filename.concat dir "clock" in
  let set_clock ms = write_file (clock_file ^ ".new") (string_of_int ms); Unix.rename (clock_file ^ ".new") clock_file in
  set_clock (utc 2027 3 27 22 0);
  Unix.putenv "CEPHEUS_CLOCK_FILE" clock_file;
  let wtext, whash = Tokens.generate () and ktext, khash = Tokens.generate () in
  Tokens.save (Filename.concat s "tokens.toml")
    (Tokens.with_tokens Tokens.empty
       [ { Tokens.name = "w"; hash = whash; databases = [ "know", Tokens.Write ]; admin = false };
         { Tokens.name = "k"; hash = khash; databases = [ "know", Tokens.Kinds { read = [ "dl"; "t" ]; add = []; graphs = [] } ]; admin = false } ]);
  let _pid = Serve.start bin cfg in
  let sock = Filename.concat s (Printf.sprintf "r/.s.cepheus.%d" port) in
  ignore (wait_for "the server's socket" (fun () -> Sys.file_exists sock));
  let connect tok =
    let rec go n =
      match Client.connect (Client.Unix_socket sock) tok with
      | Ok c -> c
      | Error _ when n > 0 -> Thread.delay 0.05; go (n - 1)
      | Error m -> failwith ("connect: " ^ m)
    in
    go 200
  in
  let w = connect wtext in
  (* the vocabularies of OWL and of the reasoner, the program's own properties *)
  let vocab = List.map (fun (n, typ, many, unique) -> prop ~many ~unique n typ) (Owl.vocabulary @ Dl.vocabulary) in
  let own =
    [ prop "t/price" Tint; prop ~many:true "t/cheap" Tbool; prop ~many:true "t/deal" Tbool; prop "t/name" Ttext;
      prop "t/label" Ttext; prop ~many:true "t/inches" Tint; prop ~many:true "t/errors" Ttext; prop "t/due" Tdate; prop "t/left" Tint ]
  in
  let db, ids = ok "declare" (Client.declare w "know" (vocab @ own)) in
  let id n = List.nth ids (let rec find i = function [] -> failwith n | (d : Schema.prop) :: r -> if d.name = n then i else find (i + 1) r in find 0 (vocab @ own)) in
  let price = id "t/price" and cheap = id "t/cheap" and deal = id "t/deal" and name = id "t/name" in
  let sub = id "owl/SubClassOf" and builtin = id "owl/Builtin" and dl_sub = id "dl/SubClassOf" and reasoner = id "dl/Reasoner" in
  let r = ok "builtins" (Client.write w db [ Resolve.Add (-1, builtin, Text "Thing"); Add (-2, builtin, Text "Nothing") ]) in
  let thing = List.assoc (-1) r.things in
  (* two rules, one on the other: [x price 10] gives [x cheap true], which gives [x deal true] *)
  define w db ~from:1000
    [ rule "t/cheaper" 1 [ pat (Var 0) price (Val (Int 10)) ] (pat (Var 0) cheap (Val (Bool true)));
      rule "t/dealer" 1 [ pat (Var 0) cheap (Val (Bool true)); pat (Var 0) name (Val (Text "x")) ] (pat (Var 0) deal (Val (Bool true)));
      El_hook.rule ~thing ~reasoner ];
  let r = ok "write" (Client.write w db [ Resolve.Add (-1, price, Int 10); Add (-1, name, Text "x");
                                          Add (-2, name, Text "Laptop"); Add (-3, name, Text "Computer"); Add (-4, name, Text "Equipment") ]) in
  let a = List.assoc (-1) r.things and laptop = List.assoc (-2) r.things and computer = List.assoc (-3) r.things and equipment = List.assoc (-4) r.things in
  ignore (ok "axioms" (Client.write w db [ Resolve.Add (laptop, sub, Link computer); Add (computer, sub, Link equipment) ]));
  (* Why at the server: a handle whose reads go there (a program that follows the database answers Why itself) *)
  let at = ok "open" (Client.open_db ~local:false w "know") in
  Printf.printf "- why: a proof two rules deep comes back whole\n%!";
  (match Client.why w at [ (a, deal, Bool true) ] with
   | Ok [ Some (Wire.By { rule = "t/dealer"; from = [ Wire.By { rule = "t/cheaper"; from = [ Wire.Given g ]; _ }; Wire.Given n ]; _ }) ] ->
     C.check (g.e = a && g.p = price && g.v = Int 10 && n.p = name) "the premises: the price, the name"
   | Ok _ -> C.fail "why: another proof"
   | Error e -> C.fail "why: %s %s" e.code e.message);
  Printf.printf "- why: dl/SubClassOf's proof is rule dl/el from the axioms used\n%!";
  (match Client.why w at [ (laptop, dl_sub, Link equipment) ] with
   | Ok [ Some (Wire.By { rule = "dl/el"; from; _ }) ] ->
     let axioms = List.sort compare (List.filter_map (function Wire.Given g -> Some (g.e, g.p, g.v) | _ -> None) from) in
     C.check (axioms = List.sort compare [ (laptop, sub, Link computer); (computer, sub, Link equipment) ] && List.length from = 2)
       "from Laptop ⊑ Computer and Computer ⊑ Equipment"
   | Ok _ -> C.fail "why dl/SubClassOf: another proof"
   | Error e -> C.fail "why dl/SubClassOf: %s %s" e.code e.message);
  Printf.printf "- why: a token of one kind gets Hidden for the other kind's premise\n%!";
  let k = connect ktext in
  let kat = ok "open for kinds dl and t" (Client.open_db k "know") in
  (match Client.why k kat [ (laptop, dl_sub, Link equipment) ] with
   | Ok [ Some (Wire.By { rule = "dl/el"; from; _ }) ] -> C.check (from <> [] && List.for_all (fun x -> x = Wire.Hidden) from) "the owl/ axioms are Hidden"
   | Ok _ -> C.fail "why for kinds dl and t: another proof"
   | Error e -> C.fail "why for kinds dl and t: %s %s" e.code e.message);
  Printf.printf "- why: a fact that does not hold is None\n%!";
  C.check (Client.why w at [ (a, price, Int 11); (a, deal, Bool true) ] |> function Ok [ None; Some _ ] -> true | _ -> false) "None, then a proof";
  Printf.printf "- why: limit 3 cuts with Cut nodes\n%!";
  (match Client.why w at ~limit:3 [ (a, deal, Bool true) ] with
   | Ok [ Some (Wire.By { from = [ Wire.By { from = [ Wire.Given _ ]; _ }; Wire.Cut c ]; _ }) ] -> C.check (c.p = name) "the fourth node Cut"
   | Ok _ -> C.fail "why limit 3: another shape"
   | Error e -> C.fail "why limit 3: %s %s" e.code e.message);
  C.check (match Client.why w at ~limit:0 [ (a, deal, Bool true) ] with Error { code = "invalid"; _ } -> true | _ -> false) "limit 0 refused";
  C.check (match Client.why w at ~limit:100_001 [ (a, deal, Bool true) ] with Error { code = "invalid"; _ } -> true | _ -> false) "limit 100,001 refused";
  Printf.printf "- why: a client of protocol 15 is never sent Proofs\n%!";
  (* a Hello of 15 is welcome; a program that speaks 15 sends no Why, and reads as before *)
  let fd = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  Unix.connect fd (Unix.ADDR_UNIX sock);
  let b = Buffer.create 64 and f = Buffer.create 64 in
  Wire.put_request b (Wire.Hello { version = 15; token = wtext; program = "old"; session = 0 });
  Wire.add_frame f ~id:1 ~kind:Wire.k_hello ~flags:0 b;
  ignore (Unix.write_substring fd (Buffer.contents f) 0 (Buffer.length f));
  let head = Bytes.create Wire.header in
  let rec fill buf o n = if n > 0 then (let r = Unix.read fd buf o n in if r = 0 then raise End_of_file; fill buf (o + r) (n - r)) in
  fill head 0 Wire.header;
  let len = Wire.u32 head 0 - 6 in
  let body = Bytes.create len in
  fill body 0 len;
  C.check (match Wire.get_reply (Bytes.get_uint8 head 8) (Bytes.get_uint8 head 9) (Codec.reader body 0 len) with Wire.Welcome _ -> true | _ -> false)
    "a Hello of protocol 15 is welcome";
  Unix.close fd;
  w.spoken <- 15;
  C.check (match Client.why w at [ (a, deal, Bool true) ] with Error { code = "invalid"; message } -> message = Client.no_why 15 | _ -> false)
    "a program of 15: Why refused before it is sent";
  C.check (match Client.get w db a with Ok (_, facts) -> List.mem (price, Value.Int 10) facts | Error _ -> false) "and its Get unchanged";
  Printf.printf "- sparql: REGEX at the server after the move\n%!";
  (* a POST of a query to the endpoint, its answer read to the end *)
  let sparql q =
    let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
    Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
        Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, hport));
        let req =
          Printf.sprintf "POST /know/sparql HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer %s\r\nContent-Type: application/sparql-query\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
            wtext (String.length q) q
        in
        ignore (Unix.write_substring fd req 0 (String.length req));
        let b = Buffer.create 256 and buf = Bytes.create 4096 in
        let rec go () = match Unix.read fd buf 0 4096 with 0 -> () | k -> Buffer.add_subbytes b buf 0 k; go () in
        go ();
        Buffer.contents b)
  in
  let a1 = sparql {|ASK { FILTER(REGEX("Écran 27 pouces", "^\\w+ (\\d+) pouces$")) }|} in
  C.check (C.contains a1 {|{"head":{},"boolean":true}|}) "REGEX on an accented text: %s" a1;
  let a2 = sparql {|ASK { FILTER(REPLACE("Écran 27", "\\d+", "N") = "Écran N" && !REGEX("abc", "B")) }|} in
  C.check (C.contains a2 {|{"head":{},"boolean":true}|}) "REPLACE and a case-sensitive REGEX: %s" a2;
  let a3 = sparql {|ASK { FILTER(REGEX("ABC", "b", "i")) }|} in
  C.check (C.contains a3 {|{"head":{},"boolean":true}|}) "the flag i: %s" a3;
  Printf.printf "- formula: REGEXTEST in a rule at the server\n%!";
  let label = id "t/label" and inches = id "t/inches" and errors = id "t/errors" in
  let parse s = match Expr.of_text s with Ok e -> e | Error m -> failwith m in
  define w db ~from:1100
    [ rule "t/screen" 3
        [ pat (Var 0) label (Var 1); Rules.test (parse {|(REGEXTEST ?1 "^\\w+ (\\d+) pouces$")|}); Rules.bind 2 (parse {|(VALUE (REGEXEXTRACT ?1 "\\d+"))|});
          Rules.errors_into errors ]
        (pat (Var 0) inches (Var 2)) ];
  let r = ok "labels" (Client.write w db [ Resolve.Add (-1, label, Text "Écran 27 pouces"); Add (-2, label, Text "Clavier 2 touches") ]) in
  let e1 = List.assoc (-1) r.things and e2 = List.assoc (-2) r.things and labelled = r.group in
  let facts e = match Client.get w db e with Ok (_, f) -> f | Error _ -> [] in
  C.check (List.mem (inches, Value.Int 27) (facts e1)) "Écran 27 pouces: 27 inches";
  C.check (not (List.exists (fun (p, _) -> p = inches || p = errors) (facts e2))) "Clavier 2 touches: no inches, no error";
  let relabelled = (ok "relabel" (Client.write w db [ Resolve.Add (e1, label, Text "Écran pouces") ])).group in
  C.check (not (List.exists (fun (p, _) -> p = inches) (facts e1))) "relabelled without a number: no inches";
  Printf.printf "- clock: one TODAY a local day across the DST change\n%!";
  let due = id "t/due" and left = id "t/left" in
  (* the locale, Paris: the clock thing; the server writes its day once a rule calls TODAY *)
  let cdb, cids = ok "declare the clock" (Client.declare w "know" [ Schema.today_prop; Schema.locale_prop ]) in
  let today_p = List.nth cids 0 and locale_p = List.nth cids 1 in
  let clock = List.assoc (-1) (ok "locale" (Client.write w cdb [ Resolve.Add (-1, locale_p, Text "Europe/Paris|en") ])).things in
  let x = List.assoc (-1) (ok "due" (Client.write w db [ Resolve.Add (-1, due, Date (utc 2027 3 31 22 0)) ])).things in
  define w db ~from:1200 [ rule "t/left-of" 3 [ pat (Var 0) due (Var 1); Rules.bind 2 (parse "(DAYS ?1 (TODAY))") ] (pat (Var 0) left (Var 2)) ];
  let read e = match Client.get w at e with Ok (g, f) -> g, f | Error _ -> -1, [] in
  let left_is n = List.mem (left, Value.Int n) (snd (read x)) in
  ignore (wait_for "5 days left on 2027-03-27 in Paris" (fun () -> left_is 5));
  C.check (List.mem (today_p, Value.Date (utc 2027 3 26 23 0)) (snd (read clock))) "the clock's day: 2027-03-27 00:00 in Paris";
  Thread.delay 2.5;
  let g0 = fst (read x) in
  let still n what = Thread.delay 2.5; C.check (left_is n) "%s: still %d days left" what n in
  set_clock (utc 2027 3 27 22 59);
  still 5 "23:59 in Paris";
  set_clock (utc 2027 3 27 23 0);
  C.check (wait_for "4 days left at midnight" (fun () -> left_is 4)) "2027-03-28 00:00 in Paris (23:00Z): 4 days left";
  C.check (List.mem (today_p, Value.Date (utc 2027 3 27 23 0)) (snd (read clock))) "the clock's day: 2027-03-28";
  set_clock (utc 2027 3 28 21 59);
  still 4 "2027-03-28 23:59 in Paris, a day of 23 hours";
  set_clock (utc 2027 3 28 22 0);
  C.check (wait_for "3 days left at midnight" (fun () -> left_is 3)) "2027-03-29 00:00 in Paris (22:00Z): 3 days left";
  set_clock (utc 2027 3 29 0 0);
  still 3 "2027-03-29 02:00 in Paris";
  C.check (fst (read x) - g0 = 2) "exactly two clock groups (%d)" (fst (read x) - g0);
  Printf.printf "- views: a past view, read only; a Suppose view, its writes inside\n%!";
  w.spoken <- 16;
  let past = ok "at" (Client.view w at ~at:labelled ()) in
  let facts_in d e = match Client.get w d e with Ok (_, f) -> f | Error e -> C.fail "get: %s %s" e.code e.message; [] in
  C.check (List.mem (label, Value.Text "Écran 27 pouces") (facts_in past e1) && List.mem (inches, Value.Int 27) (facts_in past e1))
    "at the group of the labels: its label and the inches derived then";
  C.check (List.mem (label, Value.Text "Écran pouces") (facts_in at e1)) "the database itself: the new label";
  C.check (match Client.write w past [ Resolve.Add (e1, label, Text "x") ] with Error { code = "invalid"; message } -> message = "a past view is read-only" | _ -> false)
    "a write on a past view: invalid, read-only";
  C.check (match Client.view w at ~at:0 () with Ok v -> ignore (Client.unview w v); true | Error e -> C.fail "at 0: %s %s" e.code e.message; false) "at 0, the empty database";
  let sup = ok "suppose" (Client.view w at ~ops:[ Resolve.Add (e1, label, Text "Écran 32 pouces") ] ()) in
  C.check (List.mem (inches, Value.Int 32) (facts_in sup e1)) "suppose: the rule derives in the fork";
  ignore (ok "suppose write" (Client.write w sup [ Resolve.Add (e2, label, Text "Écran 15 pouces") ]));
  C.check (List.mem (inches, Value.Int 15) (facts_in sup e2)) "suppose: a write in the fork derives there";
  C.check (not (List.exists (fun (p, _) -> p = inches) (facts_in at e2)) && List.mem (label, Value.Text "Écran pouces") (facts_in at e1))
    "suppose: the database untouched";
  Printf.printf "- views: 17th view refused, idle view closed after 600 s (test clock)\n%!";
  let more = List.init 14 (fun i -> ok (Printf.sprintf "view %d" (i + 3)) (Client.view w at ~at:labelled ())) in
  C.check (match Client.view w at ~at:labelled () with Error { code = "too_large"; _ } -> true | _ -> false) "the 17th view: too_large";
  ignore (ok "unview" (Client.unview w (List.hd more)));
  let again = ok "a view once one closed" (Client.view w at ~at:labelled ()) in
  C.check (match Client.get w (List.hd more) e1 with Error { code = "closed"; _ } -> true | _ -> false) "a closed view: closed";
  set_clock (utc 2027 3 29 0 9);
  ignore (facts_in again e1);
  set_clock (utc 2027 3 29 0 10);
  Thread.delay 1.5;
  C.check (match Client.get w past e1 with Error { code = "closed"; _ } -> true | _ -> false) "unused 600 s: closed by the ticker";
  C.check (List.mem (label, Value.Text "Écran 27 pouces") (facts_in again e1)) "one used 60 s ago: still held";
  Printf.printf "- views: a Kinds token reads a past view with its rights\n%!";
  let kpast = ok "kinds at" (Client.view k kat ~at:relabelled ()) in
  (match Client.get k kpast laptop with
   | Ok (_, f) -> C.check (List.mem (name, Value.Text "Laptop") f && not (List.exists (fun (p, _) -> p = sub) f)) "its kind t, not owl/"
   | Error e -> C.fail "kinds get: %s %s" e.code e.message);
  C.check (match Client.find k kpast { Query.vars = 2; where = [ pat (Var 0) sub (Var 1) ]; ranges = [] } with Error { code = "denied"; _ } -> true | _ -> false)
    "a question on owl/ in the past view: denied";
  let changed tok d =
    match Client.groups tok d ~changes:Wire.Whole { History.all with things = [ laptop ]; limit = 100 } with
    | Ok (gs, _) -> List.concat_map (fun ((g : Group.t), _) -> List.map (fun (c : Group.change) -> c.p) (Array.to_list g.changes)) gs
    | Error e -> C.fail "groups: %s %s" e.code e.message; []
  in
  C.check (List.mem sub (changed w at) && List.mem name (changed w at)) "the history of Laptop, all of it to w";
  C.check ((not (List.mem sub (changed k kat))) && List.mem name (changed k kat)) "to a token of kinds dl and t: no owl/ change";
  (match Client.groups w at ~changes:Wire.Of_things { History.all with things = [ e1 ] } with
   | Ok (gs, _) ->
     C.check (List.length gs >= 2 && List.for_all (fun ((g : Group.t), _) -> Array.for_all (fun (c : Group.change) -> c.e = e1) g.changes) gs)
       "the changes of e1 alone, %d groups" (List.length gs)
   | Error e -> C.fail "groups of things: %s %s" e.code e.message);
  Printf.printf "- history: groups by reason, revert and restore at the server\n%!";
  (match Client.groups w at { History.all with why_prefix = Some "clock"; limit = 10 } with
   | Ok (gs, _) -> C.check (List.length gs >= 2 && List.for_all (fun ((g : Group.t), _) -> g.why = "clock") gs) "the clock's groups by their why"
   | Error e -> C.fail "groups by why: %s %s" e.code e.message);
  (match Client.revert w at ~why:"undo the relabel" [ relabelled ] with
   | Ok (_, rep) -> C.check (rep.reverted = 1 && rep.skipped = []) "one change reverted"
   | Error e -> C.fail "revert: %s %s" e.code e.message);
  C.check (List.mem (label, Value.Text "Écran 27 pouces") (facts_in at e1) && List.mem (inches, Value.Int 27) (facts_in at e1)) "the label back, its inches derived again";
  C.check
    (match Client.groups w at { History.all with why_prefix = Some "undo the"; limit = 5 } with
     | Ok ([ ((g : Group.t), _) ], None) -> g.why = "undo the relabel"
     | _ -> false)
    "a program's why, as it wrote it: the server's origin taken away";
  C.check (match Client.revert w at [ relabelled ] with Error { code = "conflict"; message } -> C.contains message "after group" | _ -> false)
    "reverted twice: the revert's group changed it after";
  ignore (ok "relabel again" (Client.write w db [ Resolve.Add (e1, label, Text "Écran 40 pouces") ]));
  ignore (ok "restore" (Client.restore w at [ e1 ] ~group:relabelled));
  C.check (List.mem (label, Value.Text "Écran pouces") (facts_in at e1)) "restored as it was after the relabel";
  C.check (match Client.revert k kat [ relabelled ] with Error { code = "denied"; _ } -> true | _ -> false) "a token that may not write: denied";
  C.check (match Client.view w at ~at:(1 lsl 29) () with Error { code = "invalid"; _ } -> true | _ -> false) "a view past the newest group: invalid";
  w.spoken <- 15;
  C.check (match Client.view w at () with Error { code = "invalid"; message } -> message = Client.no_history 15 | _ -> false) "a program of 15: View refused before it is sent";
  Client.close k;
  Client.close w;
  C.finish "server know"
