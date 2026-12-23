#!/bin/sh
# Every test: unit and property tests, the rules' property tests (G17, G18, G20), the formula language's cases, rules
# with expressions and Over against a model (EXPR_SEEDS seeds, 300), the history's past views, groups, revert and
# restore (HISTORY_SEEDS seeds, 20), the EL reasoner (its threats, an
# ontology from Turtle, EL_SEEDS random sequences against a saturation from scratch, 2,000 by default, and EL_KILLS
# kill -9 rounds during a classification, 5), the reasoner as a plugin (loaded at its first use, refused missing, not
# trusted or of another build; an installed copy of cepheus classifying), the background path of rule changes
# (forced interleavings, writers and readers beside changes, the change budget, close, CHANGE_KILLS kill -9 rounds: 10),
# the exhaustive enumeration, the simulation (SEEDS seeds, 300 by default),
# the commit buffer's simulation (BUFFER_SEEDS seeds, 300 by default: three databases sharing one buffer),
# real kill -9 rounds, the bank test, the sale of seats with kill -9 (docs/book/case-seats.md), the file vault (its C,
# its chunks, its store under simulated power losses, damage, erasure, copies, a fuzzed reader) and real kill -9 rounds
# during puts (VAULT_KILLS, 20), the server: its units and rights, its simulation (SERVER_SEEDS seeds, 200 by
# default), live questions
# against the naive evaluator (LIVE_SEEDS seeds, 100 by default), questions with Sort, Limit and After against a
# brute-force oracle (QUESTION_SEEDS seeds, 300 by default), the indexes of two properties (PAIR_SEEDS seeds, 300 by
# default: each group's things against the facts, both paths' answers, the same bytes as the server codes them, live
# watches, format 9, damage), full-text search (the analyzer against Unicode's and Snowball's samples, then SEARCH_SEEDS
# seeds, 100 by default: each view's term lists and counts against the facts, Match against a brute-force BM25F on
# both paths, pages by the score, the engine's merges, snapshots and power losses on a disk, the threats), TLS and the
# limits of connections on a real server, requests that make the server fail over real sockets, cepheus import and
# export on a real server (a round trip of the invoices app, hostile files), a replica (REPLICA_SEEDS
# simulated seeds, 300 by default, then two real servers), a Raft cluster (RAFT_SEEDS simulated seeds of 3 servers, 100
# by default, and RAFT_SEEDS5 of 5, 50, then three real servers), a real server killed SERVER_KILLS times (20) under
# writing clients, cepheus verify, backup and restore (on files, then the restore drill on a real server killed), the
# times of questions and writes (their histograms and window, the log of the slow ones with no value in it, cepheus
# status and its Prometheus text parsed back, on a real server), RDF (its unit test; the W3C's suites of the six
# syntaxes when RDF_SUITES names their folder: tools/rdf-suites.sh), OWL 2's functional syntax and OWL/XML (each row
# of the W3C mapping, each element of the OWL/XML schema, .owl files of each syntax through cepheus load; with
# OWL_SUITES, the folder tools/owl-suites.sh filled: ELK's suites through the database, the W3C OWL 2 tests' two
# premises, the W3C OWL 2 Primer's examples in OWL/XML and the functional syntax, the writers' round trips, and
# ⊥-modules of ELK's inputs for random signatures), ⊥-modules of a park and its rules, SPARQL (its threats, the protocol
# on a real server, and the W3C's SPARQL 1.1 and 1.0 suites with RDF_SUITES).
# Scratch databases go in $CEPHEUS_TMP (default: the system's temp dir).
# The Cesia client, when a Cesia with its native interface is here: its engine, built against that Cesia's
# cesia_v1.cmi (CESIA_NATIVE, its folder; found from the cesia command when unset: lib/native of a release, or the
# build's), the package's tests on forks on both paths of Cesia, and test/cesia.sh against a real server.
# Any failing step stops the script with its status: each step is a command of its own, never inside an && list but
# last (set -e does not stop on the others), and no command substitution inside another command's arguments.
set -e
# A test piped into tail fails the script: without pipefail the pipeline's status is tail's, and a failure passes.
set -o pipefail
cd "$(dirname "$0")/.."
tmp=${CEPHEUS_TMP:-${TMPDIR:-/tmp}}
if [ -z "$CESIA_NATIVE" ] && command -v cesia > /dev/null; then
  exe=$(readlink -f "$(command -v cesia)")
  for d in "$(dirname "$exe")/../lib/native" "$(dirname "$exe")/../native/.cesia_native.objs/byte"; do
    if [ -f "$d/cesia_v1.cmi" ]; then CESIA_NATIVE=$(cd "$d" && pwd); break; fi
  done
fi
export CESIA_NATIVE
dune build --profile release 2>&1
b=_build/default/test
# A step: what it prints goes to a log of its own, and only its last lines, its count, show when it passes. When it
# fails, the script shows the lines of its failed checks (FAIL ...), the end of its log, and the log's path, which stays,
# and stops with its status. What it writes to stderr goes where it went.
logs=$(mktemp -d "$tmp/cepheus-test.XXXXXX")
kept=""
trap '[ -n "$kept" ] || rm -rf "$logs"' EXIT
steps=0
step() {  # the lines to show, then the command
  lines=$1
  shift
  steps=$((steps + 1))
  log="$logs/$steps.log"
  status=0
  "$@" > "$log" || status=$?
  if [ "$status" -eq 0 ]; then
    tail -n "$lines" "$log"
    return 0
  fi
  kept=yes
  echo "FAILED with status $status: $*"
  failed=$(grep -c '^FAIL' "$log" || true)
  if [ "$failed" -gt 0 ]; then
    grep '^FAIL' "$log" | head -50
    [ "$failed" -le 50 ] || echo "... and $((failed - 50)) more FAIL lines"
  fi
  echo "its last lines:"
  tail -n 10 "$log"
  echo "its whole output: $log"
  exit "$status"
}
step 1 env CEPHEUS_TMP="$tmp" $b/unit.exe
step 1 $b/reasoning.exe
step 1 env CEPHEUS_TMP="$tmp" $b/rulechange.exe "${CHANGE_KILLS:-10}"
# formulas: the language's cases (OpenFormula's and Excel's), rules with expressions and Over against a model, and
# the history's past views, groups, revert and restore against the journal's states
step 1 $b/formula.exe
step 1 env CEPHEUS_TMP="$tmp" $b/exprules.exe "${EXPR_SEEDS:-300}"
step 1 env CEPHEUS_TMP="$tmp" $b/history.exe --seeds "${HISTORY_SEEDS:-20}"
step 1 env CEPHEUS_TMP="$tmp" $b/owl.exe "${OWL_SEEDS:-200}"
step 1 env CEPHEUS_TMP="$tmp" EL_KILLS="${EL_KILLS:-5}" $b/el.exe "${EL_SEEDS:-2000}"
# the reasoner as a plugin the program carries (src/plugin.ml, plugins/): loaded at its first use only, once; the
# threats of loading code (none carried, the file in memory sealed, another build, another OCaml); cepheus alone serving
step 1 env CEPHEUS_TMP="$tmp" $b/dl_plugin.exe
step 5 $b/exhaustive.exe
step 2 $b/sim.exe --seeds "${SEEDS:-300}"
# its stderr: the engine reporting the failures it is given (a cut whose fsync failed too)
step 2 $b/wal_sim.exe --seeds "${BUFFER_SEEDS:-300}" 2> /dev/null
rm -rf "$tmp/cepheus-crash"
step 2 $b/crash.exe "$tmp/cepheus-crash" "${KILLS:-20}"
rm -rf "$tmp/cepheus-crash"
step 2 $b/bank.exe "$tmp/cepheus-bank" "${BANK_SECONDS:-2}"
rm -rf "$tmp/cepheus-seats"
step 2 $b/seats.exe "$tmp/cepheus-seats" "${SEAT_KILLS:-20}"
rm -rf "$tmp/cepheus-seats"
step 1 env CEPHEUS_TMP="$tmp" $b/vault_unit.exe
rm -rf "$tmp/cepheus-vault-crash"
step 2 $b/vault_crash.exe "$tmp/cepheus-vault-crash" "${VAULT_KILLS:-20}"
rm -rf "$tmp/cepheus-vault-crash"
# RDF: literals, an ontology reasoned on, loads twice and resumed, the threats, the commands of docs/book/rdf.md, OWL's
# own syntaxes and ⊥-modules; the
# W3C's suites when RDF_SUITES names a folder that tools/rdf-suites.sh filled (each syntax's count, the writers' and a
# database's round trips)
step 1 env CEPHEUS_TMP="$tmp" $b/rdf_unit.exe
step 1 env CEPHEUS_TMP="$tmp" $b/owl_syntax.exe
step 1 env CEPHEUS_TMP="$tmp" $b/module.exe
rm -rf "$tmp/cepheus-owl-files"
step 1 sh test/owl_files.sh "$tmp/cepheus-owl-files"
rm -rf "$tmp/cepheus-owl-files"
if [ -n "$OWL_SUITES" ]; then
  step 3 env CEPHEUS_TMP="$tmp" $b/owl_syntax_suite.exe "$OWL_SUITES"
fi
rm -rf "$tmp/cepheus-rdf-server"
step 1 sh test/rdf_server.sh "$tmp/cepheus-rdf-server"
rm -rf "$tmp/cepheus-rdf-server"
rm -rf "$tmp/cepheus-rdf-docs"
step 1 sh test/rdf_docs.sh "$tmp/cepheus-rdf-docs"
rm -rf "$tmp/cepheus-rdf-docs"
# SPARQL: its threats (test/sparql_unit.ml), the protocol on a real server with curl (test/sparql_http.sh)
step 1 $b/sparql_unit.exe
rm -rf "$tmp/cepheus-sparql-http"
step 1 sh test/sparql_http.sh "$tmp/cepheus-sparql-http"
rm -rf "$tmp/cepheus-sparql-http"
if [ -n "$RDF_SUITES" ]; then
  step 9 $b/rdf_suite.exe "$RDF_SUITES"
  # the W3C's SPARQL 1.1 and 1.0 suites (rdf-tests/sparql): each failure is a known one, or the step fails
  step 2 $b/sparql_suite.exe "$RDF_SUITES/rdf-tests/sparql" sparql11
  step 2 $b/sparql_suite.exe "$RDF_SUITES/rdf-tests/sparql" sparql10
fi
step 1 env CEPHEUS_TMP="$tmp" $b/server_unit.exe
step 2 $b/server_sim.exe --seeds "${SERVER_SEEDS:-200}"
step 2 $b/live_sim.exe --seeds "${LIVE_SEEDS:-100}"
step 2 $b/questions.exe --seeds "${QUESTION_SEEDS:-300}"
step 4 env CEPHEUS_TMP="$tmp" $b/pairs.exe --seeds "${PAIR_SEEDS:-300}"
step 1 $b/analyze_test.exe --data test/data
# full-text search as a plugin (cepheus_search, carried by the cepheus command): loaded at its first use only, once
# whatever domains ask, a program carrying none, its file sealed, another build or OCaml, a copy of cepheus serving
step 1 env CEPHEUS_TMP="$tmp" $b/search_plugin.exe
step 2 $b/search.exe --seeds "${SEARCH_SEEDS:-100}"
# the parts of reports: time zones against the C library's and PostgreSQL's, exact sums, bags, selection
step 1 $b/reports.exe
step 1 $b/server_tls.exe "$tmp/cepheus-tls"
step 1 $b/server_limits.exe "$tmp/cepheus-limits"
step 1 $b/server_guard.exe "$tmp/cepheus-guard"
step 1 $b/server_transfer.exe "$tmp/cepheus-transfer"
# a replica: its simulation (REPLICA_SEEDS seeds, 300 by default; its stderr: the failures it gives the engines),
# then two real servers over mutual TLS (copy, kill -9, refusals, handover, promote, the old primary following)
step 2 $b/replica_sim.exe --seeds "${REPLICA_SEEDS:-300}" 2> /dev/null
step 1 $b/server_replica.exe "$tmp/cepheus-replica"
# a Raft cluster: its simulation (3 servers, then 5), then three real servers (elections, a follower sending programs
# to the leader, the leader killed under writes, refusals at the peer port)
step 1 $b/raft_sim.exe --seeds "${RAFT_SEEDS:-100}"
step 1 $b/raft_sim.exe --servers 5 --seeds "${RAFT_SEEDS5:-50}"
step 1 $b/server_raft.exe "$tmp/cepheus-raft"
rm -rf "$tmp/cepheus-server"
step 2 $b/server_crash.exe "$tmp/cepheus-server" "${SERVER_KILLS:-20}"
rm -rf "$tmp/cepheus-server"
# the commands of operations: verify, backup and restore on files (to every kind of group, damage named), then the
# restore drill on a real server (a backup while writing, one killed, the server killed, restored whole and to a group)
step 1 env CEPHEUS_TMP="$tmp" $b/ops_unit.exe
rm -rf "$tmp/cepheus-drill"
step 2 $b/server_backup.exe "$tmp/cepheus-drill"
rm -rf "$tmp/cepheus-drill"
step 1 $b/server_observe.exe "$tmp/cepheus-observe"
# erasure: a person erased, compacted, no byte of them in any file (a kill -9 at each step of the compaction, the next
# open finishing it); retention by kind; then on a primary and its replica, and in a backup taken after
step 1 env CEPHEUS_TMP="$tmp" $b/erase.exe
rm -rf "$tmp/cepheus-erase"
step 1 $b/erase_server.exe "$tmp/cepheus-erase-server"
rm -rf "$tmp/cepheus-erase-server"
# the vault keys of erased things: only those that existed at the erasure
step 1 $b/erase_keys_server.exe "$tmp/cepheus-erase-keys"
rm -rf "$tmp/cepheus-erase-keys"
# Celestial's knowledge tool at a server: Why on the wire (protocol 16)
mkdir -p "$tmp/cepheus-know"
step 1 $b/server_know.exe "$tmp/cepheus-know"
rm -rf "$tmp/cepheus-know"
if [ -n "$CESIA_NATIVE" ]; then
  mkdir -p native
  tag=$(cesia run tools/tag.ce)
  install -m 644 _build/default/cesia/native/cepheus.cmxs "native/cepheus-$tag.cmxs"
  install -m 644 _build/default/plugins/cepheus_search.cmxs "native/cepheus_search-$tag.cmxs"
  install -m 644 _build/default/plugins/cepheus_dl.cmxs "native/cepheus_dl-$tag.cmxs"
  install -m 644 _build/default/plugins/cepheus_formula.cmxs "native/cepheus_formula-$tag.cmxs"
  for path in "" --no-spec; do
    cesia test $path cesia/tests > "$tmp/cesia-tests.out" 2>&1 || true
    tail -1 "$tmp/cesia-tests.out" | sed "s/^/cesia tests $path: /"
    tail -1 "$tmp/cesia-tests.out" | grep -q ' passed, 0 failed$' || { cat "$tmp/cesia-tests.out"; exit 1; }
  done
  rm -f "$tmp/cesia-tests.out"
  # A screen of std/live fed by a watch: when this Cesia has std/live.
  printf 'use std/live\n' > "$tmp/has-live.ce"
  if cesia check "$tmp/has-live.ce" > /dev/null 2>&1; then
    for path in "" --no-spec; do
      cesia test $path cesia/screens > "$tmp/cesia-screens.out" 2>&1 || true
      tail -1 "$tmp/cesia-screens.out" | sed "s/^/cesia screens $path: /"
      tail -1 "$tmp/cesia-screens.out" | grep -q ' passed, 0 failed$' || { cat "$tmp/cesia-screens.out"; exit 1; }
    done
  else
    echo "cesia screens: not tested (this Cesia has no std/live)"
  fi
  rm -f "$tmp/has-live.ce" "$tmp/cesia-screens.out"
  sh test/cesia.sh "$tmp" > "$tmp/cesia.out" 2>&1 || { cat "$tmp/cesia.out"; exit 1; }
  tail -4 "$tmp/cesia.out"
  rm -f "$tmp/cesia.out"
else
  echo "cesia client: not tested (no cesia here with its cesia_v1.cmi: set CESIA_NATIVE to its folder)"
fi
