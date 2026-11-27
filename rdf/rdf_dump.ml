(* A view as RDF: every fact of a predicate's property (and of the OWL library's mapped ones), its subject's thing
   by IRI or as a blank node, through any writer. The asserted facts only (what was loaded or written), or the derived
   ones too ([derived]: the closure the rules computed). What the mapping itself keeps (the members, the loads'
   records, the list members and pairs of the last step) is no triple of the dataset and is left out. A subject's
   quads come together, its default graph's first: the writers' blocks. *)

open Cepheus
module T = Rdf_term
module M = Rdf_map

type stats = { mutable quads : int; mutable subjects : int }

let dump ?(derived = false) (v : view) (vo : M.vocab) (w : Rdf_out.t) =
  let sch = v.schema in
  let n = Schema.count sch in
  (* by property id: what its facts are as RDF (predicate, the object's kind, the graph), or nothing *)
  let what = Array.make n None in
  for p = Schema.first_prop to n - 1 do
    match Schema.find sch p with
    | Some d -> (
      match M.parse_name d.name with
      | Some (pred, suffix) -> let kind, g = M.split_suffix suffix in what.(p) <- Some (pred, kind, g, d.typ)
      | None -> ())
    | None -> ()
  done;
  List.iter (fun (pred, p) -> if p < n then what.(p) <- Some (pred, M.Link, None, Value.Tlink)) (M.mapped vo.o);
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
  for e = Schema.first_thing to Store.max_thing v do
    let facts = ref [] in
    Store.iter_facts v e (fun p w -> if p < n && what.(p) <> None then facts := (p, w) :: !facts);
    if !facts <> [] && not (skip e) then begin
      let s = term_of e in
      let props = List.sort_uniq compare (List.map fst !facts) in
      let by_graph = Hashtbl.create 4 in
      List.iter
        (fun p ->
          match what.(p) with
          | None -> ()
          | Some (pred, kind, g, typ) ->
            let emit x =
              let o = match kind, Store.value v typ x with M.Link, Link t -> term_of t | k, value -> M.to_literal k value in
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
  done;
  w.finish ();
  st
