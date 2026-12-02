#!/bin/sh
# The corpus of the full-text benchmarks: MIRACL v1.0 fr and en (Hugging Face, Apache 2.0), under FT (default
# ~/.cache/fulltext). Each file of bench/fulltext/miracl.sha256 goes into its own new empty folder FT/dl/<path>, its
# SHA-256 is checked against the list (and recorded in FT/SHA256SUMS) before any use; a corpus file is then scanned
# (judged passages and distractor candidates into FT/work/parts) and deleted: 7 GB are fetched, at most one file
# (< 100 MB) is on disk at a time, the candidates take ~1.4 GB until build.
#   corpus.sh fetch      download, check, scan (a file already scanned is skipped: the command resumes)
#   corpus.sh build      FT/corpus/docs.jsonl, docs-small.jsonl, stats.txt, qrels.tsv and FT/queries/judged.tsv
#   corpus.sh queries    FT/queries/<kind>.tsv (bench/fulltext/corpus.py says how each set is drawn)
#   corpus.sh pack       compress the parts (zstd, a third of their size): fetch and build read them so, and a later
#                        fetch of the files not yet scanned does not download the others again
#   corpus.sh clean      delete FT/work (the candidates) once build is done
# FILES_FR=N, FILES_EN=N (fetch and build): only the language's first N corpus files (docs-0 to docs-N-1; fr has 30,
# en 66). The corpus of 2026-11-27 was built with FILES_EN=24 (the line fell to 170 KB/s): fr 500 MB, en 269 MB.
set -eu
FT=${FT:-$HOME/.cache/fulltext}
here=$(cd "$(dirname "$0")" && pwd)
REV_CORPUS=d921ec7e349ce0d28daf30b2da9da5ee698bef0d
REV_TOPICS=5be20db9509754dadad47689368639fcec739c00
py() { nice -n 15 python3 -I "$@"; }

fetch_one() { # sum path -> FT/dl/<flat>/<name>, checked
  sum=$1; path=$2; name=$(basename "$path"); dir="$FT/dl/$(echo "$path" | tr / _)"
  case "$path" in miracl-corpus-*) url="https://huggingface.co/datasets/miracl/miracl-corpus/resolve/$REV_CORPUS/$path" ;;
                  *) url="https://huggingface.co/datasets/miracl/miracl/resolve/$REV_TOPICS/$path" ;; esac
  if [ ! -f "$dir/$name" ] || ! echo "$sum  $dir/$name" | sha256sum -c --quiet - 2>/dev/null; then
    rm -rf "$dir"; mkdir -p "$dir"
    nice -n 15 curl -fsSL --retry 20 --retry-delay 15 --retry-all-errors -o "$dir/$name" "$url"
    echo "$sum  $dir/$name" | sha256sum -c --quiet - || { echo "corpus.sh: bad SHA-256 for $path" >&2; exit 1; }
  fi
  grep -q "^$sum  dl/" "$FT/SHA256SUMS" 2>/dev/null || echo "$sum  dl/$(echo "$path" | tr / _)/$name" >> "$FT/SHA256SUMS"
  got="$dir/$name"
}

case "${1:-}" in
fetch)
  mkdir -p "$FT/work/parts" "$FT/work/miracl"
  grep -v '^#' "$here/miracl.sha256" | grep -v miracl-corpus | while read -r sum path; do
    fetch_one "$sum" "$path"; cp "$got" "$FT/work/miracl/"
  done
  grep -v '^#' "$here/miracl.sha256" | grep miracl-corpus | while read -r sum path; do
    lang=$(echo "$path" | sed 's/.*-v1.0-\(..\)\/.*/\1/'); part="$FT/work/parts/$lang-$(basename "$path" .jsonl.gz).part"
    { [ -f "$part" ] || [ -f "$part.zst" ]; } && continue
    n=$(basename "$path" .jsonl.gz | sed 's/docs-//'); max=$( [ "$lang" = fr ] && echo "${FILES_FR:-1000}" || echo "${FILES_EN:-1000}")
    [ "$n" -lt "$max" ] || continue
    fetch_one "$sum" "$path"
    py "$here/corpus.py" scan "$lang" "$got" "$FT/work/miracl/qrels.miracl-v1.0-$lang-dev.tsv" "$part"
    rm -rf "$(dirname "$got")"
  done ;;
build) py "$here/corpus.py" build "$FT/work" "$FT/corpus" "$FT/queries" ;;
queries) py "$here/corpus.py" queries "$FT/corpus" "$FT/queries" ;;
pack) for f in "$FT"/work/parts/*.part; do [ -f "$f" ] && nice -n 15 zstd -q -T2 -10 --rm "$f"; done ;;
clean) rm -rf "$FT/work" ;;
*) sed -n '2,14p' "$0"; exit 2 ;;
esac
