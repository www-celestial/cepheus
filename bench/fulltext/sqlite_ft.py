#!/usr/bin/env python3
"""SQLite FTS5 side of the full-text benchmarks (Python 3 standard library: the sqlite3 module, SQLite 3.54 here).
  sqlite_ft.py load DOCS.jsonl DB         one file: the table docs and two FTS5 tables over it, in one transaction
  sqlite_ft.py run DB KIND QUERIES.tsv OUT.tsv WARM
docs (id INTEGER PRIMARY KEY, lang, cat, title, body); fts_fr and fts_en: FTS5 tables with external content (they
index docs' title and body, store no copy of them): fts_en tokenize 'porter unicode61 remove_diacritics 2' (Porter
stemmer), fts_fr tokenize 'unicode61 remove_diacritics 2': FTS5 has no French stemmer (and no stop words in either).
The defaults otherwise (journal, synchronous FULL, automerge; no 'optimize', no prefix index); the reader opens the
file read-only with mmap_size 4 GB. A query reads the table of its language; every token is quoted (FTS5 syntax):
  term, and     "w1" "w2" (implicit AND)        phrase   "w1 w2 w3"        prefix   "p"* (a scan of the terms)
  fuzzy         not available: FTS5 has no fuzzy match (the runner writes no line and says so)
  term-filter, and-filter   the same, joined to docs on rowid, AND docs.cat = K
  judged        "w1" OR "w2" OR ...
ranked by bm25() (k1 1.2, b 0.75; every match is scored), LIMIT 20. The latency of a query: execute and fetch all,
by time.perf_counter_ns, in this process (no client-server hop). WARM passes first, untimed."""
import json, os, re, sqlite3, sys, time

TOK = {'fr': 'unicode61 remove_diacritics 2', 'en': 'porter unicode61 remove_diacritics 2'}
WORD = re.compile(r'[^\W_]+')


def load(docs, db):
    if os.path.exists(db):
        os.remove(db)
    t0 = time.monotonic()
    c = sqlite3.connect(db, isolation_level=None)
    c.execute('BEGIN')
    c.execute('CREATE TABLE docs (id INTEGER PRIMARY KEY, lang TEXT NOT NULL, cat INTEGER NOT NULL, '
              'title TEXT NOT NULL, body TEXT NOT NULL)')

    def rows():
        with open(docs, encoding='utf-8') as f:
            for line in f:
                d = json.loads(line)
                yield d['id'], d['lang'], d['cat'], d['title'], d['text']

    c.executemany('INSERT INTO docs VALUES (?, ?, ?, ?, ?)', rows())
    t1 = time.monotonic()
    for l in ('fr', 'en'):
        c.execute(f"CREATE VIRTUAL TABLE fts_{l} USING fts5(title, body, content='docs', content_rowid='id', "
                  f"tokenize='{TOK[l]}')")
        c.execute(f"INSERT INTO fts_{l} (rowid, title, body) SELECT id, title, body FROM docs WHERE lang = '{l}'")
    c.execute('COMMIT')
    c.close()
    t2 = time.monotonic()
    n = sqlite3.connect(db).execute('SELECT count(*) FROM docs').fetchone()[0]
    parts = ''
    try:
        r = sqlite3.connect(db).execute("SELECT CASE WHEN name LIKE 'fts_fr%' THEN 'fts_fr' WHEN name LIKE 'fts_en%' "
                                        "THEN 'fts_en' ELSE 'docs' END, sum(pgsize) FROM dbstat GROUP BY 1").fetchall()
        parts = ' ' + ' '.join(f'{k} {v}' for k, v in sorted(r))
    except sqlite3.Error:
        pass
    s = t2 - t0
    print(f'sqlite load docs {n} secs {s:.2f} docs_per_s {n / s:.0f} insert_s {t1 - t0:.2f} fts_s {t2 - t1:.2f} '
          f'size {os.path.getsize(db)}{parts} threads 1')


def match(kind, text):
    if kind == 'phrase':
        return '"' + text.replace('"', '') + '"'
    if kind == 'prefix':
        return '"' + text + '"*'
    ws = ['"' + w + '"' for w in WORD.findall(text)]
    return (' OR ' if kind == 'judged' else ' ').join(ws)


def run(db, kind, queries, out, warm):
    if kind == 'fuzzy':
        open(out, 'w').close()
        print('sqlite: fuzzy is not available (no fuzzy match in FTS5)', file=sys.stderr)
        return
    c = sqlite3.connect(f'file:{db}?mode=ro', uri=True)
    c.execute('PRAGMA mmap_size = 4294967296')
    qs = [l.rstrip('\n').split('\t') for l in open(queries, encoding='utf-8') if l.strip()]
    sql = {}
    for l in ('fr', 'en'):
        sql[(l, False)] = f'SELECT rowid FROM fts_{l} WHERE fts_{l} MATCH ? ORDER BY bm25(fts_{l}) LIMIT 20'
        sql[(l, True)] = (f'SELECT f.rowid FROM fts_{l} f JOIN docs d ON d.id = f.rowid WHERE fts_{l} MATCH ? '
                          f'AND d.cat = ? ORDER BY bm25(fts_{l}) LIMIT 20')
    prepared = [(q[0], sql[(q[1], q[3] != '-')], (match(kind, q[2]),) +
                 ((int(q[3].split('=', 1)[1]),) if q[3] != '-' else ())) for q in qs]
    rows = []
    for p in range(warm + 1):
        rows = []
        for qid, s, args in prepared:
            t0 = time.perf_counter_ns()
            ids = [r[0] for r in c.execute(s, args).fetchall()]
            us = (time.perf_counter_ns() - t0) // 1000
            if not ids:
                rows.append(f'{qid}\t0\t-1\t{us}')
            rows += [f'{qid}\t{i + 1}\t{d}\t{us}' for i, d in enumerate(ids)]
    with open(out, 'w', encoding='utf-8') as o:
        o.write('\n'.join(rows) + '\n')


if __name__ == '__main__':
    a = sys.argv[1:]
    if a[:1] == ['load'] and len(a) == 3:
        load(a[1], a[2])
    elif a[:1] == ['run'] and len(a) == 6:
        run(a[1], a[2], a[3], a[4], int(a[5]))
    else:
        sys.exit(__doc__)
