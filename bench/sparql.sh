#!/bin/sh
# SPARQL queries beside the giants, each store opened once and each query run ROUNDS times after one not counted,
# its answer read whole, every process pinned to CPUS and bounded in memory (MEM, 2G by default):
#   cepheus    bench/qbench.exe on a database's directory (the rows decoded and named)
#   oxigraph   bench/sparql_oxigraph.py on an Oxigraph store (pyoxigraph: every value of every row read)
#   jena       Jena TDB2's tdb2.tdbquery --repeat=1,ROUNDS --time on a TDB2 directory (the rows written as TSV)
# A line a query and a side: its rows, the median and the fastest time in ms, and n.
#   bench/sparql.sh CEPHEUS_DB OXIGRAPH_DIR JENA_DIR ROUNDS CPUS QUERY.rq...
# OXIGRAPH_PYTHON: a python with pyoxigraph; JENA_HOME: Jena's folder (its JVM gets -Xmx of 60 % of MEM).
set -e
cdb=$1; ox=$2; jena=$3; rounds=$4; cpus=$5; shift 5
here=$(cd "$(dirname "$0")/.." && pwd)
mem=${MEM:-2G}
run() { systemd-run --user --scope -q -p MemoryMax="$mem" -p MemorySwapMax=0 taskset -c "$cpus" nice -n 15 "$@"; }
echo "# cepheus"
run "$here/_build/default/bench/qbench.exe" "$cdb" "$rounds" "$@"
echo "# oxigraph"
run "$OXIGRAPH_PYTHON" -I "$here/bench/sparql_oxigraph.py" "$ox" "$rounds" "$@"
echo "# jena"
xmx=$(python3 -I -c 'import sys; m = sys.argv[1]; n = float(m[:-1]) * (1024 if m[-1] == "G" else 1); print("%dm" % int(n * 0.6))' "$mem")
for q in "$@"; do
  # rows as TSV; a graph (CONSTRUCT, DESCRIBE) as N-Triples, a triple a line
  if grep -qiE '^[[:space:]]*(CONSTRUCT|DESCRIBE)' "$q"; then fmt=nt; else fmt=tsv; fi
  out=$(run env JVM_ARGS="-Xmx$xmx" LC_ALL=C "$JENA_HOME/bin/tdb2.tdbquery" --loc "$jena" --query "$q" --repeat=1,"$rounds" --time --results=$fmt 2>&1) || true
  rows=$(printf '%s\n' "$out" | python3 -I -c 'import sys
lines = sys.stdin.read().splitlines()
# one answer a run, until a "Time:" line: its rows after the header "?x...", or its triples (lines ending in " .")
n = 0; cur = 0; header = False
for l in lines:
    if l.startswith("Time:") or l.startswith("Total time"):
        if l.startswith("Time:"): n = cur
        cur = 0; header = False
    elif sys.argv[1] == "nt":
        if l.endswith(" ."): cur += 1
    elif l.startswith("?") and not header: header = True
    elif header: cur += 1
print(n)' "$fmt")
  printf '%s\n' "$out" | python3 -I -c 'import sys
ts = sorted(float(l.split()[1].replace(",", ".")) * 1000 for l in sys.stdin if l.startswith("Time:"))
n = len(ts)
print("%s rows %s median %.3f ms min %.3f ms n=%d" % (sys.argv[1], sys.argv[2], ts[n // 2], ts[0], n))' "$(basename "$q")" "$rows"
done
