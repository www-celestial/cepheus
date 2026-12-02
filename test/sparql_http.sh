#!/bin/sh
# The SPARQL 1.1 Protocol on a real server ([sparql] in cluster.toml), with curl: an update by POST (one group), queries
# by GET and POST in each results format, rights (no token, an unknown token, a reader's update, a token that reads
# only the default graph: a named graph it may not read is no graph to it, as one that does not exist), a syntax
# error, a body past max_body, a query past question_timeout, requests past the rate. The server is stopped at the end.
#   test/sparql_http.sh DIR        DIR: a new folder of a short path (the server's Unix socket is under it)
set -e
dir=$1
here=$(cd "$(dirname "$0")/.." && pwd)
B=$here/_build/default/bin/main.exe
mkdir -p "$dir"
free_port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
port=$(free_port)
hport=$(free_port)
$B cluster init t --dir "$dir/c" > /dev/null
sed -i "s/127.0.0.1:7400/127.0.0.1:$port/; s/name = \"main\"/name = \"kb\"/" "$dir/c/cluster.toml"
sed -i "s/question_timeout = .*//" "$dir/c/cluster.toml"
# the clients' question_timeout: 2 s; the SPARQL endpoint, its rate
python3 -I - "$dir/c/cluster.toml" "$hport" <<'PY'
import sys, re
f, hport = sys.argv[1], sys.argv[2]
t = open(f).read()
if "[clients]" in t:
    t = t.replace("[clients]", "[clients]\nquestion_timeout = 2", 1)
else:
    t += "\n[clients]\nquestion_timeout = 2\n"
t += '\n[sparql]\nlisten = "127.0.0.1:%s"\nrate = 50\nmax_body = 65536\n' % hport
open(f, "w").write(t)
PY
W=$($B token add w --database kb=write --config "$dir/c/cluster.toml" 2> /dev/null)
R=$($B token add r --database kb=read --config "$dir/c/cluster.toml" 2> /dev/null)
K=$($B token add k --database "kb=read:rdf,owl;graphs:default" --config "$dir/c/cluster.toml" 2> /dev/null)
Z=$($B token add z --database kb=read --config "$dir/c/cluster.toml" 2> /dev/null)
$B serve --config "$dir/c/cluster.toml" < /dev/null > "$dir/serve.log" 2>&1 &
spid=$!
trap '$B stop --config "$dir/c/cluster.toml" > /dev/null 2>&1 || kill $spid 2> /dev/null || true' EXIT
for _ in $(seq 200); do curl -s -o /dev/null "http://127.0.0.1:$hport/" && break; sleep 0.05; done
E="http://127.0.0.1:$hport/kb/sparql"
fails=0
check() { # what, got, want
  if [ "$2" = "$3" ]; then :; else echo "FAIL $1: got [$2], want [$3]"; fails=$((fails + 1)); fi
}

# SPARQL's engine, carried inside the command, is loaded by this server (its [sparql]) and by no command that asks
# nothing of SPARQL (Linux: its sealed memfd in the server's maps; the loader's trace of a command)
if [ -r "/proc/$spid/maps" ]; then
  check "the engine in the server with [sparql]" "$(grep -c 'memfd:cepheus_sparql' "/proc/$spid/maps" | sed 's/^[1-9][0-9]*$/loaded/')" "loaded"
  check "the engine in a command without SPARQL" "$(LD_DEBUG=files $B token list --config "$dir/c/cluster.toml" 2>&1 > /dev/null | grep -c 'file=/proc/self/fd/')" "0"
fi
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

# an update: one group
out=$(curl -s -H "Authorization: Bearer $W" -H 'Content-Type: application/sparql-update' --data-binary @- "$E" <<'RU'
PREFIX : <http://example.org/>
INSERT DATA {
  :ada a :Person ; :name "Ada Lovelace"@en ; :born 1815 .
  :babbage a :Person ; :name "Charles Babbage" ; :born 1791 .
  GRAPH :secret { :ada :salary 100 }
}
RU
)
case $out in *'"group":'*'"added":7'*) ;; *) echo "FAIL the update: $out"; fails=$((fails + 1)) ;; esac

# queries: GET, POST, each format
q='PREFIX : <http://example.org/> SELECT ?n WHERE { ?p a :Person ; :name ?n } ORDER BY ?n'
check "GET json" "$(curl -s -G -H "Authorization: Bearer $R" --data-urlencode "query=$q" "$E" | python3 -I -c 'import sys, json; print(",".join(b["n"]["value"] for b in json.load(sys.stdin)["results"]["bindings"]))')" "Ada Lovelace,Charles Babbage"
check "POST csv" "$(curl -s -H "Authorization: Bearer $R" -H 'Accept: text/csv' -H 'Content-Type: application/sparql-query' --data-binary "$q" "$E" | tr -d '\r' | tr '\n' '|')" "n|Ada Lovelace|Charles Babbage|"
check "form tsv" "$(curl -s -H "Authorization: Bearer $R" -H 'Accept: text/tab-separated-values' --data-urlencode "query=$q" "$E" | tr '\n' '|')" '?n|"Ada Lovelace"@en|"Charles Babbage"|'
check "xml" "$(curl -s -H "Authorization: Bearer $R" -H 'Accept: application/sparql-results+xml' --data-urlencode "query=$q" "$E" | grep -c '<literal')" "2"
check "ask" "$(curl -s -H "Authorization: Bearer $R" --data-urlencode 'query=ASK { ?s ?p 1815 }' "$E")" '{"head":{},"boolean":true}'
check "construct turtle" "$(curl -s -H "Authorization: Bearer $R" -H 'Accept: text/turtle' --data-urlencode 'query=PREFIX : <http://example.org/> CONSTRUCT { ?p :born ?y } WHERE { ?p :born ?y FILTER(?y < 1800) }' "$E" | grep -c 1791)" "1"

# rights
check "no token" "$(code --data-urlencode "query=$q" "$E")" "401"
check "unknown token" "$(code -H 'Authorization: Bearer cph_nothing' --data-urlencode "query=$q" "$E")" "401"
check "a reader's update" "$(code -H "Authorization: Bearer $R" -H 'Content-Type: application/sparql-update' --data-binary 'INSERT DATA { <urn:a> <urn:b> 1 }' "$E")" "403"
check "the writer reads the named graph" "$(curl -s -H "Authorization: Bearer $W" --data-urlencode 'query=ASK { GRAPH <http://example.org/secret> { ?s ?p ?o } }' "$E")" '{"head":{},"boolean":true}'
check "a graph it may not read: none" "$(curl -s -H "Authorization: Bearer $K" --data-urlencode 'query=ASK { GRAPH <http://example.org/secret> { ?s ?p ?o } }' "$E")" '{"head":{},"boolean":false}'
check "a graph that does not exist: the same" "$(curl -s -H "Authorization: Bearer $K" --data-urlencode 'query=ASK { GRAPH <http://example.org/nothing> { ?s ?p ?o } }' "$E")" '{"head":{},"boolean":false}'
check "GRAPH ?g lists none of it" "$(curl -s -H "Authorization: Bearer $K" -H 'Accept: text/csv' --data-urlencode 'query=SELECT DISTINCT ?g WHERE { GRAPH ?g { ?s ?p ?o } }' "$E" | tr -d '\r' | tr '\n' '|')" "g|"
check "FROM NAMED of it: nothing" "$(curl -s -H "Authorization: Bearer $K" -H 'Accept: text/csv' --data-urlencode 'query=SELECT ?o FROM NAMED <http://example.org/secret> WHERE { GRAPH ?g { ?s ?p ?o } }' "$E" | tr -d '\r' | tr '\n' '|')" "o|"
check "FROM it: nothing" "$(curl -s -H "Authorization: Bearer $K" -H 'Accept: text/csv' --data-urlencode 'query=SELECT ?o FROM <http://example.org/secret> WHERE { ?s ?p ?o }' "$E" | tr -d '\r' | tr '\n' '|')" "o|"
check "the default graph it reads" "$(curl -s -H "Authorization: Bearer $K" -H 'Accept: text/csv' --data-urlencode 'query=SELECT (COUNT(*) AS ?n) WHERE { ?s <http://example.org/born> ?y }' "$E" | tr -d '\r' | tr '\n' '|')" "n|2|"

# errors and limits
check "a syntax error" "$(code -H "Authorization: Bearer $R" --data-urlencode 'query=SELECT WHERE {' "$E")" "400"
check "a body past max_body" "$(head -c 70000 /dev/zero | tr '\0' ' ' | sed 's/^/query=/' | curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $R" --data-binary @- "$E")" "413"
# a query that explodes: a cross product of the closure of every node, past the 2 s of question_timeout
for i in $(seq 200); do echo "<urn:n$i> <urn:p> <urn:n$((i + 1))> ."; done > "$dir/chain.nt"
curl -s -o /dev/null -H "Authorization: Bearer $W" -H 'Content-Type: application/sparql-update' --data-binary "INSERT DATA { $(cat "$dir/chain.nt") }" "$E"
t0=$(date +%s)
check "past question_timeout" "$(code -H "Authorization: Bearer $R" --data-urlencode 'query=SELECT * WHERE { ?a <urn:p>* ?b . ?c <urn:p>* ?d . ?e <urn:p>* ?f }' "$E")" "503"
t1=$(date +%s)
[ $((t1 - t0)) -le 10 ] || { echo "FAIL the timeout took $((t1 - t0)) s"; fails=$((fails + 1)); }
# the rate: 50 requests a second a token; a burst of 200 from one token meets 429s, another token none
rated=$(for i in $(seq 200); do echo "url = \"$E?query=ASK%7B%7D\""; done | curl -s -K - -H "Authorization: Bearer $Z" -o /dev/null -w '%{http_code}\n' | grep -c 429 || true)
[ "$rated" -gt 0 ] || { echo "FAIL no 429 in a burst of 200"; fails=$((fails + 1)); }
check "another token is not slowed" "$(code -H "Authorization: Bearer $R" --data-urlencode 'query=ASK {}' "$E")" "200"
$B stop --config "$dir/c/cluster.toml" > /dev/null
trap - EXIT
[ "$fails" -eq 0 ] || { echo "sparql http: $fails failures"; exit 1; }
echo "sparql http: an update, queries in 5 formats, rights (3 refusals, a graph no reader sees: 5 checks), a syntax error, max_body, question_timeout, the rate ($rated of 200 refused): every check passed"
