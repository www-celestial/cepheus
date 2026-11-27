(* The reasoner's input: an ontology as OWL 2's structural axioms (OWL 2 Structural Specification, W3C 2012), over
   integer names. A class, an individual and a property are each an int chosen by the caller (in Cepheus a thing or a
   property id; in the benches the place of an IRI in a table); classes and individuals live in one space of ints,
   properties in another. Each axiom carries [src], the caller's number for where it came from (in Cepheus, the facts
   that make it), so that a justification can be given back in the caller's terms.

   The constructors cover OWL 2 EL (OWL 2 Profiles, section 2) and name the rest: an expression outside EL is kept as
   [Other "ObjectUnionOf"] so that normalisation can rescue what EL can say (a union on the left splits) and count
   what it skips. *)

type cls =
  | Named of int
  | Thing  (* owl:Thing *)
  | Nothing  (* owl:Nothing *)
  | And of cls list  (* ObjectIntersectionOf *)
  | Some_ of int * cls  (* ObjectSomeValuesFrom (property, filler) *)
  | Value of int * int  (* ObjectHasValue (property, individual): ∃p.{a} *)
  | One of int list  (* ObjectOneOf: EL allows one individual *)
  | Self of int  (* ObjectHasSelf *)
  | Or of cls list  (* ObjectUnionOf: not EL; on the left it splits *)
  | Not of cls  (* ObjectComplementOf: not EL; on the right of a class, ⊓ ⊑ ⊥ *)
  | Data of string  (* a data restriction, kept as an atomic class keyed by its text (no datatype reasoning) *)
  | Other of string  (* anything else outside EL: ∀, cardinalities, inverses, ... (its OWL name) *)

type axiom =
  | Sub of cls * cls  (* SubClassOf *)
  | Equiv of cls list  (* EquivalentClasses *)
  | Disjoint of cls list  (* DisjointClasses (pairwise) *)
  | Disjoint_union of int * cls list  (* DisjointUnion: the union part is outside EL *)
  | Role_sub of int * int  (* SubObjectPropertyOf *)
  | Chain of int list * int  (* SubObjectPropertyOf (ObjectPropertyChain (p1 .. pn), p) *)
  | Role_equiv of int list
  | Transitive of int
  | Reflexive of int
  | Domain of int * cls
  | Range of int * cls
  | Inst of int * cls  (* ClassAssertion (class, individual): individual first *)
  | Rel of int * int * int  (* ObjectPropertyAssertion: (subject, property, object) *)
  | Same of int list
  | Different of int list
  | Unsupported of string  (* an axiom outside EL: its OWL name, for the report *)

type item = { ax : axiom; src : int }

(* owl:topObjectProperty and owl:bottomObjectProperty, in the space of properties (the caller's are >= 0) *)
let top_property = -2
let bottom_property = -3

(* a class expression's text over its ints: the key of an expression outside EL, kept as an atomic class *)
let rec text = function
  | Named c -> string_of_int c
  | Thing -> "T"
  | Nothing -> "F"
  | And l -> "and(" ^ String.concat " " (List.map text l) ^ ")"
  | Some_ (p, c) -> Printf.sprintf "some(%d %s)" p (text c)
  | Value (p, a) -> Printf.sprintf "value(%d %d)" p a
  | One l -> "one(" ^ String.concat " " (List.map string_of_int l) ^ ")"
  | Self p -> Printf.sprintf "self(%d)" p
  | Or l -> "or(" ^ String.concat " " (List.map text l) ^ ")"
  | Not c -> "not(" ^ text c ^ ")"
  | Data s -> "data(" ^ s ^ ")"
  | Other s -> "other(" ^ s ^ ")"

type t = {
  items : item array;
  classes : int array;  (* the named classes to classify (every class of the signature, declared or used) *)
  individuals : int array;  (* the named individuals to realise *)
}

let make ?(classes = [||]) ?(individuals = [||]) items =
  (* the signature: the declared names and every name the axioms use *)
  let cs = Hashtbl.create 1024 and is = Hashtbl.create 64 in
  Array.iter (fun c -> Hashtbl.replace cs c ()) classes;
  Array.iter (fun i -> Hashtbl.replace is i ()) individuals;
  let rec cl = function
    | Named c -> Hashtbl.replace cs c ()
    | And l | Or l -> List.iter cl l
    | Some_ (_, c) | Not c -> cl c
    | Value (_, a) -> Hashtbl.replace is a ()
    | One l -> List.iter (fun a -> Hashtbl.replace is a ()) l
    | Thing | Nothing | Self _ | Data _ | Other _ -> ()
  in
  Array.iter
    (fun { ax; _ } ->
      match ax with
      | Sub (a, b) -> cl a; cl b
      | Equiv l | Disjoint l -> List.iter cl l
      | Disjoint_union (c, l) -> Hashtbl.replace cs c (); List.iter cl l
      | Domain (_, c) | Range (_, c) -> cl c
      | Inst (a, c) -> Hashtbl.replace is a (); cl c
      | Rel (a, _, b) -> Hashtbl.replace is a (); Hashtbl.replace is b ()
      | Same l | Different l -> List.iter (fun a -> Hashtbl.replace is a ()) l
      | Role_sub _ | Chain _ | Role_equiv _ | Transitive _ | Reflexive _ | Unsupported _ -> ())
    items;
  let sorted h = let a = Array.of_seq (Hashtbl.to_seq_keys h) in Array.sort compare a; a in
  { items; classes = sorted cs; individuals = sorted is }
