(* The figures of the knowledge tool's pages, each drawn from what the engine answers on the data of the page it
   illustrates: why-proof.svg (formulas.md, the proof of an order's TTC), strata-reasoner.svg (reasoner.md, the rules
   below the EL reasoner, the reasoner, the rules above it), history-at.svg (cesia.md, a past view made by undoing the
   journal's groups) and module-growth.svg (cesia.md, a ⊥-module growing from its signature). *)

open Cepheus
open Draw

let ok = function Ok r -> r | Error e -> failwith (message e)
let parse s = match Expr.of_text s with Ok e -> e | Error m -> failwith (s ^ ": " ^ m)
let rule name vars where head = { name; vars; where; ranges = []; head }
let pat e p v : pattern = { e; p; v }
let pname v p = match describe v p with Some d -> d.name | None -> string_of_int p

let show l = function
  | Value.Text s -> "\"" ^ s ^ "\""
  | Link e -> "#" ^ string_of_int e
  | Money m -> nb l (Printf.sprintf "%d.%02d" (m / 100) (abs m mod 100))
  | x -> Value.to_string x

(* 1. the proof of an order's TTC: formulas.md's tutorial, its four lines *)
let why_proof docs =
  Cepheus_formula.install ();
  let db = fork empty in
  let[@warning "-8"] (Ok [ ref_; order; amount; ht; ttc ]) =
    declare db [ prop "order/Ref" Ttext; prop "line/Order" Tlink; prop "line/Amount" (Tmoney 2); prop "order/Ht" (Tmoney 2); prop "order/Ttc" (Tmoney 2) ]
  in
  let sum = parse "(LAMBDA (as) (SUM as))" in
  ignore
    (ok
       (define db
          [ rule "order-ht" 3 [ pat (Var 1) order (Var 0); pat (Var 1) amount (Var 2) ] (Give (over_head (Var 0) ht ~var:2 sum));
            rule "order-ttc" 3 [ pat (Var 0) ht (Var 1); bind 2 (parse "(* ?1 f1.2)") ] (Give (pat (Var 0) ttc (Var 2))) ]));
  let r = ok (write db [ Add (-1, ref_, Text "A-17") ]) in
  let o = thing r (-1) in
  List.iter (fun m -> ignore (ok (write db [ Add (-1, order, Link o); Add (-1, amount, Money m) ]))) [ 6000; 1250; 400; 2000 ];
  let v = view db in
  let total = match values v o ttc with [ x ] -> x | _ -> failwith "why-proof: no TTC" in
  let proof = match why v o ttc total with Some p -> p | None -> failwith "why-proof: no proof" in
  let fact l e p x = Printf.sprintf "[#%d %s %s]" e (pname v p) (show l x) in
  both docs "why-proof.svg" (fun l f ->
      let w = 712 in
      text f ~cls:"h" 16 24 (tr l "Why [order, order/Ttc, 115.80]: the proof, as Why gives it" "Why [order, order/Ttc, 115.80] : la preuve, telle que Why la donne");
      let box cls x y bw s = rect f ~r:5 cls x y bw 28; code f ~cls:(if cls = "cur" then "a" else "") (x + 10) (y + 19) s in
      match proof with
      | By { rule = r1; e; p; v = x; from = [ By { rule = r2; e = e2; p = p2; v = x2; from = leaves } ] } ->
        (* the leaves on the left, a line's two facts together; the HT in the middle; the TTC on the right *)
        let top = 48 and lw = 220 in
        let pairs = List.length leaves / 2 in
        let mid = top + ((pairs * 68) - 8) / 2 in
        List.iteri
          (fun i leaf ->
            match leaf with
            | Given g ->
              let pair = i / 2 and k = i mod 2 in
              let y = top + (pair * 68) + (k * 30) in
              rect f ~r:5 "row" 16 y lw 26;
              code f ~cls:"sm" 26 (y + 17) (fact l g.e g.p g.v);
              if k = 1 then curve f ~cls:"br" (16 + lw + 2) (y - 2) 270 (mid + 14)
            | By _ -> failwith "why-proof: a leaf is not given")
          leaves;
        box "cur" 272 mid 194 (fact l e2 p2 x2);
        ignore (para f ~cls:"a sm" ~n:34 272 (mid + 48) (Printf.sprintf "%s: Over(a, LAMBDA(as, SUM(as)))" r2));
        arrow f ~cls:"br" 468 (mid + 14) 484 (mid + 14);
        box "cur" 486 mid 210 (fact l e p x);
        ignore (para f ~cls:"a sm" ~n:34 486 (mid + 48) (Printf.sprintf "%s: Bind(t, ht × 1.2)" r1));
        let y = top + (pairs * 68) + 14 in
        rect f ~r:3 "cur" 16 (y - 11) 14 14;
        text f ~cls:"sm" 36 y (tr l "a fact a rule gave, from the facts on its left" "un fait qu'une règle a donné, à partir des faits à sa gauche");
        rect f ~r:3 "row" 380 (y - 11) 14 14;
        text f ~cls:"sm" 400 y (tr l "a fact a program wrote (Given)" "un fait qu'un programme a écrit (Given)");
        w, y + 18, tr l "The proof of a fact: the rules that gave it, down to the facts written" "La preuve d'un fait : les règles qui l'ont donné, jusqu'aux faits écrits"
      | _ -> failwith "why-proof: the proof's shape changed")

(* 2. the strata: a rule below the reasoner, the reasoner, a rule above it (reasoner.md) *)
let strata docs =
  let db = fork empty in
  let d = ok (Dl.setup db) in
  let[@warning "-8"] (Ok [ name; model; warranty ]) = declare db [ prop "t/name" Ttext; prop "t/model" Ttext; prop ~many:true "care/Warranty" Tbool ] in
  let r = ok (write db [ Add (-1, name, Text "Laptop"); Add (-2, name, Text "Computer"); Add (-3, name, Text "Equipment") ]) in
  let laptop = thing r (-1) and computer = thing r (-2) and equipment = thing r (-3) in
  let axioms = [ laptop, computer; computer, equipment ] in
  ignore (ok (write db (List.map (fun (a, b) -> Add (a, d.owl.sub_class_of, Link b)) axioms)));
  ignore (ok (define db [ Dl.el d ]));
  let below = rule "x1-model" 1 [ pat (Var 0) model (Val (Text "X1 Carbon")) ] (Give (pat (Var 0) d.owl.type_ (Thing laptop))) in
  let above = rule "warranty" 1 [ pat (Var 0) d.type_ (Thing computer) ] (Give (pat (Var 0) warranty (Val (Bool true)))) in
  ignore (ok (define db [ below; above ]));
  let back = rule "back" 1 [ pat (Var 0) warranty (Val (Bool true)) ] (Give (pat (Var 0) d.owl.type_ (Thing computer))) in
  let refused = match define db [ below; above; back ] with Error e -> message e | Ok _ -> failwith "strata: the cycle is accepted" in
  let x = thing (ok (write db [ Add (-1, model, Text "X1 Carbon") ])) (-1) in
  let v = view db in
  let label e = match values v e name with [ Text s ] -> s | _ -> "#" ^ string_of_int e in
  let by p y = match why v x p y with Some (By b) -> b.rule | Some (Given _) -> "" | None -> failwith "strata: not a fact" in
  let facts p = List.map (fun y -> p, y) (values v x p) in
  let fact (p, y) = Printf.sprintf "%s %s" (pname v p) (match y with Value.Link e -> label e | y -> Value.to_string y) in
  let given = List.filter (fun (p, y) -> by p y = "") (facts model) in
  let types = facts d.owl.type_ and inferred = List.filter (fun (_, y) -> y <> Value.Link d.owl.thing) (facts d.type_) and up = facts warranty in
  if List.exists (fun (p, y) -> by p y <> "x1-model") types || List.exists (fun (p, y) -> by p y <> "dl/el") inferred
     || List.exists (fun (p, y) -> by p y <> "warranty") up
  then failwith "strata: a fact of another rule";
  both docs "strata-reasoner.svg" (fun l f ->
      let w = 712 in
      text f ~cls:"h" 16 24 (tr l "One group, in strata: each computed whole before the next reads it" "Un groupe, par strates : chacune calculée en entier avant que la suivante la lise");
      let cols =
        [ tr l "written" "écrit", tr l "the group's facts" "les faits du groupe", "row", given;
          tr l "rules below" "règles en dessous", "x1-model", "cur", types;
          tr l "the reasoner" "le raisonneur", "dl/el", "cur", inferred;
          tr l "rules above" "règles au-dessus", "warranty", "cur", up ]
      in
      let cw = 160 and gap = 13 in
      List.iteri
        (fun i (title, who, cls, fs) ->
          let x = 16 + (i * (cw + gap)) in
          rect f ~r:6 "box" x 40 cw 200;
          text f ~cls:"h" (x + 10) 62 title;
          code f ~cls:"s sm" (x + 10) 80 who;
          List.iteri (fun k ft -> rect f ~r:4 cls (x + 8) (92 + (k * 30)) (cw - 16) 24; code f ~cls:"sm" (x + 14) (108 + (k * 30)) (fact ft)) fs;
          if i < 3 then arrow f ~cls:"br" (x + cw + 1) 128 (x + cw + gap - 1) 128)
        cols;
      (* the axioms the reasoner reads, in its box *)
      let xr0 = 16 + (2 * (cw + gap)) + 10 in
      text f ~cls:"s sm" xr0 (92 + (List.length inferred * 30) + 4) (tr l "from the axioms" "à partir des axiomes");
      List.iteri (fun k (a, b) -> text f ~cls:"s sm" xr0 (92 + (List.length inferred * 30) + 20 + (k * 15)) (Printf.sprintf "%s ⊑ %s" (label a) (label b))) axioms;
      (* the refused rule: from above back to the reasoner's input *)
      let xa = 16 + (3 * (cw + gap)) + (cw / 2) and xr = 16 + (2 * (cw + gap)) + 20 in
      path f "ldel" (Printf.sprintf "M %d 242 C %d 286, %d 286, %d 248" xa xa xr xr);
      head f "fdel" xr 242 0 (-1);
      let y = 308 in
      code f ~cls:"del sm" 16 y "back: [x, care/Warranty, true] => [x, owl/Type, Computer]";
      let ls = wrap 98 refused in
      List.iteri (fun k s -> code f ~cls:"s sm" 16 (y + 18 + (k * 16)) s) ls;
      let y = y + 18 + (List.length ls * 16) + 10 in
      let y =
        para f ~cls:"s sm" ~n:118 16 y
          (tr l "Refused at Define: the reasoner would read its own consequences through a rule above it. So is an axiom that would make it read a property a rule above gives."
             "Refusée par Define : le raisonneur lirait ses propres conséquences à travers une règle au-dessus de lui. De même un axiome qui lui ferait lire une propriété qu'une règle au-dessus donne.")
      in
      w, y + 4, tr l "Rules below the EL reasoner, the reasoner, rules above it" "Les règles sous le raisonneur EL, le raisonneur, les règles au-dessus")

(* 3. a past view: the database now, its journal's groups undone back to the one asked (cesia.md, the history) *)
let history docs =
  let db = fork empty in
  let[@warning "-8"] (Ok [ title ]) = declare db [ prop "page/Title" Ttext ] in
  let r = ok (write db ~by:7 ~why:"create" [ Add (-1, title, Text "Lyon") ]) in
  let p = thing r (-1) in
  let g1 = r.group in
  ignore (ok (write db ~by:8 ~why:"rename" [ Add (p, title, Text "Paris") ]));
  ignore (ok (write db ~by:7 ~why:"rename again" [ Add (p, title, Text "Rome") ]));
  let gs, _ = ok (history db [ p ] ~limit:10 ~before:None) in
  let past = match at db g1 with Ok v -> v | Error _ -> failwith "history: no past view" in
  let now = view db in
  let t v = match values v p title with [ Text s ] -> s | _ -> "?" in
  let change (c : Group.change) = (match c.kind with Added -> "+ " | Retracted -> "- " | _ -> "  "), c.kind, Printf.sprintf "%s %S" (pname now c.p) (match c.v with Text s -> s | x -> Value.to_string x) in
  let groups = List.rev gs in
  both docs "history-at.svg" (fun l f ->
      let w = 712 in
      text f ~cls:"h" 16 24 (tr l "The journal of page #" "Le journal de la page #" ^ string_of_int p ^ tr l ", oldest first" ", le plus ancien d'abord");
      let cw = 214 and gap = 17 in
      List.iteri
        (fun i (g : Group.t) ->
          let x = 16 + (i * (cw + gap)) in
          rect f ~r:6 "box" x 40 cw 84;
          spans f (x + 10) 60 [ "h", Printf.sprintf (trf l "group %d" "groupe %d") g.n; "s", Printf.sprintf ", by %d, %S" g.by g.why ];
          List.iteri
            (fun k c -> let s, kind, txt = change c in code f ~cls:(if kind = Group.Added then "add" else "del") (x + 10) (84 + (k * 18)) (s ^ txt))
            (Array.to_list g.changes);
          if i < List.length groups - 1 then arrow f (x + cw + 1) 82 (x + cw + gap - 1) 82)
        groups;
      (* now, then the groups undone newest first *)
      let y = 160 in
      let last = 16 + (2 * (cw + gap)) in
      rect f ~r:6 "cur" last y cw 44;
      text f ~cls:"a" (last + 10) (y + 18) (tr l "the view now" "la vue maintenant");
      code f (last + 10) (y + 36) (Printf.sprintf "page/Title %S" (t now));
      arrow f (last + (cw / 2)) 126 (last + (cw / 2)) (y - 2);
      let undo = List.rev (List.tl groups) in
      List.iteri
        (fun i (g : Group.t) ->
          let x = last - ((i + 1) * (cw + gap)) in
          let inverse = List.map (fun c -> let _, kind, txt = change c in (if kind = Group.Added then "- " else "+ "), kind, txt) (Array.to_list g.changes) in
          curve f ~cls:"br" (x + cw + gap + 2) (y + 22) (x + cw + 2) (y + 22);
          rect f ~r:6 "row" x y cw 62;
          text f ~cls:"a sm" (x + 10) (y + 16) (Printf.sprintf (trf l "group %d undone" "groupe %d défait") g.n);
          List.iteri (fun k (s, kind, txt) -> code f ~cls:(if kind = Group.Added then "del" else "add") (x + 10) (y + 34 + (k * 18)) (s ^ txt)) inverse)
        undo;
      let y2 = y + 92 in
      rect f ~r:6 "cur" 16 y2 cw 44;
      text f ~cls:"a" 26 (y2 + 18) (Printf.sprintf (trf l "At(%d): the view then" "At(%d) : la vue d'alors") g1);
      code f 26 (y2 + 36) (Printf.sprintf "page/Title %S" (t past));
      arrow f (16 + (cw / 2)) (y + 64) (16 + (cw / 2)) (y2 - 2);
      let y3 =
        para f ~cls:"s sm" ~n:84 (16 + cw + gap) (y2 + 14)
          (tr l "The journal holds every group's changes: a past view is the state now with the later groups' changes inverted, newest first; nothing else is stored for it."
             "Le journal garde les changements de chaque groupe : une vue passée est l'état présent avec les changements des groupes suivants inversés, du plus récent au plus ancien ; rien d'autre n'est stocké pour elle.")
      in
      w, max (y2 + 60) (y3 + 4), tr l "A past view, made by undoing the journal's later groups" "Une vue passée, faite en défaisant les groupes suivants du journal")

(* 4. a ⊥-module growing from its signature: cesia.md's park, round after round *)
let module_growth docs =
  let module R = Cepheus_rdf in
  let ns = "https://example.org/park#" in
  let doc =
    String.concat "\n"
      [ "@prefix : <" ^ ns ^ "> ."; "@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> ."; ":Laptop rdfs:subClassOf :Computer .";
        ":Computer rdfs:subClassOf :Equipment ."; ":Printer rdfs:subClassOf :Equipment ."; ":x1 a :Laptop ." ]
  in
  let db = fork empty in
  let vo = ok (R.setup db) in
  ignore (Result.get_ok (R.load_string db vo (R.options R.Turtle) doc));
  let v = view db in
  let short s = if String.starts_with ~prefix:ns s then ":" ^ String.sub s (String.length ns) (String.length s - String.length ns) else s in
  let print a = R.Owl_struct.print_axiom [ "", ns ] a in
  let axioms =
    List.filter_map
      (fun ((a : R.Owl_struct.axiom), _) ->
        if R.Rdf_module.annotation_axiom a then None else Some a)
      (R.axioms v vo)
  in
  (* the rounds: every axiom not local for the signature so far, then the signature with their entities *)
  let sigma = ref [ ns ^ "Laptop" ] and taken = ref [] and rounds = ref [] in
  let go = ref true in
  while !go do
    let inside s = R.Owl_struct.reserved s || List.mem s !sigma in
    let fresh = List.filter (fun a -> not (List.memq a !taken) && not (R.Rdf_module.assertion a) && not (R.Rdf_module.local inside a)) axioms in
    if fresh = [] then go := false
    else begin
      taken := !taken @ fresh;
      let added = List.sort_uniq compare (List.filter (fun e -> not (List.mem e !sigma)) (List.concat_map R.Rdf_module.entities fresh)) in
      sigma := !sigma @ added;
      rounds := !rounds @ [ fresh, added ]
    end
  done;
  let m = R.module_of v vo ~signature:[ ns ^ "Laptop" ] ~data:false in
  if List.sort compare m.signature <> List.sort compare !sigma then failwith "module-growth: the rounds' signature is not the module's";
  let left = List.filter (fun a -> not (List.memq a !taken)) axioms in
  both docs "module-growth.svg" (fun l f ->
      let w = 712 in
      text f ~cls:"h" 16 24 (tr l "Module([:Laptop], db): the signature grows, round after round" "Module([:Laptop], db) : la signature grandit, tour après tour");
      let y = ref 44 in
      let row cls left_text right_text =
        rect f ~r:5 cls 16 !y 400 28;
        code f ~cls:(if cls = "cur" then "a" else "") 26 (!y + 19) left_text;
        code f ~cls:"s" 432 (!y + 19) right_text;
        y := !y + 36
      in
      row "row" (tr l "round 0: the signature given" "tour 0 : la signature donnée") ("Σ = {:Laptop}");
      List.iteri
        (fun i (fresh, added) ->
          List.iteri
            (fun k a ->
              row "cur" (Printf.sprintf "%s %s" (if k = 0 then Printf.sprintf (trf l "round %d:" "tour %d :") (i + 1) else "        ") (print a))
                (if k = 0 then "Σ + {" ^ String.concat ", " (List.map short added) ^ "}" else ""))
            fresh)
        !rounds;
      text f ~cls:"h" 16 (!y + 14) (tr l "Left out: local, they say nothing of Σ" "Laissés : locaux, ils ne disent rien de Σ");
      y := !y + 26;
      List.iter
        (fun a ->
          let why =
            if R.Rdf_module.assertion a then tr l "a fact of an individual (data = true keeps it)" "un fait d'un individu (data = true le garde)"
            else tr l ":Printer outside Σ, read as empty: holds" ":Printer hors de Σ, lu vide : vrai"
          in
          rect f ~r:5 "rowdel" 16 !y 400 28;
          code f ~cls:"del" 26 (!y + 19) (print a);
          text f ~cls:"s sm" 432 (!y + 19) why;
          y := !y + 36)
        left;
      w, !y + 6, tr l "A ⊥-module's growth from its signature" "La croissance d'un ⊥-module depuis sa signature")

let draw docs = why_proof docs; strata docs; history docs; module_growth docs
