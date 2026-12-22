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

(* ---- hostile arguments: every function answers within its budget, with an error or a value ---- *)

exception Too_long

(* an evaluation's time and the bytes it allocated, or the exception that escaped it; one past 10 s is stopped (an
   alarm raises inside it), so that the test goes on and names it *)
let measured env x =
  let b0 = Gc.allocated_bytes () and t0 = Unix.gettimeofday () in
  Sys.set_signal Sys.sigalrm (Sys.Signal_handle (fun _ -> raise Too_long));
  ignore (Unix.alarm 10);
  let r = match Formula_hook.eval env x with o -> Ok o | exception ex -> Error (Printexc.to_string ex) in
  ignore (Unix.alarm 0);
  r, Unix.gettimeofday () -. t0, Gc.allocated_bytes () -. b0

(* within 2 s (1 s on a quiet machine), 512 MB allocated at most, nothing raised *)
let bounded env what x =
  let r, t, b = measured env x in
  (match r with Ok _ -> () | Error m -> C.fail "%s raised %s" what m);
  C.check (t < 2.) "%s answers within 2 s (%.2f s)" what t;
  C.check (b < 512e6) "%s allocates under 512 MB (%.0f MB)" what (b /. 1e6)

let hostile () =
  let open Expr in
  let lit v t = Lit (v, t) in
  let i n = lit (Int n) Tint and f x = lit (Float x) Tfloat in
  let txt n = lit (Text (String.make n 'a')) Ttext in
  let call n a = Call (n, a) in
  (* the thing #5 as ?1, as a rule's link variable *)
  let env = { env with var = (function 1 -> Some (Value.Link 5, Value.Tlink) | _ -> None) } in
  let values =
    [ "max_int", i max_int; "min_int", i min_int; "1e9", i 1_000_000_000; "4e9", f 4e9; "1e18", f 1e18; "-1e18", f (-1e18); "1e300", f 1e300;
      "-1e300", f (-1e300); "a text of 32,767 bytes", txt 32_767; "SEQUENCE(1000)", call "SEQUENCE" [ i 1000 ];
      "LAMBDA(x, x)", Lambda ([ "x" ], Name "x"); "a thing", Var 1 ]
  in
  Printf.printf "- limits: every function with hostile arguments (max_int, 1e18, 1e300, huge texts and arrays, LAMBDA, a thing)\n%!";
  let slowest = ref ("", 0.) in
  List.iter
    (fun (e : Formula_hook.entry) ->
      if e.category <> "operator" || e.name = "&" then begin
        let top = if e.max_args > 6 then e.min_args + 2 else e.max_args in
        for a = max 1 e.min_args to max 1 top do
          List.iter
            (fun (vn, v) ->
              for k = -1 to a - 1 do
                (* k = -1: every argument hostile; else only the k-th, the others 2 *)
                let args = List.init a (fun j -> if k = -1 || j = k then v else i 2) in
                let what = Printf.sprintf "%s of %d argument%s, %s %s" e.name a (if a = 1 then "" else "s") (if k = -1 then "all" else Printf.sprintf "the %d-th" (k + 1)) vn in
                let r, t, b = measured env (call e.name args) in
                if t > snd !slowest then slowest := what, t;
                (match r with Ok _ -> () | Error m -> C.fail "%s raised %s" what m);
                C.check (t < 2.) "%s answers within 2 s (%.2f s)" what t;
                C.check (b < 512e6) "%s allocates under 512 MB (%.0f MB)" what (b /. 1e6)
              done)
            values
        done
      end)
    (Formula_hook.catalog ());
  Printf.printf "  slowest: %s, %.3f s\n%!" (fst !slowest) (snd !slowest);
  Printf.printf "- limits: arrays and texts past the budget are #CALC! before they are built\n%!";
  let calc what x =
    let r, t, b = measured env x in
    C.check (r = Ok (Formula_hook.Error "#CALC!") || (match r with Ok (Formula_hook.Error _) -> true | _ -> false)) "%s is an error (got %s)" what
      (match r with Ok o -> show o | Error m -> m);
    C.check (t < 2.) "%s answers within 2 s (%.2f s)" what t;
    C.check (b < 512e6) "%s allocates under 512 MB (%.0f MB)" what (b /. 1e6)
  in
  calc "SEQUENCE(400000) & REPT(\"x\", 30000)" (call "&" [ call "SEQUENCE" [ i 400_000 ]; call "REPT" [ lit (Text "x") Ttext; i 30_000 ] ]);
  calc "SEQUENCE(2^32, 2^32)" (call "SEQUENCE" [ i (1 lsl 32); i (1 lsl 32) ]);
  calc "SEQUENCE(3e9, 3e9)" (call "SEQUENCE" [ f 3e9; f 3e9 ]);
  calc "RANDARRAY(3e9, 3e9)" (call "RANDARRAY" [ f 3e9; f 3e9 ]);
  calc "MAKEARRAY(1e8, 1e8, LAMBDA(r, c, 1))" (call "MAKEARRAY" [ f 1e8; f 1e8; Lambda ([ "r"; "c" ], i 1) ]);
  calc "EXPAND(1, 1e9)" (call "EXPAND" [ i 1; f 1e9 ]);
  calc "MUNIT(1e9)" (call "MUNIT" [ f 1e9 ]);
  calc "REPT(\"ab\", max_int)" (call "REPT" [ lit (Text "ab") Ttext; i max_int ]);
  calc "TEXTJOIN(a comma x 32,000, TRUE, SEQUENCE(400000))" (call "TEXTJOIN" [ lit (Text (String.make 32_000 ',')) Ttext; lit (Bool true) Tbool; call "SEQUENCE" [ i 400_000 ] ]);
  calc "SUBSTITUTE(a x 32,000, a, b x 32,000)" (call "SUBSTITUTE" [ txt 32_000; lit (Text "a") Ttext; lit (Text (String.make 32_000 'b')) Ttext ]);
  calc "MAP(SEQUENCE(1000), LAMBDA(x, MAP(SEQUENCE(1000), LAMBDA(y, REPT(\"z\", 30000)))))"
    (call "MAP" [ call "SEQUENCE" [ i 1000 ]; Lambda ([ "x" ], call "MAP" [ call "SEQUENCE" [ i 1000 ]; Lambda ([ "y" ], call "REPT" [ lit (Text "z") Ttext; i 30_000 ]) ]) ]);
  calc "NETWORKDAYS(0, 1e7, SEQUENCE(1000000))" (call "NETWORKDAYS" [ i 0; f 1e7; call "SEQUENCE" [ i 1_000_000 ] ]);
  calc "XMATCH(SEQUENCE(2000, 1, -1, -1), SEQUENCE(400000))" (call "XMATCH" [ call "SEQUENCE" [ i 2000; i 1; i (-1); i (-1) ]; call "SEQUENCE" [ i 400_000 ] ]);
  calc "COUNTIF(SEQUENCE(400000), SEQUENCE(2000))" (call "COUNTIF" [ call "SEQUENCE" [ i 400_000 ]; call "SEQUENCE" [ i 2000 ] ]);
  calc "SORT(SEQUENCE(500000))" (call "SORT" [ call "SEQUENCE" [ i 500_000 ] ]);
  calc "REGEXEXTRACT(a x 32,000, (()()()...)* x 2,000 groups, 1)"
    (call "REGEXEXTRACT" [ txt 32_000; lit (Text ("(" ^ String.concat "" (List.init 2000 (fun _ -> "()")) ^ "a)*")) Ttext; i 1 ]);
  calc "REGEXREPLACE(x x 32,000, x(?:.*y)?, z)" (call "REGEXREPLACE" [ lit (Text (String.make 32_000 'x')) Ttext; lit (Text "x(?:.*y)?") Ttext; lit (Text "z") Ttext ]);
  Printf.printf "- limits: the steps given to an evaluation, up to 10,000,000\n%!";
  let sorted = call "ROWS" [ call "SORT" [ call "SEQUENCE" [ i 400_000 ] ] ] in
  let int n = Formula_hook.Value (Int n, Tint) in
  C.check (Formula_hook.eval env sorted = Error "#CALC!") "SORT of 400,000 cells: past the default steps";
  let t0 = Sys.time () in
  let got = Formula_hook.eval ~steps:Formula_hook.max_steps env sorted in
  C.check (got = int 400_000) "SORT of 400,000 cells: within 10,000,000 steps (got %s)" (show got);
  (* the whole budget spent: a loop of cheap turns, and the arrays held by a LET *)
  let spent x = Formula_hook.eval ~steps:Formula_hook.max_steps env x in
  C.check (spent (call "SUM" [ call "MAKEARRAY" [ i 1000; i 1000; Lambda ([ "r"; "c" ], call "SUM" [ call "SEQUENCE" [ Name "r" ] ]) ] ]) = Error "#CALC!") "10,000,000 steps spent: #CALC!";
  C.check (Sys.time () -. t0 < 30.) "10,000,000 steps within 30 s (%.1f s)" (Sys.time () -. t0);
  Printf.printf "- limits: an error inside AND's array is a value\n%!";
  let x = call "AND" [ call "ARRAYROW" [ Var 1; lit (Bool true) Tbool ] ] in
  bounded env "AND(ARRAYROW(a thing, TRUE))" x;
  (match Formula_hook.eval env x with
   | o -> C.check (o = Formula_hook.Error "#VALUE!") "AND(ARRAYROW(a thing, TRUE)) is #VALUE! (got %s)" (show o)
   | exception _ -> ())

(* ---- a LAMBDA's subexpression that depends on none of its parameters is computed once ---- *)

let shared () =
  Printf.printf "- LAMBDA: what depends on none of its parameters is computed once an evaluation\n%!";
  let src = Formula_cases.parse in
  let is what s want =
    let r, t, _ = measured env (src s) in
    C.check (r = Ok want) "%s: %s (got %s)" what (show want) (match r with Ok o -> show o | Error m -> m);
    C.check (t < 2.) "%s within 2 s (%.2f s)" what t
  in
  let int n = Formula_hook.Value (Int n, Tint) in
  let near what s want =
    let r, t, _ = measured env (src s) in
    C.check (match r with Ok (Formula_hook.Value (Float x, _)) -> Float.abs (x -. want) < 1e-6 | Ok (Value (Int n, _)) -> float_of_int n = want | _ -> false)
      "%s is %g (got %s)" what want (match r with Ok o -> show o | Error m -> m);
    C.check (t < 2.) "%s within 2 s (%.2f s)" what t
  in
  (* each row's share of the total, over 100,000 rows: they sum to 1 *)
  near "shares of a total, 100,000 rows" "LET(col,SEQUENCE(100000),SUM(MAP(col,LAMBDA(x,x/SUM(col)))))" 1.;
  near "shares of a total, by a named function" "LET(col,SEQUENCE(50000),f,LAMBDA(x,x/SUM(col)),SUM(MAP(col,f)))" 1.;
  near "shares of a filtered total, a LET in the LAMBDA" "LET(col,SEQUENCE(50000),SUM(MAP(col,LAMBDA(x,LET(big,FILTER(col,col>0),x/SUM(big))))))" 1.;
  near "a total beside a RAND" "LET(col,SEQUENCE(50000),SUM(MAP(col,LAMBDA(x,x/SUM(col)+0*RAND()))))" 1.;
  is "a REDUCE's" "LET(col,SEQUENCE(30000),REDUCE(0,col,LAMBDA(a,x,a+x-x+MAX(col)-MIN(col))))" (int (30_000 * 29_999));
  (* a group's values, as an Over gives them *)
  let cells = Array.init 50_000 (fun k -> Some (Value.Int (k + 1), Value.Tint)) in
  (match Formula_hook.eval_over env cells (src "LAMBDA(xs,SUM(MAP(xs,LAMBDA(x,x/SUM(xs)))))") with
   | Value (Float x, _) -> C.check (Float.abs (x -. 1.) < 1e-6) "over a group's values: %g" x
   | o -> C.fail "over a group's values: %s" (show o));
  (* two LAMBDAs, one in the other: the inner's constant computed once a turn of the outer *)
  is "one in the other" "SUM(MAP({1,2,3},LAMBDA(x,SUM(MAP({1,2},LAMBDA(y,y*SUM(SEQUENCE(x))))))))" (int 30);
  is "a parameter that hides a name" "LET(x,5,SUM(MAP({1,2,3},LAMBDA(x,x*2)))+x*2)" (int 22);
  is "a LET's name that hides one" "LET(t,100,SUM(MAP({1,2,3},LAMBDA(x,LET(t,x,t+0)+t*0))))" (int 6);
  (* only what is reached is evaluated, and an error is the same one *)
  is "a branch not taken" "SUM(MAP({1,2},LAMBDA(x,IF(x>0,x,1/0))))" (int 3);
  is "an error caught at each turn" "SUM(MAP(SEQUENCE(20000),LAMBDA(x,IFERROR(SUM(SEQUENCE(20000)/0),1))))" (int 20_000);
  is "an error" "SUM(MAP({1,2},LAMBDA(x,x+1/0)))" (Error "#DIV/0!");
  (* what a volatile function makes is made again at each turn, however it is called; what one made before is not *)
  let distinct what s want =
    match Formula_hook.eval env (src s) with
    | Values l -> C.check (List.length (List.sort_uniq compare l) = want) "%s: %d values (got %d)" what want (List.length (List.sort_uniq compare l))
    | o -> C.fail "%s: %s" what (show o)
  in
  distinct "RAND at each turn" "MAP(SEQUENCE(40),LAMBDA(x,RAND()))" 40;
  distinct "RAND in a sum" "MAP(SEQUENCE(40),LAMBDA(x,SUM(RAND(),1)))" 40;
  distinct "RAND behind a LAMBDA's name" "LET(f,LAMBDA(z,RAND()+z),MAP(SEQUENCE(40),LAMBDA(x,f(1))))" 40;
  distinct "RAND behind its own name" "LET(f,RAND,MAP(SEQUENCE(40),LAMBDA(x,f()+1)))" 40;
  distinct "RAND in a LET" "MAP(SEQUENCE(40),LAMBDA(x,LET(r,RAND(),r+1)))" 40;
  distinct "RAND in a LET, behind a name" "LET(f,LAMBDA(z,RAND()),MAP(SEQUENCE(40),LAMBDA(x,LET(r,f(1),g,r+1,g*2))))" 40;
  distinct "a function that holds a RAND" "MAP(SEQUENCE(40),LAMBDA(x,LET(f,LAMBDA(r,LAMBDA(y,y*r))(RAND()),f(2))))" 40;
  distinct "RAND before the MAP" "LET(r,RAND(),MAP(SEQUENCE(40),LAMBDA(x,r+1)))" 1

(* The value with what a LAMBDA keeps against the value with nothing kept (a closure born before the clock's start),
   on random formulas of nested LAMBDAs and LETs whose names hide one another *)
let kept_or_not () =
  let module V = Cepheus_formula.Fx_value in
  let module X = Cepheus_formula.Fx_eval in
  let rng = Rng.make 23 in
  let pick a = a.(Rng.int rng (Array.length a)) in
  let names = [| "x"; "y"; "z"; "X" |] in
  let i n = Expr.Lit (Int n, Tint) in
  let rec num d : Expr.t =
    if d = 0 then (match Rng.int rng 4 with 0 -> i (Rng.int rng 4) | _ -> Name (pick names))
    else
      match Rng.int rng 12 with
      | 0 | 1 | 2 -> Call (pick [| "+"; "-"; "*"; "/" |], [ num (d - 1); num (d - 1) ])
      | 3 | 4 -> Call ("LET", [ Name (pick names); num (d - 1); Name (pick names); num (d - 1); num (d - 1) ])
      | 5 | 6 | 7 -> Call ("SUM", [ Call ("MAP", [ arr (d - 1); Lambda ([ pick names ], num (d - 1)) ]) ])
      | 8 -> Call ("REDUCE", [ num (d - 1); arr (d - 1); Lambda ([ "x"; pick [| "y"; "z" |] ], num (d - 1)) ])
      | 9 -> Call ("IFERROR", [ num (d - 1); num (d - 1) ])
      | 10 -> Call ("", [ Lambda ([ "y"; "z" ], num (d - 1)); num (d - 1) ])
      | _ -> Call ("IF", [ Call (">", [ num (d - 1); i 1 ]); num (d - 1); num (d - 1) ])
  and arr d : Expr.t = if d = 0 || Rng.int rng 2 = 0 then Call ("SEQUENCE", [ i (1 + Rng.int rng 3) ]) else Call ("MAP", [ arr (d - 1); Lambda ([ pick names ], num (d - 1)) ]) in
  let run clock e =
    let c = V.start env X.eval in
    c.clock <- clock;
    let r = match X.eval c [] e with V.Val (v, _) -> Value.to_string v | V.Err m -> m | _ -> "another" | exception V.E m -> m | exception V.Calc -> "#CALC!" in
    r, c.steps
  in
  let bad = ref 0 and less = ref 0 and errors = ref 0 in
  for _ = 1 to 20_000 do
    let e : Expr.t = Call ("LET", [ Name "x"; i 2; Name "y"; i 3; Name "z"; i 5; num 6 ]) in
    let a, sa = run 0 e and b, sb = run (-1) e in
    if sa < sb then incr less;
    if a <> "" && a.[0] = '#' then incr errors;
    if a <> b && b <> "#CALC!" then begin
      incr bad;
      if !bad <= 3 then Printf.printf "  %s: %s kept, %s not\n" (Expr.text e) a b
    end
  done;
  C.check (!bad = 0) "20,000 random formulas: the same value kept or computed again (%d differ)" !bad;
  C.check (!less > 1000 && !errors < 15_000) "random formulas: %d cost less, %d are errors" !less !errors

(* ---- the work of every function is charged: its time bounded by its steps ---- *)

(* The budget bounds an evaluation's time only if each step is worth a bounded time. Each function runs here on a column
   of 5,000 cells and on texts of 32,000 bytes, alone, inside a MAP of 500 turns, and with every pair of the two; its
   processor time must stay within 3 us a step (3 s for the default budget) and 10 ms. A function that reads cells, sorts
   or folds a text without charging it fails, whatever the budget left. *)
let charged () =
  Printf.printf "- limits: every function's time is bounded by the steps it charges\n%!";
  let module V = Cepheus_formula.Fx_value in
  let module X = Cepheus_formula.Fx_eval in
  let open Expr in
  let lit v t = Lit (v, t) and call n a = Call (n, a) in
  let i n = lit (Int n) Tint in
  let tx s = lit (Text s) Ttext in
  let rep n s = String.concat "" (List.init n (fun _ -> s)) in
  (* the processor time and the steps of [x], a LAMBDA over a column, with [left] steps left of its budget *)
  let once left cells x =
    let from = Formula_hook.default_steps - left in
    let c = V.start env X.eval in
    c.steps <- from;
    c.clock <- -1;  (* nothing kept by a LAMBDA: each turn of a MAP does the work *)
    let n = Array.length cells in
    let col = V.Arr { rows = n; cols = 1; cells } in
    let t0 = Sys.time () in
    Sys.set_signal Sys.sigalrm (Sys.Signal_handle (fun _ -> raise Too_long));
    ignore (Unix.alarm 3);
    (match X.apply c (X.eval c [] x) [ col ] with _ -> () | exception (V.Calc | V.E _ | Too_long | Not_found | Invalid_argument _ | Failure _ | Stack_overflow) -> ());
    ignore (Unix.alarm 0);
    Sys.time () -. t0, min c.steps Formula_hook.default_steps - from
  in
  Printf.printf "- limits: aggregates in a MAP, a long text against an array, runs of marks\n%!";
  let quick what x =
    let r, t, b = measured env x in
    (match r with Ok _ -> () | Error m -> C.fail "%s raised %s" what m);
    C.check (t < 2.) "%s answers within 2 s (%.2f s)" what t;
    C.check (b < 1024e6) "%s allocates under 1 GB (%.0f MB)" what (b /. 1e6)
  in
  let seq k = call "SEQUENCE" [ i k ] in
  let let_s k body = call "LET" [ Name "s"; seq k; body ] in
  quick "FREQUENCY(s, s) of 450,000 cells" (let_s 450_000 (call "FREQUENCY" [ Name "s"; Name "s" ]));
  List.iter
    (fun f ->
      quick ("MAP of 100,000 turns of " ^ f ^ " of 400,000 cells")
        (let_s 400_000 (call "MAP" [ seq 100_000; Lambda ([ "x" ], call f (if f = "PERCENTILE" then [ Name "s"; lit (Float 0.5) Tfloat ] else [ Name "s" ])) ])))
    [ "MAX"; "SUM"; "AND"; "COUNT"; "MEDIAN"; "PERCENTILE"; "IRR" ];
  let shorts = call "MAP" [ seq 100_000; Lambda ([ "x" ], tx "\xC3\xA9a") ] in
  let e32 = rep 16_000 "\xC3\xA9" in
  quick "XLOOKUP of a text of 32,000 bytes in 100,000 short ones" (call "LET" [ Name "s"; shorts; call "XLOOKUP" [ tx e32; Name "s"; Name "s" ] ]);
  quick "COUNTIF of 100,000 short texts, <= a text of 32,000 bytes" (call "LET" [ Name "s"; shorts; call "COUNTIF" [ Name "s"; tx ("<=" ^ e32) ] ]);
  quick "100,000 short texts < a text of 32,000 bytes" (call "LET" [ Name "s"; shorts; call "SUM" [ call "<" [ Name "s"; tx e32 ] ] ]);
  quick "a and 16,000 marks < b" (call "<" [ tx ("a" ^ rep 16_000 "\xCC\x81"); tx "\xC3\xA9" ]);
  quick "marks whose classes go down < b" (call "<" [ tx ("a" ^ rep 8_000 "\xCC\x81" ^ rep 8_000 "\xCC\xA3"); tx "\xC3\xA9" ]);
  (* a scope of many names, a name read past them all *)
  let deep k body = call "LET" (List.concat (List.init k (fun j -> [ Name (Printf.sprintf "%s%d" (rep 200 "n") j); i j ])) @ [ body ]) in
  quick "a name read past 20,000 others, 300,000 times"
    (call "LET" [ Name "z"; i 1; deep 20_000 (call "MAP" [ seq 300_000; Lambda ([ "x" ], Name "z") ]) ]);
  let worst = ref ("", 0.) in
  let within ?(left = 120_000) what cells x =
    let bound s = 0.010 +. (3e-6 *. float_of_int s) in
    (* the best of three: a pause of the machine or of the collector is no work of the function's *)
    let rec go k = let t, s = once left cells x in if t <= bound s || t > 5. *. bound s || k = 1 then t, s else go (k - 1) in
    let t, s = go 3 in
    let r = t /. bound s in
    if r > snd !worst then worst := what, r;
    C.check (t <= bound s) "%s: %.0f ms for %d steps" what (t *. 1e3) s
  in
  let n = 5_000 in
  let num v = V.Val (Value.Int v, Value.Tint) and txt s = V.Val (Value.Text s, Value.Ttext) in
  let columns =
    [ "a column of numbers", Array.init n (fun k -> num (1 + (k * 7919 mod 1009)));
      "a column of texts", Array.init n (fun k -> txt (Printf.sprintf "\xC3\xA9cran %d" (k * 7919 mod 1009)));
      "a column of texts of 32,000 bytes", Array.make n (txt (rep 16_000 "\xC3\xA9")) ]
  in
  let long =
    [ "a x 32,000", rep 32_000 "a"; "1 x 32,000", rep 32_000 "1"; "\xC3\xA9 x 16,000", rep 16_000 "\xC3\xA9";
      "a and 16,000 marks", "a" ^ rep 16_000 "\xCC\x81"; "a and marks whose classes go down", "a" ^ rep 8_000 "\xCC\x81" ^ rep 8_000 "\xCC\xA3" ]
  in
  let xs = Name "xs" in
  let over body = Lambda ([ "xs" ], body) in
  let turns = 30_000 in  (* the steps left to a MAP: some turns are enough *)
  let map body = over (call "MAP" [ call "SEQUENCE" [ i 500 ]; Lambda ([ "turn" ], body) ]) in
  List.iter
    (fun (e : Formula_hook.entry) ->
      let top = if e.max_args > 6 then e.min_args + 2 else e.max_args in
      let arities = List.sort_uniq compare [ max 1 e.min_args; max 1 top ] in
      List.iter
        (fun a ->
          let args p q = List.init a (fun j -> if p j then q else i 2) in
          let name = Printf.sprintf "%s of %d" e.name a in
          for k = -1 to a - 1 do
            let at j = k = -1 || j = k in
            let where = if k = -1 then "everywhere" else Printf.sprintf "at %d" (k + 1) in
            List.iter
              (fun (cn, cells) ->
                within (Printf.sprintf "%s, %s %s" name cn where) cells (over (call e.name (args at xs)));
                within ~left:turns (Printf.sprintf "%s, %s %s, in a MAP" name cn where) cells (map (call e.name (args at xs))))
              columns;
            List.iter
              (fun (tn, t) ->
                within ~left:turns (Printf.sprintf "%s, %s %s, in a MAP" name tn where) [||] (map (call e.name (args at (tx t))));
                if k >= 0 && a <= 4 then
                  List.iter
                    (fun (cn, cells) ->
                      if cn = "a column of texts" || tn = "\xC3\xA9 x 16,000" then begin
                      within (Printf.sprintf "%s, %s %s and %s elsewhere" name tn where cn) cells
                        (over (call e.name (List.init a (fun j -> if j = k then tx t else xs))));
                      within (Printf.sprintf "%s, %s %s and %s elsewhere" name cn where tn) cells
                        (over (call e.name (List.init a (fun j -> if j = k then xs else tx t))))
                      end)
                    columns)
              long
          done;
          ())
        arities;
      if e.max_args >= 100 && e.name <> "LET" then
        within (Printf.sprintf "%s of 255 columns" e.name) (snd (List.hd columns)) (over (call e.name (List.init 255 (fun _ -> xs)))))
    (Formula_hook.catalog ());
  Printf.printf "  nearest its bound: %s, %.0f%%\n%!" (fst !worst) (100. *. snd !worst)

(* the text order: CLDR's conformance file (test/data/collation-cldr.txt, every 40th line of
   CollationTest_CLDR_NON_IGNORABLE_SHORT.txt; COLLATION_TEST names the whole file), each line after the one before it
   at the three levels, or equal there and after it by its code points in NFD (the identical level) *)
let collation () =
  print_endline "- formula: the text order, against CLDR's conformance file";
  let module X = Cepheus_formula.Fx_collate in
  let path = match Sys.getenv_opt "COLLATION_TEST" with Some p -> p | None -> "test/data/collation-cldr.txt" in
  let text line =
    let cps = List.map (fun h -> int_of_string ("0x" ^ h)) (String.split_on_char ' ' (String.trim line)) in
    if List.exists (fun c -> c >= 0xD800 && c <= 0xDFFF) cps then None
    else
      let b = Buffer.create 16 in
      List.iter (fun c -> Buffer.add_utf_8_uchar b (Uchar.of_int c)) cps;
      Some (Buffer.contents b)
  in
  let ic = open_in_bin path in
  let lines = ref [] in
  (try while true do let l = input_line ic in if l <> "" && l.[0] <> '#' then lines := l :: !lines done with End_of_file -> ());
  close_in ic;
  let texts = List.filter_map text (List.rev !lines) in
  let bad = ref 0 and n = ref 0 in
  let t = X.tables () in
  let ident s = Array.to_list (X.nfd t (X.code_points s)) in
  ignore
    (List.fold_left
       (fun prev s ->
         (match prev with
          | Some p ->
            incr n;
            let c = X.compare p s in
            if c > 0 || (c = 0 && compare (ident p) (ident s) > 0) then begin
              incr bad;
              if !bad <= 5 then Printf.printf "  out of order: %S then %S\n" p s
            end
          | None -> ());
         Some s)
       None texts);
  C.check (!n > 5000 && !bad = 0) "collation: %d pairs of CLDR's conformance file in order (%d not)" !n !bad;
  (* what plain beginnings decide, and the keys, against the full comparison *)
  let module V = Cepheus_formula.Fx_value in
  let ctx = V.start env Cepheus_formula.Fx_eval.eval in
  let rng = Rng.make 11 in
  let bits = [| "a"; "A"; "b"; "e"; "l"; "L"; "z"; "1"; "2"; " "; "-"; "_"; "'"; "."; "~"; "\xC2\xB7"; "\xCC\x81"; "\xCC\xA3"; "\xC3\xA9"; "\xC5\x93"; "\xC3\x9F"; "\n"; "\xFF"; "\xEF\xBB\xBF" |] in
  let word () = String.concat "" (List.init (Rng.int rng 6) (fun _ -> bits.(Rng.int rng (Array.length bits)))) in
  let wrong = ref 0 and decided = ref 0 in
  let sign x = Stdlib.compare x 0 in
  for _ = 1 to 200_000 do
    ctx.steps <- 0;
    let start = word () in
    let x = start ^ word () and y = start ^ word () in
    let want = sign (X.compare (V.fold x) (V.fold y)) in
    if X.quick x y <> 2 then incr decided;
    let got = sign (V.compare_text ctx x y) and keys = sign (Stdlib.compare (V.text_key ctx x) (V.text_key ctx y)) in
    if got <> want || keys <> want then begin
      incr wrong;
      if !wrong <= 5 then Printf.printf "  %S and %S: %d, by keys %d, not %d\n" x y got keys want
    end
  done;
  C.check (!wrong = 0 && !decided > 20_000) "collation: 200,000 random pairs compare and have keys as the full comparison (%d not, %d decided by their plain beginnings)" !wrong !decided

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
  shared ();
  kept_or_not ();
  hostile ();
  charged ();
  collation ();
  C.finish "formula"
