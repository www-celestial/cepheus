#!/usr/bin/env python3
"""The corpus and the query sets of the full-text benchmarks (Python 3 standard library only).

Source: MIRACL (Zhang et al. 2023, "MIRACL: A Multilingual Retrieval Dataset Covering 18 Diverse Languages", TACL 11;
Apache 2.0), Wikipedia passages in French and English, with the dev topics and their judged passages (qrels made by
native speakers). The corpus keeps every judged passage of the fr and en dev topics, relevant or not (the non-relevant
ones are hard distractors: the annotators judged them because a retrieval system ranked them high), and adds passages
drawn uniformly from the rest of each language's corpus until the language holds BUDGET bytes of title + text (UTF-8).

  corpus.py scan LANG FILE.jsonl.gz QRELS OUT.part   one corpus file: the judged passages and the distractor candidates
  corpus.py build WORK OUT QUERIES [BUDGET]          docs.jsonl, docs-small.jsonl, stats.txt, qrels.tsv; QUERIES/judged.tsv
  corpus.py queries CORPUS QUERIES                   the query sets QUERIES/<kind>.tsv (qid, lang, query, filter)

Every choice is deterministic: the seeds are below, and every set is sorted before a seeded draw (Python's string
hashes change from run to run, so no set or dict order is ever drawn from).
"""
import gzip, hashlib, json, os, random, re, sys

SEED = 20261127                          # distractor draw, the order of docs.jsonl, the query draws (SEED + kind)
RATE = {'fr': 0.13, 'en': 0.05}          # candidates kept at scan: ~1.4 times what BUDGET needs (fr ~5.3 GB, en ~14 GB of text)
BUDGET = 500_000_000                     # bytes of title + text a language
CATS = 10                                # the field cat: a bucket 0-9 of the Wikipedia article, the same for all its passages
SMALL = 100                              # docs-small.jsonl: the first 1 / SMALL of docs.jsonl (its order is already shuffled)
BUCKETS = 64


def h64(s):
    return int.from_bytes(hashlib.blake2b(s.encode(), digest_size=8).digest(), 'big')


def cat_of(lang, docid):
    return h64(f'cat:{lang}:{docid.split("#")[0]}') % CATS


# ---------------------------------------------------------------------------------------------------------------- scan

def read_qrels(path):
    """MIRACL qrels: qid Q0 docid rel, tab-separated."""
    out = []
    with open(path, encoding='utf-8') as f:
        for line in f:
            p = line.rstrip('\n').split('\t')
            if len(p) == 4:
                out.append((p[0], p[2], int(p[3])))
    return out


def scan(lang, gz, qrels, out):
    judged = {d for _, d, _ in read_qrels(qrels)}
    limit = int(RATE[lang] * 2 ** 64)
    tmp = out + '.tmp'
    n = kept = 0
    with gzip.open(gz, 'rt', encoding='utf-8') as f, open(tmp, 'w', encoding='utf-8') as o:
        for line in f:
            n += 1
            # each line starts with {"docid": "<id>", ...; parse the whole line only when the passage is kept
            i = line.index('"docid": "') + 10
            docid = line[i:line.index('"', i)]
            if docid in judged:
                k = -1
            else:
                k = h64(f'{SEED}:{lang}:{docid}')
                if k >= limit:
                    continue
            d = json.loads(line)
            size = len(d['title'].encode()) + len(d['text'].encode())
            o.write(f'{k}\t{size}\t{line.rstrip()}\n')
            kept += 1
    os.replace(tmp, out)
    print(f'{os.path.basename(gz)} {lang}: {n} passages, {kept} kept')


# --------------------------------------------------------------------------------------------------------------- build

def opart(path):
    """A part, plain or packed by corpus.sh pack (zstd: compression.zstd, in the standard library from Python 3.14)."""
    if path.endswith('.zst'):
        from compression import zstd
        return zstd.open(path, 'rt', encoding='utf-8')
    return open(path, encoding='utf-8')


def build(work, out, queries, budget=BUDGET):
    os.makedirs(out, exist_ok=True)
    os.makedirs(queries, exist_ok=True)
    # FILES_FR, FILES_EN: only the first N corpus files of the language (docs-0 to docs-N-1); default all
    first = {l: int(os.environ.get(f'FILES_{l.upper()}', '1000')) for l in ('fr', 'en')}
    parts = sorted(p for p in os.listdir(os.path.join(work, 'parts')) if p.endswith(('.part', '.part.zst'))
                   and int(p.split('.')[0].rsplit('-', 1)[1]) < first[p[:2]])
    chosen = []                                    # (lang, part index, line number)
    report = []
    for lang in ('fr', 'en'):
        judged, cands, seen = [], [], set()
        for pi, p in enumerate(parts):
            if not p.startswith(lang + '-'):
                continue
            with opart(os.path.join(work, 'parts', p)) as f:
                for ln, line in enumerate(f):
                    k, size, rest = line.split('\t', 2)
                    (judged if k == '-1' else cands).append((int(k), int(size), pi, ln))
        jbytes = sum(s for _, s, _, _ in judged)
        cands.sort()
        total, take = jbytes, 0
        for k, s, _, _ in cands:
            if total + s > budget:
                break
            total += s
            take += 1
        short = '' if take < len(cands) else ' (all candidates taken: the budget was not reached)'
        report.append(f'{lang}: {len(judged)} judged passages ({jbytes} bytes), {take} distractors of {len(cands)} '
                      f'candidates, {total} bytes{short}')
        chosen += [(lang, pi, ln) for _, _, pi, ln in judged] + [(lang, pi, ln) for _, _, pi, ln in cands[:take]]
    rng = random.Random(SEED)
    rng.shuffle(chosen)
    n = len(chosen)
    where = {}                                     # (part index, line number) -> new id
    for i, (_, pi, ln) in enumerate(chosen):
        where[(pi, ln)] = i
    del chosen
    per = (n + BUCKETS - 1) // BUCKETS
    bdir = os.path.join(work, 'buckets')
    os.makedirs(bdir, exist_ok=True)
    bf = [open(os.path.join(bdir, f'{b}.tmp'), 'w', encoding='utf-8') for b in range(BUCKETS)]
    judged_src = {l: {d for _, d, _ in read_qrels(os.path.join(work, 'miracl', f'qrels.miracl-v1.0-{l}-dev.tsv'))}
                  for l in ('fr', 'en')}
    src_to_id = {}                                 # the judged passages' new ids, for the qrels
    for pi, p in enumerate(parts):
        lang = p.split('-', 1)[0]
        with opart(os.path.join(work, 'parts', p)) as f:
            for ln, line in enumerate(f):
                i = where.get((pi, ln))
                if i is None:
                    continue
                d = json.loads(line.split('\t', 2)[2])
                if d['docid'] in judged_src[lang]:
                    src_to_id[(lang, d['docid'])] = i
                rec = {'id': i, 'lang': lang, 'title': d['title'], 'text': d['text'], 'src': d['docid'],
                       'cat': cat_of(lang, d['docid'])}
                bf[i // per].write(json.dumps(rec, ensure_ascii=False) + '\n')
    for f in bf:
        f.close()
    del where
    word = re.compile(r'[^\W_]+')
    stats = {l: [0, 0, 0] for l in ('fr', 'en')}   # docs, bytes, words
    small_n = n // SMALL
    with open(os.path.join(out, 'docs.jsonl'), 'w', encoding='utf-8') as o, \
            open(os.path.join(out, 'docs-small.jsonl'), 'w', encoding='utf-8') as s:
        for b in range(BUCKETS):
            path = os.path.join(bdir, f'{b}.tmp')
            with open(path, encoding='utf-8') as f:
                rows = sorted(((json.loads(l)['id'], l) for l in f), key=lambda r: r[0])
            os.remove(path)
            for i, l in rows:
                o.write(l)
                if i < small_n:
                    s.write(l)
                d = json.loads(l)
                st = stats[d['lang']]
                st[0] += 1
                st[1] += len(d['title'].encode()) + len(d['text'].encode())
                st[2] += len(word.findall(d['title'])) + len(word.findall(d['text']))
    os.rmdir(bdir)
    # qrels and judged topics on the new ids; a topic whose judged passages are all missing would be dropped (none is)
    qn = {}
    with open(os.path.join(out, 'qrels.tsv'), 'w', encoding='utf-8') as o:
        o.write('qid\tdocid\trel\n')
        for lang in ('fr', 'en'):
            miss = 0
            for q, d, r in read_qrels(os.path.join(work, 'miracl', f'qrels.miracl-v1.0-{lang}-dev.tsv')):
                i = src_to_id.get((lang, d))
                if i is None:
                    miss += 1
                    continue
                o.write(f'{lang}-{q}\t{i}\t{r}\n')
                qn.setdefault(f'{lang}-{q}', 0)
                qn[f'{lang}-{q}'] += r > 0
            report.append(f'{lang}: {miss} judgments whose passage is missing from the corpus')
    nq = {'fr': 0, 'en': 0}
    with open(os.path.join(queries, 'judged.tsv'), 'w', encoding='utf-8') as o:
        for lang in ('fr', 'en'):
            with open(os.path.join(work, 'miracl', f'topics.miracl-v1.0-{lang}-dev.tsv'), encoding='utf-8') as f:
                for line in f:
                    q, text = line.rstrip('\n').split('\t', 1)
                    if qn.get(f'{lang}-{q}', 0) > 0:
                        o.write(f'{lang}-{q}\t{lang}\t{clean(text)}\t-\n')
                        nq[lang] += 1
    with open(os.path.join(out, 'stats.txt'), 'w', encoding='utf-8') as o:
        used = {l: sum(p.startswith(l + '-') for p in parts) for l in ('fr', 'en')}
        o.write(f'MIRACL v1.0 (miracl/miracl-corpus, Apache 2.0): fr and en Wikipedia passages; seed {SEED}; '
                f'corpus files used: fr docs-0 to docs-{used["fr"] - 1}, en docs-0 to docs-{used["en"] - 1}\n')
        for l in ('fr', 'en'):
            o.write(f'{l}: {stats[l][0]} documents, {stats[l][1]} bytes of title + text, {stats[l][2]} words\n')
        t = [stats['fr'][j] + stats['en'][j] for j in range(3)]
        o.write(f'all: {t[0]} documents, {t[1]} bytes of title + text, {t[2]} words '
                f'(a word: a run of letters and digits)\n')
        o.write(f'docs.jsonl {os.path.getsize(os.path.join(out, "docs.jsonl"))} bytes; docs-small.jsonl: ids 0 to '
                f'{small_n - 1} ({small_n} documents)\n')
        o.write(f'judged queries (MIRACL dev, at least one relevant passage in the corpus): fr {nq["fr"]}, '
                f'en {nq["en"]}\n')
        for r in report:
            o.write(r + '\n')
    print(open(os.path.join(out, 'stats.txt'), encoding='utf-8').read(), end='')


def clean(s):
    return ' '.join(s.replace('\t', ' ').split())


# ------------------------------------------------------------------------------------------------------------- queries

# The stop words of the query draws only (no engine sees this list): a word here is never a one-term query, never one
# of the two terms, never the first or last word of a phrase, never typed fuzzy. From the Snowball stop lists.
STOP = {
    'en': set('''a about above after again against all am an and any are as at be because been before being below
        between both but by can could did do does doing down during each few for from further had has have having he
        her here hers herself him himself his how i if in into is it its itself just me more most my myself no nor not
        now of off on once only or other our ours ourselves out over own same she should so some such than that the
        their theirs them themselves then there these they this those through to too under until up very was we were
        what when where which while who whom why will with would you your yours yourself yourselves also its may one
        two first new used'''.split()),
    'fr': set('''au aux avec ce ces dans de des du elle en et eux il je la le les leur lui ma mais me même mes moi mon
        ne nos notre nous on ou par pas pour qu que qui sa se ses son sur ta te tes toi ton tu un une vos votre vous c d
        j l à m n s t y été étée étées étés étant suis es est sommes êtes sont serai seras sera serons serez seront
        serais serait serions seriez seraient étais était étions étiez étaient fus fut fûmes fûtes furent sois soit
        soyons soyez soient fusse fusses fût fussions fussiez fussent ayant eu eue eues eus ai as avons avez ont aurai
        auras aura aurons aurez auront aurais aurait aurions auriez auraient avais avait avions aviez avaient eut eûmes
        eûtes eurent aie aies ait ayons ayez aient eusse eusses eût eussions eussiez eussent ceci cela celà cet cette
        ici ils les leurs quel quels quelle quelles sans soi plus comme aussi entre après avant sous lors dont deux
        ainsi également depuis elles très puis'''.split()),
}
WORD = re.compile(r'[^\W\d_]+')                  # a run of letters
DF_TERM = (0.001, 0.01)                          # one term: document frequency / documents of the language
DF_AND = (0.001, 0.05)                           # each of the two terms
DF_PREFIX = 0.0005                               # the word a prefix is cut from: at least this
DF_FUZZY = (0.0005, 0.01)                        # the word a fuzzy query misspells
N_PER = 200
ALPHA = 'abcdefghijklmnopqrstuvwxyz'


def words(s):
    return WORD.findall(s.lower())


def queries(corpus, qdir):
    os.makedirs(qdir, exist_ok=True)
    docs = os.path.join(corpus, 'docs.jsonl')
    n_all = sum(1 for _ in open(docs, 'rb'))
    seeds = {}                                   # kind -> list of ids drawn (the docs a query is cut from)
    for kind in ('and', 'phrase'):
        seeds[kind] = random.Random(f'{SEED}-{kind}-docs').sample(range(n_all), 20000)
    want = {i for s in seeds.values() for i in s}
    df = {'fr': {}, 'en': {}}
    nd = {'fr': 0, 'en': 0}
    kept = {}
    with open(docs, encoding='utf-8') as f:
        for line in f:
            d = json.loads(line)
            lang = d['lang']
            nd[lang] += 1
            t = df[lang]
            for w in set(words(d['title'] + ' ' + d['text'])):
                t[w] = t.get(w, 0) + 1
            if d['id'] in want:
                kept[d['id']] = d
    log = []

    def frac(lang, w):
        return df[lang].get(w, 0) / nd[lang]

    def ok(lang, w, lo, hi):
        return len(w) >= 3 and w not in STOP[lang] and lo <= frac(lang, w) <= hi

    out = {k: [] for k in ('term', 'and', 'phrase', 'prefix', 'fuzzy', 'term-filter', 'and-filter')}
    truth = []
    for lang in ('fr', 'en'):
        vocab = sorted(df[lang])
        # one term
        pool = [w for w in vocab if ok(lang, w, *DF_TERM)]
        terms = random.Random(f'{SEED}-term-{lang}').sample(pool, N_PER)
        log.append(f'term {lang}: {len(pool)} words with df/N in [{DF_TERM[0]}, {DF_TERM[1]}] '
                   f'(df {int(DF_TERM[0] * nd[lang])} to {int(DF_TERM[1] * nd[lang])} of {nd[lang]}), 200 drawn')
        # two terms that co-occur: two words of one document drawn at random
        rng = random.Random(f'{SEED}-and-{lang}')
        pairs = []
        for i in seeds['and']:
            d = kept[i]
            if d['lang'] != lang or len(pairs) == N_PER:
                continue
            ws = sorted({w for w in words(d['title'] + ' ' + d['text']) if ok(lang, w, *DF_AND)})
            if len(ws) < 2:
                continue
            a, b = rng.sample(ws, 2)
            pairs.append(f'{a} {b}')
        log.append(f'and {lang}: two words of one document, each with df/N in [{DF_AND[0]}, {DF_AND[1]}]')
        # a phrase of 2 or 3 words that follow each other in a text, letters only between single spaces
        rng = random.Random(f'{SEED}-phrase-{lang}')
        phrases = []
        for i in seeds['phrase']:
            d = kept[i]
            if d['lang'] != lang or len(phrases) == N_PER:
                continue
            toks = d['text'].split(' ')
            k = rng.choice((2, 3))
            starts = list(range(0, max(0, len(toks) - k + 1)))
            rng.shuffle(starts)
            for s in starts:
                win = toks[s:s + k]
                if not all(WORD.fullmatch(t) for t in win):
                    continue
                low = [t.lower() for t in win]
                if low[0] in STOP[lang] or low[-1] in STOP[lang] or min(len(low[0]), len(low[-1])) < 3:
                    continue
                if min(frac(lang, t) for t in low if t not in STOP[lang]) > 0.05:
                    continue
                phrases.append(' '.join(low))
                break
        log.append(f'phrase {lang}: 2 or 3 consecutive words of a text, neither end a stop word, '
                   f'the rarest word with df/N <= 0.05')
        # a prefix of 3 to 5 letters of a frequent word (typeahead)
        pool = [w for w in vocab if len(w) >= 6 and w not in STOP[lang] and frac(lang, w) >= DF_PREFIX]
        rng = random.Random(f'{SEED}-prefix-{lang}')
        pre, seen = [], set()
        for w in rng.sample(pool, len(pool)):
            p = w[:rng.choice((3, 4, 5))]
            if p not in seen:
                seen.add(p)
                pre.append(p)
            if len(pre) == N_PER:
                break
        log.append(f'prefix {lang}: the first 3, 4 or 5 letters of a word of 6+ letters with df/N >= {DF_PREFIX}')
        # a fuzzy word: one edit (substitution, insertion, deletion, transposition) of a word, never its first letter,
        # and the result is no word of the corpus
        pool = [w for w in vocab if 5 <= len(w) <= 12 and w.isascii() and ok(lang, w, *DF_FUZZY)]
        rng = random.Random(f'{SEED}-fuzzy-{lang}')
        fz = []
        for w in rng.sample(pool, len(pool)):
            for _ in range(10):
                e = rng.choice(('sub', 'ins', 'del', 'swap'))
                p = rng.randrange(1, len(w) - (1 if e == 'swap' else 0))
                if e == 'sub':
                    m = w[:p] + rng.choice(ALPHA.replace(w[p], '')) + w[p + 1:]
                elif e == 'ins':
                    m = w[:p] + rng.choice(ALPHA) + w[p:]
                elif e == 'del':
                    m = w[:p] + w[p + 1:]
                else:
                    m = w[:p] + w[p + 1] + w[p] + w[p + 2:]
                if m != w and m not in df[lang] and m not in df['fr'] and m not in df['en']:
                    fz.append((m, w, e))
                    break
            if len(fz) == N_PER:
                break
        log.append(f'fuzzy {lang}: one edit at position >= 1 of an ASCII word of 5-12 letters with df/N in '
                   f'[{DF_FUZZY[0]}, {DF_FUZZY[1]}]; the misspelt word occurs nowhere in the corpus')
        frng = random.Random(f'{SEED}-filter-{lang}')
        for j in range(N_PER):
            out['term'].append((f'{lang}-{j:03}', lang, terms[j], '-'))
            out['and'].append((f'{lang}-{j:03}', lang, pairs[j], '-'))
            out['phrase'].append((f'{lang}-{j:03}', lang, phrases[j], '-'))
            out['prefix'].append((f'{lang}-{j:03}', lang, pre[j], '-'))
            out['fuzzy'].append((f'{lang}-{j:03}', lang, fz[j][0], '-'))
            truth.append((f'{lang}-{j:03}', fz[j][1], fz[j][2]))
            c = frng.randrange(CATS)
            out['term-filter'].append((f'{lang}-{j:03}', lang, terms[j], f'cat={c}'))
            out['and-filter'].append((f'{lang}-{j:03}', lang, pairs[j], f'cat={c}'))
    for kind, rows in out.items():
        with open(os.path.join(qdir, f'{kind}.tsv'), 'w', encoding='utf-8') as o:
            for r in rows:
                o.write('\t'.join(r) + '\n')
    with open(os.path.join(qdir, 'fuzzy.truth.tsv'), 'w', encoding='utf-8') as o:
        for r in truth:
            o.write('\t'.join(r) + '\n')
    with open(os.path.join(qdir, 'README.txt'), 'w', encoding='utf-8') as o:
        o.write(f'Query sets drawn from {docs} ({nd["fr"]} fr and {nd["en"]} en documents), seed {SEED}.\n'
                'Each file: qid TAB lang TAB query TAB filter (- or cat=K, K in 0-9: about 10 % of the documents).\n'
                'judged.tsv: the MIRACL dev questions (bag of words, OR, ranked); its qrels in ../corpus/qrels.tsv.\n'
                'Every set but judged: 200 queries a language; ranked by each engine\'s score, top 20.\n'
                'A word: a run of letters, lower-cased; df: documents containing the word (surface form).\n')
        for l in log:
            o.write(l + '\n')
    print(open(os.path.join(qdir, 'README.txt'), encoding='utf-8').read(), end='')


if __name__ == '__main__':
    a = sys.argv[1:]
    if a[:1] == ['scan'] and len(a) == 5:
        scan(*a[1:])
    elif a[:1] == ['build'] and len(a) in (4, 5):
        build(a[1], a[2], a[3], *(int(x) for x in a[4:]))
    elif a[:1] == ['queries'] and len(a) == 3:
        queries(a[1], a[2])
    else:
        sys.exit(__doc__)
