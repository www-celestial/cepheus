(* BSBM-shaped data as N-Triples, and the queries of its explore and update mixes: the Berlin SPARQL Benchmark's schema
   (Bizer, Schultz 2009, version 3.1: products of a hierarchy of types, their features, producers, vendors' offers,
   reviews by people), its vocabulary and IRIs (bsbm:, bsbm-inst:, rev:, dc:, foaf:), so that its queries ask the same
   shapes. It is not the official generator's output (its random draws and some of its distributions differ); the
   counts follow its ratios: 20 offers and 10 reviews a product.

     bsbm_nt.exe N [SEED] > bsbmN.nt                  N products
     bsbm_nt.exe N SEED --queries DIR K               K instances of each explore query (q1.rq ...) and of the two
                                                       updates (u1.ru, u2.ru) into DIR, drawn from the same data *)

let bsbm = "http://www4.wiwiss.fu-berlin.de/bizer/bsbm/v01/vocabulary/"
let inst = "http://www4.wiwiss.fu-berlin.de/bizer/bsbm/v01/instances/"
let rdf_type = "http://www.w3.org/1999/02/22-rdf-syntax-ns#type"
let rdfs = "http://www.w3.org/2000/01/rdf-schema#"
let dc = "http://purl.org/dc/elements/1.1/"
let rev = "http://purl.org/stuff/rev#"
let foaf = "http://xmlns.com/foaf/0.1/"
let xsd = "http://www.w3.org/2001/XMLSchema#"
let countries = [| "US"; "GB"; "DE"; "FR"; "JP"; "CN"; "RU"; "ES"; "AT"; "KR" |]
let country c = "http://downlode.org/rdf/iso-3166/countries#" ^ c

type gen = { mutable st : int }

let rand g lo hi =
  let x = g.st in
  let x = x lxor ((x lsl 13) land 0x7FFFFFFFFFFFFFFF) in
  let x = x lxor (x lsr 7) in
  let x = x lxor ((x lsl 17) land 0x7FFFFFFFFFFFFFFF) in
  g.st <- x;
  lo + ((x land 0x3FFFFFFF) mod (hi - lo + 1))

let words = [| "alpha"; "bravo"; "charlie"; "delta"; "echo"; "foxtrot"; "golf"; "hotel"; "india"; "juliet"; "kilo"; "lima"; "mike";
               "november"; "oscar"; "papa"; "quebec"; "romeo"; "sierra"; "tango"; "uniform"; "victor"; "whiskey"; "xray"; "yankee"; "zulu" |]

let text g n = String.concat " " (List.init n (fun _ -> words.(rand g 0 (Array.length words - 1))))

let b = Buffer.create (1 lsl 20)
let flush () = if Buffer.length b > (1 lsl 20) - 4096 then (print_string (Buffer.contents b); Buffer.clear b)
let iri s = Buffer.add_char b '<'; Buffer.add_string b s; Buffer.add_char b '>'
let triple s p o = iri s; Buffer.add_char b ' '; iri p; Buffer.add_char b ' '; o (); Buffer.add_string b " .\n"; flush ()
let link s p o = triple s p (fun () -> iri o)
let str s p v = triple s p (fun () -> Buffer.add_char b '"'; Buffer.add_string b v; Buffer.add_char b '"')
let lang s p v l = triple s p (fun () -> Buffer.add_char b '"'; Buffer.add_string b v; Buffer.add_string b "\"@"; Buffer.add_string b l)
let typed s p v dt = triple s p (fun () -> Buffer.add_char b '"'; Buffer.add_string b v; Buffer.add_string b "\"^^"; iri dt)
let int s p n = typed s p (string_of_int n) (xsd ^ "integer")
let date g = Printf.sprintf "2008-%02d-%02d" (rand g 1 12) (rand g 1 28)
let datetime g = Printf.sprintf "2008-%02d-%02dT%02d:%02d:00" (rand g 1 12) (rand g 1 28) (rand g 0 23) (rand g 0 59)

(* the sizes, by BSBM's ratios *)
let sizes n =
  let producers = max 1 (n / 50) and vendors = max 1 (n / 50) and persons = max 1 (n / 2) in
  let features = max 10 (n / 4) in
  (* a hierarchy of types: a root, branches, leaves (the leaves about sqrt n) *)
  let leaves = max 4 (int_of_float (sqrt (float n))) in
  producers, vendors, persons, features, leaves

let product i = Printf.sprintf "%sdataFromProducer%d/Product%d" inst (i / 50) i
let producer p = Printf.sprintf "%sdataFromProducer%d/Producer%d" inst p p
let feature f = Printf.sprintf "%sProductFeature%d" inst f
let ptype t = Printf.sprintf "%sProductType%d" inst t
let vendor v = Printf.sprintf "%sdataFromVendor%d/Vendor%d" inst v v
let offer v o = Printf.sprintf "%sdataFromVendor%d/Offer%d" inst v o
let person r = Printf.sprintf "%sdataFromRatingSite%d/Reviewer%d" inst (r / 100) r
let review r = Printf.sprintf "%sdataFromRatingSite%d/Review%d" inst (r / 1000) r

(* a product's leaf type and its parents: leaves are types 1 + branches + k; branches 1..branches; the root 0 *)
let branches leaves = max 2 (leaves / 8)
let leaf_parent leaves k = 1 + (k mod branches leaves)
let leaf_type leaves k = 1 + branches leaves + k

let data n seed =
  let g = { st = seed } in
  let producers, vendors, persons, features, leaves = sizes n in
  let nb = branches leaves in
  link (ptype 0) rdf_type (bsbm ^ "ProductType");
  str (ptype 0) (rdfs ^ "label") "Thing";
  for t = 1 to nb do link (ptype t) rdf_type (bsbm ^ "ProductType"); link (ptype t) (rdfs ^ "subClassOf") (ptype 0); str (ptype t) (rdfs ^ "label") (text g 2) done;
  for k = 0 to leaves - 1 do
    let t = leaf_type leaves k in
    link (ptype t) rdf_type (bsbm ^ "ProductType"); link (ptype t) (rdfs ^ "subClassOf") (ptype (leaf_parent leaves k)); str (ptype t) (rdfs ^ "label") (text g 2)
  done;
  for f = 1 to features do link (feature f) rdf_type (bsbm ^ "ProductFeature"); str (feature f) (rdfs ^ "label") (text g 2); str (feature f) (rdfs ^ "comment") (text g 8) done;
  for p = 0 to producers - 1 do
    let s = producer p in
    link s rdf_type (bsbm ^ "Producer"); str s (rdfs ^ "label") (text g 2); str s (rdfs ^ "comment") (text g 10);
    link s (foaf ^ "homepage") (Printf.sprintf "http://www.Producer%d.com/" p); link s (bsbm ^ "country") (country countries.(rand g 0 9));
    link s (dc ^ "publisher") s; typed s (dc ^ "date") (date g) (xsd ^ "date")
  done;
  for i = 0 to n - 1 do
    let s = product i and k = rand g 0 (leaves - 1) in
    let pr = producer (min (producers - 1) (i / 50)) in
    link s rdf_type (bsbm ^ "Product");
    link s rdf_type (ptype (leaf_type leaves k)); link s rdf_type (ptype (leaf_parent leaves k)); link s rdf_type (ptype 0);
    str s (rdfs ^ "label") (text g 3); str s (rdfs ^ "comment") (text g 20);
    link s (bsbm ^ "producer") pr;
    (* a product's features are its type's, as BSBM's: feature f belongs to leaf (f mod leaves) *)
    let own = List.filter (fun f -> f mod leaves = k) (List.init features (fun f -> f + 1)) in
    let own = Array.of_list (if own = [] then [ 1 ] else own) in
    for _ = 1 to rand g 5 15 do link s (bsbm ^ "productFeature") (feature own.(rand g 0 (Array.length own - 1))) done;
    for j = 1 to 3 do int s (Printf.sprintf "%sproductPropertyNumeric%d" bsbm j) (rand g 1 2000) done;
    for j = 4 to 6 do if rand g 0 1 = 1 then int s (Printf.sprintf "%sproductPropertyNumeric%d" bsbm j) (rand g 1 2000) done;
    for j = 1 to 3 do str s (Printf.sprintf "%sproductPropertyTextual%d" bsbm j) (text g 4) done;
    for j = 4 to 6 do if rand g 0 1 = 1 then str s (Printf.sprintf "%sproductPropertyTextual%d" bsbm j) (text g 4) done;
    link s (dc ^ "publisher") pr; typed s (dc ^ "date") (date g) (xsd ^ "date")
  done;
  for v = 0 to vendors - 1 do
    let s = vendor v in
    link s rdf_type (bsbm ^ "Vendor"); str s (rdfs ^ "label") (text g 2); str s (rdfs ^ "comment") (text g 10);
    link s (foaf ^ "homepage") (Printf.sprintf "http://www.Vendor%d.com/" v); link s (bsbm ^ "country") (country countries.(rand g 0 9));
    link s (dc ^ "publisher") s; typed s (dc ^ "date") (date g) (xsd ^ "date")
  done;
  for o = 0 to (20 * n) - 1 do
    let v = o mod vendors in
    let s = offer v o in
    link s rdf_type (bsbm ^ "Offer"); link s (bsbm ^ "product") (product (rand g 0 (n - 1))); link s (bsbm ^ "vendor") (vendor v);
    typed s (bsbm ^ "price") (Printf.sprintf "%d.%02d" (rand g 5 9999) (rand g 0 99)) (bsbm ^ "USD");
    typed s (bsbm ^ "validFrom") (datetime g) (xsd ^ "dateTime"); typed s (bsbm ^ "validTo") (datetime g) (xsd ^ "dateTime");
    int s (bsbm ^ "deliveryDays") (rand g 1 21); link s (bsbm ^ "offerWebpage") (Printf.sprintf "http://www.Vendor%d.com/Offer%d/" v o);
    link s (dc ^ "publisher") (vendor v); typed s (dc ^ "date") (date g) (xsd ^ "date")
  done;
  for r = 0 to persons - 1 do
    let s = person r in
    link s rdf_type (foaf ^ "Person"); str s (foaf ^ "name") (text g 2); str s (foaf ^ "mbox_sha1sum") (Printf.sprintf "%040x" (rand g 0 0x3FFFFFFF));
    link s (bsbm ^ "country") (country countries.(rand g 0 9)); typed s (dc ^ "date") (date g) (xsd ^ "date")
  done;
  for r = 0 to (10 * n) - 1 do
    let s = review r in
    link s rdf_type (rev ^ "Review"); link s (bsbm ^ "reviewFor") (product (rand g 0 (n - 1))); link s (rev ^ "reviewer") (person (rand g 0 (persons - 1)));
    typed s (bsbm ^ "reviewDate") (datetime g) (xsd ^ "dateTime"); str s (dc ^ "title") (text g 4);
    lang s (rev ^ "text") (text g 30) (match rand g 0 2 with 0 -> "en" | 1 -> "de" | _ -> "fr");
    for j = 1 to 4 do if rand g 0 3 > 0 then int s (Printf.sprintf "%srating%d" bsbm j) (rand g 1 10) done;
    typed s (dc ^ "date") (date g) (xsd ^ "date")
  done;
  print_string (Buffer.contents b)

(* ---- the queries: explore 1-5, 7-12 (BSBM 3.1 has no query 6 in its explore mix), updates 1-2 ---- *)

let prefixes =
  String.concat "\n"
    [ "PREFIX bsbm-inst: <" ^ inst ^ ">"; "PREFIX bsbm: <" ^ bsbm ^ ">"; "PREFIX rdfs: <" ^ rdfs ^ ">"; "PREFIX rdf: <http://www.w3.org/1999/02/22-rdf-syntax-ns#>";
      "PREFIX dc: <" ^ dc ^ ">"; "PREFIX rev: <" ^ rev ^ ">"; "PREFIX foaf: <" ^ foaf ^ ">"; "PREFIX xsd: <" ^ xsd ^ ">"; "" ]

let queries n seed dir k =
  let g = { st = seed + 7 } in
  let _, vendors, _, features, leaves = sizes n in
  let i x = "<" ^ x ^ ">" in
  (* a type (a leaf, or its parent) and features of that leaf, so that the queries meet products *)
  let leaf = ref 0 in
  let pt () = leaf := rand g 0 (leaves - 1); i (ptype (if rand g 0 1 = 0 then leaf_type leaves !leaf else leaf_parent leaves !leaf)) in
  let pf () =
    let own = List.filter (fun f -> f mod leaves = !leaf) (List.init features (fun f -> f + 1)) in
    i (feature (match own with [] -> 1 | l -> List.nth l (rand g 0 (List.length l - 1))))
  in
  let pr () = i (product (rand g 0 (n - 1))) in
  let of_ () = let o = rand g 0 ((20 * n) - 1) in i (offer (o mod vendors) o) in
  let rv () = i (review (rand g 0 ((10 * n) - 1))) in
  let write name body = Out_channel.with_open_bin (Filename.concat dir name) (fun oc -> output_string oc (prefixes ^ body)) in
  let now = "\"2008-06-20T00:00:00\"^^xsd:dateTime" in
  for j = 1 to k do
    let w q body = write (Printf.sprintf "q%d-%d.rq" q j) body in
    w 1 (Printf.sprintf "SELECT DISTINCT ?product ?label WHERE { ?product rdfs:label ?label . ?product a %s . ?product bsbm:productFeature %s . ?product bsbm:productFeature %s . ?product bsbm:productPropertyNumeric1 ?value1 . FILTER (?value1 > %d) } ORDER BY ?label LIMIT 10" (pt ()) (pf ()) (pf ()) (rand g 1 500));
    let p = pr () in
    w 2 (Printf.sprintf "SELECT ?label ?comment ?producer ?productFeature ?propertyTextual1 ?propertyTextual2 ?propertyTextual3 ?propertyNumeric1 ?propertyNumeric2 ?propertyTextual4 ?propertyTextual5 ?propertyNumeric4 WHERE { %s rdfs:label ?label . %s rdfs:comment ?comment . %s bsbm:producer ?p . ?p rdfs:label ?producer . %s dc:publisher ?p . %s bsbm:productFeature ?f . ?f rdfs:label ?productFeature . %s bsbm:productPropertyTextual1 ?propertyTextual1 . %s bsbm:productPropertyTextual2 ?propertyTextual2 . %s bsbm:productPropertyTextual3 ?propertyTextual3 . %s bsbm:productPropertyNumeric1 ?propertyNumeric1 . %s bsbm:productPropertyNumeric2 ?propertyNumeric2 . OPTIONAL { %s bsbm:productPropertyTextual4 ?propertyTextual4 } OPTIONAL { %s bsbm:productPropertyTextual5 ?propertyTextual5 } OPTIONAL { %s bsbm:productPropertyNumeric4 ?propertyNumeric4 } }" p p p p p p p p p p p p p);
    w 3 (Printf.sprintf "SELECT ?product ?label WHERE { ?product rdfs:label ?label . ?product a %s . ?product bsbm:productFeature %s . ?product bsbm:productPropertyNumeric1 ?p1 . FILTER ( ?p1 > %d ) ?product bsbm:productPropertyNumeric3 ?p3 . FILTER (?p3 < %d ) OPTIONAL { ?product bsbm:productFeature %s . ?product rdfs:label ?testVar } FILTER (!bound(?testVar)) } ORDER BY ?label LIMIT 10" (pt ()) (pf ()) (rand g 1 500) (rand g 1500 2000) (pf ()));
    let t = pt () in
    w 4 (Printf.sprintf "SELECT DISTINCT ?product ?label ?propertyTextual WHERE { { ?product rdfs:label ?label . ?product rdf:type %s . ?product bsbm:productFeature %s . ?product bsbm:productFeature %s . ?product bsbm:productPropertyTextual1 ?propertyTextual . ?product bsbm:productPropertyNumeric1 ?p1 . FILTER ( ?p1 > %d ) } UNION { ?product rdfs:label ?label . ?product rdf:type %s . ?product bsbm:productFeature %s . ?product bsbm:productFeature %s . ?product bsbm:productPropertyTextual1 ?propertyTextual . ?product bsbm:productPropertyNumeric2 ?p2 . FILTER ( ?p2 > %d ) } } ORDER BY ?label OFFSET 5 LIMIT 10" t (pf ()) (pf ()) (rand g 1 500) t (pf ()) (pf ()) (rand g 1 500));
    let p = pr () in
    w 5 (Printf.sprintf "SELECT DISTINCT ?product ?productLabel WHERE { ?product rdfs:label ?productLabel . FILTER (%s != ?product) %s bsbm:productFeature ?prodFeature . ?product bsbm:productFeature ?prodFeature . %s bsbm:productPropertyNumeric1 ?origProperty1 . ?product bsbm:productPropertyNumeric1 ?simProperty1 . FILTER (?simProperty1 < (?origProperty1 + 120) && ?simProperty1 > (?origProperty1 - 120)) %s bsbm:productPropertyNumeric2 ?origProperty2 . ?product bsbm:productPropertyNumeric2 ?simProperty2 . FILTER (?simProperty2 < (?origProperty2 + 170) && ?simProperty2 > (?origProperty2 - 170)) } ORDER BY ?productLabel LIMIT 5" p p p p);
    let p = pr () in
    w 7 (Printf.sprintf "SELECT ?productLabel ?offer ?price ?vendor ?vendorTitle ?review ?revTitle ?reviewer ?revName ?rating1 ?rating2 WHERE { %s rdfs:label ?productLabel . OPTIONAL { ?offer bsbm:product %s . ?offer bsbm:price ?price . ?offer bsbm:vendor ?vendor . ?vendor rdfs:label ?vendorTitle . ?vendor bsbm:country <http://downlode.org/rdf/iso-3166/countries#DE> . ?offer dc:publisher ?vendor . ?offer bsbm:validTo ?date . FILTER (?date > %s ) } OPTIONAL { ?review bsbm:reviewFor %s . ?review rev:reviewer ?reviewer . ?reviewer foaf:name ?revName . ?review dc:title ?revTitle . OPTIONAL { ?review bsbm:rating1 ?rating1 . } OPTIONAL { ?review bsbm:rating2 ?rating2 . } } }" p p now p);
    w 8 (Printf.sprintf "SELECT ?title ?text ?reviewDate ?reviewer ?reviewerName ?rating1 ?rating2 ?rating3 ?rating4 WHERE { ?review bsbm:reviewFor %s . ?review dc:title ?title . ?review rev:text ?text . FILTER langMatches( lang(?text), \"EN\" ) ?review bsbm:reviewDate ?reviewDate . ?review rev:reviewer ?reviewer . ?reviewer foaf:name ?reviewerName . OPTIONAL { ?review bsbm:rating1 ?rating1 . } OPTIONAL { ?review bsbm:rating2 ?rating2 . } OPTIONAL { ?review bsbm:rating3 ?rating3 . } OPTIONAL { ?review bsbm:rating4 ?rating4 . } } ORDER BY DESC(?reviewDate) LIMIT 20" (pr ()));
    w 9 (Printf.sprintf "DESCRIBE ?x WHERE { %s rev:reviewer ?x }" (rv ()));
    w 10 (Printf.sprintf "SELECT DISTINCT ?offer ?price WHERE { ?offer bsbm:product %s . ?offer bsbm:vendor ?vendor . ?offer dc:publisher ?vendor . ?vendor bsbm:country <http://downlode.org/rdf/iso-3166/countries#US> . ?offer bsbm:deliveryDays ?deliveryDays . FILTER (?deliveryDays <= 3) ?offer bsbm:price ?price . ?offer bsbm:validTo ?date . FILTER (?date > %s ) } ORDER BY xsd:double(str(?price)) LIMIT 10" (pr ()) now);
    let o = of_ () in
    w 11 (Printf.sprintf "SELECT ?property ?hasValue ?isValueOf WHERE { { %s ?property ?hasValue } UNION { ?isValueOf ?property %s } }" o o);
    let o = of_ () in
    w 12 (Printf.sprintf "CONSTRUCT { %s bsbm:product ?productURI . ?productURI rdfs:label ?productlabel . %s bsbm:vendor ?vendorURI . ?vendorURI rdfs:label ?vendorname . ?vendorURI foaf:homepage ?vendorhomepage . %s bsbm:offerWebpage ?offerURL . %s bsbm:price ?price . %s bsbm:deliveryDays ?deliveryDays . %s bsbm:validTo ?validTo } WHERE { %s bsbm:product ?productURI . ?productURI rdfs:label ?productlabel . %s bsbm:vendor ?vendorURI . ?vendorURI rdfs:label ?vendorname . ?vendorURI foaf:homepage ?vendorhomepage . %s bsbm:offerWebpage ?offerURL . %s bsbm:price ?price . %s bsbm:deliveryDays ?deliveryDays . %s bsbm:validTo ?validTo }" o o o o o o o o o o o o);
    (* the update mix: a new offer (INSERT DATA), an offer deleted (DELETE WHERE) *)
    let v = rand g 0 (vendors - 1) and no = (20 * n) + (1000 * j) + rand g 0 999 in
    let ns = i (offer v no) in
    write (Printf.sprintf "u1-%d.ru" j)
      (Printf.sprintf "INSERT DATA { %s a bsbm:Offer ; bsbm:product %s ; bsbm:vendor %s ; bsbm:price \"%d.99\"^^bsbm:USD ; bsbm:validFrom \"2008-06-01T00:00:00\"^^xsd:dateTime ; bsbm:validTo \"2008-09-01T00:00:00\"^^xsd:dateTime ; bsbm:deliveryDays %d ; bsbm:offerWebpage <http://www.Vendor%d.com/Offer%d/> ; dc:publisher %s ; dc:date \"2008-06-01\"^^xsd:date }"
         ns (pr ()) (i (vendor v)) (rand g 5 999) (rand g 1 21) v no (i (vendor v)));
    write (Printf.sprintf "u2-%d.ru" j) (Printf.sprintf "DELETE WHERE { %s ?p ?o }" (of_ ()))
  done

let () =
  let n = int_of_string Sys.argv.(1) in
  let seed = if Array.length Sys.argv > 2 then int_of_string Sys.argv.(2) else 88172645463325252 in
  if Array.length Sys.argv > 5 && Sys.argv.(3) = "--queries" then queries n seed Sys.argv.(4) (int_of_string Sys.argv.(5)) else data n seed
