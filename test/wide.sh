#!/bin/sh
# Thing numbers past 2^31 - 1 across binaries. A database made by a binary from before the wide numbers (OLD: main's)
# opens in this one (NEW), the same triples; pushed past 2^31 - 1 (test/wide.exe --push: its meta file of format 2,
# its runs of format 12), OLD refuses it at its first read and changes no file, and NEW reads it whole.
#   test/wide.sh OLD NEW WIDE TMP   (NEW: _build/default/bin/main.exe, WIDE: _build/default/test/wide.exe)
set -eu
old=$1 new=$2 wide=$3
tmp=$(mktemp -d "$4/wide.XXXXXX")
trap 'rm -r "$tmp"' EXIT
db=$tmp/db
fail() { echo "FAIL $*"; exit 1; }
cat > "$tmp/a.nt" <<'EOF'
<http://example.org/ada> <http://example.org/name> "Ada" .
<http://example.org/ada> <http://example.org/knows> <http://example.org/bob> .
<http://example.org/bob> <http://example.org/name> "Bob" .
<http://example.org/bob> <http://example.org/age> "36"^^<http://www.w3.org/2001/XMLSchema#integer> .
EOF
"$old" load "$db" "$tmp/a.nt" --quiet
"$old" dump "$db" --format nt | sort > "$tmp/old.nt"
[ -s "$tmp/old.nt" ] || fail "OLD dumps nothing"
"$new" dump "$db" --format nt | sort > "$tmp/new.nt"
cmp -s "$tmp/old.nt" "$tmp/new.nt" || fail "NEW does not read the triples OLD wrote"
echo "ok: a database OLD made, read by NEW: the same $(wc -l < "$tmp/old.nt") triples"
"$new" verify "$db" > /dev/null || fail "NEW: verify"
"$wide" --push "$db"
image() { find "$1" -type f | sort | xargs sha256sum; }
before=$(image "$db")
for cmd in dump verify; do
  if out=$("$old" $cmd "$db" 2>&1); then fail "OLD $cmd opened the wide database"; fi
  echo "$out" | grep -q "cepheus is not a Cepheus database file" || fail "OLD $cmd: $out"
done
[ "$before" = "$(image "$db")" ] || fail "OLD changed a file of the wide database"
echo "ok: OLD refuses the wide database, no file changed: $(echo "$out" | grep -m 1 "not a Cepheus")"
"$new" verify "$db" > /dev/null || fail "NEW: verify after the push"
"$new" dump "$db" --format nt | sort > "$tmp/after.nt"
[ -z "$(comm -23 "$tmp/old.nt" "$tmp/after.nt")" ] || fail "NEW: a triple is lost after the push"
echo "ok: NEW reads the wide database, verified, the triples whole"
