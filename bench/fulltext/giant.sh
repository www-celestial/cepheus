#!/bin/sh
# One side of the full-text benchmarks, built and run the same way for each (each side's script says its method).
#   giant.sh tools                         compile the Tantivy and Lucene programs into FT (once)
#   giant.sh load SIDE DOCS.jsonl IDX      build SIDE's index of DOCS into IDX (made anew); prints the side's own line,
#                                          "size_bytes N" (du of what it wrote) and measure.py's line (wall clock,
#                                          peak resident set of the loader, of the server, the load average)
#   giant.sh start SIDE IDX | stop SIDE IDX    the servers: pg and pg-match (PostgreSQL on IDX/data), meili, cepheus
#   giant.sh run SIDE IDX KIND.tsv OUT.tsv  one timed pass over the queries of KIND.tsv after WARM untimed ones; OUT:
#                                          qid TAB rank TAB docid TAB latency_us, a line a hit, "qid 0 -1 us" for none
# SIDE: pg (ranked by ts_rank_cd) | pg-match (the same index, no ranking) | sqlite | tantivy | lucene | meili | cepheus
# Environment: FT (default ~/.cache/fulltext: the toolchains, the Meilisearch binary); LANE_CPUS: a taskset CPU list
# (every process of the side, servers included, runs on it; unset: not pinned); THREADS (index build threads,
# default 4); WARM (1); PGPORT (5561); MEILI_PORT (7761); CAP (bytes, see measure). Everything runs under nice -n 15.
set -eu
FT=${FT:-$HOME/.cache/fulltext}
here=$(cd "$(dirname "$0")" && pwd)
THREADS=${THREADS:-4}; WARM=${WARM:-1}; export WARM
PGPORT=${PGPORT:-5561}; MEILI_PORT=${MEILI_PORT:-7761}
TANTIVY=$FT/tantivy-target/release/ft-tantivy
# Lucene decodes postings with the Vector API when it can, and calls madvise through java.lang.foreign
JAVA="java --add-modules jdk.incubator.vector --enable-native-access=ALL-UNNAMED"
LUCENE_CP=$FT/lucene/classes:$(ls "$FT"/lucene/dl-*/*.jar 2>/dev/null | tr '\n' ':')
MEILI=$FT/meili/dl-bin-v1.58.0/meilisearch-linux-amd64
pin() { if [ -n "${LANE_CPUS:-}" ]; then nice -n 15 taskset -c "$LANE_CPUS" "$@"; else nice -n 15 "$@"; fi; }
# a load is stopped if FT holds more than CAP bytes (default 7.6 GB: the budget of the folder is 8 GB)
measure() { pin python3 -I "$here/measure.py" --cap "$FT" "${CAP:-7600000000}" "$@"; }
size() { echo "size_bytes $(du -sb "$1" | cut -f1)"; }
pgenv() { export PGHOST="$1/sock" PGPORT PGDATABASE=postgres; }

start() { # side idx
  case "$1" in
  pg|pg-match)
    pgenv "$2"
    if [ ! -d "$2/data" ]; then
      mkdir -p "$2/sock"
      initdb -D "$2/data" -A trust -E UTF8 --locale=C.UTF-8 > /dev/null
      cat >> "$2/data/postgresql.conf" <<EOF
listen_addresses = ''
unix_socket_directories = '$2/sock'
port = $PGPORT
shared_buffers = 512MB
work_mem = 64MB
maintenance_work_mem = 512MB
max_parallel_workers_per_gather = 0
max_parallel_maintenance_workers = $((THREADS - 1))
max_wal_size = 1GB
EOF
    fi
    pin pg_ctl -D "$2/data" -l "$2/log" -w start > /dev/null ;;
  meili)
    mkdir -p "$2"
    # nice and taskset exec the server: $! is its pid (a shell function in the background would fork a subshell)
    tsk=; [ -n "${LANE_CPUS:-}" ] && tsk="taskset -c $LANE_CPUS"
    nice -n 15 $tsk "$MEILI" --db-path "$2/data.ms" --http-addr "127.0.0.1:$MEILI_PORT" --env development \
      --no-analytics --max-indexing-threads "$THREADS" --max-indexing-memory 1536MiB --log-level WARN > "$2/log" 2>&1 &
    echo $! > "$2/pid"
    for _ in $(seq 600); do
      curl -fs "http://127.0.0.1:$MEILI_PORT/health" > /dev/null 2>&1 && return 0; sleep 0.1
    done
    echo "giant.sh: meilisearch did not start" >&2; exit 1 ;;
  cepheus) [ -n "${CEPHEUS_START:-}" ] && pin $CEPHEUS_START "$2" || true ;;
  esac
}

stop() { # side idx
  case "$1" in
  pg|pg-match) pgenv "$2"; pg_ctl -D "$2/data" -m fast -w stop > /dev/null ;;
  meili) if [ -f "$2/pid" ]; then kill "$(cat "$2/pid")" 2> /dev/null || true
           while kill -0 "$(cat "$2/pid")" 2> /dev/null; do sleep 0.1; done; rm -f "$2/pid"; fi ;;
  cepheus) [ -n "${CEPHEUS_STOP:-}" ] && $CEPHEUS_STOP "$2" || true ;;
  esac
}

case "${1:-}" in
tools)
  mkdir -p "$FT/lucene/classes"
  javac -d "$FT/lucene/classes" -cp "$LUCENE_CP" "$here/lucene/FtLucene.java"
  (cd "$here/tantivy" && RUSTUP_HOME=$FT/rustup CARGO_HOME=$FT/cargo CARGO_TARGET_DIR=$FT/tantivy-target \
     nice -n 15 cargo build --release --locked -j 2) ;;
load)
  side=$2; docs=$3; idx=$4
  [ "$side" = pg-match ] && side=pg
  rm -rf "$idx"; mkdir -p "$idx"
  case "$side" in
  pg)
    start pg "$idx"; pgenv "$idx"
    measure -- python3 -I "$here/pg_ft.py" load "$docs" "$THREADS"
    stop pg "$idx"; size "$idx/data" ;;
  sqlite) measure -- python3 -I "$here/sqlite_ft.py" load "$docs" "$idx/docs.db"; size "$idx" ;;
  tantivy) measure -- "$TANTIVY" load "$docs" "$idx/index" "$THREADS"; size "$idx/index" ;;
  lucene) measure -- $JAVA -Xms1g -Xmx1500m -cp "$LUCENE_CP" FtLucene load "$docs" "$idx/index" "$THREADS"
          size "$idx/index" ;;
  meili)
    start meili "$idx"
    cat "$idx/pid" > "$idx/pids"
    measure --pids "$idx/pids" -- python3 -I "$here/meili_ft.py" load "$docs" "127.0.0.1:$MEILI_PORT"
    stop meili "$idx"; size "$idx/data.ms" ;;
  cepheus)
    # ============================== THE CEPHEUS HOOK (load) ==============================
    # CEPHEUS_LOAD is run as: $CEPHEUS_LOAD DOCS.jsonl IDX   (builds the index into IDX; prints its own figures);
    # with a server, CEPHEUS_START IDX before and CEPHEUS_STOP IDX after (and CEPHEUS_PIDS: a file of its pids)
    : "${CEPHEUS_LOAD:?set CEPHEUS_LOAD, the command that builds the Cepheus index}"
    start cepheus "$idx"
    measure ${CEPHEUS_PIDS:+--pids "$CEPHEUS_PIDS"} -- $CEPHEUS_LOAD "$docs" "$idx"
    stop cepheus "$idx"; size "$idx" ;;
  *) echo "giant.sh: no side $side" >&2; exit 2 ;;
  esac ;;
start) start "$2" "$3" ;;
stop) stop "$2" "$3" ;;
run)
  side=$2; idx=$3; q=$4; out=$5; kind=$(basename "$q" .tsv)
  case "$side" in
  pg) pgenv "$idx"; pin python3 -I "$here/pg_ft.py" run rank "$kind" "$q" "$out" "$WARM" ;;
  pg-match) pgenv "$idx"; pin python3 -I "$here/pg_ft.py" run match "$kind" "$q" "$out" "$WARM" ;;
  sqlite) pin python3 -I "$here/sqlite_ft.py" run "$idx/docs.db" "$kind" "$q" "$out" "$WARM" ;;
  tantivy) pin "$TANTIVY" run "$idx/index" "$kind" "$q" "$out" "$WARM" ;;
  lucene) pin $JAVA -Xms512m -Xmx1g -cp "$LUCENE_CP" FtLucene run "$idx/index" "$kind" "$q" "$out" "$WARM" ;;
  meili) pin python3 -I "$here/meili_ft.py" run "127.0.0.1:$MEILI_PORT" "$kind" "$q" "$out" "$WARM" ;;
  cepheus)
    # ============================== THE CEPHEUS HOOK (run) ===============================
    # CEPHEUS_RUN is run as: $CEPHEUS_RUN IDX KIND.tsv OUT.tsv   (KIND and WARM in its environment): WARM untimed
    # passes over KIND.tsv, then one timed pass written to OUT.tsv: qid TAB rank TAB docid TAB latency_us, a line a
    # hit (rank 1 to 20, best first), "qid TAB 0 TAB -1 TAB latency_us" for a query without hit; an empty OUT for a
    # kind it cannot do. Each query on one thread, its latency from the query given to its 20 ids known.
    : "${CEPHEUS_RUN:?set CEPHEUS_RUN, the command that runs a query file on the Cepheus index}"
    KIND=$kind pin $CEPHEUS_RUN "$idx" "$q" "$out" ;;
  *) echo "giant.sh: no side $side" >&2; exit 2 ;;
  esac ;;
*) sed -n '2,16p' "$0"; exit 2 ;;
esac
