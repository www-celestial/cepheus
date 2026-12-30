#!/bin/sh
# The Cesia client against a real server, as a program uses it: a project of its own that holds the package in
# deps/www-celestial/cepheus (its cesia.toml, its Cesia files and its engine), under the label cepheus, with the
# cesia.lock that cesia pkg would write. Then: the Cesia examples of the book, docs/book/PAGE.md for each PAGE of
# $pages below (test/cesia-docs.ce: each block with the blocks before it, on a database of its own), and the
# formulas' catalog in English and in French against formula.Functions(); the client
# over TLS (OWL 2 RL there too, and a token of one kind) and through the Unix socket with local reads
# (test/cesia-live.ce); the server killed with kill -9 and started again while the program writes: every write
# answered Ok is in the database once; and failover (test/cesia-failover.ce): a program given every server's address
# writes and puts files while the server that takes writes is killed (kill -9), a Raft cluster's leader or a primary
# whose replica is then promoted; every write answered Ok is there once, every file reads back whole.
#   test/cesia.sh TMP     the engine in native/ (tools/test.sh puts it there), cesia on the PATH, the server built
set -e
cd "$(dirname "$0")/.."
root=$PWD
tmp=$1/cc  # short: a Unix socket's path holds at most 107 bytes
rm -rf "$tmp"
mkdir -p "$tmp"
B=$root/_build/default/bin/main.exe
tag=$(cesia run tools/tag.ce)
# each page of the book with Cesia examples, and the prefix of its databases' names: one database an example
pages="basics:basics cesia:doc rules:rules tutorials:tut sparql:sparql concepts:concepts changes:changes errors:errors testing:testing vault:vault formulas:formulas reasoner:reasoner"
examples=""
for p in $pages; do
  examples="$examples $(seq "$(grep -c '^```cesia norun$' "docs/book/${p%%:*}.md")" | sed "s/^/${p#*:}/")"
done
port=$((20000 + $$ % 20000))
# the catalog of the formulas' page, in English and in French: the lines tools/formulas.ce prints from
# formula.Functions(), between the page's "## Catalog" (or "## Catalogue") and its next title
for l in en fr; do
  page=docs/book/formulas.md
  [ $l = fr ] && page=docs/fr/book/formulas.md
  cesia run --allow native=cepheus tools/formulas.ce $l | grep -v '^$' > "$tmp/catalog-$l.txt"
  awk '/^## Catalog/ { f = 1; next } f && /^## / { exit } f && NF' "$page" | diff "$tmp/catalog-$l.txt" - > /dev/null ||
    { echo "$page: its catalog is not what tools/formulas.ce $l prints"; exit 1; }
done

# the server: one database an example, one for TLS, one for the local reads, one for the restart
$B cluster init docs --dir "$tmp/s" > /dev/null
cfg=$tmp/s/cluster.toml
mkdir -p "$tmp/s/r"
sed -i "s/127.0.0.1:7400/127.0.0.1:$port/; s/^socket = \"run\"/socket = \"r\"/; /^\[\[database\]\]/,\$d" "$cfg"
rights=""
for d in $examples tls local restart files owl know same1 same2; do
  printf '[[database]]\nname = "%s"\n' "$d" >> "$cfg"
  rights="$rights --database $d=write"
done
# shellcheck disable=SC2086
CEPHEUS_TOKEN=$($B token add docs $rights --config "$cfg" 2>/dev/null)
# OWL 2 RL read by a token of one kind (test/cesia-live.ce)
CEPHEUS_OWL_KINDS=$($B token add owlkinds --database "owl=read:person;add:person" --config "$cfg" 2>/dev/null)
export CEPHEUS_TOKEN CEPHEUS_OWL_KINDS
# the server in a session of its own, its output in a log: it never holds the pipes of the script's caller; stopped
# when the script ends, whatever ends it. Started when its log has one more ready line than before (the log is
# appended to: a restart's server writes the second) and its socket is there: its databases open in about a second on
# an idle machine and several on a loaded one, so the wait is bounded at 120 s, and a server that exits ends it at once
serve() {
  : >> "$tmp/serve.log"
  r=$(grep -c ready "$tmp/serve.log" || true)
  setsid $B serve --config "$cfg" < /dev/null >> "$tmp/serve.log" 2>&1 &
  echo $! > "$tmp/pid"
  for _ in $(seq 2400); do
    [ "$(grep -c ready "$tmp/serve.log")" -gt "$r" ] && [ -S "$tmp/s/r/.s.cepheus.$port" ] && return 0
    kill -0 "$(cat "$tmp/pid")" 2>/dev/null || break
    sleep 0.05
  done
  echo "the server did not start:"; cat "$tmp/serve.log"; exit 1
}
prog=""
stop() {
  [ -n "$prog" ] && kill "$prog" 2>/dev/null
  # the failover's servers too
  for p in $(cat "$tmp/pid" "$tmp/door.pid" "$tmp"/f/*/pid 2>/dev/null); do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
  # the databases' visibility pages (/dev/shm/cepheus-ID.visible, ID the 16 bytes after DIR/cepheus's first line)
  for d in "$tmp"/s/data/*/ "$tmp"/f/*/data/*/; do
    if [ -f "$d/cepheus" ]; then rm -f "/dev/shm/cepheus-$(od -An -tx1 -j17 -N16 "$d/cepheus" | tr -d ' \n').visible"; fi
  done
}
trap stop EXIT
trap 'exit 1' INT TERM
serve

# the program's project, the package in deps/ as cesia pkg puts it
app=$tmp/app
dep=$app/deps/www-celestial/cepheus
mkdir -p "$app/src" "$dep/cesia" "$dep/native"
cp cesia.toml "$dep/"
cp -R cesia/cepheus "$dep/cesia/"
cp "native/cepheus-$tag.cmxs" "native/cepheus_search-$tag.cmxs" "native/cepheus_dl-$tag.cmxs" "native/cepheus_formula-$tag.cmxs" "$dep/native/"
printf '[project]\nname = "app"\nsrc = ["src"]\n\n[deps.cepheus]\nfrom = "github.com/www-celestial/cepheus"\nversion = "v0.2.0"\ntake = ["cesia/cepheus", "cesia/cepheus/owl", "cesia/cepheus/dl", "cesia/cepheus/formula"]\n' > "$app/cesia.toml"
cd "$app"
cesia run --allow read,write "$root/tools/lock.ce"

for p in $pages; do
  cesia run --allow read,write,exec,env "$root/test/cesia-docs.ce" "$root/docs/book/${p%%:*}.md" "cepheus://localhost:$port/${p#*:}" "?socket=$tmp/s/r"
done

cp "$root/test/cesia-live.ce" src/live.ce
export CEPHEUS_URL="cepheus://localhost:$port/local?socket=$tmp/s/r" CEPHEUS_TLS="cepheus://127.0.0.1:$port/tls" CEPHEUS_CA="$tmp/s/ca.pem"
export CEPHEUS_OWL="cepheus://127.0.0.1:$port/owl"
# each program bounded in time: a hang fails the test instead of holding its caller
timeout 120 cesia run --allow native=cepheus,env,read,net=:0 src/live.ce < /dev/null > "$tmp/live.out" 2>&1 || { cat "$tmp/live.out"; exit 1; }
diff "$root/test/cesia-live.expected" "$tmp/live.out" || { echo "cesia live: the output differs from test/cesia-live.expected"; exit 1; }

# requests over the frame's limit: refused at once, the connection usable after; and a write whose connection a door
# (test/server_big.ml) ends at each try: given up after the retry budget (30 s, in the background meanwhile), tried
# some tens of times, not thousands
cp "$root/test/cesia-big.ce" src/big.ce
timeout 60 cesia run --allow native=cepheus,env,read,net=:0 src/big.ce < /dev/null > "$tmp/big.out" 2>&1 || { cat "$tmp/big.out"; exit 1; }
printf 'big write: true\nbig write, then a small one: true\nbig find: true\nbig watch: true\nthen a find: 1\n' | diff - "$tmp/big.out" || { echo "cesia big: the output differs"; exit 1; }
mkdir -p "$tmp/d"
"$root/_build/default/test/server_big.exe" door "$tmp/s/r/.s.cepheus.$port" "$tmp/d/.s.cepheus.$port" < /dev/null > "$tmp/door.log" 2>&1 &
echo $! > "$tmp/door.pid"
for _ in $(seq 200); do [ -S "$tmp/d/.s.cepheus.$port" ] && break; sleep 0.02; done
CEPHEUS_URL="cepheus://localhost:$port/tls?socket=$tmp/d" timeout 90 cesia run --allow native=cepheus,env,read,net=:0 src/big.ce door < /dev/null > "$tmp/cut.out" 2>&1 &
cut=$!

# a token with rights per kind: its reads go to the server, it may not declare a kind it may not add
cp "$root/test/cesia-kinds.ce" src/kinds.ce
kinds=$($B token add kinds --database "local=read:note;add:note" --config "$cfg" 2>/dev/null)
sleep 1.5
CEPHEUS_TOKEN=$kinds timeout 60 cesia run --allow native=cepheus,env,read src/kinds.ce < /dev/null > "$tmp/kinds.out" 2>&1 || { cat "$tmp/kinds.out"; exit 1; }
printf 'kinds declare secret: denied\nkinds: 50 writes, each read at once: 50\nkinds find: 50\nkinds why: true true\n' | diff - "$tmp/kinds.out" || { echo "cesia kinds: the output differs"; exit 1; }

# the first answer of a watch: never older than a write answered before it was asked, a watch of the question open
# already or not, by the connection that wrote or another, read here or at the server (the token of rights per kind)
cp "$root/test/cesia-first.ce" src/first.ce
CEPHEUS_KINDS=$kinds timeout 120 cesia run --allow native=cepheus,env,read src/first.ce < /dev/null > "$tmp/first.out" 2>&1 || { cat "$tmp/first.out"; exit 1; }
grep -q '^first: 0 late of 480$' "$tmp/first.out" || { echo "cesia first: a watch began with an answer older than a write already answered"; cat "$tmp/first.out"; exit 1; }

# files: a file kind, Put, Read whole and by ranges, List, Get, Delete, Erase, and a token of another kind
cp "$root/test/cesia-files.ce" src/files.ce
other=$($B token add other --database "files=read:person;add:person" --config "$cfg" 2>/dev/null)
sleep 1.5
CEPHEUS_URL="cepheus://localhost:$port/files?socket=$tmp/s/r" CEPHEUS_OTHER=$other timeout 60 cesia run --allow native=cepheus,env,read src/files.ce < /dev/null > "$tmp/files.out" 2>&1 || { cat "$tmp/files.out"; exit 1; }
printf 'files: read whole: true true\nfiles: a range: 5678901\nfiles: the end: 10\nfiles: past the end: invalid\nfiles: get: log.txt 4000000 text/plain true 64\nfiles: list: 2\nfiles: no owner, no erasure: invalid\nfiles: a fork holds none: invalid\nfiles: another kind'"'"'s token reads: denied\nfiles: deleted, list: 1\nfiles: erased owner: erased erased\n' | diff - "$tmp/files.out" || { echo "cesia files: the output differs"; exit 1; }

# Celestial's knowledge tool: its calls made at a server (test/cesia-know.ce), each check a line, the last one the count
cp "$root/test/cesia-know.ce" src/know.ce
# two tokens of rights per kind (their reads at the server): one for RDF's kinds, one without OWL's
CEPHEUS_KNOW_KINDS=$($B token add knowkinds --database "know=read:client,rdf,owl;add:client,rdf,owl" --config "$cfg" 2>/dev/null)
CEPHEUS_KNOW_READ=$($B token add knowread --database "know=read" --config "$cfg" 2>/dev/null)
CEPHEUS_KNOW_NORDF=$($B token add knownordf --database "know=read:client,rdf;add:client,rdf" --config "$cfg" 2>/dev/null)
export CEPHEUS_KNOW_KINDS CEPHEUS_KNOW_NORDF CEPHEUS_KNOW_READ
sleep 1.5
CEPHEUS_KNOW="cepheus://localhost:$port/know?socket=$tmp/s/r" timeout 120 cesia run --allow native=cepheus,env,read src/know.ce < /dev/null > "$tmp/know.out" 2>&1 || { cat "$tmp/know.out"; exit 1; }
grep -q '^know: [0-9]* checks passed, 0 failed$' "$tmp/know.out" || { echo "cesia know: a check failed"; cat "$tmp/know.out"; exit 1; }
echo "cesia know: $(sed -n 's/^know: \([0-9]*\) checks passed, 0 failed$/\1/p' "$tmp/know.out") checks of the knowledge tool's calls at a server"

# one list of calls on a fork and at a server, through the socket and over TCP: the same answers, the same errors
cp "$root/test/cesia-same.ce" src/same.ce
CEPHEUS_SAME="cepheus://localhost:$port/same1?socket=$tmp/s/r cepheus://127.0.0.1:$port/same2" timeout 120 cesia run --allow native=cepheus,env,read,net=:0 src/same.ce < /dev/null > "$tmp/same.out" 2>&1 || { cat "$tmp/same.out"; exit 1; }
grep -q '^same: [1-9][0-9]* answers the same on a fork and at a server, 0 different$' "$tmp/same.out" || { echo "cesia same: a fork and a server differ"; cat "$tmp/same.out"; exit 1; }
sed -n 's/^same: /cesia same: /p' "$tmp/same.out"

wait $cut || { echo "cesia big: a write whose connection is cut at each try did not end"; cat "$tmp/cut.out"; exit 1; }
printf 'cut write: unreachable\nthen a find: true\n' | diff - "$tmp/cut.out" || { echo "cesia big: the output through the door differs"; exit 1; }
cuts=$(cat "$tmp/d/.s.cepheus.$port.cuts")
[ "$cuts" -ge 2 ] && [ "$cuts" -le 100 ] || { echo "cesia big: a write cut at each try was sent $cuts times"; exit 1; }
kill "$(cat "$tmp/door.pid")" 2>/dev/null || true
echo "cesia big: a write, a question and a watch over 16 MiB refused at once; a write cut at each try given up after $cuts tries"

# kill -9 while the program writes, then a new server on the same data: the client connects again and sends again
export CEPHEUS_URL="cepheus://localhost:$port/restart?socket=$tmp/s/r"
timeout 120 cesia run --allow native=cepheus,env,read src/live.ce restart < /dev/null > "$tmp/restart.out" 2>&1 &
prog=$!
for _ in $(seq 200); do grep -q ready "$tmp/restart.out" 2>/dev/null && break; sleep 0.02; done
sleep 0.2
kill -9 "$(cat "$tmp/pid")"
wait "$(cat "$tmp/pid")" 2>/dev/null || true
serve
wait $prog || { prog=""; cat "$tmp/restart.out"; exit 1; }
prog=""
grep -q '^restart: 1500 writes answered Ok, 1500 in the database$' "$tmp/restart.out" || { cat "$tmp/restart.out"; exit 1; }
grep -q '^restart watch: 1500 rows, groups growing: true$' "$tmp/restart.out" || { cat "$tmp/restart.out"; exit 1; }
echo "cesia live: TLS, local reads, watches and a kill -9 of the server: $(grep -c . "$root/test/cesia-live.expected") lines as expected, 1500 writes once each, watched through the restart; a token per kind read at the server; files put, read, listed, deleted and erased"

# Failover: a program connected with every server's address (cepheus://a,b,c/shop, over TLS) writes notes and puts
# files while the server that takes writes is killed with kill -9. A Raft cluster of three: the leader killed while
# the program writes, another one elected. A primary and its replica: the primary killed once the replica holds every
# group, the replica promoted (cepheus promote --force) while the program writes on. Each server in a folder of its
# own, the same CA, tokens and vault.key in each.
fo=$tmp/f
mkdir -p "$fo"
$B cluster init fo --dir "$fo/ca" > /dev/null
for n in srv2 srv3; do $B cluster cert $n --dir "$fo/ca" > /dev/null; done
fid=$(sed -n 's/^id = "\(.*\)"$/\1/p' "$fo/ca/cluster.toml")
(umask 077 && head -c 32 /dev/urandom > "$fo/vault.key")
fport=$((port + 50))
# fsrv RUN K NAME PEERS: server K of RUN (peer port fport+K, programs' port fport+10+K)
fsrv() {
  d=$fo/$1$2
  mkdir -p "$d/run"
  chmod 700 "$d" "$d/run"
  printf '[cluster]\nname = "fo"\nid = "%s"\nme = "%s"\n%s\n[clients]\nlisten = "127.0.0.1:%d"\nsocket = "run"\ndomains = 1\n[tls]\nca = "%s/ca.pem"\ncert = "%s/%s.pem"\nkey = "%s/%s.key"\n[storage]\ndata = "data"\ncache = "64M"\n[[database]]\nname = "shop"\n' \
    "$fid" "$3" "$4" $((fport + 10 + $2)) "$fo/ca" "$fo/ca" "$3" "$fo/ca" "$3" > "$d/cluster.toml"
  cp "$fo/tokens.toml" "$d/tokens.toml"
  cp -p "$fo/vault.key" "$d/vault.key"
}
fpeers() { for k in $(seq "$1"); do printf '[[peer]]\nname = "srv%d"\naddress = "127.0.0.1:%d"\nclients = "127.0.0.1:%d"\n' "$k" $((fport + k)) $((fport + 10 + k)); done; }
# fstart DIR: started, its socket there (within 120 s)
fstart() {
  setsid $B serve --config "$1/cluster.toml" < /dev/null >> "$1/serve.log" 2>&1 &
  echo $! > "$1/pid"
  for _ in $(seq 2400); do
    [ -S "$1/run/.s.cepheus.$(sed -n 's/^listen = "127.0.0.1:\(.*\)"$/\1/p' "$1/cluster.toml")" ] && return 0
    kill -0 "$(cat "$1/pid")" 2>/dev/null || break
    sleep 0.05
  done
  echo "a failover server did not start:"; cat "$1/serve.log"; exit 1
}
fstat() { CEPHEUS_TOKEN=$fadmin $B status --config "$1/cluster.toml" 2>/dev/null | sed -n "s/^$2: //p"; }
fkill() { kill -9 "$(cat "$1/pid")"; wait "$(cat "$1/pid")" 2>/dev/null || true; rm -f "$1/pid"; }
# frun RUN URL: the program, in the background; its output in $fo/RUN.out
frun() {
  CEPHEUS_URL=$2 CEPHEUS_CA=$fo/ca/ca.pem CEPHEUS_TOKEN=$fshop timeout 180 cesia run --allow native=cepheus,env,read src/failover.ce "$1" "$fo/$1.go" < /dev/null > "$fo/$1.out" 2>&1 &
  prog=$!
  for _ in $(seq 3000); do grep -q ready "$fo/$1.out" 2>/dev/null && return 0; kill -0 $prog 2>/dev/null || break; sleep 0.02; done
  cat "$fo/$1.out"; exit 1
}
fcheck() {
  wait $prog || { prog=""; cat "$fo/$1.out"; exit 1; }
  prog=""
  for line in "every write answered Ok, each in the database once: true" "every file put reads back whole: true" "a write waited for the server that took over: true"; do
    grep -qx "$1: $line" "$fo/$1.out" || { echo "cesia failover $1: no line \"$1: $line\""; cat "$fo/$1.out"; exit 1; }
  done
}
mkdir -p "$fo/tokens"
printf '[cluster]\nname = "fo"\nid = "%s"\nme = "srv1"\n[[peer]]\nname = "srv1"\naddress = "127.0.0.1:%d"\n[clients]\nsocket = "run"\n[storage]\ndata = "data"\n[[database]]\nname = "shop"\n' "$fid" $((fport + 1)) > "$fo/tokens/cluster.toml"
fshop=$($B token add shop --database shop=write --config "$fo/tokens/cluster.toml" 2>/dev/null)
fadmin=$($B token add admin --admin --config "$fo/tokens/cluster.toml" 2>/dev/null)
mv "$fo/tokens/tokens.toml" "$fo/tokens.toml"
cp "$root/test/cesia-failover.ce" src/failover.ce
# Raft: the leader killed while the program writes
for k in 1 2 3; do fsrv raft $k srv$k "$(fpeers 3)"; done
for k in 1 2 3; do fstart "$fo/raft$k"; done
frun raft "cepheus://127.0.0.1:$((fport + 11)),127.0.0.1:$((fport + 12)),127.0.0.1:$((fport + 13))/shop"
leader=""
for _ in $(seq 600); do
  for k in 1 2 3; do [ "$(fstat "$fo/raft$k" raft.role)" = leader ] && leader=$k; done
  [ -n "$leader" ] && break
  sleep 0.05
done
[ -n "$leader" ] || { echo "cesia failover raft: no leader"; exit 1; }
fkill "$fo/raft$leader"
touch "$fo/raft.go"
fcheck raft
for k in 1 2 3; do [ -f "$fo/raft$k/pid" ] && fkill "$fo/raft$k"; done
# a primary and its replica: the primary killed once the replica holds every group, the replica then promoted
fport=$((fport + 20))
for k in 1 2; do fsrv pair $k srv$k "$(fpeers 2)"; done
$B replicate srv1 --config "$fo/pair2/cluster.toml" > /dev/null
fstart "$fo/pair1"
fstart "$fo/pair2"
frun pair "cepheus://127.0.0.1:$((fport + 11)),127.0.0.1:$((fport + 12))/shop"
for _ in $(seq 1200); do
  g1=$(fstat "$fo/pair1" database.shop.group)
  [ -n "$g1" ] && [ "$g1" = "$(fstat "$fo/pair2" database.shop.group)" ] && break
  sleep 0.05
done
[ -n "$g1" ] && [ "$g1" = "$(fstat "$fo/pair2" database.shop.group)" ] || { echo "cesia failover pair: the replica did not catch up"; exit 1; }
fkill "$fo/pair1"
touch "$fo/pair.go"
sleep 1
CEPHEUS_TOKEN=$fadmin $B promote --force --config "$fo/pair2/cluster.toml" > /dev/null || { echo "cesia failover pair: promote --force failed"; cat "$fo/pair2/serve.log"; exit 1; }
fcheck pair
fkill "$fo/pair2"
echo "cesia failover: $(sed -n 's/^raft counts: //p' "$fo/raft.out") (Raft, the leader killed); $(sed -n 's/^pair counts: //p' "$fo/pair.out") (the primary killed, the replica promoted)"

# full-text search's file beside the engine missing, then changed by one byte: Snippet and a searchable fork refused,
# naming the file and why; a plain fork written and read as ever
cp "$root/test/cesia-nosearch.ce" src/nosearch.ce
side=$dep/native/cepheus_search-$tag.cmxs
mv "$side" "$tmp/search.cmxs"
timeout 60 cesia run --allow native=cepheus src/nosearch.ce < /dev/null > "$tmp/nosearch.out" 2>&1 || { cat "$tmp/nosearch.out"; exit 1; }
python3 -I -c 'import sys; b = bytearray(open(sys.argv[1], "rb").read()); b[4096] ^= 1; open(sys.argv[2], "wb").write(b)' "$tmp/search.cmxs" "$side"
timeout 60 cesia run --allow native=cepheus src/nosearch.ce < /dev/null > "$tmp/changed.out" 2>&1 || { cat "$tmp/changed.out"; exit 1; }
mv "$tmp/search.cmxs" "$side"
[ "$(grep -c "cepheus_search-$tag.cmxs is missing" "$tmp/nosearch.out")" = 2 ] && [ "$(grep -c '^Ok(' "$tmp/nosearch.out")" = 2 ] \
  || { echo "cesia search, its file missing: not as expected"; cat "$tmp/nosearch.out"; exit 1; }
[ "$(grep -c "cepheus_search-$tag.cmxs is not the plugin cepheus-$tag.cmxs was built with" "$tmp/changed.out")" = 2 ] && [ "$(grep -c '^Ok(' "$tmp/changed.out")" = 2 ] \
  || { echo "cesia search, its file changed: not as expected"; cat "$tmp/changed.out"; exit 1; }
echo "cesia search: its file missing, then changed: Snippet and a searchable fork refused, naming it; a plain fork as ever"
cd "$root"
stop
trap - EXIT
rm -rf "$tmp"
