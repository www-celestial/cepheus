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
    "info", "COUNTIF({\"\xC3\xA9cran\",\"e\xCC\x81cran\",\"ecran\"},\"=\xC3\x89CRAN\")", I 2;
    "info", "COUNTIF({\"\xC3\xA9cran\",\"e\xCC\x81cran\",\"ecran\",1},\"<>\xC3\xA9cran\")", I 2;
    "info", "COUNTIF({\"a*\",\"ab\"},\"a~*\")", I 1;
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
    "math", "EUROCONVERT(1.95583,\"BGN\",\"EUR\")", N 1.;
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
    "math", "LOG(1000)=3", B true;
    "math", "INT(LOG(1000))", N 3.;
    "math", "LOG(1E15)=15", B true;
    "math", "LOG(8,2)=3", B true;
    "math", "LOG(125,5)=3", B true;
    "math", "LOG(1/125,5)=-3", B true;
    "math", "\"x\"&ROUND(-0.4,0)", T "x0";
    "math", "\"x\"&(0*-1.5)", T "x0";
    "math", "\"x\"&ROUNDDOWN(-0.0001,0)", T "x0";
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
    "date", "DATE(9999,12,31)", Dt (9999, 12, 31);
    "date", "DATE(9999,13,1)", E "#NUM!";
    "date", "DATE(2024,120000,1)", E "#NUM!";
    "date", "DATE(2024,4E+18,1)", E "#NUM!";
    "date", "DATE(2024,1,4E+18)", E "#NUM!";
    "date", "EDATE(DATE(2024,1,31),1E+18)", E "#NUM!";
    "date", "EOMONTH(DATE(2024,1,1),200000)", E "#NUM!";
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
    "date", "DAYS360(DATE(2011,2,28),DATE(2011,2,28))", I 0;
    "date", "DAYS360(DATE(2012,2,29),DATE(2013,2,28))", I 360;
    "date", "DAYS360(DATE(2011,2,28),DATE(2012,2,29))", I 360;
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
    (* 6.18 Statistical: Microsoft's examples, the values computed with SciPy to full precision *)
    "stat", "AVERAGE(10,7,9,27,2)", N 11.;
    "stat", "AVERAGE({10,7,9,27,2},5)", N 10.;
    "stat", "AVERAGE({\"a\"})", E "#DIV/0!";
    "stat", "AVERAGE(\"a\",1)", E "#VALUE!";
    "stat", "AVERAGEA({10,7,9,TRUE,\"a\"})", N 5.4;
    "stat", "AVERAGEA(10,TRUE)", N 5.5;
    "stat", "AVERAGEIF({7000,14000,21000,28000},\"<23000\")", N 14000.;
    "stat", "AVERAGEIF({1,2,3,4},\">2\",{10,20,30,40})", N 35.;
    "stat", "AVERAGEIF({1,2},\">5\")", E "#DIV/0!";
    "stat", "AVERAGEIFS({75,94,86},{1,2,3},\">1\",{75,94,86},\"<90\")", N 86.;
    "stat", "MAXIFS({89,93,96,85,91,88},{1,2,2,3,1,1},1)", I 91;
    "stat", "MINIFS({89,93,96,85,91,88},{1,2,2,3,1,1},1)", I 88;
    "stat", "MAXIFS({1,2},{\"a\",\"b\"},\"c\")", I 0;
    "stat", "AVEDEV(4,5,6,7,5,4,3)", N 1.0204081632653061;
    "stat", "DEVSQ(4,5,8,7,11,4,3)", N 48.;
    "stat", "GEOMEAN(4,5,8,7,11,4,3)", N 5.476986969656962;
    "stat", "GEOMEAN(4,-1)", E "#NUM!";
    "stat", "HARMEAN(4,5,8,7,11,4,3)", N 5.028375962061728;
    "stat", "MEDIAN(1,2,3,4,5)", N 3.;
    "stat", "MEDIAN(1,2,3,4,5,6)", N 3.5;
    "stat", "MODE(5.6,4,4,3,2,4)", N 4.;
    "stat", "MODE(3,3,1,2,2)", N 2.;
    "stat", "MODE(1,2,3)", E "#N/A";
    "stat", "TRIMMEAN({4,5,6,7,2,3,4,5,1,2,3},0.2)", N 3.7777777777777777;
    "stat", "TRIMMEAN({1,2},1)", E "#NUM!";
    "stat", "STDEV({1345,1301,1368,1322,1310,1370,1318,1350,1303,1299})", N 27.463915719843495;
    "stat", "STDEVP({1345,1301,1368,1322,1310,1370,1318,1350,1303,1299})", N 26.054558142482477;
    "stat", "VAR({1345,1301,1368,1322,1310,1370,1318,1350,1303,1299})", N 754.2666666666667;
    "stat", "VARP({1345,1301,1368,1322,1310,1370,1318,1350,1303,1299})", N 678.84;
    "stat", "STDEVA({1,TRUE,\"a\"})", N 0.5773502691896258;
    "stat", "STDEVPA({1,TRUE,\"a\"})", N (sqrt (2. /. 9.));
    "stat", "VARA({1,TRUE,\"a\"})", N (1. /. 3.);
    "stat", "VARPA({1,TRUE,\"a\"})", N (2. /. 9.);
    "stat", "STDEV(5)", E "#DIV/0!";
    "stat", "KURT(3,4,5,2,3,4,5,6,4,7)", N (-0.15179963720841405);
    "stat", "SKEW(3,4,5,2,3,4,5,6,4,7)", N 0.3595430714067974;
    "stat", "SKEWP(3,4,5,2,3,4,5,6,4,7)", N 0.30319333935414394;
    "stat", "STANDARDIZE(42,40,1.5)", N (4. /. 3.);
    "stat", "MAX(10,7,9,27,2)", I 27;
    "stat", "MAX({1,\"a\",TRUE})", I 1;
    "stat", "MAX({\"a\"})", I 0;
    "stat", "MIN(10,7,9,27,2)", I 2;
    "stat", "MAXA({0.1,TRUE})", N 1.;
    "stat", "MINA({FALSE,0.2})", N 0.;
    "stat", "LARGE({3,5,3,5,4,4,2,4,6,7},3)", I 5;
    "stat", "LARGE({3,5,3,5,4},7)", E "#NUM!";
    "stat", "SMALL({3,4,5,2,3,4,6,4,7},4)", I 4;
    "stat", "SMALL({1,2,3},{1,3})", A [ I 1; I 3 ];
    "stat", "PERCENTILE({1,3,2,4},0.3)", N 1.9;
    "stat", "PERCENTILE({1,2},1.5)", E "#NUM!";
    "stat", "QUARTILE({1,2,4,7,8,9,10,12},1)", N 3.5;
    "stat", "QUARTILE({1,2,4,7,8,9,10,12},5)", E "#NUM!";
    "stat", "PERCENTRANK({13,12,11,8,4,3,2,1,1,1},2)", N 0.333;
    "stat", "PERCENTRANK({13,12,11,8,4,3,2,1,1,1},4)", N 0.555;
    "stat", "PERCENTRANK({13,12,11,8,4,3,2,1,1,1},8)", N 0.666;
    "stat", "PERCENTRANK({13,12,11,8,4,3,2,1,1,1},5)", N 0.583;
    "stat", "PERCENTRANK({1,2},5)", E "#N/A";
    "stat", "RANK(3.5,{7,3.5,3.5,1,2},1)", I 3;
    "stat", "RANK(7,{7,3.5,3.5,1,2})", I 1;
    "stat", "RANK(9,{1,2})", E "#N/A";
    "stat", "FREQUENCY({79,85,78,85,50,81,95,88,97},{70,79,89})", A [ I 1; I 2; I 4; I 2 ];
    "stat", "FREQUENCY({1,5,9},{8,2})", A [ I 1; I 1; I 1 ];
    "stat", "CORREL({3,2,4,5,6},{9,7,12,15,17})", N 0.9970544855015815;
    "stat", "PEARSON({3,2,4,5,6},{9,7,12,15,17})", N 0.9970544855015815;
    "stat", "COVAR({3,2,4,5,6},{9,7,12,15,17})", N 5.2;
    "stat", "CORREL({1,2},{1,2,3})", E "#N/A";
    "stat", "RSQ({2,3,9,1,8,7,5},{6,5,11,7,5,4,4})", N 0.05795019157088121;
    "stat", "SLOPE({2,3,9,1,8,7,5},{6,5,11,7,5,4,4})", N 0.3055555555555555;
    "stat", "INTERCEPT({2,3,9,1,8},{6,5,11,7,5})", Near (0.04838709677419217, 1e-11);
    "stat", "STEYX({2,3,9,1,8,7,5},{6,5,11,7,5,4,4})", N 3.305718950210041;
    "stat", "FORECAST(30,{6,7,9,15,21},{20,28,31,38,40})", N 10.607253086419755;
    "stat", "LINEST({1,9,5,7},{0,4,2,3})", A [ N 2.; N 1. ];
    "stat", "LINEST({1,9,5,7},{0,4,2,3},FALSE)", A [ N (67. /. 29.); N 0. ];
    "stat", "INDEX(LINEST({1,9,5,7},{0,4,2,3},TRUE,TRUE),3,1)", N 1.;
    "stat", "INDEX(LINEST({1;2;4;8},{1,1;2,3;3,2;4,5}),1,3)", Near (-2., 1e-9);
    "stat", "TREND({1,9,5,7},{0,4,2,3},{5,6})", A [ N 11.; N 13. ];
    "stat", "LOGEST({33100,47300,69000,102000,150000,220000},{11,12,13,14,15,16})", A [ Near (1.4632756281161756, 1e-12); Near (495.3047701587278, 1e-9) ];
    "stat", "GROWTH({33100,47300,69000,102000,150000,220000},{11,12,13,14,15,16},{17,18})", A [ Near (320196.71836347267, 1e-9); Near (468536.054184048, 1e-9) ];
    "stat", "LEGACY.CHITEST({58,35;11,25;10,23},{45.35,47.65;17.56,18.44;16.09,16.91})", Near (0.0003081920170083095, 1e-9);
    "stat", "FTEST({6,7,9,15,21},{20,28,31,38,40})", Near (0.6483178467861745, 1e-10);
    "stat", "TTEST({3,4,5,8,9,1,2,4,5},{6,19,3,2,14,4,5,17,1},2,1)", Near (0.19601578492528204, 1e-10);
    "stat", "TTEST({3,4,5,8,9,1,2,4,5},{6,19,3,2,14,4,5,17,1},2,2)", Near (0.19199588676039622, 1e-10);
    "stat", "TTEST({3,4,5,8,9,1,2,4,5},{6,19,3,2,14,4,5,17,1},2,3)", Near (0.20229392336867796, 1e-10);
    "stat", "TTEST({3,4,5,8,9,1,2,4,5},{6,19,3,2,14,4,5,17,1},1,1)", Near (0.09800789246264102, 1e-10);
    "stat", "TTEST({1,2},{3,4},3,1)", E "#NUM!";
    "stat", "ZTEST({3,6,7,8,6,5,4,2,1,9},4)", Near (0.09057419685136381, 1e-10);
    "stat", "ZTEST({3,6,7,8,6,5,4,2,1,9},6)", Near (0.8630433891295299, 1e-10);
    "stat", "PROB({0,1,2,3},{0.2,0.3,0.1,0.4},2)", N 0.1;
    "stat", "PROB({0,1,2,3},{0.2,0.3,0.1,0.4},1,3)", N 0.8;
    "stat", "PROB({0,1},{0.2,0.3},1)", E "#NUM!";
    "stat", "NORMDIST(42,40,1.5,TRUE)", Near (0.9087887802741321, 1e-12);
    "stat", "NORMDIST(42,40,1.5,FALSE)", Near (0.10934004978399577, 1e-12);
    "stat", "NORMDIST(42,40,0)", E "#NUM!";
    "stat", "NORMINV(0.908789,40,1.5)", Near (42.00000200956616, 1e-12);
    "stat", "LEGACY.NORMSDIST(1.333333)", Near (0.9087887256040952, 1e-12);
    "stat", "LEGACY.NORMSINV(0.908789)", Near (1.3333346730441076, 1e-12);
    "stat", "LEGACY.NORMSINV(1E-10)", Near (-6.361340902404056, 1e-12);
    "stat", "LEGACY.NORMSINV(1)", E "#NUM!";
    "stat", "GAUSS(2)", Near (0.4772498680518208, 1e-12);
    "stat", "PHI(0.75)", Near (0.30113743215480443, 1e-12);
    "stat", "LOGNORMDIST(4,3.5,1.2)", Near (0.03908355570680047, 1e-11);
    "stat", "LOGNORMDIST(4,3.5,1.2,FALSE)", Near (0.01761759668181923, 1e-11);
    "stat", "LOGNORMDIST(0)", N 0.;
    "stat", "LOGINV(0.039084,3.5,1.2)", Near (4.000025218680635, 1e-11);
    "stat", "CONFIDENCE(0.05,2.5,50)", Near (0.6929519121748389, 1e-12);
    "stat", "FISHER(0.75)", N 0.9729550745276566;
    "stat", "FISHER(1)", E "#NUM!";
    "stat", "FISHERINV(0.972955)", N 0.7499999673941484;
    "stat", "EXPONDIST(0.2,10,TRUE)", N 0.8646647167633873;
    "stat", "EXPONDIST(0.2,10,FALSE)", N 1.353352832366127;
    "stat", "WEIBULL(105,20,100,TRUE)", Near (0.9295813900692769, 1e-12);
    "stat", "WEIBULL(105,20,100,FALSE)", Near (0.035588864024504334, 1e-11);
    "stat", "GAMMADIST(10.00001131,9,2,FALSE)", Near (0.03263913041829396, 1e-11);
    "stat", "GAMMADIST(10.00001131,9,2,TRUE)", Near (0.0680940038697872, 1e-11);
    "stat", "GAMMAINV(0.068094,9,2)", Near (10.000011191437181, 1e-10);
    "stat", "BETADIST(2,8,10,1,3)", Near (0.6854705810546875, 1e-12);
    "stat", "BETADIST(2,8,10,1,3,FALSE)", Near (1.4837646484374996, 1e-11);
    "stat", "BETADIST(4,8,10,1,3)", E "#NUM!";
    "stat", "BETAINV(0.685470581,8,10,1,3)", Near (1.9999999999631428, 1e-11);
    "stat", "CHISQDIST(0.5,1)", Near (0.5204998778130466, 1e-12);
    "stat", "CHISQDIST(2,3,FALSE)", Near (0.2075537487102974, 1e-12);
    "stat", "LEGACY.CHIDIST(18.307,10)", Near (0.05000058909139812, 1e-11);
    "stat", "LEGACY.CHIDIST(-1,10)", E "#NUM!";
    "stat", "CHISQINV(0.93,1)", Near (3.283020286759539, 1e-11);
    "stat", "LEGACY.CHIINV(0.050001,10)", Near (18.30697345696106, 1e-11);
    "stat", "FDIST(15.2069,6,4)", Near (0.9900000430027627, 1e-11);
    "stat", "FDIST(15.2069,6,4,FALSE)", Near (0.00122379170878318, 1e-10);
    "stat", "LEGACY.FDIST(15.2068649,6,4)", Near (0.0099999999524646, 1e-10);
    "stat", "FINV(0.01,6,4)", Near (0.10930991412457852, 1e-10);
    "stat", "LEGACY.FINV(0.01,6,4)", Near (15.206864861157523, 1e-10);
    "stat", "LEGACY.TDIST(1.959999998,60,2)", Near (0.0546449299759209, 1e-10);
    "stat", "LEGACY.TDIST(1.959999998,60,1)", Near (0.02732246498796045, 1e-10);
    "stat", "LEGACY.TDIST(1,60,3)", E "#NUM!";
    "stat", "TINV(0.05464,60)", Near (1.9600411871272458, 1e-10);
    "stat", "BINOMDIST(6,10,0.5,FALSE)", Near (0.205078125, 1e-12);
    "stat", "BINOMDIST(6,10,0.5,TRUE)", Near (0.828125, 1e-12);
    "stat", "BINOMDIST(4000,10000,0.4,TRUE)", Near (0.5043429963115055, 1e-9);
    "stat", "BINOMDIST(11,10,0.5,TRUE)", E "#NUM!";
    "stat", "BINOM.DIST.RANGE(60,0.75,48)", Near (0.08397496742904753, 1e-11);
    "stat", "BINOM.DIST.RANGE(60,0.75,45,50)", Near (0.5236297934718879, 1e-11);
    "stat", "CRITBINOM(6,0.5,0.75)", I 4;
    "stat", "HYPGEOMDIST(1,4,8,20)", Near (0.36326109391124867, 1e-11);
    "stat", "HYPGEOMDIST(1,4,8,20,TRUE)", Near (0.4654282765737874, 1e-11);
    "stat", "NEGBINOMDIST(10,5,0.25)", Near (0.05504866037517788, 1e-11);
    "stat", "POISSON(2,5,TRUE)", Near (0.12465201948308108, 1e-11);
    "stat", "POISSON(2,5,FALSE)", Near (0.08422433748856832, 1e-11);
    "stat", "PERMUT(100,3)", N 970200.;
    "stat", "PERMUT(3,4)", E "#NUM!";
    "stat", "PERMUTATIONA(3,2)", N 9.;
    (* 6.5 Matrix *)
    "math", "MDETERM({1,3,8,5;1,3,6,1;1,1,1,0;7,3,10,2})", Near (88., 1e-12);
    "math", "MDETERM({3,6;1,1})", N (-3.);
    "math", "MDETERM({1,2,3})", E "#VALUE!";
    "math", "MINVERSE({4,-1;2,0})", A [ N 0.; N 0.5; N (-1.); N 2. ];
    "math", "MINVERSE({1,2;2,4})", E "#NUM!";
    "math", "MMULT({1,3;7,2},{2,0;0,2})", A [ N 2.; N 6.; N 14.; N 4. ];
    "math", "MMULT({1,2},{1,2})", E "#VALUE!";
    "math", "MUNIT(2)", A [ I 1; I 0; I 0; I 1 ];
    (* 6.14 Lookup, and Excel's lookups and dynamic arrays *)
    "lookup", "ADDRESS(2,3)", T "$C$2";
    "lookup", "ADDRESS(2,3,2)", T "C$2";
    "lookup", "ADDRESS(2,3,2,FALSE)", T "R2C[3]";
    "lookup", "ADDRESS(2,3,1,FALSE,\"Sheet1\")", T "Sheet1!R2C3";
    "lookup", "ADDRESS(2,3,1,TRUE,\"My Sheet\")", T "'My Sheet'.$C$2";
    "lookup", "ADDRESS(1,27)", T "$AA$1";
    "lookup", "CHOOSE(2,\"1st\",\"2nd\",\"3rd\")", T "2nd";
    "lookup", "CHOOSE(4,\"a\",\"b\")", E "#VALUE!";
    "lookup", "CHOOSE(1,\"x\",1/0)", T "x";
    "lookup", "VLOOKUP(1,{0.457,3.55,500;0.525,3.25,400;0.606,2.93,300;0.675,2.75,250;0.746,2.57,200;0.835,2.38,15;0.946,2.17,100;1.09,1.95,50;1.29,1.71,0},2)", N 2.17;
    "lookup", "VLOOKUP(1,{0.457,3.55,500;0.525,3.25,400;0.606,2.93,300;0.675,2.75,250;0.746,2.57,200;0.835,2.38,15;0.946,2.17,100;1.09,1.95,50;1.29,1.71,0},3,TRUE)", I 100;
    "lookup", "VLOOKUP(0.7,{0.457,3.55;0.525,3.25},2,FALSE)", E "#N/A";
    "lookup", "VLOOKUP(0.1,{0.457,3.55;0.525,3.25},2,TRUE)", E "#N/A";
    "lookup", "VLOOKUP(2,{0.457,3.55;0.525,3.25},2,TRUE)", N 3.25;
    "lookup", "VLOOKUP(2,{0.457,3.55;0.525,3.25},3)", E "#REF!";
    "lookup", "VLOOKUP(\"b*\",{\"apple\",1;\"banana\",2},2,FALSE)", I 2;
    "lookup", "HLOOKUP(\"Bearings\",{\"Axles\",\"Bearings\",\"Bolts\";4,4,9;5,7,10;6,8,11},3,TRUE)", I 7;
    "lookup", "HLOOKUP(\"B\",{\"Axles\",\"Bearings\",\"Bolts\";4,4,9;5,7,10;6,8,11},3,TRUE)", I 5;
    "lookup", "INDEX({\"Apples\",\"Lemons\";\"Bananas\",\"Pears\"},2,2)", T "Pears";
    "lookup", "INDEX({\"Apples\",\"Lemons\";\"Bananas\",\"Pears\"},2,1)", T "Bananas";
    "lookup", "INDEX({1,2;3,4},0,2)", A [ I 2; I 4 ];
    "lookup", "INDEX({1,2;3,4},2)", A [ I 3; I 4 ];
    "lookup", "INDEX({1,2;3,4},3,1)", E "#REF!";
    "lookup", "INDEX({1,2,3},2)", I 2;
    "lookup", "LOOKUP(4.19,{4.14,4.19,5.17,5.77,6.39},{\"red\",\"orange\",\"yellow\",\"green\",\"blue\"})", T "orange";
    "lookup", "LOOKUP(5,{4.14,4.19,5.17},{\"r\",\"o\",\"y\"})", T "o";
    "lookup", "LOOKUP(0,{4.14},{\"r\"})", E "#N/A";
    "lookup", "LOOKUP(\"C\",{\"a\",\"b\",\"c\",\"d\";1,2,3,4})", I 3;
    "lookup", "MATCH(39,{25,38,40,41})", I 2;
    "lookup", "MATCH(41,{25,38,40,41},0)", I 4;
    "lookup", "MATCH(40,{25,38,40,41},-1)", E "#N/A";
    "lookup", "MATCH(39,{41,40,38,25},-1)", I 2;
    "lookup", "MATCH(\"b?\",{\"a\",\"bc\"},0)", I 2;
    "lookup", "TRANSPOSE({1,2,3})", A [ I 1; I 2; I 3 ];
    "lookup", "ROWS(TRANSPOSE({1,2,3}))", I 3;
    "lookup", "XLOOKUP(\"b\",{\"a\",\"b\",\"c\"},{1,2,3})", I 2;
    "lookup", "XLOOKUP(\"B\",{\"a\",\"b\",\"c\"},{1,2,3})", I 2;
    "lookup", "XLOOKUP(\"z\",{\"a\",\"b\"},{1,2},\"none\")", T "none";
    "lookup", "XLOOKUP(\"z\",{\"a\",\"b\"},{1,2})", E "#N/A";
    "lookup", "XLOOKUP(25,{10,20,30},{\"x\",\"y\",\"z\"},,-1)", T "y";
    "lookup", "XLOOKUP(25,{10,20,30},{\"x\",\"y\",\"z\"},,1)", T "z";
    "lookup", "XLOOKUP(\"b\",{\"a\";\"b\"},{1,2;3,4})", A [ I 3; I 4 ];
    "lookup", "XLOOKUP(2,{1,2,2,3},{\"a\",\"b\",\"c\",\"d\"},,0,-1)", T "c";
    "lookup", "XLOOKUP(\"b*\",{\"apple\",\"banana\"},{1,2},,2)", I 2;
    "lookup", "XLOOKUP({\"c\",\"a\"},{\"a\",\"b\",\"c\"},{1,2,3})", A [ I 3; I 1 ];
    "lookup", "XLOOKUP(1,{1,2},{1,2,3})", E "#VALUE!";
    "lookup", "XMATCH(\"c\",{\"a\",\"b\",\"c\"})", I 3;
    "lookup", "XMATCH(25,{10,20,30},1)", I 3;
    "lookup", "XMATCH(25,{10,20,30},-1)", I 2;
    "lookup", "XMATCH(25,{10,20,30},3)", E "#VALUE!";
    "lookup", "FILTER({1,\"a\";2,\"b\";3,\"c\"},{TRUE;FALSE;TRUE})", A [ I 1; T "a"; I 3; T "c" ];
    "lookup", "FILTER({1,2,3},{TRUE,FALSE,TRUE})", A [ I 1; I 3 ];
    "lookup", "FILTER({1,2,3},{FALSE,FALSE,FALSE})", E "#CALC!";
    "lookup", "FILTER({1,2,3},{FALSE,FALSE,FALSE},\"none\")", T "none";
    "lookup", "FILTER({1,2,3},{TRUE,FALSE})", E "#VALUE!";
    "lookup", "SORT({3,\"c\";1,\"a\";2,\"b\"})", A [ I 1; T "a"; I 2; T "b"; I 3; T "c" ];
    "lookup", "SORT({\"zoo\";\"écran\";\"Zèbre\";\"apple\"})", A [ T "apple"; T "écran"; T "Zèbre"; T "zoo" ];
    "lookup", "SORT({\"côte\";\"cote\";\"côté\";\"coté\"})", A [ T "cote"; T "coté"; T "côte"; T "côté" ];
    "lookup", "MATCH(\"f\",{\"apple\";\"écran\";\"zoo\"},1)", I 2;
    "lookup", "ROWS(UNIQUE({\"Écran\";\"écran\";\"ecran\"}))", I 2;
    "logic", "\"écran\"<\"zoo\"", B true;
    "logic", "\"a\"=\"A\"", B true;
    "logic", "\"é\"=\"e\"", B false;
    "logic", "\"e\"&UNICHAR(769)=\"é\"", B true;
    "info", "COUNTIF({\"écran\";\"zoo\";\"apple\"},\"<m\")", I 2;
    "lookup", "SORT({3,\"c\";1,\"a\";2,\"b\"},2,-1)", A [ I 3; T "c"; I 2; T "b"; I 1; T "a" ];
    "lookup", "SORT({3,1,2},,,TRUE)", A [ I 1; I 2; I 3 ];
    "lookup", "SORT({2,\"x\";1,\"y\";2,\"a\"})", A [ I 1; T "y"; I 2; T "x"; I 2; T "a" ];
    "lookup", "SORT({1;2},3)", E "#VALUE!";
    "lookup", "SORTBY({\"a\";\"b\";\"c\"},{3;1;2})", A [ T "b"; T "c"; T "a" ];
    "lookup", "SORTBY({\"a\";\"b\";\"c\"},{3;1;2},-1)", A [ T "a"; T "c"; T "b" ];
    "lookup", "SORTBY({\"a\";\"b\";\"c\"},{1;1;2},-1,{\"z\";\"y\";\"x\"},1)", A [ T "c"; T "b"; T "a" ];
    "lookup", "UNIQUE({1;2;1;3;2})", A [ I 1; I 2; I 3 ];
    "lookup", "UNIQUE({1;2;1;3;2},FALSE,TRUE)", A [ I 3 ];
    "lookup", "UNIQUE({\"a\";\"A\";\"b\"})", A [ T "a"; T "b" ];
    "lookup", "UNIQUE({1,2,1},TRUE)", A [ I 1; I 2 ];
    "lookup", "CHOOSECOLS({1,2,3;4,5,6},1,3)", A [ I 1; I 3; I 4; I 6 ];
    "lookup", "CHOOSECOLS({1,2,3},-1)", A [ I 3 ];
    "lookup", "CHOOSECOLS({1,2},3)", E "#VALUE!";
    "lookup", "CHOOSEROWS({1,2;3,4;5,6},3,1)", A [ I 5; I 6; I 1; I 2 ];
    "lookup", "TAKE({1,2,3;4,5,6},1)", A [ I 1; I 2; I 3 ];
    "lookup", "TAKE({1,2,3;4,5,6},,-1)", A [ I 3; I 6 ];
    "lookup", "TAKE({1,2},0)", E "#CALC!";
    "lookup", "DROP({1,2,3;4,5,6},1)", A [ I 4; I 5; I 6 ];
    "lookup", "DROP({1,2,3},,5)", E "#CALC!";
    "lookup", "VSTACK({1,2},{3,4})", A [ I 1; I 2; I 3; I 4 ];
    "lookup", "VSTACK({1,2},3)", E "#N/A";
    "lookup", "HSTACK({1;2},{3;4})", A [ I 1; I 3; I 2; I 4 ];
    "lookup", "TOCOL({1,2;3,4})", A [ I 1; I 2; I 3; I 4 ];
    "lookup", "TOCOL({1,2;3,4},0,TRUE)", A [ I 1; I 3; I 2; I 4 ];
    "lookup", "TOCOL({1,1/0,3},2)", A [ I 1; I 3 ];
    "lookup", "TOROW({1;2})", A [ I 1; I 2 ];
    "lookup", "WRAPROWS({1,2,3,4,5},2,0)", A [ I 1; I 2; I 3; I 4; I 5; I 0 ];
    "lookup", "WRAPCOLS({1,2,3,4},2)", A [ I 1; I 3; I 2; I 4 ];
    "lookup", "EXPAND({1,2;3,4},3,3,0)", A [ I 1; I 2; I 0; I 3; I 4; I 0; I 0; I 0; I 0 ];
    "lookup", "EXPAND({1,2},1,1)", E "#VALUE!";
    "math", "SEQUENCE(2,3)", A [ I 1; I 2; I 3; I 4; I 5; I 6 ];
    "math", "SEQUENCE(3,1,10,-2)", A [ I 10; I 8; I 6 ];
    "math", "SEQUENCE(2,1,0.5,0.25)", A [ N 0.5; N 0.75 ];
    "math", "ROWS(RANDARRAY(3,2))", I 3;
    "math", "SUM(RANDARRAY(3,3,1,1,TRUE))", N 9.;
    "math", "RANDARRAY(1,1,2,1)", E "#VALUE!";
    "logic", "MAP({1,2,3},LAMBDA(x,x*2))", A [ I 2; I 4; I 6 ];
    "logic", "MAP({1,2},{10,20},LAMBDA(a,b,a+b))", A [ I 11; I 22 ];
    "logic", "REDUCE(0,{1,2,3},LAMBDA(a,b,a+b))", I 6;
    "logic", "REDUCE(1,{1,2;3,4},LAMBDA(a,b,a*b))", I 24;
    "logic", "SCAN(0,{1,2,3},LAMBDA(a,b,a+b))", A [ I 1; I 3; I 6 ];
    "logic", "BYROW({1,2;3,4},LAMBDA(r,SUM(r)))", A [ I 3; I 7 ];
    "logic", "BYCOL({1,2;3,4},LAMBDA(c,SUM(c)))", A [ I 4; I 6 ];
    "logic", "MAKEARRAY(2,2,LAMBDA(r,c,r*c))", A [ I 1; I 2; I 2; I 4 ];
    "logic", "MAP({1,2},5)", E "#VALUE!";
    (* 6.12 Financial: Microsoft's examples, the values to full precision (they print the same digits) *)
    "finance", "FV(0.06/12,10,-200,-500,1)", N 2581.4033740601362;
    "finance", "FV(0.12/12,12,-1000)", N 12682.503013196976;
    "finance", "FV(0,10,-100,-1000)", N 2000.;
    "finance", "PV(0.08/12,12*20,500,,0)", N (-59777.14585118777);
    "finance", "PV(0,10,-100)", N 1000.;
    "finance", "PMT(0.08/12,10,10000)", N (-1037.0320893591636);
    "finance", "PMT(0.08/12,10,10000,0,1)", N (-1030.1643271779772);
    "finance", "PMT(0,4,1000)", N (-250.);
    "finance", "PMT(0.1,0,1000)", E "#NUM!";
    "finance", "NPER(0.12/12,-100,-1000,10000,1)", N 59.67386567429457;
    "finance", "NPER(0.12/12,-100,-1000,10000)", N 60.08212285376166;
    "finance", "NPER(0.12/12,-100,-1000)", N (-9.578594039813161);
    "finance", "NPER(0,-100,1000)", N 10.;
    "finance", "RATE(4*12,-200,8000)", Near (0.007701472488202071, 1e-9);
    "finance", "ABS(RATE(10,-100,1000))<1E-10", B true;
    "finance", "RATE(0,-200,8000)", E "#NUM!";
    "finance", "IPMT(0.1/12,1,3*12,8000)", N (-66.66666666666667);
    "finance", "IPMT(0.1,3,3,8000)", N (-292.4471299093658);
    "finance", "IPMT(0.1,1,3,8000,0,1)", N 0.;
    "finance", "IPMT(0.1,4,3,8000)", E "#NUM!";
    "finance", "PPMT(0.1/12,1,2*12,2000)", N (-75.62318600836664);
    "finance", "PPMT(0.08,10,10,200000)", N (-27598.053462421365);
    "finance", "ISPMT(0.1/12,1,36,8000000)", N (-64814.81481481482);
    "finance", "ISPMT(0.1,1,3,8000000)", N (-533333.3333333334);
    "finance", "CUMIPMT(0.09/12,30*12,125000,13,24,0)", N (-11135.232130750845);
    "finance", "CUMIPMT(0.09/12,30*12,125000,1,1,0)", N (-937.5);
    "finance", "CUMIPMT(0.09/12,30*12,125000,13,24,1)", N (-11052.339583871804);
    "finance", "CUMIPMT(0.09/12,30*12,125000,13,24,2)", E "#NUM!";
    "finance", "CUMPRINC(0.09/12,30*12,125000,13,24,0)", N (-934.1071234208781);
    "finance", "CUMPRINC(0.09/12,30*12,125000,1,1,0)", N (-68.27827118097684);
    "finance", "CUMPRINC(0.09/12,30*12,125000,25,24,0)", E "#NUM!";
    "finance", "EFFECT(0.0525,4)", N 0.053542667370758254;
    "finance", "EFFECT(-0.01,4)", E "#NUM!";
    "finance", "NOMINAL(0.053543,4)", N 0.052500319868356016;
    "finance", "NOMINAL(0.05,0)", E "#NUM!";
    "finance", "PDURATION(0.025,2000,2200)", N 3.859866162622766;
    "finance", "PDURATION(0,2000,2200)", E "#NUM!";
    "finance", "RRI(96,10000,11000)", N 0.0009933073762913303;
    "finance", "RRI(0,10000,11000)", E "#NUM!";
    "finance", "DOLLARDE(1.02,16)", N 1.125;
    "finance", "DOLLARDE(1.1,32)", N 1.3125;
    "finance", "DOLLARDE(1.1,10)", N 1.1;
    "finance", "DOLLARDE(1.1,0)", E "#DIV/0!";
    "finance", "DOLLARFR(1.125,16)", N 1.02;
    "finance", "DOLLARFR(1.125,32)", N 1.04;
    "finance", "DOLLARFR(1.125,-1)", E "#NUM!";
    "finance", "NPV(0.1,-10000,3000,4200,6800)", N 1188.4434123352212;
    "finance", "NPV(0.08,{8000,9200,10000,12000,14500})+-40000", N 1922.061554932363;
    "finance", "NPV(0.1,{\"a\",100})", N (100. /. 1.1);
    "finance", "NPV(-1,100)", E "#DIV/0!";
    "finance", "IRR({-70000,12000,15000,18000,21000})", Near (-0.021244848273410947, 1e-9);
    "finance", "IRR({-70000,12000,15000,18000,21000,26000})", Near (0.0866309480365316, 1e-9);
    "finance", "IRR({-70000,12000,15000},-0.1)", Near (-0.4435069413347405, 1e-9);
    "finance", "IRR({1,2,3})", E "#NUM!";
    "finance", "MIRR({-120000,39000,30000,21000,37000,46000},0.1,0.12)", N 0.1260941303659051;
    "finance", "MIRR({-120000,39000,30000,21000},0.1,0.12)", N (-0.048044655249980806);
    "finance", "MIRR({-120000,39000,30000,21000,37000,46000},0.1,0.14)", N 0.13475911082831482;
    "finance", "MIRR({1,2},0.1,0.1)", E "#DIV/0!";
    "finance", "XNPV(0.09,{-10000,2750,4250,3250,2750},{\"2008-01-01\",\"2008-03-01\",\"2008-10-30\",\"2009-02-15\",\"2009-04-01\"})", N 2086.6476020315354;
    "finance", "XNPV(0.09,{-10000,2750},{\"2008-01-01\",\"2007-03-01\"})", E "#NUM!";
    "finance", "XNPV(0.09,{-10000,2750},{\"2008-01-01\"})", E "#NUM!";
    "finance", "XIRR({-10000,2750,4250,3250,2750},{\"2008-01-01\",\"2008-03-01\",\"2008-10-30\",\"2009-02-15\",\"2009-04-01\"},0.1)", Near (0.37336253351883136, 1e-9);
    "finance", "XIRR({10,20},{\"2008-01-01\",\"2008-03-01\"})", E "#NUM!";
    "finance", "FVSCHEDULE(1,{0.09,0.11,0.1})", N 1.33089;
    "finance", "SLN(30000,7500,10)", N 2250.;
    "finance", "SLN(30000,7500,0)", E "#DIV/0!";
    "finance", "SYD(30000,7500,10,1)", N 4090.909090909091;
    "finance", "SYD(30000,7500,10,10)", N 409.09090909090907;
    "finance", "DB(1000000,100000,6,1,7)", N 186083.33333333334;
    "finance", "DB(1000000,100000,6,2,7)", N 259639.41666666666;
    "finance", "DB(1000000,100000,6,3,7)", N 176814.44275000002;
    "finance", "DB(1000000,100000,6,6,7)", N 55841.75673602846;
    "finance", "DB(1000000,100000,6,7,7)", N 15845.098473848071;
    "finance", "DB(1000000,100000,6,8,7)", N 0.;
    "finance", "DB(1000000,100000,6,1,13)", E "#NUM!";
    "finance", "DDB(2400,300,10*365,1)", N 1.3150684931506849;
    "finance", "DDB(2400,300,10*12,1,2)", N 40.;
    "finance", "DDB(2400,300,10,1,2)", N 480.;
    "finance", "DDB(2400,300,10,2,1.5)", N 306.;
    "finance", "DDB(2400,300,10,10)", N 22.122547200000017;
    "finance", "DDB(2400,300,10,11)", E "#NUM!";
    "finance", "VDB(2400,300,10*365,0,1)", N 1.3150684931506849;
    "finance", "VDB(2400,300,10*12,0,1)", N 40.;
    "finance", "VDB(2400,300,10,0,1)", N 480.;
    "finance", "VDB(2400,300,10*12,6,18)", N 396.30605326475086;
    "finance", "VDB(2400,300,10*12,6,18,1.5)", N 311.80893665823413;
    "finance", "VDB(2400,300,10,0,0.875,1.5)", N 315.;
    "finance", "VDB(2400,300,10,0,10)", N 2100.;
    "finance", "VDB(2400,300,10,0,10,2,TRUE)", N 2100.;
    "finance", "VDB(2400,300,10,2,1)", E "#NUM!";
    "finance", "AMORLINC(2400,DATE(2008,8,19),DATE(2008,12,31),300,1,0.15,1)", N 360.;
    "finance", "AMORLINC(2400,DATE(2008,8,19),DATE(2008,12,31),300,0,0.15,1)", N 132.16438356164383;
    "finance", "AMORLINC(2400,DATE(2008,8,19),DATE(2008,12,31),300,6,0.15,1)", N (2100. -. 1800. -. 132.16438356164383);
    "finance", "AMORLINC(2400,DATE(2008,8,19),DATE(2008,12,31),300,7,0.15,1)", N 0.;
    "finance", "COUPDAYBS(DATE(2011,1,25),DATE(2011,11,15),2,1)", N 71.;
    "finance", "COUPDAYBS(DATE(2011,1,25),DATE(2011,11,15),2,0)", N 70.;
    "finance", "COUPDAYS(DATE(2011,1,25),DATE(2011,11,15),2,1)", N 181.;
    "finance", "COUPDAYS(DATE(2011,1,25),DATE(2011,11,15),2,0)", N 180.;
    "finance", "COUPDAYSNC(DATE(2011,1,25),DATE(2011,11,15),2,1)", N 110.;
    "finance", "COUPDAYSNC(DATE(2011,1,25),DATE(2011,11,15),2,0)", N 110.;
    "finance", "COUPNCD(DATE(2011,1,25),DATE(2011,11,15),2,1)", Dt (2011, 5, 15);
    "finance", "COUPPCD(DATE(2011,1,25),DATE(2011,11,15),2,1)", Dt (2010, 11, 15);
    "finance", "COUPPCD(DATE(2011,1,25),DATE(2011,11,30),2,1)", Dt (2010, 11, 30);
    "finance", "COUPNCD(DATE(2011,1,25),DATE(2011,11,30),4,1)", Dt (2011, 2, 28);
    "finance", "COUPNUM(DATE(2007,1,25),DATE(2008,11,15),2,1)", I 4;
    "finance", "COUPNUM(DATE(2011,1,25),DATE(2011,11,15),3)", E "#NUM!";
    "finance", "COUPNUM(DATE(2011,1,25),DATE(2011,11,15),2,5)", E "#NUM!";
    "finance", "COUPNUM(DATE(2011,11,15),DATE(2011,1,25),2)", E "#NUM!";
    "finance", "ACCRINT(DATE(2008,3,1),DATE(2008,8,31),DATE(2008,5,1),0.1,1000,2,0)", N 16.666666666666668;
    "finance", "ACCRINT(DATE(2008,3,5),DATE(2008,8,31),DATE(2008,5,1),0.1,1000,2,0,FALSE)", N 15.555555555555555;
    "finance", "ACCRINT(DATE(2008,4,5),DATE(2008,8,31),DATE(2008,5,1),0.1,1000,2,0,TRUE)", N 7.222222222222222;
    "finance", "ACCRINT(DATE(2008,3,1),DATE(2008,8,31),DATE(2008,5,1),0.1,1000,2,1)", N 16.57608695652174;
    "finance", "ACCRINT(DATE(2008,1,1),DATE(2008,7,1),DATE(2009,1,1),0.1,1000,2,0,FALSE)", N 50.;
    "finance", "ACCRINT(DATE(2008,5,1),DATE(2008,8,31),DATE(2008,3,1),0.1,1000,2)", E "#NUM!";
    "finance", "ACCRINTM(DATE(2008,4,1),DATE(2008,6,15),0.1,1000,3)", N 20.54794520547945;
    "finance", "DISC(DATE(2018,7,1),DATE(2048,1,1),97.975,100,0)", N 0.0006864406779661036;
    "finance", "INTRATE(DATE(2008,2,15),DATE(2008,5,15),1000000,1014420,2)", N 0.05768;
    "finance", "RECEIVED(DATE(2008,2,15),DATE(2008,5,15),1000000,0.0575,2)", N 1014584.6544071021;
    "finance", "PRICEDISC(DATE(2008,2,16),DATE(2008,3,1),0.0525,100,2)", N 99.79583333333333;
    "finance", "YIELDDISC(DATE(2008,2,16),DATE(2008,3,1),99.795,100,2)", N 0.05282257198685834;
    "finance", "PRICEMAT(DATE(2008,2,15),DATE(2008,4,13),DATE(2007,11,11),0.061,0.061,0)", N 99.98449887555694;
    "finance", "YIELDMAT(DATE(2008,3,15),DATE(2008,11,3),DATE(2007,11,8),0.0625,100.0123,0)", N 0.060954333691538576;
    "finance", "TBILLEQ(DATE(2008,3,31),DATE(2008,6,1),0.0914)", N 0.09415149356594302;
    "finance", "TBILLPRICE(DATE(2008,3,31),DATE(2008,6,1),0.09)", N 98.45;
    "finance", "TBILLYIELD(DATE(2008,3,31),DATE(2008,6,1),98.45)", N 0.09141696292534264;
    "finance", "TBILLPRICE(DATE(2008,3,31),DATE(2009,6,1),0.09)", E "#NUM!";
    "finance", "PRICE(DATE(2008,2,15),DATE(2017,11,15),0.0575,0.065,100,2,0)", N 94.63436162132214;
    "finance", "PRICE(DATE(2008,2,15),DATE(2017,11,15),0.0575,0.065,100,3,0)", E "#NUM!";
    "finance", "YIELD(DATE(2008,2,15),DATE(2016,11,15),0.0575,95.04287,100,2,0)", Near (0.06500000688075479, 1e-9);
    "finance", "YIELD(DATE(2008,2,15),DATE(2008,5,15),0.0575,99.5,100,2,0)", Near (0.0767801857585145, 1e-12);
    "finance", "DURATION(DATE(2018,7,1),DATE(2048,1,1),0.08,0.09,2,1)", N 10.919145281591925;
    "finance", "MDURATION(DATE(2008,1,1),DATE(2016,1,1),0.08,0.09,2,1)", N 5.735669813918838;
    "finance", "ODDFPRICE(DATE(2008,11,11),DATE(2021,3,1),DATE(2008,10,15),DATE(2009,3,1),0.0785,0.0625,100,2,1)", N 113.59771747407882;
    "finance", "ODDFYIELD(DATE(2008,11,11),DATE(2021,3,1),DATE(2008,10,15),DATE(2009,3,1),0.0575,84.5,100,2,0)", Near (0.07724554159781748, 1e-9);
    "finance", "ODDFPRICE(DATE(2008,11,11),DATE(2021,3,1),DATE(2008,12,15),DATE(2009,3,1),0.0785,0.0625,100,2,1)", E "#NUM!";
    "finance", "ODDLPRICE(DATE(2008,2,7),DATE(2008,6,15),DATE(2007,10,15),0.0375,0.0405,100,2,0)", N 99.87828601472134;
    "finance", "ODDLYIELD(DATE(2008,4,20),DATE(2008,6,15),DATE(2007,12,24),0.0375,99.875,100,2,0)", Near (0.04519223562916513, 1e-12);
    "finance", "ODDLYIELD(DATE(2007,4,20),DATE(2008,6,15),DATE(2007,12,24),0.0375,99.875,100,2,0)", E "#NUM!";
  ]

(* the criteria of COUNTIF on one array, as Excel counts them *)
let criteria_cells = "{\"apple\",\"Apple pie\",\"banana\",\"a*b\",\"\",5,10,\"10\",TRUE,FALSE,-3,2.5,\"x~\",\"pear\"}"

let criteria =
  [
    "\"apple\"", 1; "\"APPLE\"", 1; "\"apple*\"", 2; "\"*an*\"", 1; "\"?ear\"", 1; "\"a~*b\"", 1; "\"x~~\"", 1;
    "\">5\"", 1; "\">=5\"", 2; "\"<0\"", 1; "\"<>5\"", 13; "10", 2; "\"10\"", 2; "TRUE", 1; "\"FALSE\"", 1; "\"\"", 1;
    "\"<>\"", 14; "\"=\"", 1; "\">b\"", 3; "\"<>apple\"", 13;
  ]
