(* The search entries (Cepheus.search, run format 11) of tutorial 16, drawn from a run the engine writes: the six
   notes of the tutorial, invoice/notes searchable in English, merged into a run; the entries of a few terms read back
   from the run's section (Sread.search_list, Sread.search_count), and the scores from a question with a Match, so
   that every term, list, count and score in search-layout.svg is the engine's. *)

open Cepheus
open Cepheus_search
open Draw

let ok = function Ok r -> r | Error e -> failwith (message e)

let notes =
  [ "Paid late: the bank transfer arrived two weeks after the due date.";
    "Delivery delayed by the carrier; the client asks for a discount on the next order.";
    "Late payment again. Third reminder sent, and a late fee of 40 euros added to the next invoice.";
    "Paid on time by bank transfer.";
    "The client disputes the delivery date: the parcel was left with a neighbour.";
    "Payment promised for next week, after a late validation by the bank." ]

let draw docs =
  Cepheus_search.Search.install ();
  let db = fork empty in
  let[@warning "-8"] (Ok [ p ]) = declare db [ prop "invoice/notes" Ttext ] in
  ok (search db [ (p, "en") ]);
  let r = ok (write db (List.mapi (fun i n -> Resolve.Add (-1 - i, p, Text n)) notes)) in
  let ids = List.mapi (fun i n -> Cepheus.thing r (-1 - i), n) notes in
  let disk = Sim_disk.disk (Sim_disk.create (Rng.make 1)) in
  disk.mkdir "/merge";
  let v0 = view db in
  let w = Snapshot.merge disk "/merge" "0123456789abcdef" v0 ~take:0 ~level:1 { Journal.segment = 1; offset = 40; next = v0.group + 1 } in
  let v = w.view in
  let en = Option.get (Analyze.of_name "en") in
  if not (Sread.search_ready v p en) then failwith "search-layout.svg: the run holds no search entry";
  let n, sum = Sread.search_count v p "" in
  (* the query's terms, and their lists *)
  let query = "late payment" in
  let terms = List.map (Analyze.term en) [ "late"; "payment" ] in
  let lists = List.map (fun t -> t, Sread.search_list v p t ~positions:true, fst (Sread.search_count v p t)) terms in
  let both_things =
    match lists with
    | [ (_, a, _); (_, b, _) ] -> List.filter (fun e -> Array.mem e b.Postings.things) (Array.to_list a.Postings.things)
    | _ -> []
  in
  let q = { Question.vars = 1; items = [ Question.Match (1, 0, [ (p, 1.) ], query) ]; give = [| 0; 1 |]; sort = [ { col = 1; desc = true } ]; limit = 10; after = None } in
  let scores = List.filter_map (function [| Value.Link e; Money m |] -> Some (e, float m /. 1e6) | _ -> None) (ok (ask v q)) in
  let norm = Sread.search_list v p "" ~positions:false in
  both docs "search-layout.svg" (fun l f ->
      let rh = 22 in
      text f ~cls:"h" 16 22 (tr l "The notes, invoice/notes searchable in English" "Les notes, invoice/notes cherchable en anglais");
      List.iteri
        (fun i (e, s) ->
          let y = 34 + (i * rh) in
          rect f (if List.mem e both_things then "cur" else "row") 16 y 830 (rh - 4);
          code f 24 (y + 13) (Printf.sprintf "#%d  %s" e s))
        ids;
      let y0 = 34 + (List.length ids * rh) + 22 in
      text f ~cls:"h" 16 y0 (tr l "The run's search entries (part a), for the query \"late payment\"" "Les entrées de recherche du run (partie a), pour la requête « late payment »");
      let y = ref (y0 + 14) in
      (* the norm: each thing's dl *)
      rect f "box" 16 !y 830 (rh - 4);
      code f 24 (!y + 13)
        (Printf.sprintf (trf l "\"\" (the norm)  N %d, each document's dl %s, summed %d" "\"\" (la norme)  N %d, le dl de chaque document %s, en tout %d") n
           (String.concat " " (List.init norm.n (fun i -> string_of_int norm.dl.(i)))) sum);
      y := !y + rh + 6;
      List.iter
        (fun (t, (x : Postings.plist), df) ->
          code f ~cls:"h" 24 (!y + 13) (Printf.sprintf (trf l "%S  df %d" "%S  df %d") t df);
          y := !y + rh;
          for i = 0 to x.n - 1 do
            let e = x.things.(i) in
            let pos = Array.to_list (Array.sub x.pos x.pstart.(i) x.tf.(i)) in
            rect f (if List.mem e both_things then "cur" else "row") 40 !y 520 (rh - 4);
            code f 48 (!y + 13)
              (Printf.sprintf (trf l "#%d  tf %d  dl %2d  positions %s" "#%d  tf %d  dl %2d  positions %s") e x.tf.(i) x.dl.(i) (String.concat " " (List.map string_of_int pos)));
            y := !y + rh
          done;
          y := !y + 6)
        lists;
      (* the scores the question gives *)
      let ys = y0 + 14 + rh + 6 + rh in
      code f ~cls:"h" 590 ys (tr l "Match: both terms, BM25" "Match : les deux termes, BM25");
      List.iteri (fun i (e, s) -> code f ~cls:"a" 590 (ys + 22 + (i * rh)) (Printf.sprintf "#%d  %s" e (nb l (Printf.sprintf "%.3f" s)))) scores;
      let yb = para f ~n:118 16 (!y + 12)
          (Printf.sprintf
             (trf l "Each term's list holds the things whose note holds it, in the order of their ids, with tf (how often), dl (the note's words) and the positions. A query reads its terms' lists side by side and keeps the things in all of them (in blue); N, df and the mean dl (%s) come from the counts of the view's runs and recent changes. Read off a run the engine wrote (Snapshot.merge, run format 11)."
                "La liste de chaque terme tient les choses dont la note le contient, dans l'ordre de leurs ids, avec tf (combien de fois), dl (les mots de la note) et les positions. Une requête lit les listes de ses termes côte à côte et garde les choses présentes dans toutes (en bleu) ; N, df et le dl moyen (%s) viennent des comptes des runs de la vue et des changements récents. Lu dans un run que le moteur a écrit (Snapshot.merge, le format de run 11).")
             (nb l (Printf.sprintf "%.1f" (float sum /. float n))))
      in
      860, yb, tr l "The search entries of tutorial 16: the notes, and the lists of the terms of \"late payment\"" "Les entrées de recherche du tutoriel 16 : les notes, et les listes des termes de « late payment »")
