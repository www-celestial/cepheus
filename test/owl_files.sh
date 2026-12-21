#!/bin/sh
# OWL files with cepheus load, as Protégé saves them: one document in RDF/XML, OWL/XML and the functional syntax, each
# as .owl (its syntax read from its first 4 KiB), OWL/XML gzipped (.owl.gz), as .owx and as .ofn, and with --format
# owl and owx on names that say nothing: every load gives the same facts, dumped as N-Triples; and dumped in the
# functional syntax and in OWL/XML, loaded again.
#   test/owl_files.sh DIR        DIR: a new folder
set -e
dir=$1
here=$(cd "$(dirname "$0")/.." && pwd)
cepheus=$here/_build/default/bin/main.exe
mkdir -p "$dir"
cd "$dir"
cat > rdfxml.owl <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE rdf:RDF [ <!ENTITY owl "http://www.w3.org/2002/07/owl#"> ]>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:rdfs="http://www.w3.org/2000/01/rdf-schema#" xmlns:owl="&owl;">
  <owl:Ontology rdf:about="http://ex.org/o"/>
  <owl:Class rdf:about="http://ex.org/écran">
    <rdfs:subClassOf rdf:resource="http://ex.org/Thing"/>
    <rdfs:label xml:lang="fr">Écran</rdfs:label>
  </owl:Class>
</rdf:RDF>
EOF
cat > owlxml.owl <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE Ontology [ <!ENTITY owl "http://www.w3.org/2002/07/owl#"> ]>
<Ontology xmlns="&owl;" xml:base="http://ex.org/" ontologyIRI="http://ex.org/o">
  <Prefix name="" IRI="http://ex.org/"/>
  <Declaration><Class IRI="écran"/></Declaration>
  <SubClassOf><Class abbreviatedIRI=":écran"/><Class IRI="Thing"/></SubClassOf>
  <AnnotationAssertion>
    <AnnotationProperty abbreviatedIRI="rdfs:label"/>
    <IRI>écran</IRI>
    <Literal xml:lang="fr">Écran</Literal>
  </AnnotationAssertion>
</Ontology>
EOF
cat > functional.owl <<'EOF'
# saved as .owl in the functional syntax
Prefix(:=<http://ex.org/>)
Ontology(<http://ex.org/o>
  Declaration(Class(:écran))
  SubClassOf(:écran :Thing)
  AnnotationAssertion(rdfs:label :écran "Écran"@fr)
)
EOF
gzip -c owlxml.owl > gzipped.owl.gz
cp owlxml.owl named.owx
cp functional.owl named.ofn
cp functional.owl functional.txt
cp owlxml.owl owlxml.txt
load() {  # name, then cepheus load's arguments
  name=$1
  shift
  "$cepheus" load "db-$name" "$@" --quiet
  "$cepheus" dump "db-$name" --format nt 2> /dev/null | sort > "$name.nt"
}
load rdfxml rdfxml.owl
load owlxml owlxml.owl
load functional functional.owl
load gzipped gzipped.owl.gz
load owx named.owx
load ofn named.ofn
load format-owl functional.txt --format owl
load format-owx owlxml.txt --format owx
cat > want.nt <<'EOF'
<http://ex.org/o> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/2002/07/owl#Ontology> .
<http://ex.org/écran> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/2002/07/owl#Class> .
<http://ex.org/écran> <http://www.w3.org/2000/01/rdf-schema#label> "Écran"@fr .
<http://ex.org/écran> <http://www.w3.org/2000/01/rdf-schema#subClassOf> <http://ex.org/Thing> .
EOF
sort want.nt > want.sorted
for name in rdfxml owlxml functional gzipped owx ofn format-owl format-owx; do
  cmp -s "$name.nt" want.sorted || { echo "owl files: $name gives:"; cat "$name.nt"; exit 1; }
done
# the functional syntax written back (cepheus dump --format ofn), and loaded again: the same facts, and the class
# :Thing declared as its use says (OWL 2 DL declares every class)
"$cepheus" dump db-rdfxml --format ofn > back.ofn 2> /dev/null
grep -q "^Declaration(Class(:Thing))$" back.ofn || { echo "owl files: dump --format ofn wrote:"; cat back.ofn; exit 1; }
load back back.ofn
{ cat want.nt; echo "<http://ex.org/Thing> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/2002/07/owl#Class> ."; } | sort > back.sorted
cmp -s back.nt back.sorted || { echo "owl files: back.ofn loaded gives:"; cat back.nt; exit 1; }
# and in OWL/XML (cepheus dump --format owx), as Protégé saves it: the same
"$cepheus" dump db-rdfxml --format owx > back.owx 2> /dev/null
grep -q '<Class abbreviatedIRI=":Thing"/>' back.owx || { echo "owl files: dump --format owx wrote:"; cat back.owx; exit 1; }
load backowx back.owx
cmp -s backowx.nt back.sorted || { echo "owl files: back.owx loaded gives:"; cat backowx.nt; exit 1; }
# a functional document read as RDF/XML: refused with its line and column, as before (--format xml)
if "$cepheus" load db-wrong functional.owl --format xml --quiet 2> wrong.txt; then echo "owl files: --format xml read a functional file"; exit 1; fi
grep -q "line 1" wrong.txt || { echo "owl files: --format xml:"; cat wrong.txt; exit 1; }
echo "owl files: .owl in RDF/XML, OWL/XML and functional (and gzipped), .owx, .ofn, --format owl and owx: the same 4 facts; dump --format ofn and owx load again"
