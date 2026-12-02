(* The figures of docs/book/rdf.md: rdf-mapping.svg (a Turtle document and the facts it becomes, the mapping's
   own records apart) and bench-rdf.svg (the loads beside Oxigraph and Jena TDB2, read from the page's table, so that
   the figure says what the table says). *)

open Draw

(* 1. a document and its facts: loaded into a fork, every fact drawn as the engine gives it *)
let mapping docs =
  let doc =
    [ "@prefix : <http://ex.org/> ."; "@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> ."; ":ada a :Student ;";
      "  :name \"Ada\"@en, \"Ada L.\" ;"; "  :age 36 ;"; "  :advisor :bob ."; ":advisor rdfs:range :Professor ." ]
  in
  let module R = Cepheus_rdf in
  let db = Cepheus.fork Cepheus.empty in
  let vo = Result.get_ok (R.setup db) in
  ignore (Result.get_ok (R.load_string db vo { (R.options R.Turtle) with scope = Some "figure" } (String.concat "\n" doc)));
  let v = Cepheus.view db in
  let short s =
    List.fold_left (fun s (a, b) -> Str.global_replace (Str.regexp_string a) b s) s
      [ "http://www.w3.org/2001/XMLSchema#", "xsd:"; "http://ex.org/", ":" ]
  in
  let name t = match R.iri v vo t with R.Iri s -> short s | R.Blank b -> "_:" ^ b | R.Literal _ -> "?" in
  let thing iri = Option.get (R.thing v vo iri) in
  let pname p = match Cepheus.describe v p with Some d -> short d.name | None -> string_of_int p in
  let value = function
    | Cepheus.Link t when t < Cepheus.Schema.first_thing -> Printf.sprintf "#%d (property %s)" t (pname t)
    | Cepheus.Link t -> Printf.sprintf "#%d %s" t (name t)
    | x -> Cepheus.Value.to_string x
  in
  let facts e = List.map (fun (p, x) -> Printf.sprintf "#%d  %-24s %s" e (pname p) (value x)) (Cepheus.get v e) in
  let ada = thing "http://ex.org/ada" and advisor = thing "http://ex.org/advisor" in
  let member = List.hd (Cepheus.things v vo.predicate (Cepheus.Link advisor)) in
  let load = List.hd (Cepheus.things v vo.source (Cepheus.Text "figure")) in
  let data = facts ada @ facts advisor and own = facts member @ facts load in
  both docs "rdf-mapping.svg" (fun l f ->
      let w = 1106 in
      text f ~cls:"h" 16 26 (tr l "A Turtle document, and the facts a load makes of it (drawn from a load)" "Un document Turtle, et les faits qu'un chargement en fait (tirés d'un chargement)");
      let bh = 40 + (List.length data * 19) in
      rect f ~r:6 "box" 16 40 460 bh;
      List.iteri (fun i s -> code f 28 (64 + (i * 19)) s) doc;
      arrow f 482 (40 + (bh / 2)) 506 (40 + (bh / 2));
      let x0 = 514 in
      rect f ~r:6 "row" x0 40 576 bh;
      List.iteri (fun i s -> code f ~cls:(if i = 0 then "s" else "") (x0 + 12) (64 + (i * 19)) s) data;
      let y1 = 56 + bh in
      text f ~cls:"s sm" 16 (y1 - 4)
        (tr l "An IRI is a thing (rdf/iri); a predicate, a property a kind of object; a literal, its exact value; rdf:type and rdfs:range, the OWL library's"
           "Un IRI est une chose (rdf/iri) ; un prédicat, une propriété par sorte d'objet ; un literal, sa valeur exacte ; rdf:type et rdfs:range, ceux de la bibliothèque OWL");
      let fh = 36 + (List.length own * 19) in
      rect f ~r:6 "frame" 16 (y1 + 8) 1074 fh;
      text f ~cls:"h sm" 28 (y1 + 28)
        (tr l "the mapping's own records: the member of :advisor (its description for OWL) and the load (no triple: a dump leaves them out)"
           "les enregistrements du mapping : le membre de :advisor (sa description pour OWL) et le chargement (aucun triple : un dump les laisse)");
      List.iteri (fun i s -> code f ~cls:"s" 28 (y1 + 50 + (i * 19)) s) own;
      w, y1 + fh + 20, tr l "RDF into Cepheus: the mapping" "RDF dans Cepheus : le mapping")

(* 2. the loads beside the giants: the table's rows "| LUBM(n) ... |" with a time a side *)
let bench docs =
  let rows = Bench.table (Filename.concat docs "book/rdf.md") "## Against the giants" in
  let sides = [ "Cepheus", "s1"; "Cepheus + OWL 2 RL", "s3"; "Oxigraph 0.5.13", "s2"; "Jena TDB2 6.3.0", "off" ] in
  let data =
    List.map
      (fun cells ->
        match cells with
        | name :: _ :: c :: r :: o :: j :: _ -> name, List.map Bench.measure [ c; r; o; j ]
        | _ -> failwith "bench-rdf: a row of the table has not its cells")
      rows
  in
  both docs "bench-rdf.svg" (fun l f ->
      let w = 900 in
      let top = 70 and bar = 13 and gap = 26 in
      text f ~cls:"h" 16 26 (tr l "Loading N-Triples into a new database, durably: the median time of each side" "Charger du N-Triples dans une base neuve, durablement : le temps médian de chaque côté");
      List.iteri
        (fun i (s, cls) -> rect f ~r:2 cls (16 + (i * 210)) 40 12 12; text f ~cls:"sm" (34 + (i * 210)) 51 s)
        sides;
      let x0 = 200 and x1 = 760 in
      let lo = 0.1 and hi = 1000. in
      let x v = x0 + int_of_float (float (x1 - x0) *. (log10 (Float.max lo v) -. log10 lo) /. (log10 hi -. log10 lo)) in
      let block = (4 * bar) + gap in
      let bottom = top + (List.length data * block) in
      List.iter
        (fun t -> line f "grid" (x t) (top - 8) (x t) bottom; text f ~cls:"s sm" ~anchor:"middle" (x t) (bottom + 16) (nb l (Printf.sprintf "%g s" t)))
        [ 0.1; 1.; 10.; 100.; 1000. ];
      List.iteri
        (fun i (name, ms) ->
          let y = top + (i * block) in
          text f ~cls:"sm h" 16 (y + 30) name;
          List.iteri
            (fun k m ->
              match m with
              | None -> ()
              | Some (v, s) ->
                let cls = snd (List.nth sides k) in
                let yb = y + (k * bar) in
                rect f ~r:2 cls x0 yb (max 2 (x v - x0)) (bar - 2);
                text f ~cls:"sm" (x v + 6) (yb + 10) (nb l s))
            ms)
        data;
      let h = bottom + 56 in
      ignore (para f ~cls:"s sm" 16 (bottom + 36) ~n:140
        (tr l "Log scale. Each side pinned to two physical cores, the sides in turn; Cepheus + OWL 2 RL: the ontology loaded first, the data reasoned on as it loads. Times: docs/book/rdf.md."
           "Échelle logarithmique. Chaque côté épinglé sur deux cœurs physiques, les côtés à tour de rôle ; Cepheus + OWL 2 RL : l'ontologie chargée d'abord, les données raisonnées pendant le chargement. Temps : docs/book/rdf.md."));
      w, h, tr l "RDF loads beside Oxigraph and Jena TDB2" "Les chargements RDF à côté d'Oxigraph et de Jena TDB2")

let draw docs = mapping docs; bench docs
