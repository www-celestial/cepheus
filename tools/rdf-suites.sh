#!/bin/sh
# The W3C's test suites of the RDF syntaxes, at the commits Cepheus' counts were taken at, into DIR:
#   DIR/rdf-tests     github.com/w3c/rdf-tests (rdf/rdf11: N-Triples, N-Quads, Turtle, TriG, RDF/XML)
#   DIR/json-ld-api   github.com/w3c/json-ld-api (tests/toRdf)
# then run them: _build/default/test/rdf_suite.exe DIR (tools/test.sh does when RDF_SUITES names DIR).
#   tools/rdf-suites.sh DIR
set -e
dir=$1
[ -n "$dir" ] || { echo "usage: tools/rdf-suites.sh DIR" >&2; exit 2; }
mkdir -p "$dir"
fetch() {  # name url commit
  if [ ! -d "$dir/$1/.git" ]; then git init -q "$dir/$1"; git -C "$dir/$1" remote add origin "$2"; fi
  git -C "$dir/$1" fetch -q --depth 1 origin "$3"
  git -C "$dir/$1" checkout -q --detach FETCH_HEAD
  echo "$1 at $(git -C "$dir/$1" rev-parse HEAD)"
}
fetch rdf-tests https://github.com/w3c/rdf-tests 3cbb83bd6d325bcddb1e2496037adb770a9cd769
fetch json-ld-api https://github.com/w3c/json-ld-api fd4f7eb41f679fb73a54923143c473c3a1d06093
