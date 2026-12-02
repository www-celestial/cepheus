(* Realisation of a few individuals over a saturated ontology, for the groups that write data only: the individuals'
   contexts are saturated with ELK's rules (El_sat), the ontology's contexts read and never written (frozen). A link
   from an individual into a frozen context (x ⊑ ∃r.F) is handled where it is made: F's propagations, its ⊥ and its
   forward links (chains) are read at once, and what they give is the individual's (each such link once). The
   individuals are a region closed under the data's links (El_view passes the individuals a group touched, those
   that reach them, and everything they reach), so every context a rule reads is one of them or frozen, and the
   region's realisation is exactly what a saturation of everything gives it.

   [Full] asks for the whole realisation instead, for what a region cannot decide alone: the universal property, a
   link into an individual the ontology names that would give it a range it lacks. *)

open El_index
open El_sat

exception Full

type ictx = {
  subs : iset;
  mutable bot : bool;
  mutable broles : int array;
  mutable bsrcs : dyn array;
  mutable nb : int;
  bset : iset;  (* (src lsl 17) lor (t lsl 16) lor r *)
  props : dyn;
  mutable fwd : (int * int * int) list;  (* r, target, t: a target >= 0 is a region individual, < 0 the frozen root -1 - target *)
  fset : (int * int * int, unit) Hashtbl.t;
}

let new_ictx () =
  { subs = iset_make (); bot = false; broles = [||]; bsrcs = [||]; nb = 0; bset = iset_make (); props = dyn (); fwd = [];
    fset = Hashtbl.create 4 }

type conc = Sub of int | Back of int * int * int  (* r, the region source, t *) | Fwd of int * int * int  (* r, target, t *)

(* a region: each individual's asserted types (concepts of the base's index) and its links (a property number of the
   index, and a target: a region index, or -1 - the root of a frozen context) *)
type input = { types : int list array; links : (int * int) list array }

let saturate (base : El_sat.t) (inp : input) =
  let ix = base.ix in
  let n = Array.length inp.types in
  let cs = Array.init n (fun _ -> new_ictx ()) in
  let q = Queue.create () in
  let key y t r = (y lsl 17) lor (t lsl 16) lor r in
  let done_anon = Hashtbl.create 64 in
  let frozen f = match base.ctxs.(f) with Some c -> c | None -> raise Full in
  let sub i k = if not (cs.(i).bot || iset_mem cs.(i).subs k) then Queue.add (i, Sub k) q in
  let second r = Bytes.unsafe_get ix.second r <> '\000' and first r = Bytes.unsafe_get ix.first r <> '\000' in
  let refl r = Bytes.unsafe_get ix.reflexive r <> '\000' in
  (* individual i has an r-successor in the frozen context f *)
  let rec anon i r t f =
    if not (Hashtbl.mem done_anon (i, f, r, t)) then begin
      Hashtbl.replace done_anon (i, f, r, t) ();
      let fc = frozen f in
      if fc.bot then sub i ix.bottom
      else begin
        for m = 0 to fc.props.n - 1 do let e = get fc.props m in if le_bit ix r ix.a1.(e) then sub i e done;
        if second r then Queue.add (i, Fwd (r, -1 - f, t)) q;
        if first r then begin
          let fw = fc.fwd in
          let j = ref 0 in
          while !j < fw.n do
            let r2 = get fw !j and z = get fw (!j + 1) and fb = get fw (!j + 2) in
            if not (z = f && refl r2) then
              (match Hashtbl.find_opt ix.comp ((r * ix.nr) + r2) with
               | Some ss -> Array.iter (fun e -> let g = e land 1 in if g = 1 || fb = 0 then anon i (e lsr 1) (1 - g) z) ss
               | None -> ());
            j := !j + 3
          done
        end
      end
    end
  in
  (* a link from the region individual y to a target, region or frozen *)
  let link_to target r y t = if target >= 0 then Queue.add (target, Back (r, y, t)) q else anon y r t (-1 - target) in
  let process i c =
    let x = cs.(i) in
    match c with
    | Sub k ->
      if (not x.bot) && iset_add x.subs k then begin
        if k = ix.bottom then begin
          x.bot <- true;
          for g = 0 to x.nb - 1 do let d = x.bsrcs.(g) in for m = 0 to d.n - 1 do sub (get d m) ix.bottom done done
        end
        else begin
          let o = ix.told.off in
          let j = ref o.(k) in
          while !j < o.(k + 1) do sub i ix.told.vals.(!j); j := !j + 2 done;
          if Bytes.unsafe_get ix.pos k <> '\000' then begin
            let kd = ix.kind.(k) in
            if kd = k_conj then (sub i ix.a1.(k); sub i ix.a2.(k))
            else if kd = k_some then anon i ix.a1.(k) 0 ix.filler.(k)
            else if kd = k_self then Queue.add (i, Back (ix.a1.(k), i, 0)) q
          end;
          let o = ix.conj_by.off in
          let j = ref o.(k) in
          while !j < o.(k + 1) do
            if iset_mem x.subs ix.conj_by.vals.(!j) then sub i ix.conj_by.vals.(!j + 1);
            j := !j + 2
          done;
          if ix.top_role >= 0 && ix.kind.(k) = k_some && ix.a1.(k) = ix.top_role then raise Full;
          let o = ix.some_by.off in
          let j = ref o.(k) in
          while !j < o.(k + 1) do
            let s = ix.some_by.vals.(!j) and e = ix.some_by.vals.(!j + 1) in
            push x.props e;
            for g = 0 to x.nb - 1 do
              if le_bit ix x.broles.(g) s then (let d = x.bsrcs.(g) in for m = 0 to d.n - 1 do sub (get d m) e done)
            done;
            j := !j + 2
          done
        end
      end
    | Back (r, y, t) ->
      if iset_mem x.bset (key y 0 r) || (t = 1 && iset_mem x.bset (key y 1 r)) then ()
      else if t = 0 && iset_mem x.bset (key y 1 r) then begin
        ignore (iset_add x.bset (key y 0 r));
        if second r then Queue.add (y, Fwd (r, i, 0)) q
      end
      else begin
        ignore (iset_add x.bset (key y t r));
        let rec find g = if g >= x.nb then -1 else if x.broles.(g) = r then g else find (g + 1) in
        let d =
          match find 0 with
          | g when g >= 0 -> x.bsrcs.(g)
          | _ ->
            let d = dyn () in
            x.broles <- Array.append (Array.sub x.broles 0 x.nb) [| r |];
            x.bsrcs <- Array.append (Array.sub x.bsrcs 0 x.nb) [| d |];
            x.nb <- x.nb + 1;
            d
        in
        push d y;
        if x.bot then sub y ix.bottom
        else begin
          for m = 0 to x.props.n - 1 do let e = get x.props m in if le_bit ix r ix.a1.(e) then sub y e done;
          if y = i then Array.iter (fun (s, e) -> if le_bit ix r s then sub i e) ix.self_neg
        end;
        if second r then Queue.add (y, Fwd (r, i, t)) q;
        if first r && not (y = i && refl r) then
          List.iter
            (fun (r2, z, fb) ->
              if not (z = i && refl r2) then
                match Hashtbl.find_opt ix.comp ((r * ix.nr) + r2) with
                | Some ss -> Array.iter (fun e -> let g = e land 1 in if g = 1 || fb = 0 then link_to z (e lsr 1) y (1 - g)) ss
                | None -> ())
            x.fwd
      end
    | Fwd (r2, z, t) ->
      if Hashtbl.mem x.fset (r2, z, 0) || (t = 1 && Hashtbl.mem x.fset (r2, z, 1)) then ()
      else begin
        let only_trans = t = 0 && Hashtbl.mem x.fset (r2, z, 1) in
        Hashtbl.replace x.fset (r2, z, t) ();
        x.fwd <- (r2, z, t) :: x.fwd;
        if not (z = i && refl r2) then
          for g = 0 to x.nb - 1 do
            let r1 = x.broles.(g) in
            if first r1 then
              match Hashtbl.find_opt ix.comp ((r1 * ix.nr) + r2) with
              | Some ss ->
                let d = x.bsrcs.(g) in
                Array.iter
                  (fun e ->
                    let gen = e land 1 in
                    if (gen = 1 && not only_trans) || (gen = 0 && t = 0) then
                      for m = 0 to d.n - 1 do
                        let y = get d m in
                        if not (y = i && refl r1) then link_to z (e lsr 1) y (1 - gen)
                      done)
                  ss
              | None -> ()
          done
      end
  in
  for i = 0 to n - 1 do
    if ix.top_used then sub i ix.top;
    Array.iter (fun r -> Queue.add (i, Back (r, i, 0)) q) ix.refl;
    List.iter (sub i) inp.types.(i);
    List.iter
      (fun (r, target) ->
        if target >= 0 then begin
          Queue.add (target, Back (r, i, 0)) q;
          Array.iter (fun e -> sub target e) ix.ran.(r)
        end
        else begin
          let fc = frozen (-1 - target) in
          if Array.exists (fun e -> not (fc.bot || iset_mem fc.subs e)) ix.ran.(r) then raise Full;
          anon i r 0 (-1 - target)
        end)
      inp.links.(i)
  done;
  while not (Queue.is_empty q) do let i, c = Queue.pop q in process i c done;
  cs

(* the named classes (the caller's names) of a region individual's context, and whether it is unsatisfiable *)
let types (base : El_sat.t) (x : ictx) =
  let ix = base.ix in
  let l = ref [] in
  iset_iter x.subs (fun k -> if ix.kind.(k) = k_named then l := ix.a1.(k) :: !l);
  List.sort_uniq compare !l
