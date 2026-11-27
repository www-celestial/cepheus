(* Consequence-based saturation of an EL ontology: ELK's calculus (Kazakov, Krötzsch, Simančík, "The incredible ELK",
   JAR 2014, Figure 2 and §4), concurrent as in "Concurrent classification of EL ontologies" (ISWC 2011).

   A context is a concept (a named class, an individual's {a}, a filler) and holds the conclusions about it:
   - its subsumers S(x) (Sub k: x ⊑ k),
   - its backward links (Back (r, y): y ⊑ ∃r.x, y an r-predecessor),
   - its forward links (Fwd (r, z): x ⊑ ∃r.z), kept only for properties that are a chain's second link,
   - its propagations (the negative ∃s.k whose k is in S(x), waiting for the backward links they pass along).
   Every rule reads and writes one context only, and sends what it derives for another context to that context's
   queue: so a context is worked on by one domain at a time (its [active] flag) and needs no lock (ELK's design).

   The rules, for a conclusion in context x:
   - R0 x ⊑ x, R⊤ x ⊑ ⊤ (when ⊤ is used), reflexive r: Back (r, x) in x itself;
   - R⊑ k ∈ S(x), k ⊑ j told: j ∈ S(x);
   - R⊓− k = a ⊓ b positive: a, b ∈ S(x); R⊓+ a, b ∈ S(x), a ⊓ b negative: a ⊓ b ∈ S(x);
   - R∃− k = ∃r.y positive: Back (r, x) in the filler context of ∃r.y (y, or y ⊓ ran*(r));
   - R∃+ k ∈ S(x), ∃s.k negative, Back (r, y) in x, r ⊑* s: ∃s.k ∈ S(y);
   - R⊥ ⊥ ∈ S(x), Back (r, y) in x: ⊥ ∈ S(y);
   - R∘ Back (r1, y) and Fwd (r2, z) in x, r1 ∘ r2 ⊑ s (through super-properties): Back (s, y) in z;
   - Self: ∃r.Self positive in S(x): Back (r, x) in x; Back (r, x) in x itself and ∃s.Self negative, r ⊑* s:
     ∃s.Self ∈ S(x);
   - an Edge (r, b) in S(x) (a property assertion x r b): Back (r, x) in b's own context, and ran*(r) ⊆ S(b);
   - a Filler (r, y) root: y ∈ S and ran*(r) ⊆ S. *)

open El_index

(* ---- sets of ints: open addressing, -1 empty ---- *)

type iset = { mutable keys : int array; mutable cnt : int }

let iset_make () = { keys = Array.make 8 (-1); cnt = 0 }

let[@inline] slot k mask = ((k * 0x1E3779B97F4A7C15) lsr 17) land mask

let rec iset_add s k =
  let mask = Array.length s.keys - 1 in
  if 2 * (s.cnt + 1) > Array.length s.keys then begin
    let old = s.keys in
    s.keys <- Array.make (2 * Array.length old) (-1);
    s.cnt <- 0;
    Array.iter (fun x -> if x >= 0 then ignore (iset_add s x)) old;
    iset_add s k
  end
  else begin
    let i = ref (slot k mask) in
    while Array.unsafe_get s.keys !i >= 0 && Array.unsafe_get s.keys !i <> k do i := (!i + 1) land mask done;
    if Array.unsafe_get s.keys !i = k then false
    else (Array.unsafe_set s.keys !i k; s.cnt <- s.cnt + 1; true)
  end

(* [keys] read once: another domain may read a set its owner is growing (the pre-checks below); it then probes the
   old array or the new one, whole, and finds k only if k was added: a stale read can only miss *)
let iset_mem s k =
  let keys = s.keys in
  let mask = Array.length keys - 1 in
  let i = ref (slot k mask) in
  while Array.unsafe_get keys !i >= 0 && Array.unsafe_get keys !i <> k do i := (!i + 1) land mask done;
  Array.unsafe_get keys !i = k

let iset_iter s f = Array.iter (fun x -> if x >= 0 then f x) s.keys

(* ---- contexts ---- *)

type ctx = {
  root : int;
  subs : iset;
  mutable bot : bool;
  mutable init : bool;
  (* backward links grouped by property: roles.(i) and its sources srcs.(i) *)
  mutable broles : int array;
  mutable bsrcs : dyn array;
  mutable nb : int;
  bset : iset;  (* src * 65536 + r *)
  props : dyn;  (* negative ∃s.k propagated *)
  fwd : dyn;  (* pairs r, z *)
  fset : iset;
  todo : int list Atomic.t;
  active : bool Atomic.t;
}

let new_ctx root =
  { root; subs = iset_make (); bot = false; init = false; broles = [||]; bsrcs = [||]; nb = 0; bset = iset_make ();
    props = dyn (); fwd = dyn (); fset = iset_make (); todo = Atomic.make []; active = Atomic.make false }

(* conclusions packed in an int: kind in the low 2 bits; Sub k: k; Back (r, y, t) and Fwd (r, z, t): the context,
   the property and a bit t: 1 when the link was made by a transitivity (a chain r ∘ r ⊑ r through super-properties)
   only, 0 (a base link) otherwise. A transitivity composes a link with base forward links only: every link it makes
   is a path of base links, and extending paths by one base link reaches them all (each closure pair is then made
   once a base link into it, not once a context between its ends: the cubic cost of composing links of any kind) *)
let[@inline] c_sub k = k lsl 2
let[@inline] c_back r y t = (y lsl 19) lor (t lsl 18) lor (r lsl 2) lor 1
let[@inline] c_fwd r z t = (z lsl 19) lor (t lsl 18) lor (r lsl 2) lor 2
let[@inline] key y t r = (y lsl 17) lor (t lsl 16) lor r

exception Stopped of string

type caps = { max_conclusions : int; max_seconds : float }

let no_caps = { max_conclusions = max_int; max_seconds = infinity }

type t = {
  ix : El_index.t;
  ctxs : ctx option array;  (* by root concept *)
  mutable conclusions : int;  (* processed, all domains *)
  mutable seconds : float;
  mutable domains : int;
  everywhere : (int, unit) Hashtbl.t;  (* the ∃U.y broadcast to every context *)
  every_m : Mutex.t;
}

let ctx t c = match Array.unsafe_get t.ctxs c with Some x -> x | None -> invalid_arg "El_sat: no context"

(* the roots that need a context: every named class, ⊤, every individual, every filler *)
let roots (ix : El_index.t) =
  let need = Bytes.make ix.n '\000' in
  Array.iter (fun c -> Bytes.set need c '\001') ix.classes;
  Array.iter (fun c -> Bytes.set need c '\001') ix.individuals;
  Bytes.set need ix.top '\001';
  Array.iter (fun f -> if f >= 0 then Bytes.set need f '\001') ix.filler;
  Array.iteri (fun c k -> if k = k_edge then Bytes.set need ix.a2.(c) '\001') ix.kind;
  need

(* ---- the work of one domain ---- *)

type worker = {
  t : t;
  stack : dyn;  (* conclusions for the context being worked on *)
  mutable here : ctx;
  mutable count : int;
  global : ctx list Atomic.t;
  pending : int Atomic.t;
  stop : string option Atomic.t;
  caps : caps;
  t0 : float;
}

let rec atomic_push a x = let l = Atomic.get a in if not (Atomic.compare_and_set a l (x :: l)) then atomic_push a x

let rec atomic_pop a =
  match Atomic.get a with
  | [] -> None
  | x :: rest as l -> if Atomic.compare_and_set a l rest then Some x else atomic_pop a

let activate w (c : ctx) =
  if (not (Atomic.get c.active)) && Atomic.compare_and_set c.active false true then begin
    Atomic.incr w.pending;
    atomic_push w.global c
  end

(* a conclusion for context [c]. One that [c] holds already is not sent: its sets are read without a lock (a stale
   read misses, and the conclusion is sent, as without the check) *)
let[@inline] send w (c : ctx) x =
  if c == w.here then push w.stack x
  else begin
    atomic_push c.todo x;
    activate w c
  end

let[@inline] send_root w root x = send w (ctx w.t root) x

let[@inline] send_sub w root k =
  let c = ctx w.t root in
  if not (c.bot || iset_mem c.subs k) then send w c (c_sub k)

let[@inline] send_back w root r y t =
  let c = ctx w.t root in
  if not (iset_mem c.bset (key y 0 r) || (t = 1 && iset_mem c.bset (key y 1 r))) then send w c (c_back r y t)

let[@inline] send_fwd w root r z t =
  let c = ctx w.t root in
  if not (iset_mem c.fset (key z 0 r) || (t = 1 && iset_mem c.fset (key z 1 r))) then send w c (c_fwd r z t)

let[@inline] local_sub w (x : ctx) k = if not (iset_mem x.subs k) then push w.stack (c_sub k)

let broadcast w k =
  let t = w.t in
  let fresh = Mutex.protect t.every_m (fun () -> if Hashtbl.mem t.everywhere k then false else (Hashtbl.replace t.everywhere k (); true)) in
  if fresh then Array.iter (function Some c -> send_sub w c.root k | None -> ()) w.t.ctxs

(* Back (r, y) is implied by a base Back (q, y) present, q ⊑* r, q ≠ r: every rule it starts, q's starts too (the
   propagations and chains read the links through their super-properties); looked for when r has few
   sub-properties *)
let implied (ix : El_index.t) (x : ctx) r y =
  let qs = Array.unsafe_get ix.subs_of r in
  Array.length qs <= 4
  &&
  let rec go i = i < Array.length qs && (iset_mem x.bset (key y 0 (Array.unsafe_get qs i)) || go (i + 1)) in
  go 0

let add_back (x : ctx) r y =
  let rec find i = if i >= x.nb then -1 else if Array.unsafe_get x.broles i = r then i else find (i + 1) in
  let i = find 0 in
  let d =
    if i >= 0 then x.bsrcs.(i)
    else begin
      if x.nb = Array.length x.broles then begin
        let m = max 2 (2 * x.nb) in
        let br = Array.make m 0 and bs = Array.make m (dyn ()) in
        Array.blit x.broles 0 br 0 x.nb;
        Array.blit x.bsrcs 0 bs 0 x.nb;
        x.broles <- br;
        x.bsrcs <- bs
      end;
      let d = dyn () in
      x.broles.(x.nb) <- r;
      x.bsrcs.(x.nb) <- d;
      x.nb <- x.nb + 1;
      d
    end
  in
  push d y

let stats = Array.make 8 0

let[@inline] refl_self (ix : El_index.t) (x : ctx) y r = y = x.root && Bytes.unsafe_get ix.reflexive r <> '\000'

let process w (x : ctx) conc =
  let ix = w.t.ix in
  match conc land 3 with
  | 0 ->
    let k = conc lsr 2 in
    if (not x.bot) && iset_add x.subs k then begin
      if k = ix.bottom then begin
        x.bot <- true;
        for i = 0 to x.nb - 1 do
          let d = x.bsrcs.(i) in
          for j = 0 to d.n - 1 do send_sub w (get d j) ix.bottom done
        done
      end
      else begin
        (* R⊑ *)
        let o = ix.told.off in
        let lo = Array.unsafe_get o k and hi = Array.unsafe_get o (k + 1) in
        let j = ref lo in
        while !j < hi do local_sub w x (Array.unsafe_get ix.told.vals !j); j := !j + 2 done;
        (* the decompositions of a positive k *)
        if Bytes.unsafe_get ix.pos k <> '\000' then begin
          let kd = Array.unsafe_get ix.kind k in
          if kd = k_conj then (local_sub w x ix.a1.(k); local_sub w x ix.a2.(k))
          else if kd = k_some then send_back w (Array.unsafe_get ix.filler k) ix.a1.(k) x.root 0
          else if kd = k_self then push w.stack (c_back ix.a1.(k) x.root 0)
          else if kd = k_edge then begin
            let b = ix.a2.(k) in
            send_back w b ix.a1.(k) x.root 0;
            Array.iter (fun r -> send_sub w b r) ix.edge_ran.(k)
          end
          else if kd = k_filler then begin
            local_sub w x ix.a2.(k);
            Array.iter (fun r -> local_sub w x r) ix.fill_ran.(k)
          end
        end;
        (* R⊓+ *)
        let o = ix.conj_by.off in
        let lo = Array.unsafe_get o k and hi = Array.unsafe_get o (k + 1) in
        let j = ref lo in
        while !j < hi do
          if iset_mem x.subs (Array.unsafe_get ix.conj_by.vals !j) then local_sub w x (Array.unsafe_get ix.conj_by.vals (!j + 1));
          j := !j + 2
        done;
        (* ∃U.y with U the universal property, in a context that is not empty (an individual's, ⊤'s): y has an
           element, so everything is in ∃U.y *)
        if ix.top_role >= 0 && Array.unsafe_get ix.kind k = k_some && ix.a1.(k) = ix.top_role
           && (x.root = ix.top || ix.kind.(x.root) = k_nominal) then broadcast w k;
        (* R∃+: propagations of k *)
        let o = ix.some_by.off in
        let lo = Array.unsafe_get o k and hi = Array.unsafe_get o (k + 1) in
        let j = ref lo in
        while !j < hi do
          let s = Array.unsafe_get ix.some_by.vals !j and e = Array.unsafe_get ix.some_by.vals (!j + 1) in
          push x.props e;
          for i = 0 to x.nb - 1 do
            if le_bit ix (Array.unsafe_get x.broles i) s then begin
              let d = Array.unsafe_get x.bsrcs i in
              for m = 0 to d.n - 1 do send_sub w (get d m) e done
            end
          done;
          j := !j + 2
        done
      end
    end
  | 1 ->
    let r = (conc lsr 2) land 0xffff and t = (conc lsr 18) land 1 and y = conc lsr 19 in
    let base = iset_mem x.bset (key y 0 r) in
    if base || (t = 1 && iset_mem x.bset (key y 1 r)) then ()
    else if t = 0 && iset_mem x.bset (key y 1 r) then begin
      (* known as made by a transitivity, now as a base link: only its forward link differs *)
      ignore (iset_add x.bset (key y 0 r));
      if Bytes.unsafe_get ix.second r <> '\000' then send_fwd w y r x.root 0
    end
    else if not (implied ix x r y) then begin
      ignore (iset_add x.bset (key y t r));
      stats.(5) <- stats.(5) + 1;
      add_back x r y;
      if x.bot then send_sub w y ix.bottom
      else begin
        for i = 0 to x.props.n - 1 do
          let e = get x.props i in
          if le_bit ix r ix.a1.(e) then send_sub w y e
        done;
        if y = x.root then Array.iter (fun (s, e) -> if le_bit ix r s then local_sub w x e) ix.self_neg
      end;
      if Bytes.unsafe_get ix.second r <> '\000' then send_fwd w y r x.root t;
      (* R∘ with the forward links of x: a transitivity's only with the base ones *)
      if Bytes.unsafe_get ix.first r <> '\000' && not (refl_self ix x y r) then begin
        let f = x.fwd in
        let j = ref 0 in
        while !j < f.n do
          let r2 = get f !j and z = get f (!j + 1) and fb = get f (!j + 2) in
          if not (refl_self ix x z r2) then
            (match Hashtbl.find_opt ix.comp ((r * ix.nr) + r2) with
             | Some ss ->
               Array.iter
                 (fun e -> let general = e land 1 in if general = 1 || fb = 0 then send_back w z (e lsr 1) y (1 - general))
                 ss
             | None -> ());
          j := !j + 3
        done
      end
    end
  | _ ->
    let r2 = (conc lsr 2) land 0xffff and t = (conc lsr 18) land 1 and z = conc lsr 19 in
    let base = iset_mem x.fset (key z 0 r2) and trans = iset_mem x.fset (key z 1 r2) in
    if base || (t = 1 && trans) then ()
    else begin
      ignore (iset_add x.fset (key z t r2));
      stats.(6) <- stats.(6) + 1;
      push x.fwd r2; push x.fwd z; push x.fwd t;
      (* a base link known as a transitivity's: its general compositions are done *)
      let only_trans = t = 0 && trans in
      if not (refl_self ix x z r2) then
        for i = 0 to x.nb - 1 do
          let r1 = Array.unsafe_get x.broles i in
          if Bytes.unsafe_get ix.first r1 <> '\000' then
            match Hashtbl.find_opt ix.comp ((r1 * ix.nr) + r2) with
            | Some ss ->
              let d = Array.unsafe_get x.bsrcs i in
              Array.iter
                (fun e ->
                  let general = e land 1 in
                  if (general = 1 && not only_trans) || (general = 0 && t = 0) then
                    for m = 0 to d.n - 1 do
                      let y = get d m in
                      if not (refl_self ix x y r1) then send_back w z (e lsr 1) y (1 - general)
                    done)
                ss
            | None -> ()
        done
    end

let init w (x : ctx) =
  let ix = w.t.ix in
  x.init <- true;
  push w.stack (c_sub x.root);
  if ix.top_used then push w.stack (c_sub ix.top);
  Array.iter (fun r -> push w.stack (c_back r x.root 0)) ix.refl

let check w =
  if w.count land 0xffff = 0 then begin
    if Atomic.get w.stop <> None then raise Exit;
    let total = w.count in
    if total > w.caps.max_conclusions then (Atomic.set w.stop (Some (Printf.sprintf "more than %d conclusions" w.caps.max_conclusions)); raise Exit);
    if Unix.gettimeofday () -. w.t0 > w.caps.max_seconds then (Atomic.set w.stop (Some (Printf.sprintf "more than %g s" w.caps.max_seconds)); raise Exit)
  end

(* work on context x until its queue is empty *)
let work w (x : ctx) =
  w.here <- x;
  if not x.init then init w x;
  let continue = ref true in
  while !continue do
    (* the local stack first, then what others sent *)
    let rec drain () =
      if w.stack.n > 0 then begin
        w.stack.n <- w.stack.n - 1;
        let c = get w.stack w.stack.n in
        w.count <- w.count + 1;
        check w;
        process w x c;
        drain ()
      end
    in
    drain ();
    match Atomic.exchange x.todo [] with
    | [] ->
      Atomic.set x.active false;
      (* a conclusion sent while we were finishing: take the context back, unless another domain did *)
      if Atomic.get x.todo <> [] && Atomic.compare_and_set x.active false true then () else continue := false
    | l -> List.iter (fun c -> push w.stack c) l
  done;
  Atomic.decr w.pending

let run_worker w =
  try
    let rec loop () =
      match atomic_pop w.global with
      | Some x -> work w x; loop ()
      | None -> if Atomic.get w.stop = None && Atomic.get w.pending > 0 then (Domain.cpu_relax (); loop ())
    in
    loop ()
  with Exit -> ()

(* [seeds]: the contexts worked on first (the others when a conclusion reaches them): by default every class, ⊤ and
   individual; [`Roots] every context, the fillers too, so that a realisation over the result (El_abox) finds each
   filler saturated *)
let saturate ?(threads = 1) ?(caps = no_caps) ?(seeds : [ `Roots | `These of int array ] option) (ix : El_index.t) =
  let t0 = Unix.gettimeofday () in
  if ix.nr > 0xffff then raise (Stopped (Printf.sprintf "%d properties: at most 65535" ix.nr));
  let need = roots ix in
  let ctxs = Array.make ix.n None in
  Bytes.iteri (fun c b -> if b <> '\000' then ctxs.(c) <- Some (new_ctx c)) need;
  let t = { ix; ctxs; conclusions = 0; seconds = 0.; domains = threads; everywhere = Hashtbl.create 8; every_m = Mutex.create () } in
  let global = Atomic.make [] and pending = Atomic.make 0 and stop = Atomic.make None in
  let mk () = { t; stack = dyn (); here = new_ctx (-1); count = 0; global; pending; stop; caps; t0 } in
  let w0 = mk () in
  (* the seeds: every class, ⊤ and individual (or those asked for) *)
  let seed c = match ctxs.(c) with Some x -> activate w0 x | None -> () in
  (match seeds with
   | Some `Roots -> Array.iteri (fun c x -> if x <> None then seed c) ctxs
   | Some (`These s) -> Array.iter seed s
   | None -> seed ix.top; Array.iter seed ix.classes; Array.iter seed ix.individuals);
  (* reverse: the stack pops the last pushed first; the order of the classes is the better start *)
  Atomic.set global (List.rev (Atomic.get global));
  (* a domain costs milliseconds to start: below 20,000 concepts, one *)
  let threads = if ix.n < 20_000 then 1 else threads in
  let ws = Array.init threads (fun i -> if i = 0 then w0 else mk ()) in
  if threads <= 1 then run_worker w0
  else begin
    let ds = Array.init (threads - 1) (fun i -> Domain.spawn (fun () -> run_worker ws.(i + 1))) in
    run_worker w0;
    Array.iter Domain.join ds
  end;
  t.conclusions <- Array.fold_left (fun n w -> n + w.count) 0 ws;
  t.seconds <- Unix.gettimeofday () -. t0;
  (match Atomic.get stop with Some m -> raise (Stopped m) | None -> ());
  t

(* ---- reading the result ---- *)

let unsat t c = match t.ctxs.(c) with Some x -> x.bot | None -> false
let subsumers t c f = match t.ctxs.(c) with Some x -> iset_iter x.subs f | None -> ()
let mem t c k = match t.ctxs.(c) with Some x -> x.bot || iset_mem x.subs k | None -> false

(* the ontology is inconsistent: ⊤ or an individual is unsatisfiable *)
let inconsistent t =
  unsat t t.ix.top || Array.exists (fun c -> unsat t c) t.ix.individuals
