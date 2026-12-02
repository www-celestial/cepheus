(* RDF in Cepheus: what a triple becomes, and back.

   - An IRI, or a blank node a document names, is a thing with the fact [t rdf/iri "IRI"] (unique: the table IRI <->
     thing, kept in the database); a named blank node's text is "_:" ^ scope ^ ":" ^ label, the scope naming the load
     (no IRI starts with "_:", a scheme starting with a letter). An anonymous blank node is a thing with no name.
   - A predicate is one property a kind of object it takes: "rdf/P" for IRIs and blank nodes (a link), "rdf/P @" for
     its texts in a language, every language in one property (the value is the tag in lower case, as RDF 1.1's value
     space holds it, '@', then the text: "en@Hello", so that the texts of one language are one Prefix of it), "rdf/P ^^D" for a literal of datatype D (a decimal of
     at most 6 digits after its point in one property, Money of 6 digits), "rdf/P ^^D SHAPE" when its value needs a
     shape (a date's zone as written, "lex" for a literal Cepheus holds as its text), and " graph G" after any of them
     for a named graph's triples. IRIs hold no space, so a name parses back. The OWL vocabulary's link predicates of
     the default graph are the OWL library's own properties (rdf:type is owl/Type).
   - Each property of the default graph has a member thing m, the OWL library's description of it:
     [m rdf/predicate t_P] [m rdf/kind "<the name's suffix>"] [m owl/Property p]. The rules [rules] give the members
     the axioms written about P, kind by kind.
   - A literal is a value of its datatype exactly (an integer an Int, a decimal Money of 6 digits, a double a Float,
     a date a Date of its zone), else its lexical form as a Text (the shape "lex"): no literal is lost; a lexical form
     that is not canonical comes back canonical ("01" as "1", "12.50" as "12.5"), its value the same. *)

open Cepheus
include Rdf_kinds

let backend db =
  { view = (fun () -> Cepheus.view db); write = (fun ~why ops -> Cepheus.write db ~why ops); declare = Cepheus.declare db;
    define = (fun rs -> Result.map ignore (Cepheus.define db rs)) }

let setup db = setup_via (backend db)

(* ---- the rules that give the members what is written about their predicates ----
   m, m2: members; t, t2: predicates' things; k: a member's suffix (two members of one kind: the same suffix). A
   property of literals takes no range, no inverse, no symmetry or transitivity: their heads would put a literal where a
   thing goes, which refuses the group (so those go to the members of links, suffix ""). *)

let rules (v : view) (vo : vocab) : rule list =
  let o = vo.o in
  let var n = Var n in
  let t = var 0 and m = var 1 and k = var 2 and t2 = var 3 and m2 = var 4 and q = var 5 and c = var 6 and r = var 7 in
  let pat e p v : pattern = { e; p; v } in
  let link_only = pat m vo.kind (Val (Text "")) in
  (* a rule, its variables numbered densely in the order they appear *)
  let rule name _ where head =
    let map = Hashtbl.create 8 and n = ref 0 in
    let tm = function Var x -> Var (match Hashtbl.find_opt map x with Some j -> j | None -> let j = !n in Hashtbl.replace map x j; incr n; j) | x -> x in
    let pt (a : pattern) = let e = tm a.e in let v = tm a.v in { a with e; v } in
    let where = List.map pt where in
    let head = pt head in
    { name = "rdf/map-" ^ name; vars = !n; where; ranges = []; head = Give head }
  in
  let need what = function Some x -> x | None -> failwith ("Rdf_map.rules: " ^ what ^ " is missing: run setup first") in
  let raw pred suffix = need pred (property_of v vo ~pred ~suffix) in
  let cls name = need name (thing_of v vo (T.owl ^ name)) in
  let tru = Val (Bool true) in
  let characteristic (cname, scope) field =
    rule ("char-" ^ cname) 3
      ([ pat t o.type_ (Thing (cls cname)); pat m vo.predicate t ] @ if scope = `Link then [ link_only ] else [])
      (pat m field tru)
  in
  let fields = [ o.functional; o.inverse_functional; o.transitive; o.symmetric; o.asymmetric; o.irreflexive ] in
  let per_kind name pred field ~links =
    rule name 6
      ([ pat t (raw pred "") t2; pat m vo.predicate t; pat m vo.kind k; pat m2 vo.predicate t2; pat m2 vo.kind k; pat m2 o.property q ]
       @ if links then [ link_only ] else [])
      (pat m field q)
  in
  let onp = raw (T.owl ^ "onProperty") "" in
  let on_property name extra ~links =
    rule ("onProperty-" ^ name) 8
      ([ pat r onp t; extra; pat m vo.predicate t; pat m o.property q ] @ if links then [ link_only ] else [])
      (pat r o.on_property q)
  in
  (* OWL 2 EL's own inputs, for the EL reasoner, when its vocabulary is declared *)
  let el =
    (* a database set up before these were part of the setup has neither: none of these rules then *)
    let raw_self = property_of v vo ~pred:(fst has_self) ~suffix:(snd has_self) in
    match property v "owl/Reflexive", property v "owl/HasSelf", thing_of v vo (T.owl ^ "ReflexiveProperty"), raw_self with
    | Some reflexive, Some self, Some _, Some raw_self ->
      [ characteristic ("ReflexiveProperty", `Link) reflexive;
        rule "hasSelf" 2 [ pat r raw_self tru ] (pat r self tru);
        on_property "hasSelf" (pat r raw_self tru) ~links:true ]
    | _ -> []
  in
  el
  @ List.map2 characteristic characteristic_classes fields
  @ [ rule "domain" 7 [ pat t o.domain c; pat m vo.predicate t ] (pat m o.domain c);
      rule "range" 7 [ pat t o.range c; pat m vo.predicate t; link_only ] (pat m o.range c);
      per_kind "subPropertyOf" (T.rdfs ^ "subPropertyOf") o.sub_property_of ~links:false;
      per_kind "equivalentProperty" (T.owl ^ "equivalentProperty") o.equivalent_property ~links:false;
      per_kind "propertyDisjointWith" (T.owl ^ "propertyDisjointWith") o.property_disjoint_with ~links:false;
      per_kind "inverseOf" (T.owl ^ "inverseOf") o.inverse_of ~links:true;
      rule "disjointPair" 2 [ pat t vo.disjoint_pair t2 ] (pat t o.disjoint_with t2);
      rule "differentPair" 2 [ pat t vo.different_pair t2 ] (pat t o.different_from t2);
      rule "disjointPropertyPair" 6
        [ pat t vo.pdw_pair t2; pat m vo.predicate t; pat m vo.kind k; pat m2 vo.predicate t2; pat m2 vo.kind k; pat m2 o.property q ]
        (pat m o.property_disjoint_with q);
      on_property "someValuesFrom" (pat r o.some_values_from c) ~links:false;
      on_property "maxCardinality" (pat r o.max_cardinality (var 2)) ~links:false;
      on_property "maxQualifiedCardinality" (pat r o.max_qualified_cardinality (var 2)) ~links:false;
      on_property "allValuesFrom" (pat r o.all_values_from c) ~links:true;
      on_property "hasValue" (pat r o.has_value c) ~links:true;
      rule "assertionProperty" 8 [ pat r (raw (T.owl ^ "assertionProperty") "") t; pat m vo.predicate t; pat m o.property q ] (pat r o.assertion_property q) ]
  @ List.concat_map
      (fun (pred, field) ->
        List.map
          (fun dt -> rule (pred ^ "-" ^ dt) 2 [ pat r (raw (T.owl ^ pred) (" ^^" ^ T.xsd ^ dt)) (var 2) ] (pat r field (var 2)))
          [ "nonNegativeInteger"; "integer" ])
      [ "maxCardinality", o.max_cardinality; "maxQualifiedCardinality", o.max_qualified_cardinality ]

