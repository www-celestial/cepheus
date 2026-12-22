(* The figures of the book, made again from the repository's root:

     dune exec tools/figures/figures.exe -- docs

   Each is a small SVG of its own (draw.ml): the mechanisms drawn from the answers the engine gives (windows.ml,
   model.ml, pairs.ml, search.ml: every row and number in them is the engine's), the parts of the server and the vault
   (machine.ml: the vault's chunks cut by the vault's own chunker), and the measures beside PostgreSQL and SQLite
   (bench.ml) and beside ELK and Konclude (el.ml), read from the tables of docs/book/benchmarks.md and
   docs/book/server.md, so that a figure says what its table says. A figure with words is written in English into
   docs/book/images and in French into docs/fr/book/images. The knowledge tool's (know.ml) come from the engine's
   answers too. *)

let () =
  let docs = if Array.length Sys.argv > 1 then Sys.argv.(1) else "docs" in
  (* a second argument draws one file's figures only: dune exec tools/figures/figures.exe -- docs know *)
  if Array.length Sys.argv > 2 then begin
    (match Sys.argv.(2) with
     | "know" -> Know.draw docs
     | s -> failwith ("no figures named " ^ s));
    exit 0
  end;
  Windows.draw docs;
  Pairs.draw docs;
  Search.draw docs;
  Model.draw docs;
  Machine.draw docs;
  Bench.draw docs;
  El.draw docs;
  Rdf.draw docs;
  Sparql.draw docs;
  Know.draw docs
