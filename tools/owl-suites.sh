#!/bin/sh
# The outside suites of OWL 2's syntaxes, at the versions Cepheus' counts were taken at, into DIR:
#   DIR/elk-main                 github.com/liveontologies/elk-reasoner (Apache-2.0): its test inputs, in the
#                                functional syntax, with ELK's expected taxonomies
#   DIR/owl2-tests/all.rdf       the W3C OWL 2 test cases, the approved ones (W3C Software and Document License)
#   DIR/owl2-primer/primer.html  the W3C OWL 2 Primer (Second Edition, 2012), its examples in each syntax
# then run them: _build/default/test/owl_syntax_suite.exe DIR (tools/test.sh does when OWL_SUITES names DIR).
#   tools/owl-suites.sh DIR
set -e
dir=$1
[ -n "$dir" ] || { echo "usage: tools/owl-suites.sh DIR" >&2; exit 2; }
mkdir -p "$dir/owl2-tests" "$dir/owl2-primer"
if [ ! -d "$dir/elk-main/.git" ]; then git init -q "$dir/elk-main"; git -C "$dir/elk-main" remote add origin https://github.com/liveontologies/elk-reasoner; fi
git -C "$dir/elk-main" fetch -q --depth 1 origin cc556787886e1ace3ccfef3423dd2a727de91053
git -C "$dir/elk-main" checkout -q --detach FETCH_HEAD
echo "elk-main at $(git -C "$dir/elk-main" rev-parse HEAD)"
fetch() {  # file url sha256
  curl -sSfL --max-time 120 -o "$dir/$1" "$2"
  echo "$3  $dir/$1" | sha256sum -c --quiet || { echo "$1: not the version the counts were taken at" >&2; exit 1; }
  echo "$1 from $2"
}
fetch owl2-tests/all.rdf https://www.w3.org/2009/11/owl-test/approved/all.rdf 6236dab71c2264903131042808e79e4aa41afab528f7cf6e633d2e3926b89b04
fetch owl2-primer/primer.html https://www.w3.org/TR/2012/REC-owl2-primer-20121211/ e64c94d2900e24142940cd45126651082f8e9a23e23396899f39ce4be9543630
