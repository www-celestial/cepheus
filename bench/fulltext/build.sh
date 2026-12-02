#!/bin/sh
# Build a side's index of the corpus and check it: one side at a time, on a bench lane (held for the whole command).
#   build.sh SIDE...        for each side: giant.sh load SIDE DOCS IDX/SIDE (its figures), its nDCG@10 on the judged
#                           queries, one pass of each kind (WARM=0: a check that every kind runs and how many queries
#                           find something, not a timing; pg: pg-match's pass too), then the index deleted unless KEEP=1
# Environment: LANE_LOCK, LANE_CPUS (required; NOLANE=1: no lane, not pinned, for a smoke test); FT (~/.cache/fulltext);
# DOCS (FT/corpus/docs.jsonl); IDX (FT/idx); Q (FT/queries); QREL (FT/corpus/qrels.tsv); OUT (FT/builds/DATE); KEEP;
# KINDS as run.sh. Every line printed also goes to OUT/build.txt.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
FT=${FT:-$HOME/.cache/fulltext}
DOCS=${DOCS:-$FT/corpus/docs.jsonl}; IDX=${IDX:-$FT/idx}; Q=${Q:-$FT/queries}; QREL=${QREL:-$FT/corpus/qrels.tsv}
OUT=${OUT:-$FT/builds/$(date +%Y%m%d-%H%M%S)}
KINDS=${KINDS:-term and phrase prefix fuzzy term-filter and-filter judged}
[ $# -gt 0 ] || { sed -n '2,9p' "$0"; exit 2; }
mkdir -p "$OUT"
if [ -z "${NOLANE:-}" ]; then
  LANE_SOURCED=1 . "$here/lane.sh"
  lane_take "build $*" || exit 1
fi
cur=
cleanup() {
  [ -n "$cur" ] && sh "$here/giant.sh" stop "$cur" "$IDX/$cur" 2> /dev/null || true
  [ -z "${NOLANE:-}" ] && lane_free
  return 0
}
trap cleanup EXIT INT TERM
say() { echo "$*" | tee -a "$OUT/build.txt"; }
for s in "$@"; do
  say "== $s on CPUs ${LANE_CPUS:-unpinned}, $(wc -l < "$DOCS") documents of $DOCS, $(date +%H:%M:%S)"
  if ! sh "$here/giant.sh" load "$s" "$DOCS" "$IDX/$s" > "$OUT/$s.load" 2> "$OUT/$s.load.err"; then
    say "$s: the load failed (exit $?), see $OUT/$s.load.err"; grep -v '^$' "$OUT/$s.load" | tee -a "$OUT/build.txt"
    [ -n "${KEEP:-}" ] || rm -rf "$IDX/$s"; continue
  fi
  grep -v '^$' "$OUT/$s.load" | tee -a "$OUT/build.txt"
  cur=$s; sh "$here/giant.sh" start "$s" "$IDX/$s"
  runs=$s; [ "$s" = pg ] && runs="pg pg-match"
  for r in $runs; do
    mkdir -p "$OUT/$r"
    for k in $KINDS; do
      WARM=0 sh "$here/giant.sh" run "$r" "$IDX/$s" "$Q/$k.tsv" "$OUT/$r/$k.tsv" 2>> "$OUT/$r.run.err"
      say "$(python3 -I "$here/stats.py" medians 1 "$r" "$k" "$OUT/$r/$k.tsv" | awk -F'\t' '$4 == "all" {printf "%s %s: %s of %s queries with hits, median %s us (one cold pass)", $2, $3, $8, $7, $5}')"
    done
    [ -s "$OUT/$r/judged.tsv" ] && say "$r $(python3 -I "$here/ndcg.py" "$QREL" "$Q/judged.tsv" "$OUT/$r/judged.tsv")"
  done
  sh "$here/giant.sh" stop "$s" "$IDX/$s"; cur=
  [ -n "${KEEP:-}" ] || rm -rf "$IDX/$s"
done
say "build.sh: done $(date +%H:%M:%S); outputs in $OUT"
