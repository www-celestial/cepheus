(* The figures of docs/book/sparql.md: sparql-pipeline.svg (a query's way, drawn from a real run: its algebra as
   Sparql_alg gives it, the Cepheus questions Sparql_data asks with their rows) and bench-sparql.svg (LUBM's queries
   beside Oxigraph and Jena TDB2, read from the page's table, so that the figure says what the table says). *)

open Draw

(* 1. a query on a small fork: its algebra and the questions asked, as --explain prints them *)
let pipeline docs =
  let query =
    [ "PREFIX : <http://example.org/>"; "SELECT ?name (COUNT(?c) AS ?n)"; "WHERE { ?s a :Student ; :name ?name ."; "        OPTIONAL { ?s :takes ?c } }";
      "GROUP BY ?name ORDER BY DESC(?n)" ]
  in
  let db = Cepheus.fork Cepheus.empty in
  let up =
    "PREFIX : <http://example.org/> INSERT DATA { :ada a :Student ; :name \"Ada\" ; :takes :c1, :c2 . :bob a :Student ; :name \"Bob\" ; :takes :c1 . :cy a :Student ; :name \"Cy\" }"
  in
  ignore (Result.get_ok (Cepheus_sparql.update (Cepheus_rdf.backend db) up));
  let qtext = String.concat "\n" query in
  let alg = match Cepheus_sparql.Sparql_alg.query (Cepheus_sparql.Sparql_parse.query qtext) with a, _ -> Cepheus_sparql.Sparql_ast.show_alg a in
  let short s =
    List.fold_left (fun s (a, b) -> Str.global_replace (Str.regexp_string a) b s) s
      [ "<http://www.w3.org/1999/02/22-rdf-syntax-ns#type>", "a"; "http://example.org/", ":" ]
  in
  let alg = List.filter (fun l -> l <> "") (String.split_on_char '\n' (short alg)) in
  let asked = ref [] in
  (* the questions with their rows, not their times (a figure drawn again is the same) *)
  Cepheus_sparql.Sparql_data.explain := Some (fun s -> asked := Str.global_replace (Str.regexp " in [0-9.]+ ms$") "" (short s) :: !asked);
  let rows = match Cepheus_sparql.query (Cepheus.view db) qtext with Ok (Cepheus_sparql.Rows r) -> r.rows | _ -> [] in
  Cepheus_sparql.Sparql_data.explain := None;
  let asked = List.rev !asked in
  let answer = List.map (fun row -> String.concat "  " (List.map (function Some (Cepheus_sparql.Lit l) -> l.lex | Some _ -> "?" | None -> "-") row)) rows in
  (* the questions' patterns, one a line *)
  let questions =
    List.concat_map
      (fun q ->
        match String.index_opt q ':' with
        | Some _ ->
          let parts = Str.split (Str.regexp "\\] \\[") q in
          List.mapi (fun i p -> (if i = 0 then "" else "  ") ^ p) parts
        | None -> [ q ])
      asked
  in
  both docs "sparql-pipeline.svg" (fun l f ->
      let w = 1106 in
      text f ~cls:"h" 16 26 (tr l "A query's way: text, algebra, Cepheus questions, answer (drawn from a run)" "Le chemin d'une requête : texte, algèbre, questions de Cepheus, réponse (tirés d'une exécution)");
      let box x y bw title lines cls =
        let h = 34 + (List.length lines * 18) in
        rect f ~r:6 cls x y bw h;
        text f ~cls:"h sm" (x + 10) (y + 20) title;
        List.iteri (fun i s -> code f (x + 10) (y + 40 + (i * 18)) s) lines;
        h
      in
      let h1 = box 16 40 520 (tr l "1. the text" "1. le texte") query "box" in
      let h2 = box 570 40 520 (tr l "2. the algebra (Sparql_alg)" "2. l'algèbre (Sparql_alg)") alg "row" in
      arrow f 540 60 566 60;
      let y3 = 60 + max h1 h2 in
      let h3 = box 16 y3 1074 (tr l "3. the basic graph pattern: one Cepheus question (Generic Join), its rows" "3. le motif de graphe : une question de Cepheus (Generic Join), ses lignes") questions "frame" in
      let y4 = y3 + h3 + 20 in
      let h4 = box 16 y4 520 (tr l "4. left join, group, order: the answer" "4. jointure gauche, groupe, ordre : la réponse") answer "box" in
      ignore (para f ~cls:"s sm" 570 (y4 + 24) ~n:70
        (tr l "OPTIONAL's pattern is asked once for each student (a bind join): ?s is a constant in it. The names of the properties are the mapping's (rdf.md)."
           "Le motif de l'OPTIONAL est demandé une fois par étudiant (une jointure liée) : ?s y est une constante. Les noms des propriétés sont ceux du mapping (rdf.md)."));
      w, y4 + h4 + 16, tr l "SPARQL in Cepheus: a query's way" "SPARQL dans Cepheus : le chemin d'une requête")

(* 2. LUBM's queries beside the giants: the table's rows "| qN | rows | cepheus | oxigraph | jena |" of LUBM(10) *)
let bench docs =
  let rows = Bench.table (Filename.concat docs "book/sparql.md") "**LUBM(10)**" in
  let sides = [ "Cepheus", "s1"; "Oxigraph 0.5.13", "s2"; "Jena TDB2 6.3.0", "off" ] in
  let data =
    List.map
      (fun cells ->
        match cells with
        | name :: _ :: c :: o :: j :: _ -> name, List.map Bench.measure [ c; o; j ]
        | _ -> failwith "bench-sparql: a row of the table has not its cells")
      rows
  in
  both docs "bench-sparql.svg" (fun l f ->
      let w = 900 in
      let top = 70 and bar = 9 and gap = 10 in
      text f ~cls:"h" 16 26 (tr l "LUBM's 14 queries on LUBM(10), with OWL 2 RL's closure: the median time of each side" "Les 14 requêtes de LUBM sur LUBM(10), avec la clôture d'OWL 2 RL : le temps médian de chaque côté");
      List.iteri (fun i (s, cls) -> rect f ~r:2 cls (16 + (i * 220)) 40 12 12; text f ~cls:"sm" (34 + (i * 220)) 51 s) sides;
      let x0 = 90 and x1 = 760 in
      let lo = 0.00001 and hi = 10. in
      let x v = x0 + int_of_float (float (x1 - x0) *. (log10 (Float.max lo v) -. log10 lo) /. (log10 hi -. log10 lo)) in
      let block = (3 * bar) + gap in
      let bottom = top + (List.length data * block) in
      List.iter
        (fun (t, s) -> line f "grid" (x t) (top - 8) (x t) bottom; text f ~cls:"s sm" ~anchor:"middle" (x t) (bottom + 16) s)
        [ 0.00001, "0.01 ms"; 0.0001, "0.1 ms"; 0.001, "1 ms"; 0.01, "10 ms"; 0.1, "100 ms"; 1., "1 s"; 10., "10 s" ];
      List.iteri
        (fun i (name, ms) ->
          let y = top + (i * block) in
          text f ~cls:"sm h" 16 (y + 18) name;
          List.iteri
            (fun k m ->
              match m with
              | None -> ()
              | Some (v, s) ->
                let cls = snd (List.nth sides k) in
                let yb = y + (k * bar) in
                rect f ~r:1 cls x0 yb (max 2 (x v - x0)) (bar - 1);
                text f ~cls:"sm" (x v + 6) (yb + 8) (nb l s))
            ms)
        data;
      let h = bottom + 56 in
      ignore (para f ~cls:"s sm" 16 (bottom + 36) ~n:140
        (tr l "Log scale. Each store opened once, each query 21 times after one not counted, every process pinned to two physical cores. Times: docs/book/sparql.md."
           "Échelle logarithmique. Chaque base ouverte une fois, chaque requête 21 fois après une non comptée, chaque processus épinglé sur deux cœurs physiques. Temps : docs/book/sparql.md."));
      w, h, tr l "SPARQL queries beside Oxigraph and Jena TDB2" "Les requêtes SPARQL à côté d'Oxigraph et de Jena TDB2")

let draw docs = pipeline docs; bench docs
