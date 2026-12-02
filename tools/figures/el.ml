(* The EL reasoner beside ELK and Konclude, drawn from the table of docs/book/benchmarks.md ("The EL reasoner"), so
   that the figure says what its table says: bench-el.svg, each ontology's classification time on 4 threads, a bar a
   reasoner on a log scale; a giant that crashed is said so in place of its bar. A table that no longer has its
   columns stops the program. *)

open Draw

let draw docs =
  let rows = Bench.table (Filename.concat docs "book/benchmarks.md") "**The time to classify**" in
  if rows = [] || List.exists (fun r -> List.length r < 8) rows then failwith "benchmarks.md, The time to classify: the table's columns changed";
  (* columns: ontology, classes, Cepheus 1, Cepheus 4, ELK 1, ELK 4, Konclude 1, Konclude 4, ... *)
  let series = [ "Cepheus", 3, "s1"; "ELK 0.6.0", 5, "s2"; "Konclude 0.7.0", 7, "s3" ] in
  both docs "bench-el.svg" (fun l f ->
      text f ~cls:"h" 16 22
        (tr l "Classification on 4 threads, the median of 5 rounds (log scale)" "Classification sur 4 threads, la médiane de 5 tours (échelle log)");
      (* the legend *)
      List.iteri
        (fun i (name, _, cls) -> let x = 16 + (i * 170) in rect f ~r:2 cls x 36 14 12; text f ~cls:"sm" (x + 20) 47 name)
        series;
      let x0 = 220 and k = 150. in
      (* 0.1 s at x0, 4 decades *)
      let x v = x0 + int_of_float (k *. (log10 v +. 1.)) in
      let top = 76 and bh = 13 and gap = 12 in
      let rh = (List.length series * (bh + 2)) + gap in
      let bottom = top + (List.length rows * rh) in
      List.iter
        (fun (v, s) -> let xx = x v in line f "grid" xx (top - 8) xx bottom; text f ~cls:"s sm" ~anchor:"middle" xx (top - 12) (nb l s))
        [ 0.1, "0.1 s"; 1., "1 s"; 10., "10 s"; 100., "100 s" ];
      line f "axis" x0 (top - 8) x0 bottom;
      List.iteri
        (fun i r ->
          let y = top + (i * rh) in
          text f ~cls:"sm h" 16 (y + 14) (List.nth r 0);
          text f ~cls:"s sm" 16 (y + 29) (nb l (List.nth r 1) ^ tr l " classes" " classes");
          List.iteri
            (fun j (_, col, cls) ->
              let yy = y + (j * (bh + 2)) in
              let cell = List.nth r col in
              match Bench.measure cell with
              | Some (v, s) ->
                let xv = max (x0 + 2) (x v) in
                rect f ~r:2 cls x0 yy (xv - x0) bh;
                text f ~cls:"sm" (xv + 5) (yy + 11) (nb l s)
              | None ->
                let s = String.trim (String.map (fun c -> if c = '*' then ' ' else c) cell) in
                text f ~cls:"off sm" (x0 + 5) (yy + 11) (tr l s (match s with "crashed" -> "plantage" | "out of memory" -> "mémoire épuisée" | s -> s)))
            series)
        rows;
      let yb = para f ~n:104 16 (bottom + 22)
          (tr l "Each reasoner's own clock, the parse apart: Cepheus its index, saturation and taxonomy; ELK its reasoner made and its classification; Konclude its preprocessing, precomputation and classification. Each process pinned to the same 4 logical CPUs (2 cores). Times: docs/book/benchmarks.md."
             "L'horloge de chaque reasoner, la lecture du fichier à part : Cepheus son index, sa saturation et sa taxonomie ; ELK la création de son reasoner et sa classification ; Konclude son prétraitement, son précalcul et sa classification. Chaque processus épinglé sur les 4 mêmes CPU logiques (2 cœurs). Temps : docs/book/benchmarks.md.")
      in
      860, yb, tr l "The EL reasoner beside ELK and Konclude: the time to classify each ontology on 4 threads" "Le reasoner EL à côté d'ELK et de Konclude : le temps de classer chaque ontologie sur 4 threads")
