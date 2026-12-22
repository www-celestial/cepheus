(* Rules with expressions: Bind, Test, Optional and Errors in a rule's body (the formula library cepheus_formula,
   linked here). Named cases, then G17 with binds: after every group of random sequences (random rules with Binds and
   Tests over ints, money and texts, Optionals and Errors, defined, changed and removed; random additions and
   retractions), the view holds exactly the model of its asserted facts under its rules, computed naively from the
   rules' meaning by the checker (Check.expr_model), not by the engine's variants.

     exprules.exe [seeds]       (EXPR_SEED=n: seed n alone, its writes printed) *)

open Cepheus
module C = Check
module F = C.F

let section name = Printf.printf "- %s\n%!" name
let ok = function Ok x -> x | Error e -> failwith (message e)
let parse s = match Expr.of_text s with Ok e -> e | Error m -> failwith (Printf.sprintf "%s: %s" s m)

let declare_all db props = match declare db props with Ok ids -> Array.of_list ids | Error e -> failwith (message e)

let rule name vars where head = { name; vars; where; ranges = []; head }
let pat e p v : pattern = { e; p; v }

let refused_with sub = function
  | Error (Invalid m) -> C.check (C.contains m sub) "refused, saying %S: %s" sub m
  | Error e -> C.fail "refused with another error: %s" (message e)
  | Ok _ -> C.fail "accepted, where %S was expected" sub

let day_ms y m d = Zone.days_from_civil y m d * 86_400_000

let () =
  section "exprules: warranty = bought + 3 years";
  let db = fork empty in
  let ps = declare_all db [ prop "bought" Tdate; prop "warranty" Tdate ] in
  let bought = ps.(0) and warranty = ps.(1) in
  ignore (ok (define db [ rule "warranty of" 3 [ pat (Var 0) bought (Var 1); bind 2 (parse "(EDATE ?1 i36)") ] (Give (pat (Var 0) warranty (Var 2))) ]));
  let r = ok (write db [ Add (-1, bought, Date (day_ms 2026 1 15)) ]) in
  let x = thing r (-1) in
  C.check (values (view db) x warranty = [ Date (day_ms 2029 1 15) ]) "bought 2026-01-15: the warranty ends 2029-01-15";
  ignore (ok (write db [ Add (x, bought, Date (day_ms 2024 2 29)) ]));
  C.check (values (view db) x warranty = [ Date (day_ms 2027 2 28) ]) "bought 2024-02-29: 2027-02-28 (EDATE keeps the month's end)";
  ignore (ok (write db [ Retract (x, bought, Date (day_ms 2024 2 29)) ]));
  C.check (values (view db) x warranty = []) "bought retracted: no warranty";
  (* the rule reads back from its text as it was written *)
  let r = rule "w" 4 [ pat (Var 0) bought (Var 1); bind ~error:3 2 (parse "(EDATE ?1 i36)"); test (parse "(> ?2 ?1)") ] (Give (pat (Var 0) warranty (Var 2))) in
  C.check (Rules.of_text "w" (Rules.to_text r) = Ok r) "Bind, its error and Test: read back as written (%s)" (Rules.to_text r)

let () =
  section "exprules: division by zero goes to Errors, never refuses";
  let db = fork empty in
  let ps = declare_all db [ prop "a" Tint; prop "b" Tint; prop "q" Tfloat; prop ~many:true "err" Ttext ] in
  let a = ps.(0) and b = ps.(1) and q = ps.(2) and err = ps.(3) in
  ignore
    (ok (define db [ rule "quotient" 4 [ pat (Var 0) a (Var 1); pat (Var 0) b (Var 2); bind 3 (parse "(/ ?1 ?2)"); errors_into err ] (Give (pat (Var 0) q (Var 3))) ]));
  let r = write db [ Add (-1, a, Int 1); Add (-1, b, Int 0) ] in
  C.check (Result.is_ok r) "the group with b = 0 is accepted";
  let x = thing (ok r) (-1) in
  C.check (values (view db) x err = [ Text "#DIV/0!" ]) "[x err \"#DIV/0!\"] holds";
  C.check (values (view db) x q = []) "and x has no q";
  ignore (ok (write db [ Add (x, b, Int 2) ]));
  C.check (values (view db) x q = [ Float 0.5 ] && values (view db) x err = []) "b = 2: q = 0.5, the error gone";
  (* an Int into the Float head, a Float that is not integral into an Int head: #VALUE! *)
  let ps2 = declare_all db [ prop "qi" Tint; prop ~many:true "err2" Ttext ] in
  ignore (ok (define db [ rule "int quotient" 4 [ pat (Var 0) a (Var 1); pat (Var 0) b (Var 2); bind 3 (parse "(/ ?1 ?2)"); errors_into ps2.(1) ] (Give (pat (Var 0) ps2.(0) (Var 3))) ]));
  C.check (values (view db) x ps2.(1) = [ Text "#VALUE!" ]) "1 / 2 into an Int head: #VALUE!";
  ignore (ok (write db [ Add (x, a, Int 6) ]));
  C.check (values (view db) x ps2.(0) = [ Int 3 ] && values (view db) x ps2.(1) = []) "6 / 2 into an Int head: 3";
  (* an error variable: the row goes on with the code *)
  let ps3 = declare_all db [ prop ~many:true "seen" Ttext ] in
  ignore (ok (define db [ rule "seen error" 5 [ pat (Var 0) a (Var 1); pat (Var 0) b (Var 2); bind ~error:4 3 (parse "(/ ?1 ?2)") ] (Give (pat (Var 0) ps3.(0) (Var 4))) ]));
  ignore (ok (write db [ Add (x, b, Int 0) ]));
  C.check (values (view db) x ps3.(0) = [ Text "#DIV/0!" ]) "an error variable holds the code";
  ignore (ok (write db [ Add (x, b, Int 3) ]));
  C.check (values (view db) x ps3.(0) = []) "and is Blank without an error: no fact";
  (* both premises of an error retracted in one group: the error goes *)
  let y = thing (ok (write db [ Add (-1, a, Int 5); Add (-1, b, Int 0) ])) (-1) in
  C.check (values (view db) y err = [ Text "#DIV/0!" ]) "y: #DIV/0!";
  ignore (ok (write db [ Retract (y, a, Int 5); Retract (y, b, Int 0) ]));
  C.check (values (view db) y err = []) "y's a and b retracted together: no error";
  (* the same with an Optional (its absence a Not: the rules in strata) *)
  let ps4 = declare_all db [ prop "c" Tint; prop "q3" Tfloat; prop ~many:true "err3" Ttext ] in
  ignore
    (ok (define db [ rule "with c" 5 [ pat (Var 0) a (Var 1); pat (Var 0) b (Var 2); optional (pat (Var 0) ps4.(0) (Var 3)); bind 4 (parse "(/ ?1 ?2)"); errors_into ps4.(2) ] (Give (pat (Var 0) ps4.(1) (Var 4))) ]));
  let z = thing (ok (write db [ Add (-1, a, Int 5); Add (-1, b, Int 0) ])) (-1) in
  C.check (values (view db) z ps4.(2) = [ Text "#DIV/0!" ]) "z (with an Optional): #DIV/0!";
  ignore (ok (write db [ Retract (z, a, Int 5) ]));
  C.check (values (view db) z ps4.(2) = []) "z's a retracted: no error";
  ignore (ok (write db [ Add (z, a, Int 5) ]));
  ignore (ok (write db [ Retract (z, a, Int 5); Retract (z, b, Int 0) ]));
  C.check (values (view db) z ps4.(2) = []) "z's a and b retracted together: no error"

let () =
  section "exprules: an error propagates to the rule that reads it";
  let db = fork empty in
  let ps = declare_all db [ prop "a" Tint; prop "b" Tint; prop "q" Tfloat; prop ~many:true "err1" Ttext; prop "q2" Tfloat; prop ~many:true "err2" Ttext ] in
  let a = ps.(0) and b = ps.(1) and q = ps.(2) and err1 = ps.(3) and q2 = ps.(4) and err2 = ps.(5) in
  ignore
    (ok
       (define db
          [ rule "r1" 4 [ pat (Var 0) a (Var 1); pat (Var 0) b (Var 2); bind 3 (parse "(/ ?1 ?2)"); errors_into err1 ] (Give (pat (Var 0) q (Var 3)));
            rule "r2" 3 [ pat (Var 0) q (Var 1); bind 2 (parse "(* ?1 i2)"); errors_into err2 ] (Give (pat (Var 0) q2 (Var 2))) ]));
  let x = thing (ok (write db [ Add (-1, a, Int 1); Add (-1, b, Int 0) ])) (-1) in
  C.check (values (view db) x err2 = [ Text "#DIV/0!" ]) "r2 reads r1's error: [x err2 \"#DIV/0!\"]";
  ignore (ok (write db [ Add (x, b, Int 4) ]));
  C.check (values (view db) x q2 = [ Float 0.5 ] && values (view db) x err2 = []) "b = 4: q2 = 0.5, no error";
  (* two rules into one Errors property: refused *)
  refused_with "each rule has its own Errors property"
    (define db [ rule "r3" 3 [ pat (Var 0) q (Var 1); bind 2 (parse "(+ ?1 i1)"); errors_into err2 ] (Give (pat (Var 0) q2 (Var 2))) ])

let () =
  section "exprules: optional blank counts as 0";
  let db = fork empty in
  let ps = declare_all db [ prop "price" (Tmoney 2); prop "discount" (Tmoney 2); prop "net" (Tmoney 2) ] in
  let price = ps.(0) and discount = ps.(1) and net = ps.(2) in
  ignore (ok (define db [ rule "net of" 4 [ pat (Var 0) price (Var 1); optional (pat (Var 0) discount (Var 2)); bind 3 (parse "(- ?1 ?2)") ] (Give (pat (Var 0) net (Var 3))) ]));
  let x = thing (ok (write db [ Add (-1, price, Money 1000) ])) (-1) in
  C.check (values (view db) x net = [ Money 1000 ]) "no discount: net = price (10.00)";
  ignore (ok (write db [ Add (x, discount, Money 250) ]));
  C.check (values (view db) x net = [ Money 750 ]) "a discount of 2.50: net 7.50";
  ignore (ok (write db [ Retract (x, discount, Money 250) ]));
  C.check (values (view db) x net = [ Money 1000 ]) "the discount retracted: 10.00 again";
  ignore (ok (write db [ Add (x, discount, Money 1500) ]));
  C.check (values (view db) x net = [ Money (-500) ] && why (view db) x net (Money (-500)) <> None) "a discount of 15.00: net -5.00, and its proof";
  ignore (ok (write db [ Retract (x, discount, Money 1500) ]));
  (* the Optional's own value as the head: none when it is absent *)
  let ps2 = declare_all db [ prop "seen discount" (Tmoney 2) ] in
  ignore (ok (define db [ rule "discount seen" 3 [ pat (Var 0) price (Var 1); optional (pat (Var 0) discount (Var 2)) ] (Give (pat (Var 0) ps2.(0) (Var 2))) ]));
  C.check (values (view db) x ps2.(0) = []) "an absent Optional's Blank gives no fact";
  ignore (ok (write db [ Add (x, discount, Money 100) ]));
  C.check (values (view db) x ps2.(0) = [ Money 100 ]) "present, its value"

let () =
  section "exprules: an array into a many head gives each element; into a one-valued head, #VALUE!";
  let db = fork empty in
  let ps = declare_all db [ prop "n" Tint; prop ~many:true "seq" Tint; prop "one" Tint; prop ~many:true "err" Ttext ] in
  let n = ps.(0) and seq = ps.(1) and one = ps.(2) and err = ps.(3) in
  ignore
    (ok
       (define db
          [ rule "seq of" 3 [ pat (Var 0) n (Var 1); bind 2 (parse "(SEQUENCE ?1)") ] (Give (pat (Var 0) seq (Var 2)));
            rule "one of" 3 [ pat (Var 0) n (Var 1); bind 2 (parse "(SEQUENCE ?1)"); errors_into err ] (Give (pat (Var 0) one (Var 2))) ]));
  let r = ok (write db [ Add (-1, n, Int 3); Add (-2, n, Int 1) ]) in
  let x = thing r (-1) and y = thing r (-2) in
  C.check (List.sort compare (values (view db) x seq) = [ Int 1; Int 2; Int 3 ]) "SEQUENCE(3) into a many head: 1, 2, 3";
  C.check (values (view db) x one = [] && values (view db) x err = [ Text "#VALUE!" ]) "into a one-valued head: #VALUE!";
  C.check (values (view db) y one = [ Int 1 ] && values (view db) y err = []) "SEQUENCE(1), one element: 1";
  ignore (ok (write db [ Add (x, n, Int 2) ]));
  C.check (List.sort compare (values (view db) x seq) = [ Int 1; Int 2 ]) "n = 2: 1, 2"

let () =
  section "exprules: recursion through a function refused with its path";
  let db = fork empty in
  let ps = declare_all db [ prop "amount" Tint; prop "total" Tint ] in
  let amount = ps.(0) and total = ps.(1) in
  let r1 = rule "r1" 3 [ pat (Var 0) amount (Var 1); bind 2 (parse "(+ ?1 i1)") ] (Give (pat (Var 0) total (Var 2))) in
  let r2 = rule "r2" 2 [ pat (Var 0) total (Var 1) ] (Give (pat (Var 0) amount (Var 1))) in
  refused_with "cycle through a function: r1 \xe2\x86\x92 total \xe2\x86\x92 r2 \xe2\x86\x92 amount \xe2\x86\x92 r1" (define db [ r1; r2 ]);
  refused_with "cycle through a function: r3 \xe2\x86\x92 amount \xe2\x86\x92 r3"
    (define db [ rule "r3" 3 [ pat (Var 0) amount (Var 1); bind 2 (parse "(+ ?1 i1)") ] (Give (pat (Var 0) amount (Var 2))) ]);
  (* a Test alone, recursive: no new value, accepted *)
  ignore (ok (define db [ rule "r4" 2 [ pat (Var 0) total (Var 1); test (parse "(> ?1 i0)") ] (Give (pat (Var 0) total (Var 1))) ]))

let () =
  section "exprules: TODAY allowed, RAND refused";
  let db = fork empty in
  let ps = declare_all db [ prop "a" Tint; prop "day" Tdate; prop "r" Tfloat ] in
  ignore (ok (define db [ rule "today" 3 [ pat (Var 0) ps.(0) (Var 1); bind 2 (parse "(TODAY)") ] (Give (pat (Var 0) ps.(1) (Var 2))) ]));
  refused_with "RAND is volatile" (define db [ rule "rand" 3 [ pat (Var 0) ps.(0) (Var 1); bind 2 (parse "(RAND)") ] (Give (pat (Var 0) ps.(2) (Var 2))) ]);
  refused_with "NOW is volatile"
    (define db [ rule "now" 2 [ pat (Var 0) ps.(0) (Var 1); test (parse "(> (NOW) d0)") ] (Give (pat (Var 0) ps.(2) (Val (Float 1.)))) ]);
  (* in lower case, by name, through LET and LAMBDA: each a call of the same function *)
  List.iter
    (fun (what, text) ->
      refused_with "RAND is volatile" (define db [ rule ("rand-" ^ what) 3 [ pat (Var 0) ps.(0) (Var 1); bind 2 (parse text) ] (Give (pat (Var 0) ps.(2) (Var 2))) ]))
    [ "lower", "(rand)"; "let", "(LET f RAND (f))"; "map", "(INDEX (MAP (SEQUENCE i2) (LAMBDA (x) (RAND))) i1)"; "name", "((LAMBDA (g) (g)) RAND)" ];
  refused_with "NOW is volatile" (define db [ rule "now-lower" 3 [ pat (Var 0) ps.(0) (Var 1); bind 2 (parse "(now)") ] (Give (pat (Var 0) ps.(2) (Var 2))) ]);
  (* a name LET binds is not the function of that name *)
  ignore (ok (define db [ rule "rand-bound" 3 [ pat (Var 0) ps.(0) (Var 1); bind 2 (parse "(LET RAND d2 (* RAND d1))") ] (Give (pat (Var 0) ps.(2) (Var 2))) ]));
  refused_with "is not a function" (define db [ rule "nope" 3 [ pat (Var 0) ps.(0) (Var 1); bind 2 (parse "(NOSUCHFUNCTION ?1)") ] (Give (pat (Var 0) ps.(2) (Var 2))) ]);
  (* TODAY without a clock is #N/A: no fact *)
  let x = thing (ok (write db [ Add (-1, ps.(0), Int 1) ])) (-1) in
  C.check (values (view db) x ps.(1) = []) "TODAY without the clock: #N/A, no fact"

let () =
  section "exprules: Why shows the rule and the facts it read";
  let db = fork empty in
  let ps = declare_all db [ prop "a" Tint; prop "b" Tint; prop "q" Tfloat; prop ~many:true "err" Ttext ] in
  let a = ps.(0) and b = ps.(1) and q = ps.(2) and err = ps.(3) in
  ignore
    (ok (define db [ rule "quotient" 4 [ pat (Var 0) a (Var 1); pat (Var 0) b (Var 2); bind 3 (parse "(/ ?1 ?2)"); errors_into err ] (Give (pat (Var 0) q (Var 3))) ]));
  let r = ok (write db [ Add (-1, a, Int 3); Add (-1, b, Int 4); Add (-2, a, Int 1); Add (-2, b, Int 0) ]) in
  let x = thing r (-1) and y = thing r (-2) in
  (match why (view db) x q (Float 0.75) with
   | Some (By { rule = "quotient"; from = [ Given { e = e1; p = p1; v = Int 3 }; Given { e = e2; p = p2; v = Int 4 } ]; _ }) ->
     C.check (e1 = x && e2 = x && p1 = a && p2 = b) "Why q = 0.75: rule quotient, from a = 3 and b = 4"
   | _ -> C.fail "Why q = 0.75: the rule and its two facts");
  (match why (view db) y err (Text "#DIV/0!") with
   | Some (By { rule = "quotient"; from = [ Given _; Given { v = Int 0; _ } ]; _ }) -> C.check true "Why the error: rule quotient, from a and b = 0"
   | _ -> C.fail "Why the error: the rule and the facts it read");
  C.check (why (view db) x q (Float 0.5) = None) "Why a value the rule does not give: no proof"

let () =
  section "exprules: over: MEDIAN of the lines' amounts";
  let db = fork empty in
  let ps = declare_all db [ prop ~many:true "lines" Tlink; prop "amount" (Tmoney 2); prop "median" (Tmoney 2) ] in
  let lines = ps.(0) and amount = ps.(1) and median = ps.(2) in
  let f = parse "(LAMBDA (xs) (MEDIAN xs))" in
  ignore (ok (define db [ rule "median of lines" 3 [ pat (Var 0) lines (Var 1); pat (Var 1) amount (Var 2) ] (Give (over_head (Var 0) median ~var:2 f)) ]));
  let r =
    ok
      (write db
         [ Add (-2, amount, Money 1000); Add (-3, amount, Money 4000); Add (-4, amount, Money 2000);
           Add (-1, lines, Link (-2)); Add (-1, lines, Link (-3)); Add (-1, lines, Link (-4)) ])
  in
  let o = thing r (-1) and l3 = thing r (-4) and l1 = thing r (-2) in
  C.check (values (view db) o median = [ Money 2000 ]) "10.00, 40.00, 20.00: the median is 20.00";
  C.check (why (view db) o median (Money 2000) <> None) "and Why proves it";
  ignore (ok (write db [ Retract (o, lines, Link l3) ]));
  C.check (values (view db) o median = [ Money 2500 ]) "a line retracted: the median of 10.00 and 40.00 is 25.00";
  ignore (ok (write db [ Add (l1, amount, Money 5000) ]));
  C.check (values (view db) o median = [ Money 4500 ]) "a line's amount 50.00: the median moves to 45.00";
  (* the rule reads back from its text as it was written *)
  let rl = rule "m" 3 [ pat (Var 0) lines (Var 1); pat (Var 1) amount (Var 2) ] (Give (over_head (Var 0) median ~var:2 f)) in
  C.check (Rules.of_text "m" (Rules.to_text rl) = Ok rl) "Over: read back as written (%s)" (Rules.to_text rl);
  ignore (ok (write db [ Retract (o, lines, Link l1); Retract (o, lines, Link (thing r (-3))) ]));
  C.check (values (view db) o median = []) "no line: no median";
  refused_with "LAMBDA"
    (define db [ rule "not a lambda" 3 [ pat (Var 0) lines (Var 1); pat (Var 1) amount (Var 2) ] (Give (over_head (Var 0) median ~var:2 (parse "(SUM ?2)"))) ])

let () =
  section "exprules: over: a thing with no linked rows sums to 0";
  let db = fork empty in
  let ps = declare_all db [ prop "type" Ttext; prop ~many:true "lines" Tlink; prop "amount" (Tmoney 2); prop "total" (Tmoney 2) ] in
  let typ = ps.(0) and lines = ps.(1) and amount = ps.(2) and total = ps.(3) in
  ignore
    (ok
       (define db
          [ rule "total of" 3
              [ pat (Var 0) typ (Val (Text "order")); optional (pat (Var 0) lines (Var 1)); optional (pat (Var 1) amount (Var 2)) ]
              (Give (over_head (Var 0) total ~var:2 (parse "(LAMBDA (xs) (SUM xs))"))) ]));
  let o = thing (ok (write db [ Add (-1, typ, Text "order") ])) (-1) in
  C.check (values (view db) o total = [ Money 0 ]) "an order without lines: total 0.00";
  let l1 = thing (ok (write db [ Add (-1, amount, Money 1250); Add (o, lines, Link (-1)) ])) (-1) in
  C.check (values (view db) o total = [ Money 1250 ]) "a line of 12.50: total 12.50";
  let l2 = thing (ok (write db [ Add (o, lines, Link (-1)); Add (-1, typ, Text "line") ])) (-1) in
  C.check (values (view db) o total = [ Money 1250 ]) "a line without an amount counts as Blank: 12.50";
  ignore (ok (write db [ Add (l2, amount, Money 300) ]));
  C.check (values (view db) o total = [ Money 1550 ]) "its amount 3.00: 15.50";
  ignore (ok (write db [ Retract (o, lines, Link l1); Retract (o, lines, Link l2) ]));
  C.check (values (view db) o total = [ Money 0 ]) "both lines retracted: 0.00";
  ignore (ok (write db [ Retract (o, typ, Text "order") ]));
  C.check (values (view db) o total = []) "no longer an order: no total";
  (* the same chain in a rule without Over: a row each, Blank where a link or its amount is missing *)
  let seen = (declare_all db [ prop ~many:true "seen" (Tmoney 2) ]).(0) in
  ignore
    (ok
       (define db
          [ rule "seen of" 4
              [ pat (Var 0) typ (Val (Text "order")); optional (pat (Var 0) lines (Var 1)); optional (pat (Var 1) amount (Var 2)); bind 3 (parse "(+ ?2 i0)") ]
              (Give (pat (Var 0) seen (Var 3))) ]));
  ignore (ok (write db [ Add (o, typ, Text "order") ]));
  C.check (values (view db) o seen = [ Money 0 ]) "an order without lines: one row, Blank + 0";
  ignore (ok (write db [ Add (o, lines, Link l1); Add (o, lines, Link l2); Retract (l2, amount, Money 300) ]));
  C.check (values (view db) o seen = [ Money 0; Money 1250 ]) "a line of 12.50 and one without an amount: 12.50 and 0.00"

let () =
  section "exprules: over: an error inside goes to Errors";
  let db = fork empty in
  let ps =
    declare_all db
      [ prop ~many:true "lines" Tlink; prop "qty" Tint; prop "price" (Tmoney 2); prop "mean" (Tmoney 2); prop ~many:true "errs" Ttext;
        prop "unit" (Tmoney 2); prop ~many:true "unit errs" Ttext; prop "avg unit" (Tmoney 2); prop ~many:true "avg errs" Ttext ]
  in
  let lines = ps.(0) and qty = ps.(1) and price = ps.(2) and mean = ps.(3) and errs = ps.(4) in
  let unit = ps.(5) and unit_errs = ps.(6) and avg_unit = ps.(7) and avg_errs = ps.(8) in
  (* a Bind in an Over's row: price / qty, then their mean *)
  ignore
    (ok
       (define db
          [ rule "mean unit" 5 [ pat (Var 0) lines (Var 1); pat (Var 1) qty (Var 2); pat (Var 1) price (Var 3); bind 4 (parse "(/ ?3 ?2)"); errors_into errs ]
              (Give (over_head (Var 0) mean ~var:4 (parse "(LAMBDA (xs) (AVERAGE xs))"))) ]));
  let r = ok (write db [ Add (-2, qty, Int 2); Add (-2, price, Money 1000); Add (-3, qty, Int 4); Add (-3, price, Money 2000); Add (-1, lines, Link (-2)); Add (-1, lines, Link (-3)) ]) in
  let o = thing r (-1) and l2 = thing r (-3) in
  C.check (values (view db) o mean = [ Money 500 ]) "5.00 and 5.00: the mean is 5.00";
  ignore (ok (write db [ Add (l2, qty, Int 0) ]));
  C.check (values (view db) o mean = [] && values (view db) o errs = [ Text "#DIV/0!" ]) "a qty of 0: no mean, #DIV/0! in Errors";
  ignore (ok (write db [ Add (l2, qty, Int 1) ]));
  C.check (values (view db) o mean = [ Money 1250 ] && values (view db) o errs = []) "qty 1: the mean of 5.00 and 20.00 is 12.50, no error";
  (* an error read: a line's unit computed by a rule with Errors, the Over over it *)
  ignore
    (ok
       (define db
          [ rule "unit of" 4 [ pat (Var 0) qty (Var 1); pat (Var 0) price (Var 2); bind 3 (parse "(/ ?2 ?1)"); errors_into unit_errs ] (Give (pat (Var 0) unit (Var 3)));
            rule "avg unit of" 3 [ pat (Var 0) lines (Var 1); pat (Var 1) unit (Var 2); errors_into avg_errs ]
              (Give (over_head (Var 0) avg_unit ~var:2 (parse "(LAMBDA (xs) (AVERAGE xs))"))) ]));
  C.check (values (view db) o avg_unit = [ Money 1250 ]) "the units 5.00 and 20.00: 12.50";
  ignore (ok (write db [ Add (l2, qty, Int 0) ]));
  C.check (values (view db) o avg_unit = [] && values (view db) o avg_errs = [ Text "#DIV/0!" ]) "a line's unit an error: the Over has none, its Errors #DIV/0!";
  ignore (ok (write db [ Add (l2, qty, Int 4) ]));
  C.check (values (view db) o avg_unit = [ Money 500 ] && values (view db) o avg_errs = []) "the error gone: 5.00";
  (* an error of the function itself *)
  let ps2 = declare_all db [ prop "ratio" Tfloat; prop ~many:true "ratio errs" Ttext ] in
  ignore
    (ok
       (define db
          [ rule "ratio of" 3 [ pat (Var 0) lines (Var 1); pat (Var 1) qty (Var 2); errors_into ps2.(1) ]
              (Give (over_head (Var 0) ps2.(0) ~var:2 (parse "(LAMBDA (xs) (/ (SUM xs) (- (MAX xs) (MIN xs))))"))) ]));
  ignore (ok (write db [ Add (l2, qty, Int 2) ]));
  C.check (values (view db) o ps2.(0) = [] && values (view db) o ps2.(1) = [ Text "#DIV/0!" ]) "the function's own error goes to Errors";
  ignore (ok (write db [ Add (l2, qty, Int 6) ]));
  C.check (values (view db) o ps2.(0) = [ Float 2. ] && values (view db) o ps2.(1) = []) "(2 + 6) / (6 - 2) = 2"

let () =
  section "exprules: over: a rule reads an Over's Errors, its Optional's property high in the strata";
  let db = fork empty in
  let ps =
    declare_all db
      [ prop "flag" Ttext; prop "go" Ttext; prop "stop" Ttext; prop "qty" Tint; prop "price" (Tmoney 2); prop "unit" (Tmoney 2);
        prop ~many:true "unit errs" Ttext; prop ~many:true "lines" Tlink; prop "avg unit" (Tmoney 2); prop ~many:true "avg errs" Ttext;
        prop "alarm" Ttext ]
  in
  let flag = ps.(0) and go = ps.(1) and stop = ps.(2) and qty = ps.(3) and price = ps.(4) and unit = ps.(5) in
  let unit_errs = ps.(6) and lines = ps.(7) and avg_unit = ps.(8) and avg_errs = ps.(9) and alarm = ps.(10) in
  let y = Val (Text "y") in
  (* unit two Nots up: go (0), stop (1), unit (2); the Over's watcher of unit at 3; alarm reads the Over's Errors *)
  ignore
    (ok
       (define db
          [ rule "go of" 2 [ pat (Var 0) flag (Var 1) ] (Give (pat (Var 0) go y));
            rule "stop of" 3 [ pat (Var 0) qty (Var 1); pat (Var 0) (absent 0 go) (Var 2) ] (Give (pat (Var 0) stop y));
            rule "unit of" 5 [ pat (Var 0) qty (Var 1); pat (Var 0) price (Var 2); pat (Var 0) (absent 0 stop) (Var 4); bind 3 (parse "(/ ?2 ?1)"); errors_into unit_errs ]
              (Give (pat (Var 0) unit (Var 3)));
            rule "avg unit of" 3 [ pat (Var 0) lines (Var 1); optional (pat (Var 1) unit (Var 2)); errors_into avg_errs ]
              (Give (over_head (Var 0) avg_unit ~var:2 (parse "(LAMBDA (xs) (AVERAGE xs))")));
            rule "alarm of" 2 [ pat (Var 0) avg_errs (Var 1) ] (Give (pat (Var 0) alarm y)) ]));
  let r = ok (write db [ Add (-2, flag, Text "f"); Add (-2, qty, Int 2); Add (-2, price, Money 1000); Add (-1, lines, Link (-2)) ]) in
  let o = thing r (-1) and l = thing r (-2) in
  C.check (values (view db) o avg_unit = [ Money 500 ] && values (view db) o alarm = []) "a unit of 5.00: its average 5.00, no alarm";
  ignore (ok (write db [ Add (l, qty, Int 0) ]));
  C.check (values (view db) o avg_errs = [ Text "#DIV/0!" ] && values (view db) o alarm = [ Text "y" ]) "a qty of 0: #DIV/0! read by the Over, the alarm on";
  ignore (ok (write db [ Add (l, qty, Int 4) ]));
  C.check (values (view db) o avg_unit = [ Money 250 ] && values (view db) o alarm = []) "qty 4: 2.50, the alarm off"

(* ---- the clock and the locale (Formula_clock, Resolve.clock_ops: cepheus.Locale's operations) ---- *)

let utc y m d h = (Zone.days_from_civil y m d * 86_400_000) + (h * 3_600_000)

let locale db ?zl now =
  match Resolve.clock_ops ?locale:zl (view db) ~now with
  | Ok [] -> ()
  | Ok ops -> ignore (ok (write db ops))
  | Error m -> failwith m

(* ---- the steps a formula may take (Formula_clock.steps, Resolve.steps_ops: cepheus.FormulaSteps' operations) ---- *)

let () =
  section "exprules: steps: a database's own budget, for its rules and its questions";
  let db = fork empty in
  let ps = declare_all db [ prop "n" Tint; prop "sum" Tint; prop ~many:true "sum errs" Ttext; prop ~many:true "of" Tlink; prop "top" Tint; prop ~many:true "top errs" Ttext ] in
  let n = ps.(0) and sum = ps.(1) and errs = ps.(2) in
  let steps k = match Resolve.steps_ops (view db) k with Ok [] -> () | Ok ops -> ignore (ok (write db ops)) | Error m -> failwith m in
  let x0 = thing (ok (write db [ Add (-1, n, Int 1000) ])) (-1) in
  ignore (ok (define db [ rule "sum of" 3 [ pat (Var 0) n (Var 1); bind 2 (parse "(SUM (SEQUENCE ?1))"); errors_into errs ] (Give (pat (Var 0) sum (Var 2))) ]));
  let computed () = values (view db) x0 sum = [ Int 500_500 ] && values (view db) x0 errs = []
  and stopped () = values (view db) x0 sum = [] && values (view db) x0 errs = [ Text "#CALC!" ] in
  let rows items = ok (Cepheus.ask (view db) { Question.vars = 2; items; give = [| 0; 1 |]; sort = []; limit = 0; after = None }) in
  let asked () =
    List.length (rows [ Question.Ask.Pattern (pat (Var 0) n (Var 1)); Test (parse "(> (SUM (SEQUENCE ?1)) i0)") ])
  in
  C.check (Formula_clock.steps (view db) = 1_000_000 && computed ()) "by default 1,000,000 steps";
  steps 500;
  C.check (Formula_clock.steps (view db) = 500 && stopped ()) "500 steps: the rule's fact goes, #CALC! in its Errors";
  C.check (asked () = 0) "500 steps: a question's Test drops the row";
  locale db ~zl:("Europe/Paris", "fr") (utc 2027 3 27 15);
  C.check (Formula_clock.steps (view db) = 500 && stopped ()) "a Locale after it: the steps kept";
  steps 10_000_000;
  C.check (Formula_clock.steps (view db) = 10_000_000 && computed ()) "10,000,000 steps: the fact is back";
  C.check (asked () = 1) "10,000,000 steps: the question's row is back";
  C.check (Resolve.steps_ops (view db) 10_000_000 = Ok []) "the same number again: nothing to write";
  ignore (ok (write db [ Add (x0, n, Int 1_000_000) ]));
  C.check (values (view db) x0 sum = [ Int 500_000_500_000 ]) "a million cells, past the default steps";
  steps 1_000_000;
  C.check (stopped ()) "back at the default: #CALC!";
  List.iter (fun k -> C.check (Result.is_error (Resolve.steps_ops (view db) k)) "%d steps refused" k) [ 0; -1; 10_000_001; max_int ];
  let p = Option.get (property (view db) Schema.steps_name) in
  let at = List.hd (List.filter_map (function [| Value.Link e; _ |] -> Some e | _ -> None) (rows [ Question.Ask.Pattern (pat (Var 0) p (Var 1)) ])) in
  ignore (ok (write db [ Add (at, p, Int max_int) ]));
  C.check (Formula_clock.steps (view db) = 10_000_000) "a fact out of bounds, written by hand: the bound"

let () =
  section "exprules: clock: a fork's TODAY moves by a write";
  let db = fork empty in
  let ps = declare_all db [ prop "due" Tdate; prop "left" Tint; prop ~many:true "left errs" Ttext ] in
  let due = ps.(0) and left = ps.(1) and errs = ps.(2) in
  ignore (ok (define db [ rule "left of" 3 [ pat (Var 0) due (Var 1); bind 2 (parse "(DAYS ?1 (TODAY))"); errors_into errs ] (Give (pat (Var 0) left (Var 2))) ]));
  let x = thing (ok (write db [ Add (-1, due, Date (utc 2027 4 1 0)) ])) (-1) in
  C.check (values (view db) x left = [] && values (view db) x errs = [ Text "#N/A" ]) "no clock: TODAY is #N/A, in Errors";
  locale db ~zl:("UTC", "en") (utc 2027 3 27 15);
  let c = Formula_clock.read (view db) in
  C.check (c.today = Some (utc 2027 3 27 0) && c.zone = "UTC" && c.language = "en") "Locale: the clock's day, its zone and language";
  C.check (values (view db) x left = [ Int 5 ] && values (view db) x errs = []) "2027-03-27: 5 days left";
  let pt = Option.get (property (view db) Schema.today_name) in
  ignore (ok (write db [ Add (c.thing, pt, Date (utc 2027 3 30 0)) ]));
  C.check (values (view db) x left = [ Int 2 ]) "the clock's day written 2027-03-30: 2 days left";
  C.check (why (view db) x left (Int 2) <> None) "and Why proves it";
  locale db (utc 2027 3 31 9);
  C.check (values (view db) x left = [ Int 1 ]) "the clock set again on 2027-03-31: 1 day left";
  (* a rule without TODAY is no change of a new day: its variants carry no day *)
  let r = rule "w" 3 [ pat (Var 0) due (Var 1); bind 2 (parse "(+ ?1 i1)") ] (Give (pat (Var 0) left (Var 2))) in
  C.check (not (Rules.uses_today r)) "a rule without TODAY does not read the day";
  refused_with "UTC"
    (match Resolve.clock_ops ~locale:("Mars/Olympus", "en") (view db) ~now:0 with Ok _ -> Ok () | Error m -> Error (Invalid m));
  refused_with "\"en\" or \"fr\""
    (match Resolve.clock_ops ~locale:("UTC", "de") (view db) ~now:0 with Ok _ -> Ok () | Error m -> Error (Invalid m))

let () =
  section "exprules: clock: one TODAY a local day across the DST change (the tick, hour by hour)";
  let db = fork empty in
  let ps = declare_all db [ prop "due" Tdate; prop "left" Tint ] in
  ignore (ok (define db [ rule "left of" 3 [ pat (Var 0) ps.(0) (Var 1); bind 2 (parse "(DAYS ?1 (TODAY))") ] (Give (pat (Var 0) ps.(1) (Var 2))) ]));
  (* April 1st, Paris: 2027-03-31T22:00Z *)
  let x = thing (ok (write db [ Add (-1, ps.(0), Date (utc 2027 3 31 22)) ])) (-1) in
  locale db ~zl:("Europe/Paris", "en") (utc 2027 3 27 22);
  C.check (values (view db) x ps.(1) = [ Int 5 ]) "Paris, 2027-03-27 23:00: 5 days left";
  let groups = ref [] in
  for h = 1 to 26 do
    let now = utc 2027 3 27 22 + (h * 3_600_000) in
    match Resolve.clock_tick (view db) ~now with
    | [] -> ()
    | ops -> ignore (ok (write db ops)); groups := (now, values (view db) x ps.(1)) :: !groups
  done;
  C.check (List.rev !groups = [ utc 2027 3 27 23, [ Int 4 ]; utc 2027 3 28 22, [ Int 3 ] ])
    "two clock groups, at the local midnights 2027-03-27T23:00Z and 2027-03-28T22:00Z (a day of 23 hours), 4 then 3 days left";
  C.check ((Formula_clock.read (view db)).today = Some (utc 2027 3 28 22)) "the clock's day: 2027-03-29 in Paris"

let () =
  section "exprules: locale: TEXT in fr after Locale(db, \"Europe/Paris\", \"fr\")";
  let db = fork empty in
  let ps = declare_all db [ prop "on" Tdate; prop "shown" Ttext; prop "amount" (Tmoney 2); prop "said" Ttext ] in
  ignore
    (ok
       (define db
          [ rule "shown of" 3 [ pat (Var 0) ps.(0) (Var 1); bind 2 (parse {|(TEXT ?1 "dddd d mmmm")|}) ] (Give (pat (Var 0) ps.(1) (Var 2)));
            rule "said of" 3 [ pat (Var 0) ps.(2) (Var 1); bind 2 (parse {|(TEXT ?1 "#,##0.00")|}) ] (Give (pat (Var 0) ps.(3) (Var 2))) ]));
  (* noon in Paris, 2027-03-29 *)
  let x = thing (ok (write db [ Add (-1, ps.(0), Date (utc 2027 3 29 10)); Add (-1, ps.(2), Money 123450) ])) (-1) in
  C.check (values (view db) x ps.(1) = [ Text "Monday 29 March" ] && values (view db) x ps.(3) = [ Text "1,234.50" ]) "no locale: en";
  locale db ~zl:("Europe/Paris", "fr") (utc 2027 3 29 10);
  C.check (values (view db) x ps.(1) = [ Text "lundi 29 mars" ]) "fr: lundi 29 mars";
  C.check (values (view db) x ps.(3) = [ Text "1\xE2\x80\xAF234,50" ]) "fr: 1 234,50 (a narrow no-break space)";
  locale db ~zl:("Europe/Paris", "en") (utc 2027 3 29 10);
  C.check (values (view db) x ps.(1) = [ Text "Monday 29 March" ]) "back to en"

(* ---- G17 with binds ---- *)

(* the properties of a seed: inputs (asserted), outputs by level (a rule of level L reads the inputs and the outputs
   below L, so no rule set has a cycle), and an Errors property for each rule *)
type schema = {
  a : int; b : int; m : int; t : int; tags : int;
  outs : (int * int * Value.typ * bool) array;  (* property, level, type, many *)
  errs : int array;
  lines : int;  (* links between things, read by the Over rules *)
  overs : (int * Value.typ) array;  (* the Over rules' properties, one-valued, each one rule's at most *)
}

let max_rules = 8

let g17_schema db =
  let ps =
    declare_all db
      ([ prop "a" Tint; prop "b" Tint; prop "m" (Tmoney 2); prop "t" Ttext; prop ~many:true "tags" Ttext;
         prop ~many:true "di1" Tint; prop ~many:true "dm1" (Tmoney 2); prop ~many:true "dt1" Ttext; prop ~many:true "df1" Tfloat; prop "one" Tint;
         prop ~many:true "di2" Tint; prop ~many:true "dm2" (Tmoney 2); prop ~many:true "dt2" Ttext ]
       @ List.init max_rules (fun i -> prop ~many:true (Printf.sprintf "e%d" i) Ttext)
       @ [ prop ~many:true "lines" Tlink; prop "ovi" Tint; prop "ovm" (Tmoney 2); prop "ovf" Tfloat; prop "ovt" Ttext ])
  in
  let o = 13 + max_rules in
  let outs =
    [| ps.(5), 0, Value.Tint, true; ps.(6), 0, Tmoney 2, true; ps.(7), 0, Ttext, true; ps.(8), 0, Tfloat, true; ps.(9), 0, Tint, false;
       ps.(10), 1, Tint, true; ps.(11), 1, Tmoney 2, true; ps.(12), 1, Ttext, true |]
  in
  { a = ps.(0); b = ps.(1); m = ps.(2); t = ps.(3); tags = ps.(4); outs; errs = Array.sub ps 13 max_rules; lines = ps.(o);
    overs = [| ps.(o + 1), Tint; ps.(o + 2), Tmoney 2; ps.(o + 3), Tfloat; ps.(o + 4), Ttext |] }

(* expressions over a variable of a type: (template, its type); %s is the variable *)
let int_exprs =
  [| "(+ %s i1)", `I; "(* %s i2)", `I; "(/ i10 %s)", `F; "(IF (> %s i1) %s (NEG %s))", `I; "(MOD %s i3)", `I; "(SEQUENCE %s)", `I;
     "(TEXT %s \"0.0\")", `T; "(* %s m2:150)", `M; "(+ %s f0.25)", `F |]

let money_exprs = [| "(* %s f1.5)", `M; "(+ %s m2:100)", `M; "(ROUND %s i0)", `M; "(/ %s i0)", `M; "(TEXT %s \"0.00\")", `T |]
let text_exprs = [| "(LEN %s)", `I; "(UPPER %s)", `T; "(& %s \"!\")", `T; "(LEFT %s i2)", `T; "(VALUE %s)", `F |]
let tests = [| "(> %s i1)", `I; "(<> %s \"b\")", `T; "(ISNUMBER %s)", `A; "(< %s m2:200)", `M |]

(* a template with each %s replaced by the variable *)
let fill tpl x =
  let b = Buffer.create 32 and n = String.length tpl and i = ref 0 in
  while !i < n do
    if !i + 1 < n && tpl.[!i] = '%' && tpl.[!i + 1] = 's' then (Buffer.add_string b x; i := !i + 2) else (Buffer.add_char b tpl.[!i]; incr i)
  done;
  Buffer.contents b

let random_rule rng (s : schema) idx name =
  let pick a = a.(Rng.int rng (Array.length a)) in
  let hp, level, _, many = pick s.outs in
  (* the variables: ?0 the thing; inputs read into ?1, ?2...; each with its kind *)
  let vars = ref 1 and where = ref [] and avail = ref [] in
  let input p kind ~opt =
    let x = !vars in
    incr vars;
    let q = pat (Var 0) p (Var x) in
    where := !where @ [ (if opt then optional q else q) ];
    avail := (x, kind) :: !avail
  in
  let below = List.filter (fun (_, l, _, _) -> l < level) (Array.to_list s.outs) in
  let kind_of = function Value.Tint -> `I | Tmoney _ -> `M | Ttext -> `T | _ -> `F in
  (* the one-valued head reads one-valued inputs only: one answer a thing *)
  let inputs = [| s.a, `I; s.b, `I; s.m, `M; s.t, `T |] in
  let n_in = 1 + Rng.int rng 2 in
  for _ = 1 to n_in do
    if many && below <> [] && Rng.int rng 3 = 0 then (let p, _, ty, _ = List.nth below (Rng.int rng (List.length below)) in input p (kind_of ty) ~opt:false)
    else (let p, k = pick inputs in input p k ~opt:false)
  done;
  if many && Rng.int rng 3 = 0 then begin
    if below <> [] && Rng.int rng 2 = 0 then (let p, _, ty, _ = List.nth below (Rng.int rng (List.length below)) in input p (kind_of ty) ~opt:true)
    else if Rng.int rng 2 = 0 then input s.tags `T ~opt:true
    else (let p, k = pick inputs in input p k ~opt:true)
  end;
  (* Binds, 1 or 2: an expression of an available variable of its kind; the head takes the last *)
  let last = ref (fst (List.hd !avail)) in
  let n_b = 1 + Rng.int rng 2 in
  for _ = 1 to n_b do
    let x, k = List.nth !avail (Rng.int rng (List.length !avail)) in
    let pool = match k with `I | `F -> int_exprs | `M -> money_exprs | `T -> text_exprs in
    let tpl, k' = pick pool in
    let y = !vars in
    incr vars;
    where := !where @ [ bind y (parse (fill tpl (Printf.sprintf "?%d" x))) ];
    avail := (y, k') :: !avail;
    last := y
  done;
  if Rng.int rng 3 = 0 then begin
    let x, k = List.nth !avail (Rng.int rng (List.length !avail)) in
    let k = (k :> [ `A | `F | `I | `M | `T ]) in
    let fits = Array.to_list tests |> List.filter (fun (_, k') -> k' = `A || k' = k || (k = `F && k' = `I)) |> Array.of_list in
    if Array.length fits > 0 then where := !where @ [ test (parse (fill (fst (pick fits)) (Printf.sprintf "?%d" x))) ]
  end;
  if Rng.int rng 2 = 0 then where := !where @ [ errors_into s.errs.(idx) ];
  rule name !vars !where (Give (pat (Var 0) hp (Var !last)))

(* An Over rule giving [hp]: a thing's lines (a pattern, or an Optional after a pattern of ?0), a value of each line
   (an input or an output of level 0; an Optional, chained when the lines are), maybe a Bind of it and a Test, a
   function of the values, maybe Errors *)
let over_fns =
  [| "(LAMBDA (xs) (SUM xs))"; "(LAMBDA (xs) (MEDIAN xs))"; "(LAMBDA (xs) (MAX xs))"; "(LAMBDA (xs) (COUNT xs))"; "(LAMBDA (xs) (AVERAGE xs))";
     "(LAMBDA (xs) (COUNTA xs))"; "(LAMBDA (xs) (ROWS xs))"; "(LAMBDA (xs) (TEXTJOIN \",\" TRUE xs))"; "(LAMBDA (xs) (/ (SUM xs) (COUNT xs)))" |]

let random_over rng (s : schema) idx name hp =
  let pick a = a.(Rng.int rng (Array.length a)) in
  let where = ref [] and vars = ref 3 in
  let opt_lines = Rng.int rng 2 = 0 in
  if opt_lines then where := [ pat (Var 0) s.a (Var 3); optional (pat (Var 0) s.lines (Var 1)) ] else where := [ pat (Var 0) s.lines (Var 1) ];
  if opt_lines then vars := 4;
  let level0 = List.filter_map (fun (p, l, ty, _) -> if l = 0 then Some (p, ty) else None) (Array.to_list s.outs) in
  let kind_of = function Value.Tint -> `I | Tmoney _ -> `M | Ttext -> `T | _ -> `F in
  let vp, k =
    if Rng.int rng 3 = 0 then (let p, ty = List.nth level0 (Rng.int rng (List.length level0)) in p, kind_of ty)
    else pick [| s.a, `I; s.b, `I; s.m, `M; s.t, `T |]
  in
  let q = pat (Var 1) vp (Var 2) in
  where := !where @ [ (if opt_lines || Rng.int rng 3 = 0 then optional q else q) ];
  let last = ref 2 in
  if Rng.int rng 2 = 0 then begin
    let pool = match k with `I | `F -> int_exprs | `M -> money_exprs | `T -> text_exprs in
    let tpl, _ = pick pool in
    let y = !vars in
    incr vars;
    where := !where @ [ bind y (parse (fill tpl "?2")) ];
    last := y
  end;
  if Rng.int rng 4 = 0 then where := !where @ [ test (parse (fill (fst (pick tests)) "?2")) ];
  if Rng.int rng 2 = 0 then where := !where @ [ errors_into s.errs.(idx) ];
  rule name !vars !where (Give (over_head (Var 0) hp ~var:!last (parse (pick over_fns))))

let random_value rng (s : schema) p : Value.t =
  if p = s.a || p = s.b then Int (Rng.int rng 5 - 1)
  else if p = s.m then Money ((Rng.int rng 7 - 2) * 75)
  else Text [| ""; "a"; "b"; "12"; "x y"; "3.5" |].(Rng.int rng 6)

let debug = match Sys.getenv_opt "EXPR_SEED" with Some s -> int_of_string s | None -> 0

let g17 ?(over = false) ~seeds ~groups () =
  let failed = ref 0 in
  for seed = 1 to seeds do
    if debug = 0 || debug = seed then begin
    let rng = Rng.make (1000 + seed) in
    let db = fork empty in
    let s = g17_schema db in
    let typ p = match Schema.find (view db).schema p with Some d -> d.typ | None -> Value.Tint in
    let many p = match Schema.find (view db).schema p with Some d -> d.many | None -> false in
    (* one rule gives the one-valued output at most: two would give it two values *)
    let rules = Array.make max_rules None in
    let define_one i =
      let name = Printf.sprintf "r%d" i in
      (* an Over property no other rule gives *)
      let gives p (r : rule) = match r.head with Give h -> Rules.head_prop h.p = p | Never -> false in
      let free = List.filter (fun (p, _) -> not (Array.exists (function Some (r' : rule) -> r'.name <> name && gives p r' | None -> false) rules)) (Array.to_list s.overs) in
      let r =
        if over && free <> [] && Rng.int rng 2 = 0 then random_over rng s i name (fst (List.nth free (Rng.int rng (List.length free))))
        else random_rule rng s i name
      in
      let r =
        match r.head with
        | Give h when (not (many h.p)) && Array.exists (function Some (r' : rule) -> r'.name <> r.name && (match r'.head with Give h' -> h'.p = h.p | Never -> false) | None -> false) rules ->
          { r with head = Give { h with p = (let p, _, _, _ = s.outs.(0) in p) } }
        | _ -> r
      in
      if debug > 0 then Printf.printf "define %s\n%!" (Rules.to_text r);
      match define db [ r ] with
      | Ok _ -> rules.(i) <- Some r
      | Error e -> C.fail "seed %d: rule %s refused: %s (%s)" seed r.name (message e) (Rules.to_text r)
    in
    for i = 0 to 2 + Rng.int rng 3 do define_one i done;
    let things = Array.make 5 0 in
    let r = ok (write db (List.init 5 (fun i -> Add (-(i + 1), s.a, Int i)))) in
    Array.iteri (fun i _ -> things.(i) <- thing r (-(i + 1))) things;
    for g = 1 to groups do
      if Rng.int rng 8 = 0 then begin
        let i = Rng.int rng max_rules in
        if rules.(i) <> None && Rng.int rng 2 = 0 then begin
          if debug > 0 then Printf.printf "undefine r%d\n%!" i;
          ignore (ok (undefine db [ Printf.sprintf "r%d" i ]));
          rules.(i) <- None
        end
        else define_one i
      end
      else begin
        let ops =
          List.init (1 + Rng.int rng 4) (fun _ ->
              let x = things.(Rng.int rng 5) in
              let p = if over && Rng.int rng 3 = 0 then s.lines else [| s.a; s.b; s.m; s.t; s.tags |].(Rng.int rng 5) in
              let v = view db in
              match values v x p with
              | (y :: _) when Rng.int rng 3 = 0 -> Retract (x, p, y)
              | _ -> Add (x, p, if p = s.lines then Link things.(Rng.int rng 5) else random_value rng s p))
        in
        if debug > 0 then
          Printf.printf "group %d: %s\n%!" g
            (String.concat "; " (List.map (function Add (e, p, x) -> Printf.sprintf "+%d %d %s" e p (Value.to_string x) | Retract (e, p, x) -> Printf.sprintf "-%d %d %s" e p (Value.to_string x) | _ -> "?") ops));
        match write db ops with
        | Ok _ -> ()
        | Error e -> C.fail "seed %d group %d: refused: %s" seed g (message e)
      end;
      let v = view db in
      let got = C.user_facts v in
      let want = C.expr_model ~typ ~many (C.rules_of v) (C.asserted_facts v) in
      if not (F.equal got want) then begin
        incr failed;
        if !failed <= 3 then
          C.fail "seed %d group %d: G17, the view is the model: %s\n  rules: %s" seed g (C.show_diff got want)
            (String.concat " | " (List.map Rules.to_text (C.rules_of v)))
      end
      else incr C.checks
    done
    end
  done

let () =
  let seeds = if Array.length Sys.argv > 1 then int_of_string Sys.argv.(1) else 300 in
  section (Printf.sprintf "exprules: G17 with binds (%d seeds)" seeds);
  g17 ~seeds ~groups:20 ();
  section (Printf.sprintf "exprules: over: G17 with Over heads (%d seeds)" (seeds * 2 / 3));
  g17 ~over:true ~seeds:(seeds * 2 / 3) ~groups:20 ()

let () = C.finish "exprules"
