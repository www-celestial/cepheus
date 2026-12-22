(* Unit and property tests of the server's parts: TOML, cluster.toml's rules, tokens, the wire codings (every request
   and reply, round trips of random values), the origin of a group, the session table and its checkpoint, the
   rights of every token against every request (G16), through the server's core, and what local readers need from
   the system: descriptors passed over a socket (random messages and descriptors, read in random pieces) and the
   visibility page shared read-only. *)

open Cepheus
module Ask = Question.Ask
module Top = Question.Top
open Cepheus_server

(* the Matches of these tests: the search engine linked in, as a program that searches does *)
let () = Cepheus_search.Search.install ()

module C = Check

let check = C.check

(* ---- TOML ---- *)

let toml () =
  let d =
    Toml.parse
      "# a comment\n[cluster]\nname = \"shop\" # after\nid = 'cph-c-0123456789abcdef'\n[[peer]]\nname = \"a\"\n\
       [[peer]]\nname = \"b\"\nn = 1_000\nok = true\narr = [1, 2,\n 3]\nt = { x = \"y\", z = 2 }\ns = \"a\\\"b\\u00e9\"\n"
  in
  check (List.assoc_opt "cluster" d = Some (Toml.Table [ "name", Toml.String "shop"; "id", Toml.String "cph-c-0123456789abcdef" ])) "toml: a table";
  (match List.assoc_opt "peer" d with
   | Some (Toml.Array [ Toml.Table a; Toml.Table b ]) ->
     check (List.assoc "name" a = Toml.String "a") "toml: first of an array of tables";
     check (List.assoc "n" b = Toml.Int 1000) "toml: an integer with _";
     check (List.assoc "ok" b = Toml.Bool true) "toml: a boolean";
     check (List.assoc "arr" b = Toml.Array [ Toml.Int 1; Toml.Int 2; Toml.Int 3 ]) "toml: an array over lines";
     check (List.assoc "t" b = Toml.Table [ "x", Toml.String "y"; "z", Toml.Int 2 ]) "toml: an inline table";
     check (List.assoc "s" b = Toml.String "a\"b\xc3\xa9") "toml: escapes"
   | _ -> check false "toml: an array of tables");
  List.iter
    (fun (src, what) -> check (match Toml.parse src with _ -> false | exception Toml.Error _ -> true) "toml refuses %s" what)
    [ "a = ", "a missing value"; "a = 1\na = 2", "a key twice"; "[t]\n[t]", "a table twice"; "a = \"x", "an open string";
      "a = 1.5", "a float"; "a = 1 b", "text after a value"; "a = nope", "an unknown word" ];
  check (match Toml.parse ("k = " ^ Toml.quote "q\"\\\n\t\001") with [ "k", Toml.String s ] -> s = "q\"\\\n\t\001" | _ -> false) "toml: quote round trip"

(* ---- cluster.toml ---- *)

let base =
  "[cluster]\nname = \"shop\"\nid = \"cph-c-0123456789abcdef\"\nme = \"srv1\"\n[[peer]]\nname = \"srv1\"\naddress = \"127.0.0.1:7401\"\n\
   [clients]\nsocket = \"run\"\n[storage]\ndata = \"data\"\ncache = \"64M\"\n[[database]]\nname = \"shop\"\n"

let config () =
  (match Config.of_toml "/etc/cepheus/cluster.toml" (Toml.parse base) with
   | c ->
     check (c.data = "/etc/cepheus/data" && c.socket = Some "/etc/cepheus/run") "config: paths beside the file";
     check (c.cache = Some (64 lsl 20) && c.port = 7400 && c.databases = [ "shop" ]) "config: values";
     check (Config.socket_path c = Some "/etc/cepheus/run/.s.cepheus.7400") "config: the socket's name";
     check (Config.tokens_path c = "/etc/cepheus/tokens.toml") "config: tokens beside";
     check (c.max_connections = 512 && c.idle_timeout = 600 && c.question_timeout = 30) "config: the limits' defaults"
   | exception Config.Bad m -> check false "config: %s" m);
  let refused edit what =
    let src = edit base in
    check (match Config.of_toml "/x/cluster.toml" (Toml.parse src) with _ -> false | exception Config.Bad _ -> true) "config refuses %s" what
  in
  let repl a b s =
    let rec find i = if i + String.length a > String.length s then failwith a else if String.sub s i (String.length a) = a then i else find (i + 1) in
    let i = find 0 in
    String.sub s 0 i ^ b ^ String.sub s (i + String.length a) (String.length s - i - String.length a)
  in
  refused (repl "me = \"srv1\"" "me = \"srv2\"") "me naming no peer";
  refused (repl "cph-c-0123456789abcdef" "cph-c-xyz") "a bad id";
  refused (repl "socket = \"run\"" "socket = \"run\"\nlisten = \"127.0.0.1:7400\"") "TCP without [tls], even on loopback";
  (match Config.of_toml "/x/cluster.toml" (Toml.parse (repl "[storage]" "listen = \"127.0.0.1:7401\"\n[tls]\nca = \"ca.pem\"\ncert = \"s.pem\"\nkey = \"s.key\"\n[storage]" base)) with
   | c -> check (c.port = 7401 && c.tls = Some { Config.ca = "/x/ca.pem"; cert = "/x/s.pem"; key = "/x/s.key" }) "config: TCP with TLS, and the socket named by its port"
   | exception Config.Bad m -> check false "config with tls: %s" m);
  refused (repl "[[database]]\nname = \"shop\"\n" "") "no database";
  refused (repl "me = \"srv1\"\n[[peer]]" "me = \"srv1\"\nextra = 1\n[[peer]]") "an unknown key";
  refused (fun s -> s ^ "[[peer]]\nname = \"srv2\"\naddress = \"10.0.0.2:7401\"\n") "two peers (no replication yet)";
  refused (fun s -> s ^ "[[database]]\nname = \"shop\"\n") "a database twice";
  refused (repl "cache = \"64M\"" "cache = \"lots\"") "a bad size";
  (match Config.of_toml "/x/cluster.toml" (Toml.parse (repl "socket = \"run\"" "socket = \"run\"\nmax_connections = 3\nidle_timeout = 0" base)) with
   | c -> check (c.max_connections = 3 && c.idle_timeout = 0) "config: max_connections, idle_timeout 0 (no limit)"
   | exception Config.Bad m -> check false "config with limits: %s" m);
  refused (repl "socket = \"run\"" "socket = \"run\"\nmax_connections = 0") "max_connections 0";
  refused (repl "socket = \"run\"" "socket = \"run\"\nmax_connections = \"many\"") "max_connections as a string";
  refused (repl "socket = \"run\"" "socket = \"run\"\nidle_timeout = -1") "a negative idle_timeout";
  (match Config.of_toml "/x/cluster.toml" (Toml.parse (repl "socket = \"run\"" "socket = \"run\"\nquestion_timeout = 0" base)) with
   | c -> check (c.question_timeout = 0) "config: question_timeout 0 (no limit)"
   | exception Config.Bad m -> check false "config: question_timeout 0: %s" m);
  refused (repl "socket = \"run\"" "socket = \"run\"\nquestion_timeout = -1") "a negative question_timeout";
  refused (repl "socket = \"run\"" "socket = \"run\"\nquestion_timeout = \"30s\"") "question_timeout as a string";
  (* a Unix socket's path: 107 bytes at most (Linux's sun_path), else a message that names it, at start and at connect *)
  let long = "/" ^ String.make 107 'x' in
  let contains s sub = let n = String.length sub in let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in go 0 in
  check (Config.long_socket (String.sub long 0 107) = None && (match Config.long_socket long with Some m -> contains m "108 bytes" && contains m "107" | None -> false))
    "config: a socket path of 108 bytes is named, with its length";
  check (match Client.connect (Client.Unix_socket long) "cph_x" with Error m -> contains m "107" | Ok _ -> false) "client: a socket path of 108 bytes refused, named";
  refused (repl "socket = \"run\"" "socket = \"run\"\nidle_timeout = 604801") "an idle_timeout over a week";
  refused (repl "name = \"shop\"\n" "name = \"Shop!\"\n" |> fun f s -> let s = f s in repl "[[database]]\nname = \"shop\"" "[[database]]\nname = \"Shop!\"" s) "a bad database name"

(* ---- tokens ---- *)

let tokens () =
  check (Tokens.base64url "" = "" && Tokens.base64url "f" = "Zg" && Tokens.base64url "fo" = "Zm8" && Tokens.base64url "foo" = "Zm9v"
         && Tokens.base64url "\xfb\xff" = "-_8") "tokens: base64url (RFC 4648 vectors)";
  let text, hash = Tokens.generate () in
  check (String.length text = 4 + 43 && String.sub text 0 4 = "cph_") "tokens: cph_ and 43 characters";
  let t = Tokens.with_tokens Tokens.empty [ { name = "web"; hash; databases = [ "shop", Tokens.Write; "stock", Tokens.Read ]; admin = false } ] in
  check (Tokens.check t text <> None) "tokens: the token is known";
  check (Tokens.check t (text ^ "x") = None && Tokens.check t "" = None) "tokens: another is not";
  let back = Tokens.of_toml (Toml.parse (Tokens.to_toml t)) in
  check (back.tokens = t.tokens) "tokens: tokens.toml round trip";
  check (Tokens.equal_ct "abc" "abc" && not (Tokens.equal_ct "abc" "abd") && not (Tokens.equal_ct "abc" "ab")) "tokens: compare";
  let text2, _ = Tokens.generate () in
  check (text2 <> text) "tokens: two differ";
  (* a right on every database of a name prefix ("t-*"), as pg_hba.conf matches database names; an exact name wins *)
  let load dbs = Tokens.of_toml (Toml.parse (Printf.sprintf "[[token]]\nname = \"app\"\nhash = \"blake2b-256:%s\"\ndatabases = { %s }\n" (String.make 64 'a') dbs)) in
  let p = List.hd (load {|platform = "write", "t-*" = "read", "t-9" = "write"|}).tokens in
  check (Tokens.right p "t-42" = Some Tokens.Read) "tokens: t-* covers t-42";
  check (Tokens.right p "t-9" = Some Tokens.Write) "tokens: an exact name wins over a pattern";
  check (Tokens.right p "t" = None && Tokens.right p "t-" = None && Tokens.right p "x-1" = None) "tokens: t-* covers no other name";
  check (Tokens.right p "platform" = Some Tokens.Write) "tokens: a plain name as before";
  let longest = List.hd (load {|"t-*" = "read", "t-1*" = "write"|}).tokens in
  check (Tokens.right longest "t-12" = Some Tokens.Write && Tokens.right longest "t-2" = Some Tokens.Read) "tokens: the longest pattern wins";
  let refused dbs = match load dbs with exception Config.Bad m -> m | _ -> "" in
  List.iter
    (fun bad ->
      let m = refused (Printf.sprintf "%S = \"read\"" bad) in
      check (m = Printf.sprintf "token app: database pattern %S must be a prefix followed by one * at its end" bad) "tokens: pattern %s refused (%s)" bad m)
    [ "*"; "t*x"; "t**"; "T-*" ];
  let back = Tokens.of_toml (Toml.parse (Tokens.to_toml (Tokens.with_tokens Tokens.empty [ p ]))) in
  check ((List.hd back.tokens).databases = p.databases) "tokens: a pattern round trips through tokens.toml"

(* ---- the wire ---- *)

let rand_value r =
  match Rng.int r 7 with
  | 0 -> Value.Int (Rng.int r 1000 - 500)
  | 1 -> Float (float_of_int (Rng.int r 1000) /. 7.)
  | 2 -> Bool (Rng.bool r)
  | 3 -> Text (String.init (Rng.int r 20) (fun _ -> Char.chr (Rng.int r 256)))
  | 4 -> Date (Rng.int r 1_000_000_000)
  | 5 -> Money (Rng.int r 100000 - 50000)
  | _ -> Link (Rng.int r 100000)

let rand_term r = match Rng.int r 3 with 0 -> Query.Var (Rng.int r 4) | 1 -> Query.Thing (Rng.int r 70000) | _ -> Query.Val (rand_value r)

let rand_request r =
  match Rng.int r 9 with
  | 0 -> Wire.Hello { version = Rng.int r 3; token = "cph_" ^ string_of_int (Rng.int r 1000); program = "p"; session = Rng.int r 1_000_000 }
  | 1 -> Wire.Open "shop"
  | 2 -> Wire.Get { db = Rng.int r 4; thing = Rng.int r 1_000_000 }
  | 3 ->
    let q = { Query.vars = 1 + Rng.int r 3; where = List.init (Rng.int r 4) (fun _ -> { Query.e = rand_term r; p = Rng.int r 40; v = rand_term r });
              ranges = List.init (Rng.int r 2) (fun _ -> Rng.int r 3, rand_value r, rand_value r) } in
    let select = match Rng.int r 3 with
      | 0 -> Wire.Give (Array.init (Rng.int r 3) (fun _ -> Rng.int r 3))
      | 1 -> Wire.Group ([| Rng.int r 3 |], [| Wire.Count; Wire.Sum 1; Wire.Min 0; Wire.Max 2 |])
      (* the aggregates of protocol 9 *)
      | _ -> Wire.Group ([| Rng.int r 3 |], [| Wire.Avg 1; Distinct 0; Values 2; Quantile (1, float_of_int (Rng.int r 101) /. 100., Rng.bool r); Variance (1, Rng.bool r); Stddev (2, Rng.bool r) |]) in
    (* windows and Each over it now and then (version 10) *)
    let select =
      if Rng.int r 3 > 0 then select
      else
        Wire.Over (select, Array.init (Rng.int r 3) (fun _ -> Rng.int r 3),
          Array.init (Rng.int r 4) (fun _ ->
              match Rng.int r 3 with
              | 0 -> Wire.Running ((match Rng.int r 5 with 0 -> Wire.Count | 1 -> Sum 1 | 2 -> Avg 2 | 3 -> Min 0 | _ -> Max 1), Rng.int r 300)
              | 1 -> Rank (Rng.int r 4, Rng.bool r)
              | _ -> Prev (Rng.int r 3, 1 + Rng.int r 200))) in
    (* and a Trunc now and then *)
    let extra = if Rng.int r 4 = 0 then [ Ask.Trunc (q.vars, 0, "month", "Europe/Paris") ] else [] in
    let order =
      if Rng.bool r then Top.none
      else { Top.keys = List.init (Rng.int r 3) (fun _ -> { Top.col = Rng.int r 3; desc = Rng.bool r }); limit = Rng.int r 5;
             after = (if Rng.bool r then None else Some (Array.init (Rng.int r 3) (fun _ -> rand_value r))) } in
    Wire.Find { db = 0; query = q; select; extra; order; timeout = 0 }
  | 4 ->
    let op () = match Rng.int r 7 with
      | 6 -> Resolve.Delete (Rng.int r 200 - 50, String.make (Rng.int r 9) (Char.chr (97 + Rng.int r 26)))
      | 0 -> Resolve.Add (Rng.int r 100 - 50, Rng.int r 40, rand_value r)
      | 1 -> Resolve.Retract (Rng.int r 100, Rng.int r 40, rand_value r)
      | 2 -> Resolve.Expect (Rng.int r 100, Rng.int r 40, Some (rand_value r))
      | 3 -> Resolve.Expect (Rng.int r 100, Rng.int r 40, None)
      | 4 -> Resolve.Incr (Rng.int r 100 - 50, Rng.int r 40, (if Rng.bool r then max_int - Rng.int r 3 else min_int + Rng.int r 3), None)
      | _ -> Resolve.Incr (Rng.int r 100 - 50, Rng.int r 40, Rng.int r 21 - 10, Some (Rng.int r 100 - 50, Rng.int r 40)) in
    Wire.Write { expire = []; db = 0; serial = Rng.int r 100; floor = Rng.int r 100; by = Rng.int r 10 - 5; why = "why"; ops = List.init (Rng.int r 5) (fun _ -> op ()) }
  | 5 -> Wire.Ping (String.make (Rng.int r 30) 'p')
  | 6 -> Wire.Follow (Rng.int r 300)
  | 7 when Rng.bool r ->
    (* a Watch, with Sort and Limit or without (version 5) *)
    let q = { Query.vars = 1 + Rng.int r 3; where = List.init (Rng.int r 4) (fun _ -> { Query.e = rand_term r; p = Rng.int r 40; v = rand_term r }); ranges = [] } in
    let worder = if Rng.bool r then Top.none else { Top.keys = List.init (1 + Rng.int r 3) (fun _ -> { Top.col = Rng.int r 3; desc = Rng.bool r }); limit = Rng.int r 5; after = None } in
    Wire.Watch { db = Rng.int r 4; query = q; select = Wire.Give (Array.init (Rng.int r 3) (fun _ -> Rng.int r 3)); from = Rng.int r 1000; wextra = []; worder; wtimeout = 0 }
  | 8 when Rng.bool r -> (
    (* the views and the history (version 16) *)
    let opt f = if Rng.bool r then None else Some (f ()) in
    let ints k = List.init (Rng.int r k) (fun _ -> Rng.int r 100_000) in
    match Rng.int r 7 with
    | 0 ->
      Wire.View { db = Rng.int r 4; at = opt (fun () -> Rng.int r 1000);
                  ops = List.init (Rng.int r 3) (fun _ -> Resolve.Add (Rng.int r 100 - 50, Rng.int r 40, rand_value r));
                  rules = List.init (Rng.int r 2) (fun i -> Printf.sprintf "r%d" i, "rule text") }
    | 1 -> Wire.Unview (Wire.view_base + Rng.int r 20)
    | 2 ->
      let filter =
        { History.by = opt (fun () -> Rng.int r 10 - 5); why_prefix = opt (fun () -> String.make (Rng.int r 5) 'w');
          from_ = opt (fun () -> float_of_int (Rng.int r 2_000_000_000)); until = opt (fun () -> float_of_int (Rng.int r 2_000_000_000) +. 0.25);
          after = opt (fun () -> Rng.int r 1000); before = opt (fun () -> Rng.int r 1000); things = ints 4; limit = 1 + Rng.int r 1000 }
      in
      Wire.Groups { db = Rng.int r 4; filter; changes = (match Rng.int r 3 with 0 -> Wire.Without | 1 -> Whole | _ -> Of_things) }
    | 3 -> Wire.Revert { db = Rng.int r 4; groups = ints 4; partial = Rng.bool r; by = Rng.int r 10 - 5; why = "undo" }
    | 5 ->
      Wire.RdfLoad
        { db = Rng.int r 4; syntax = "ttl"; base = String.make (Rng.int r 3) 'b'; graphs = (if Rng.bool r then "keep" else "http://g/1");
          why = "load"; name = opt (fun () -> "schema"); digest = "0123456789abcdef"; size = Rng.int r 5000; replaces = opt (fun () -> 65536 + Rng.int r 9);
          group = Rng.int r 1000; data = String.make (Rng.int r 40) 'x' }
    | 6 -> (
      match Rng.int r 3 with
      | 0 -> Wire.RdfDump { db = Rng.int r 4; syntax = "nt"; things = ints 4; derived = Rng.bool r }
      | 1 -> Wire.RdfLoads (Rng.int r 4)
      | _ ->
        Wire.Module
          { db = Rng.int r 4; signature = List.init (Rng.int r 3) (fun i -> Printf.sprintf "http://e/C%d" i); things = ints 4;
            data = Rng.bool r; syntax = opt (fun () -> "ttl") })
    | _ -> Wire.Restore { db = Rng.int r 4; things = ints 4; group = Rng.int r 1000; by = Rng.int r 10 - 5; why = "back" })
  | _ -> Wire.Admin "status"

let wire () =
  let r = Rng.make 11 in
  let ok = ref true in
  for _ = 1 to 5000 do
    let q = rand_request r in
    let b = Buffer.create 64 in
    Wire.put_request b q;
    let bytes = Buffer.to_bytes b in
    let back = Wire.get_request (Wire.request_kind q) (Codec.reader bytes 0 (Bytes.length bytes)) in
    (* floats compare by bits (Value.equal); a structural compare is enough for these *)
    if back <> q then ok := false;
    (* every cut of the body is refused, never read past its end *)
    let n = Bytes.length bytes in
    (* a Ping's body is its bytes to the end: any cut of it is a shorter Ping *)
    if n > 0 && (match q with Wire.Ping _ -> false | _ -> true) then begin
      let k = Rng.int r n in
      match Wire.get_request (Wire.request_kind q) (Codec.reader bytes 0 k) with
      (* a Find cut where its Sort, Limit and After begin is the same question without them: the section is optional,
         so that a server that does not know it reads every other question as before (a frame's length tells where
         its body ends: no connection cuts one) *)
      | Wire.Find f' when (match q with Wire.Find f -> (f.order <> Top.none || f.extra <> []) && f'.order = Top.none && f'.extra = [] && f'.query = f.query && f'.select = f.select | _ -> false) -> ()
      (* a Watch likewise: without its Sort and Limit, it is the watch an older program sends *)
      | Wire.Watch w' when (match q with Wire.Watch w -> w.worder <> Top.none && w'.worder = Top.none && w'.query = w.query && w'.from = w.from | _ -> false) -> ()
      (* an RdfLoad's bytes run to the body's end, as a Ping's: cut in them, it is the same load with fewer bytes,
         which the server refuses at the last piece by its size *)
      | Wire.RdfLoad l' when (match q with
                              | Wire.RdfLoad l ->
                                (l.db, l.syntax, l.base, l.graphs, l.why, l.name, l.digest, l.size, l.replaces, l.group)
                                = (l'.db, l'.syntax, l'.base, l'.graphs, l'.why, l'.name, l'.digest, l'.size, l'.replaces, l'.group)
                                && String.length l'.data < String.length l.data
                              | _ -> false) -> ()
      | _ -> ok := false
      | exception (Codec.Short | Wire.Malformed _) -> ()
    end
  done;
  check !ok "wire: 5,000 random requests round trip, every cut refused";
  (* the question's extension fuzzed: random operators, Sort, Limit and After round trip; every byte flipped, every
     cut, bytes inserted, huge counts: the request is read, or refused (Short, Malformed), never anything else; a
     question without them is coded byte for byte as before them *)
  let r = Rng.make 13 in
  let rec item depth =
    match Rng.int r (if depth > 1 then 3 else 5) with
    | 0 -> Ask.Pattern { Query.e = rand_term r; p = Rng.int r 40; v = rand_term r }
    | 1 -> Range (Rng.int r 4, rand_value r, rand_value r)
    | 2 -> In (Rng.int r 4, List.init (Rng.int r 4) (fun _ -> rand_value r))
    | 3 -> Not (List.init (1 + Rng.int r 3) (fun _ -> item (depth + 1)))
    | _ -> Or (List.init (2 + Rng.int r 2) (fun _ -> List.init (1 + Rng.int r 2) (fun _ -> item (depth + 1))))
  in
  let fine = ref true and outcomes = ref 0 in
  for _ = 1 to 3000 do
    let q = { Query.vars = 1 + Rng.int r 3; where = List.init (Rng.int r 3) (fun _ -> { Query.e = rand_term r; p = Rng.int r 40; v = rand_term r }); ranges = [] } in
    let extra = List.init (Rng.int r 3) (fun _ -> item 0) in
    let order = if Rng.bool r then Top.none else { Top.keys = [ { col = Rng.int r 3; desc = Rng.bool r } ]; limit = Rng.int r 9; after = if Rng.bool r then Some [| rand_value r |] else None } in
    let req = Wire.Find { db = 0; query = q; select = Wire.Give [| 0 |]; extra; order; timeout = 0 } in
    let b = Buffer.create 64 in
    Wire.put_request b req;
    let bytes = Buffer.to_bytes b in
    (match Wire.get_request Wire.k_find (Codec.reader bytes 0 (Bytes.length bytes)) with
     | back -> if back <> req then fine := false
     | exception _ -> fine := false);
    if extra = [] && order = Top.none then begin
      let old = Buffer.create 64 in
      Codec.put_varint old 0; Wire.put_query old q; Wire.put_select old (Wire.Give [| 0 |]);
      if Buffer.contents old <> Bytes.to_string bytes then fine := false
    end;
    for _ = 1 to 8 do
      let m = Bytes.copy bytes in
      let n = Bytes.length m in
      let m =
        match Rng.int r 4 with
        | 0 when n > 0 -> let i = Rng.int r n in Bytes.set m i (Char.chr (Rng.int r 256)); m
        | 1 when n > 0 -> Bytes.sub m 0 (Rng.int r n)
        | 2 -> let i = Rng.int r (n + 1) in Bytes.cat (Bytes.sub m 0 i) (Bytes.cat (Bytes.make (1 + Rng.int r 9) (Char.chr (Rng.int r 256))) (Bytes.sub m i (n - i)))
        | _ -> Bytes.cat m (Bytes.of_string "\001\255\255\255\255\015")
      in
      incr outcomes;
      match Wire.get_request Wire.k_find (Codec.reader m 0 (Bytes.length m)) with
      | _ -> ()
      | exception (Codec.Short | Wire.Malformed _) -> ()
      | exception e -> fine := false; Printf.printf "fuzz: %s\n" (Printexc.to_string e)
    done
  done;
  check !fine "wire: %d fuzzed questions with operators and an order: read or refused, never more; the plain ones coded as before" !outcomes;
  (* Incr (version 4), from a hostile program: every byte changed, cuts, bytes inserted, huge numbers; the request
     is read (each count bounded by the bytes left) or refused (Short, Malformed), never more; a Write without Incr
     is coded byte for byte as before it *)
  let r = Rng.make 17 in
  let good = ref true and tries = ref 0 in
  for _ = 1 to 2000 do
    let op () =
      match Rng.int r 4 with
      | 3 -> Resolve.Delete (Rng.int r 200 - 100, String.init (Rng.int r 12) (fun _ -> Char.chr (Rng.int r 256)))
      | 0 -> Resolve.Incr (Rng.int r 200 - 100, Rng.int r 70000, Rng.int r 1000 - 500, None)
      | 1 -> Resolve.Incr (Rng.int r 200 - 100, Rng.int r 40, (if Rng.bool r then max_int else min_int), Some (Rng.int r 200 - 100, Rng.int r 40))
      | _ -> Resolve.Add (Rng.int r 100, Rng.int r 40, rand_value r)
    in
    let req = Wire.Write { expire = []; db = 0; serial = Rng.int r 9; floor = 0; by = 0; why = "w"; ops = List.init (1 + Rng.int r 3) (fun _ -> op ()) } in
    let b = Buffer.create 64 in
    Wire.put_request b req;
    let bytes = Buffer.to_bytes b in
    (match Wire.get_request Wire.k_write (Codec.reader bytes 0 (Bytes.length bytes)) with
     | back -> if back <> req then good := false
     | exception _ -> good := false);
    for _ = 1 to 8 do
      let m = Bytes.copy bytes in
      let n = Bytes.length m in
      let m =
        match Rng.int r 4 with
        | 0 -> let i = Rng.int r n in Bytes.set m i (Char.chr (Rng.int r 256)); m
        | 1 -> Bytes.sub m 0 (Rng.int r n)
        | 2 -> let i = Rng.int r (n + 1) in Bytes.cat (Bytes.sub m 0 i) (Bytes.cat (Bytes.make (1 + Rng.int r 9) (Char.chr (Rng.int r 256))) (Bytes.sub m i (n - i)))
        | _ -> Bytes.cat m (Bytes.of_string "\004\255\255\255\255\255\255\255\255\255\001\002")
      in
      incr tries;
      match Wire.get_request Wire.k_write (Codec.reader m 0 (Bytes.length m)) with
      | _ -> ()
      | exception (Codec.Short | Wire.Malformed _) -> ()
      | exception e -> good := false; Printf.printf "fuzz incr: %s\n" (Printexc.to_string e)
    done
  done;
  (* an op tag past 4, and Incr's into byte past 1: refused *)
  let raw tail =
    let b = Buffer.create 16 in
    Codec.put_varint b 0; Codec.put_varint b 1; Codec.put_varint b 0; Codec.put_int b 0; Codec.put_string b ""; Codec.put_varint b 1;
    Buffer.add_string b tail;
    Buffer.to_bytes b
  in
  let refused tail = match Wire.get_request Wire.k_write (let m = raw tail in Codec.reader m 0 (Bytes.length m)) with _ -> false | exception (Codec.Short | Wire.Malformed _) -> true in
  check (!good && refused "\005\002\016\000" && refused "\004\002\016\002\002" && refused "\004\002\016\002\001\002")
    "wire: Incr round trips; %d fuzzed Writes with Incr read or refused, never more; a tag past 4 and a wrong into refused" !tries;
  let replies =
    [ Wire.Welcome { server = "s"; cluster = "c"; session = 9; frame = 16; inflight = 3 };
      Wire.Opened { db = 1; group = 7; props = [ 16, { Schema.name = "a"; typ = Tmoney 2; many = true; unique = false } ] };
      Wire.Facts { group = 3; facts = [ 16, Value.Text "x"; 17, Value.Int (-4) ] };
      Wire.Rows { group = 5; cols = 2; rows = [ [| Value.Int 1; Value.Text "a" |]; [| Value.Int 2; Value.Text "b" |] ] };
      Wire.Receipt { group = 4; things = [ -1, 65536; -2, 65537 ] }; Wire.Pong "x"; Wire.Status [ "a", "b" ];
      Wire.Start { id = "0123456789abcdef"; vseq = 77; runs = [ 40, 90; 0, 40 ] };
      Wire.Err { code = "denied"; message = "no" }; Wire.Viewed (Wire.view_base + 3); Wire.Unviewed;
      Wire.Grouped
        { groups =
            [ { Group.n = 9; time = 1_700_000_000_123; by = 7; why = "import"; first_new = 0; count_new = 0;
                changes = [| { Group.kind = Added; e = 65536; p = 16; v = Value.Text "Lyon" }; { kind = Underived; e = 65537; p = 17; v = Value.Int 3 } |] }, 2;
              { Group.n = 4; time = 0; by = 0; why = ""; first_new = 0; count_new = 0; changes = [||] }, 1200 ];
          before = Some 4 };
      Wire.Reverted { receipt = { group = 12; things = [] }; reverted = 3; skipped = [ 65536, 16, Value.Text "Paris", 11 ]; kept = 1 };
      Wire.RdfLoaded { load = 65540; triples = 12; skipped = 3; groups = [ 7; 8 ]; outside = [ "owl:hasKey", 2, [ "a"; "b" ] ] };
      Wire.Records
        [ { load = 65541; name = Some "schema"; ontology = Some "http://e/o"; version = None; imports = [ "http://e/i" ]; groups = [ 3; 4 ]; digest = "00ff" } ];
      Wire.Extracted { signature = [ "http://e/A"; "p" ]; axioms = [ "SubClassOf(<http://e/A> <http://e/B>)" ]; rules = [ "r" ]; text = Some "" };
      Wire.Extracted { signature = []; axioms = []; rules = []; text = None } ]
  in
  List.iter
    (fun rep ->
      let kind = match rep with
        | Wire.Welcome _ -> Wire.k_hello | Opened _ -> Wire.k_open | Facts _ -> Wire.k_get | Rows _ -> Wire.k_find
        | Receipt _ -> Wire.k_write | Pong _ -> Wire.k_ping | Status _ -> Wire.k_admin | Start _ -> Wire.k_follow
        | Unwatched -> Wire.k_unwatch | Data _ -> Wire.k_load | Erased -> Wire.k_erase | Err _ -> Wire.k_get
        | Proofs _ -> Wire.k_why | Viewed _ -> Wire.k_view | Unviewed -> Wire.k_unview | Grouped _ -> Wire.k_groups
        | Reverted _ -> Wire.k_revert | RdfLoaded _ -> Wire.k_rdf_load | Records _ -> Wire.k_rdf_loads | Extracted _ -> Wire.k_module in
      let flags = match rep with Wire.Err _ -> Wire.f_error | _ -> 0 in
      let b = Buffer.create 64 in
      Wire.put_reply b rep;
      let bytes = Buffer.to_bytes b in
      check (Wire.get_reply kind flags (Codec.reader bytes 0 (Bytes.length bytes)) = rep) "wire: a reply round trips")
    replies;
  (* a server's place after Welcome's fields (Wire.place): none from an older server, with or without the members of
     a Raft cluster; a Welcome with it still reads as before (an older program skips it) *)
  let w = Wire.Welcome { server = "s"; cluster = "c"; session = 9; frame = 16; inflight = 3 } in
  let place tail =
    let b = Buffer.create 64 in
    Wire.put_reply b w;
    tail b;
    let bytes = Buffer.to_bytes b in
    Wire.get_reply Wire.k_hello 0 (Codec.reader bytes 0 (Bytes.length bytes)) = w, Wire.place (Codec.reader bytes 0 (Bytes.length bytes)),
    Wire.members (Codec.reader bytes 0 (Bytes.length bytes))
  in
  check (place ignore = (true, None, [])) "wire: a Welcome from an older server says no place";
  check (place (fun b -> Wire.put_members b [ "a:1"; "b:2" ]) = (true, None, [ "a:1"; "b:2" ])) "wire: nor one with a Raft cluster's members alone";
  check (place (fun b -> Wire.put_place b ~members:[] ~role:Wire.r_replica ~writes_to:"p:7400" ~peers:[ "p:7400" ]) = (true, Some (Wire.r_replica, "p:7400", [ "p:7400" ]), []))
    "wire: a replica's place: where writes go, its peers";
  check (place (fun b -> Wire.put_place b ~members:[ "a:1"; "b:2"; "c:3" ] ~role:Wire.r_follower ~writes_to:"b:2" ~peers:[ "b:2"; "c:3" ])
         = (true, Some (Wire.r_follower, "b:2", [ "b:2"; "c:3" ]), [ "a:1"; "b:2"; "c:3" ]))
    "wire: a Raft follower's place, after the members an older program reads";
  check (place (fun b -> Wire.put_place b ~members:[] ~role:Wire.r_writes ~writes_to:"" ~peers:[]) = (true, Some (Wire.r_writes, "", []), []))
    "wire: a single server's place: it takes writes";
  (* a count larger than the bytes left is refused before anything is allocated *)
  let b = Buffer.create 16 in
  Codec.put_varint b 0; Codec.put_varint b 1; Codec.put_varint b 1_000_000_000;
  let bytes = Buffer.to_bytes b in
  check (match Wire.get_reply Wire.k_get 0 (Codec.reader bytes 0 (Bytes.length bytes)) with _ -> false | exception Codec.Short -> true)
    "wire: a huge count is refused"

(* ---- origins and sessions ---- *)

let origins () =
  let o = { Origin.token = "web"; session = 123456789; serial = 42; floor = 40 } in
  check (Origin.parse (Origin.wrap o "pay invoice") = Some (o, "pay invoice")) "origin: round trip";
  check (Origin.parse "pay invoice" = None && Origin.why "pay" = "pay") "origin: an application's why alone";
  check (Origin.why (Origin.wrap o "") = "") "origin: an empty why";
  check (Sessions.things [ Resolve.Add (-2, 16, Link (-1)); Add (-1, 17, Int 1); Add (70000, 18, Link (-3)) ] 100
         = [ -2, 100; -1, 101; -3, 102 ]) "sessions: new things in order of first use";
  let t = Sessions.create () in
  let got = ref [] in
  let k r = got := r :: !got in
  let p = match Sessions.start t ~sid:5 ~token:"w" ~serial:1 ~floor:1 ~published:10 ~now:0 [] k with Sessions.Fresh p -> p | _ -> failwith "fresh" in
  check (Sessions.start t ~sid:5 ~token:"w" ~serial:1 ~floor:1 ~published:10 ~now:0 [] k = Sessions.Wait) "sessions: a resend in flight waits";
  check (match Sessions.start t ~sid:5 ~token:"x" ~serial:2 ~floor:1 ~published:10 ~now:0 [] k with Sessions.Refuse ("denied", _) -> true | _ -> false)
    "sessions: another token's session is refused";
  let g, _ = Sessions.snapshot t ~published:12 ~now:0 in
  check (g = 10) "sessions: the checkpoint stops before a write in flight";
  Sessions.finish t p (Ok { Engine.group = 11; things = [] });
  check (List.length !got = 2) "sessions: both waiters answered";
  check (Sessions.start t ~sid:5 ~token:"w" ~serial:1 ~floor:1 ~published:12 ~now:0 [] k = Sessions.Replay { Engine.group = 11; things = [] })
    "sessions: a resend after the end gets the receipt";
  let g, bytes = Sessions.snapshot t ~published:12 ~now:0 in
  check (g = 12) "sessions: nothing in flight: the published group";
  (match Sessions.decode bytes with
   | Some (12, t') ->
     check (Sessions.start t' ~sid:5 ~token:"w" ~serial:1 ~floor:1 ~published:12 ~now:0 [] k = Sessions.Replay { Engine.group = 11; things = [] })
       "sessions: the checkpoint keeps the receipt"
   | _ -> check false "sessions: the checkpoint decodes");
  Bytes.set bytes 20 (Char.chr (Char.code (Bytes.get bytes 20) lxor 1));
  check (Sessions.decode bytes = None) "sessions: a damaged checkpoint is refused";
  check (match Sessions.start t ~sid:5 ~token:"w" ~serial:3 ~floor:3 ~published:12 ~now:0 [] k with Sessions.Fresh _ -> true | _ -> false)
    "sessions: a new serial";
  check (match Sessions.start t ~sid:5 ~token:"w" ~serial:1 ~floor:1 ~published:12 ~now:0 [] k with Sessions.Refuse ("invalid", _) -> true | _ -> false)
    "sessions: a serial below the floor is refused"

(* ---- the rights of every token against every request, through the core (G16) ---- *)

let rights () =
  let sim = Sim_disk.create (Rng.make 5) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/d";
  let open_db name =
    let e = Result.get_ok (Engine.open_ disk ("/d/" ^ name)) in
    e, { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name; index = (if name = "shop" then 0 else 1); dir = "/d/" ^ name; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
         more = (fun () -> []); hub = (fun () -> Live.create (Atomic.get e.published) ~tag:0 ~durable:max_int);
         files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) ("/d/" ^ name ^ "/vault") }
  in
  let e0, d0 = open_db "shop" and e1, d1 = open_db "stock" in
  let mk name databases admin = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin } in
  let toks =
    Tokens.with_tokens Tokens.empty
      [ mk "w" [ "shop", Tokens.Write ] false; mk "r" [ "shop", Tokens.Read ] false; mk "o" [ "stock", Tokens.Write ] false;
        mk "a" [] true; mk "s" [ "sh*", Tokens.Read ] false ]
  in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d0; d1 |] ~tokens:toks ~now:disk.now ~new_session:(let n = ref 0 in fun () -> incr n; !n) () in
  let engines = [| e0; e1 |] in
  let submit (d : Core.db) ops by why k =
    let e = engines.(d.index) in
    let b = Engine.prepare e [| ops, by, why |] in
    k (Engine.commit e b).(0)
  in
  let session tok =
    let out = Buffer.create 256 in
    let rec c = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in
    let c = Lazy.force c in
    let ask req =
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id:1 ~kind:(Wire.request_kind req) ~flags:0 b;
      let bytes = Buffer.to_bytes f in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      if Bytes.length s = 0 then None
      else
        let len = Wire.u32 s 0 in
        Some (Wire.get_reply (Bytes.get_uint8 s 8) (Bytes.get_uint8 s 9) (Codec.reader s Wire.header (len - 6)))
    in
    ignore (ask (Wire.Hello { version = Wire.version; token = "cph_" ^ tok; program = "t"; session = 0 }));
    ask
  in
  let q = { Query.vars = 1; where = [ { Query.e = Var 0; p = Schema.p_name; v = Val (Text "cepheus/name") } ]; ranges = [] } in
  let requests db =
    [ "Open", Wire.Open (if db = 0 then "shop" else "stock"), `Read; "Get", Wire.Get { db; thing = 1 }, `Read;
      "Find", Wire.Find { db; query = q; select = Wire.Give [||]; extra = []; order = Top.none; timeout = 0 }, `Read;
      "Write", Wire.Write { expire = []; db; serial = 0; floor = 0; by = 0; why = "t"; ops = [] }, `Write ]
  in
  let right tok db = match tok, db with "w", 0 -> `Write | "r", 0 -> `Read | "o", 1 -> `Write | "s", 0 -> `Read | _ -> `None in
  List.iter
    (fun tok ->
      let ask = session tok in
      List.iter
        (fun db ->
          List.iter
            (fun (what, req, need) ->
              let has = match right tok db, need with `Write, _ -> true | `Read, `Read -> true | _ -> false in
              match ask req with
              | Some (Wire.Err { code = "denied"; _ }) -> check (not has) "rights: %s denied %s on database %d" tok what db
              | Some (Wire.Err e) -> check false "rights: %s %s on %d: %s %s" tok what db e.code e.message
              | Some _ -> check has "rights: %s may not %s on database %d" tok what db
              | None -> check false "rights: no reply")
            (requests db))
        [ 0; 1 ];
      (match ask (Wire.Admin "status") with
       | Some (Wire.Status _) -> check (tok = "a") "rights: status for %s" tok
       | Some (Wire.Err { code = "denied"; _ }) -> check (tok <> "a") "rights: status denied to %s" tok
       | _ -> check false "rights: status");
      (* Follow: a reader's right is enough; granted, the core answers nothing (the transport takes the connection) *)
      List.iter
        (fun db ->
          let ask = session tok in
          match ask (Wire.Follow db) with
          | None -> check (right tok db <> `None) "rights: %s may not follow database %d" tok db
          | Some (Wire.Err { code = "denied"; _ }) -> check (right tok db = `None) "rights: %s denied following database %d" tok db
          | Some _ -> check false "rights: a reply to Follow")
        [ 0; 1 ])
    [ "w"; "r"; "o"; "a"; "s" ];
  (* Sort, Limit and After through the server: the rows the engine gives on the same view, in its order, and an After
     without Sort refused *)
  (let ask = session "r" in
   let q = { Query.vars = 2; where = [ { Query.e = Var 0; p = Schema.p_name; v = Var 1 } ]; ranges = [] } in
   let order = { Top.keys = [ { col = 0; desc = true } ]; limit = 2; after = None } in
   let want =
     let a = Answer.answer ~order (d0.view ()) q (Wire.Give [| 1 |]) in
     List.init a.n (fun i -> [| Store.value (d0.view ()) (a.typ 0) (a.word i 0) |])
   in
   (match ask (Wire.Find { db = 0; query = q; select = Wire.Give [| 1 |]; extra = []; order; timeout = 0 }) with
    | Some (Wire.Rows r) -> check (List.length want = 2 && r.rows = want) "order: the server's rows are the engine's, sorted and cut"
    | _ -> check false "order: no rows");
   match ask (Wire.Find { db = 0; query = q; select = Wire.Give [| 1 |]; extra = []; order = { Top.none with after = Some [| Value.Text "a" |] }; timeout = 0 }) with
   | Some (Wire.Err { code = "invalid"; _ }) -> check true ""
   | _ -> check false "order: After without Sort is refused");
  (* an unknown token, and requests before Hello *)
  let ask = session "nobody" in
  check (match ask (Wire.Get { db = 0; thing = 1 }) with Some (Wire.Err { code = "auth"; _ }) -> true | _ -> false) "rights: an unknown token";
  (* a token removed from the table: its connection is refused at its next request *)
  let ask = session "w" in
  check (match ask (Wire.Get { db = 0; thing = 1 }) with Some (Wire.Facts _) -> true | _ -> false) "rights: w reads";
  Atomic.set srv.tokens (Tokens.with_tokens Tokens.empty (List.filter (fun (t : Tokens.token) -> t.name <> "w") toks.tokens));
  check (match ask (Wire.Get { db = 0; thing = 1 }) with Some (Wire.Err { code = "auth"; _ }) -> true | _ -> false) "rights: a removed token";
  (* rights narrowed: write to read *)
  Atomic.set srv.tokens toks;
  let ask = session "w" in
  Atomic.set srv.tokens (Tokens.with_tokens Tokens.empty (mk "w" [ "shop", Tokens.Read ] false :: toks.tokens |> List.filteri (fun i _ -> i <> 1)));
  check (match ask (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops = [] }) with Some (Wire.Err { code = "denied"; _ }) -> true | _ -> false)
    "rights: narrowed at the next request";
  (* a why with the server's marker is refused: a program cannot write another's origin *)
  Atomic.set srv.tokens toks;
  let ask = session "w" in
  check (match ask (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = Origin.marker ^ "x"; ops = [] }) with Some (Wire.Err { code = "invalid"; _ }) -> true | _ -> false)
    "rights: a forged origin is refused";
  (* a frame over the limit closes the connection before its body is read *)
  let c = Core.connect srv ~flush:(fun () -> ()) ~submit in
  let big = Bytes.create 10 in
  Bytes.set_int32_le big 0 (Int32.of_int (Wire.max_frame + 1));
  check (snd (Core.input ~arrived:0 c big 0 10) = Core.Shut) "rights: a frame over 16 MiB closes"


(* Every token file of the old forms reads the same and is written back byte for byte (the writer of main wrote
   exactly this); the new form of rights per kind, and cepheus token add's DB=read:K,K;add:K. *)
let tokens_golden () =
  let h1 = String.make 64 'a' and h2 = String.make 64 'b' and h3 = String.make 64 'c' in
  let old =
    "# Cepheus tokens: written by `cepheus token`; the server reloads this file when it changes.\n\n[[token]]\nname = \"shop-web\"\nhash = \"blake2b-256:"
    ^ h1 ^ "\"\ndatabases = { shop = \"write\", stock = \"read\" }\n\n[[token]]\nname = \"ops\"\nhash = \"blake2b-256:" ^ h2
    ^ "\"\nadmin = true\n\n[[token]]\nname = \"both\"\nhash = \"blake2b-256:" ^ h3 ^ "\"\ndatabases = { shop = \"read\" }\nadmin = true\n"
  in
  let t = Tokens.of_toml (Toml.parse old) in
  let rights = List.map (fun (k : Tokens.token) -> k.name, k.databases, k.admin) t.tokens in
  check (rights = [ "shop-web", [ "shop", Tokens.Write; "stock", Tokens.Read ], false; "ops", [], true; "both", [ "shop", Tokens.Read ], true ])
    "tokens: an old file reads as before";
  check (Tokens.to_toml t = old) "tokens: an old file is written back byte for byte";
  let kinds = Tokens.Kinds { read = [ "compte"; "transaction" ]; add = [ "transaction" ]; graphs = [] } in
  let t2 = Tokens.with_tokens Tokens.empty [ { name = "compta-web"; hash = String.make 32 'x'; databases = [ "compta", kinds; "shop", Tokens.Read ]; admin = false } ] in
  let text = Tokens.to_toml t2 in
  check (List.exists (fun l -> l = "databases = { compta = { read = [\"compte\", \"transaction\"], add = [\"transaction\"] }, shop = \"read\" }") (String.split_on_char '\n' text))
    "tokens: rights per kind written as the design says";
  check ((Tokens.of_toml (Toml.parse text)).tokens = t2.tokens) "tokens: rights per kind round trip";
  check (Tokens.right_of_name "read:compte,transaction;add:transaction" = Some kinds) "tokens: DB=read:K,K;add:K";
  check (Tokens.right_name kinds = "read:compte,transaction;add:transaction") "tokens: a right per kind listed as it is given";
  check (Tokens.right_of_name "add:transaction" = Some (Tokens.Kinds { read = []; add = [ "transaction" ]; graphs = [] })) "tokens: add only";
  check (List.for_all (fun r -> Tokens.right_of_name r = None) [ ""; "reed"; "read:"; "read:A"; "delete:x"; "read:a;;add:b"; "read:a:b" ]) "tokens: bad rights refused";
  check (Tokens.right_of_name "read" = Some Tokens.Read && Tokens.right_of_name "write" = Some Tokens.Write) "tokens: read and write as before";
  check (Tokens.kind_of "client/City" = "client" && Tokens.kind_of "plain" = "plain") "tokens: a property's kind";
  let bad doc = match Tokens.of_toml (Toml.parse doc) with _ -> false | exception Config.Bad _ -> true in
  let head = "[[token]]\nname = \"x\"\nhash = \"blake2b-256:" ^ h1 ^ "\"\n" in
  check (bad (head ^ "databases = { compta = { read = [] } }\n")) "tokens: a right per kind of no kind is refused";
  check (bad (head ^ "databases = { compta = { delete = [\"a\"] } }\n")) "tokens: an unknown right per kind is refused";
  check (bad (head ^ "databases = { compta = { read = [\"Upper\"] } }\n")) "tokens: a kind's name in small letters";
  check (bad (head ^ "databases = { compta = { read = \"a\" } }\n")) "tokens: kinds in a list"

(* Rights per kind through the core: questions checked when they arrive, writes at each fact and declaration, Get's
   facts of the kinds read only, no local reads. *)
let rights_kinds () =
  let sim = Sim_disk.create (Rng.make 7) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/k";
  let e = Result.get_ok (Engine.open_ disk "/k/compta") in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "compta"; index = 0; dir = "/k/compta"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> Live.create (Atomic.get e.published) ~tag:0 ~durable:max_int);
            files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/k/compta/vault" } in
  let mk name databases = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin = false } in
  let kinds = Tokens.Kinds { read = [ "compte"; "transaction" ]; add = [ "transaction" ]; graphs = [] } in
  let toks = Tokens.with_tokens Tokens.empty
      [ mk "w" [ "compta", Tokens.Write ]; mk "k" [ "compta", kinds ]; mk "add" [ "compta", Tokens.Kinds { read = []; add = [ "transaction" ]; graphs = [] } ] ] in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let n = ref 0 in fun () -> incr n; !n) () in
  let submit (_ : Core.db) ops by why k = let b = Engine.prepare e [| ops, by, why |] in k (Engine.commit e b).(0) in
  let session tok =
    let out = Buffer.create 256 in
    let rec c = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in
    let c = Lazy.force c in
    let ask req =
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id:1 ~kind:(Wire.request_kind req) ~flags:0 b;
      let bytes = Buffer.to_bytes f in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      if Bytes.length s = 0 then None
      else Some (Wire.get_reply (Bytes.get_uint8 s 8) (Bytes.get_uint8 s 9) (Codec.reader s Wire.header (Wire.u32 s 0 - 6)))
    in
    ignore (ask (Wire.Hello { version = Wire.version; token = "cph_" ^ tok; program = "t"; session = 0 }));
    ask
  in
  let declare p name typ = List.map (fun (e, p, v) -> Resolve.Add (e, p, v)) (Schema.facts p { Schema.name; typ; many = false; unique = false }) in
  let write ask ops = ask (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops }) in
  let ok = function Some (Wire.Receipt _) -> true | _ -> false in
  let denied = function Some (Wire.Err { code = "denied"; _ }) -> true | _ -> false in
  let w = session "w" and k = session "k" and a = session "add" in
  check (ok (write w (declare 16 "compte/Name" Ttext @ declare 17 "transaction/Amount" Tint @ declare 18 "secret/Note" Ttext))) "kinds: declared by a writer";
  let made = write w [ Add (-1, 16, Text "Ada"); Add (-1, 17, Int 90); Add (-1, 18, Text "hush") ] in
  check (ok made) "kinds: facts of three kinds";
  let thing = match made with Some (Wire.Receipt { things = (_, t) :: _; _ }) -> t | _ -> 0 in
  let q ps = { Query.vars = 2; where = List.map (fun p -> { Query.e = Var 0; p; v = Var 1 }) ps; ranges = [] } in
  let find ask ps = ask (Wire.Find { db = 0; query = q ps; select = Wire.Give [||]; extra = []; order = Top.none; timeout = 0 }) in
  let watch ask ps = ask (Wire.Watch { db = 0; query = q ps; select = Wire.Give [||]; from = 0; wextra = []; worder = Question.Top.none; wtimeout = 0 }) in
  check (match find k [ 17 ] with Some (Wire.Rows _) -> true | _ -> false) "kinds: a question on a kind read";
  check (denied (find k [ 18 ]) && denied (find k [ 16; 18 ])) "kinds: a question that touches a kind not read is denied";
  check (denied (watch k [ 18 ])) "kinds: a watch too, when it arrives";
  check (not (denied (watch k [ 16; 17 ]))) "kinds: a watch of kinds read";
  (match k (Wire.Get { db = 0; thing }) with
   | Some (Wire.Facts f) -> check (List.sort compare (List.map fst f.facts) = [ 16; 17 ]) "kinds: Get gives the facts of the kinds read only"
   | _ -> check false "kinds: Get");
  (match w (Wire.Get { db = 0; thing }) with
   | Some (Wire.Facts f) -> check (List.length f.facts = 3) "kinds: a write token's Get as before"
   | _ -> check false "kinds: Get of w");
  check (ok (write k [ Add (-1, 17, Int 5) ])) "kinds: a fact of a kind added";
  check (denied (write k [ Add (-1, 16, Text "Bo") ])) "kinds: a fact of a kind not added is denied";
  check (denied (write k [ Add (-1, 17, Int 1); Add (-1, 18, Text "x") ])) "kinds: a group with one such fact, all of it";
  check (ok (write k (declare 19 "transaction/Date" Tdate))) "kinds: declaring a property of a kind added";
  check (denied (write k (declare 20 "secret/More" Ttext))) "kinds: declaring one of another kind is denied";
  check (denied (write k [ Add (21, Schema.p_name, Text "r"); Add (21, Schema.p_rule, Text "x") ])) "kinds: rules are for write tokens";
  check (denied (k (Wire.Follow 0))) "kinds: no local reads";
  check (not (denied (w (Wire.Follow 0)))) "kinds: a write token still follows";
  check (match k (Wire.Open "compta") with Some (Wire.Opened _) -> true | _ -> false) "kinds: Open";
  check (ok (write a [ Add (-1, 17, Int 7) ]) && denied (find a [ 17 ])) "kinds: add only: writes, reads nothing";
  (* Incr adds to its counter's kind and to its into's: both must be kinds the token adds *)
  check (ok (write w (declare 22 "transaction/Number" Tint @ declare 23 "compte/Next" Tint))) "kinds: counters declared";
  check (ok (write k [ Incr (-1, 17, 1, Some (-2, 22)) ])) "kinds: an Incr within the kinds added";
  check (denied (write k [ Incr (thing, 23, 1, None) ])) "kinds: an Incr of a counter of a kind not added is denied";
  check (denied (write k [ Incr (-1, 17, 1, Some (thing, 23)) ])) "kinds: an Incr into a kind not added is denied";
  check (denied (write a [ Incr (-1, 22, 1, Some (-2, 16)) ])) "kinds: add only, into another kind: denied";
  check (ok (write a [ Incr (-1, 22, 1, Some (-2, 17)) ])) "kinds: add only, within its kind: written";
  (* links that name a kind: a link fact reads its kind; a Delete, and a retraction of a fact of a kind links name,
     need every kind it may reach: to add to those a cascade or a clear reaches, to read those whose links refuse *)
  let link p kind od = [ Resolve.Expect (p, Schema.p_to, None); Add (p, Schema.p_to, Text kind); Add (p, Schema.p_delete, Text od) ] in
  check (ok (write w (declare 24 "transaction/Of" Tlink @ link 24 "compte" "cascade" @ declare 25 "secret/Of" Tlink @ link 25 "transaction" "refuse")))
    "kinds: links declared";
  let compte = match write w [ Add (-1, 16, Text "Cy") ] with Some (Wire.Receipt { things = (_, t) :: _; _ }) -> t | _ -> 0 in
  check (ok (write k [ Add (-1, 17, Int 3); Add (-1, 24, Link compte) ])) "kinds: a link to a kind read";
  check (denied (write a [ Add (-1, 17, Int 3); Add (-1, 24, Link compte) ])) "kinds: a link to a kind not read is denied (its refusal would tell)";
  let tr = match write w [ Add (-1, 17, Int 4); Add (-1, 24, Link compte) ] with Some (Wire.Receipt { things = (_, t) :: _; _ }) -> t | _ -> 0 in
  check (denied (write k [ Delete (compte, "compte") ])) "kinds: a Delete of a kind not added is denied";
  check (denied (write w [ Delete (tr, "nothing") ]) = false) "kinds: a write token's Delete is not denied";
  (* k adds transaction, reads compte and transaction, not secret: a transaction's deletion meets secret's refuse *)
  check (denied (write k [ Delete (tr, "transaction") ])) "kinds: a Delete whose links refuse from a kind not read is denied";
  check (denied (write k [ Retract (tr, 17, Int 4) ])) "kinds: so is a retraction of a fact of that kind";
  check (ok (write w [ Delete (tr, "transaction") ])) "kinds: a write token deletes it";
  check (ok (write w [ Delete (compte, "compte") ])) "kinds: and a compte, its transactions with it (cascade)";
  (* every operator under rights per kind, on random questions: denied when any pattern, those inside Not and Or too,
     names a kind the token may not read (16 and 17 read, 18 not); else the rows a write token gets, in the same
     order, whatever Sort, Limit and After a client sends (a cursor made by hand included) *)
  (* 16 and 18 searchable: a Match reads its fields as a pattern reads its property *)
  check (ok (write w [ Add (16, Schema.p_search, Text "simple"); Add (18, Schema.p_search, Text "simple") ])) "kinds: two searchable fields";
  for i = 1 to 30 do ignore (write w [ Add (-1, 16, Text (Printf.sprintf "n%d" (i mod 7))); Add (-1, 17, Int (i mod 5)); Add (-1, 18, Text (Printf.sprintf "s%d" (i mod 3))) ]) done;
  let r = Rng.make 41 in
  let leaks = ref 0 and denials = ref 0 and answered = ref 0 in
  let typ p = if p = 17 then Value.Tint else Ttext in
  let sample p = if p = 17 then Value.Int (Rng.int r 6) else if p = 16 then Text (Printf.sprintf "n%d" (Rng.int r 8)) else Text (Printf.sprintf "s%d" (Rng.int r 4)) in
  for _ = 1 to 600 do
    let pk () = 16 + Rng.int r 3 in
    let top = pk () and np = pk () and oa = pk () and ob = pk () in
    let uses = ref [ top ] in
    let extra = ref [] and vars = ref 2 in
    let fresh () = let x = !vars in incr vars; x in
    if Rng.bool r then (uses := np :: !uses; extra := Ask.Not [ Pattern { e = Var 0; p = np; v = Val (sample np) } ] :: !extra);
    if Rng.bool r && oa <> ob then begin
      uses := oa :: ob :: !uses;
      let a = fresh () and b = fresh () in
      extra := Ask.Or [ [ Pattern { e = Var 0; p = oa; v = Var a } ]; [ Pattern { e = Var 0; p = ob; v = Var b } ] ] :: !extra
    end;
    if Rng.bool r then extra := Ask.In (1, List.init (1 + Rng.int r 3) (fun _ -> sample top)) :: !extra;
    (* an Optional, read like a pattern; a Less between the question's variables *)
    if Rng.int r 3 = 0 then (let p = pk () in uses := p :: !uses; extra := Ask.Optional { e = Var 0; p; v = Var (fresh ()) } :: !extra);
    if Rng.int r 4 = 0 then extra := Ask.Less_or_equal (1, 1) :: !extra;
    (* a Match on a searchable field: denied when its field's kind is not read, the same rows otherwise *)
    if Rng.int r 3 = 0 then begin
      let f = if Rng.bool r then 16 else 18 in
      uses := f :: !uses;
      extra := Ask.Match (-1, 0, [ (f, 1.) ], Printf.sprintf "n%d OR s%d" (Rng.int r 7) (Rng.int r 3)) :: !extra
    end;
    let q = { Query.vars = !vars; where = [ { e = Var 0; p = top; v = Var 1 } ]; ranges = [] } in
    let order =
      if Rng.bool r then Top.none
      else { Top.keys = [ { col = 1; desc = Rng.bool r } ]; limit = Rng.int r 4;
             after = (if Rng.bool r then Some [| Value.Link (65536 + Rng.int r 100); sample top |] else None) } in
    let req = Wire.Find { db = 0; query = q; select = Wire.Give [| 0; 1 |]; extra = !extra; order; timeout = 0 } in
    let readable = List.for_all (fun p -> p <> 18) !uses in
    ignore typ;
    match k req, w req with
    | Some (Wire.Err { code = "denied"; _ }), _ -> incr denials; if readable then incr leaks
    | Some (Wire.Rows a), Some (Wire.Rows b) -> incr answered; if (not readable) || a.rows <> b.rows then incr leaks
    | Some (Wire.Err e), Some (Wire.Err e') -> if e.code <> e'.code then incr leaks
    | _ -> incr leaks
  done;
  check (!leaks = 0 && !denials > 100 && !answered > 100) "kinds: every operator, Sort and After under rights per kind (%d denied, %d answered, %d wrong)" !denials !answered !leaks;
  check (denied (k (Wire.Watch { db = 0; query = q [ 16 ]; select = Wire.Give [||]; from = 0; wextra = [ Ask.Not [ Pattern { e = Var 0; p = 18; v = Var 2 } ] ]; worder = Question.Top.none; wtimeout = 0 })))
    "kinds: a watch with a Not over a kind not read is denied";
  check (denied (k (Wire.Find { db = 0; query = { (q [ 16 ]) with vars = 3 }; select = Wire.Give [||]; extra = [ Ask.Optional { e = Var 0; p = 18; v = Var 2 } ]; order = Question.Top.none; timeout = 0 })))
    "kinds: an Optional of a kind not read is denied, as a pattern";
  (* the bounds, each with its error; the work budget; a cursor by hand that is not a row *)
  let invalid = function Some (Wire.Err { code = "invalid"; _ }) -> true | _ -> false in
  let fq ?(extra = []) ?(order = Top.none) () = w (Wire.Find { db = 0; query = q [ 16 ]; select = Wire.Give [||]; extra; order; timeout = 0 }) in
  check (invalid (fq ~order:{ Top.keys = [ { col = 0; desc = false } ]; limit = Top.max_limit + 1; after = None } ())) "bounds: Limit";
  check (invalid (fq ~extra:[ Ask.In (1, List.init (Ask.max_in + 1) (fun i -> Value.Text (string_of_int i))) ] ())) "bounds: In's values";
  check (invalid (fq ~extra:(List.init 4 (fun _ -> Ask.Or [ [ Pattern { e = Var 0; p = 16; v = Var 1 } ]; [ Pattern { e = Var 0; p = 17; v = Var 2 } ];
                                                        [ Pattern { e = Var 0; p = 18; v = Var 3 } ] ])) ())) "bounds: the Ors' product";
  check (invalid (fq ~extra:(List.init 70 (fun _ -> Ask.Not [ Pattern { e = Var 0; p = 18; v = Val (Text "x") } ])) ())) "bounds: operators";
  check (invalid (fq ~order:{ Top.keys = [ { col = 0; desc = false } ]; limit = 2; after = Some [| Value.Text "not a link"; Text "a" |] } ())) "bounds: a cursor of other types";
  check (invalid (fq ~order:{ Top.keys = [ { col = 0; desc = false } ]; limit = 2; after = Some [| Value.Link 1 |] } ())) "bounds: a cursor short of a column";
  let saved = !Answer.question_budget in
  Answer.question_budget := 10;
  check (match fq () with Some (Wire.Err { code = "too_large"; _ }) -> true | _ -> false) "bounds: the question's work budget";
  Answer.question_budget := saved;
  check (match fq () with Some (Wire.Rows _) -> true | _ -> false) "bounds: within its budget"

(* Rights per kind with equality: cepheus/same (the classes the rules make) is read as a derived fact, through what the
   equalities read; and with equality, every property's facts may be rewritten, so its readers must read that too *)
let rights_equality () =
  let db = fork empty in
  let[@warning "-8"] (Ok [ ax; by_ ]) = declare db [ prop ~many:true "a/x" Tlink; prop ~many:true "b/y" Tlink ] in
  let same_rule =
    { name = "a-key"; vars = 3; where = [ { e = Var 0; p = ax; v = Var 2 }; { e = Var 1; p = ax; v = Var 2 } ]; ranges = [];
      head = Give { e = Var 0; p = Schema.p_same; v = Var 1 } }
  in
  ignore (Result.get_ok (define db [ same_rule ]));
  let v = view db in
  let k read = Tokens.Kinds { read; add = []; graphs = [] } in
  check (not (Core.reads_prop v (k [ "b" ]) Schema.p_same)) "equality and kinds: cepheus/same unread without the kind the equalities read";
  check (Core.reads_prop v (k [ "a" ]) Schema.p_same) "equality and kinds: cepheus/same read with it";
  check (not (Core.reads_prop v (k [ "b" ]) by_)) "equality and kinds: b's facts may be rewritten by a's equalities: unread without a";
  check (Core.reads_prop v (k [ "a"; "b" ]) by_) "equality and kinds: read with both"

(* Rights per kind with rules: a token sees a property's facts, derived ones included, only when it reads the kind
   of the property and every kind those facts can come from through the rules. Random rules (across kinds, over a
   variable property too) and random facts, written by a write token; tokens reading some kinds; after every group,
   each token's Get of each thing and its questions against the oracle's own reckoning from the rules (not
   Reason.sources). And a refusal by a constraint names only the constraint to such a token. *)
let rights_derived () =
  let kinds_of = [| "a"; "a"; "b"; "c"; "c" |] in
  let names = [| "a/x"; "a/n"; "b/y"; "c/z"; "c/meta" |] in
  let types = [| Value.Tlink; Tint; Tlink; Tlink; Tlink |] in
  let readers = [ [ "a" ]; [ "a"; "b" ]; [ "b"; "c" ]; [ "a"; "b"; "c" ]; [] ] in
  for seed = 1 to 25 do
    let r = Rng.make (1000 + seed) in
    let sim = Sim_disk.create (Rng.make seed) in
    let disk = Sim_disk.disk sim in
    disk.mkdir "/r";
    let e = Result.get_ok (Engine.open_ disk "/r/db") in
    let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "db"; index = 0; dir = "/r/db"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
              more = (fun () -> []); hub = (fun () -> Live.create (Atomic.get e.published) ~tag:0 ~durable:max_int);
              files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/r/db/vault" } in
    let mk name databases = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin = false } in
    let kt i ks = mk (Printf.sprintf "k%d" i) [ "db", Tokens.Kinds { read = ks; add = [ "a" ]; graphs = [] } ] in
    let toks = Tokens.with_tokens Tokens.empty (mk "w" [ "db", Tokens.Write ] :: List.mapi kt readers) in
    let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let n = ref 0 in fun () -> incr n; !n) () in
    let submit (_ : Core.db) ops by why k = let b = Engine.prepare e [| ops, by, why |] in k (Engine.commit e b).(0) in
    let session () =
      let out = Buffer.create 256 in
      let rec c = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in
      let c = Lazy.force c in
      fun req ->
        let b = Buffer.create 64 and f = Buffer.create 64 in
        Wire.put_request b req;
        Wire.add_frame f ~id:1 ~kind:(Wire.request_kind req) ~flags:0 b;
        let bytes = Buffer.to_bytes f in
        ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
        c.flush ();
        let s = Buffer.to_bytes out in
        Buffer.clear out;
        if Bytes.length s = 0 then None
        else Some (Wire.get_reply (Bytes.get_uint8 s 8) (Bytes.get_uint8 s 9) (Codec.reader s Wire.header (Wire.u32 s 0 - 6)))
    in
    let hello ask tok = ignore (ask (Wire.Hello { version = Wire.version; token = "cph_" ^ tok; program = "t"; session = 0 })); ask in
    let w = hello (session ()) "w" in
    let ks = List.mapi (fun i k -> k, hello (session ()) (Printf.sprintf "k%d" i)) readers in
    let write ask ops = ask (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops }) in
    let decl = List.concat (List.init 5 (fun i -> List.map (fun (e, p, v) -> Resolve.Add (e, p, v)) (Schema.facts (16 + i) { Schema.name = names.(i); typ = types.(i); many = true; unique = false }))) in
    ignore (write w decl);
    let things = match write w (List.init 6 (fun i -> Resolve.Add (-(i + 1), 17, Value.Int i))) with
      | Some (Wire.Receipt { things; _ }) -> Array.of_list (List.map snd things) | _ -> [||] in
    (* a constraint's refusal, to a token that may not read every kind: its name only (before any fact of a/x or b/y) *)
    ignore (write w [ Add (60, Schema.p_name, Text "no-a-b"); Add (60, Schema.p_rule, Text (Rules.to_text
      { name = "no-a-b"; vars = 2; where = [ { e = Var 0; p = 16; v = Var 1 }; { e = Var 0; p = 18; v = Var 1 } ]; ranges = []; head = Never })) ]);
    ignore (write w [ Add (things.(0), 18, Link things.(1)) ]);
    (match write (snd (List.hd ks)) [ Add (things.(0), 16, Link things.(1)) ] with
     | Some (Wire.Err { code = "invalid"; message }) -> check (message = "constraint no-a-b") "rules and kinds: a constraint's refusal names it only: %s" message
     | _ -> check false "rules and kinds: the constraint must refuse");
    ignore (write w [ Retract (things.(0), 18, Link things.(1)); Retract (60, Schema.p_rule, Text (Rules.to_text
      { name = "no-a-b"; vars = 2; where = [ { e = Var 0; p = 16; v = Var 1 }; { e = Var 0; p = 18; v = Var 1 } ]; ranges = []; head = Never })); Retract (60, Schema.p_name, Text "no-a-b") ]);
    let thing () = things.(Rng.int r (Array.length things)) in
    let links = [| 16; 18; 19 |] in
    let next_rule = ref 30 in
    let rule () =
      let pick () = links.(Rng.int r 3) in
      let x = Query.Var 0 and y = Query.Var 1 and z = Query.Var 2 in
      let rl : Rules.t =
        match Rng.int r 4 with
        | 0 -> { name = "r"; vars = 2; where = [ { e = x; p = pick (); v = y } ]; ranges = []; head = Give { e = x; p = pick (); v = y } }
        | 1 -> { name = "r"; vars = 3; where = [ { e = x; p = pick (); v = y }; { e = y; p = pick (); v = z } ]; ranges = []; head = Give { e = x; p = pick (); v = z } }
        | 2 -> { name = "r"; vars = 4; where = [ { e = Var 3; p = 20; v = Var 2 }; { e = x; p = Rules.prop_var 2; v = y } ]; ranges = []; head = Give { e = x; p = pick (); v = y } }
        | _ -> { name = "r"; vars = 2; where = [ { e = x; p = 17; v = Var 1 } ]; ranges = []; head = Give { e = x; p = pick (); v = x } }
      in
      let id = !next_rule in
      incr next_rule;
      let name = Printf.sprintf "rule%d" id in
      ignore (write w [ Add (id, Schema.p_name, Text name); Add (id, Schema.p_rule, Text (Rules.to_text { rl with name })) ])
    in
    for _ = 1 to 3 do rule () done;
    for g = 1 to 25 do
      if Rng.int r 6 = 0 then rule ()
      else
        ignore (write w (List.init (1 + Rng.int r 3) (fun _ ->
                   match Rng.int r 5 with
                   | 0 -> Resolve.Add (thing (), 20, Link (16 + Rng.int r 5))
                   | 1 -> Retract (thing (), links.(Rng.int r 3), Link (thing ()))
                   | _ -> Add (thing (), links.(Rng.int r 3), Link (thing ())))));
      let v = Atomic.get e.published in
      (* the oracle: the properties each property's facts can come from, from the rules' texts *)
      let rules = List.filter_map (fun (_, (n, t)) -> Result.to_option (Rules.of_text n t)) (Schema.rules v.schema) in
      let from p =
        let seen = Hashtbl.create 8 and any = ref false and q = Queue.create () in
        Queue.add p q;
        while not (Queue.is_empty q) do
          let x = Queue.pop q in
          List.iter
            (fun (rl : Rules.t) ->
              match rl.head with
              | Give h when h.p = x || h.p < 0 ->
                List.iter (fun (a : Query.pattern) -> if a.p < 0 then any := true else if not (Hashtbl.mem seen a.p) then (Hashtbl.replace seen a.p (); Queue.add a.p q)) rl.where
              | _ -> ())
            rules
        done;
        if !any then List.init 5 (fun i -> 16 + i) else Hashtbl.fold (fun k () l -> k :: l) seen []
      in
      let kind p = if p >= 16 && p < 21 then kinds_of.(p - 16) else "?" in
      List.iter
        (fun (kr, ask) ->
          let may p = List.mem (kind p) kr && List.for_all (fun q -> List.mem (kind q) kr) (from p) in
          Array.iter
            (fun t ->
              let want = ref [] in
              Store.iter_facts v t (fun p w -> if may p then want := (p, w) :: !want);
              match ask (Wire.Get { db = 0; thing = t }) with
              | Some (Wire.Facts f) ->
                let got = List.sort compare (List.map (fun (p, x) -> p, Option.get (Store.word v x)) f.facts) in
                check (got = List.sort compare !want) "rules and kinds: seed %d group %d: a token reading %s sees exactly what it may of #%d"
                  seed g (String.concat "," kr) t
              | _ -> check false "rules and kinds: Get")
            things;
          List.iter
            (fun p ->
              let q = { Query.vars = 2; where = [ { Query.e = Var 0; p; v = Var 1 } ]; ranges = [] } in
              match ask (Wire.Find { db = 0; query = q; select = Wire.Give [||]; extra = []; order = Top.none; timeout = 0 }) with
              | Some (Wire.Err { code = "denied"; _ }) -> check (not (may p)) "rules and kinds: seed %d: a question on %d denied only when it may not be read" seed p
              | Some (Wire.Rows _) -> check (may p) "rules and kinds: seed %d: a question on %d answered only when it may be read" seed p
              | _ -> check false "rules and kinds: Find")
            [ 16; 17; 18; 19 ])
        ks
    done;
  done

(* ---- what local readers need from the system ---- *)

let open_fds () = Array.length (Sys.readdir "/proc/self/fd")

let fdpass () =
  let r = Rng.make 23 in
  let before = open_fds () in
  let a, b = Unix.socketpair ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  (* the files passed: pipes' read ends, each known by its inode *)
  let pool = Array.init 8 (fun _ -> let x, y = Unix.pipe ~cloexec:true () in Unix.close y; x) in
  let ino fd = (Unix.fstat fd).st_ino in
  let ok = ref true and passed = ref 0 in
  for _ = 1 to 400 do
    let n = 1 + Rng.int r 6000 in
    let msg = Bytes.init n (fun _ -> Char.chr (Rng.int r 256)) in
    let fds = List.init (Rng.int r 9) (fun _ -> Rng.pick r pool) in
    let t = Thread.create (fun () -> Fdpass.send a msg 0 n fds) () in
    let got = Buffer.create n and rfds = ref [] in
    while Buffer.length got < n do
      let piece = 1 + Rng.int r 3000 in
      let buf = Bytes.create (piece + 7) in
      let m, fs = Fdpass.recv b buf 7 piece in
      Buffer.add_subbytes got buf 7 m;
      rfds := !rfds @ fs
    done;
    Thread.join t;
    if Buffer.to_bytes got <> msg then ok := false;
    if List.map ino !rfds <> List.map ino fds then ok := false;
    (* each a new descriptor of the same open file, close-on-exec *)
    List.iter (fun fd -> if List.mem fd fds then ok := false) !rfds;
    passed := !passed + List.length !rfds;
    List.iter Unix.close !rfds
  done;
  check !ok "fdpass: 400 random messages with up to 8 descriptors, read in random pieces: the bytes and the files in order";
  check (match Fdpass.send a (Bytes.create 1) 0 1 (List.init 65 (fun _ -> pool.(0))) with _ -> false | exception Invalid_argument _ -> true)
    "fdpass: more than 64 descriptors are refused";
  check (match Fdpass.recv b (Bytes.create 4) 2 3 with _ -> false | exception Invalid_argument _ -> true) "fdpass: a range out of the buffer is refused";
  Array.iter Unix.close pool;
  Unix.close a;
  Unix.close b;
  check (open_fds () = before) "fdpass: no descriptor left open (%d passed)" !passed;
  (* the visibility page: the server's store is read at once through a read-only mapping, one a file *)
  let dir = Filename.concat (Option.value (Sys.getenv_opt "CEPHEUS_TMP") ~default:(Filename.get_temp_dir_name ())) (Printf.sprintf "cepheus-page-%d" (Unix.getpid ())) in
  C.rmrf dir;
  Unix.mkdir dir 0o700;
  let path = Filename.concat dir "page" in
  let word, ro = Follow.open_page path in
  word.set 12345;
  (* as a reader maps the read-only descriptor it is passed (here the server's own: closing a copy of it in this
     process would release the server's lock, as POSIX locks go) *)
  let p = Fdpass.map_page ro in
  check (Fdpass.word p = 12345) "page: the reader reads the server's number";
  word.set 7;
  check (Fdpass.word p = 7) "page: a store is seen at once";
  check (Fdpass.map_page ro == p) "page: one mapping a file";
  (* a second server of the same database (another process) is refused: the page's lock *)
  (match Unix.fork () with
   | 0 -> Unix._exit (match Follow.open_page path with _ -> 0 | exception Failure _ -> 3)
   | pid -> check (match Unix.waitpid [] pid with _, Unix.WEXITED 3 -> true | _ -> false) "page: a second server is refused");
  check (Follow.page_path "\001\255" = "/dev/shm/cepheus-01ff.visible") "page: named by the database's id";
  C.rmrf dir

(* A follower of a database with a rule: its derived facts come in the run (bit 63) and in the frames (the journal's
   kinds); the follower applies them as replay does, never evaluating a rule, and holds exactly the engine's facts
   and kinds, from its start and after it rests its states on a new base. *)
let followed_rules () =
  let ok = function Ok x -> x | Error e -> failwith (Cepheus.message e) in
  let base = Filename.concat (Option.value (Sys.getenv_opt "CEPHEUS_TMP") ~default:(Filename.get_temp_dir_name ())) (Printf.sprintf "cepheus-rules-%d" (Unix.getpid ())) in
  C.rmrf base;
  Unix.mkdir base 0o700;
  let dir = Filename.concat base "db" in
  let db = ok (Cepheus.open_ dir) in
  let ty, parent = match ok (Cepheus.declare db [ prop ~many:true "type" Tlink; prop ~many:true "parent" Tlink ]) with [ a; b ] -> a, b | _ -> assert false in
  let r = ok (Cepheus.write db [ Add (-1, ty, Link (-1)); Add (-2, ty, Link (-2)); Add (-3, ty, Link (-3)) ]) in
  let invoice = Cepheus.thing r (-1) and document = Cepheus.thing r (-2) and thing_ = Cepheus.thing r (-3) in
  ignore (ok (Cepheus.write db [ Add (invoice, parent, Link document); Add (document, parent, Link thing_) ]));
  let is_a =
    { Cepheus.name = "is-a"; vars = 3; where = [ { e = Var 0; p = ty; v = Var 1 }; { e = Var 1; p = parent; v = Var 2 } ]; ranges = [];
      head = Give { e = Var 0; p = ty; v = Var 2 } }
  in
  ignore (ok (Cepheus.define db [ is_a ]));
  let xs = List.init 5 (fun _ -> Cepheus.thing (ok (Cepheus.write db [ Add (-1, ty, Link invoice) ])) (-1)) in
  (* everything into one run: its derived facts carry their flag *)
  ok (Cepheus.snapshot db);
  (* then frames with every kind: derived, asserted over derived, back to derived, premises retracted *)
  List.iteri
    (fun i x ->
      ignore (ok (Cepheus.write db [ Add (x, ty, Link document) ]));
      if i mod 2 = 0 then ignore (ok (Cepheus.write db [ Retract (x, ty, Link document) ]));
      if i = 4 then ignore (ok (Cepheus.write db [ Retract (x, ty, Link invoice) ])))
    xs;
  ignore (ok (Cepheus.write db [ Add (-1, ty, Link document) ]));
  let v = Cepheus.view db in
  (* the follower, as a reader would build it: the run's bytes, then the groups after it from the journal *)
  let id = Engine.read_meta Disk.real dir in
  let sdir = Filename.concat dir "snapshots" in
  let runs = List.sort (fun (_, h, _) (_, h', _) -> compare h' h) (Snapshot.list Disk.real sdir) in
  let fol =
    Follower.create ~id ~word:(fun () -> 1) ~names:(List.map (fun (lo, hi, _) -> lo, hi) runs)
      ~files:(List.map (fun (_, _, n) -> Follower.Mem (Disk.read_all Disk.real (Filename.concat sdir n))) runs)
  in
  let top = match runs with (_, hi, _) :: _ -> hi | [] -> 0 in
  Journal.read_after Disk.real (Filename.concat dir "journal") id top (fun g ->
      let b = Buffer.create 64 in
      Group.encode b g;
      Follower.frame fol ~vseq:0 ~first:g.n ~count:1 (Buffer.to_bytes b));
  Follower.frame fol ~vseq:1 ~first:0 ~count:0 Bytes.empty;
  let same what (f : Store.view) =
    check (f.group = v.group) "%s: at the engine's group (%d, %d)" what f.group v.group;
    check (C.F.equal (C.facts_of_view f) (C.facts_of_view v)) "%s: the engine's facts" what;
    check (C.F.equal (C.asserted_facts f) (C.asserted_facts v)) "%s: the engine's asserted facts" what;
    check (List.length (C.rules_of f) = 1) "%s: the rule in the schema" what
  in
  (match Follower.try_view fol with Some f -> same "a follower of a database with a rule" f | None -> check false "the follower holds no state");
  check (C.F.cardinal (C.user_facts v) > C.F.cardinal (C.asserted_facts v)) "rules: some facts are derived only";
  (* its states rested on the same run again (as after a merge): rebuilt from its frames *)
  Follower.runs fol ~vseq:1 ~names:(List.map (fun (lo, hi, _) -> lo, hi) runs)
    ~files:(List.map (fun (_, _, n) -> Follower.Mem (Disk.read_all Disk.real (Filename.concat sdir n))) runs);
  (match Follower.try_view fol with Some f -> same "after a new base" f | None -> check false "no state after a new base");
  Cepheus.close db;
  C.rmrf base

(* A follower's run that a merge replaced leaves the page cache once the states on the new base are published, as the
   server's do (Engine): its pages stayed resident until the cache was full, a base's worth at each merge (a Cesia app
   that followed its database under writes grew from 41 to 225 MB in 15 minutes). A state still on the old run reads it
   again from its file, and the pages it takes back leave at the next new base (the reads begun before the publication:
   they took the whole base back at each merge, a writer that read 63 -> 138 MB in 15 minutes). *)
let follower_drops_replaced () =
  let ok = function Ok x -> x | Error e -> failwith (Cepheus.message e) in
  let base = Filename.concat (Option.value (Sys.getenv_opt "CEPHEUS_TMP") ~default:(Filename.get_temp_dir_name ())) (Printf.sprintf "cepheus-drop-%d" (Unix.getpid ())) in
  C.rmrf base;
  Unix.mkdir base 0o700;
  let dir = Filename.concat base "db" in
  let db = ok (Cepheus.open_ dir) in
  let name = match ok (Cepheus.declare db [ prop "name" Ttext ]) with [ p ] -> p | _ -> assert false in
  let write k = ignore (ok (Cepheus.write db (List.init 200 (fun i -> Add (-(i + 1), name, Text (Printf.sprintf "thing %d of batch %d, a text that fills its pages" i k)))))) in
  for k = 1 to 20 do write k done;
  ok (Cepheus.snapshot db);
  let id = Engine.read_meta Disk.real dir and sdir = Filename.concat dir "snapshots" in
  let chain () = List.sort (fun (_, h, _) (_, h', _) -> compare h' h) (Snapshot.list Disk.real sdir) in
  let names runs = List.map (fun (lo, hi, _) -> lo, hi) runs in
  let files runs = List.map (fun (_, _, n) -> Follower.Mem (Disk.read_all Disk.real (Filename.concat sdir n))) runs in
  let first = chain () in
  let fol = Follower.create ~id ~word:(fun () -> 1) ~names:(names first) ~files:(files first) in
  Follower.frame fol ~vseq:1 ~first:0 ~count:0 Bytes.empty;
  let v = match Follower.try_view fol with Some v -> v | None -> failwith "drop: the follower holds no state" in
  let facts = C.facts_of_view v in
  let pg = v.runs.(0).a.pg in
  let held () = Array.fold_left (fun n f -> if f != Pages.absent then n + 1 else n) 0 pg.frames in
  check (held () > 1) "drop: the run's pages read are in the cache (%d of %d)" (held ()) (Pages.count pg);
  (* more groups, then the merge into one run that replaces the first *)
  for k = 21 to 25 do write k done;
  ok (Cepheus.snapshot db);
  let merged = chain () in
  check (List.length merged = 1 && names merged <> names first) "drop: the merge replaced the run";
  Follower.runs fol ~vseq:1 ~names:(names merged) ~files:(files merged);
  check (held () = 0) "drop: the replaced run left the cache (%d of its pages held)" (held ());
  check (C.F.equal (C.facts_of_view v) facts) "drop: a state on the replaced run reads it again";
  check (fol.building.group = (Cepheus.view db).group && Array.length fol.building.runs = 1) "drop: the newest state rests on the merge";
  check (held () > 1) "drop: the pages read again are in the cache (%d)" (held ());
  (* the next merge: the pages read back leave too *)
  for k = 26 to 30 do write k done;
  ok (Cepheus.snapshot db);
  let next = chain () in
  check (names next <> names merged) "drop: a second merge";
  Follower.runs fol ~vseq:1 ~names:(names next) ~files:(files next);
  check (held () = 0) "drop: the pages read back left at the next new base (%d held)" (held ());
  Cepheus.close db;
  C.rmrf base

(* ---- the client's request ids: 0 is the server's own id (a frame that says why it closes a connection), never a
   request's, even after 2^31 requests on one connection ---- *)

let request_ids () =
  match Client.connect (Client.Unix_socket "/nonexistent/.s.cepheus.1") "t" with
  | Ok _ -> check false "ids: a connection to nothing"
  | Error _ ->
    let c =
      { Client.address = Client.Unix_socket "/nonexistent"; token = ""; program = "unit"; fd = None; tls = None; ca = None;
        cluster = None; inb = Bytes.create 16; have = 0; next_id = 0x7FFF_FFFE; out = Buffer.create 64; body = Buffer.create 64;
        session = 0; serial = 0; waiting = Hashtbl.create 1; early = Hashtbl.create 1; welcome = None; follows = []; spoken = Wire.version; members = [];
        addresses = []; seek_writes = false; role = Wire.r_writes; writes_to = None; follower = false }
    in
    let ids = List.init 4 (fun _ -> Client.send c (Wire.Ping "")) in
    check (not (List.mem 0 ids) && List.length (List.sort_uniq compare ids) = 4) "ids: no request takes id 0 when they wrap (%s)"
      (String.concat ", " (List.map string_of_int ids))

(* ---- a TCP connection to a host: each of its addresses in turn ----
   A listener on 127.0.0.1 alone: "localhost", which gives ::1 first on most Linux systems, still reaches it, and so do
   the client and a replica's peer connection, which connect through Config.connect; a port where nothing listens is
   refused with the last address's error, and no socket is left open by the addresses tried. *)

let tcp_connect () =
  let before = open_fds () in
  let l = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt l Unix.SO_REUSEADDR true;
  Unix.bind l (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen l 4;
  let port = match Unix.getsockname l with Unix.ADDR_INET (_, p) -> p | _ -> assert false in
  let addrs = List.map (fun (ai : Unix.addr_info) -> ai.ai_addr) (Unix.getaddrinfo "localhost" (string_of_int port) [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]) in
  let set = ref 0 in
  (match Config.connect "localhost" port (fun _ -> incr set) with
   | fd ->
     check (!set >= 1 && !set <= List.length addrs) "connect: setup runs once an address tried (%d of %d)" !set (List.length addrs);
     check (match Unix.getpeername fd with Unix.ADDR_INET (a, p) -> a = Unix.inet_addr_loopback && p = port | _ -> false)
       "connect: localhost reaches a listener on 127.0.0.1 alone (%d addresses, the first %s)" (List.length addrs)
       (match addrs with Unix.ADDR_INET (a, _) :: _ -> Unix.string_of_inet_addr a | _ -> "none");
     Unix.close fd
   | exception e -> check false "connect: localhost to a listener on 127.0.0.1 alone: %s" (Printexc.to_string e));
  Unix.close l;
  check (open_fds () = before) "connect: no socket left open by the addresses tried (%d, then %d)" before (open_fds ());
  (* the port now free: every address refuses, the last one's error comes back, nothing is left open *)
  (match Config.connect "localhost" port (fun _ -> ()) with
   | fd -> Unix.close fd; check false "connect: a port where nothing listens"
   | exception Unix.Unix_error (Unix.ECONNREFUSED, _, _) -> check true "connect: refused where nothing listens"
   | exception e -> check false "connect: refused where nothing listens, not %s" (Printexc.to_string e));
  check (open_fds () = before) "connect: no socket left open by a refused connect";
  (* setup's own failure is no address's: it comes back at once, its socket closed *)
  (match Config.connect "localhost" port (fun _ -> failwith "setup") with
   | _ -> check false "connect: a failed setup"
   | exception Failure m -> check (m = "setup" && open_fds () = before) "connect: a failed setup comes back, its socket closed"
   | exception e -> check false "connect: a failed setup, not %s" (Printexc.to_string e));
  match Config.connect "no-such-host.invalid" port (fun _ -> ()) with
  | _ -> check false "connect: a host that does not resolve"
  | exception Failure m -> check (m = "no-such-host.invalid does not resolve") "connect: %s" m
  | exception e -> check false "connect: a host that does not resolve, not %s" (Printexc.to_string e)

(* ---- protocol 2 beside protocol 1 ----
   A server speaks 1 and 2 and refuses the others; a program speaks 2, and with a server of protocol 1 only (here a
   small one of its own on a Unix socket, which refuses Hello 2 as such a server does, then welcomes Hello 1) it
   connects again in 1, and asks no question with the extension there. *)
let versions () =
  let sim = Sim_disk.create (Rng.make 7) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/v";
  let e = Result.get_ok (Engine.open_ disk "/v/shop") in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/v/shop"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> Live.create (Atomic.get e.published) ~tag:0 ~durable:max_int);
            files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/v/shop/vault" } in
  let toks = Tokens.with_tokens Tokens.empty [ { Tokens.name = "r"; hash = Tokens.hash_of_text "cph_r"; databases = [ "shop", Tokens.Read ]; admin = false } ] in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(fun () -> 1) () in
  let hello version =
    let out = Buffer.create 64 in
    let rec c = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit:(fun _ _ _ _ _ -> ())) in
    let c = Lazy.force c in
    let b = Buffer.create 64 and f = Buffer.create 64 in
    Wire.put_request b (Wire.Hello { version; token = "cph_r"; program = "t"; session = 0 });
    Wire.add_frame f ~id:1 ~kind:Wire.k_hello ~flags:0 b;
    let bytes = Buffer.to_bytes f in
    ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
    c.flush ();
    let s = Buffer.to_bytes out in
    Wire.get_reply (Bytes.get_uint8 s 8) (Bytes.get_uint8 s 9) (Codec.reader s Wire.header (Wire.u32 s 0 - 6))
  in
  let welcome = function Wire.Welcome _ -> true | _ -> false in
  check (List.for_all (fun v -> welcome (hello v)) (List.init Wire.version (fun i -> i + 1))) "versions: a server speaks 1 to %d" Wire.version;
  check (match hello (Wire.version + 1) with Wire.Err { code = "version"; _ } -> true | _ -> false) "versions: and refuses %d" (Wire.version + 1);
  (* a program against a server of protocol 1 *)
  let base = try Sys.getenv "CEPHEUS_TMP" with Not_found -> Filename.get_temp_dir_name () in
  let path = Filename.concat base (Printf.sprintf "cph-v1-%d.sock" (Unix.getpid ())) in
  (try Unix.unlink path with Unix.Unix_error _ -> ());
  let sock = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  Unix.bind sock (Unix.ADDR_UNIX path);
  Unix.listen sock 4;
  let seen = ref [] in
  let rec read_all fd b o n = if n > 0 then (let k = Unix.read fd b o n in if k = 0 then raise End_of_file; read_all fd b (o + k) (n - k)) in
  let reply fd ~id ~flags rep =
    let b = Buffer.create 64 and f = Buffer.create 64 in
    Wire.put_reply b rep;
    Wire.add_frame f ~id ~kind:Wire.k_hello ~flags b;
    let s = Buffer.to_bytes f in
    ignore (Unix.write fd s 0 (Bytes.length s))
  in
  let old = Thread.create (fun () ->
      for _ = 1 to Wire.version do
        let fd, _ = Unix.accept ~cloexec:true sock in
        (try
           let h = Bytes.create Wire.header in
           read_all fd h 0 Wire.header;
           let body = Bytes.create (Wire.u32 h 0 - 6) in
           read_all fd body 0 (Bytes.length body);
           let id = Wire.u32 h 4 in
           match Wire.get_request Wire.k_hello (Codec.reader body 0 (Bytes.length body)) with
           | Wire.Hello hh ->
             seen := hh.version :: !seen;
             if hh.version <> 1 then reply fd ~id ~flags:Wire.f_error (Wire.Err { code = "version"; message = "this protocol is not spoken here (1 is)" })
             else begin
               reply fd ~id ~flags:0 (Wire.Welcome { server = "old"; cluster = "c"; session = 3; frame = Wire.max_frame; inflight = 16 });
               (* until the program closes *)
               (try while Unix.read fd (Bytes.create 64) 0 64 > 0 do () done with Unix.Unix_error _ -> ())
             end
           | _ -> ()
         with End_of_file | Unix.Unix_error _ -> ());
        Unix.close fd
      done) () in
  (match Client.connect (Client.Unix_socket path) "cph_r" with
   | Ok c ->
     check (c.spoken = 1 && List.rev !seen = List.init Wire.version (fun i -> Wire.version - i)) "versions: a program connects again in 1 to a server of 1 (spoke %s)" (String.concat "," (List.map string_of_int (List.rev !seen)));
     (* an Incr to a server of protocol 3 or older is refused in the program, never sent; a write without it is sent *)
     let db = { Client.handle = 0; group = 0; props = []; local = None; wants_local = false; retry_at = 0. } in
     check (Client.write c db [ Resolve.Incr (65536, 16, 1, None) ] = Error { code = "invalid"; message = Client.no_incr } && c.serial = 0)
       "versions: an Incr to a server of 1 is refused before it is sent";
     c.spoken <- 3;
     check (Client.write c db [ Resolve.Add (65536, 16, Int 1); Resolve.Incr (65536, 17, 1, Some (-1, 18)) ] = Error { code = "invalid"; message = Client.no_incr })
       "versions: and to a server of 3";
     (* a watch with Sort and Limit to a server of protocol 4 or older is refused in the program, never sent *)
     c.spoken <- 4;
     let q = { Query.vars = 2; where = [ { e = Var 0; p = 16; v = Var 1 } ]; ranges = [] } in
     let order = { Top.keys = [ { col = 1; desc = true } ]; limit = 10; after = None } in
     check (match Client.watch c db ~order q with _ -> false | exception Invalid_argument m -> m = Client.no_sorted_watch 4)
       "versions: a watch with Sort and Limit to a server of 4 is refused before it is sent (%s)" (Client.no_sorted_watch 4);
     (* a question's time to a server of protocol 5 or older is refused in the program, never sent *)
     c.spoken <- 5;
     check (Client.find c db ~timeout:1.0 q = Error { code = "invalid"; message = Client.no_timeout 5 })
       "versions: a question's time to a server of 5 is refused before it is sent";
     check (match Client.watch c db ~timeout:1.0 q with _ -> false | exception Invalid_argument m -> m = Client.no_timeout 5)
       "versions: and a watch's";
     (* Less and Optional to a server of protocol 6 or older, inside a Not too: refused in the program, never sent *)
     c.spoken <- 6;
     let less = [ Ask.Not [ Ask.Less (0, 1) ] ] and opt = [ Ask.Optional { e = Var 0; p = 17; v = Var 2 } ] in
     check (Client.find c db ~extra:less q = Error { code = "invalid"; message = Client.no_less 6 }
            && Client.find c db ~extra:opt { q with vars = 3 } = Error { code = "invalid"; message = Client.no_less 6 })
       "versions: Less and Optional to a server of 6 are refused before they are sent";
     check (match Client.watch c db ~extra:opt { q with vars = 3 } with _ -> false | exception Invalid_argument m -> m = Client.no_less 6)
       "versions: and in a watch";
     (* Delete, and a link that names a kind, to a server of protocol 7 or older: refused in the program, never sent *)
     c.spoken <- 7;
     check (Client.write c db [ Resolve.Delete (65536, "client") ] = Error { code = "invalid"; message = Client.no_delete 7 }
            && Client.write c db [ Resolve.Add (16, Schema.p_to, Text "client") ] = Error { code = "invalid"; message = Client.no_delete 7 }
            && c.serial = 0)
       "versions: a Delete and a link that names a kind to a server of 7 are refused before they are sent";
     (* a report's aggregates and Trunc to a server of protocol 8 or older: refused in the program, never sent *)
     c.spoken <- 8;
     let trunc = [ Ask.Trunc (2, 1, "month", "Europe/Paris") ] in
     check (Client.find c db ~select:(Wire.Group ([| 0 |], [| Wire.Avg 1 |])) q = Error { code = "invalid"; message = Client.no_report 8 }
            && Client.find c db ~select:(Wire.Group ([||], [| Wire.Values 1 |])) q = Error { code = "invalid"; message = Client.no_report 8 }
            && Client.find c db ~extra:trunc ~select:(Wire.Group ([| 2 |], [| Wire.Count |])) q = Error { code = "invalid"; message = Client.no_report 8 }
            && Client.find c db ~extra:trunc ~select:(Wire.Give [| 0; 2 |]) q = Error { code = "invalid"; message = Client.no_report 8 })
       "versions: a report's aggregates and Trunc to a server of 8 are refused before they are sent";
     check (match Client.watch c db ~select:(Wire.Group ([||], [| Wire.Quantile (1, 0.5, false) |])) q with _ -> false | exception Invalid_argument m -> m = Client.no_report 8)
       "versions: and in a watch";
     (* windows and Each to a server of protocol 9 or older: refused in the program, never sent *)
     c.spoken <- 9;
     let sorted = { Top.keys = [ { col = 1; desc = false } ]; limit = 3; after = None } in
     check (Client.find c db ~order:sorted ~select:(Wire.Over (Wire.Give [| 0; 1 |], [||], [| Wire.Running (Sum 1, 0) |])) q = Error { code = "invalid"; message = Client.no_window 9 }
            && Client.find c db ~order:sorted ~select:(Wire.Over (Wire.Give [| 0; 1 |], [| 0 |], [||])) q = Error { code = "invalid"; message = Client.no_window 9 }
            && Client.find c db ~order:sorted ~select:(Wire.Over (Wire.Group ([| 0 |], [| Wire.Sum 1 |]), [||], [| Wire.Rank (1, false) |])) q = Error { code = "invalid"; message = Client.no_window 9 })
       "versions: windows and Each to a server of 9 are refused before they are sent";
     check (match Client.watch c db ~select:(Wire.Over (Wire.Give [| 0; 1 |], [||], [| Wire.Prev (1, 1) |])) q with _ -> false | exception Invalid_argument m -> m = Client.no_window 9)
       "versions: and in a watch";
     Client.close c
   | Error m -> check false "versions: no connection to a server of 1: %s" m);
  Thread.join old;
  Unix.close sock;
  (try Unix.unlink path with Unix.Unix_error _ -> ())

(* ---- files through the core: Put in pieces, Load whole and in ranges, rights per kind, bounds, Erase ---- *)

let files () =
  let sim = Sim_disk.create (Rng.make 9) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/f";
  let e = Result.get_ok (Engine.open_ disk "/f/shop") in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/f/shop"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> Live.create (Atomic.get e.published) ~tag:0 ~durable:max_int);
            files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/f/shop/vault" } in
  let submit (_ : Core.db) ops by why k = let b = Engine.prepare e [| ops, by, why |] in k (Engine.commit e b).(0) in
  (* the file kinds scan and other, and a person *)
  let props = List.concat_map (fun k -> List.map (fun (f, t) -> { Schema.name = k ^ "/" ^ f; typ = t; many = false; unique = false })
                                   [ "Name", Value.Ttext; "Size", Tint; "Type", Ttext; "Owner", Tlink; "Content", Ttext ]) [ "scan"; "other" ]
              @ [ { Schema.name = "person/Name"; typ = Ttext; many = false; unique = false } ] in
  let ids, ops = Result.get_ok (Resolve.declare (Atomic.get e.published) props) in
  submit d ops 0 "declare" (fun r -> ignore (Result.get_ok r));
  let pid = List.nth ids 10 in
  let ada = ref 0 in
  submit d [ Resolve.Add (-1, pid, Text "Ada") ] 0 "ada" (fun r -> ada := List.assoc (-1) (Result.get_ok r).things);
  let ada = !ada in
  let content_of k = Option.get (Schema.by_name (Atomic.get e.published).schema (k ^ "/Content")) in
  let mk name databases = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin = false } in
  let toks =
    Tokens.with_tokens Tokens.empty
      [ mk "w" [ "shop", Tokens.Write ]; mk "r" [ "shop", Tokens.Read ];
        mk "k" [ "shop", Tokens.Kinds { read = [ "scan" ]; add = [ "scan" ]; graphs = [] } ];
        mk "kr" [ "shop", Tokens.Kinds { read = [ "scan" ]; add = []; graphs = [] } ];
        mk "n" [ "shop", Tokens.Kinds { read = [ "other" ]; add = [ "other" ]; graphs = [] } ] ]
  in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let n = ref 0 in fun () -> incr n; !n) () in
  (* a connection: frames in, every reply frame out, a Load's joined *)
  let session tok =
    let out = Buffer.create 256 in
    let rec c = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in
    let c = Lazy.force c in
    let next = ref 1 in
    let frames req =
      let f = Buffer.create 64 and b = Buffer.create 64 in
      let id = !next in
      incr next;
      (match req with
       | Wire.Put p when String.length p.data > 1000 ->
         let n = String.length p.data in
         Wire.put_request b (Wire.Put { p with data = String.sub p.data 0 1000 });
         Wire.add_frame f ~id ~kind:Wire.k_put ~flags:Wire.f_more b;
         let o = ref 1000 in
         while !o < n do
           let k = min (1 + (!o * 7 mod 300_000)) (n - !o) in
           Buffer.clear b;
           Buffer.add_substring b p.data !o k;
           o := !o + k;
           Wire.add_frame f ~id ~kind:Wire.k_piece ~flags:(if !o < n then Wire.f_more else 0) b
         done
       | _ -> Wire.put_request b req; Wire.add_frame f ~id ~kind:(Wire.request_kind req) ~flags:0 b);
      Buffer.to_bytes f
    in
    let ask req =
      let bytes = frames req in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      let rec parts o acc =
        if o >= Bytes.length s then List.rev acc
        else
          let len = Wire.u32 s o in
          parts (o + 4 + len) (Wire.get_reply (Bytes.get_uint8 s (o + 8)) (Bytes.get_uint8 s (o + 9)) (Codec.reader s (o + Wire.header) (len - 6)) :: acc)
      in
      match parts 0 [] with [] -> None | [ x ] -> Some x | l -> Some (Client.join l)
    in
    ignore (ask (Wire.Hello { version = Wire.version; token = "cph_" ^ tok; program = "t"; session = 0 }));
    ask
  in
  let r = Rng.make 3 in
  let data = String.init 3_000_000 (fun i -> if i mod 3 = 0 then Char.chr (Rng.int r 256) else 'a') in
  let put ?(owner = ada) ?(name = "a.pdf") ?(kind = "scan") ?(serial = 1) ask =
    ask (Wire.Put { db = 0; serial; floor = serial; by = 7; why = "upload"; kind; name; typ = "application/pdf"; owner; cold = false; data })
  in
  let load ask ?(from = 0) ?(len = -1) ?(prop = content_of "scan") thing = ask (Wire.Load { db = 0; thing; prop; from; len }) in
  let w = session "w" in
  let f =
    match put w with
    | Some (Wire.Receipt rc) -> List.assoc (-1) rc.things
    | Some (Wire.Err e) -> check false "files: put: %s %s" e.code e.message; 0
    | _ -> check false "files: put: no receipt"; 0
  in
  let facts = Cepheus.get (Atomic.get e.published) f in
  let named n = Option.get (Schema.by_name (Atomic.get e.published).schema n) in
  check (List.assoc_opt (named "scan/Name") facts = Some (Text "a.pdf") && List.assoc_opt (named "scan/Size") facts = Some (Int 3_000_000)
         && List.assoc_opt (named "scan/Owner") facts = Some (Link ada) && List.assoc_opt (named "scan/Type") facts = Some (Text "application/pdf"))
    "files: a put's facts";
  check (load w f = Some (Wire.Data data)) "files: loaded whole";
  for _ = 1 to 20 do
    let from = Rng.int r 3_000_000 in
    let len = Rng.int r (min 2_500_000 (3_000_000 - from)) in
    check (load w ~from ~len f = Some (Wire.Data (String.sub data from len))) "files: a range %d+%d" from len
  done;
  check (load w ~from:3_000_000 ~len:0 f = Some (Wire.Data "")) "files: an empty range at the end";
  check (match load w ~from:2_999_999 ~len:2 f with Some (Wire.Err { code = "invalid"; _ }) -> true | _ -> false) "files: a range past the end";
  (* sent again with its serial (a broken connection): applied once *)
  check (match put w with Some (Wire.Receipt rc) -> List.assoc (-1) rc.things = f | _ -> false) "files: a put sent again is answered with its receipt";
  (* rights per kind *)
  let code = function Some (Wire.Err e) -> e.code | Some (Wire.Receipt _) -> "receipt" | Some (Wire.Data _) -> "data" | _ -> "none" in
  List.iter
    (fun (tok, want_put, want_load) ->
      let a = session tok in
      check (code (put ~serial:5 a) = want_put) "files: %s puts: %s" tok want_put;
      check (code (load a f) = want_load) "files: %s loads: %s" tok want_load)
    [ "r", "denied", "data"; "k", "receipt", "data"; "kr", "denied", "data"; "n", "denied", "denied" ];
  (* the bounds and the kind, checked before a byte is stored *)
  check (code (put ~serial:2 ~kind:"nope" w) = "invalid") "files: an undeclared file kind";
  check (code (put ~serial:3 ~kind:"person" w) = "invalid") "files: a kind that is not a file kind";
  check (code (put ~serial:4 ~owner:999_999 w) = "invalid") "files: an owner that is no thing";
  check (code (put ~serial:6 ~name:(String.make 5000 'x') w) = "too_large") "files: a name too long";
  check (code (load w ~prop:(named "scan/Name") f) = "invalid") "files: a load by another property than Content";
  check (code (load w ada) = "missing") "files: a thing without a file";
  (* at most four files at once on a connection; the pieces of a refused Put are dropped *)
  let c5 = session "w" in
  let starts = List.init 5 (fun i ->
      let b = Buffer.create 64 and fr = Buffer.create 64 in
      Wire.put_request b (Wire.Put { db = 0; serial = 10 + i; floor = 10; by = 0; why = ""; kind = "scan"; name = "p"; typ = "t"; owner = 0; cold = false; data = "x" });
      Wire.add_frame fr ~id:(100 + i) ~kind:Wire.k_put ~flags:Wire.f_more b;
      Buffer.to_bytes fr) in
  ignore c5;
  let sess = Core.connect srv ~flush:(fun () -> ()) ~submit in
  let hb = Buffer.create 64 and hf = Buffer.create 64 in
  Wire.put_request hb (Wire.Hello { version = Wire.version; token = "cph_w"; program = "t"; session = 0 });
  Wire.add_frame hf ~id:1 ~kind:Wire.k_hello ~flags:0 hb;
  let hbytes = Buffer.to_bytes hf in
  ignore (Core.input ~arrived:0 sess hbytes 0 (Bytes.length hbytes));
  List.iter (fun b -> ignore (Core.input ~arrived:0 sess b 0 (Bytes.length b))) starts;
  check (Hashtbl.length sess.Core.puts = Files.max_puts) "files: %d puts open at once at most" Files.max_puts;
  Core.disconnect sess;
  (* a token whose right to write goes in the middle of a put: its next piece ends the put, refused *)
  let out = Buffer.create 64 in
  let rec cl = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force cl in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in
  let cl = Lazy.force cl in
  let frame ~id ~kind ~flags req =
    let b = Buffer.create 64 and fr = Buffer.create 64 in
    (match req with Some r -> Wire.put_request b r | None -> Buffer.add_string b "more bytes");
    Wire.add_frame fr ~id ~kind ~flags b;
    let x = Buffer.to_bytes fr in
    ignore (Core.input ~arrived:0 cl x 0 (Bytes.length x));
    cl.flush ()
  in
  frame ~id:1 ~kind:Wire.k_hello ~flags:0 (Some (Wire.Hello { version = Wire.version; token = "cph_w"; program = "t"; session = 0 }));
  frame ~id:7 ~kind:Wire.k_put ~flags:Wire.f_more
    (Some (Wire.Put { db = 0; serial = 1; floor = 1; by = 0; why = ""; kind = "scan"; name = "n"; typ = "t"; owner = 0; cold = false; data = "x" }));
  Atomic.set srv.tokens (Tokens.with_tokens Tokens.empty (mk "w" [ "shop", Tokens.Read ] :: List.filter (fun (t : Tokens.token) -> t.name <> "w") toks.tokens));
  Buffer.clear out;
  frame ~id:7 ~kind:Wire.k_piece ~flags:0 None;
  let s = Buffer.to_bytes out in
  check (Bytes.length s > 10 && Bytes.get_uint8 s 9 land Wire.f_error <> 0 && Hashtbl.length cl.Core.puts = 0)
    "files: a right to write gone in the middle of a put ends it, refused";
  Atomic.set srv.tokens toks;
  (* erasing an owner: a right to write the whole database *)
  let erase tok = code (Some (match (session tok) (Wire.Erase { db = 0; owner = ada }) with Some x -> x | None -> Wire.Err { code = "none"; message = "" })) in
  check (erase "k" = "denied" && erase "r" = "denied") "files: erasing needs a right to write every kind";
  check (code (Some (match (session "w") (Wire.Erase { db = 0; owner = 0 }) with Some x -> x | None -> Wire.Err { code = "none"; message = "" })) = "invalid")
    "files: the database's own key (owner 0) is never erased";
  check (match (session "w") (Wire.Erase { db = 0; owner = ada }) with Some Wire.Erased -> true | _ -> false) "files: erased";
  check (code (load w f) = "erased") "files: an erased owner's file: erased";
  check (code (put ~serial:8 w) = "erased") "files: no new file of an erased owner";
  Engine.close e

(* every request of the files read back as written, and any change of its bytes read or refused, nothing else *)
let files_wire () =
  let r = Rng.make 13 in
  let rnd n = String.init n (fun _ -> Char.chr (Rng.int r 256)) in
  let req () =
    match Rng.int r 4 with
    | 0 -> Wire.Put { db = Rng.int r 9; serial = Rng.int r 1000; floor = Rng.int r 1000; by = Rng.int r 100 - 50; why = rnd (Rng.int r 9);
                      kind = rnd (Rng.int r 9); name = rnd (Rng.int r 30); typ = rnd (Rng.int r 9); owner = Rng.int r 100_000;
                      cold = Rng.int r 2 = 0; data = rnd (Rng.int r 100) }
    | 1 -> Wire.Piece (rnd (Rng.int r 100))
    | 2 -> Wire.Load { db = Rng.int r 9; thing = Rng.int r 100_000; prop = Rng.int r 300; from = Rng.int r 1_000_000; len = Rng.int r 1000 - 1 }
    | _ -> Wire.Erase { db = Rng.int r 9; owner = Rng.int r 100_000 }
  in
  let n = ref 0 and m = ref 0 in
  for _ = 1 to 3000 do
    let q = req () in
    let b = Buffer.create 64 in
    Wire.put_request b q;
    let s = Buffer.to_bytes b in
    let kind = Wire.request_kind q in
    (match Wire.get_request kind (Codec.reader s 0 (Bytes.length s)) with
     | q' -> if q' = q then incr n else check false "files wire: a request read back otherwise"
     | exception _ -> check false "files wire: a request does not read back");
    for _ = 1 to 8 do
      let t = Bytes.copy s in
      let t =
        match Rng.int r 3 with
        | 0 when Bytes.length t > 0 -> let i = Rng.int r (Bytes.length t) in Bytes.set t i (Char.chr (Rng.int r 256)); t
        | 1 -> Bytes.sub t 0 (Rng.int r (Bytes.length t + 1))
        | _ -> Bytes.cat t (Bytes.of_string (rnd (1 + Rng.int r 5)))
      in
      match Wire.get_request kind (Codec.reader t 0 (Bytes.length t)) with
      | _ -> incr m
      | exception (Codec.Short | Wire.Malformed _) -> incr m
      | exception e -> check false "files wire: a changed request raised %s" (Printexc.to_string e)
    done
  done;
  check (!n = 3000 && !m = 24000) "files wire: 3000 requests read back, 24000 changed ones read or refused"

(* ---- what a request does not expect: it ends where the peer is served, never the thread ---- *)

(* an exception whose text is a client's bytes as they came *)
exception Raw of string

let () = Printexc.register_printer (function Raw s -> Some s | _ -> None)

let internal_message = "the server failed (its log says why): the connection is closed"

(* the frames of [s], each whole: (id, kind, flags, body); None when the bytes do not end at a frame's end *)
let frames_of s =
  let rec go o acc =
    if o = Bytes.length s then Some (List.rev acc)
    else if Bytes.length s - o < Wire.header then None
    else
      let len = Wire.u32 s o in
      if len < 6 || o + 4 + len > Bytes.length s then None
      else go (o + 4 + len) ((Wire.u32 s (o + 4), Bytes.get_uint8 s (o + 8), Bytes.get_uint8 s (o + 9), Bytes.sub s (o + Wire.header) (len - 6)) :: acc)
  in
  go 0 []

let reply_of (_, kind, flags, body) = try Some (Wire.get_reply kind flags (Codec.reader body 0 (Bytes.length body))) with _ -> None
let is_internal ~id ((i, _, flags, _) as f) =
  i = id && flags land Wire.f_more = 0 && match reply_of f with Some (Wire.Err { code = "internal"; message }) -> message = internal_message | _ -> false

let contains s sub =
  let n = String.length sub in
  let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in
  go 0

(* what [f] writes on the standard error *)
let with_stderr f =
  let base = Option.value (Sys.getenv_opt "CEPHEUS_TMP") ~default:(Filename.get_temp_dir_name ()) in
  let path = Filename.concat base (Printf.sprintf "cepheus-guard-%d.err" (Unix.getpid ())) in
  let fd = Unix.openfile path [ O_WRONLY; O_CREAT; O_TRUNC; O_CLOEXEC ] 0o600 in
  flush stderr;
  let saved = Unix.dup ~cloexec:true Unix.stderr in
  Unix.dup2 fd Unix.stderr;
  Unix.close fd;
  let r = Fun.protect ~finally:(fun () -> flush stderr; Unix.dup2 saved Unix.stderr; Unix.close saved) f in
  let s = In_channel.with_open_bin path In_channel.input_all in
  Sys.remove path;
  r, s

(* ---- a watch with Sort and Limit through the core: its first answer, its changes in its order, the refill of its
   window, what it refuses, its budget, and a token of one kind ---- *)

let watch_window () =
  let sim = Sim_disk.create (Rng.make 19) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/w";
  let e = Result.get_ok (Engine.open_ disk "/w/shop") in
  let v0 = Atomic.get e.published in
  let hub = Live.create v0 ~tag:v0.group ~durable:max_int in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/w/shop"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> hub); files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/w/shop/vault" } in
  (* the writer, each group given to the hub at once (durable at once) *)
  let submit (_ : Core.db) ops by why k =
    let b = Engine.prepare e [| ops, by, why |] in
    let r = (Engine.commit e b).(0) in
    if b.count > 0 then Live.frame hub ~tag:b.after.group (List.rev b.groups) b.after;
    k r
  in
  let props = [ { Schema.name = "person/score"; typ = Value.Tint; many = false; unique = false };
                { Schema.name = "secret/note"; typ = Ttext; many = false; unique = false } ] in
  let ids, ops = Result.get_ok (Resolve.declare (Atomic.get e.published) props) in
  submit d ops 0 "declare" (fun r -> ignore (Result.get_ok r));
  let pscore = List.nth ids 0 and pnote = List.nth ids 1 in
  let mk name databases = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin = false } in
  let toks = Tokens.with_tokens Tokens.empty
      [ mk "w" [ "shop", Tokens.Write ]; mk "k" [ "shop", Tokens.Kinds { read = [ "person" ]; add = []; graphs = [] } ] ] in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let n = ref 0 in fun () -> incr n; !n) () in
  let conn tok =
    let out = Buffer.create 256 in
    let rec c = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in
    let c = Lazy.force c in
    let next = ref 1 in
    let send req =
      let id = !next in
      incr next;
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id ~kind:(Wire.request_kind req) ~flags:0 b;
      let bytes = Buffer.to_bytes f in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
      id
    in
    (* the messages given since, each: a push, or the error that ends a watch *)
    let take () =
      ignore (Core.move_pushes c);
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      match frames_of s with
      | None -> check false "window: frames not whole"; []
      | Some fs ->
        List.filter_map
          (fun (_, kind, flags, body) ->
            let r = Codec.reader body 0 (Bytes.length body) in
            if kind <> Wire.k_watch then None
            else if flags land Wire.f_error <> 0 then (match Wire.get_reply kind flags r with Wire.Err e -> Some (Error e.code) | _ -> None)
            else Some (Ok (Wire.get_push r)))
          fs
    in
    ignore (send (Wire.Hello { version = Wire.version; token = "cph_" ^ tok; program = "t"; session = 0 }));
    ignore (take ());
    send, take
  in
  let wsend, wtake = conn "w" in
  let write ops = ignore (wsend (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops })); ignore (wtake ()) in
  (* six people, scores 10 to 60 *)
  let b = Engine.prepare e [| List.init 6 (fun i -> Resolve.Add (-(i + 1), pscore, Int (10 * (i + 1)))), 0, "seed" |] in
  let r = (Engine.commit e b).(0) in
  Live.frame hub ~tag:b.after.group (List.rev b.groups) b.after;
  let p = Array.init 6 (fun i -> Cepheus.thing (Result.get_ok r) (-(i + 1))) in
  let scores = { Query.vars = 2; where = [ { Query.e = Var 0; p = pscore; v = Var 1 } ]; ranges = [] } in
  let top3 = { Top.keys = [ { col = 1; desc = true }; { col = 0; desc = false } ]; limit = 3; after = None } in
  let watch ?(send = wsend) ?(take = wtake) ?(sel = Wire.Give [||]) ?(q = scores) order =
    ignore (send (Wire.Watch { db = 0; query = q; select = sel; from = 0; wextra = []; worder = order; wtimeout = 0 }));
    take ()
  in
  let row x n = [| Value.Link x; Value.Int n |] in
  check (match watch top3 with [ Ok (Wire.Answer a) ] -> a.rows = [ row p.(5) 60; row p.(4) 50; row p.(3) 40 ] | _ -> false)
    "window: the first answer is Find's 3 rows, in the order";
  let change () = match wtake () with [ Ok (Wire.Change c) ] -> Some (c.added, c.removed) | [] -> None | _ -> Some ([], []) in
  ignore (wsend (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops = [ Add (-1, pscore, Int 55) ] }));
  let p7 = match change () with Some ([ [| Value.Link x; Int 55 |] ], [ r ]) when r = row p.(3) 40 -> x | _ -> check false "window: a row comes in, the third goes"; 0 in
  ignore (wsend (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops = [ Retract (p.(5), pscore, Int 60) ] }));
  check (change () = Some ([ row p.(3) 40 ], [ row p.(5) 60 ])) "window: the first goes, the window refilled after its last";
  ignore (wsend (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops = [ Add (-1, pscore, Int 5) ] }));
  check (change () = None) "window: a row after the window: no message";
  ignore (wsend (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops = [ Add (p7, pscore, Int 45) ] }));
  check (change () = Some ([ row p7 45 ], [ row p7 55 ])) "window: a row that changes inside it: its old row out, its new one in";
  ignore (wsend (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops = [ Retract (p.(4), pscore, Int 50); Retract (p.(3), pscore, Int 40); Add (-1, pscore, Int 47) ] }));
  check (match change () with Some ([ a; b ], [ c; d ]) -> a.(1) = Int 47 && b = row p.(2) 30 && c = row p.(4) 50 && d = row p.(3) 40 | _ -> false)
    "window: two go, one comes before the last, one refilled: each list in the order";
  (* what a watch refuses, and its bounds *)
  let invalid order = match watch order with [ Error "invalid" ] -> true | _ -> false in
  check (invalid { top3 with limit = Top.max_limit + 1 }) "window: Limit at most %d" Top.max_limit;
  check (invalid { top3 with keys = [] }) "window: Limit without Sort is refused";
  check (invalid { top3 with after = Some [| Value.Link 1; Int 1 |] }) "window: After is refused";
  check (invalid { top3 with keys = [ { col = 9; desc = false } ] }) "window: a Sort of a column it has not is refused, before a window is made";
  (* what no encoder sends (a varint is never negative), refused by the hub itself *)
  let bad o = match Live.subscribe ~order:o hub scores (Wire.Give [||]) ~from:0 ~emit:(fun _ -> true) with _ -> false | exception Query.Bad _ -> true in
  check (bad { top3 with keys = [ { col = -1; desc = true } ] } && bad { top3 with limit = -1 }) "window: a negative column or Limit is refused";
  check (match watch ~sel:(Wire.Group ([||], [| Wire.Count |])) { top3 with keys = [ { col = 0; desc = true } ] } with [ Error "invalid" ] -> true | _ -> false)
    "window: aggregates are refused";
  (* windows and Each (protocol 10): no watch's, with Sort or without *)
  check (match watch ~sel:(Wire.Over (Wire.Give [||], [||], [| Wire.Running (Sum 1, 0) |])) top3 with [ Error "invalid" ] -> true | _ -> false)
    "window: a watch of a running sum is refused";
  check (match watch ~sel:(Wire.Over (Wire.Give [||], [| 0 |], [||])) Top.none with [ Error "invalid" ] -> true | _ -> false)
    "window: a watch of Each is refused";
  let saved = !Answer.question_budget in
  Answer.question_budget := 2;
  check (match watch top3 with [ Error "too_large" ] -> true | _ -> false) "window: its first answer within the server's budget";
  Answer.question_budget := saved;
  (* a refill past the budget ends that watch, too_large; the others go on *)
  let s2, t2 = conn "w" and s3, t3 = conn "w" in
  let top = match watch ~send:s2 ~take:t2 { top3 with limit = 1 } with [ Ok (Wire.Answer { rows = [ r ]; _ }) ] -> r | _ -> check false "window: a watch of 1 row"; [||] in
  ignore (watch ~send:s3 ~take:t3 Top.none);
  (* the refill reads the index's order: a candidate or two; a budget of none *)
  Answer.question_budget := 0;
  (match top with [| Value.Link x; v |] -> write [ Retract (x, pscore, v) ] | _ -> ());
  Answer.question_budget := saved;
  check (match t2 () with [ Error "too_large" ] -> true | _ -> false) "window: a refill past the budget ends its watch, too_large";
  check (match t3 () with [ Ok (Wire.Change c) ] -> c.removed = [ top ] && c.added = [] | _ -> false) "window: a watch without Sort goes on";
  ignore p7;
  (* a token that reads one kind: a watch of it with Sort and Limit, refilled with the same question; one over a kind
     it does not read is denied when it arrives *)
  let ksend, ktake = conn "k" in
  let first = watch ~send:ksend ~take:ktake { top3 with limit = 2 } in
  check (match first with [ Ok (Wire.Answer a) ] -> List.length a.rows = 2 | _ -> false) "window: a token of one kind watches its kind";
  let notes = { Query.vars = 2; where = [ { Query.e = Var 0; p = pnote; v = Var 1 } ]; ranges = [] } in
  check (match watch ~send:ksend ~take:ktake ~q:notes { top3 with limit = 2 } with [ Error "denied" ] -> true | _ -> false) "window: not a kind it does not read";
  let top = match first with [ Ok (Wire.Answer a) ] -> List.hd a.rows | _ -> [||] in
  (match top with
   | [| Value.Link x; v |] -> write [ Retract (x, pscore, v) ]
   | _ -> ());
  check (match ktake () with [ Ok (Wire.Change c) ] -> List.length c.added = 1 && c.removed = [ top ] | _ -> false) "window: its refill, read with its own rights"

(* ---- a Sum past 63 bits through the server: Find's reply is the error invalid, naming it, to a program of this
   protocol and to one of protocol 1 (the errors it has always read); a watch that a write takes past them ends
   invalid, the watch beside it goes on ---- *)

let sums_wire () =
  let sim = Sim_disk.create (Rng.make 29) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/s";
  let e = Result.get_ok (Engine.open_ disk "/s/shop") in
  let v0 = Atomic.get e.published in
  let hub = Live.create v0 ~tag:v0.group ~durable:max_int in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/s/shop"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> hub); files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/s/shop/vault" } in
  let submit (_ : Core.db) ops by why k =
    let b = Engine.prepare e [| ops, by, why |] in
    let r = (Engine.commit e b).(0) in
    if b.count > 0 then Live.frame hub ~tag:b.after.group (List.rev b.groups) b.after;
    k r
  in
  let props = [ { Schema.name = "bill/status"; typ = Value.Ttext; many = false; unique = false }; { Schema.name = "bill/total"; typ = Tint; many = false; unique = false } ] in
  let ids, ops = Result.get_ok (Resolve.declare (Atomic.get e.published) props) in
  submit d ops 0 "declare" (fun r -> ignore (Result.get_ok r));
  let pstatus = List.nth ids 0 and ptotal = List.nth ids 1 in
  let toks = Tokens.with_tokens Tokens.empty [ { Tokens.name = "w"; hash = Tokens.hash_of_text "cph_w"; databases = [ "shop", Tokens.Write ]; admin = false } ] in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let n = ref 0 in fun () -> incr n; !n) () in
  (* a connection speaking [version]: what it sends, and the replies and pushes given since *)
  let conn version =
    let out = Buffer.create 256 in
    let rec c = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in
    let c = Lazy.force c in
    let next = ref 1 in
    let send req =
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id:!next ~kind:(Wire.request_kind req) ~flags:0 b;
      incr next;
      let bytes = Buffer.to_bytes f in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes))
    in
    let take () =
      ignore (Core.move_pushes c);
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      match frames_of s with
      | None -> check false "sums: frames not whole"; []
      | Some fs ->
        List.map
          (fun (_, kind, flags, body) ->
            let r = Codec.reader body 0 (Bytes.length body) in
            if kind = Wire.k_watch && flags land Wire.f_error = 0 then `Push (Wire.get_push r) else `Reply (Wire.get_reply kind flags r))
          fs
    in
    send (Wire.Hello { version; token = "cph_w"; program = "t"; session = 0 });
    ignore (take ());
    send, take
  in
  let send, take = conn Wire.version in
  let write ops = send (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops }); ignore (take ()) in
  let of_status st = { Query.vars = 2; where = [ { Query.e = Var 0; p = pstatus; v = Val (Text st) }; { e = Var 0; p = ptotal; v = Var 1 } ]; ranges = [] } in
  let sums = Wire.Group ([||], [| Wire.Count; Wire.Sum 1 |]) in
  let message = "Sum of bill/total passed the 63 bits of an Int: group by a key, or ask its Avg and Count (exact)" in
  write [ Resolve.Add (-1, pstatus, Text "unpaid"); Add (-1, ptotal, Int max_int); Add (-2, pstatus, Text "paid"); Add (-2, ptotal, Int 5) ];
  (* two watches of one template *)
  send (Wire.Watch { db = 0; query = of_status "unpaid"; select = sums; from = 0; wextra = []; worder = Top.none; wtimeout = 0 });
  send (Wire.Watch { db = 0; query = of_status "paid"; select = sums; from = 0; wextra = []; worder = Top.none; wtimeout = 0 });
  check (List.length (List.filter (function `Push (Wire.Answer _) -> true | _ -> false) (take ())) = 2) "sums: two watches answered";
  send (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops = [ Resolve.Add (-1, pstatus, Text "unpaid"); Add (-1, ptotal, Int 1); Add (-2, pstatus, Text "paid"); Add (-2, ptotal, Int 6) ] });
  let got = take () in
  check (List.exists (function `Reply (Wire.Err { code = "invalid"; message = m }) -> m = message | _ -> false) got) "sums: the watch past 63 bits ends invalid, naming it";
  check (List.exists (function `Push (Wire.Change c) -> c.added = [ [| Value.Int 2; Int 11 |] ] | _ -> false) got) "sums: the watch beside it goes on";
  (* Find, by a program of this protocol and of protocol 1 *)
  List.iter
    (fun version ->
      let send, take = if version = Wire.version then send, take else conn version in
      send (Wire.Find { db = 0; query = of_status "unpaid"; select = sums; extra = []; order = Top.none; timeout = 0 });
      check (match take () with [ `Reply (Wire.Err { code = "invalid"; message = m }) ] -> m = message | _ -> false) "sums: Find past 63 bits refused to a program of protocol %d" version;
      send (Wire.Find { db = 0; query = of_status "paid"; select = sums; extra = []; order = Top.none; timeout = 0 });
      check (match take () with [ `Reply (Wire.Rows r) ] -> r.rows = [ [| Value.Int 2; Int 11 |] ] | _ -> false) "sums: and within them, given (protocol %d)" version)
    [ Wire.version; 1 ]

(* ---- the bounds of an answer at the server (the review's F4, F6, F7): a cross product of two patterns that share no
   variable (600 people: 360,000 rows of 4 columns) asked every way; the patterns of a question; the watches a
   connection and the server keep ---- *)

let answer_bounds () =
  let sim = Sim_disk.create (Rng.make 23) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/b";
  let e = Result.get_ok (Engine.open_ disk "/b/shop") in
  let v0 = Atomic.get e.published in
  let hub = Live.create v0 ~tag:v0.group ~durable:max_int in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/b/shop"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> hub); files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/b/shop/vault" } in
  let commit ops =
    let b = Engine.prepare e [| ops, 0, "t" |] in
    let r = (Engine.commit e b).(0) in
    if b.count > 0 then Live.frame hub ~tag:b.after.group (List.rev b.groups) b.after;
    r
  in
  let submit (_ : Core.db) ops _ _ k = k (commit ops) in
  let ids, ops = Result.get_ok (Resolve.declare v0 [ { Schema.name = "person/score"; typ = Value.Tint; many = false; unique = false } ]) in
  ignore (Result.get_ok (commit ops));
  let score = List.hd ids in
  let n = 600 in
  ignore (Result.get_ok (commit (List.init n (fun i -> Resolve.Add (-(i + 1), score, Int i)))));
  let toks = Tokens.with_tokens Tokens.empty [ { Tokens.name = "r"; hash = Tokens.hash_of_text "cph_r"; databases = [ "shop", Tokens.Read ]; admin = false } ] in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let k = ref 0 in fun () -> incr k; !k) () in
  (* a connection: its output taken at each flush, the largest it held noted *)
  let conn () =
    let out = Buffer.create 256 and most = ref 0 in
    let rec c =
      lazy (Core.connect srv ~submit ~flush:(fun () ->
          let cc = Lazy.force c in
          most := max !most (Buffer.length cc.Core.out);
          Buffer.add_buffer out cc.Core.out;
          Buffer.clear cc.Core.out))
    in
    let c = Lazy.force c in
    let next = ref 1 in
    let send req =
      let id = !next in
      incr next;
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id ~kind:(Wire.request_kind req) ~flags:0 b;
      let bytes = Buffer.to_bytes f in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
      ignore (Core.move_pushes c);
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      match frames_of s with None -> check false "bounds: frames not whole"; [] | Some fs -> fs
    in
    ignore (send (Wire.Hello { version = Wire.version; token = "cph_r"; program = "t"; session = 0 }));
    c, send, most
  in
  let c, send, most = conn () in
  let code fs =
    match List.rev fs with
    | (_, _, flags, _) :: _ when flags land Wire.f_error = 0 -> "ok"
    | f :: _ -> (match reply_of f with Some (Wire.Err e) -> e.code | _ -> "?")
    | [] -> "none"
  in
  let cross = { Query.vars = 4; where = [ { Query.e = Var 0; p = score; v = Var 1 }; { e = Var 2; p = score; v = Var 3 } ]; ranges = [] } in
  let find ?(q = cross) ?(sel = Wire.Give [||]) ?(order = Top.none) () = send (Wire.Find { db = 0; query = q; select = sel; extra = []; order; timeout = 0 }) in
  let by1 = { Top.keys = [ { col = 1; desc = false } ]; limit = 0; after = None } in
  let saved_cells = !Answer.max_cells and saved_pool = !Answer.pool_cells in
  Answer.max_cells := 50_000;
  (* held answers: refused past their cells, the pool given back *)
  check (code (find ~order:by1 ()) = "too_large") "bounds: a sorted cross product past its cells is too_large";
  check (code (find ~sel:(Wire.Group ([| 0; 1; 2; 3 |], [| Wire.Count |])) ()) = "too_large") "bounds: a grouped one too";
  check (code (send (Wire.Watch { db = 0; query = cross; select = Wire.Give [||]; from = 0; wextra = []; worder = Top.none; wtimeout = 0 })) = "too_large")
    "bounds: a watch's first answer too, under the hub's lock";
  check (Atomic.get Answer.pool = 0) "bounds: every ticket given back (%d cells left)" (Atomic.get Answer.pool);
  (* a Give without Sort is streamed: every row, in frames of the flag more, the output never holding more than a frame *)
  most := 0;
  let fs = find () in
  let rows = List.fold_left (fun acc f -> match reply_of f with Some (Wire.Rows r) -> acc + List.length r.rows | _ -> acc) 0 fs in
  let mores = List.length (List.filter (fun (_, _, fl, _) -> fl land Wire.f_more <> 0) fs) in
  check (rows = n * n && mores >= 3 && code fs = "ok") "bounds: the cross product without Sort, every row streamed (%d rows, %d frames)" rows (List.length fs);
  check (!most <= Core.chunk + 65536) "bounds: the output held a frame at most while it streamed (%d bytes)" !most;
  check (match find ~order:{ by1 with limit = 10 } () with [ f ] -> (match reply_of f with Some (Wire.Rows r) -> List.length r.rows = 10 | _ -> false) | _ -> false)
    "bounds: a sorted page of it, Limit 10, within the cells";
  (* the pool of every ticket: held elsewhere, a held answer is refused; given back, answered *)
  Answer.max_cells := saved_cells;
  Answer.pool_cells := 100_000;
  let held = { Answer.used = Atomic.make 0 } in
  (try Answer.charge held 90_000 with Answer.Too_large _ -> ());
  (match find ~order:by1 () with
   | fs -> check (code fs = "too_large" && (match reply_of (List.hd fs) with Some (Wire.Err e) -> contains e.message "is building" | _ -> false)) "bounds: the server's pool, held by others: too_large");
  Answer.release held;
  Answer.pool_cells := saved_pool;
  check (code (find ~order:by1 ()) = "ok") "bounds: the pool given back, the same question answered";
  (* the patterns of a question (F6): 64 at most, refused before they are decoded; the work in lookups *)
  let rep k = { Query.vars = 2; where = List.init k (fun _ -> { Query.e = Var 0; p = score; v = Var 1 }); ranges = [] } in
  check (code (find ~q:(rep 64) ()) = "ok") "bounds: a question of 64 patterns";
  let c2, send2, _ = conn () in
  check (match send2 (Wire.Find { db = 0; query = rep 65; select = Wire.Give [||]; extra = []; order = Top.none; timeout = 0 }) with
         | [ f ] -> (match reply_of f with Some (Wire.Err e) -> e.code = "invalid" && contains e.message "64 patterns" | _ -> false) | _ -> false)
    "bounds: 65 patterns are refused, before they are decoded";
  ignore c2;
  let saved_budget = !Answer.question_budget in
  Answer.question_budget := 5_000;
  check (code (find ~q:(rep 1) ()) = "ok") "bounds: one pattern within a budget of 5,000 lookups";
  check (code (find ~q:(rep 10) ()) = "too_large") "bounds: the same pattern ten times does ten lookups a candidate: past it";
  Answer.question_budget := saved_budget;
  (* the watches a connection keeps, and the server (F7) *)
  let one = { Query.vars = 1; where = [ { Query.e = Thing 65536; p = score; v = Var 0 } ]; ranges = [] } in
  let watch ?(send = send) ?(q = one) ?(order = Top.none) () = send (Wire.Watch { db = 0; query = q; select = Wire.Give [||]; from = 0; wextra = []; worder = order; wtimeout = 0 }) in
  let saved_w = !Core.max_watches and saved_sw = !Core.max_server_watches in
  Core.max_watches := 3;
  Core.max_server_watches := 5;
  let ids = List.init 3 (fun _ -> match watch () with [ (i, _, _, _) as f ] when code [ f ] = "ok" -> i | _ -> -1) in
  check (List.for_all (fun i -> i > 0) ids) "watches: three on a connection";
  check (code (watch ()) = "too_large") "watches: a fourth is too_large";
  check (code (send (Wire.Unwatch (List.hd ids))) = "ok" && code (watch ()) = "ok") "watches: one unwatched, another taken";
  let c3, send3, _ = conn () in
  check (code (watch ~send:send3 ()) = "ok" && code (watch ~send:send3 ()) = "ok") "watches: five on the server";
  check (code (watch ~send:send3 ()) = "too_large") "watches: a sixth on another connection is too_large";
  Core.disconnect c3;
  check (Atomic.get srv.watches = 3 && code (watch ~send:send2 ()) = "ok") "watches: a connection's end gives its watches back";
  Core.max_watches := saved_w;
  Core.max_server_watches := saved_sw;
  (* what windows keep: a connection's at most one answer's cells (a window of 50 rows of 4 columns, values: 800) *)
  Answer.max_cells := 2_000;
  let page = { Top.keys = [ { col = 1; desc = false } ]; limit = 50; after = None } in
  let _, send4, _ = conn () in
  check (code (watch ~send:send4 ~q:cross ~order:page ()) = "ok" && code (watch ~send:send4 ~q:cross ~order:page ()) = "ok")
    "watches: two windows of 50 rows of 4 columns (1,600 cells)";
  check (code (watch ~send:send4 ~q:cross ~order:page ()) = "too_large") "watches: a third would keep more than a connection's cells";
  Answer.max_cells := saved_cells;
  Core.disconnect c;
  Core.disconnect c2;
  ignore c3;
  Engine.close e

(* ---- replies within the frame limit (the review's F5): a token that may add to one kind cannot declare long names;
   names and values written before the bound (through the engine) come back in frames of the flag more, joined by the
   client; a text past its bound, and a group whose receipt would pass a frame, are refused before they are applied ---- *)

(* ---- a question's time (cluster.toml's question_timeout, a request's timeout) and its asker gone: a cross product
   of three patterns (600 people: 216 million bindings, seconds of work) ends at its deadline with the code timeout,
   within twice its time; a shorter time of the program's is taken, a longer one only from an admin token; a
   connection gone ends its question with no reply; the domains of a large question are back in the pool ---- *)

let timeouts () =
  let sim = Sim_disk.create (Rng.make 29) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/t";
  let e = Result.get_ok (Engine.open_ disk "/t/shop") in
  let v0 = Atomic.get e.published in
  let hub = Live.create v0 ~tag:v0.group ~durable:max_int in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/t/shop"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> hub); files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/t/shop/vault" } in
  let commit ops =
    let b = Engine.prepare e [| ops, 0, "t" |] in
    let r = (Engine.commit e b).(0) in
    if b.count > 0 then Live.frame hub ~tag:b.after.group (List.rev b.groups) b.after;
    r
  in
  let submit (_ : Core.db) ops _ _ k = k (commit ops) in
  let ids, ops = Result.get_ok (Resolve.declare v0 [ { Schema.name = "person/score"; typ = Value.Tint; many = false; unique = false } ]) in
  ignore (Result.get_ok (commit ops));
  let score = List.hd ids in
  let n = 600 in
  ignore (Result.get_ok (commit (List.init n (fun i -> Resolve.Add (-(i + 1), score, Int i)))));
  let toks =
    Tokens.with_tokens Tokens.empty
      [ { Tokens.name = "r"; hash = Tokens.hash_of_text "cph_r"; databases = [ "shop", Tokens.Read ]; admin = false };
        { Tokens.name = "a"; hash = Tokens.hash_of_text "cph_a"; databases = [ "shop", Tokens.Read ]; admin = true } ]
  in
  let server question_timeout =
    Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let k = ref 0 in fun () -> incr k; !k)
      ~question_timeout ()
  in
  let conn ?(gone = fun () -> false) srv tok =
    let out = Buffer.create 256 in
    let rec c = lazy (Core.connect srv ~gone ~submit ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out)) in
    let c = Lazy.force c in
    let next = ref 1 in
    let send req =
      let id = !next in
      incr next;
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id ~kind:(Wire.request_kind req) ~flags:0 b;
      let bytes = Buffer.to_bytes f in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
      ignore (Core.move_pushes c);
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      match frames_of s with None -> check false "timeouts: frames not whole"; [] | Some fs -> fs
    in
    ignore (send (Wire.Hello { version = Wire.version; token = "cph_" ^ tok; program = "t"; session = 0 }));
    send
  in
  let err fs = match List.rev fs with f :: _ -> (match reply_of f with Some (Wire.Err e) -> Some (e.code, e.message) | _ -> None) | [] -> None in
  let triple = { Query.vars = 6; where = [ { Query.e = Var 0; p = score; v = Var 1 }; { e = Var 2; p = score; v = Var 3 }; { e = Var 4; p = score; v = Var 5 } ]; ranges = [] } in
  let count = Wire.Group ([||], [| Wire.Count |]) in
  let find ?(timeout = 0) ?(sel = count) send = send (Wire.Find { db = 0; query = triple; select = sel; extra = []; order = Top.none; timeout }) in
  let timed f = let t0 = Unix.gettimeofday () in let r = f () in r, Unix.gettimeofday () -. t0 in
  (* the server's time *)
  let send = conn (server 0.1) "r" in
  let fs, took = timed (fun () -> find send) in
  check (match err fs with Some (code, m) -> code = "timeout" && contains m "0.1 s" | None -> false)
    "timeouts: a cross product of three patterns ends timeout at the server's 0.1 s (%s)" (match err fs with Some (_, m) -> m | None -> "answered");
  check (took < 0.2) "timeouts: within 0.2 s (%.3f s)" took;
  (* streamed (a Give without Sort): its frames sent, then the error *)
  let fs, took = timed (fun () -> find ~sel:(Wire.Give [||]) send) in
  check ((match err fs with Some (code, _) -> code = "timeout" | None -> false) && took < 0.2) "timeouts: streamed rows end timeout too (%d frames, %.3f s)" (List.length fs) took;
  (* a longer time asked by a token that is not admin: the server's *)
  let fs, took = timed (fun () -> find ~timeout:10_000 send) in
  check ((match err fs with Some (code, _) -> code = "timeout" | None -> false) && took < 0.2) "timeouts: a token's 10 s is the server's 0.1 s (%.3f s)" took;
  (* an admin token's longer time is its own *)
  let sa = conn (server 0.1) "a" in
  let fs, took = timed (fun () -> find ~timeout:300 sa) in
  check ((match err fs with Some (code, m) -> code = "timeout" && contains m "0.3 s" | None -> false) && took >= 0.29 && took < 0.6)
    "timeouts: an admin token's 0.3 s (%.3f s)" took;
  (* no time at the server: the program's own *)
  let s0 = conn (server 0.) "r" in
  let fs, took = timed (fun () -> find ~timeout:100 s0) in
  check ((match err fs with Some (code, _) -> code = "timeout" | None -> false) && took < 0.2) "timeouts: a program's 0.1 s with none at the server (%.3f s)" took;
  (* a watch's first answer, under its hub's lock *)
  let fs, took = timed (fun () -> s0 (Wire.Watch { db = 0; query = triple; select = Wire.Give [||]; from = 0; wextra = []; worder = Top.none; wtimeout = 100 })) in
  check ((match err fs with Some (code, _) -> code = "timeout" | None -> false) && took < 0.2) "timeouts: a watch's first answer (%.3f s)" took;
  check (Atomic.get Answer.pool = 0) "timeouts: every ticket given back (%d cells)" (Atomic.get Answer.pool);
  (* the asker gone: no reply, and soon *)
  let left = Atomic.make false in
  let sg = conn ~gone:(fun () -> Atomic.get left) (server 0.) "r" in
  let quit = Thread.create (fun () -> Thread.delay 0.05; Atomic.set left true) () in
  let fs, took = timed (fun () -> find sg) in
  Thread.join quit;
  check (fs = [] && took < 0.2) "timeouts: a question whose connection closed ends with no reply (%d frames, %.3f s)" (List.length fs) took;
  (* Cepheus's own API *)
  let v = Atomic.get e.published in
  let r, took = timed (fun () -> Cepheus.fold ~timeout:0.1 v triple ~init:(fun () -> 0) ~step:(fun k _ -> k + 1) ~merge:( + )) in
  check ((match r with Error (Cepheus.Timeout m) -> contains m "0.1 s" | _ -> false) && took < 0.2) "timeouts: Cepheus.fold ~timeout:0.1 (%.3f s)" took;
  check (match Cepheus.find ~timeout:5. v { triple with vars = 2; where = [ List.hd triple.where ] } with Ok rows -> List.length rows = n | Error _ -> false)
    "timeouts: a small question within its time"

let reply_bounds () =
  let sim = Sim_disk.create (Rng.make 29) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/r";
  let e = Result.get_ok (Engine.open_ disk "/r/shop") in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/r/shop"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> Live.create (Atomic.get e.published) ~tag:0 ~durable:max_int);
            files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/r/shop/vault" } in
  let commit ops = let b = Engine.prepare e [| ops, 0, "t" |] in (Engine.commit e b).(0) in
  let submit (_ : Core.db) ops _ _ k = k (commit ops) in
  let mk name databases = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin = false } in
  let toks = Tokens.with_tokens Tokens.empty [ mk "w" [ "shop", Tokens.Write ]; mk "k" [ "shop", Tokens.Kinds { read = [ "pub" ]; add = [ "pub" ]; graphs = [] } ] ] in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let k = ref 0 in fun () -> incr k; !k) () in
  (* a request's frames, and its reply as the client joins them *)
  let session tok =
    let out = Buffer.create 256 in
    let rec c = lazy (Core.connect srv ~submit ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out)) in
    let c = Lazy.force c in
    let ask req =
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id:1 ~kind:(Wire.request_kind req) ~flags:0 b;
      let bytes = Buffer.to_bytes f in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      let fs = Option.value (frames_of s) ~default:[] in
      let parts = List.filter_map reply_of fs in
      fs, (match parts with [ r ] -> Some r | [] -> None | ps -> Some (Client.join ps))
    in
    ignore (ask (Wire.Hello { version = Wire.version; token = "cph_" ^ tok; program = "t"; session = 0 }));
    ask
  in
  let w = session "w" and k = session "k" in
  let write ask ops = snd (ask (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops })) in
  let code = function Some (Wire.Err e) -> e.code | Some _ -> "ok" | None -> "none" in
  let within fs = List.for_all (fun (_, _, _, b) -> Bytes.length b + 6 <= Wire.max_frame) fs in
  let mores fs = List.length (List.filter (fun (_, _, fl, _) -> fl land Wire.f_more <> 0) fs) in
  let decl p name typ many = List.map (fun (e, q, x) -> Resolve.Add (e, q, x)) (Schema.facts p { Schema.name; typ; many; unique = false }) in
  (* a token of one kind: a name of 1,000,004 bytes refused, one of 255 taken *)
  check (code (write k (decl 40 ("pub/" ^ String.make 1_000_000 'x') Ttext false)) = "invalid") "replies: a name past %d bytes is refused" Core.max_name;
  check (code (write k (decl 40 ("pub/" ^ String.make 251 'x') Ttext false)) = "ok") "replies: a name of %d bytes is taken" Core.max_name;
  (* the PoC's 17 names of a million bytes, written before the bound: Open in frames of the flag more, joined *)
  List.iteri (fun i p -> ignore (Result.get_ok (commit (decl p (Printf.sprintf "pub/%c%s" (Char.chr (97 + i)) (String.make 1_000_000 'x')) Ttext false)))) (List.init 17 (fun i -> 41 + i));
  let fs, r = k (Wire.Open "shop") in
  check (within fs && mores fs >= 1
         && match r with Some (Wire.Opened o) -> List.length (List.filter (fun (_, (x : Schema.prop)) -> String.length x.name > 1_000_000) o.props) = 17 | _ -> false)
    "replies: an Open of 17 MB of names, in %d frames within the limit, joined whole" (List.length fs);
  (* a thing of 17 texts of a million bytes: Get in frames of the flag more, joined *)
  ignore (Result.get_ok (commit (decl 60 "bag/item" Ttext true)));
  let thing = match commit [ Resolve.Add (-1, 60, Text "a") ] with Ok rc -> Cepheus.thing rc (-1) | Error _ -> 0 in
  List.iter (fun i -> ignore (Result.get_ok (commit [ Resolve.Add (thing, 60, Text (Printf.sprintf "%c%s" (Char.chr (97 + i)) (String.make 1_000_000 'x'))) ]))) (List.init 17 Fun.id);
  let fs, r = w (Wire.Get { db = 0; thing }) in
  check (within fs && mores fs >= 1 && match r with Some (Wire.Facts f) -> List.length f.facts = 18 | _ -> false)
    "replies: a Get of 17 MB of facts, in %d frames within the limit, joined whole" (List.length fs);
  let small = match commit [ Resolve.Add (-1, 60, Text "small") ] with Ok rc -> Cepheus.thing rc (-1) | Error _ -> 0 in
  let fs, r = w (Wire.Get { db = 0; thing = small }) in
  check (List.length fs = 1 && mores fs = 0 && match r with Some (Wire.Facts _) -> true | _ -> false) "replies: a small Get, one frame as before";
  (* a text past its bound is refused; one at it is written, and its Get is one frame *)
  check (code (write w [ Resolve.Add (-1, 60, Text (String.make (Core.max_text + 1) 't')) ]) = "too_large") "replies: a text past %d bytes is too_large" Core.max_text;
  (match write w [ Resolve.Add (-1, 60, Text (String.make Core.max_text 't')) ] with
   | Some (Wire.Receipt rc) ->
     let fs, r = w (Wire.Get { db = 0; thing = snd (List.hd rc.things) }) in
     check (within fs && match r with Some (Wire.Facts f) -> List.length f.facts = 1 | _ -> false) "replies: a text at the bound comes back in a frame"
   | r -> check false "replies: a text at the bound is written (%s)" (code r));
  (* a group whose receipt would pass a frame (the PoC's: two new things an operation, large temporary ids) *)
  let v = Atomic.get e.published in
  let big = List.init 700_000 (fun i -> Resolve.Add (-(1 lsl 60) - (2 * i), 60, Value.Link (-(1 lsl 60) - (2 * i) - 1))) in
  check (match Core.write_bounds v big with Some ("too_large", _) -> true | _ -> false) "replies: a group whose receipt passes a frame is refused before it is applied";
  check (Core.write_bounds v (List.init 399_999 (fun i -> Resolve.Add (-(i + 1), 60, Text "x"))) = None) "replies: a group under 400,000 operations is not counted";
  Engine.close e

(* ---- the views a server holds: History.cap changes a Suppose view, Views.budget for all of them, given back when
   a view closes ---- *)
let view_budget () =
  let sim = Sim_disk.create (Rng.make 31) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/r";
  let e = Result.get_ok (Engine.open_ disk "/r/v") in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "v"; index = 0; dir = "/r/v"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> Live.create (Atomic.get e.published) ~tag:0 ~durable:max_int);
            files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/r/v/vault" } in
  let submit (_ : Core.db) ops _ _ k = let b = Engine.prepare e [| ops, 0, "t" |] in k (Engine.commit e b).(0) in
  let mk name databases = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin = false } in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:(Tokens.with_tokens Tokens.empty [ mk "w" [ "v", Tokens.Write ] ]) ~now:disk.now ~new_session:(let k = ref 0 in fun () -> incr k; !k) () in
  let session () =
    let out = Buffer.create 256 in
    let rec c = lazy (Core.connect srv ~submit ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out)) in
    let c = Lazy.force c in
    let ask req =
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id:1 ~kind:(Wire.request_kind req) ~flags:0 b;
      let bytes = Buffer.to_bytes f in
      ignore (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes));
      c.flush ();
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      match Option.value (frames_of s) ~default:[] |> List.filter_map reply_of with [ r ] -> Some r | _ -> None
    in
    ignore (ask (Wire.Hello { version = Wire.version; token = "cph_w"; program = "t"; session = 0 }));
    ask
  in
  let cap = !History.cap and budget = !Views.budget in
  History.cap := 10;
  Views.budget := 25;
  ignore (Result.get_ok (let b = Engine.prepare e [| List.map (fun (e, q, x) -> Resolve.Add (e, q, x)) (Schema.facts 16 { Schema.name = "v/n"; typ = Tint; many = true; unique = false }), 0, "t" |] in (Engine.commit e b).(0)));
  let adds n = List.init n (fun i -> Resolve.Add (-1, 16, Value.Int i)) in
  let w = session () and w2 = session () in
  let suppose ask n = ask (Wire.View { db = 0; at = None; ops = adds n; rules = [] }) in
  let code = function Some (Wire.Err e) -> e.code | Some _ -> "ok" | None -> "none" in
  let id = function Some (Wire.Viewed i) -> i | _ -> -1 in
  check (code (suppose w 11) = "too_large") "views: a Suppose view of 11 changes past a cap of 10: too_large";
  let a = id (suppose w 8) in
  check (a >= 0) "views: a Suppose view of 8 changes held";
  let write_in ask v n = ask (Wire.Write { expire = []; db = v; serial = 0; floor = 0; by = 0; why = "t"; ops = adds n }) in
  check (code (write_in w a 3) = "too_large") "views: 3 more changes in it pass its cap: too_large";
  check (code (write_in w a 2) = "ok") "views: 2 more fit (10 in all)";
  let b = id (suppose w2 8) in
  check (b >= 0) "views: another connection's view of 8 (18 of the server's 25)";
  check (code (suppose w2 8) = "too_large") "views: a third of 8 passes the server's 25: too_large";
  check (code (w (Wire.Unview a)) = "ok") "views: the first closed, its 10 given back";
  check (id (suppose w2 8) >= 0) "views: the third now held (16 of 25)";
  History.cap := cap;
  Views.budget := budget;
  Engine.close e

(* ---- RdfLoaded and Records in parts within a frame, joined back whole ---- *)
let rdf_parts () =
  let fits p = let b = Buffer.create 4096 in Wire.put_reply b p; Buffer.length b + 64 <= Wire.max_frame in
  let decode p = let b = Buffer.create 4096 in Wire.put_reply b p; let k, f = (match p with Wire.Records _ -> Wire.k_rdf_loads | _ -> Wire.k_rdf_load), 0 in Wire.get_reply k f (Codec.reader (Buffer.to_bytes b) 0 (Buffer.length b)) in
  let groups = List.init 3_000_000 (fun i -> (2 * i) + 1) in
  let o = { Cepheus_rdf.Rdf_load.report = Cepheus_rdf.Rdf_load.new_report (); thing = 70_000; written = 3_000_000; skipped = 0; doc_groups = groups; outside = [ ("a list", 1, [ "x" ]) ] } in
  let parts = Cepheus_server_rdf.Server_rdf.loaded_parts o in
  check (List.length parts > 1 && List.for_all fits parts) "rdf parts: a load of 3,000,000 groups in %d parts, each in a frame" (List.length parts);
  (match Client.join (List.map decode parts) with
   | Wire.RdfLoaded l -> check (l.groups = groups && l.outside = o.outside && l.triples = 3_000_000) "rdf parts: the load's reply joined whole"
   | _ -> check false "rdf parts: the load's parts join");
  let record i n = { Wire.load = 70_000 + i; name = Some (Printf.sprintf "doc%d" i); ontology = None; version = None; imports = [ "https://e.org/i" ]; groups = List.init n (fun g -> (i * 10_000_000) + g); digest = "0123456789abcdef" } in
  let rs = record 0 2_500_000 :: List.init 20_000 (fun i -> record (i + 1) 5) in
  let parts = Cepheus_server_rdf.Server_rdf.records_parts rs in
  check (List.length parts > 1 && List.for_all fits parts) "rdf parts: 20,001 records, one of 2,500,000 groups, in %d parts, each in a frame" (List.length parts);
  check (match Client.join (List.map decode parts) with Wire.Records l -> l = rs | _ -> false) "rdf parts: the records joined back whole"

(* ---- one Hello a connection, and no path of the server in an error (the review's F10, F11) ---- *)

let hello_once () =
  let sim = Sim_disk.create (Rng.make 31) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/h";
  let e = Result.get_ok (Engine.open_ disk "/h/shop") in
  let secret = "/srv/secret-place/cluster/vault.key" in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/h/shop"; view = (fun () -> Atomic.get e.published); sessions = Sessions.create ();
            more = (fun () -> []); hub = (fun () -> Live.create (Atomic.get e.published) ~tag:0 ~durable:max_int);
            files = Files.cell ~disk ~master:(fun () -> Error (secret ^ " is readable by others (mode 644): chmod 600 it")) "/h/shop/vault" } in
  let submit (_ : Core.db) ops by why k = let b = Engine.prepare e [| ops, by, why |] in k (Engine.commit e b).(0) in
  let props = List.map (fun (f, t) -> { Schema.name = "scan/" ^ f; typ = t; many = false; unique = false })
      [ "Name", Value.Ttext; "Size", Tint; "Type", Ttext; "Owner", Tlink; "Content", Ttext ] in
  let _, ops = Result.get_ok (Resolve.declare (Atomic.get e.published) props) in
  submit d ops 0 "declare" (fun r -> ignore (Result.get_ok r));
  let mk name databases = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases; admin = false } in
  let toks = Tokens.with_tokens Tokens.empty [ mk "w" [ "shop", Tokens.Write ]; mk "r" [ "shop", Tokens.Read ] ] in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:toks ~now:disk.now ~new_session:(let n = ref 0 in fun () -> incr n; !n) () in
  let out = Buffer.create 256 in
  let rec c = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in
  let c = Lazy.force c in
  let ask req =
    let b = Buffer.create 64 and f = Buffer.create 64 in
    Wire.put_request b req;
    Wire.add_frame f ~id:1 ~kind:(Wire.request_kind req) ~flags:0 b;
    let bytes = Buffer.to_bytes f in
    let why = snd (Core.input ~arrived:0 c bytes 0 (Bytes.length bytes)) in
    c.flush ();
    let s = Buffer.to_bytes out in
    Buffer.clear out;
    why, if Bytes.length s = 0 then None else Some (Wire.get_reply (Bytes.get_uint8 s 8) (Bytes.get_uint8 s 9) (Codec.reader s Wire.header (Wire.u32 s 0 - 6)))
  in
  let hello tok = Wire.Hello { version = Wire.version; token = "cph_" ^ tok; program = "t"; session = 0 } in
  check (match ask (hello "r") with _, Some (Wire.Welcome _) -> true | _ -> false) "hello: the first Hello, a read token";
  check (match ask (hello "w") with Core.Need, Some (Wire.Err { code = "invalid"; _ }) -> true | _ -> false) "hello: a second Hello is invalid, the connection kept";
  check (match ask (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "t"; ops = [ Resolve.Add (-1, 16, Value.Text "x") ] }) with
         | _, Some (Wire.Err { code = "denied"; _ }) -> true | _ -> false)
    "hello: its token is still the first's: a write is denied";
  (* the vault's key refused: the program gets io and no path, the log the path *)
  let w = Lazy.force (let rec c2 = lazy (Core.connect srv ~flush:(fun () -> let cc = Lazy.force c2 in Buffer.add_buffer out cc.Core.out; Buffer.clear cc.Core.out) ~submit) in c2) in
  let wask req =
    let b = Buffer.create 64 and f = Buffer.create 64 in
    Wire.put_request b req;
    Wire.add_frame f ~id:1 ~kind:(Wire.request_kind req) ~flags:0 b;
    let bytes = Buffer.to_bytes f in
    ignore (Core.input ~arrived:0 w bytes 0 (Bytes.length bytes));
    w.flush ();
    let s = Buffer.to_bytes out in
    Buffer.clear out;
    if Bytes.length s = 0 then None else Some (Wire.get_reply (Bytes.get_uint8 s 8) (Bytes.get_uint8 s 9) (Codec.reader s Wire.header (Wire.u32 s 0 - 6)))
  in
  ignore (wask (hello "w"));
  let put = Wire.Put { db = 0; serial = 1; floor = 0; by = 0; why = "t"; kind = "scan"; name = "a.pdf"; typ = "application/pdf"; owner = 0; cold = false; data = "abc" } in
  let r, log = with_stderr (fun () -> wask put) in
  check (match r with Some (Wire.Err { code = "io"; message }) -> not (contains message "secret-place") | _ -> false) "paths: a vault's error names no path to the program";
  check (contains log "secret-place") "paths: the log says it (%S)" log;
  (* the log's line a second, for the tests after *)
  Fault.last := neg_infinity;
  Engine.close e

type gconn = { gc : Core.conn; send : Wire.request -> int * Core.input option; take : unit -> (int * int * int * Bytes.t) list option;
               bad_flush : bool ref; bad_wake : bool ref; closed : int ref }

let guard () =
  let sim = Sim_disk.create (Rng.make 17) in
  let disk = Sim_disk.disk sim in
  disk.mkdir "/g";
  let e = Result.get_ok (Engine.open_ disk "/g/shop") in
  (* the database's view raises what [boom] holds: a bug of the request that reads it *)
  let boom = ref None in
  let view () = (match !boom with Some x -> raise x | None -> ()); Atomic.get e.published in
  let v0 = Atomic.get e.published in
  let hub = Live.create v0 ~tag:v0.group ~durable:max_int in
  let d = { Core.memory = false; expiry = Expiry.create (); gone = Atomic.make false; journal = (fun () -> None); name = "shop"; index = 0; dir = "/g/shop"; view; sessions = Sessions.create (); more = (fun () -> []); hub = (fun () -> hub);
            files = Files.cell ~disk ~master:(fun () -> Ok (String.make 32 'k')) "/g/shop/vault" } in
  (* the writer, its groups given to the hub at once; [handoff] makes the next hand-off fail before the write is taken *)
  let handoff = ref None in
  let submit (_ : Core.db) ops by why k =
    (match !handoff with Some x -> handoff := None; raise x | None -> ());
    let b = Engine.prepare e [| ops, by, why |] in
    let r = (Engine.commit e b).(0) in
    if b.count > 0 then Live.frame hub ~tag:b.after.group (List.rev b.groups) b.after;
    k r
  in
  let props = [ { Schema.name = "person/name"; typ = Value.Ttext; many = false; unique = false };
                { Schema.name = "person/score"; typ = Tint; many = false; unique = false } ] in
  let ids, ops = Result.get_ok (Resolve.declare (Atomic.get e.published) props) in
  submit d ops 0 "declare" (fun r -> ignore (Result.get_ok r));
  let pname = List.nth ids 0 and pscore = List.nth ids 1 in
  let mk name = { Tokens.name; hash = Tokens.hash_of_text ("cph_" ^ name); databases = [ "shop", Tokens.Write ]; admin = false } in
  let srv = Core.create ~server_id:"s" ~cluster_id:"c" ~dbs:[| d |] ~tokens:(Tokens.with_tokens Tokens.empty [ mk "w" ]) ~now:disk.now
              ~new_session:(let n = ref 0 in fun () -> incr n; !n) () in
  let conn ?(session = 0) () =
    let out = Buffer.create 256 in
    let bad_flush = ref false and bad_wake = ref false and closed = ref 0 in
    let rec c =
      lazy
        (Core.connect srv
           ~wake:(fun () -> if !bad_wake then raise (Sys_error "Thread.create: Resource temporarily unavailable"))
           ~close:(fun () -> incr closed)
           ~flush:(fun () ->
             if !bad_flush then (bad_flush := false; raise (Raw "the transport failed"));
             let cc = Lazy.force c in
             Buffer.add_buffer out cc.Core.out;
             Buffer.clear cc.Core.out)
           ~submit)
    in
    let c = Lazy.force c in
    let next = ref 1 in
    let send req =
      let id = !next in
      incr next;
      let b = Buffer.create 64 and f = Buffer.create 64 in
      Wire.put_request b req;
      Wire.add_frame f ~id ~kind:(Wire.request_kind req) ~flags:0 b;
      let bytes = Buffer.to_bytes f in
      match Core.input ~arrived:0 c bytes 0 (Bytes.length bytes) with
      | _, why -> id, Some why
      | exception x -> check false "guard: request %d raised %s out of Core.input" id (Printexc.to_string x); id, None
    in
    (* every frame given since, the pushes too *)
    let take () =
      ignore (Core.move_pushes c);
      Buffer.add_buffer out c.out;
      Buffer.clear c.out;
      let s = Buffer.to_bytes out in
      Buffer.clear out;
      frames_of s
    in
    let g = { gc = c; send; take; bad_flush; bad_wake; closed } in
    ignore (send (Wire.Hello { version = Wire.version; token = "cph_w"; program = "t"; session }));
    ignore (take ());
    g
  in
  let get = Wire.Get { db = 0; thing = Schema.first_thing } in
  (* a request that raises: answered internal on its id, nothing more, the connection closed; the first one's line in
     the log, escaped *)
  let crashes =
    [ Raw "x\ncepheus: a forged line\027[2J"; Invalid_argument "index out of bounds"; Not_found; Division_by_zero; Out_of_memory;
      Stack_overflow; Sys_error "/secret/data/shop: Permission denied"; Failure "a bug" ]
  in
  List.iteri
    (fun i x ->
      let g = conn () in
      boom := Some x;
      let (id, why), log = with_stderr (fun () -> g.send get) in
      boom := None;
      let what = Printexc.to_string x in
      (match g.take () with
       | Some [ f ] ->
         check (is_internal ~id f && why = Some Core.Shut) "guard: a request that raised %s: answered internal, the connection closed" what;
         let m = match reply_of f with Some (Wire.Err e) -> e.message | _ -> "" in
         check (not (List.exists (contains m) [ what; "secret"; "forged"; "Raised"; "index"; "memory"; "overflow" ])) "guard: nothing of %s told the client" what
       | Some fs -> check false "guard: a request that raised %s: %d frames" what (List.length fs)
       | None -> check false "guard: a request that raised %s: a frame not whole" what);
      if i = 0 then begin
        let lines = List.filter (( <> ) "") (String.split_on_char '\n' log) in
        check
          (match lines with
           | [ l ] -> String.starts_with ~prefix:"cepheus: connection" l && contains l "x\\010cepheus: a forged line\\027[2J" && not (String.contains l '\027')
           | _ -> false)
          "guard: the failure in one line of the log, the client's bytes escaped (%S)" log
      end)
    crashes;
  (* rows over a MiB, then a failure between two frames of their reply: the frames sent are whole, the error ends them *)
  let text = String.make 48 'n' in
  for k = 0 to 24 do
    submit d (List.init 1000 (fun j -> Resolve.Add (-(j + 1), pname, Value.Text (Printf.sprintf "%s %d %d" text k j)))) 0 "rows" (fun r -> ignore (Result.get_ok r))
  done;
  let names = { Query.vars = 2; where = [ { Query.e = Var 0; p = pname; v = Var 1 } ]; ranges = [] } in
  let g = conn () in
  g.bad_flush := true;
  let id, why = g.send (Wire.Find { db = 0; query = names; select = Wire.Give [||]; extra = []; order = Top.none; timeout = 0 }) in
  (match g.take () with
   | Some ((first :: _ :: _) as fs) ->
     let last = List.nth fs (List.length fs - 1) in
     let (i1, _, fl1, _) = first in
     check (i1 = id && fl1 land Wire.f_more <> 0 && is_internal ~id last && why = Some Core.Shut && List.length fs = 2)
       "guard: a reply cut between its frames: whole frames, then internal on its id (%d frames)" (List.length fs)
   | Some fs -> check false "guard: a reply cut between its frames: %d frames" (List.length fs)
   | None -> check false "guard: a reply cut between its frames: a frame not whole");
  (* a write whose hand-off fails is not taken: the connection's flight and the session's left empty, the write sent
     again on a new connection applied once *)
  let a = conn () in
  let session = a.gc.session in
  let w = Wire.Write { expire = []; db = 0; serial = 1; floor = 1; by = 0; why = "once"; ops = [ Resolve.Add (-1, pname, Value.Text "once") ] } in
  handoff := Some (Sys_error "Thread.create: Resource temporarily unavailable");
  let id, why = a.send w in
  handoff := None;
  (match a.take () with
   | Some [ f ] -> check (is_internal ~id f && why = Some Core.Shut && a.gc.inflight = 0) "guard: a hand-off that failed: internal, nothing in flight (%d)" a.gc.inflight
   | _ -> check false "guard: a hand-off that failed: not one frame");
  let b = conn ~session () in
  let id, _ = b.send w in
  (match b.take () with
   | Some [ f ] -> check (match reply_of f with Some (Wire.Receipt _) -> true | _ -> false) "guard: the write sent again after a failed hand-off is applied"
   | Some fs -> check false "guard: the write sent again after a failed hand-off: %d frames (none: it waits for a write never taken)" (List.length fs)
   | None -> check false "guard: the write sent again: a frame not whole");
  ignore id;
  let once = { Query.vars = 1; where = [ { Query.e = Var 0; p = pname; v = Val (Value.Text "once") } ]; ranges = [] } in
  check ((match Cepheus.find (Atomic.get e.published) once with Ok l -> List.length l | Error _ -> -1) = 1) "guard: the write sent again is applied once";
  (* a write's reply that fails, in the thread that ends the write: that connection ends (internal, at its end), its
     flight empty; the thread goes on *)
  let a = conn () in
  a.bad_flush := true;
  let id, why = a.send (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "reply"; ops = [ Resolve.Add (-1, pscore, Value.Int 7) ] }) in
  Core.ending a.gc;
  (match a.take () with
   | Some [ r; f ] ->
     check (match reply_of r with Some (Wire.Receipt _) -> true | _ -> false) "guard: a reply that failed to be sent: its frame whole (id %d)" id;
     check (is_internal ~id:0 f && !(a.closed) = 1 && a.gc.inflight = 0 && why <> None)
       "guard: a reply that failed: the connection told internal and closed, nothing in flight (%d closes, %d in flight)" !(a.closed) a.gc.inflight
   | Some fs -> check false "guard: a reply that failed: %d frames" (List.length fs)
   | None -> check false "guard: a reply that failed: a frame not whole");
  (* a push that fails (the thread of its pushes not made) ends its own connection, never the hub: another watch of the
     question gets every change *)
  let scores = { Query.vars = 2; where = [ { Query.e = Var 0; p = pscore; v = Var 1 } ]; ranges = [] } in
  let watch g = ignore (g.send (Wire.Watch { db = 0; query = scores; select = Wire.Give [||]; from = 0; wextra = []; worder = Question.Top.none; wtimeout = 0 })); ignore (g.take ()) in
  let a = conn () and b = conn () and wr = conn () in
  watch a;
  watch b;
  a.bad_wake := true;
  let changes g =
    match g.take () with
    | Some fs -> List.length (List.filter (fun (_, kind, flags, _) -> kind = Wire.k_watch && flags land Wire.f_error = 0) fs)
    | None -> -1
  in
  let write v = ignore (wr.send (Wire.Write { expire = []; db = 0; serial = 0; floor = 0; by = 0; why = "push"; ops = [ Resolve.Add (-1, pscore, Value.Int v) ] })) in
  write 8;
  check (!(a.closed) = 1) "guard: a push that failed closes its connection (%d)" !(a.closed);
  Core.ending a.gc;
  check (match a.take () with Some fs -> List.exists (is_internal ~id:0) fs | None -> false) "guard: a push that failed: internal at the connection's end";
  let n1 = changes b in
  write 9;
  let n2 = changes b in
  check (n1 = 1 && n2 = 1) "guard: beside a push that failed, the other watch gets every change (%d, %d)" n1 n2;
  (* a watched question that fails at a frame (a view that lost a text its facts cite: a bug) ends its own watches,
     internal; the other questions go on *)
  let ada = ref 0 in
  submit d [ Resolve.Add (-1, pname, Value.Text "Ada") ] 0 "ada" (fun r -> ada := List.assoc (-1) (Result.get_ok r).things);
  let v = Atomic.get e.published in
  let h = Live.create v ~tag:v.group ~durable:max_int in
  let got1 = ref [] and got2 = ref [] in
  let q1 = { Query.vars = 3; where = [ { Query.e = Var 0; p = pscore; v = Var 1 }; { Query.e = Var 0; p = pname; v = Var 2 } ]; ranges = [] } in
  ignore (Live.subscribe h q1 (Wire.Give [| 2 |]) ~from:0 ~emit:(fun m -> got1 := m :: !got1; true));
  ignore (Live.subscribe h scores (Wire.Give [| 1 |]) ~from:0 ~emit:(fun m -> got2 := m :: !got2; true));
  let bt = Engine.prepare e [| [ Resolve.Add (!ada, pscore, Value.Int 3) ], 0, "frame" |] in
  ignore (Engine.commit e bt);
  let bad = { bt.after with Store.dict = (Store.empty ()).dict } in
  (match Live.frame h ~tag:bt.after.group (List.rev bt.groups) bad with
   | () ->
     check (match !got1 with Live.Ended { code = "internal"; _ } :: _ -> true | _ -> false) "guard: a watched question that failed at a frame: its watch ended internal";
     check (match !got2 with Live.Change { added = [ [| Value.Int 3 |] ]; _ } :: _ -> true | _ -> false) "guard: beside it, another question's watch gets its change"
   | exception x -> check false "guard: a watched question's failure at a frame left the hub: %s" (Printexc.to_string x));
  (* the hub's thread failing outside one question: every watch ends internal, and a watch made after starts at the
     frame's state, then gets its changes *)
  got2 := [];
  let bt = Engine.prepare e [| [ Resolve.Add (!ada, pscore, Value.Int 4) ], 0, "broken" |] in
  ignore (Engine.commit e bt);
  ignore (with_stderr (fun () -> Live.broken h (Failure "a bug of the hub") (Some (bt.after, bt.after.group))));
  check (match !got2 with [ Live.Ended { code = "internal"; _ } ] -> true | _ -> false) "guard: the hub's failure ends its watches internal";
  let got3 = ref [] in
  ignore (Live.subscribe h scores (Wire.Give [| 1 |]) ~from:0 ~emit:(fun m -> got3 := m :: !got3; true));
  let bt = Engine.prepare e [| [ Resolve.Add (!ada, pscore, Value.Int 5) ], 0, "after" |] in
  ignore (Engine.commit e bt);
  Live.frame h ~tag:bt.after.group (List.rev bt.groups) bt.after;
  let rows = function Live.Answer a -> List.sort compare a.rows | Live.Change ch -> List.sort compare ch.added | _ -> [] in
  check
    (match List.rev !got3 with
     | [ a; c ] -> List.mem [| Value.Int 4 |] (rows a) && rows c = [ [| Value.Int 5 |] ]
     | l -> ignore l; false)
    "guard: after the hub's failure, a new watch starts at the frame's state and gets the next change (%d messages)" (List.length !got3);
  (* a client that makes failures in a loop writes a line a second: the next one counts those left out *)
  let (), log = with_stderr (fun () -> for i = 1 to 50 do Fault.log "a test" (Failure (string_of_int i)) done) in
  Fault.last := neg_infinity;
  let (), log2 = with_stderr (fun () -> Fault.log "a test" (Failure "51")) in
  let lines s = List.filter (( <> ) "") (String.split_on_char '\n' s) in
  check (List.length (lines log) <= 1 && contains log2 "(and " && List.length (lines log2) = 1)
    "guard: failures in a loop, at most a line a second, the next one counting those left out (%S, %S)" log log2;
  Engine.close e

(* ---- a Raft cluster's frames in pieces (server/cluster.ml) ----
   A frame's pieces make it whole only in order, of one term, for one database; a newer term, a frame or a first
   piece of the same database breaks a sequence not whole; the frame assembled is the one cut; a piece that says more
   than its frame holds does not decode. *)
let pieces () =
  let frame = Bytes.init 5000 (fun i -> Char.chr (i * 31 land 255)) in
  let cut id size = List.init ((5000 + size - 1) / size) (fun k -> Cluster.encode_piece id ~total:5000 ~off:(k * size) frame (min size (5000 - (k * size)))) in
  let feed seqs entries =
    List.filter_map
      (fun (i, tm, d) -> match Cluster.decode_entry d with Some e -> Option.map (fun q -> i, q) (Cluster.track seqs i tm e) | None -> None)
      entries
  in
  let a = cut "aaaaaaaaaaaaaaaa" 1000 and b = cut "bbbbbbbbbbbbbbbb" 700 in
  let seqs = Hashtbl.create 2 in
  (* two databases' pieces between each other, of one term *)
  let mixed = List.concat (List.mapi (fun k x -> [ x ] @ (match List.nth_opt b k with Some y -> [ y ] | None -> [])) a) @ List.filteri (fun k _ -> k >= List.length a) b in
  let whole = feed seqs (List.mapi (fun i d -> i + 1, 3, d) mixed) in
  check (List.length whole = 2 && Hashtbl.length seqs = 0) "pieces of two databases between each other: two frames whole";
  (* a newer term breaks it *)
  let seqs = Hashtbl.create 2 in
  let es = List.mapi (fun i d -> i + 1, (if i < 2 then 3 else 4), d) a in
  check (feed seqs es = [] && Hashtbl.length seqs = 0) "a newer term in the middle: never whole";
  (* a frame of the same database, a first piece of the same database *)
  let seqs = Hashtbl.create 2 in
  let es = [ 1, 3, List.nth a 0; 2, 3, Cluster.encode_frame "aaaaaaaaaaaaaaaa" (Bytes.make 40 'x') ] @ List.mapi (fun i d -> i + 3, 3, d) (List.tl a) in
  check (feed seqs es = []) "a frame of the same database in the middle: never whole";
  let seqs = Hashtbl.create 2 in
  let es = (1, 3, List.nth a 0) :: List.mapi (fun i d -> i + 2, 3, d) a in
  check (List.map fst (feed seqs es) = [ 1 + List.length a ]) "a first piece again: the sequence starts there";
  (* out of order *)
  let seqs = Hashtbl.create 2 in
  let es = List.mapi (fun i d -> i + 1, 3, d) (List.nth a 1 :: List.nth a 0 :: List.tl (List.tl a)) in
  check (feed seqs es = []) "pieces out of order: never whole";
  (* the frame assembled from a log *)
  let dir = Filename.concat (Option.value (Sys.getenv_opt "CEPHEUS_TMP") ~default:(Filename.get_temp_dir_name ())) (Printf.sprintf "cepheus-pieces-%d" (Unix.getpid ())) in
  C.rmrf dir;
  let l, _ = Raftlog.open_ Disk.real dir ~cluster:"cph-c-0123456789abcdef" in
  Raftlog.append l ~first:1 ~commit:0 (List.map (fun d -> 3, d) a);
  let got = Cluster.assemble l ~pend:(fun _ -> None) ~get:(Raftlog.read l) ~from:1 ~upto:(List.length a) ~total:5000 in
  check (Bytes.equal got frame) "the frame assembled from the log is the one cut";
  let half = List.length a / 2 in
  (* the entries given to the disk come first: there, the disk's older ones are to be cut *)
  let other = cut "aaaaaaaaaaaaaaaa" 1000 in
  let got = Cluster.assemble l ~pend:(fun i -> if i > half then Some (3, List.nth other (i - 1)) else None) ~get:(Raftlog.read l)
      ~from:1 ~upto:(List.length a) ~total:5000 in
  check (Bytes.equal got frame) "assembled with the entries given to the disk first";
  let damaged = Bytes.of_string "\001aaaaaaaaaaaaaaaa----------------------" in
  check (match Cluster.assemble l ~pend:(fun i -> if i = 2 then Some (3, damaged) else None) ~get:(Raftlog.read l) ~from:1 ~upto:(List.length a) ~total:5000 with
         | _ -> false | exception Raftlog.Damaged _ -> true) "an entry that is not a piece where its sequence says: damage, never a frame";
  Raftlog.close l;
  C.rmrf dir;
  let bad = Cluster.encode_piece "aaaaaaaaaaaaaaaa" ~total:5000 ~off:4500 frame 500 in
  Bytes.set_int64_le bad 25 4600L;
  check (Cluster.decode_entry bad = None) "a piece past its frame's end does not decode";
  Bytes.set_int64_le bad 17 (Int64.of_int (Cluster.max_total + 1));
  check (Cluster.decode_entry bad = None) "a frame longer than a group may be does not decode"

let () =
  toml ();
  config ();
  versions ();
  tokens ();
  wire ();
  origins ();
  rights ();
  tokens_golden ();
  rights_kinds ();
  rights_derived ();
  rights_equality ();
  fdpass ();
  followed_rules ();
  follower_drops_replaced ();
  request_ids ();
  tcp_connect ();
  files ();
  files_wire ();
  watch_window ();
  sums_wire ();
  answer_bounds ();
  timeouts ();
  reply_bounds ();
  view_budget ();
  rdf_parts ();
  hello_once ();
  pieces ();
  (* last: its questions spawn domains, after which no test may fork *)
  guard ();
  C.finish "server unit"
