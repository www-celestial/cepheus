(* LUBM-shaped data as N-Triples, for the RDF benchmarks: N universities generated from the published ranges of the
   UBA generator (Guo, Pan, Heflin 2005), with UBA's IRIs (http://www.DepartmentD.UniversityU.edu/FullProfessorI ...)
   and its univ-bench vocabulary, so that LUBM's queries name the same things; the same ranges as bench/reason.ml. It
   is not the official UBA output (its random draws differ).

     lubm_nt.exe N [SEED] > lubmN.nt *)

let ub = "http://swat.cse.lehigh.edu/onto/univ-bench.owl#"
let rdf_type = "http://www.w3.org/1999/02/22-rdf-syntax-ns#type"

type gen = { mutable st : int }

let rand g lo hi =
  let x = g.st in
  let x = x lxor ((x lsl 13) land 0x7FFFFFFFFFFFFFFF) in
  let x = x lxor (x lsr 7) in
  let x = x lxor ((x lsl 17) land 0x7FFFFFFFFFFFFFFF) in
  g.st <- x;
  lo + ((x land 0x3FFFFFFF) mod (hi - lo + 1))

let b = Buffer.create (1 lsl 20)
let flush () = if Buffer.length b > (1 lsl 20) - 4096 then (print_string (Buffer.contents b); Buffer.clear b)

let iri s = Buffer.add_char b '<'; Buffer.add_string b s; Buffer.add_char b '>'
let link s p o = iri s; Buffer.add_char b ' '; iri (ub ^ p); Buffer.add_char b ' '; iri o; Buffer.add_string b " .\n"; flush ()
let typ s c = iri s; Buffer.add_char b ' '; iri rdf_type; Buffer.add_char b ' '; iri (ub ^ c); Buffer.add_string b " .\n"; flush ()
let lit s p v = iri s; Buffer.add_char b ' '; iri (ub ^ p); Buffer.add_string b " \""; Buffer.add_string b v; Buffer.add_string b "\" .\n"; flush ()

let univ u = Printf.sprintf "http://www.University%d.edu" u

let university g u =
  let un = univ u in
  typ un "University";
  lit un "name" (Printf.sprintf "University%d" u);
  for d = 0 to rand g 15 25 - 1 do
    let dn = Printf.sprintf "http://www.Department%d.University%d.edu" d u in
    let dom = Printf.sprintf "Department%d.University%d.edu" d u in
    typ dn "Department";
    lit dn "name" (Printf.sprintf "Department%d" d);
    link dn "subOrganizationOf" un;
    for r = 0 to rand g 10 20 - 1 do
      let rg = Printf.sprintf "%s/ResearchGroup%d" dn r in
      typ rg "ResearchGroup"; link rg "subOrganizationOf" dn
    done;
    let courses = ref [] and gcourses = ref [] and profs = ref [] and nf = ref 0 and nc = ref 0 and ngc = ref 0 in
    let faculty kind i (lo, hi) =
      let f = Printf.sprintf "%s/%s%d" dn kind i in
      incr nf;
      typ f kind;
      lit f "name" (Printf.sprintf "%s%d" kind i);
      lit f "emailAddress" (Printf.sprintf "%s%d@%s" kind i dom);
      lit f "telephone" "xxx-xxx-xxxx";
      link f "worksFor" dn;
      link f "undergraduateDegreeFrom" (univ (rand g 0 999));
      link f "mastersDegreeFrom" (univ (rand g 0 999));
      link f "doctoralDegreeFrom" (univ (rand g 0 999));
      if kind <> "Lecturer" then (lit f "researchInterest" (Printf.sprintf "Research%d" (rand g 0 29)); profs := f :: !profs);
      for _ = 1 to rand g 1 2 do
        let c = Printf.sprintf "%s/Course%d" dn !nc in
        incr nc; typ c "Course"; lit c "name" (Printf.sprintf "Course%d" (!nc - 1)); link f "teacherOf" c; courses := c :: !courses
      done;
      for _ = 1 to rand g 1 2 do
        let c = Printf.sprintf "%s/GraduateCourse%d" dn !ngc in
        incr ngc; typ c "GraduateCourse"; lit c "name" (Printf.sprintf "GraduateCourse%d" (!ngc - 1)); link f "teacherOf" c; gcourses := c :: !gcourses
      done;
      for j = 0 to rand g lo hi - 1 do
        let pb = Printf.sprintf "%s/Publication%d" f j in
        typ pb "Publication"; lit pb "name" (Printf.sprintf "Publication%d" j); link pb "publicationAuthor" f
      done;
      f
    in
    let fulls = List.init (rand g 7 10) (fun i -> faculty "FullProfessor" i (15, 20)) in
    link (List.hd fulls) "headOf" dn;
    for i = 0 to rand g 10 14 - 1 do ignore (faculty "AssociateProfessor" i (10, 18)) done;
    for i = 0 to rand g 8 11 - 1 do ignore (faculty "AssistantProfessor" i (5, 10)) done;
    for i = 0 to rand g 5 7 - 1 do ignore (faculty "Lecturer" i (0, 5)) done;
    let courses = Array.of_list !courses and gcourses = Array.of_list !gcourses and profs = Array.of_list !profs in
    let pick a = a.(rand g 0 (Array.length a - 1)) in
    let student kind i =
      let s = Printf.sprintf "%s/%s%d" dn kind i in
      typ s kind;
      lit s "name" (Printf.sprintf "%s%d" kind i);
      lit s "emailAddress" (Printf.sprintf "%s%d@%s" kind i dom);
      lit s "telephone" "xxx-xxx-xxxx";
      link s "memberOf" dn;
      s
    in
    for i = 0 to (!nf * rand g 8 14) - 1 do
      let s = student "UndergraduateStudent" i in
      for _ = 1 to rand g 2 4 do link s "takesCourse" (pick courses) done;
      if rand g 1 5 = 1 then link s "advisor" (pick profs)
    done;
    for i = 0 to (!nf * rand g 3 4) - 1 do
      let s = student "GraduateStudent" i in
      link s "undergraduateDegreeFrom" (univ (rand g 0 999));
      for _ = 1 to rand g 1 3 do link s "takesCourse" (pick gcourses) done;
      link s "advisor" (pick profs);
      if rand g 1 4 = 1 then link s "teachingAssistantOf" (pick courses);
      if rand g 1 3 = 1 then typ s "ResearchAssistant"
    done
  done

let () =
  let n = int_of_string Sys.argv.(1) in
  let seed = if Array.length Sys.argv > 2 then int_of_string Sys.argv.(2) else 0 in
  let g = { st = 0x2545F4914F6CDD1D lxor (seed + 1) } in
  for u = 0 to n - 1 do university g u done;
  print_string (Buffer.contents b)
