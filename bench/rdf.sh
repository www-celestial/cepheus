#!/bin/sh
# cepheus load beside the RDF stores' own bulk loaders, on one N-Triples file, each into a new directory, durably,
# as a user of it would:
#   cepheus      cepheus load DIR FILE (no rules); cepheus+r: FILE loaded with --reason (OWL 2 RL defined first:
#                Cepheus.Owl and the mapping's rules); cepheus+rl: the ontology ONTO loaded first with --reason, then
#                FILE, reasoned on group by group;
#   oxigraph     pyoxigraph's Store(DIR).bulk_load (Oxigraph's bulk loader, RocksDB files written directly);
#   jena         Apache Jena TDB2's tdb2.tdbloader --loc DIR (its default loader), JVM_ARGS from the environment.
# Each side pinned with taskset to CPUS (a lane of two physical cores), the sides in turn, ROUNDS rounds. A line a
# run: side, seconds (wall clock), peak resident set in MB (getrusage of its processes), bytes on the disk after;
# then for each side the median and the interval of order statistics that covers it at 95 % (bench/stats.ml's
# method), n said.
#   bench/rdf.sh DIR FILE ONTO ROUNDS CPUS SIDES...     e.g. bench/rdf.sh ~/db lubm10.nt univ-bench.owl 7 0,1,4,5 cepheus oxigraph jena
# OXIGRAPH_PYTHON: a python with pyoxigraph; JENA_HOME: Jena's folder.
set -e
dir=$1; file=$2; onto=$3; rounds=$4; cpus=$5; shift 5
here=$(cd "$(dirname "$0")/.." && pwd)
B=$here/_build/default/bin/main.exe
mkdir -p "$dir"
out=$dir/runs.txt
: > "$out"
timed() {  # seconds and peak MB of a command, as "S M"
  python3 -I -c 'import resource, subprocess, sys, time
t = time.time(); r = subprocess.call(sys.argv[1:]); t = time.time() - t
print("%.3f %d" % (t, resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss // 1024)); sys.exit(r)' "$@"
}
side() {
  d=$dir/db-$1
  rm -rf "$d"
  case $1 in
    cepheus) r=$(timed taskset -c "$cpus" "$B" load "$d" "$file" --quiet) ;;
    cepheus+r) r=$(timed taskset -c "$cpus" "$B" load "$d" "$file" --reason --quiet) ;;
    cepheus+rl)
      taskset -c "$cpus" "$B" load "$d" "$onto" --reason --quiet
      r=$(timed taskset -c "$cpus" "$B" load "$d" "$file" --quiet) ;;
    oxigraph)
      r=$(timed taskset -c "$cpus" "$OXIGRAPH_PYTHON" -I -c 'import sys
from pyoxigraph import Store, RdfFormat
f = sys.argv[2]; fmt = RdfFormat.from_extension(f.rsplit(".", 1)[1]) or RdfFormat.RDF_XML
s = Store(sys.argv[1]); s.bulk_load(path=f, format=fmt); s.flush(); del s' "$d" "$file") ;;
    jena) r=$(timed taskset -c "$cpus" "$JENA_HOME/bin/tdb2.tdbloader" --loc "$d" "$file" 2> /dev/null) ;;
  esac
  sync
  echo "$1 $r $(du -sb "$d" | cut -f1)" | tee -a "$out"
  rm -rf "$d"
}
i=0
while [ $i -lt "$rounds" ]; do
  for s in "$@"; do side "$s"; done
  # the next round starts with the next side
  first=$1; shift; set -- "$@" "$first"
  i=$((i + 1))
done
python3 -I -c 'import sys, math
runs = {}
for l in open(sys.argv[1]):
    s, t, m, b = l.split(); runs.setdefault(s, []).append((float(t), int(m), int(b)))
def cdf(n, k): return sum(math.comb(n, i) for i in range(k + 1)) / 2 ** n
for s, r in runs.items():
    t = sorted(x[0] for x in r); n = len(t)
    med = t[n // 2] if n % 2 else (t[n // 2 - 1] + t[n // 2]) / 2
    j = 1
    while j < n // 2 and 2 * cdf(n, j) <= 0.05: j += 1
    print("%-11s n=%d median %.3f s [%.3f, %.3f] (%.1f %%), peak %d MB, disk %.1f MB" % (s, n, med, t[j - 1], t[n - j], 100 * (1 - 2 * cdf(n, j - 1)),
          sorted(x[1] for x in r)[n // 2], sorted(x[2] for x in r)[n // 2] / 1e6))' "$out"
