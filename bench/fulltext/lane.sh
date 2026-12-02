#!/bin/sh
# A bench lane of the machine: LANE_LOCK names its file, which holds "main" when the lane is free; LANE_CPUS its CPUs.
#   lane.sh WHAT CMD ...   take the lane (the file then holds "fulltext bench WHAT HH:MM"), run CMD (LANE_CPUS in its
#                          environment: giant.sh pins every process to them), give the lane back, CMD's exit status
# Sourced (. lane.sh with LANE_SOURCED=1): lane_take WHAT and lane_free, for run.sh.
lane_take() {
  : "${LANE_LOCK:?set LANE_LOCK, the lane's file}" "${LANE_CPUS:?set LANE_CPUS, the lane's CPUs}"
  cur=$(cat "$LANE_LOCK")
  [ "$cur" = main ] || { echo "lane.sh: the lane is busy: $cur" >&2; return 1; }
  LANE_ENTRY="fulltext bench $1 $(date +%H:%M)"
  printf '%s\n' "$LANE_ENTRY" > "$LANE_LOCK"
  sleep 1
  cur=$(cat "$LANE_LOCK")
  [ "$cur" = "$LANE_ENTRY" ] || { echo "lane.sh: the lane was taken meanwhile: $cur" >&2; return 1; }
  export LANE_CPUS
}
lane_free() {
  [ -n "${LANE_ENTRY:-}" ] && [ "$(cat "$LANE_LOCK")" = "$LANE_ENTRY" ] && printf 'main\n' > "$LANE_LOCK"
  LANE_ENTRY=
}
if [ -z "${LANE_SOURCED:-}" ]; then
  set -u
  what=$1; shift
  lane_take "$what" || exit 1
  trap lane_free EXIT INT TERM
  "$@"
fi
