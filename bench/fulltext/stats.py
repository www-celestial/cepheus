#!/usr/bin/env python3
"""Statistics of the full-text benchmarks (Python 3 standard library only).
  stats.py medians ROUND SIDE KIND OUT.tsv     one line a language (fr, en, all) for ROUNDS.tsv:
                                               round side kind lang median_us p90_us queries queries_with_hits
  stats.py summary ROUNDS.tsv [BASE]           per kind and language, per side: the median over the rounds of the
                                               rounds' medians, [min, max], its 95 % interval, and against BASE (default:
                                               cepheus if present, else the first side) the Mann-Whitney U test
A query's latency is the one its runner timed (every hit line of a query repeats it). The value of a round is the
median over its queries; the rounds are the samples (N of them, the sides alternated round by round).
The interval of the median assumes nothing about the distribution, as bench/stats.ml: between the j-th smallest and
the j-th largest of n values, j the largest with 1 - 2 P(B <= j - 1) >= 95 %, B ~ Binomial(n, 1/2) (Le Boudec 2010,
theorem 2.1). The U test (Mann and Whitney 1947, "On a test of whether one of two random variables is
stochastically larger than the other", Ann. Math. Statist. 18(1)), two-sided, normal approximation with tie and
continuity corrections: the two samples pooled and ranked (ties get their mean rank), R1 the rank sum of the first,
  U1 = R1 - n1 (n1 + 1) / 2,  mu = n1 n2 / 2,
  sigma^2 = n1 n2 / 12 * ((n + 1) - sum over tie groups of (t^3 - t) / (n (n - 1))),  n = n1 + n2,
  z = (|U1 - mu| - 1/2) / sigma,  p = erfc(|z| / sqrt 2)
(good from about 8 values a side; 21 rounds give 21 a side)."""
import math, sys
from collections import defaultdict


def median(xs):
    a = sorted(xs)
    n = len(a)
    return a[n // 2] if n % 2 else (a[n // 2 - 1] + a[n // 2]) / 2


def binom_cdf(n, k):
    c, s = 1.0, 0.0
    for i in range(k + 1):
        if i > 0:
            c = c * (n - i + 1) / i
        s += c
    return s / 2 ** n


def interval(xs):
    a = sorted(xs)
    n = len(a)
    j = 1
    while j < n // 2 and 2 * binom_cdf(n, j) <= 0.05:
        j += 1
    return a[j - 1], a[n - j], 1 - 2 * binom_cdf(n, j - 1)


def mann_whitney(x, y):
    n1, n2 = len(x), len(y)
    pooled = sorted([(v, 0) for v in x] + [(v, 1) for v in y])
    n = n1 + n2
    ranks, ties, i = [0.0] * n, 0.0, 0
    while i < n:
        j = i
        while j + 1 < n and pooled[j + 1][0] == pooled[i][0]:
            j += 1
        r = (i + j) / 2 + 1
        for t in range(i, j + 1):
            ranks[t] = r
        t = j - i + 1
        ties += t ** 3 - t
        i = j + 1
    r1 = sum(r for r, (_, g) in zip(ranks, pooled) if g == 0)
    u1 = r1 - n1 * (n1 + 1) / 2
    mu = n1 * n2 / 2
    var = n1 * n2 / 12 * ((n + 1) - ties / (n * (n - 1)))
    if var <= 0:
        return u1, 0.0, 1.0
    z = max(0.0, abs(u1 - mu) - 0.5) / math.sqrt(var)
    return u1, math.copysign(z, u1 - mu), math.erfc(z / math.sqrt(2))


def medians(rnd, side, kind, out):
    lat, hit, lang = {}, defaultdict(int), {}
    with open(out, encoding='utf-8') as f:
        for line in f:
            p = line.rstrip('\n').split('\t')
            if len(p) != 4:
                continue
            lat[p[0]] = int(p[3])
            lang[p[0]] = p[0].split('-', 1)[0]
            hit[p[0]] += p[1] != '0'
    if not lat:
        print(f'{rnd}\t{side}\t{kind}\tall\tNA\tNA\t0\t0')
        return
    for l in ('fr', 'en', 'all'):
        qs = [q for q in lat if l == 'all' or lang[q] == l]
        if not qs:
            continue
        xs = sorted(lat[q] for q in qs)
        p90 = xs[min(len(xs) - 1, math.ceil(0.9 * len(xs)) - 1)]
        print(f'{rnd}\t{side}\t{kind}\t{l}\t{median(xs):g}\t{p90}\t{len(qs)}\t{sum(hit[q] > 0 for q in qs)}')


def summary(path, base=None):
    v = defaultdict(list)                   # (kind, lang, side) -> round medians
    sides, kinds = [], []
    for line in open(path, encoding='utf-8'):
        p = line.rstrip('\n').split('\t')
        if len(p) != 8 or p[4] == 'NA' or p[0] == 'round':
            continue
        _, side, kind, lang, med = p[:5]
        v[(kind, lang, side)].append(float(med))
        if side not in sides:
            sides.append(side)
        if kind not in kinds:
            kinds.append(kind)
    base = base or ('cepheus' if 'cepheus' in sides else sides[0])
    print(f'median over the rounds of the per-round median latency, microseconds; U test against {base}')
    for kind in kinds:
        for lang in ('all', 'fr', 'en'):
            b = v.get((kind, lang, base))
            for side in sides:
                x = v.get((kind, lang, side))
                if not x:
                    continue
                lo, hi, cov = interval(x)
                s = (f'{kind:<11} {lang:<3} {side:<9} {median(x):9.1f} [{min(x):.1f}, {max(x):.1f}] '
                     f'CI {cov * 100:.1f} % [{lo:.1f}, {hi:.1f}] n {len(x)}')
                if b and side != base:
                    u, z, pv = mann_whitney(x, b)
                    s += f'  x{median(x) / median(b):.2f} of {base}, U {u:g} z {z:+.2f} p {pv:.2g}'
                print(s)


if __name__ == '__main__':
    a = sys.argv[1:]
    if a[:1] == ['medians'] and len(a) == 5:
        medians(*a[1:])
    elif a[:1] == ['summary'] and len(a) in (2, 3):
        summary(*a[1:])
    else:
        sys.exit(__doc__)
