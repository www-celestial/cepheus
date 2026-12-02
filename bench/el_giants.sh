#!/bin/sh
# The EL reasoner against the giants (ELK, Konclude, HermiT, Openllet) on ontologies in OWL functional syntax:
# classification time (the reasoning alone: no parsing), peak resident memory, and whether each giant's
# classification equals ours. Rounds alternate the reasoners' order; every process is pinned to the CPUs of
# $LANE_CPUS and runs at nice 15.
#   bench/el_giants.sh OUTDIR ROUNDS ONTOLOGY.ofn...
# Environment: DLBENCH, the giants' harness (its classify.sh writes the same closure lines as bench/elclassify.exe);
# LANE_CPUS (2,3,6,7); REASONERS ("cepheus1 cepheus4 elk1 elk4 konclude4 hermit1 openllet1"); TIMEOUT (600 s).
# Each run's closure is written, then only its hash and its line count are kept, in its line of
# OUTDIR/results.jsonl ("closure"); bench/el_stats.py compares them with ours round by round (a closure is hundreds
# of MB on the large ontologies).
set -e
out=$1; rounds=$2; shift 2
cpus=${LANE_CPUS:-2,3,6,7}
reasoners=${REASONERS:-"cepheus1 cepheus4 elk1 elk4 konclude4 hermit1 openllet1"}
timeout=${TIMEOUT:-600}
exe=$(dirname "$0")/../_build/default/bench/elclassify.exe
mkdir -p "$out/tax"
export DLBENCH_PREFIX="taskset -c $cpus"
r=1
while [ "$r" -le "$rounds" ]; do
  # the order of the reasoners turns by one each round
  order=$(echo $reasoners | tr ' ' '\n' | awk -v k=$r 'BEGIN{n=0} {a[n++]=$0} END{for(i=0;i<n;i++) print a[(i+k)%n]}')
  for f in "$@"; do
    o=$(basename "$f" .ofn)
    for rt in $order; do
      name=${rt%[0-9]}; th=${rt#$name}
      tax="$out/tax/$o.$rt.tax"
      t0=$(date +%s%N)
      if [ "$name" = cepheus ]; then
        line=$(timeout "$timeout" taskset -c "$cpus" nice -n 15 "$exe" "$f" "$th" "$tax" 2>/dev/null || echo '{"timeout":true}')
      else
        line=$("$DLBENCH/classify.sh" "$name" "$f" "$th" "$tax" "$timeout" 2>/dev/null || true)
      fi
      t1=$(date +%s%N)
      # the closure: an inconsistent ontology by its first line (the giants list every class after it, we do not)
      if [ -s "$tax" ]; then
        if [ "$(head -1 "$tax")" = INCONSISTENT ]; then closure='"inconsistent"'
        else closure="\"$(sha256sum < "$tax" | cut -c1-16) $(wc -l < "$tax")\""; fi
      elif [ -f "$tax" ]; then closure='"empty"'
      else closure=null; fi
      rm -f "$tax"
      echo "{\"round\":$r,\"ontology\":\"$o\",\"run\":\"$rt\",\"wall_ms\":$(( (t1 - t0) / 1000000 )),\"closure\":$closure,\"result\":${line:-null}}" >> "$out/results.jsonl"
    done
  done
  r=$((r + 1))
done
