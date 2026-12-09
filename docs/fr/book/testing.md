# Tests

Comment tester une application avec des forks : une base de données pour chaque test, faite en un instant, et rien
qui reste sur le disque.

## Tester votre application avec des forks

Un fork est une base de données temporaire : les mêmes lectures, les mêmes écritures, les mêmes vérifications qu'une
vraie, et rien sur le disque.

```ocaml
open Cepheus

(* a fixture made once: a schema and one client *)
let fixture =
  let db = fork empty in
  let[@warning "-8"] (Ok [ name; status ]) = declare db [ prop "client/name" Ttext; prop "invoice/status" Ttext ] in
  ignore (write db [ Add (-1, name, Text "Ada") ]);
  view db, name, status

let () =
  let v, name, _ = fixture in
  (* each test forks the fixture: writes stay in the fork *)
  let t1 = fork v and t2 = fork v in
  ignore (write t1 [ Add (65536, name, Text "Ada Durand") ]);
  let show t = Value.to_string (List.hd (values (view t) 65536 name)) in
  Printf.printf "test 1 sees %s, test 2 sees %s\n" (show t1) (show t2)
```

```output
test 1 sees "Ada Durand", test 2 sees "Ada"
```

Les forks ne coûtent rien à créer : faites-en un par test. Un fork d'un fork marche ; une fixture (l'état de départ
commun des tests) peut donc être préparée une fois et forkée par chaque test. Une question « et si ? » est la même
chose : un fork, on écrit l'hypothèse, on pose la question, on jette le fork.
