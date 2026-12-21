(* Are two RDF datasets the same up to their blank nodes' names (RDF 1.1 Concepts, 3.6: graph isomorphism)? Blank
   nodes are given colours refined from their quads until they stop splitting (as in canonical labelling, McKay's
   partition refinement), then mapped colour class by colour class with backtracking: exact, and fast on the small
   graphs of test suites and round trips. Language tags compare without case (RDF 1.1 Concepts, 3.3). *)

open Rdf_term

let norm = function Literal l when l.lang <> "" -> Literal { l with lang = String.lowercase_ascii l.lang } | t -> t

let norm_quad q = { s = norm q.s; p = q.p; o = norm q.o; g = Option.map norm q.g }

let is_blank = function Blank _ -> true | _ -> false

let blanks qs =
  let h = Hashtbl.create 16 in
  List.iter (fun q -> List.iter (function Blank l -> Hashtbl.replace h l () | _ -> ()) (q.s :: q.o :: Option.to_list q.g)) qs;
  Hashtbl.fold (fun k () acc -> k :: acc) h []

(* colours: a blank node's colour from its quads, the other blank nodes by their colours; each blank node's quads
   indexed once, so that a round reads each quad once per blank node in it *)
let colours qs =
  let col = Hashtbl.create 64 and by = Hashtbl.create 64 in
  List.iter
    (fun q ->
      let ls = List.sort_uniq compare (List.filter_map (function Blank l -> Some l | _ -> None) (q.s :: q.o :: Option.to_list q.g)) in
      List.iter (fun l -> Hashtbl.replace col l 0; Hashtbl.replace by l (q :: Option.value (Hashtbl.find_opt by l) ~default:[])) ls)
    qs;
  let bs = Hashtbl.fold (fun k _ acc -> k :: acc) col [] in
  let term self = function Blank l -> if l = self then "@self" else "@" ^ string_of_int (Hashtbl.find col l) | t -> to_string t in
  let rec refine n =
    let next =
      List.map
        (fun b ->
          let sig_ = List.map (fun q -> term b q.s ^ " " ^ q.p ^ " " ^ term b q.o ^ " " ^ (match q.g with Some g -> term b g | None -> "")) (Hashtbl.find by b) in
          b, Hashtbl.hash (String.concat "\n" (List.sort compare sig_)))
        bs
    in
    List.iter (fun (b, c) -> Hashtbl.replace col b c) next;
    let distinct = List.length (List.sort_uniq compare (List.map snd next)) in
    if distinct > n then refine distinct
  in
  refine 0;
  col

let iso (a : quad list) (b : quad list) =
  let a = List.sort_uniq compare (List.map norm_quad a) and b = List.sort_uniq compare (List.map norm_quad b) in
  if List.length a <> List.length b then false
  else begin
    let ground q = not (is_blank q.s || is_blank q.o || match q.g with Some g -> is_blank g | None -> false) in
    let ga, na = List.partition ground a and gb, nb = List.partition ground b in
    if ga <> gb then false
    else if na = [] then nb = []
    else begin
      let ca = colours na and cb = colours nb in
      let ba = blanks na and bb = blanks nb in
      if List.length ba <> List.length bb then false
      else begin
        let set_b = Hashtbl.create 64 in
        List.iter (fun q -> Hashtbl.replace set_b q ()) nb;
        let map = Hashtbl.create 16 and used = Hashtbl.create 16 in
        let tr = function Blank l -> (match Hashtbl.find_opt map l with Some m -> Some (Blank m) | None -> None) | t -> Some t in
        (* the quads of a whose blank nodes are all mapped must be quads of b *)
        let consistent () =
          List.for_all
            (fun q ->
              match tr q.s, tr q.o, (match q.g with None -> Some None | Some g -> Option.map Option.some (tr g)) with
              | Some s, Some o, Some g -> Hashtbl.mem set_b { s; p = q.p; o; g }
              | _ -> true)
            na
        in
        let order = List.sort (fun x y -> compare (Hashtbl.find ca x) (Hashtbl.find ca y)) ba in
        let rec go = function
          | [] -> true
          | x :: rest ->
            let cx = Hashtbl.find ca x in
            List.exists
              (fun y ->
                if Hashtbl.mem used y || Hashtbl.find cb y <> cx then false
                else begin
                  Hashtbl.replace map x y; Hashtbl.replace used y ();
                  let ok = consistent () && go rest in
                  if not ok then (Hashtbl.remove map x; Hashtbl.remove used y);
                  ok
                end)
              bb
        in
        go order
      end
    end
  end
