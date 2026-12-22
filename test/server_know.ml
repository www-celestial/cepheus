(* What Celestial's knowledge tool asks of a server, on a real one (`cepheus serve`, which carries the EL reasoner's
   plugin): Why on the wire (protocol 16), a proof two rules deep, the reasoner's proof from its axioms, a premise a
   token of other kinds may not read Hidden, a fact that does not hold, the limit's Cut nodes, a client of
   protocol 15 unchanged, a rule that computes (the formula language's plugin, which the server carries), the clock
   TODAY reads, moved by the server at each local midnight (its time driven by CEPHEUS_CLOCK_FILE), and the views a
   connection holds (a past group's, read only; a Suppose fork, its writes inside; 16 at most, closed unused 600 s by
   that clock) and the history read from the journal (Groups, Revert, Restore), with a token's rights per kind, and
   RDF documents loaded at the server in Pieces (resumed after a cut, their imports kept in their record, a new
   version as its difference) and dumped there.

     server_know.exe DIR *)

open Cepheus
open Cepheus_server
open Cepheus_rdf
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
    String.concat "\n" (upto lines) ^ "\n[[database]]\nname = \"know\"\n\n[[database]]\nname = \"rdf\"\n\n[[database]]\nname = \"rdf2\"\n\n[[database]]\nname = \"rdfbig\"\n"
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
  let wtext, whash = Tokens.generate () and ktext, khash = Tokens.generate () and ttext, thash = Tokens.generate () in
  Tokens.save (Filename.concat s "tokens.toml")
    (Tokens.with_tokens Tokens.empty
       [ { Tokens.name = "w"; hash = whash; databases = [ "know", Tokens.Write; "rdf", Tokens.Write; "rdf2", Tokens.Write; "rdfbig", Tokens.Write ]; admin = false };
         { Tokens.name = "k"; hash = khash; databases = [ "know", Tokens.Kinds { read = [ "dl"; "t" ]; add = []; graphs = [] } ]; admin = false };
         { Tokens.name = "t"; hash = thash; databases = [ "know", Tokens.Kinds { read = [ "t" ]; add = [ "t" ]; graphs = [] } ]; admin = false } ]);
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
   | Ok [ Some (Wire.By { from = [ Wire.By { from = [ Wire.Given _ ]; _ }; Wire.Cut c ]; _ }) ] -> C.check (c.more = 1) "the fourth node a Cut of 1"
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
  Printf.printf "- history: a token of kind t reverts and restores only what it reads, and learns no other value\n%!";
  let tk = connect ttext in
  let tat = ok "open for kind t" (Client.open_db tk "know") in
  let salary = match ok "declare s/salary" (Client.declare w "know" [ prop "s/salary" Tint ]) with _, [ p ] -> p | _ -> assert false in
  let r = ok "a group of both kinds" (Client.write w db [ Resolve.Add (-1, salary, Int 9000); Add (-1, price, Int 5) ]) in
  let x = List.assoc (-1) r.things and both = r.group in
  ignore (ok "the salary changed after" (Client.write w db [ Resolve.Add (x, salary, Int 9100) ]));
  let hides what = function
    | Error { Client.code = "denied"; message } -> C.check (not (C.contains message "9000" || C.contains message "9100" || C.contains message "salary")) "%s: no value told (%s)" what message
    | Error e -> C.fail "%s: %s %s" what e.code e.message
    | Ok _ -> C.fail "%s: done" what
  in
  hides "revert of a group with a change of kind s" (Client.revert tk tat [ both ] |> Result.map ignore);
  hides "partial revert of it" (Client.revert tk tat ~partial:true [ both ] |> Result.map ignore);
  hides "restore of a thing with a fact of kind s" (Client.restore tk tat [ x ] ~group:both |> Result.map ignore);
  let r = ok "a group of kind t alone" (Client.write w db [ Resolve.Add (x, price, Int 6) ]) in
  (match Client.revert tk tat [ r.group ] with
   | Ok (_, rep) -> C.check (rep.reverted = 1) "a group of kind t alone: reverted"
   | Error e -> C.fail "revert of kind t alone: %s %s" e.code e.message);
  (* ---- RDF at the server ---- *)
  let quads syntax s = let l = ref [] in Cepheus_rdf.read_string syntax s (fun q -> l := q :: !l); !l in
  (* a document loaded here, in a fork, and dumped as N-Triples *)
  let local doc =
    let ldb = Cepheus.fork Cepheus.empty in
    let b = Rdf_map.backend ldb in
    let vo = Result.get_ok (Rdf_map.setup ldb) in
    (match Rdf_load.load_document_via b vo (Rdf_load.default Rdf.Turtle) ~digest:(Client.rdf_digest doc) ~size:(String.length doc) (Rdf_src.of_string doc) with
     | Ok _ -> ()
     | Error (e, _) -> C.fail "the local load: %s" (Rdf_load.error_message e));
    let dump syntax =
      let buf = Buffer.create 4096 and v = Cepheus.view ldb in
      ignore (Rdf_dump.dump v vo (Rdf_out.writer ?header:(Rdf_load.document_header v vo) syntax (Buffer.add_string buf)));
      Buffer.contents buf
    in
    dump Rdf.Ntriples, dump Rdf.Turtle, dump Rdf.Functional, dump Rdf.Owlxml
  in
  (* its bytes in [n] pieces cut anywhere (in a statement, in a character), as frames of a request of id [id] *)
  let send_pieces (c : Client.t) ~id (req : Wire.request) data ~n ~upto =
    let len = String.length data in
    let cut i = i * len / n in
    let frame kind flags f = let b = Buffer.create 256 in f b; Wire.add_frame c.out ~id ~kind ~flags b in
    for i = 0 to upto - 1 do
      let piece = String.sub data (cut i) (cut (i + 1) - cut i) in
      let flags = if i < n - 1 then Wire.f_more else 0 in
      if i = 0 then frame Wire.k_rdf_load flags (fun b -> Wire.put_request b (match req with Wire.RdfLoad l -> Wire.RdfLoad { l with data = piece } | r -> r))
      else frame Wire.k_piece flags (fun b -> Buffer.add_string b piece)
    done;
    Client.flush c
  in
  let fresh_id (c : Client.t) = let id = c.next_id in c.next_id <- id + 1; id in
  let shop =
    String.concat "\n"
      ([ "@prefix ex: <https://celestial.app/o/shop#> .";
         "@prefix owl: <http://www.w3.org/2002/07/owl#> .";
         "@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .";
         "ex:Laptop a owl:Class ; rdfs:subClassOf ex:Computer , [ a owl:Restriction ; owl:onProperty ex:hasPart ; owl:someValuesFrom ex:Screen ] ." ]
       @ List.init 40 (fun i -> Printf.sprintf "ex:p%d a ex:Laptop ; rdfs:label \"Écran %d pouces\"@fr ; ex:price %d ; ex:part [ ex:inches %d ] ." i i (100 * i) i))
  in
  Printf.printf "- load: a Turtle document in pieces, the same facts as a local load\n%!";
  let rdf = ok "open rdf" (Client.open_db ~local:false w "rdf") in
  let id1 = fresh_id w in
  let req doc ?(group = 0) ?replaces ?name syntax =
    Wire.RdfLoad { db = rdf.handle; syntax; base = ""; graphs = "keep"; why = "rdf load"; name; digest = Client.rdf_digest doc; size = String.length doc; replaces; group; data = "" }
  in
  send_pieces w ~id:id1 (req shop "ttl") shop ~n:6 ~upto:6;
  (match Client.recv w id1 with
   | Wire.RdfLoaded l -> C.check (l.triples = 6 + (40 * 5) && l.skipped = 0 && l.groups <> []) "the document's %d triples, in %d groups" l.triples (List.length l.groups)
   | r -> C.fail "a load in pieces: %s" (match Client.result r with Error e -> e.code ^ " " ^ e.message | Ok _ -> "another reply"));
  let local_nt, local_ttl, local_ofn, local_owx = local shop in
  let server_nt = ok "dump" (Client.rdf_dump w rdf ~syntax:"nt" ()) in
  C.check (Rdf_iso.iso (quads Rdf.Ntriples server_nt) (quads Rdf.Ntriples local_nt)) "the server's facts are a local load's (isomorphic, %d triples)"
    (List.length (quads Rdf.Ntriples server_nt));
  Printf.printf "- dump: a server's Turtle equals the local dump\n%!";
  let server_ttl = ok "dump ttl" (Client.rdf_dump w rdf ~syntax:"ttl" ()) in
  C.check (Rdf_iso.iso (quads Rdf.Turtle server_ttl) (quads Rdf.Turtle local_ttl)) "the Turtle dumps hold the same graph";
  let server_ofn = ok "dump functional" (Client.rdf_dump w rdf ~syntax:"functional" ()) in
  C.check
    (Rdf_iso.iso (quads Rdf.Functional server_ofn) (quads Rdf.Functional local_ofn)
    && C.contains server_ofn "SubClassOf(:Laptop ObjectSomeValuesFrom(:hasPart :Screen))" && C.contains server_ofn "Declaration(DataProperty(:price))")
    "the functional dumps hold the same axioms, the undeclared declared by their use";
  let server_owx = ok "dump owlxml" (Client.rdf_dump w rdf ~syntax:"owlxml" ()) in
  C.check (Rdf_iso.iso (quads Rdf.Owlxml server_owx) (quads Rdf.Owlxml local_owx)) "the OWL/XML dumps hold the same axioms";
  let iri_p = Option.get (Client.prop (ok "open again" (Client.open_db ~local:false w "rdf")) "rdf/iri") in
  let laptop =
    match Client.find w rdf { Query.vars = 1; where = [ { Query.e = Var 0; p = iri_p; v = Val (Text "https://celestial.app/o/shop#Laptop") } ]; ranges = [] } with
    | Ok (_, [ [| Value.Link e |] ]) | Ok (_, [ [| Value.Int e |] ]) -> e
    | _ -> C.fail "the thing of ex:Laptop"; 0
  in
  C.check (match Client.rdf_dump w rdf ~syntax:"nt" ~things:[ laptop ] () with Ok s -> List.length (quads Rdf.Ntriples s) = 6 | Error _ -> false)
    "a thing's dump: its triples and its restriction's";
  Printf.printf "- module: a server's equals a local one, its rules too\n%!";
  let thing_named iri =
    match Client.find w rdf { Query.vars = 1; where = [ { Query.e = Var 0; p = iri_p; v = Val (Text iri) } ]; ranges = [] } with
    | Ok (_, [ [| Value.Link e |] ]) | Ok (_, [ [| Value.Int e |] ]) -> e
    | _ -> C.fail "the thing of %s" iri; 0
  in
  let ex = "https://celestial.app/o/shop#" in
  let ty = Option.get (Client.prop (ok "open again" (Client.open_db ~local:false w "rdf")) "owl/Type") in
  define w rdf ~from:1300 [ rule "laptops" 1 [ pat (Var 0) ty (Thing laptop) ] (pat (Var 0) ty (Thing (thing_named (ex ^ "Computer")))) ];
  let local_module ~data =
    let ldb = Cepheus.fork Cepheus.empty in
    let vo = Result.get_ok (Rdf_map.setup ldb) in
    (match Rdf_load.load_string ldb vo (Rdf_load.default Rdf.Turtle) shop with Ok _ -> () | Error (e, _) -> C.fail "the local load: %s" (Rdf_load.error_message e));
    let v = Cepheus.view ldb in
    let th n = Option.get (Rdf_map.thing_of v vo (ex ^ n)) in
    ignore (Result.get_ok (Cepheus.define ldb [ rule "laptops" 1 [ pat (Var 0) vo.o.type_ (Thing (th "Laptop")) ] (pat (Var 0) vo.o.type_ (Thing (th "Computer"))) ]));
    let m = Rdf_module.module_of (Cepheus.view ldb) vo ~signature:[ ex ^ "Laptop" ] ~data in
    m, Rdf_module.axiom_texts m, Rdf_module.text m Rdf.Turtle
  in
  let same ~data =
    let m, axioms, text = local_module ~data in
    match Client.rdf_module w rdf ~things:[ laptop ] ~data ~syntax:"ttl" [] with
    | Ok (x : Wire.extracted) ->
      x.signature = m.signature && List.sort compare x.axioms = List.sort compare axioms && x.rules = m.rules && x.rules = [ "laptops" ]
      && Rdf_iso.iso (quads Rdf.Turtle (Option.value x.text ~default:"")) (quads Rdf.Turtle text)
    | Error e -> C.fail "module: %s %s" e.code e.message; false
  in
  C.check (same ~data:false) "a module at the server: its signature, axioms, rules and Turtle are a local one's";
  C.check (same ~data:true) "and with the data";
  C.check
    (match Client.rdf_module w rdf [ ex ^ "Laptop" ] with
     | Ok { text = None; axioms; _ } -> List.mem "SubClassOf(<https://celestial.app/o/shop#Laptop> <https://celestial.app/o/shop#Computer>)" axioms
     | _ -> false)
    "by its IRI, no syntax asked: no text";
  C.check (match Client.rdf_module w rdf ~syntax:"pdf" [] with Error { code = "invalid"; _ } -> true | _ -> false) "an unknown syntax: invalid";
  C.check (match Client.rdf_module k at [] with Error { code = "denied"; _ } -> true | _ -> false) "a token with rights per kind may not read a module";
  Printf.printf "- module: past a frame, in parts joined\n%!";
  let big = ok "open big" (Client.open_db ~local:false w "rdfbig") in
  let label i = Printf.sprintf "%02d%s" i (String.make (1 lsl 20) 'a') in
  let doc =
    String.concat "\n"
      ([ "@prefix ex: <https://e.org/big#> ."; "@prefix owl: <http://www.w3.org/2002/07/owl#> ."; "@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .";
         "ex:Big a owl:Class ." ]
       @ List.init 18 (fun i -> Printf.sprintf "ex:Big rdfs:label \"%s\" ." (label i)))
  in
  ignore (ok "load big" (Client.rdf_load w big ~syntax:"ttl" ~group:4 doc));
  C.check
    (match Client.rdf_module w big ~syntax:"nt" [ "https://e.org/big#Big" ] with
     | Ok x ->
       let labels = List.filter_map (fun (q : Rdf_term.quad) -> match q.o with Rdf_term.Literal { lex; _ } -> Some lex | _ -> None) (quads Rdf.Ntriples (Option.value x.text ~default:"")) in
       List.length x.axioms = 19 && List.sort compare labels = List.init 18 label
     | Error e -> C.fail "a big module: %s %s" e.code e.message; false)
    "18 labels of a MiB: 19 axioms and their triples, whole";
  C.check (match Client.rdf_load k at ~syntax:"ttl" shop with Error { code = "denied"; _ } -> true | _ -> false) "a token with rights per kind may not load";
  Printf.printf "- load: cut at a piece and sent again, each triple once\n%!";
  let rdf2 = ok "open rdf2" (Client.open_db ~local:false w "rdf2") in
  let nt = String.concat "" (List.init 60 (fun i -> Printf.sprintf "<https://e.org/s%d> <https://e.org/p> _:b%d .\n_:b%d <https://e.org/n> \"%d\" .\n" i i i i)) in
  let c2 = connect wtext in
  let id2 = fresh_id c2 in
  send_pieces c2 ~id:id2 (Wire.RdfLoad { db = rdf2.handle; syntax = "nt"; base = ""; graphs = "keep"; why = "cut"; name = Some "cut"; digest = Client.rdf_digest nt; size = String.length nt; replaces = None; group = 5; data = "" }) nt ~n:6 ~upto:3;
  let digest = Client.rdf_digest nt in
  let reached () = match Client.rdf_loads w rdf2 with Ok l -> List.exists (fun (r : Wire.rdf_record) -> r.digest = digest) l | Error _ -> false in
  ignore (wait_for "the first groups of the cut load" reached);
  Client.close c2;
  (match Client.rdf_load w rdf2 ~syntax:"nt" ~group:5 ~name:"cut" nt with
   | Ok l -> C.check (l.skipped > 0 && l.triples + l.skipped = 120) "sent again: %d triples written, %d before the cut not written again" l.triples l.skipped
   | Error e -> C.fail "the load sent again: %s %s" e.code e.message);
  let lines = List.filter (fun l -> l <> "") (String.split_on_char '\n' (ok "dump rdf2" (Client.rdf_dump w rdf2 ~syntax:"nt" ()))) in
  C.check (List.length lines = 120 && List.length (List.sort_uniq compare lines) = 120) "each triple once (%d)" (List.length lines);
  C.check (match Client.rdf_loads w rdf2 with Ok [ r ] -> r.digest = digest && r.name = Some "cut" | _ -> false) "one load in the record";
  Printf.printf "- load: the server hashes the bytes; a digest that is not theirs is refused, what was written taken back\n%!";
  let forged = "<https://e.org/x> <https://e.org/p> \"forged\" .\n<https://e.org/y> <https://e.org/p> _:f .\n" in
  let send_as d doc =
    let i = fresh_id w in
    send_pieces w ~id:i (Wire.RdfLoad { db = rdf2.handle; syntax = "nt"; base = ""; graphs = "keep"; why = "forged"; name = None; digest = d; size = String.length doc; replaces = None; group = 1; data = "" }) doc ~n:2 ~upto:2;
    Client.recv w i
  in
  let refused what frag = function
    | Wire.Err { code = "invalid"; message } -> C.check (C.contains message frag) "%s: %s" what message
    | r -> C.fail "%s: %s" what (match Client.result r with Error e -> e.code ^ " " ^ e.message | Ok _ -> "loaded")
  in
  refused "another document under the digest of one loaded whole" "give the digest" (send_as digest forged);
  refused "under a digest no document has" "taken back" (send_as "0123456789abcdef" forged);
  refused "a digest of other characters" "16 lowercase" (send_as "0123456789ABCDE:" forged);
  let dumped = ok "dump rdf2 again" (Client.rdf_dump w rdf2 ~syntax:"nt" ()) in
  C.check (not (C.contains dumped "forged") && List.length (List.filter (fun l -> l <> "") (String.split_on_char '\n' dumped)) = 120) "the forged triples are not there";
  C.check (match Client.rdf_loads w rdf2 with Ok [ _ ] -> true | _ -> false) "no record of the forged loads";
  Printf.printf "- load: owl:imports kept in the record, not followed\n%!";
  let onto v extra =
    String.concat "\n"
      ([ "@prefix ex: <https://e.org/v#> .";
         "@prefix owl: <http://www.w3.org/2002/07/owl#> .";
         "@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .";
         Printf.sprintf "<https://e.org/v> a owl:Ontology ; owl:versionIRI <https://e.org/v/%d> ; owl:imports <https://example.invalid/never> ." v;
         "ex:A rdfs:subClassOf ex:B .";
         "ex:E rdfs:subClassOf [ a owl:Restriction ; owl:onProperty ex:p ; owl:someValuesFrom ex:F ] ." ]
       @ extra)
  in
  let v1 = onto 1 [ "ex:C rdfs:subClassOf ex:D ." ] and v2 = onto 2 [ "ex:G rdfs:subClassOf ex:H ." ] in
  let r1 = ok "load v1" (Client.rdf_load w rdf2 ~syntax:"ttl" ~name:"v" v1) in
  (match List.find_opt (fun (r : Wire.rdf_record) -> r.load = r1.load) (ok "loads" (Client.rdf_loads w rdf2)) with
   | Some r ->
     C.check (r.imports = [ "https://example.invalid/never" ] && r.ontology = Some "https://e.org/v" && r.version = Some "https://e.org/v/1" && r.name = Some "v")
       "its record: its owl:Ontology IRI, its version, its import";
     C.check (r.groups = r1.groups) "its groups, as the load said"
   | None -> C.fail "no record of the load");
  let dump2 = ok "dump" (Client.rdf_dump w rdf2 ~syntax:"nt" ()) in
  C.check (List.length (quads Rdf.Ntriples dump2) = 120 + 9) "nothing of the import read: the document's 9 triples (%d in all)"
    (List.length (quads Rdf.Ntriples dump2));
  Printf.printf "- load: replaces a version by its diff\n%!";
  let before = List.sort_uniq compare (String.split_on_char '\n' dump2) in
  (match Client.rdf_load w rdf2 ~syntax:"ttl" ~replaces:r1.load v2 with
   | Ok l ->
     C.check (l.load = r1.load && l.triples = 4 && l.skipped = 7) "a new version: 4 triples written (an axiom and the version, out and in), 7 left (%d, %d)"
       l.triples l.skipped
   | Error e -> C.fail "replaces: %s %s" e.code e.message);
  let after = List.sort_uniq compare (String.split_on_char '\n' (ok "dump" (Client.rdf_dump w rdf2 ~syntax:"nt" ()))) in
  let gone = List.filter (fun l -> not (List.mem l after)) before and come = List.filter (fun l -> not (List.mem l before)) after in
  C.check
    (gone = [ "<https://e.org/v#C> <http://www.w3.org/2000/01/rdf-schema#subClassOf> <https://e.org/v#D> ." ;
              "<https://e.org/v> <http://www.w3.org/2002/07/owl#versionIRI> <https://e.org/v/1> ." ]
     && come = [ "<https://e.org/v#G> <http://www.w3.org/2000/01/rdf-schema#subClassOf> <https://e.org/v#H> ." ;
                 "<https://e.org/v> <http://www.w3.org/2002/07/owl#versionIRI> <https://e.org/v/2> ." ])
    "only the axiom and the version changed, the restriction's blank node the same thing (%d gone, %d come)" (List.length gone) (List.length come);
  C.check
    (match Client.rdf_loads w rdf2 with
     | Ok l -> (match List.filter (fun (r : Wire.rdf_record) -> r.name = Some "v") l with [ r ] -> r.digest = Client.rdf_digest v2 && r.version = Some "https://e.org/v/2" | _ -> false)
     | Error _ -> false)
    "one record, now the new version's";
  Printf.printf "- load: an OWL document by the name owl, its syntax read from its first piece\n%!";
  let owx =
    "<?xml version=\"1.0\"?>\n<Ontology xmlns=\"http://www.w3.org/2002/07/owl#\" xml:base=\"https://e.org/x/\" ontologyIRI=\"https://e.org/x\">\n\
     <SubClassOf><Class IRI=\"Laptop\"/><Class IRI=\"Computer\"/></SubClassOf></Ontology>\n"
  in
  C.check
    (match Client.rdf_load w rdf2 ~syntax:"owl" ~name:"owx" owx with
     | Ok r -> r.triples = 2 && C.contains (ok "dump" (Client.rdf_dump w rdf2 ~syntax:"nt" ())) "<https://e.org/x/Laptop> <http://www.w3.org/2000/01/rdf-schema#subClassOf> <https://e.org/x/Computer> ."
     | Error _ -> false)
    "OWL/XML loaded as owl: its 2 triples";
  C.check
    (match Client.rdf_load w rdf2 ~syntax:"nt" ~name:"long" ("<https://e.org/x> <https://e.org/p> \"" ^ String.make ((16 lsl 20) + 2) 'a' ^ "\" .\n") with
     | Error { code = "syntax"; message } -> C.contains message "a term of more than" | _ -> false)
    "a term of more than 16 MiB: refused by the server";
  C.check (match Client.rdf_load w rdf2 ~syntax:"owx" ~name:"bad" "<Ontology/>" with Error { code = "syntax"; _ } -> true | _ -> false) "OWL/XML outside the OWL namespace: a syntax error";
  Printf.printf "- load: into a Suppose view, the database untouched\n%!";
  let sv = ok "suppose" (Client.view w rdf2 ()) in
  ignore (ok "load into the view" (Client.rdf_load w sv ~syntax:"nt" "<https://e.org/x> <https://e.org/p> \"only here\" .\n"));
  C.check (C.contains (ok "dump view" (Client.rdf_dump w sv ~syntax:"nt" ())) "only here" && not (C.contains (ok "dump" (Client.rdf_dump w rdf2 ~syntax:"nt" ())) "only here"))
    "in the view, not in its database";
  Printf.printf "- load: a new version in a Suppose view, of a load made before it, or in it (refused)\n%!";
  let nt s = Printf.sprintf "<https://e.org/v> <https://e.org/p> \"%s\" .\n" s in
  let before = ok "load v1" (Client.rdf_load w rdf2 ~syntax:"nt" ~name:"v" (nt "v1")) in
  let sv2 = ok "suppose 2" (Client.view w rdf2 ()) in
  ignore (ok "v2 in the view" (Client.rdf_load w sv2 ~syntax:"nt" ~replaces:before.load (nt "v2")));
  let in_view = ok "dump view 2" (Client.rdf_dump w sv2 ~syntax:"nt" ()) and in_db = ok "dump db" (Client.rdf_dump w rdf2 ~syntax:"nt" ()) in
  C.check (C.contains in_view "\"v2\"" && (not (C.contains in_view "\"v1\"")) && C.contains in_db "\"v1\"" && not (C.contains in_db "\"v2\""))
    "a load made before the view: its new version in the view, the database untouched";
  let here = ok "load in the view" (Client.rdf_load w sv2 ~syntax:"nt" ~name:"here" (nt "h1")) in
  (* the database writes groups of the numbers the view's load took *)
  List.iter (fun i -> ignore (ok "db load" (Client.rdf_load w rdf2 ~syntax:"nt" ~name:(Printf.sprintf "d%d" i) (nt (Printf.sprintf "d%d" i))))) [ 1; 2; 3 ];
  (match Client.rdf_load w sv2 ~syntax:"nt" ~replaces:here.load (nt "h2") with
   | Error { code = "invalid"; message } -> C.check (C.contains message "this view") "a new version of a load made in the view: refused (%s)" message
   | Error e -> C.fail "a new version of a load made in the view: %s %s" e.code e.message
   | Ok _ -> C.fail "a new version of a load made in the view: read the database's groups of its numbers");
  C.check (C.contains (ok "dump view 3" (Client.rdf_dump w sv2 ~syntax:"nt" ())) "\"d1\"" = false) "the view untouched by the refused load";
  w.spoken <- 15;
  C.check (match Client.view w at () with Error { code = "invalid"; message } -> message = Client.no_history 15 | _ -> false) "a program of 15: View refused before it is sent";
  Client.close k;
  Client.close w;
  (* ---- Why's bounds, on forks: the prover's work, the reply's size, equalities a token may not read ---- *)
  let size l = let b = Buffer.create 64 in List.iter (function None -> () | Some n -> Wire.put_proof b n) l; Buffer.length b in
  let rec nodes = function Wire.By y -> 1 + List.fold_left (fun n x -> n + nodes x) 0 y.from | _ -> 1 in
  Printf.printf "- migrate: at a server of protocol 14\n%!";
  (* cepheus 0.1.0 (protocol 14) empties both properties of a Migrate from another one: refused before anything is sent.
     The schema is read there without property 15, which it does not know, and a Migrate in place goes on *)
  let spoken = w.spoken in
  let group () = (ok "open" (Client.open_db ~local:false w "know")).group in
  let _, aged = ok "declare" (Client.declare w "know" [ prop "m/age" Ttext; prop "m/price" Tint ]) in
  ignore (ok "ages" (Client.write w db [ Resolve.Add (a, List.hd aged, Text "41"); Add (a, List.nth aged 1, Int 7) ]));
  w.spoken <- 14;
  let g = group () in
  C.check (match Client.migrate w "know" [ Cepheus.Migrate.Into ("m/price", prop "m/pricef" Tfloat), Option.some ] with
      | Error { code = "invalid"; message } -> message = Client.no_migrate_from 14 | _ -> false) "14: Migrate from another property refused";
  C.check (group () = g) "14: nothing was written";
  C.check (Client.unknown_there 14 { Query.vars = 2; where = [ pat (Var 0) Schema.p_outside (Var 1) ]; ranges = [] }) "14: property 15 is not asked for";
  C.check (Result.is_ok (Client.migrate w "know" [ Cepheus.Migrate.Retype (prop "m/age" Tint), (function Value.Text s -> Some (Value.Int (int_of_string s)) | _ -> None) ]))
    "14: a Migrate in place goes on";
  C.check (match Client.get w db a with Ok (_, facts) -> List.mem (List.nth aged 1, Value.Int 7) facts && List.exists (fun (_, x) -> x = Value.Int 41) facts | Error _ -> false)
    "14: the values are there";
  w.spoken <- spoken;
  Printf.printf "- why: a derivation of 2^30 paths, limit 10: the prover stops at its limit\n%!";
  let f = fork empty in
  let n = 30 in
  let ids = Array.of_list (Result.get_ok (declare f (List.init ((2 * n) + 1) (fun i -> prop ~many:true (Printf.sprintf "x/p%d" i) Tbool)))) in
  let a i = ids.(i) and b i = ids.(n + i) in
  let yes = Query.Val (Bool true) in
  ignore
    (Result.get_ok
       (Cepheus.define f
          (List.concat
             (List.init n (fun k ->
                  let i = k + 1 in
                  [ rule (Printf.sprintf "x/b%d" i) 1 [ pat (Var 0) (a (i - 1)) yes ] (pat (Var 0) (b i) yes);
                    rule (Printf.sprintf "x/a%d" i) 1 [ pat (Var 0) (a (i - 1)) yes; pat (Var 0) (b i) yes ] (pat (Var 0) (a i) yes) ])))));
  let x = List.assoc (-1) (Result.get_ok (Cepheus.write f [ Resolve.Add (-1, a 0, Bool true) ])).things in
  let t0 = Unix.gettimeofday () in
  let l = Wire.proofs (Cepheus.view f) ~limit:10 [ (x, a n, Bool true) ] in
  let dt = Unix.gettimeofday () -. t0 in
  C.check (dt < 1.) "within a second (%.3f s)" dt;
  (match l with
   | [ Some (Wire.By _ as r) ] -> C.check (nodes r <= 25) "10 nodes and their Cuts (%d)" (nodes r)
   | _ -> C.fail "a proof of a30");
  Printf.printf "- why: a Count of 200,000 lines, limit 1000: one Cut in place of the rest, a reply of kilobytes\n%!";
  let f = fork empty in
  let line, count = match declare f [ prop ~many:true "x/line" Tint; prop "x/count" Tint ] with Ok [ l; c ] -> l, c | _ -> assert false in
  ignore (Result.get_ok (Cepheus.define f [ rule "x/count-of" 2 [ pat (Var 0) line (Var 1) ] (pat (Var 0) (Rules.aggregate `Count count) (Val (Int 0))) ]));
  let o = List.assoc (-1) (Result.get_ok (Cepheus.write f (List.init 200_000 (fun i -> Resolve.Add (-1, line, Int i))))).things in
  let t0 = Unix.gettimeofday () in
  let l = Wire.proofs (Cepheus.view f) ~limit:1000 [ (o, count, Int 200_000) ] in
  let dt = Unix.gettimeofday () -. t0 in
  C.check (dt < 2.) "within 2 s (%.3f s)" dt;
  C.check (size l < 65_536) "under 64 KiB (%d bytes)" (size l);
  (match l with
   | [ Some (Wire.By { from; _ }) ] -> C.check (List.exists (function Wire.Cut _ -> true | _ -> false) from) "a Cut among its premises"
   | _ -> C.fail "a proof of the count");
  Printf.printf "- why: texts of 1 MiB, limit 1000: the reply stops at 8 MiB of facts\n%!";
  let f = fork empty in
  let note, seen = match declare f [ prop ~many:true "x/note" Ttext; prop ~many:true "x/seen" Tbool ] with Ok [ a; b ] -> a, b | _ -> assert false in
  ignore (Result.get_ok (Cepheus.define f [ rule "x/seen-of" 2 [ pat (Var 0) note (Var 1) ] (pat (Var 0) seen yes) ]));
  let big = List.init 20 (fun i -> Resolve.Add (-1, note, Text (String.make (1 lsl 20) (Char.chr (97 + i))))) in
  let o = List.assoc (-1) (Result.get_ok (Cepheus.write f big)).things in
  let l = Wire.proofs (Cepheus.view f) ~limit:1000 [ (o, seen, Bool true) ] in
  C.check (size l <= Wire.max_proof_bytes + 4096) "at most 8 MiB (%d bytes)" (size l);
  Printf.printf "- why: a token that may not read cepheus/same learns no equality\n%!";
  let f = fork empty in
  let tag, key = match declare f [ prop ~many:true "t/tag" Ttext; prop "t/key" Ttext ] with Ok [ t; k ] -> t, k | _ -> assert false in
  ignore (Result.get_ok (Cepheus.define f [ rule "t/same-key" 3 [ pat (Var 0) key (Var 2); pat (Var 1) key (Var 2) ] (pat (Var 0) Schema.p_same (Var 1)) ]));
  let r = Result.get_ok (Cepheus.write f [ Resolve.Add (-1, tag, Text "a"); Add (-1, key, Text "k"); Add (-2, tag, Text "b"); Add (-2, key, Text "k") ]) in
  let e1 = List.assoc (-1) r.things and e2 = List.assoc (-2) r.things in
  let v = Cepheus.view f in
  let member, rep = if Query.rep v e1 = e1 then e2, e1 else e1, e2 in
  ignore rep;
  let blind p = p = Schema.p_same in
  (match Wire.proofs ~hidden:blind v ~limit:100 [ (member, tag, Text (if member = e1 then "a" else "b")) ] with
   | [ Some Wire.Hidden ] -> ()
   | [ Some _ ] -> C.fail "a member's fact asked by a token blind to cepheus/same: told"
   | _ -> C.fail "a member's fact: no answer");
  C.finish "server know"
