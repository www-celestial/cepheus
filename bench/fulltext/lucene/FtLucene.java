// Lucene side of the full-text benchmarks (bench/fulltext/giant.sh builds and runs it; Lucene 10.6.0, Apache 2.0).
//   java FtLucene load DOCS.jsonl INDEXDIR THREADS   one document a line; THREADS threads add documents
//   java FtLucene run INDEXDIR KIND QUERIES.tsv OUT.tsv WARM
// Fields: title_fr, text_fr (FrenchAnalyzer: elision, lower case, French stop words, FrenchLightStemFilter) or
// title_en, text_en (EnglishAnalyzer: possessives, lower case, English stop words, PorterStemFilter), stored; cat and
// lang as KeywordField (indexed, doc values); id as NumericDocValuesField. BM25Similarity (k1 1.2, b 0.75).
// A query searches the two fields of its language with MultiFieldQueryParser (classic syntax); the kinds:
//   term, and          the words, AND by default            phrase      "w1 w2 w3"
//   prefix             p* (PrefixQuery, constant score)      fuzzy       FuzzyQuery(analysed word, 1 edit), each field
//   term-filter, and-filter   the same as term/and with FILTER cat = K       judged      the words, OR by default
// One searcher, no executor: each query runs on one thread. The latency of a query: parse, search (top 20), the ids
// read from doc values, in System.nanoTime. WARM passes over the file first, untimed (the JIT warms up).
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicLong;
import org.apache.lucene.analysis.Analyzer;
import org.apache.lucene.analysis.TokenStream;
import org.apache.lucene.analysis.en.EnglishAnalyzer;
import org.apache.lucene.analysis.fr.FrenchAnalyzer;
import org.apache.lucene.analysis.miscellaneous.PerFieldAnalyzerWrapper;
import org.apache.lucene.analysis.standard.StandardAnalyzer;
import org.apache.lucene.analysis.tokenattributes.CharTermAttribute;
import org.apache.lucene.document.*;
import org.apache.lucene.index.*;
import org.apache.lucene.queryparser.classic.MultiFieldQueryParser;
import org.apache.lucene.queryparser.classic.QueryParser;
import org.apache.lucene.search.*;
import org.apache.lucene.search.similarities.BM25Similarity;
import org.apache.lucene.store.FSDirectory;

public class FtLucene {
  static Analyzer fr = new FrenchAnalyzer(), en = new EnglishAnalyzer();

  static Analyzer analyzer() {
    Map<String, Analyzer> m = new HashMap<>();
    m.put("title_fr", fr); m.put("text_fr", fr); m.put("title_en", en); m.put("text_en", en);
    return new PerFieldAnalyzerWrapper(new StandardAnalyzer(), m);
  }

  // ------------------------------------------------------------------------------------------------- a flat JSON object
  static Map<String, String> json(String s) {
    Map<String, String> m = new HashMap<>();
    int i = s.indexOf('{') + 1, n = s.length();
    StringBuilder b = new StringBuilder();
    while (i < n) {
      while (i < n && s.charAt(i) != '"' && s.charAt(i) != '}') i++;
      if (i >= n || s.charAt(i) == '}') break;
      i = str(s, i, b); String k = b.toString();
      while (s.charAt(i) == ' ' || s.charAt(i) == ':') i++;
      if (s.charAt(i) == '"') { i = str(s, i, b); m.put(k, b.toString()); }
      else { int j = i; while (j < n && s.charAt(j) != ',' && s.charAt(j) != '}') j++; m.put(k, s.substring(i, j).trim()); i = j; }
    }
    return m;
  }

  static int str(String s, int i, StringBuilder b) { // s.charAt(i) == '"'; returns the index after the closing quote
    b.setLength(0); i++;
    for (;;) {
      char c = s.charAt(i++);
      if (c == '"') return i;
      if (c != '\\') { b.append(c); continue; }
      char e = s.charAt(i++);
      switch (e) {
        case 'n': b.append('\n'); break; case 't': b.append('\t'); break; case 'r': b.append('\r'); break;
        case 'b': b.append('\b'); break; case 'f': b.append('\f'); break;
        case 'u': b.append((char) Integer.parseInt(s.substring(i, i + 4), 16)); i += 4; break;
        default: b.append(e);
      }
    }
  }

  // -------------------------------------------------------------------------------------------------------------- load
  static void load(String docs, String dir, int threads) throws Exception {
    IndexWriterConfig c = new IndexWriterConfig(analyzer());
    c.setSimilarity(new BM25Similarity());
    c.setOpenMode(IndexWriterConfig.OpenMode.CREATE);
    c.setRAMBufferSizeMB(256);
    long t0 = System.nanoTime();
    AtomicLong count = new AtomicLong();
    try (FSDirectory d = FSDirectory.open(Paths.get(dir)); IndexWriter w = new IndexWriter(d, c)) {
      BlockingQueue<List<String>> q = new ArrayBlockingQueue<>(64);
      List<String> end = new ArrayList<>();
      ExecutorService pool = Executors.newFixedThreadPool(threads);
      List<Future<?>> fs = new ArrayList<>();
      for (int t = 0; t < threads; t++)
        fs.add(pool.submit(() -> {
          for (;;) {
            List<String> batch = q.take();
            if (batch == end) { q.put(end); return null; }
            for (String line : batch) {
              Map<String, String> m = json(line);
              String l = m.get("lang");
              Document doc = new Document();
              doc.add(new NumericDocValuesField("id", Long.parseLong(m.get("id"))));
              doc.add(new KeywordField("lang", l, Field.Store.NO));
              doc.add(new KeywordField("cat", m.get("cat"), Field.Store.NO));
              doc.add(new TextField("title_" + l, m.get("title"), Field.Store.YES));
              doc.add(new TextField("text_" + l, m.get("text"), Field.Store.YES));
              w.addDocument(doc);
            }
            count.addAndGet(batch.size());
          }
        }));
      try (BufferedReader r = Files.newBufferedReader(Paths.get(docs), StandardCharsets.UTF_8)) {
        List<String> batch = new ArrayList<>(1000);
        for (String line; (line = r.readLine()) != null; ) {
          batch.add(line);
          if (batch.size() == 1000) { q.put(batch); batch = new ArrayList<>(1000); }
        }
        if (!batch.isEmpty()) q.put(batch);
        q.put(end);
      }
      for (Future<?> f : fs) f.get();
      pool.shutdown();
      w.commit();
    } // close waits for the merges
    double s = (System.nanoTime() - t0) / 1e9;
    System.out.printf(Locale.ROOT, "lucene load docs %d secs %.2f docs_per_s %.0f threads %d%n", count.get(), s, count.get() / s, threads);
  }

  // --------------------------------------------------------------------------------------------------------------- run
  static String analyse(Analyzer a, String field, String word) throws IOException {
    try (TokenStream ts = a.tokenStream(field, word)) {
      CharTermAttribute t = ts.addAttribute(CharTermAttribute.class);
      ts.reset();
      String out = ts.incrementToken() ? t.toString() : word.toLowerCase(Locale.ROOT);
      ts.end();
      return out;
    }
  }

  static Query build(String kind, String lang, String text, String filter) throws Exception {
    text = text.toLowerCase(Locale.ROOT); // AND, OR, NOT in capitals would be operators; the analysers lower-case anyway
    String[] fields = {"title_" + lang, "text_" + lang};
    Analyzer a = lang.equals("fr") ? fr : en;
    MultiFieldQueryParser p = new MultiFieldQueryParser(fields, a);
    Query q;
    switch (kind) {
      case "term", "and", "term-filter", "and-filter" -> {
        p.setDefaultOperator(QueryParser.Operator.AND);
        q = p.parse(QueryParser.escape(text));
      }
      case "phrase" -> q = p.parse("\"" + QueryParser.escape(text) + "\"");
      case "prefix" -> q = p.parse(QueryParser.escape(text) + "*");
      case "fuzzy" -> {
        BooleanQuery.Builder b = new BooleanQuery.Builder();
        for (String f : fields) b.add(new FuzzyQuery(new Term(f, analyse(a, f, text)), 1), BooleanClause.Occur.SHOULD);
        q = b.build();
      }
      case "judged" -> q = p.parse(QueryParser.escape(text));
      default -> throw new IllegalArgumentException("kind " + kind);
    }
    if (!filter.equals("-")) {
      String[] kv = filter.split("=", 2);
      q = new BooleanQuery.Builder().add(q, BooleanClause.Occur.MUST)
          .add(KeywordField.newExactQuery(kv[0], kv[1]), BooleanClause.Occur.FILTER).build();
    }
    return q;
  }

  static void run(String dir, String kind, String queries, String out, int warm) throws Exception {
    List<String[]> qs = new ArrayList<>();
    for (String line : Files.readAllLines(Paths.get(queries), StandardCharsets.UTF_8))
      if (!line.isEmpty()) qs.add(line.split("\t", -1));
    try (FSDirectory d = FSDirectory.open(Paths.get(dir)); DirectoryReader r = DirectoryReader.open(d)) {
      IndexSearcher s = new IndexSearcher(r);
      s.setSimilarity(new BM25Similarity());
      List<LeafReaderContext> leaves = r.leaves();
      StringBuilder o = new StringBuilder();
      long[] ids = new long[20];
      for (int pass = 0; pass <= warm; pass++) {
        o.setLength(0);
        for (String[] q : qs) {
          long t0 = System.nanoTime();
          TopDocs top = s.search(build(kind, q[1], q[2], q[3]), 20);
          int n = top.scoreDocs.length;
          for (int i = 0; i < n; i++) {
            int doc = top.scoreDocs[i].doc;
            LeafReaderContext leaf = leaves.get(ReaderUtil.subIndex(doc, leaves));
            NumericDocValues dv = leaf.reader().getNumericDocValues("id");
            dv.advanceExact(doc - leaf.docBase);
            ids[i] = dv.longValue();
          }
          long us = (System.nanoTime() - t0) / 1000;
          if (n == 0) o.append(q[0]).append("\t0\t-1\t").append(us).append('\n');
          for (int i = 0; i < n; i++) o.append(q[0]).append('\t').append(i + 1).append('\t').append(ids[i]).append('\t').append(us).append('\n');
        }
      }
      Files.writeString(Paths.get(out), o.toString(), StandardCharsets.UTF_8);
    }
  }

  public static void main(String[] a) throws Exception {
    if (a.length == 4 && a[0].equals("load")) load(a[1], a[2], Integer.parseInt(a[3]));
    else if (a.length == 6 && a[0].equals("run")) run(a[1], a[2], a[3], a[4], Integer.parseInt(a[5]));
    else { System.err.println("FtLucene load DOCS DIR THREADS | run DIR KIND QUERIES OUT WARM"); System.exit(2); }
  }
}
