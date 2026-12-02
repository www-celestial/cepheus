#!/usr/bin/env python3
"""PostgreSQL side of the full-text benchmarks (Python 3 standard library and psql; bench/fulltext/giant.sh starts the
server). PGHOST, PGPORT and PGDATABASE say where it is.
  pg_ft.py csv DOCS.jsonl                   the documents as CSV (id, lang, cat, title, body) on stdout
  pg_ft.py load DOCS.jsonl THREADS          the table, COPY, the GIN indexes (THREADS processes each), ANALYZE
  pg_ft.py run rank|match KIND QUERIES.tsv OUT.tsv WARM
The table: docs (id, lang, cat, title, body) and two stored generated columns, tsv_fr = to_tsvector('french', title
|| ' ' || body) for the French rows and tsv_en with 'english' for the English ones (NULL otherwise), a GIN index on
each, the primary key on id. A query reads the column of its language with its configuration:
  term, and, phrase   websearch_to_tsquery(cfg, 'w1 w2') (AND), '"w1 w2 w3"' (<-> phrase: the GIN index finds the
                      rows with every word, the row's tsvector is read again for the positions)
  prefix              to_tsquery(cfg, 'p:*') (the prefix goes through the configuration's dictionary first)
  fuzzy               not available: PostgreSQL's text search has no fuzzy match (pg_trgm on a separate table of the
                      words would be needed); the runner writes no line and says so
  term-filter, and-filter   the same AND cat = K (no index on cat: the GIN result is filtered)
  judged              websearch_to_tsquery(cfg, 'w1 or w2 or ...') (OR)
rank: ORDER BY ts_rank_cd(tsv, q) DESC LIMIT 20 (cover density; every match is ranked); match: LIMIT 20 alone, the
first 20 rows found, no ranking. The latency of a query: psql's \\timing, from the query sent to its rows received
over the Unix socket, plain SQL (parsed and planned each time). WARM passes first, their lines ignored."""
import csv, json, os, re, subprocess, sys

CFG = {'fr': 'french', 'en': 'english'}
HERE = os.path.dirname(os.path.abspath(__file__))
WORD = re.compile(r'[^\W_]+')


def psql(script, capture=True):
    # psql's messages and \timing in English with a decimal point; the text in UTF-8
    env = dict(os.environ, LC_ALL='C', PGCLIENTENCODING='UTF8')
    p = subprocess.run(['psql', '-X', '-A', '-t', '-q', '-v', 'ON_ERROR_STOP=1'], input=script, text=True,
                       encoding='utf-8', capture_output=capture, env=env)
    if p.returncode != 0:
        sys.exit(f'pg_ft.py: psql failed\n{p.stderr if capture else ""}')
    return p.stdout


def to_csv(docs):
    w = csv.writer(sys.stdout, lineterminator='\n')
    with open(docs, encoding='utf-8') as f:
        for line in f:
            d = json.loads(line)
            w.writerow((d['id'], d['lang'], d['cat'], d['title'], d['text']))


def load(docs, threads):
    gen = lambda l: (f"tsv_{l} tsvector GENERATED ALWAYS AS (CASE WHEN lang = '{l}' THEN "
                     f"to_tsvector('{CFG[l]}'::regconfig, title || ' ' || body) END) STORED")
    prog = f"python3 -I {HERE}/pg_ft.py csv {docs}"
    out = psql(f"""
\\timing on
SELECT pg_backend_pid() AS pid \\gset
\\setenv PID :pid
DROP TABLE IF EXISTS docs;
CREATE TABLE docs (id integer NOT NULL, lang text NOT NULL, cat integer NOT NULL, title text NOT NULL,
  body text NOT NULL, {gen('fr')}, {gen('en')});
\\echo @@ copy
\\copy docs (id, lang, cat, title, body) FROM PROGRAM '{prog}' WITH (FORMAT csv)
SET maintenance_work_mem = '512MB';
SET max_parallel_maintenance_workers = {max(0, threads - 1)};
\\echo @@ gin_fr
CREATE INDEX docs_fr ON docs USING gin (tsv_fr);
\\echo @@ gin_en
CREATE INDEX docs_en ON docs USING gin (tsv_en);
\\echo @@ pkey
ALTER TABLE docs ADD PRIMARY KEY (id);
\\echo @@ analyze
ANALYZE docs;
CHECKPOINT;
\\echo @@ end
\\! awk '/VmHWM/ {{print "backend_hwm_kb", $2}}' /proc/$PID/status
SELECT 'sizes', count(*), pg_total_relation_size('docs'), pg_relation_size('docs'),
  pg_total_relation_size('docs') - pg_relation_size('docs') - pg_indexes_size('docs'),
  pg_relation_size('docs_fr'), pg_relation_size('docs_en'), pg_relation_size('docs_pkey') FROM docs;
""")
    steps, cur, hwm, sizes = {}, None, 0, None
    for line in out.splitlines():
        if line.startswith('@@ '):
            cur = line[3:]
        elif line.startswith('Time: ') and cur:
            steps[cur] = steps.get(cur, 0) + float(line.split()[1]) / 1e3
        elif line.startswith('backend_hwm_kb'):
            hwm = int(line.split()[1])
        elif line.startswith('sizes|'):
            sizes = [int(x) for x in line.split('|')[1:]]
    n, total, heap, toast, gfr, gen_, pk = sizes
    print(f'pg load docs {n} copy_s {steps.get("copy", 0):.2f} gin_fr_s {steps.get("gin_fr", 0):.2f} '
          f'gin_en_s {steps.get("gin_en", 0):.2f} pkey_s {steps.get("pkey", 0):.2f} '
          f'analyze_s {steps.get("analyze", 0):.2f} backend_hwm_mb {hwm // 1024} '
          f'size_total {total} heap {heap} toast {toast} gin_fr {gfr} gin_en {gen_} pkey {pk} '
          f'gin_threads {max(1, threads)}')


def lit(s):
    return "'" + s.replace("'", "''") + "'"


def query_sql(mode, kind, lang, text, filt):
    cfg = CFG[lang]
    if kind == 'prefix':
        tq = f"to_tsquery('{cfg}', {lit(text + ':*')})"
    elif kind == 'phrase':
        tq = f"websearch_to_tsquery('{cfg}', {lit(chr(34) + text + chr(34))})"
    elif kind == 'judged':
        ws = [w for w in WORD.findall(text) if w.lower() != 'or']    # or between words is websearch's OR
        tq = f"websearch_to_tsquery('{cfg}', {lit(' or '.join(ws))})"
    else:
        tq = f"websearch_to_tsquery('{cfg}', {lit(text)})"
    where = f' AND cat = {int(filt.split("=", 1)[1])}' if filt != '-' else ''
    col = f'tsv_{lang}'
    if mode == 'rank':
        return f'SELECT id FROM docs, {tq} AS q WHERE {col} @@ q{where} ORDER BY ts_rank_cd({col}, q) DESC LIMIT 20;'
    return f'SELECT id FROM docs WHERE {col} @@ {tq}{where} LIMIT 20;'


def run(mode, kind, queries, out, warm):
    if kind == 'fuzzy':
        open(out, 'w').close()
        print('pg: fuzzy is not available (no fuzzy match in PostgreSQL text search)', file=sys.stderr)
        return
    qs = [l.rstrip('\n').split('\t') for l in open(queries, encoding='utf-8') if l.strip()]
    script = ['\\timing on']
    for p in range(warm + 1):
        tag = '@@W' if p < warm else '@@'
        for q in qs:
            script.append(f'\\echo {tag} {q[0]}')
            script.append(query_sql(mode, kind, q[1], q[2], q[3]))
    res = psql('\n'.join(script) + '\n')
    rows, cur, ids = [], None, []
    for line in res.splitlines():
        if line.startswith('@@W '):
            cur = None
        elif line.startswith('@@ '):
            cur, ids = line[3:], []
        elif cur is None:
            continue
        elif line.startswith('Time: '):
            us = round(float(line.split()[1]) * 1000)
            if not ids:
                rows.append(f'{cur}\t0\t-1\t{us}')
            rows += [f'{cur}\t{i + 1}\t{d}\t{us}' for i, d in enumerate(ids)]
            cur = None
        elif line.strip():
            ids.append(line.strip())
    with open(out, 'w', encoding='utf-8') as o:
        o.write('\n'.join(rows) + '\n')


if __name__ == '__main__':
    a = sys.argv[1:]
    if a[:1] == ['csv'] and len(a) == 2:
        to_csv(a[1])
    elif a[:1] == ['load'] and len(a) == 3:
        load(a[1], int(a[2]))
    elif a[:1] == ['run'] and len(a) == 6 and a[1] in ('rank', 'match'):
        run(a[1], a[2], a[3], a[4], int(a[5]))
    else:
        sys.exit(__doc__)
