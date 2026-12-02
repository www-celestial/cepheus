#!/usr/bin/env python3
"""nDCG@k of a run on the judged queries (Python 3 standard library only).
  ndcg.py QRELS.tsv JUDGED.tsv RUN.tsv [K]     K: 10
QRELS: qid TAB docid TAB rel (a header line; graded rel >= 0, MIRACL's are 0 or 1); JUDGED: the queries (qid TAB
lang TAB ...); RUN: qid TAB rank TAB docid TAB latency_us (giant.sh run's output).
  DCG@k  = sum over ranks i = 1..k of rel(i) / log2(i + 1)          (rel of a document without judgment: 0)
  nDCG@k = DCG@k / IDCG@k, IDCG@k the DCG@k of the query's judged documents sorted by rel, best first
the gain rel(i) linear and the discount log2(i + 1), as trec_eval's ndcg_cut (Järvelin and Kekäläinen 2002,
"Cumulated gain-based evaluation of IR techniques", ACM TOIS 20(4)). A query of JUDGED without hit in RUN scores 0;
a query without relevant judgment is left out (IDCG 0). The mean over the queries, per language and over all.
judged@k: the share of the top k that has a judgment: the qrels judge few documents a query, an unjudged one counts
as not relevant, so a low judged@k means the score is a lower bound."""
import math, sys
from collections import defaultdict


def main(qrels, judged, run, k=10):
    rel = defaultdict(dict)
    with open(qrels, encoding='utf-8') as f:
        next(f)
        for line in f:
            q, d, r = line.rstrip('\n').split('\t')
            rel[q][d] = int(r)
    lang = {}
    with open(judged, encoding='utf-8') as f:
        for line in f:
            p = line.rstrip('\n').split('\t')
            if len(p) >= 2:
                lang[p[0]] = p[1]
    hits = defaultdict(list)
    with open(run, encoding='utf-8') as f:
        for line in f:
            p = line.rstrip('\n').split('\t')
            if len(p) == 4 and p[1] != '0':
                hits[p[0]].append((int(p[1]), p[2]))
    score, cover = defaultdict(list), defaultdict(list)
    for q, l in lang.items():
        ideal = sorted(rel[q].values(), reverse=True)[:k]
        idcg = sum(g / math.log2(i + 2) for i, g in enumerate(ideal))
        if idcg == 0:
            continue
        top = [d for _, d in sorted(hits.get(q, []))[:k]]
        dcg = sum(rel[q].get(d, 0) / math.log2(i + 2) for i, d in enumerate(top))
        for key in (l, 'all'):
            score[key].append(dcg / idcg)
            cover[key].append(sum(d in rel[q] for d in top) / k)
    out = []
    for key in ('fr', 'en', 'all'):
        s = score[key]
        if s:
            out.append(f'{key} {sum(s) / len(s):.4f} ({len(s)} queries, judged@{k} {sum(cover[key]) / len(s):.2f})')
    print(f'ndcg@{k} ' + '  '.join(out))


if __name__ == '__main__':
    a = sys.argv[1:]
    if len(a) not in (3, 4):
        sys.exit(__doc__)
    main(a[0], a[1], a[2], *(int(x) for x in a[3:]))
