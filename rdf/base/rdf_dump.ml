(* A view as RDF: every fact of a predicate's property (and of the OWL library's mapped ones), its subject's thing
   by IRI or as a blank node, through any writer. The asserted facts only (what was loaded or written), or the derived
   ones too ([derived]: the closure the rules computed). What the mapping itself keeps (the members, the loads'
   records, the list members and pairs of the last step) is no triple of the dataset and is left out. A subject's
   quads come together, its default graph's first: the writers' blocks.

   [things]: these things' triples only, and those of the blank nodes they reach, and so on: their Concise Bounded
   Descriptions (W3C Member Submission, CBD, 2005), without the reifications. A class with its restrictions, a
   thing with its anonymous values, comes out whole. [keep]: the subjects dumped (every one by default). *)

open Rdf_kinds

(* Value's constructors in front of the mapping's kinds: [Link x] a value, [M.Link] a kind of object *)
type value = Value.t = Int of int | Float of float | Bool of bool | Text of string | Date of int | Money of int | Link of int
module T = Rdf_term
module M = Rdf_kinds

type stats = { mutable quads : int; mutable subjects : int }

let dump ?(derived = false) ?things ?(keep = fun _ -> true) (v : view) (vo : M.vocab) (w : Rdf_out.t) =
  let what = M.triple_props v vo in
  let n = Array.length what in
  (* a thing's IRI: the one written (a class of equal things holds its members' IRIs too, derived) *)
  let iri_of e =
    let r = ref None in
    Store.iter_values_st v e vo.iri (fun x st -> if st = 1 || !r = None then r := Some x);
    Option.map (fun x -> match Store.value v Ttext x with Text s -> s | _ -> "") !r
  in
  let cache = Hashtbl.create 4096 in
  let term_of e =
    match Hashtbl.find_opt cache e with
    | Some t -> t
    | None ->
      let t =
        match iri_of e with
        | Some s when String.length s > 2 && s.[0] = '_' && s.[1] = ':' -> T.Blank ("b" ^ string_of_int e)
        | Some s -> T.Iri s
        | None -> T.Blank ("b" ^ string_of_int e)
      in
      if Hashtbl.length cache > 65536 then Hashtbl.reset cache;
      Hashtbl.replace cache e t;
      t
  in
  let skip e = values v e vo.predicate <> [] || values v e vo.source <> [] in
  let st = { quads = 0; subjects = 0 } in
  (* the blank nodes a CBD reaches, to dump after *)
  let reach = Queue.create () and seen = Hashtbl.create 64 in
  let walk = things <> None in
  let subject e =
    let facts = ref [] in
    Store.iter_facts v e (fun p w -> if p < n && what.(p) <> None then facts := (p, w) :: !facts);
    if !facts <> [] && (not (skip e)) && keep e then begin
      let s = term_of e in
      let props = List.sort_uniq compare (List.map fst !facts) in
      let by_graph = Hashtbl.create 4 in
      List.iter
        (fun p ->
          match what.(p) with
          | None -> ()
          | Some (pred, kind, g, typ) ->
            let emit x =
              let o =
                match kind, Store.value v typ x with
                | M.Link, Link t ->
                  let o = term_of t in
                  (match o with T.Blank _ when walk && not (Hashtbl.mem seen t) -> Hashtbl.replace seen t (); Queue.push t reach | _ -> ());
                  o
                | k, value -> M.to_literal k value
              in
              let l = Option.value (Hashtbl.find_opt by_graph g) ~default:[] in
              Hashtbl.replace by_graph g ({ T.s; p = pred; o; g = Option.map (fun g -> if String.length g > 2 && g.[0] = '_' && g.[1] = ':' then T.Blank ("g" ^ String.map (fun c -> if c = ':' then '_' else c) (String.sub g 2 (String.length g - 2))) else T.Iri g) g } :: l)
            in
            if derived then List.iter (fun (p', x) -> if p' = p then emit x) !facts
            else Store.iter_values_st v e p (fun x st -> if st = 1 then emit x))
        props;
      let emit_graph g = match Hashtbl.find_opt by_graph g with Some l -> List.iter (fun q -> w.quad q; st.quads <- st.quads + 1) (List.rev l) | None -> () in
      emit_graph None;
      Hashtbl.iter (fun g _ -> if g <> None then emit_graph g) by_graph;
      if Hashtbl.length by_graph > 0 then st.subjects <- st.subjects + 1
    end
  in
  (match things with
   | None -> Store.iter_numbers v subject
   | Some l ->
     List.iter (fun e -> if not (Hashtbl.mem seen e) then (Hashtbl.replace seen e (); subject e)) l;
     while not (Queue.is_empty reach) do subject (Queue.pop reach) done);
  w.finish ();
  st
