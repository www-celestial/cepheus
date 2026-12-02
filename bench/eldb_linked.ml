(* eldb with the reasoner linked in, no plugin (bench/eldb_run.ml): beside eldb.exe, what the plugin costs the
   reasoner's own work *)
let () =
  Cepheus_dl.El_view.install ();
  Eldb_run.run ()
