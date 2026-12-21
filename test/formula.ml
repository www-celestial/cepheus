(* The formula language: expressions as canonical text (Expr), and the evaluator of the library cepheus_formula
   (linked here, so installed at start) through the core's Formula_hook: OpenFormula's types, typed errors, exact
   money, dates, arrays, LET and LAMBDA, and the evaluator's limits.

     formula.exe *)

open Cepheus
module C = Check

let env = { Formula_hook.var = (fun _ -> None); today = None; zone = Zone.utc; language = "en" }

let parse s = match Expr.of_text s with Ok e -> e | Error m -> failwith (Printf.sprintf "%s: %s" s m)
let eval s = Formula_hook.eval env (parse s)

let show = function
  | Formula_hook.Value (v, t) -> Printf.sprintf "%s : %s" (Value.to_string v) (Value.typ_name t)
  | Values l -> "[" ^ String.concat "; " (List.map (fun (v, _) -> Value.to_string v) l) ^ "]"
  | Blank -> "blank"
  | Error e -> e

let is s expected = let got = eval s in C.check (got = expected) "%s is %s (got %s)" s (show expected) (show got)

(* ---- random expressions ---- *)

let names = [| "x"; "y"; "total"; "i12"; "f1.5"; "_"; "?3"; "#t"; "a b"; "|"; "\\"; "LAMBDA"; ""; "é"; "1"; "@"; "m2:5"; "d9"; "NEG" |]
let funs = [| "+"; "-"; "*"; "/"; "^"; "&"; "="; "<>"; "<="; "NEG"; "%"; "IF"; "SUM"; "LET"; "LAMBDA"; ""; "a b"; "i3" |]
let texts = [| ""; "a"; "\"quoted\""; "back\\slash"; "Écran 27 pouces"; "(paren)"; "line\nbreak"; "|bar|"; " " |]

let rec random rng d : Expr.t =
  let pick a = a.(Rng.int rng (Array.length a)) in
  match Rng.int rng (if d = 0 then 6 else 9) with
  | 0 -> (
    match Rng.int rng 7 with
    | 0 -> Lit (Int (match Rng.int rng 4 with 0 -> max_int | 1 -> min_int | _ -> Rng.int rng 2000 - 1000), Tint)
    | 1 -> Lit (Float (match Rng.int rng 3 with 0 -> 1e20 | 1 -> -0.1 | _ -> float_of_int (Rng.int rng 100000) /. 7.), Tfloat)
    | 2 -> Lit (Bool (Rng.int rng 2 = 0), Tbool)
    | 3 -> Lit (Text (pick texts), Ttext)
    | 4 -> Lit (Date (Rng.int rng 2_000_000_000_000 - 1_000_000_000_000), Tdate)
    | 5 -> let s = Rng.int rng 19 in Lit (Money (Rng.int rng 200000 - 100000), Tmoney s)
    | _ -> Lit (Link (Rng.int rng 100000), Tlink))
  | 1 -> Blank
  | 2 -> Var (Rng.int rng 20)
  | 3 | 4 | 5 -> Name (pick names)
  | 6 | 7 -> Call (pick funs, List.init (Rng.int rng 4) (fun _ -> random rng (d - 1)))
  | _ ->
    if Rng.int rng 2 = 0 then Lambda (List.init (Rng.int rng 3) (fun _ -> pick names), random rng (d - 1))
    else Call ("", random rng (d - 1) :: List.init (Rng.int rng 3) (fun _ -> random rng (d - 1)))

let () =
  Printf.printf "- expr: text round-trips\n%!";
  let rng = Rng.make 7 in
  let bad = ref 0 in
  for _ = 1 to 10_000 do
    let e = random rng 5 in
    match Expr.of_text (Expr.text e) with
    | Ok e' when e' = e -> ()
    | r ->
      incr bad;
      if !bad <= 3 then C.fail "%s reads back as %s" (Expr.text e) (match r with Ok e' -> Expr.text e' | Error m -> m)
  done;
  C.check (!bad = 0) "10,000 random expressions read back as themselves";
  C.check (Expr.vars (parse "(+ ?3 (LET x ?1 (* x ?3)))") = [ 1; 3 ]) "vars: each once, ascending";
  Printf.printf "- expr: of_text refuses with the offset\n%!";
  (match Expr.of_text "(+ ?0" with
   | Error m -> C.check (C.contains m "offset 5") "(+ ?0: %s" m
   | Ok _ -> C.fail "(+ ?0 read");
  C.check (match Expr.of_text "(/ 1 0)" with Error m -> C.contains m "offset 3" | Ok _ -> false) "a bare number is no name: i1 is the Int";
  C.check (match Expr.of_text "(+ i1 i2))" with Error m -> C.contains m "offset 9" | Ok _ -> false) "more after the expression";
  C.check (Expr.of_text "(LAMBDA x x)" |> Result.is_error) "LAMBDA's parameters in parentheses";
  Printf.printf "- eval: money stays exact\n%!";
  is "(+ m2:10 m2:20)" (Value (Money 30, Tmoney 2));
  is "(* m2:5 f0.5)" (Value (Money 3, Tmoney 2));
  is "(* m2:-5 f0.5)" (Value (Money (-3), Tmoney 2));
  is "(+ m2:10 m3:1)" (Value (Money 101, Tmoney 3));
  is "(* m2:1999 i3)" (Value (Money 5997, Tmoney 2));
  is "(/ m2:100 i3)" (Value (Money 33, Tmoney 2));
  is "(/ m2:100 m2:50)" (Value (Float 2., Tfloat));
  is "(& \"total \" m2:30)" (Value (Text "total 0.30", Ttext));
  Printf.printf "- eval: errors propagate leftmost\n%!";
  is "(+ (/ i1 i0) (NA))" (Error "#DIV/0!");
  is "(+ (NA) (/ i1 i0))" (Error "#N/A");
  is "(* \"a\" (NA))" (Error "#VALUE!");
  is "(nofunction i1)" (Error "#NAME?");
  Printf.printf "- eval: IF does not evaluate the branch not taken\n%!";
  is "(IF #t i1 (/ i1 i0))" (Value (Int 1, Tint));
  (* the branch not taken would run without end (#CALC! of the whole) *)
  let forever = "((LAMBDA (f) (f f)) (LAMBDA (f) (f f)))" in
  is ("(IF #t i1 " ^ forever ^ ")") (Value (Int 1, Tint));
  is ("(IF #f " ^ forever ^ " i2)") (Value (Int 2, Tint));
  is forever (Error "#CALC!");
  is ("(AND #f " ^ forever ^ ")") (Value (Bool false, Tbool));
  is ("(OR #t " ^ forever ^ ")") (Value (Bool true, Tbool));
  is ("(IFS #f " ^ forever ^ " #t i3 " ^ forever ^ " i4)") (Value (Int 3, Tint));
  is ("(SWITCH i2 i1 " ^ forever ^ " i2 \"two\" " ^ forever ^ ")") (Value (Text "two", Ttext));
  is "(IF #f i1)" (Value (Bool false, Tbool));
  is "(IFS #f i1)" (Error "#N/A");
  is "(SWITCH \"B\" \"a\" i1 \"b\" i2)" (Value (Int 2, Tint));
  Printf.printf "- eval: LET and LAMBDA\n%!";
  is "(LET x i2 ((LAMBDA (y) (* x y)) i5))" (Value (Int 10, Tint));
  is "(LET f (LAMBDA (a b) (- a b)) (f i10 i3))" (Value (Int 7, Tint));
  is "(LET x i1 x i2 x)" (Value (Int 2, Tint));
  is "((LAMBDA (a) a) i1 i2)" (Error "#VALUE!");
  is "(LAMBDA (a) a)" (Error "#CALC!");
  Printf.printf "- eval: an array plus a number broadcasts\n%!";
  is "(+ (ARRAY (ARRAYROW i1 i2) (ARRAYROW i3 i4)) i10)" (Values [ (Int 11, Tint); (Int 12, Tint); (Int 13, Tint); (Int 14, Tint) ]);
  is "(* (ARRAY (ARRAYROW i1 i2)) (ARRAY (ARRAYROW i10) (ARRAYROW i100)))" (Values [ (Int 10, Tint); (Int 20, Tint); (Int 100, Tint); (Int 200, Tint) ]);
  is "(+ (ARRAY (ARRAYROW i1 i2 i3)) (ARRAY (ARRAYROW i1 i2)))" (Error "#N/A");
  is "(IF (ARRAY (ARRAYROW #t #f)) \"y\" \"n\")" (Values [ (Text "y", Ttext); (Text "n", Ttext) ]);
  Printf.printf "- eval: date plus days, date minus date\n%!";
  is "(+ d0 i1)" (Value (Date 86_400_000, Tdate));
  is "(+ i2 d0)" (Value (Date 172_800_000, Tdate));
  is "(- d172800000 d0)" (Value (Float 2., Tfloat));
  is "(+ d0 f0.5)" (Value (Date 43_200_000, Tdate));
  is "(+ d0 d0)" (Error "#VALUE!");
  is "(& \"on \" d1798070400000)" (Value (Text "on 2026-12-24", Ttext));
  Printf.printf "- eval: depth past 256 is #CALC!\n%!";
  let nested n = String.concat "" (List.init n (fun _ -> "(+ i1 ")) ^ "i0" ^ String.make n ')' in
  is (nested 200) (Value (Int 200, Tint));
  is (nested 300) (Error "#CALC!");
  Printf.printf "- eval: \"3\" + 1 is 4, \"a\" + 1 is #VALUE!\n%!";
  is "(+ \"3\" i1)" (Value (Int 4, Tint));
  is "(+ \"a\" i1)" (Error "#VALUE!");
  is "(+ \"1.5\" i1)" (Value (Float 2.5, Tfloat));
  is "(+ _ i1)" (Value (Int 1, Tint));
  is "(& _ \"a\")" (Value (Text "a", Ttext));
  is "(+ #t i1)" (Value (Int 2, Tint));
  Printf.printf "- eval: numbers, comparisons and texts as OpenFormula\n%!";
  is "(+ i4611686018427387903 i1)" (Value (Float 4611686018427387904., Tfloat));
  is "(/ i6 i3)" (Value (Int 2, Tint));
  is "(/ i1 i4)" (Value (Float 0.25, Tfloat));
  is "(^ i2 i10)" (Value (Int 1024, Tint));
  is "(^ i0 i0)" (Error "#NUM!");
  is "(% i50)" (Value (Float 0.5, Tfloat));
  is "(NEG m2:150)" (Value (Money (-150), Tmoney 2));
  is "(= \"abc\" \"ABC\")" (Value (Bool true, Tbool));
  is "(= \"écran\" \"ÉCRAN\")" (Value (Bool true, Tbool));
  is "(< i3 \"3\")" (Value (Bool true, Tbool));
  is "(< \"z\" #f)" (Value (Bool true, Tbool));
  is "(= m2:30 f0.3)" (Value (Bool true, Tbool));
  is "(= _ i0)" (Value (Bool true, Tbool));
  is "(& \"a\" f0.30000000000000004)" (Value (Text "a0.3", Ttext));
  is "(& i1 #t)" (Value (Text "1TRUE", Ttext));
  let env1 = { env with var = (fun i -> if i = 0 then Some (Value.Int 41, Value.Tint) else None) } in
  C.check (Formula_hook.eval env1 (parse "(+ ?0 i1)") = Value (Int 42, Tint)) "a variable's value";
  C.check (Formula_hook.eval env1 (parse "(+ ?1 i1)") = Value (Int 1, Tint)) "a variable with no value is blank";
  Printf.printf "- eval: over a group's values\n%!";
  C.check (Formula_hook.eval_over env [| Some (Int 1, Tint); None; Some (Int 2, Tint) |] (parse "(LAMBDA (xs) (+ xs i1))")
           = Values [ (Int 2, Tint); (Int 1, Tint); (Int 3, Tint) ]) "a LAMBDA over a column";
  Printf.printf "- check: names, arguments, LET and LAMBDA\n%!";
  let refused s m = match Formula_hook.check (parse s) with Error got -> C.check (C.contains got m) "%s refused: %s" s got | Ok () -> C.fail "%s passed" s in
  refused "(NOPE i1)" "NOPE is not a function";
  refused "(IF i1)" "IF takes 2 to 3 arguments, not 1";
  refused "(NA i1)" "NA takes 0 arguments, not 1";
  refused "(LET x i1)" "LET takes names and values in pairs";
  refused "(LET i1 i2 i3)" "LET's names are names";
  refused "(+ y i1)" "y is neither a name of LET or LAMBDA nor a function";
  refused "(LAMBDA (a a) a)" "LAMBDA names a parameter twice";
  C.check (Formula_hook.check (parse "(LET x i2 f (LAMBDA (y) (* x y)) (f x))") = Ok ()) "LET and LAMBDA's names known";
  C.check (List.exists (fun (e : Formula_hook.entry) -> e.name = "IF" && e.category = "logic" && e.min_args = 2) (Formula_hook.catalog ())) "the catalog";
  (* ---- the library's cases (test/formula_cases.ml) ---- *)
  let module F = Formula_cases in
  let num v (t : Value.typ) =
    match v, t with
    | Value.Int i, _ -> Some (float_of_int i)
    | Float f, _ -> Some f
    | Money u, Tmoney s -> Some (float_of_int u /. (10. ** float_of_int s))
    | Date ms, _ -> Some (float_of_int ms /. 86_400_000.)
    | _ -> None
  in
  let close tol a b = a = b || Float.abs (a -. b) <= tol *. Float.max (Float.abs a) (Float.abs b) in
  let rec meets (got : Formula_hook.outcome) (e : F.expect) =
    match e, got with
    | N f, Value (v, t) -> (match num v t with Some g -> close 1e-12 g f | None -> false)
    | Near (f, tol), Value (v, t) -> (match num v t with Some g -> close tol g f | None -> false)
    | I i, Value (Int j, _) -> i = j
    | T x, Value (Text y, _) -> x = y
    | B x, Value (Bool y, _) -> x = y
    | E x, Error y -> x = y
    | Bl, Blank -> true
    | A l, Values vs -> List.length l = List.length vs && List.for_all2 (fun e (v, t) -> meets (Value (v, t)) e) l vs
    | Dt (y, m, d), Value (Date ms, _) -> ms = Zone.days_from_civil y m d * 86_400_000
    | _ -> false
  in
  let rec show_expect (e : F.expect) =
    match e with
    | N f -> Printf.sprintf "%.17g" f | Near (f, t) -> Printf.sprintf "%.10g (to %g)" f t | I i -> string_of_int i | T x -> Printf.sprintf "%S" x
    | B b -> string_of_bool b | E x -> x | Bl -> "blank" | A l -> "{" ^ String.concat "," (List.map show_expect l) ^ "}"
    | Dt (y, m, d) -> Printf.sprintf "%04d-%02d-%02d" y m d
  in
  let run_cases section cats =
    Printf.printf "- %s\n%!" section;
    List.iter
      (fun (cat, src, e) ->
        if List.mem cat cats then
          match F.parse src with
          | exception F.Syntax m -> C.fail "%s: %s" src m
          | x ->
            C.check (Formula_hook.check x = Ok ()) "%s checks" src;
            let got = Formula_hook.eval env x in
            C.check (meets got e) "%s is %s (got %s)" src (show_expect e) (show got))
      F.cases
  in
  run_cases "cases: math, logic, info" [ "math"; "logic"; "info" ];
  run_cases "cases: text, date" [ "text"; "date" ];
  run_cases "cases: stat, lookup and dynamic arrays" [ "stat"; "lookup" ];
  run_cases "cases: finance" [ "finance" ];
  let paris = { env with zone = Zone.find "Europe/Paris" } in
  let in_env env s expected = let got = Formula_hook.eval env (parse s) in C.check (got = expected) "%s is %s (got %s)" s (show expected) (show got) in
  Printf.printf "- text: LEN and MID count characters\n%!";
  is "(LEN \"Écran\")" (Value (Int 5, Tint));
  is "(MID \"Écran 27 pouces\" i1 i5)" (Value (Text "Écran", Ttext));
  is "(RIGHT \"déjà\" i2)" (Value (Text "jà", Ttext));
  Printf.printf "- date: EOMONTH, NETWORKDAYS and WEEKNUM in Europe/Paris\n%!";
  (* 2026-03-31 22:30 UTC is April 1st, 00:30, in Paris (summer time since March 29) *)
  in_env paris "(EOMONTH d1774996200000 i0)" (Value (Date 1777500000000, Tdate));
  in_env env "(EOMONTH d1774996200000 i0)" (Value (Date (Zone.days_from_civil 2026 3 31 * 86_400_000), Tdate));
  (* Saturday 28 March 00:30 to Saturday 4 April 00:30 in Paris: five work days (six in UTC, from Friday to Friday) *)
  in_env paris "(NETWORKDAYS d1774654200000 d1775255400000)" (Value (Int 5, Tint));
  in_env env "(NETWORKDAYS d1774654200000 d1775255400000)" (Value (Int 6, Tint));
  (* Sunday 4 January 2026 00:30 in Paris, still Saturday 3 in UTC *)
  in_env paris "(WEEKNUM d1767483000000)" (Value (Int 2, Tint));
  in_env env "(WEEKNUM d1767483000000)" (Value (Int 1, Tint));
  in_env paris "(DAY d1774996200000)" (Value (Int 1, Tint));
  in_env paris "(DATE i2026 i3 i29)" (Value (Date 1774738800000, Tdate));
  Printf.printf "- text: TEXT of a date in fr\n%!";
  let fr = { paris with language = "fr" } in
  in_env fr "(TEXT d1797807600000 \"dddd d mmmm yyyy\")" (Value (Text "lundi 21 décembre 2026", Ttext));
  in_env paris "(TEXT d1797807600000 \"dddd d mmmm yyyy\")" (Value (Text "Monday 21 December 2026", Ttext));
  in_env fr "(TEXT d1797807600000 \"ddd d mmm\")" (Value (Text "lun. 21 déc.", Ttext));
  in_env fr "(FIXED f1234.567 i2)" (Value (Text "1\xE2\x80\xAF234,57", Ttext));
  in_env fr "(DOLLAR f-1234.567)" (Value (Text "-1\xE2\x80\xAF234,57\xC2\xA0\xE2\x82\xAC", Ttext));
  in_env fr "(TEXT f1234.5 \"#,##0.00\")" (Value (Text "1\xE2\x80\xAF234,50", Ttext));
  Printf.printf "- regex: modes 0, 1 and 2 of REGEXEXTRACT\n%!";
  let xl src expected = let got = Formula_hook.eval env (F.parse src) in C.check (meets got expected) "%s is %s (got %s)" src (show_expect expected) (show got) in
  xl "REGEXEXTRACT(\"x12y345\",\"(\\d)(\\d+)\")" (T "12");
  xl "REGEXEXTRACT(\"x12y345\",\"(\\d)(\\d+)\",1)" (A [ T "12"; T "345" ]);
  xl "REGEXEXTRACT(\"x12y345\",\"(\\d)(\\d+)\",2)" (A [ T "1"; T "2" ]);
  Printf.printf "- regex: REGEXREPLACE occurrence 2 and -1\n%!";
  xl "REGEXREPLACE(\"1 2 3\",\"\\d\",\"x\",2)" (T "1 x 3");
  xl "REGEXREPLACE(\"1 2 3\",\"\\d\",\"x\",-1)" (T "1 2 x");
  Printf.printf "- regex: case_sensitivity 1 folds \xC3\x89 and \xC3\xA9\n%!";
  xl "REGEXTEST(\"\xC3\x89cran\",\"^\xC3\xA9cran$\",1)" (B true);
  xl "REGEXTEST(\"\xC3\x89cran\",\"^\xC3\xA9cran$\")" (B false);
  Printf.printf "- regex: a lookahead is #VALUE!\n%!";
  xl "REGEXTEST(\"price\",\"p(?=r)\")" (E "#VALUE!");
  xl "REGEXEXTRACT(\"price\",\"(?<=p)r\")" (E "#VALUE!");
  Printf.printf "- regex: (a+)+$ on 30 a's and a b answers within the step budget\n%!";
  let t0 = Unix.gettimeofday () in
  xl ("REGEXTEST(\"" ^ String.make 30 'a' ^ "b\",\"^(a+)+$\")") (B false);
  xl ("REGEXTEST(\"" ^ String.make 30_000 'a' ^ "b\",\"^(a+)+$\")") (B false);
  C.check (Unix.gettimeofday () -. t0 < 10.) "no hang: %.2f s" (Unix.gettimeofday () -. t0);
  Printf.printf "- regex: positions count characters\n%!";
  xl "REGEXEXTRACT(\"\xC3\x89cran 27 pouces\",\"\\d+\")" (T "27");
  xl "REGEXREPLACE(\"\xC3\x89cran 27 pouces\",\"^.{5}\",\"Moniteur\")" (T "Moniteur 27 pouces");
  Printf.printf "- arrays: FILTER, SORT, UNIQUE on a 3x2 array\n%!";
  let t32 = "{3,\"c\";1,\"a\";3,\"c\"}" in
  xl ("FILTER(" ^ t32 ^ ",{TRUE;TRUE;FALSE})") (A [ I 3; T "c"; I 1; T "a" ]);
  xl ("SORT(" ^ t32 ^ ")") (A [ I 1; T "a"; I 3; T "c"; I 3; T "c" ]);
  xl ("UNIQUE(" ^ t32 ^ ")") (A [ I 3; T "c"; I 1; T "a" ]);
  xl ("ROWS(UNIQUE(" ^ t32 ^ "))") (I 2);
  Printf.printf "- arrays: REDUCE and SCAN with a LAMBDA\n%!";
  xl "REDUCE(0,SEQUENCE(100),LAMBDA(a,x,a+x))" (I 5050);
  xl "SCAN(\"\",{\"a\",\"b\",\"c\"},LAMBDA(a,x,a&x))" (A [ T "a"; T "ab"; T "abc" ]);
  xl "REDUCE(0,{1,2},LAMBDA(a,a))" (E "#VALUE!");
  Printf.printf "- arrays: SEQUENCE(2000, 1000) is #CALC!\n%!";
  xl "SEQUENCE(2000,1000)" (E "#CALC!");
  xl "ROWS(SEQUENCE(1000,500))" (I 1000);
  Printf.printf "- stat: NORM.S.INV(0.975) to 1e-9 (its OpenFormula name, LEGACY.NORMSINV)\n%!";
  xl "LEGACY.NORMSINV(0.975)" (Near (1.959963984540054, 1e-9));
  xl "LEGACY.NORMSINV(0.025)" (Near (-1.959963984540054, 1e-9));
  Printf.printf "- fin: IRR that does not converge is #NUM!\n%!";
  xl "IRR({1,2,3})" (E "#NUM!");
  xl "IRR({-1,-2,-3})" (E "#NUM!");
  xl "RATE(10,100,1000)" (E "#NUM!");
  xl "XIRR({-10,-20},{\"2008-01-01\",\"2008-03-01\"})" (E "#NUM!");
  Printf.printf "- fin: PMT on a Money principal gives a Float\n%!";
  (match eval "(PMT f0.01 i12 m2:1000000)" with
   | Value (Float f, Tfloat) -> C.check (Float.abs (f +. 888.4878867834168) < 1e-9) "PMT of m2:1000000 is -888.4878867834168 (got %.17g)" f
   | got -> C.fail "PMT of m2:1000000 is a Float (got %s)" (show got));
  Printf.printf "- date: TODAY reads the clock's day\n%!";
  in_env { paris with today = Some 1797807600000 } "(TODAY)" (Value (Date 1797807600000, Tdate));
  in_env { paris with today = Some 1797807600000 } "(DAY (TODAY))" (Value (Int 21, Tint));
  Printf.printf "- money: the rounding functions keep a Money's scale\n%!";
  is "(ROUND m2:1234 i1)" (Value (Money 1230, Tmoney 2));
  is "(ROUND m2:-1250 i0)" (Value (Money (-1300), Tmoney 2));
  is "(ROUNDDOWN m2:1299 i0)" (Value (Money 1200, Tmoney 2));
  is "(SUM m2:10 m2:20 f0.5)" (Value (Money 80, Tmoney 2));
  is "(MOD m2:550 i2)" (Value (Money 150, Tmoney 2));
  is "(ABS m2:-5)" (Value (Money 5, Tmoney 2));
  Printf.printf "- criteria: wildcards and comparisons as Excel\n%!";
  List.iter
    (fun (crit, n) ->
      let src = "COUNTIF(" ^ F.criteria_cells ^ "," ^ crit ^ ")" in
      let got = Formula_hook.eval env (F.parse src) in
      C.check (got = Value (Int n, Tint)) "COUNTIF(cells, %s) is %d (got %s)" crit n (show got))
    F.criteria;
  Printf.printf "- catalog: every registered name has a case\n%!";
  let called = Hashtbl.create 256 in
  let rec walk (e : Expr.t) =
    match e with
    | Call (n, args) -> Hashtbl.replace called n (); List.iter walk args
    | Lambda (_, b) -> walk b
    | _ -> ()
  in
  List.iter (fun (_, src, _) -> walk (F.parse src)) F.cases;
  List.iter
    (fun (e : Formula_hook.entry) ->
      if List.mem e.category [ "math"; "logic"; "info"; "text"; "date"; "stat"; "lookup"; "finance" ] then C.check (Hashtbl.mem called e.name) "%s (%s) has a case" e.name e.category)
    (Formula_hook.catalog ());
  C.check
    (List.for_all (fun (e : Formula_hook.entry) -> e.volatile = List.mem e.name [ "RAND"; "RANDBETWEEN"; "NOW"; "RANDARRAY" ]) (List.filter (fun (e : Formula_hook.entry) -> e.category <> "operator") (Formula_hook.catalog ())))
    "RAND, RANDBETWEEN, RANDARRAY and NOW alone are volatile";
  C.finish "formula"
