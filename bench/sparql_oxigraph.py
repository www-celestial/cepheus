# SPARQL queries timed in one process on an Oxigraph store (pyoxigraph), as bench/qbench.ml times Cepheus: each query
# file N rounds after one not counted, its answer read whole; a line a query.
#   python -I sparql_oxigraph.py STORE_DIR ROUNDS [--load FILE] QUERY.rq...
import sys, time
from pyoxigraph import Store, RdfFormat
args = sys.argv[1:]
store_dir, rounds = args[0], int(args[1])
rest = args[2:]
store = Store(store_dir)
if rest and rest[0] == "--load":
    f = rest[1]; rest = rest[2:]
    store.bulk_load(path=f, format=RdfFormat.from_extension(f.rsplit(".", 1)[1]))
    store.flush()
for f in rest:
    q = open(f).read()
    if f.endswith(".ru"):
        # an update once, then flushed (RocksDB's write-ahead log is not forced at each transaction)
        t = time.perf_counter(); store.update(q); store.flush(); ms = (time.perf_counter() - t) * 1000
        print("%s rows -1 median %.3f ms min %.3f ms n=1" % (f.rsplit("/", 1)[-1], ms, ms), flush=True)
        continue
    def run():
        t = time.perf_counter()
        r = store.query(q)
        n = 0
        if isinstance(r, bool):
            n = 1
        else:
            for s in r:
                for v in s:
                    pass
                n += 1
        return n, (time.perf_counter() - t) * 1000
    n, _ = run()
    ts = sorted(run()[1] for _ in range(rounds))
    print("%s rows %d median %.3f ms min %.3f ms n=%d" % (f.rsplit("/", 1)[-1], n, ts[rounds // 2], ts[0], rounds), flush=True)
