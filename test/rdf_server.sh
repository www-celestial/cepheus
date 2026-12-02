#!/bin/sh
# cepheus load through a running server (--config): an ontology with --reason, then LUBM-shaped data
# (bench/lubm_nt.exe), loaded twice (the second sees the first); the database's RDF, with what OWL 2 RL derived,
# must be the RDF of the same loads into a directory opened by cepheus load itself. The server is stopped at the end.
#   test/rdf_server.sh DIR        DIR: a new folder of a short path (the server's Unix socket is under it)
set -e
dir=$1
here=$(cd "$(dirname "$0")/.." && pwd)
B=$here/_build/default/bin/main.exe
G=$here/_build/default/bench/lubm_nt.exe
mkdir -p "$dir"
cat > "$dir/onto.ttl" <<'TTL'
@prefix ub: <http://swat.cse.lehigh.edu/onto/univ-bench.owl#> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
@prefix owl: <http://www.w3.org/2002/07/owl#> .
ub:FullProfessor rdfs:subClassOf ub:Professor . ub:AssociateProfessor rdfs:subClassOf ub:Professor .
ub:Professor rdfs:subClassOf ub:Faculty . ub:Faculty rdfs:subClassOf ub:Person .
ub:GraduateStudent rdfs:subClassOf ub:Person . ub:UndergraduateStudent rdfs:subClassOf ub:Person .
ub:worksFor rdfs:subPropertyOf ub:memberOf . ub:member owl:inverseOf ub:memberOf .
ub:subOrganizationOf a owl:TransitiveProperty . ub:advisor rdfs:range ub:Professor .
ub:Student owl:intersectionOf ( ub:Person [ a owl:Restriction ; owl:onProperty ub:takesCourse ; owl:someValuesFrom ub:Course ] ) .
TTL
$G 1 > "$dir/data.nt"
port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
$B cluster init t --dir "$dir/c" > /dev/null
sed -i "s/127.0.0.1:7400/127.0.0.1:$port/; s/name = \"main\"/name = \"kb\"/" "$dir/c/cluster.toml"
CEPHEUS_TOKEN=$($B token add t --database kb=write --config "$dir/c/cluster.toml" 2> /dev/null)
export CEPHEUS_TOKEN
$B serve --config "$dir/c/cluster.toml" < /dev/null > "$dir/serve.log" 2>&1 &
spid=$!
trap '$B stop --config "$dir/c/cluster.toml" > /dev/null 2>&1 || kill $spid 2> /dev/null || true' EXIT
for _ in $(seq 200); do [ -S "$dir/c/run/.s.cepheus.$port" ] && break; sleep 0.05; done
$B load kb "$dir/onto.ttl" --reason --quiet --config "$dir/c/cluster.toml"
$B load kb "$dir/data.nt" --quiet --config "$dir/c/cluster.toml"
again=$($B load kb "$dir/data.nt" --config "$dir/c/cluster.toml" 2>&1)
case $again in *"whole already"*) ;; *) echo "FAIL the second load: $again"; exit 1 ;; esac
$B stop --config "$dir/c/cluster.toml" > /dev/null
trap - EXIT
$B dump "$dir/c/data/kb" --derived 2> /dev/null | sort > "$dir/server.nq"
$B load "$dir/local" "$dir/onto.ttl" --reason --quiet
$B load "$dir/local" "$dir/data.nt" --quiet
$B dump "$dir/local" --derived 2> /dev/null | sort > "$dir/local.nq"
# the blank nodes' labels are the things' ids, the same in both (the same groups in the same order)
if ! cmp -s "$dir/server.nq" "$dir/local.nq"; then echo "FAIL the server's RDF differs from the local load's"; diff "$dir/server.nq" "$dir/local.nq" | head; exit 1; fi
echo "rdf server: $(wc -l < "$dir/server.nq") quads through the server, the local load's exactly; a second load did nothing"
