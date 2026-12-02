(* The taxonomy of a saturated ontology: for each named class its equivalents, all its named subsumers, its direct
   ones (the transitive reduction, over the classes' equivalence classes: what Protégé shows), and the
   unsatisfiable classes; for each individual its types and its most specific ones. As ELK builds it from the
   saturation (Kazakov et al. 2014, §5): a class's direct subsumers are its subsumers that no other of its strict
   subsumers is below. Found by marking: the strict subsumers in the order of their own subsumers' count, the largest
   first (the most specific first), each one not marked yet is direct and marks its own strict subsumers; so only the
   direct ones' sets are walked. *)

open El_index

type t = {
  sat : El_sat.t;
  ix : El_index.t;
  rep : int array;  (* concept -> the representative of its equivalence class (a Named concept), or itself *)
  supers : int array array;  (* Named concept -> its named strict subsumers' representatives (no ⊤), sorted *)
  direct : int array array;  (* Named concept -> its direct parents' representatives; [| top |] for the highest *)
  top_eq : int list;  (* the named classes equivalent to ⊤ *)
  inconsistent : bool;
}

let named_subsumers (s : El_sat.t) c =
  let ix = s.ix and l = ref [] in
  El_sat.subsumers s c (fun k -> if ix.kind.(k) = k_named then l := k :: !l);
  !l

(* [g lo hi] for the classes lo .. hi - 1 of each chunk, the chunks taken by up to [threads] domains (one below 20,000
   classes: a domain costs milliseconds to start); [each] the same a class. Each pass writes only its own classes'
   entries, and reads what the passes before it wrote, so the result is the same on any number of domains *)
let chunk = ref 4096
let parallel_from = ref 20_000  (* tests make both small *)

let chunked ~threads nc g =
  let chunk = !chunk in
  let d = if nc < !parallel_from then 1 else threads in
  Bulk.parallel ~d ((nc + chunk - 1) / chunk) (fun i -> g (i * chunk) (min nc ((i + 1) * chunk)))

let each ~threads (classes : int array) f = chunked ~threads (Array.length classes) (fun lo hi -> for j = lo to hi - 1 do f classes.(j) done)

let build ?(threads = 1) (s : El_sat.t) =
  let ix = s.ix in
  let n = ix.n in
  let rep = Array.init n Fun.id in
  let subs = Array.make n [||] in
  let sat c = not (El_sat.unsat s c) in
  each ~threads ix.classes (fun c -> if sat c then subs.(c) <- Array.of_list (named_subsumers s c));
  (* the classes equivalent to ⊤ are the named subsumers of ⊤ *)
  let top_eq = if sat ix.top then named_subsumers s ix.top else [] in
  (* equivalence classes: c ≡ d when each is in the other's set; the representative is the smallest concept *)
  each ~threads ix.classes (fun c ->
      if sat c then
        Array.iter
          (fun d -> if d < rep.(c) && El_sat.mem s d c && not (El_sat.unsat s d) then rep.(c) <- d)
          subs.(c));
  (* a class equivalent to ⊤ has ⊤ as its representative *)
  List.iter (fun d -> rep.(d) <- ix.top) top_eq;
  let supers = Array.make n [||] in
  each ~threads ix.classes (fun c ->
      if sat c then begin
        let rc = rep.(c) and sc = subs.(c) in
        let a = Array.make (Array.length sc) 0 and k = ref 0 in
        Array.iter (fun d -> let r = rep.(d) in if r <> rc && r <> ix.top then (a.(!k) <- r; incr k)) sc;
        let a = Array.sub a 0 !k in
        Array.sort compare a;
        (* without the repeats (equivalent subsumers share their representative) *)
        let j = ref 0 in
        Array.iteri (fun i x -> if i = 0 || x <> a.(i - 1) then (a.(!j) <- x; incr j)) a;
        supers.(c) <- Array.sub a 0 !j
      end);
  let direct = Array.make n [||] in
  (* the marks of a chunk: x is marked for class c when marks.(x) = c's stamp; an array a chunk at work, taken from
     the build's free ones (as many as chunks at work at once, whatever domain or thread runs them) *)
  let free = ref [] and free_m = Mutex.create () in
  chunked ~threads (Array.length ix.classes) (fun lo hi ->
      let m = Mutex.protect free_m (fun () -> match !free with m :: tl -> free := tl; m | [] -> Array.make n (-1)) in
      for j = lo to hi - 1 do
        let c = ix.classes.(j) in
        if sat c && rep.(c) = c then begin
          let cands = Array.copy supers.(c) in
          (* the most specific first: a strict subsumer of x has fewer subsumers than x, so candidates of the same
             count are never one below the other and their order does not matter *)
          Array.sort (fun a b -> compare (Array.length supers.(b)) (Array.length supers.(a))) cands;
          let d = ref [] in
          Array.iter
            (fun x ->
              if m.(x) <> c then begin
                d := x :: !d;
                Array.iter (fun y -> m.(y) <- c) supers.(x)
              end)
            cands;
          direct.(c) <- (match !d with [] -> [| ix.top |] | l -> Array.of_list (List.sort compare l))
        end
      done;
      Mutex.protect free_m (fun () -> free := m :: !free));
  Array.iter (fun c -> if sat c && rep.(c) <> c then direct.(c) <- direct.(rep.(c))) ix.classes;
  { sat = s; ix; rep; supers; direct; top_eq; inconsistent = El_sat.inconsistent s }

let unsat t c = El_sat.unsat t.sat c

(* the caller's names *)
let name t c = t.ix.a1.(c)

(* every entailed A ⊑ B between named classes, A satisfiable, A ≠ B, B not ⊤, equivalents both ways: f a b with the
   caller's names *)
let iter_closure t f =
  let ix = t.ix in
  let members = Hashtbl.create 64 in
  Array.iter (fun c -> if not (unsat t c) then Hashtbl.add members t.rep.(c) c) ix.classes;
  Array.iter
    (fun c ->
      if not (unsat t c) then begin
        let r = t.rep.(c) in
        (* its equivalents *)
        List.iter (fun d -> if d <> c && r <> ix.top then f (name t c) (name t d)) (Hashtbl.find_all members r);
        Array.iter (fun s -> List.iter (fun d -> f (name t c) (name t d)) (Hashtbl.find_all members s)) t.supers.(c);
        (* the classes equivalent to ⊤ are above every class *)
        if r <> ix.top then List.iter (fun d -> f (name t c) (name t d)) t.top_eq
        else List.iter (fun d -> if d <> c then f (name t c) (name t d)) t.top_eq
      end)
    ix.classes

let iter_unsat t f = Array.iter (fun c -> if unsat t c then f (name t c)) t.ix.classes

(* an individual's named types (no ⊤) and its most specific ones *)
let types t a =
  let ix = t.ix in
  match Hashtbl.find_opt ix.nominal a with
  | None -> []
  | Some c ->
    let l = ref [] in
    El_sat.subsumers t.sat c (fun k -> if ix.kind.(k) = k_named then l := ix.a1.(k) :: !l);
    List.sort_uniq compare !l
