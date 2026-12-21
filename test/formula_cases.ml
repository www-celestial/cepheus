(* The formula library's cases: (category, expression, expected outcome).

   The published OpenFormula standard (ODF 1.3 Part 4, and 1.2 Part 2 before it) keeps no rows under its "Test Cases"
   headings; the cases here are the examples of Microsoft's function pages and values computed from each function's
   definition in OpenFormula's Semantics (by hand, or with a reference library, to full precision). Each group names
   its section.

   An expression is written as Excel writes it ("ROUND(2.675, 2)", "{1,2;3,4}" an array of two rows), read by the
   small reader below into the canonical expression (Cepheus.Expr), which is what rules and questions hold. *)

open Cepheus

type expect =
  | N of float  (** a number, to 1e-12 relative *)
  | Near of float * float  (** a number, to the given relative tolerance (an example given to 9 or 10 digits) *)
  | I of int  (** an Int, exactly *)
  | T of string
  | B of bool
  | E of string  (** an error code *)
  | A of expect list  (** an array's cells, row by row, blanks left out *)
  | Bl  (** blank *)
  | Dt of int * int * int  (** a Date, that day's midnight in UTC (the cases' zone) *)

(* ---- a reader of Excel's notation, into Expr ---- *)

exception Syntax of string

let parse src : Expr.t =
  let n = String.length src in
  let pos = ref 0 in
  let peek () = while !pos < n && src.[!pos] = ' ' do incr pos done; if !pos < n then Some src.[!pos] else None in
  let eat c = if peek () = Some c then incr pos else raise (Syntax (Printf.sprintf "%c expected at %d in %s" c !pos src)) in
  let starts s = let k = String.length s in !pos + k <= n && String.sub src !pos k = s in
  let is_id c = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '.' || c = '_' in
  let rec expr () = comparison ()
  and comparison () =
    let l = concat () in
    match peek () with
    | Some ('=' | '<' | '>') ->
      let op = if starts "<=" || starts ">=" || starts "<>" then (let o = String.sub src !pos 2 in pos := !pos + 2; o) else (let o = String.make 1 src.[!pos] in incr pos; o) in
      Expr.Call (op, [ l; concat () ])
    | _ -> l
  and concat () =
    let l = ref (additive ()) in
    while peek () = Some '&' do incr pos; l := Expr.Call ("&", [ !l; additive () ]) done;
    !l
  and additive () =
    let l = ref (term ()) in
    let rec go () = match peek () with Some ('+' | '-' as c) -> incr pos; l := Expr.Call (String.make 1 c, [ !l; term () ]); go () | _ -> () in
    go ();
    !l
  and term () =
    let l = ref (power ()) in
    let rec go () = match peek () with Some ('*' | '/' as c) -> incr pos; l := Expr.Call (String.make 1 c, [ !l; power () ]); go () | _ -> () in
    go ();
    !l
  and power () =
    let l = ref (percent ()) in
    while peek () = Some '^' do incr pos; l := Expr.Call ("^", [ !l; percent () ]) done;
    !l
  and percent () =
    let v = ref (unary ()) in
    while peek () = Some '%' do incr pos; v := Expr.Call ("%", [ !v ]) done;
    !v
  and unary () =
    match peek () with
    | Some '-' -> (
      incr pos;
      match unary () with
      | Expr.Lit (Int i, t) -> Expr.Lit (Int (-i), t)
      | Expr.Lit (Float f, t) -> Expr.Lit (Float (-.f), t)
      | e -> Expr.Call ("NEG", [ e ]))
    | Some '+' -> incr pos; unary ()
    | _ -> postfix (primary ())
  and postfix e = if peek () = Some '(' then (incr pos; let a = args () in postfix (Expr.Call ("", e :: a))) else e
  and args () =
    if peek () = Some ')' then (incr pos; [])
    else
      let rec go acc =
        let a = if peek () = Some ',' || peek () = Some ')' then Expr.Blank else expr () in
        match peek () with
        | Some ',' -> incr pos; go (a :: acc)
        | Some ')' -> incr pos; List.rev (a :: acc)
        | _ -> raise (Syntax ("',' or ')' expected in " ^ src))
      in
      go []
  and primary () =
    match peek () with
    | Some '(' -> incr pos; let e = expr () in eat ')'; e
    | Some '"' ->
      incr pos;
      let b = Buffer.create 16 in
      let rec go () =
        if !pos >= n then raise (Syntax "a text not closed")
        else if src.[!pos] = '"' then (if !pos + 1 < n && src.[!pos + 1] = '"' then (Buffer.add_char b '"'; pos := !pos + 2; go ()) else incr pos)
        else (Buffer.add_char b src.[!pos]; incr pos; go ())
      in
      go ();
      Expr.Lit (Text (Buffer.contents b), Ttext)
    | Some '{' ->
      incr pos;
      let rows = ref [] and row = ref [] in
      let rec go () =
        row := expr () :: !row;
        match peek () with
        | Some ',' -> incr pos; go ()
        | Some ';' -> incr pos; rows := List.rev !row :: !rows; row := []; go ()
        | Some '}' -> incr pos; rows := List.rev !row :: !rows
        | _ -> raise (Syntax ("array not closed in " ^ src))
      in
      go ();
      Expr.Call ("ARRAY", List.rev_map (fun r -> Expr.Call ("ARRAYROW", r)) !rows)
    | Some '#' ->
      let codes = [ "#N/A", Expr.Call ("NA", []); "#DIV/0!", Expr.Call ("/", [ Lit (Int 1, Tint); Lit (Int 0, Tint) ]); "#VALUE!", Expr.Call ("VALUE", [ Lit (Text "x", Ttext) ]); "#NUM!", Expr.Call ("SQRT", [ Lit (Int (-1), Tint) ]) ] in
      (match List.find_opt (fun (k, _) -> starts k) codes with Some (k, e) -> pos := !pos + String.length k; e | None -> raise (Syntax ("unknown error in " ^ src)))
    | Some c when c >= '0' && c <= '9' || c = '.' ->
      let st = !pos in
      while !pos < n && (match src.[!pos] with '0' .. '9' | '.' -> true | 'E' | 'e' -> true | '+' | '-' -> !pos > st && (src.[!pos - 1] = 'E' || src.[!pos - 1] = 'e') | _ -> false) do incr pos done;
      let s = String.sub src st (!pos - st) in
      (match int_of_string_opt s with
       | Some i when not (String.contains s '.' || String.contains s 'E' || String.contains s 'e') -> Expr.Lit (Int i, Tint)
       | _ -> Expr.Lit (Float (float_of_string s), Tfloat))
    | Some c when is_id c ->
      let st = !pos in
      while !pos < n && is_id src.[!pos] do incr pos done;
      let id = String.sub src st (!pos - st) in
      if peek () = Some '(' then (
        incr pos;
        let a = args () in
        let up = String.uppercase_ascii id in
        if up = "LAMBDA" then
          match List.rev a with
          | body :: ps -> Expr.Lambda (List.rev_map (function Expr.Name p -> p | _ -> raise (Syntax "LAMBDA's parameters are names")) ps, body)
          | [] -> raise (Syntax "LAMBDA without a body")
        else postfix (Expr.Call (up, a)))
      else (match String.uppercase_ascii id with "TRUE" -> Expr.Lit (Bool true, Tbool) | "FALSE" -> Expr.Lit (Bool false, Tbool) | _ -> Expr.Name id)
    | _ -> raise (Syntax (Printf.sprintf "unexpected at %d in %s" !pos src))
  in
  let e = expr () in
  if peek () <> None then raise (Syntax ("more after the expression in " ^ src));
  e

(* ---- the cases ---- *)

let pi = 4. *. atan 1.

let cases =
  [
    (* 6.15 Logical *)
    "logic", "AND(TRUE,TRUE)", B true;
    "logic", "AND(TRUE,FALSE)", B false;
    "logic", "AND(2+2=4,2+3=5)", B true;
    "logic", "AND({TRUE,\"x\",1})", B true;
    "logic", "OR(TRUE,FALSE)", B true;
    "logic", "OR(1+1=1,2+2=5)", B false;
    "logic", "XOR(3>0,2<9)", B false;
    "logic", "XOR(3>12,4>6)", B false;
    "logic", "XOR(TRUE,FALSE)", B true;
    "logic", "XOR(TRUE,TRUE,TRUE)", B true;
    "logic", "NOT(FALSE)", B true;
    "logic", "NOT(1+1=2)", B false;
    "logic", "TRUE()", B true;
    "logic", "FALSE()", B false;
    "logic", "IF(1>2,\"a\",\"b\")", T "b";
    "logic", "IF(FALSE,1)", B false;
    "logic", "IF(\"x\",1,2)", E "#VALUE!";
    "logic", "IFERROR(1/0,\"x\")", T "x";
    "logic", "IFERROR(5,\"x\")", I 5;
    "logic", "IFERROR({1,#N/A},0)", A [ I 1; I 0 ];
    "logic", "IFNA(NA(),\"x\")", T "x";
    "logic", "IFNA(1/0,\"x\")", E "#DIV/0!";
    "logic", "IFS(1>2,\"a\",2>1,\"b\")", T "b";
    "logic", "IFS(FALSE,1)", E "#N/A";
    "logic", "SWITCH(2,1,\"one\",2,\"two\",\"none\")", T "two";
    "logic", "SWITCH(3,1,\"a\",\"z\")", T "z";
    "logic", "SWITCH(9,1,\"a\")", E "#N/A";
    "logic", "LET(x,2,y,3,x*y)", I 6;
    "logic", "LET(f,LAMBDA(a,a*a),f(7))", I 49;
    (* 6.13 Information *)
    "info", "NA()", E "#N/A";
    "info", "COUNT(1,2,\"a\")", I 2;
    "info", "COUNT({1,\"a\",TRUE,3})", I 2;
    "info", "COUNT(\"1\",TRUE)", I 2;
    "info", "COUNT()", I 0;
    "info", "COUNTA(1,\"a\",TRUE)", I 3;
    "info", "COUNTA({1,\"\",2})", I 3;
    "info", "COUNTBLANK({1,\"\",2})", I 1;
    "info", "COUNTIF({\"apples\",\"oranges\",\"peaches\",\"apples\"},\"apples\")", I 2;
    "info", "COUNTIF({32,54,75,86},\">55\")", I 2;
    "info", "COUNTIF({32,54,75,86},\"<>75\")", I 3;
    "info", "COUNTIF({\"apples\",\"oranges\"},\"*es\")", I 2;
    "info", "COUNTIF({\"apples\",\"oranges\"},\"?????es\")", I 1;
    "info", "COUNTIF({1,2,3},{1,3})", A [ I 1; I 1 ];
    "info", "COUNTIFS({1,2,3,4},\">1\",{\"a\",\"b\",\"a\",\"b\"},\"b\")", I 2;
    "info", "COUNTIFS({1,2,3},\">1\",{1,2},\"b\")", E "#VALUE!";
    "info", "ERROR.TYPE(1/0)", I 2;
    "info", "ERROR.TYPE(NA())", I 7;
    "info", "ERROR.TYPE(SQRT(-1))", I 6;
    "info", "ERROR.TYPE(1)", E "#N/A";
    "info", "ISBLANK(1)", B false;
    "info", "ISBLANK({1,2})", A [ B false; B false ];
    "info", "ISERR(NA())", B false;
    "info", "ISERR(1/0)", B true;
    "info", "ISERROR(NA())", B true;
    "info", "ISERROR(1)", B false;
    "info", "ISNA(NA())", B true;
    "info", "ISNA(1/0)", B false;
    "info", "ISLOGICAL(TRUE)", B true;
    "info", "ISLOGICAL(1)", B false;
    "info", "ISNUMBER(1)", B true;
    "info", "ISNUMBER(\"1\")", B false;
    "info", "ISTEXT(\"a\")", B true;
    "info", "ISTEXT(1)", B false;
    "info", "ISNONTEXT(1)", B true;
    "info", "ISNONTEXT(\"a\")", B false;
    "info", "ISEVEN(2)", B true;
    "info", "ISEVEN(-1)", B false;
    "info", "ISEVEN(2.5)", B true;
    "info", "ISODD(3)", B true;
    "info", "ISODD(-1)", B true;
    "info", "ISODD(\"a\")", E "#VALUE!";
    "info", "TYPE(1)", I 1;
    "info", "TYPE(\"a\")", I 2;
    "info", "TYPE(TRUE)", I 4;
    "info", "TYPE(1/0)", I 16;
    "info", "TYPE({1,2})", I 64;
    "info", "N(7)", I 7;
    "info", "N(\"7\")", I 0;
    "info", "N(TRUE)", I 1;
    "info", "N(1/0)", E "#DIV/0!";
    "info", "VALUE(\"123\")", I 123;
    "info", "VALUE(\" 1.5 \")", N 1.5;
    "info", "VALUE(\"50%\")", N 0.5;
    "info", "VALUE(\"12:00\")", N 0.5;
    "info", "VALUE(\"1e3\")", N 1000.;
    "info", "VALUE(\"a\")", E "#VALUE!";
    "info", "NUMBERVALUE(\"2.500,27\",\",\",\".\")", N 2500.27;
    "info", "NUMBERVALUE(\"3.5%\")", N 0.035;
    "info", "NUMBERVALUE(\"1 234\")", N 1234.;
    "info", "ROWS({1,2;3,4;5,6})", I 3;
    "info", "COLUMNS({1,2;3,4;5,6})", I 2;
    "info", "ROWS(7)", I 1;
    "info", "LAMBDA(a,b,ISOMITTED(b))(1)", B true;
    "info", "LAMBDA(a,b,ISOMITTED(b))(1,2)", B false;
    (* 6.16 Mathematical *)
    "math", "ABS(-4)", I 4;
    "math", "ABS(2.5)", N 2.5;
    "math", "ACOS(-0.5)", N (2. *. pi /. 3.);
    "math", "ACOS(2)", E "#NUM!";
    "math", "ACOSH(1)", N 0.;
    "math", "ACOSH(10)", Near (2.993222846, 1e-8);
    "math", "ACOT(2)", Near (0.463647609, 1e-8);
    "math", "ACOTH(6)", Near (0.168236118, 1e-8);
    "math", "ACOTH(0.5)", E "#NUM!";
    "math", "ASIN(-0.5)", N (-.pi /. 6.);
    "math", "ASINH(-2.5)", Near (-1.647231146, 1e-8);
    "math", "ASINH(10)", Near (2.99822295, 1e-8);
    "math", "ATAN(1)", N (pi /. 4.);
    "math", "ATAN2(1,1)", N (pi /. 4.);
    "math", "ATAN2(-1,-1)", N (-3. *. pi /. 4.);
    "math", "ATAN2(0,0)", E "#DIV/0!";
    "math", "ATANH(-0.1)", Near (-0.100335348, 1e-8);
    "math", "ATANH(1)", E "#NUM!";
    "math", "BESSELI(1.5,1)", Near (0.981666428, 1e-8);
    "math", "BESSELI(2.5,0)", N 3.2898391440501262;
    "math", "BESSELJ(1.9,2)", N 0.32992572769238715;
    "math", "BESSELJ(30,1)", N (-0.11875106261662291);
    "math", "BESSELJ(1,10)", N 2.630615123687454e-10;
    "math", "BESSELJ(-2,1)", N (-0.5767248077568736);
    "math", "BESSELJ(1,-1)", E "#NUM!";
    "math", "BESSELK(1.5,1)", N 0.2773878004568438;
    "math", "BESSELK(0.1,3)", N 7990.0124304654355;
    "math", "BESSELY(2.5,1)", Near (0.145918138, 1e-8);
    "math", "BESSELY(10,0)", N 0.05567116728359934;
    "math", "BESSELY(0.5,4)", N (-499.2725608195124);
    "math", "BESSELY(-1,0)", E "#NUM!";
    "math", "COMBIN(8,2)", I 28;
    "math", "COMBIN(8.9,2.1)", I 28;
    "math", "COMBIN(2,3)", E "#NUM!";
    "math", "COMBINA(4,3)", I 20;
    "math", "COMBINA(10,3)", I 220;
    "math", "CONVERT(1,\"lbm\",\"kg\")", N 0.45359237;
    "math", "CONVERT(68,\"F\",\"C\")", N 20.;
    "math", "CONVERT(2.5,\"ft\",\"sec\")", E "#N/A";
    "math", "CONVERT(100,\"ft2\",\"m2\")", N 9.290304;
    "math", "CONVERT(1,\"km\",\"m\")", N 1000.;
    "math", "CONVERT(1,\"km2\",\"m2\")", N 1e6;
    "math", "CONVERT(1,\"Kibyte\",\"bit\")", N 8192.;
    "math", "CONVERT(1,\"gal\",\"l\")", N 3.785411784;
    "math", "CONVERT(0,\"C\",\"K\")", N 273.15;
    "math", "CONVERT(1,\"hr\",\"mn\")", N 60.;
    "math", "CONVERT(1,\"mi\",\"yd\")", N 1760.;
    "math", "COS(60*PI()/180)", N 0.5;
    "math", "COSH(4)", Near (27.30823284, 1e-8);
    "math", "COT(30)", Near (-0.156119952, 1e-8);
    "math", "COT(0)", E "#DIV/0!";
    "math", "COTH(2)", Near (1.037314721, 1e-8);
    "math", "CSC(15)", Near (1.537780562, 1e-8);
    "math", "CSCH(1.5)", Near (0.469642441, 1e-8);
    "math", "DEGREES(PI())", N 180.;
    "math", "DELTA(5,4)", I 0;
    "math", "DELTA(5,5)", I 1;
    "math", "DELTA(0)", I 1;
    "math", "ERF(1)", Near (0.842700793, 1e-8);
    "math", "ERF(0,1)", Near (0.842700793, 1e-8);
    "math", "ERF(1,0)", Near (-0.842700793, 1e-8);
    "math", "ERFC(1)", N 0.15729920705028513;
    "math", "EUROCONVERT(1,\"FRF\",\"DEM\")", N 0.3;
    "math", "EUROCONVERT(1,\"EUR\",\"FRF\")", N 6.56;
    "math", "EUROCONVERT(100,\"frf\",\"EUR\",TRUE)", N (100. /. 6.55957);
    "math", "EUROCONVERT(1,\"FRF\",\"XXX\")", E "#VALUE!";
    "math", "EVEN(1.5)", I 2;
    "math", "EVEN(3)", I 4;
    "math", "EVEN(2)", I 2;
    "math", "EVEN(-1)", I (-2);
    "math", "EVEN(0)", I 0;
    "math", "ODD(1.5)", I 3;
    "math", "ODD(2)", I 3;
    "math", "ODD(-1)", I (-1);
    "math", "ODD(-2)", I (-3);
    "math", "ODD(0)", I 1;
    "math", "EXP(1)", N (exp 1.);
    "math", "EXP(2)", Near (7.389056099, 1e-8);
    "math", "FACT(5)", I 120;
    "math", "FACT(1.9)", I 1;
    "math", "FACT(0)", I 1;
    "math", "FACT(-1)", E "#NUM!";
    "math", "FACT(171)", E "#NUM!";
    "math", "FACTDOUBLE(6)", I 48;
    "math", "FACTDOUBLE(7)", I 105;
    "math", "GAMMA(2.5)", Near (1.329340388, 1e-8);
    "math", "GAMMA(5)", N 24.;
    "math", "GAMMA(-3.75)", Near (0.267866129, 1e-8);
    "math", "GAMMA(0)", E "#NUM!";
    "math", "GAMMA(-2)", E "#NUM!";
    "math", "GAMMALN(4)", N (log 6.);
    "math", "GAMMALN(0)", E "#NUM!";
    "math", "GCD(5,2)", I 1;
    "math", "GCD(24,36)", I 12;
    "math", "GCD(5,0)", I 5;
    "math", "GCD({12,18},24)", I 6;
    "math", "GCD(-1,2)", E "#NUM!";
    "math", "LCM(5,2)", I 10;
    "math", "LCM(24,36)", I 72;
    "math", "GESTEP(5,4)", I 1;
    "math", "GESTEP(5,5)", I 1;
    "math", "GESTEP(-4,-5)", I 1;
    "math", "GESTEP(-1)", I 0;
    "math", "LN(86)", Near (4.454347296, 1e-8);
    "math", "LN(0)", E "#NUM!";
    "math", "LOG(10)", N 1.;
    "math", "LOG(8,2)", N 3.;
    "math", "LOG(8,1)", E "#DIV/0!";
    "math", "LOG10(86)", Near (1.934498451, 1e-8);
    "math", "LOG10(1E5)", N 5.;
    "math", "MOD(3,2)", I 1;
    "math", "MOD(-3,2)", I 1;
    "math", "MOD(3,-2)", I (-1);
    "math", "MOD(-3,-2)", I (-1);
    "math", "MOD(5.5,2)", N 1.5;
    "math", "MOD(1,0)", E "#DIV/0!";
    "math", "MULTINOMIAL(2,3,4)", I 1260;
    "math", "PI()", N pi;
    "math", "POWER(5,2)", I 25;
    "math", "POWER(98.6,3.2)", Near (2401077.222, 1e-8);
    "math", "POWER(4,5/4)", Near (5.656854249, 1e-8);
    "math", "PRODUCT(5,15,30)", I 2250;
    "math", "PRODUCT({2,\"a\",3})", I 6;
    "math", "QUOTIENT(5,2)", I 2;
    "math", "QUOTIENT(4.5,3.1)", I 1;
    "math", "QUOTIENT(-10,3)", I (-3);
    "math", "QUOTIENT(1,0)", E "#DIV/0!";
    "math", "RADIANS(270)", N (1.5 *. pi);
    "math", "AND(RAND()>=0,RAND()<1)", B true;
    "math", "RANDBETWEEN(3,3)", I 3;
    "math", "RANDBETWEEN(5,1)", E "#NUM!";
    "math", "SEC(45)", Near (1.903594407, 1e-8);
    "math", "SECH(45)", Near (5.72504e-20, 1e-5);
    "math", "SERIESSUM(PI()/4,0,2,{1,-0.5,0.041666667,-0.001388889})", Near (0.707103215, 1e-8);
    "math", "SIGN(10)", I 1;
    "math", "SIGN(4-4)", I 0;
    "math", "SIGN(-0.00001)", I (-1);
    "math", "SIN(PI()/2)", N 1.;
    "math", "SIN(30*PI()/180)", Near (0.5, 1e-15);
    "math", "SINH(1)", Near (1.175201194, 1e-8);
    "math", "SQRT(16)", N 4.;
    "math", "SQRT(-16)", E "#NUM!";
    "math", "SQRTPI(1)", Near (1.772453851, 1e-8);
    "math", "SQRTPI(2)", Near (2.506628275, 1e-8);
    "math", "SUBTOTAL(9,{120,10,150,23})", I 303;
    "math", "SUBTOTAL(1,{120,10,150,23})", N 75.75;
    "math", "SUBTOTAL(2,{120,\"a\",150})", I 2;
    "math", "SUBTOTAL(104,{120,10,150,23})", I 150;
    "math", "SUBTOTAL(10,{1,2,3,4})", N (5. /. 3.);
    "math", "SUBTOTAL(12,{1})", E "#VALUE!";
    "math", "SUM(3,2)", I 5;
    "math", "SUM(\"5\",15,TRUE)", I 21;
    "math", "SUM({1,\"a\",TRUE})", I 1;
    "math", "SUM({1,#N/A})", E "#N/A";
    "math", "SUM(0.1,0.2)", N 0.30000000000000004;
    "math", "SUMIF({100000,200000,300000,400000},\">160000\")", I 900000;
    "math", "SUMIF({100000,200000,300000,400000},\">160000\",{7000,14000,21000,28000})", I 63000;
    "math", "SUMIF({100000,200000,300000,400000},300000,{7000,14000,21000,28000})", I 21000;
    "math", "SUMIFS({5,4,15,3,22,12,10,33},{\"Apples\",\"Apples\",\"Artichokes\",\"Artichokes\",\"Bananas\",\"Bananas\",\"Carrots\",\"Carrots\"},\"=A*\",{\"Tom\",\"Sarah\",\"Tom\",\"Sarah\",\"Tom\",\"Sarah\",\"Tom\",\"Sarah\"},\"Tom\")", I 20;
    "math", "SUMIFS({5,4,15,3,22,12,10,33},{\"Apples\",\"Apples\",\"Artichokes\",\"Artichokes\",\"Bananas\",\"Bananas\",\"Carrots\",\"Carrots\"},\"<>Bananas\",{\"Tom\",\"Sarah\",\"Tom\",\"Sarah\",\"Tom\",\"Sarah\",\"Tom\",\"Sarah\"},\"Tom\")", I 30;
    "math", "SUMPRODUCT({3,4;8,6;1,9},{2,7;6,7;5,3})", I 156;
    "math", "SUMPRODUCT({1,2},{1,2,3})", E "#VALUE!";
    "math", "SUMSQ(3,4)", I 25;
    "math", "SUMX2MY2({2,3,9,1,8,7,5},{6,5,11,7,5,4,4})", N (-55.);
    "math", "SUMX2PY2({2,3,9,1,8,7,5},{6,5,11,7,5,4,4})", N 521.;
    "math", "SUMXMY2({2,3,9,1,8,7,5},{6,5,11,7,5,4,4})", N 79.;
    "math", "TAN(45*PI()/180)", Near (1., 1e-15);
    "math", "TAN(0.785)", Near (0.99920399, 1e-8);
    "math", "TANH(-2)", Near (-0.96402758, 1e-8);
    "math", "TANH(0.5)", Near (0.462117157, 1e-8);
    (* 6.17 Rounding *)
    "math", "CEILING(2.5,1)", N 3.;
    "math", "CEILING(2.5)", N 3.;
    "math", "CEILING(-2.5)", N (-2.);
    "math", "CEILING(-2.5,-2)", N (-2.);
    "math", "CEILING(-2.5,-2,1)", N (-4.);
    "math", "CEILING(-2.5,2)", N (-2.);
    "math", "CEILING(1.5,0.1)", N 1.5;
    "math", "CEILING(0.234,0.01)", N 0.24;
    "math", "CEILING(2.5,-2)", E "#NUM!";
    "math", "CEILING(0,3)", I 0;
    "math", "FLOOR(3.7,2)", N 2.;
    "math", "FLOOR(-2.5,-2)", N (-4.);
    "math", "FLOOR(-2.5,-2,1)", N (-2.);
    "math", "FLOOR(1.58,0.1)", N 1.5;
    "math", "FLOOR(0.234,0.01)", N 0.23;
    "math", "FLOOR(2.5,-2)", E "#NUM!";
    "math", "INT(8.9)", N 8.;
    "math", "INT(-8.9)", N (-9.);
    "math", "INT(7)", I 7;
    "math", "MROUND(10,3)", N 9.;
    "math", "MROUND(-10,-3)", N (-9.);
    "math", "MROUND(1.3,0.2)", N 1.4;
    "math", "MROUND(5,-2)", E "#NUM!";
    "math", "ROUND(2.15,1)", N 2.2;
    "math", "ROUND(2.149,1)", N 2.1;
    "math", "ROUND(-1.475,2)", N (-1.48);
    "math", "ROUND(21.5,-1)", N 20.;
    "math", "ROUND(626.3,-3)", N 1000.;
    "math", "ROUND(1.98,-1)", N 0.;
    "math", "ROUND(-50.55,-2)", N (-100.);
    "math", "ROUND(2.675,2)", N 2.68;
    "math", "ROUND(1234,-2)", I 1200;
    "math", "ROUND(1250,-2)", I 1300;
    "math", "ROUNDDOWN(3.2,0)", N 3.;
    "math", "ROUNDDOWN(76.9,0)", N 76.;
    "math", "ROUNDDOWN(3.14159,3)", N 3.141;
    "math", "ROUNDDOWN(-3.14159,1)", N (-3.1);
    "math", "ROUNDDOWN(31415.92654,-2)", N 31400.;
    "math", "ROUNDUP(3.2,0)", N 4.;
    "math", "ROUNDUP(76.9,0)", N 77.;
    "math", "ROUNDUP(3.14159,3)", N 3.142;
    "math", "ROUNDUP(-3.14159,1)", N (-3.2);
    "math", "ROUNDUP(31415.92654,-2)", N 31500.;
    "math", "TRUNC(8.9)", N 8.;
    "math", "TRUNC(-8.9)", N (-8.);
    "math", "TRUNC(0.45)", N 0.;
    "math", "TRUNC(3.14159,2)", N 3.14;
    (* 6.19 Number representation conversion *)
    "math", "ARABIC(\"LVII\")", I 57;
    "math", "ARABIC(\"mcmxii\")", I 1912;
    "math", "ARABIC(\"\")", I 0;
    "math", "ARABIC(\"XIZ\")", E "#VALUE!";
    "math", "BASE(7,2)", T "111";
    "math", "BASE(100,16)", T "64";
    "math", "BASE(15,2,10)", T "0000001111";
    "math", "BASE(45745,36)", T "ZAP";
    "math", "BASE(-1,2)", E "#NUM!";
    "math", "DECIMAL(\"FF\",16)", I 255;
    "math", "DECIMAL(111,2)", I 7;
    "math", "DECIMAL(\"zap\",36)", I 45745;
    "math", "DECIMAL(\"2\",2)", E "#NUM!";
    "math", "ROMAN(499,0)", T "CDXCIX";
    "math", "ROMAN(499,1)", T "LDVLIV";
    "math", "ROMAN(499,2)", T "XDIX";
    "math", "ROMAN(499,3)", T "VDIV";
    "math", "ROMAN(499,4)", T "ID";
    "math", "ROMAN(2013)", T "MMXIII";
    "math", "ROMAN(1999,TRUE)", T "MCMXCIX";
    "math", "ROMAN(4000)", E "#VALUE!";
    "math", "BIN2DEC(1100100)", I 100;
    "math", "BIN2DEC(1111111111)", I (-1);
    "math", "BIN2DEC(12)", E "#NUM!";
    "math", "BIN2HEX(11111011,4)", T "00FB";
    "math", "BIN2HEX(1110)", T "E";
    "math", "BIN2HEX(1111111111)", T "FFFFFFFFFF";
    "math", "BIN2OCT(1001,3)", T "011";
    "math", "BIN2OCT(1100100)", T "144";
    "math", "BIN2OCT(1111111111)", T "7777777777";
    "math", "DEC2BIN(9,4)", T "1001";
    "math", "DEC2BIN(-100)", T "1110011100";
    "math", "DEC2BIN(9,2)", E "#NUM!";
    "math", "DEC2BIN(512)", E "#NUM!";
    "math", "DEC2HEX(100,4)", T "0064";
    "math", "DEC2HEX(-54)", T "FFFFFFFFCA";
    "math", "DEC2HEX(28)", T "1C";
    "math", "DEC2OCT(58,3)", T "072";
    "math", "DEC2OCT(-100)", T "7777777634";
    "math", "HEX2BIN(\"F\",8)", T "00001111";
    "math", "HEX2BIN(\"B7\")", T "10110111";
    "math", "HEX2BIN(\"FFFFFFFFFF\")", T "1111111111";
    "math", "HEX2DEC(\"A5\")", I 165;
    "math", "HEX2DEC(\"FFFFFFFF5B\")", I (-165);
    "math", "HEX2DEC(\"3DA408B9\")", I 1034160313;
    "math", "HEX2OCT(\"F\",3)", T "017";
    "math", "HEX2OCT(\"3B4E\")", T "35516";
    "math", "HEX2OCT(\"FFFFFFFF00\")", T "7777777400";
    "math", "OCT2BIN(3,3)", T "011";
    "math", "OCT2BIN(7777777000)", T "1000000000";
    "math", "OCT2DEC(54)", I 44;
    "math", "OCT2DEC(7777777533)", I (-165);
    "math", "OCT2HEX(100,4)", T "0040";
    "math", "OCT2HEX(7777777533)", T "FFFFFFFF5B";
    (* 6.8 Bit operations *)
    "math", "BITAND(1,5)", I 1;
    "math", "BITAND(13,25)", I 9;
    "math", "BITAND(-1,5)", E "#NUM!";
    "math", "BITOR(23,10)", I 31;
    "math", "BITXOR(5,3)", I 6;
    "math", "BITLSHIFT(4,2)", I 16;
    "math", "BITLSHIFT(4,-2)", I 1;
    "math", "BITLSHIFT(1,48)", E "#NUM!";
    "math", "BITRSHIFT(13,2)", I 3;
    (* 6.10 Date and Time: a number given as a date counts days since 1970-01-01 (no serial numbers of 1900), so the
       examples give their dates by DATE *)
    "date", "DATE(2008,1,1)", Dt (2008, 1, 1);
    "date", "DATE(2008,14,2)", Dt (2009, 2, 2);
    "date", "DATE(2008,1,-15)", Dt (2007, 12, 16);
    "date", "DATE(108,1,2)", Dt (2008, 1, 2);
    "date", "DATE(10000,1,1)", E "#NUM!";
    "date", "DATEDIF(DATE(2001,1,1),DATE(2003,1,1),\"Y\")", I 2;
    "date", "DATEDIF(DATE(2001,6,1),DATE(2002,8,15),\"D\")", I 440;
    "date", "DATEDIF(DATE(2001,6,1),DATE(2002,8,15),\"YD\")", I 75;
    "date", "DATEDIF(DATE(2001,6,1),DATE(2002,8,15),\"MD\")", I 14;
    "date", "DATEDIF(DATE(2001,6,1),DATE(2002,8,15),\"M\")", I 14;
    "date", "DATEDIF(DATE(2001,6,1),DATE(2002,8,15),\"YM\")", I 2;
    "date", "DATEDIF(DATE(2003,1,1),DATE(2001,1,1),\"Y\")", E "#NUM!";
    "date", "DATEVALUE(\"2011-08-22\")", Dt (2011, 8, 22);
    "date", "DATEVALUE(\"2011-08-22 10:30\")", Dt (2011, 8, 22);
    "date", "DATEVALUE(\"x\")", E "#VALUE!";
    "date", "DAY(DATE(2011,4,15))", I 15;
    "date", "MONTH(DATE(2011,4,15))", I 4;
    "date", "YEAR(DATE(2011,4,15))", I 2011;
    "date", "DAYS(DATE(2021,3,15),DATE(2021,2,1))", I 42;
    "date", "DAYS(DATE(2021,2,1),DATE(2021,3,15))", I (-42);
    "date", "DAYS360(DATE(2011,1,30),DATE(2011,12,31))", I 330;
    "date", "DAYS360(DATE(2011,1,15),DATE(2011,3,31))", I 76;
    "date", "DAYS360(DATE(2011,2,28),DATE(2011,3,31))", I 30;
    "date", "DAYS360(DATE(2011,1,30),DATE(2011,12,31),TRUE)", I 330;
    "date", "DAYS360(DATE(2011,1,15),DATE(2011,3,31),TRUE)", I 75;
    "date", "EDATE(DATE(2011,1,15),1)", Dt (2011, 2, 15);
    "date", "EDATE(DATE(2011,1,31),1)", Dt (2011, 2, 28);
    "date", "EDATE(DATE(2011,1,15),-1)", Dt (2010, 12, 15);
    "date", "EOMONTH(DATE(2011,1,1),1)", Dt (2011, 2, 28);
    "date", "EOMONTH(DATE(2011,1,1),-3)", Dt (2010, 10, 31);
    "date", "EOMONTH(DATE(2012,1,15),1)", Dt (2012, 2, 29);
    "date", "HOUR(TIME(18,45,30))", I 18;
    "date", "MINUTE(TIME(18,45,30))", I 45;
    "date", "SECOND(TIME(18,45,30))", I 30;
    "date", "HOUR(0.75)", I 18;
    "date", "HOUR(\"2011-08-22 06:35\")", I 6;
    "date", "ISOWEEKNUM(DATE(2012,3,9))", I 10;
    "date", "ISOWEEKNUM(DATE(2021,1,1))", I 53;
    "date", "NETWORKDAYS(DATE(2012,10,1),DATE(2013,3,1))", I 110;
    "date", "NETWORKDAYS(DATE(2012,10,1),DATE(2013,3,1),DATE(2012,11,22))", I 109;
    "date", "NETWORKDAYS(DATE(2012,10,1),DATE(2013,3,1),{DATE(2012,11,22),DATE(2012,12,4),DATE(2013,1,21)})", I 107;
    "date", "NETWORKDAYS(DATE(2013,3,1),DATE(2012,10,1))", I (-110);
    "date", "NETWORKDAYS(DATE(2024,1,1),DATE(2024,1,7),,{0,0,0,0,0,1,1})", I 5;
    "date", "NOW()>DATE(2020,1,1)", B true;
    "date", "TIME(12,0,0)", N 0.5;
    "date", "TIME(16,48,10)", Near (0.700115741, 1e-9);
    "date", "TIME(27,0,0)", N 0.125;
    "date", "TIME(-1,0,0)", E "#NUM!";
    "date", "TIMEVALUE(\"06:35\")", N (23700. /. 86400.);
    "date", "TIMEVALUE(\"2011-08-22 06:35:00\")", N (23700. /. 86400.);
    "date", "TIMEVALUE(\"noon\")", E "#VALUE!";
    "date", "TODAY()", E "#N/A";
    "date", "WEEKDAY(DATE(2008,2,14))", I 5;
    "date", "WEEKDAY(DATE(2008,2,14),2)", I 4;
    "date", "WEEKDAY(DATE(2008,2,14),3)", I 3;
    "date", "WEEKDAY(DATE(2008,2,14),4)", E "#NUM!";
    "date", "WEEKNUM(DATE(2012,3,9))", I 10;
    "date", "WEEKNUM(DATE(2012,3,9),2)", I 11;
    "date", "WEEKNUM(DATE(2012,3,9),21)", I 10;
    "date", "WORKDAY(DATE(2008,10,1),151)", Dt (2009, 4, 30);
    "date", "WORKDAY(DATE(2008,10,1),151,{DATE(2008,11,26),DATE(2008,12,4),DATE(2009,1,21)})", Dt (2009, 5, 5);
    "date", "WORKDAY(DATE(2024,1,8),-1)", Dt (2024, 1, 5);
    "date", "YEARFRAC(DATE(2012,1,1),DATE(2012,7,30))", Near (0.580555556, 1e-9);
    "date", "YEARFRAC(DATE(2012,1,1),DATE(2012,7,30),1)", Near (0.576502732, 1e-9);
    "date", "YEARFRAC(DATE(2012,1,1),DATE(2012,7,30),3)", Near (0.578082192, 1e-9);
    "date", "YEARFRAC(DATE(2012,1,1),DATE(2012,7,30),2)", Near (0.586111111, 1e-9);
    "date", "YEARFRAC(DATE(2012,1,1),DATE(2012,7,30),5)", E "#NUM!";
    (* 6.20 Text, and Excel's CONCAT, TEXTJOIN, TEXTBEFORE, TEXTAFTER and TEXTSPLIT *)
    "text", "ASC(\"ＡＢＣ　１\")", T "ABC 1";
    "text", "JIS(\"AB 1\")", T "ＡＢ　１";
    "text", "CHAR(65)", T "A";
    "text", "CHAR(128)", T "€";
    "text", "CHAR(0)", E "#VALUE!";
    "text", "CODE(\"A\")", I 65;
    "text", "CODE(\"€\")", I 128;
    "text", "CODE(\"\")", E "#VALUE!";
    "text", "CLEAN(\"a\"&CHAR(9)&\"b\")", T "ab";
    "text", "CONCATENATE(\"Stream population for \",\"brook trout\",\" is \",32,\"/mile\")", T "Stream population for brook trout is 32/mile";
    "text", "CONCAT(\"a\",{\"b\",\"c\"},1)", T "abc1";
    "text", "DOLLAR(1234.567,2)", T "$1,234.57";
    "text", "DOLLAR(1234.567,-2)", T "$1,200";
    "text", "DOLLAR(-1234.567,-2)", T "($1,200)";
    "text", "DOLLAR(-0.123,4)", T "($0.1230)";
    "text", "DOLLAR(99.888)", T "$99.89";
    "text", "EXACT(\"word\",\"word\")", B true;
    "text", "EXACT(\"Word\",\"word\")", B false;
    "text", "FIND(\"M\",\"Miriam McGovern\")", I 1;
    "text", "FIND(\"m\",\"Miriam McGovern\")", I 6;
    "text", "FIND(\"M\",\"Miriam McGovern\",3)", I 8;
    "text", "FIND(\"z\",\"abc\")", E "#VALUE!";
    "text", "FIND(\"a\",\"Écran\")", I 4;
    "text", "FIXED(1234.567,1)", T "1,234.6";
    "text", "FIXED(1234.567,-1)", T "1,230";
    "text", "FIXED(-1234.567,-1,TRUE)", T "-1230";
    "text", "FIXED(44.332)", T "44.33";
    "text", "LEFT(\"Sale Price\",4)", T "Sale";
    "text", "LEFT(\"Sweden\")", T "S";
    "text", "LEFT(\"Écran\",2)", T "Éc";
    "text", "LEFT(\"abc\",-1)", E "#VALUE!";
    "text", "LEN(\"Phoenix, AZ\")", I 11;
    "text", "LEN(\"\")", I 0;
    "text", "LEN(\"     One   \")", I 11;
    "text", "LEN(\"Écran\")", I 5;
    "text", "LOWER(\"E. E. Cummings\")", T "e. e. cummings";
    "text", "LOWER(\"ÉCRAN\")", T "écran";
    "text", "UPPER(\"total\")", T "TOTAL";
    "text", "UPPER(\"écran\")", T "ÉCRAN";
    "text", "MID(\"Fluid Flow\",1,5)", T "Fluid";
    "text", "MID(\"Fluid Flow\",7,20)", T "Flow";
    "text", "MID(\"Fluid Flow\",20,5)", T "";
    "text", "MID(\"Écran\",2,3)", T "cra";
    "text", "MID(\"abc\",0,1)", E "#VALUE!";
    "text", "PROPER(\"this is a TITLE\")", T "This Is A Title";
    "text", "PROPER(\"2-way street\")", T "2-Way Street";
    "text", "PROPER(\"76BudGet\")", T "76Budget";
    "text", "REPLACE(\"abcdefghijk\",6,5,\"*\")", T "abcde*k";
    "text", "REPLACE(\"2009\",3,2,\"10\")", T "2010";
    "text", "REPLACE(\"123456\",1,3,\"@\")", T "@456";
    "text", "REPT(\"*-\",3)", T "*-*-*-";
    "text", "REPT(\"-\",-1)", E "#VALUE!";
    "text", "RIGHT(\"Sale Price\",5)", T "Price";
    "text", "RIGHT(\"Stock Number\")", T "r";
    "text", "ROT13(\"Hello, World\")", T "Uryyb, Jbeyq";
    "text", "SEARCH(\"e\",\"Statements\",6)", I 7;
    "text", "SEARCH(\"margin\",\"Profit Margin\")", I 8;
    "text", "SEARCH(\"p?o\",\"Profit\")", I 1;
    "text", "SEARCH(\"f*t\",\"Profit\")", I 4;
    "text", "SEARCH(\"~?\",\"a?b\")", I 2;
    "text", "SEARCH(\"x\",\"abc\")", E "#VALUE!";
    "text", "SUBSTITUTE(\"Sales Data\",\"Sales\",\"Cost\")", T "Cost Data";
    "text", "SUBSTITUTE(\"Quarter 1, 2008\",\"1\",\"2\",1)", T "Quarter 2, 2008";
    "text", "SUBSTITUTE(\"Quarter 1, 2011\",\"1\",\"2\",3)", T "Quarter 1, 2012";
    "text", "T(\"Rainfall\")", T "Rainfall";
    "text", "T(19)", T "";
    "text", "T(TRUE)", T "";
    "text", "TEXT(1234.567,\"$#,##0.00\")", T "$1,234.57";
    "text", "TEXT(0.285,\"0.0%\")", T "28.5%";
    "text", "TEXT(1234.5678,\"0.00\")", T "1234.57";
    "text", "TEXT(1234,\"0000000\")", T "0001234";
    "text", "TEXT(12200000,\"0.00E+00\")", T "1.22E+07";
    "text", "TEXT(1234567,\"#,##0,\")", T "1,235";
    "text", "TEXT(-5,\"0;(0)\")", T "(5)";
    "text", "TEXT(0,\"0;(0);\"\"zero\"\"\")", T "zero";
    "text", "TEXT(DATE(2012,3,14),\"dd/mm/yyyy\")", T "14/03/2012";
    "text", "TEXT(DATE(2012,3,14),\"dddd, mmmm d, yyyy\")", T "Wednesday, March 14, 2012";
    "text", "TEXT(DATE(2012,3,14),\"ddd mmm yy\")", T "Wed Mar 12";
    "text", "TEXT(TIME(13,29,0),\"h:mm AM/PM\")", T "1:29 PM";
    "text", "TEXT(TIME(13,29,5),\"hh:mm:ss\")", T "13:29:05";
    "text", "TEXT(\"abc\",\"\"\"<\"\"@\"\">\"\"\")", T "<abc>";
    "text", "TRIM(\" First Quarter   Earnings \")", T "First Quarter Earnings";
    "text", "UNICHAR(66)", T "B";
    "text", "UNICHAR(233)", T "é";
    "text", "UNICHAR(0)", E "#VALUE!";
    "text", "UNICODE(\"B\")", I 66;
    "text", "UNICODE(\"é\")", I 233;
    "text", "TEXTJOIN(\", \",TRUE,\"a\",\"\",\"b\")", T "a, b";
    "text", "TEXTJOIN(\"-\",FALSE,{\"a\",\"b\"},\"c\")", T "a-b-c";
    "text", "TEXTJOIN({\"-\",\"+\"},TRUE,\"1\",\"2\",\"3\")", T "1-2+3";
    "text", "TEXTBEFORE(\"Little red riding hood's red hood\",\"hood\")", T "Little red riding ";
    "text", "TEXTBEFORE(\"Little red riding hood's red hood\",\"red\",2)", T "Little red riding hood's ";
    "text", "TEXTBEFORE(\"Little red riding hood's red hood\",\"red\",-2)", T "Little ";
    "text", "TEXTBEFORE(\"Little red riding hood's red hood\",\"Red\")", E "#N/A";
    "text", "TEXTBEFORE(\"Little red riding hood's red hood\",\"Red\",,1)", T "Little ";
    "text", "TEXTBEFORE(\"abc\",\"x\",,,,\"none\")", T "none";
    "text", "TEXTAFTER(\"Little red riding hood's red hood\",\"hood\")", T "'s red hood";
    "text", "TEXTAFTER(\"Little red riding hood's red hood\",\"HOOD\",,1)", T "'s red hood";
    "text", "TEXTAFTER(\"Little red riding hood's red hood\",\"hood\",-1)", T "";
    "text", "TEXTAFTER(\"Little red riding hood's red hood\",\"basket\")", E "#N/A";
    "text", "TEXTAFTER(\"a-b_c\",{\"-\",\"_\"},2)", T "c";
    "text", "TEXTSPLIT(\"Dakota Lennon Sanchez\",\" \")", A [ T "Dakota"; T "Lennon"; T "Sanchez" ];
    "text", "TEXTSPLIT(\"1,2,3;4,5,6\",\",\",\";\")", A [ T "1"; T "2"; T "3"; T "4"; T "5"; T "6" ];
    "text", "TEXTSPLIT(\"a,b;c\",\",\",\";\")", E "#N/A";
    "text", "TEXTSPLIT(\"a,b;c\",\",\",\";\",FALSE,0,\"-\")", A [ T "a"; T "b"; T "c"; T "-" ];
    "text", "TEXTSPLIT(\"a,,b\",\",\",,TRUE)", A [ T "a"; T "b" ];
    (* Excel's REGEXTEST, REGEXEXTRACT and REGEXREPLACE, after Microsoft's examples; a pattern the engine refuses
       (lookaround, back-references, named groups) is #VALUE! *)
    "text", "REGEXTEST(\"alpine\",\"a\")", B true;
    "text", "REGEXTEST(\"alpine\",\"^a\")", B true;
    "text", "REGEXTEST(\"alpine\",\"[0-9]\")", B false;
    "text", "REGEXTEST(\"(378) 555-4195\",\"^\\(?([0-9]{3})\\)?[-. ]?([0-9]{3})[-. ]?([0-9]{4})$\")", B true;
    "text", "REGEXTEST(\"+1(878) 555-8622\",\"^\\(?([0-9]{3})\\)?[-. ]?([0-9]{3})[-. ]?([0-9]{4})$\")", B false;
    "text", "REGEXTEST(\"Hello\",\"hello\")", B false;
    "text", "REGEXTEST(\"Hello\",\"hello\",1)", B true;
    "text", "REGEXTEST(\"Hello\",\"hello\",2)", E "#VALUE!";
    "text", "REGEXTEST(\"abc\",\"(?=b)\")", E "#VALUE!";
    "text", "REGEXTEST(\"aa\",\"(a)\\1\")", E "#VALUE!";
    "text", "REGEXTEST(\"abc\",\"(?<n>a)\")", E "#VALUE!";
    "text", "REGEXTEST(\"abc\",\"[\")", E "#VALUE!";
    "text", "REGEXTEST(\"a1\",\"^\\w\\d$\")", B true;
    "text", "REGEXEXTRACT(\"DylanWilliams\",\"[A-Z][a-z]+\")", T "Dylan";
    "text", "REGEXEXTRACT(\"DylanWilliams\",\"[A-Z][a-z]+\",1)", A [ T "Dylan"; T "Williams" ];
    "text", "REGEXEXTRACT(\"DylanWilliams\",\"([A-Z][a-z]+)([A-Z][a-z]+)\",2)", A [ T "Dylan"; T "Williams" ];
    "text", "REGEXEXTRACT(\"Sonia Rees(378) 555-4195\",\"[0-9()]+ [0-9-]+\")", T "(378) 555-4195";
    "text", "REGEXEXTRACT(\"a1b22c333\",\"\\d+\",1)", A [ T "1"; T "22"; T "333" ];
    "text", "REGEXEXTRACT(\"a1b22\",\"[a-z](\\d+)?x?\",2)", A [ T "1" ];
    "text", "REGEXEXTRACT(\"abc\",\"\\d\")", E "#N/A";
    "text", "REGEXEXTRACT(\"abc\",\"a\",2)", E "#N/A";
    "text", "REGEXEXTRACT(\"abc\",\"a\",3)", E "#VALUE!";
    "text", "REGEXEXTRACT(\"Total: 42 EUR\",\"\\d+ (eur)\",0,1)", T "42 EUR";
    "text", "REGEXEXTRACT(\"aaa\",\"a+?\")", T "a";
    "text", "REGEXREPLACE(\"(378) 555-4195\",\"[0-9]+-\",\"***-\")", T "(378) ***-4195";
    "text", "REGEXREPLACE(\"SoniaBrown\",\"([A-Z][a-z]+)([A-Z][a-z]+)\",\"$2, $1\")", T "Brown, Sonia";
    "text", "REGEXREPLACE(\"a-b-c\",\"-\",\"+\")", T "a+b+c";
    "text", "REGEXREPLACE(\"a-b-c\",\"-\",\"+\",2)", T "a-b+c";
    "text", "REGEXREPLACE(\"a-b-c\",\"-\",\"+\",-1)", T "a-b+c";
    "text", "REGEXREPLACE(\"a-b-c\",\"-\",\"+\",-2)", T "a+b-c";
    "text", "REGEXREPLACE(\"a-b-c\",\"-\",\"+\",3)", T "a-b-c";
    "text", "REGEXREPLACE(\"abc\",\"x*\",\"-\")", T "-a-b-c-";
    "text", "REGEXREPLACE(\"baaac\",\"a*\",\"-\")", T "-b--c-";
    "text", "REGEXREPLACE(\"Price\",\"P\",\"$$\")", T "$rice";
    "text", "REGEXREPLACE(\"Price\",\"(P)\",\"[${1}$0]\")", T "[PP]rice";
    "text", "REGEXREPLACE(\"Price\",\"P\",\"$1\")", E "#VALUE!";
    "text", "REGEXREPLACE(\"abc\",\"(?=b)\",\"-\")", E "#VALUE!";
    "text", "REGEXREPLACE(\"ÉCRAN écran\",\"é\",\"e\",0,1)", T "eCRAN ecran";
  ]

(* the criteria of COUNTIF on one array, as Excel counts them *)
let criteria_cells = "{\"apple\",\"Apple pie\",\"banana\",\"a*b\",\"\",5,10,\"10\",TRUE,FALSE,-3,2.5,\"x~\",\"pear\"}"

let criteria =
  [
    "\"apple\"", 1; "\"APPLE\"", 1; "\"apple*\"", 2; "\"*an*\"", 1; "\"?ear\"", 1; "\"a~*b\"", 1; "\"x~~\"", 1;
    "\">5\"", 1; "\">=5\"", 2; "\"<0\"", 1; "\"<>5\"", 13; "10", 2; "\"10\"", 2; "TRUE", 1; "\"FALSE\"", 1; "\"\"", 1;
    "\"<>\"", 14; "\"=\"", 1; "\">b\"", 3; "\"<>apple\"", 13;
  ]
