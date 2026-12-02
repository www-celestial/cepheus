(* N-Triples (W3C Recommendation 2014, section 7) and N-Quads (2014, section 5): one statement a line. The parser
   calls [quad] for each and [boundary] after each line, where a load may cut a group or resume (a seek: nothing of
   the lines before is needed). IRIs must be absolute. *)

module S = Rdf_src
module L = Rdf_lex
open Rdf_term

let absolute s iri = if not (is_absolute iri) then L.fail s "a relative IRI <%s>: N-Triples and N-Quads take absolute IRIs only" iri else iri

let parse ~quads (s : S.t) ~(quad : quad -> unit) ~(boundary : unit -> unit) =
  let b = Buffer.create 256 in
  let subject () =
    match S.peek s with
    | 60 -> S.skip s; Iri (absolute s (L.iriref s b))
    | 95 when S.peek_at s 1 = 58 -> S.skip s; S.skip s; Blank (L.blank_label s b ~nt:true)
    | _ -> L.fail s "a subject is an IRI <...> or a blank node _:label"
  in
  let obj () =
    match S.peek s with
    | 60 -> S.skip s; Iri (absolute s (L.iriref s b))
    | 95 when S.peek_at s 1 = 58 -> S.skip s; S.skip s; Blank (L.blank_label s b ~nt:true)
    | 34 ->
      S.skip s;
      let lex = L.string s b ~q:34 ~long:false in
      (match S.peek s with
       | 64 -> S.skip s; let lang = L.langtag s b in Literal { lex; dt = lang_string; lang }
       | 94 when S.peek_at s 1 = 94 ->
         S.skip s; S.skip s;
         if S.peek s <> 60 then L.fail s "a datatype is an IRI <...>";
         S.skip s;
         Literal { lex; dt = absolute s (L.iriref s b); lang = "" }
       | _ -> Literal { lex; dt = xsd_string; lang = "" })
    | _ -> L.fail s "an object is an IRI <...>, a blank node _:label or a literal \"...\""
  in
  let hws () = let rec go () = match S.peek s with 32 | 9 -> S.skip s; go () | _ -> () in go () in
  let rec lines () =
    ignore (L.ws s);
    if S.peek s >= 0 then begin
      let sub = subject () in
      hws ();
      if S.peek s <> 60 then L.fail s "a predicate is an IRI <...>";
      S.skip s;
      let p = absolute s (L.iriref s b) in
      hws ();
      let o = obj () in
      hws ();
      let g =
        if quads && S.peek s <> 46 then begin
          let g = subject () in
          hws (); Some g
        end
        else None
      in
      if S.peek s <> 46 then L.fail s "a statement ends with '.'";
      S.skip s;
      hws ();
      (match S.peek s with
       | -1 | 10 | 13 -> ()
       | 35 -> ()
       | _ -> L.fail s "one statement a line: after '.', a line break or a comment");
      quad { s = sub; p; o; g };
      boundary ();
      lines ()
    end
  in
  lines ()
