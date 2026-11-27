# The medians and extremes of bench/el_giants.sh's results: per ontology and run, the reasoning time (ours:
# saturation and taxonomy, classify_ms; the giants': their classify_ms), the peak resident memory, time-outs.
# python3 -I bench/el_stats.py OUTDIR/results.jsonl
import json, sys, statistics
rows = {}
for line in open(sys.argv[1]):
    r = json.loads(line)
    res = r.get("result") or {}
    key = (r["ontology"], r["run"])
    t = res.get("classify_ms")
    rss = res.get("peak_rss_kb")
    out = rows.setdefault(key, {"t": [], "rss": [], "timeouts": 0, "errors": 0})
    if res.get("timeout"): out["timeouts"] += 1
    elif t is None: out["errors"] += 1
    else:
        out["t"].append(float(t))
        if rss: out["rss"].append(int(rss))
print("| ontology | run | n | median ms | min | max | peak RSS MB | time-outs |")
print("|---|---|---|---|---|---|---|---|")
for (o, run), v in sorted(rows.items()):
    ts = v["t"]
    if ts:
        print("| %s | %s | %d | %.1f | %.1f | %.1f | %s | %d |" % (o, run, len(ts), statistics.median(ts), min(ts), max(ts),
              ("%.0f" % (statistics.median(v["rss"]) / 1024)) if v["rss"] else "-", v["timeouts"]))
    else:
        print("| %s | %s | 0 | - | - | - | - | %d (errors %d) |" % (o, run, v["timeouts"], v["errors"]))
