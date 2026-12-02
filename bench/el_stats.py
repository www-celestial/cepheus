# The medians and extremes of bench/el_giants.sh's results: per ontology and run, the reasoning time (ours: the
# index, the saturation and the taxonomy, classify_ms; the giants': reason_ms, ELK's reasoner made and its
# classification, Konclude's own), the parse time, the peak resident memory, time-outs; then, per ontology, the
# ratio of the medians of a giant's run to ours on as many threads, with the two-sided exact p-value of the
# Mann-Whitney U test (every ordering of the two samples equally likely under the null hypothesis).
# python3 -I bench/el_stats.py OUTDIR/results.jsonl
import itertools, json, sys, statistics
rows = {}
for line in open(sys.argv[1]):
    r = json.loads(line)
    res = r.get("result") or {}
    key = (r["ontology"], r["run"])
    t = res.get("reason_ms", res.get("classify_ms"))
    if res.get("status") not in (None, "ok"): t = None
    rss = res.get("peak_rss_kb")
    out = rows.setdefault(key, {"t": [], "load": [], "rss": [], "timeouts": 0, "errors": 0})
    if res.get("timeout"): out["timeouts"] += 1
    elif t is None: out["errors"] += 1
    else:
        out["t"].append(float(t))
        if res.get("load_ms") is not None: out["load"].append(float(res["load_ms"]))
        if rss: out["rss"].append(int(rss))
med = lambda xs: ("%.0f" % statistics.median(xs)) if xs else "-"
print("| ontology | run | n | median ms | min | max | parse ms | peak RSS MB | time-outs |")
print("|---|---|---|---|---|---|---|---|---|")
for (o, run), v in sorted(rows.items()):
    ts = v["t"]
    if ts:
        print("| %s | %s | %d | %.1f | %.1f | %.1f | %s | %s | %d |" % (o, run, len(ts), statistics.median(ts), min(ts), max(ts),
              med(v["load"]), ("%.0f" % (statistics.median(v["rss"]) / 1024)) if v["rss"] else "-", v["timeouts"]))
    else:
        print("| %s | %s | 0 | - | - | - | - | - | %d (errors %d) |" % (o, run, v["timeouts"], v["errors"]))

def mann_whitney_p(a, b):
    # exact two-sided p of U by enumerating the positions of a's values among all (ties count a half)
    def u(xs, ys): return sum(1.0 if x < y else 0.5 if x == y else 0.0 for x in xs for y in ys)
    u0 = u(a, b); n = len(a); allv = a + b; mean = len(a) * len(b) / 2.0
    count = tot = 0
    for idx in itertools.combinations(range(len(allv)), n):
        s = set(idx); xs = [allv[i] for i in idx]; ys = [allv[i] for i in range(len(allv)) if i not in s]
        tot += 1
        if abs(u(xs, ys) - mean) >= abs(u0 - mean) - 1e-9: count += 1
    return count / tot

print()
print("| ontology | giant | ours | giant / ours (medians) | Mann-Whitney p |")
print("|---|---|---|---|---|")
for o in sorted({o for (o, _) in rows}):
    for g in ("elk1", "elk4", "konclude1", "konclude4", "hermit1", "openllet1"):
        ours = "cepheus" + g[-1]
        a, b = rows.get((o, ours), {}).get("t", []), rows.get((o, g), {}).get("t", [])
        if a and b:
            p = mann_whitney_p(a, b) if len(a) > 1 and len(b) > 1 else float("nan")
            print("| %s | %s | %s | %.2f | %.4f |" % (o, g, ours, statistics.median(b) / statistics.median(a), p))
