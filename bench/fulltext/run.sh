#!/bin/sh
# The full-text benchmarks: two or more sides on one bench lane, alternated round by round.
#   run.sh ROUNDS SIDE...          e.g. run.sh 21 cepheus lucene
# A round runs every kind once on each side; the order of the sides rotates each round (two sides: A B, then B A, ...),
# so neither always runs first. Each side's server (if any) starts once before the rounds and stops after; its index
# is built beforehand (giant.sh load SIDE DOCS IDX/SIDE). Writes into OUT:
#   rounds.tsv    a line per round, side, kind and language: the median and p90 latency of the round's queries
#   summary.txt   stats.py summary: the median of the rounds' medians, [min, max], 95 % interval, U test
#   ndcg.txt      each side's nDCG@10 on the judged queries (first round)
#   r1/, rN/      the first and last rounds' outputs (SIDE/KIND.tsv); same.txt: whether their hits are the same
# Environment: LANE_LOCK and LANE_CPUS (the lane's file and CPUs; required, the lane is held for the whole run, every
# process pinned to its CPUs; NOLANE=1: a smoke test, no lane, not pinned); FT (~/.cache/fulltext); IDX (FT/idx; side
# S's index in IDX/S, pg-match uses IDX/pg); Q (FT/queries); QREL (FT/corpus/qrels.tsv); OUT (FT/runs/DATE);
# KINDS (default "term and phrase prefix fuzzy term-filter and-filter judged"); WARM (1).
# The Cepheus side is giant.sh's hook: CEPHEUS_RUN (and CEPHEUS_START, CEPHEUS_STOP for a server), e.g.
#   CEPHEUS_RUN="/path/to/cepheus-ft run" run.sh 21 cepheus lucene
# runs  /path/to/cepheus-ft run IDX/cepheus Q/KIND.tsv OUT/rR/cepheus/KIND.tsv  for each kind, KIND and WARM set.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
FT=${FT:-$HOME/.cache/fulltext}
IDX=${IDX:-$FT/idx}; Q=${Q:-$FT/queries}; QREL=${QREL:-$FT/corpus/qrels.tsv}
OUT=${OUT:-$FT/runs/$(date +%Y%m%d-%H%M%S)}
KINDS=${KINDS:-term and phrase prefix fuzzy term-filter and-filter judged}
rounds=$1; shift
sides="$*"
[ -n "$sides" ] || { sed -n '2,20p' "$0"; exit 2; }
mkdir -p "$OUT"
idx_of() { case "$1" in pg-match) echo "$IDX/pg" ;; *) echo "$IDX/$1" ;; esac; }
srv_of() { case "$1" in pg|pg-match) echo pg ;; meili|cepheus) echo "$1" ;; *) echo ;; esac; }

if [ -z "${NOLANE:-}" ]; then
  LANE_SOURCED=1 . "$here/lane.sh"
  lane_take "run $sides" || exit 1
fi
started=
cleanup() {
  for s in $started; do sh "$here/giant.sh" stop "$s" "$(idx_of "$s")" || true; done
  [ -z "${NOLANE:-}" ] && lane_free
  return 0
}
trap cleanup EXIT INT TERM
for s in $sides; do
  v=$(srv_of "$s")
  if [ -n "$v" ] && ! echo " $started " | grep -q " $v "; then
    sh "$here/giant.sh" start "$v" "$(idx_of "$s")"; started="$started $v"
  fi
done

printf 'round\tside\tkind\tlang\tmedian_us\tp90_us\tqueries\twith_hits\n' > "$OUT/rounds.tsv"
{ echo "run.sh $rounds $sides on CPUs ${LANE_CPUS:-unpinned}, $(date), load $(cut -d' ' -f1-3 /proc/loadavg)"; } > "$OUT/info.txt"
n=$(echo $sides | wc -w)
r=1
while [ "$r" -le "$rounds" ]; do
  # the order of this round: the sides rotated by r - 1
  order=$(echo $sides | tr ' ' '\n' | awk -v k=$(( (r - 1) % n )) -v n="$n" '{a[NR - 1] = $0} END {for (i = 0; i < n; i++) print a[(i + k) % n]}')
  for s in $order; do
    d="$OUT/r$r/$s"; mkdir -p "$d"
    for k in $KINDS; do
      sh "$here/giant.sh" run "$s" "$(idx_of "$s")" "$Q/$k.tsv" "$d/$k.tsv" 2>> "$OUT/stderr.txt"
      python3 -I "$here/stats.py" medians "$r" "$s" "$k" "$d/$k.tsv" >> "$OUT/rounds.tsv"
    done
  done
  # keep the first and the last rounds' outputs only
  [ "$r" -gt 2 ] && rm -rf "$OUT/r$((r - 1))"
  echo "round $r of $rounds done $(date +%H:%M:%S), load $(cut -d' ' -f1 /proc/loadavg)" >> "$OUT/info.txt"
  r=$((r + 1))
done
last=$rounds
: > "$OUT/same.txt"
for s in $sides; do for k in $KINDS; do
  if [ "$last" -gt 1 ]; then
    a=$(cut -f1-3 "$OUT/r1/$s/$k.tsv" | md5sum | cut -c1-8); b=$(cut -f1-3 "$OUT/r$last/$s/$k.tsv" | md5sum | cut -c1-8)
    echo "$s $k first and last rounds: $( [ "$a" = "$b" ] && echo same hits || echo DIFFERENT hits)" >> "$OUT/same.txt"
  fi
done; done
python3 -I "$here/stats.py" summary "$OUT/rounds.tsv" > "$OUT/summary.txt"
: > "$OUT/ndcg.txt"
for s in $sides; do
  if echo " $KINDS " | grep -q ' judged ' && [ -s "$OUT/r1/$s/judged.tsv" ]; then
    echo "$s $(python3 -I "$here/ndcg.py" "$QREL" "$Q/judged.tsv" "$OUT/r1/$s/judged.tsv")" >> "$OUT/ndcg.txt"
  fi
done
cat "$OUT/summary.txt" "$OUT/ndcg.txt" "$OUT/same.txt"
echo "run.sh: results in $OUT"
