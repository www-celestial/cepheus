#!/usr/bin/env python3
"""Meilisearch side of the full-text benchmarks (Python 3 standard library: http.client; bench/fulltext/giant.sh
starts the server, v1.58.0, MIT).
  meili_ft.py load DOCS.jsonl HOST:PORT        the index docs: its settings first, then the documents, NDJSON
                                               batches of 50,000; the time runs until the last task has succeeded
  meili_ft.py run HOST:PORT KIND QUERIES.tsv OUT.tsv WARM
Documents: id, lang, cat, title_fr and text_fr or title_en and text_en. Settings: searchableAttributes the four
text fields, filterableAttributes cat and lang (facetSearch off: no facet search is asked), proximityPrecision byWord
(the default; MEILI_PROXIMITY=byAttribute for the smaller index), localizedAttributes *_fr in fra and *_en in eng (the tokenizer's
language; Meilisearch normalises but does not stem), the default ranking rules (words, typo, proximity, attribute,
sort, exactness) and typo tolerance (1 typo from 5 letters, 2 from 9). A query searches the two fields of its
language (attributesToSearchOn, locales):
  term, and, term-filter, and-filter   q, matchingStrategy all (every word); filter "cat = K"
  phrase   q "w1 w2 w3"      prefix   q p (the last word of a query is always a prefix too)
  fuzzy    q the misspelt word (typo tolerance)      judged   q the question, matchingStrategy frequency
           (MEILI_MATCHING=last: the default strategy, which drops the last words first)
Every word of every query is also matched as a prefix (last word) and with typos: Meilisearch has no exact-only
mode a request can ask. limit 20, attributesToRetrieve id. The latency of a query: the HTTP request sent on a kept
alive connection to its response read and decoded, by time.perf_counter_ns: it includes HTTP and JSON, which the
embedded engines do not pay. WARM passes first, untimed."""
import http.client, json, os, sys, time

LOC = {'fr': 'fra', 'en': 'eng'}
# judged: frequency drops the question's most frequent words until documents match; last (the default) drops its
# last words first, which empties a question ("Quels sont les principes de la Charte ...") of its subject first
JUDGED = os.environ.get('MEILI_MATCHING', 'frequency')
# byWord (the default) keeps the distance of every pair of words for the proximity rule: an index of 13 to 15 times
# the text here; byAttribute keeps only whether two words share a field: much smaller, proximity coarser
PROXIMITY = os.environ.get('MEILI_PROXIMITY', 'byWord')


class Client:
    def __init__(self, addr):
        host, port = addr.rsplit(':', 1)
        self.c = http.client.HTTPConnection(host, int(port), timeout=600)

    def call(self, method, path, body=None, ctype='application/json'):
        data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
        self.c.request(method, path, body=data, headers={'Content-Type': ctype} if data is not None else {})
        r = self.c.getresponse()
        raw = r.read()
        if r.status >= 300:
            sys.exit(f'meili_ft.py: {method} {path}: {r.status} {raw[:500]!r}')
        return json.loads(raw) if raw else None

    def wait(self, uid):
        while True:
            t = self.call('GET', f'/tasks/{uid}')
            if t['status'] in ('succeeded', 'failed', 'canceled'):
                if t['status'] != 'succeeded':
                    sys.exit(f'meili_ft.py: task {uid} {t["status"]}: {t.get("error")}')
                return t
            time.sleep(0.5)


def load(docs, addr):
    c = Client(addr)
    t0 = time.monotonic()
    c.wait(c.call('POST', '/indexes', {'uid': 'docs', 'primaryKey': 'id'})['taskUid'])
    c.wait(c.call('PATCH', '/indexes/docs/settings', {
        'searchableAttributes': ['title_fr', 'text_fr', 'title_en', 'text_en'],
        'filterableAttributes': ['cat', 'lang'],
        'localizedAttributes': [{'attributePatterns': ['*_fr'], 'locales': ['fra']},
                                {'attributePatterns': ['*_en'], 'locales': ['eng']}],
        'proximityPrecision': PROXIMITY, 'facetSearch': False})['taskUid'])
    n, last, batch = 0, None, []

    def send():
        body = ('\n'.join(batch) + '\n').encode()
        return c.call('POST', '/indexes/docs/documents', body, 'application/x-ndjson')['taskUid']

    with open(docs, encoding='utf-8') as f:
        for line in f:
            d = json.loads(line)
            l = d['lang']
            batch.append(json.dumps({'id': d['id'], 'lang': l, 'cat': d['cat'], f'title_{l}': d['title'],
                                     f'text_{l}': d['text']}, ensure_ascii=False))
            n += 1
            if len(batch) == 50000:
                last = send()
                batch = []
    if batch:
        last = send()
    t1 = time.monotonic()
    c.wait(last)
    t2 = time.monotonic()
    st = c.call('GET', '/indexes/docs/stats')
    print(f'meili load docs {st["numberOfDocuments"]} secs {t2 - t0:.2f} docs_per_s {n / (t2 - t0):.0f} '
          f'upload_s {t1 - t0:.2f} indexing_after_upload_s {t2 - t1:.2f}')


def body(kind, lang, text, filt):
    b = {'q': text, 'limit': 20, 'attributesToRetrieve': ['id'], 'locales': [LOC[lang]],
         'attributesToSearchOn': [f'title_{lang}', f'text_{lang}']}
    if kind in ('term', 'and', 'term-filter', 'and-filter'):
        b['matchingStrategy'] = 'all'
    elif kind == 'judged':
        b['matchingStrategy'] = JUDGED
        b['q'] = ' '.join(w.lstrip('-') for w in text.replace('"', ' ').split())   # no phrase, no negation
    elif kind == 'phrase':
        b['q'] = '"' + text + '"'
    if filt != '-':
        k, v = filt.split('=', 1)
        b['filter'] = f'{k} = {int(v)}'
    return json.dumps(b).encode()


def run(addr, kind, queries, out, warm):
    c = Client(addr)
    qs = [l.rstrip('\n').split('\t') for l in open(queries, encoding='utf-8') if l.strip()]
    reqs = [(q[0], body(kind, q[1], q[2], q[3])) for q in qs]
    hdr = {'Content-Type': 'application/json'}
    rows = []
    for p in range(warm + 1):
        rows = []
        for qid, b in reqs:
            t0 = time.perf_counter_ns()
            c.c.request('POST', '/indexes/docs/search', body=b, headers=hdr)
            r = c.c.getresponse()
            raw = r.read()
            if r.status != 200:
                sys.exit(f'meili_ft.py: search {qid}: {r.status} {raw[:300]!r}')
            ids = [h['id'] for h in json.loads(raw)['hits']]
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
