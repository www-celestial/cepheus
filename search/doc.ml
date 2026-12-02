(* A field's document (Postings.doc): its values analysed (Analyze) into its terms, each term's payload, and the
   pseudo-terms of its words (Postings.word_key). The delta's entries are made of these (Store, through
   Search_hook.analyze), and the brute-force oracle of the tests reads them. *)

open Postings

(* a term of a document under way: its positions, and the words (as written, folded) that gave it *)
type acc = { mutable ps : int array; mutable np : int; mutable ws : string list }

(* a field's terms into [tab] (empty): each term's positions and words; returns dl and the words' count *)
let table lang (values : string list) (tab : (string, acc) Hashtbl.t) =
    let values = match values with [ _ ] -> values | _ -> List.sort String.compare values in
    let base = ref 0 and dl = ref 0 and nw = ref 0 in
    List.iter
      (fun v ->
        let used =
          Analyze.iter lang v (fun ~pos:p ~start:_ ~stop:_ ~term ~word ->
              if term <> "" then begin
                incr dl;
                let a = match Hashtbl.find_opt tab term with Some a -> a | None -> let a = { ps = Array.make 2 0; np = 0; ws = [] } in Hashtbl.add tab term a; a in
                if a.np = Array.length a.ps then (let b = Array.make (2 * a.np) 0 in Array.blit a.ps 0 b 0 a.np; a.ps <- b);
                a.ps.(a.np) <- !base + p;
                a.np <- a.np + 1;
                (* a word once a term: most terms come from one word, compared physically first (the analyzer's
                   cache gives the same string for the same word) *)
                if word <> "" && not (List.exists (fun w -> w == word || String.equal w word) a.ws) then (a.ws <- word :: a.ws; incr nw)
              end)
        in
        base := !base + used + gap)
      values;
    !dl, !nw

(* The document of a field: its values, any order (they are sorted here). [None] when the thing has no value. *)
let analyze lang (values : string list) =
  match values with
  | [] -> None
  | _ ->
    let tab : (string, acc) Hashtbl.t = Hashtbl.create 64 in
    let dl, nw = table lang values tab in
    let dl = ref dl and nw = ref nw in
    let n = Hashtbl.length tab in
    let ts = Array.make (n + !nw + 1) "" and ps = Array.make (n + !nw + 1) "" in
    ps.(0) <- norm_payload !dl;
    let k = ref 1 and b = Buffer.create 64 in
    Hashtbl.iter
      (fun t a ->
        Buffer.clear b;
        put_varint b a.np;
        put_varint b !dl;
        let last = ref 0 in
        for i = 0 to a.np - 1 do let x = a.ps.(i) in put_varint b (x - !last); last := x done;
        ts.(!k) <- t;
        ps.(!k) <- Buffer.contents b;
        incr k;
        List.iter (fun w -> ts.(!k) <- word_key w t; ps.(!k) <- word_payload; incr k) a.ws)
      tab;
    (* sorted by term, "" first; the payloads with them *)
    let o = Array.init (n + !nw) (fun i -> i + 1) in
    Array.sort (fun i j -> String.compare ts.(i) ts.(j)) o;
    let ts' = Array.make (n + !nw + 1) "" and ps' = Array.make (n + !nw + 1) ps.(0) in
    Array.iteri (fun i x -> ts'.(i + 1) <- ts.(x); ps'.(i + 1) <- ps.(x)) o;
    Some { dl = !dl; terms = ts'; pays = ps' }

