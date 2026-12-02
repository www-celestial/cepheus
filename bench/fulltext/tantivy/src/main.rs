//! Tantivy side of the full-text benchmarks (bench/fulltext/giant.sh builds and runs it; Tantivy 0.27.0, MIT).
//!   ft-tantivy load DOCS.jsonl INDEXDIR THREADS     THREADS indexing threads, 200 MB of memory budget each
//!   ft-tantivy run INDEXDIR KIND QUERIES.tsv OUT.tsv WARM
//! Fields: title_fr, text_fr (tokenizer fr_stem: SimpleTokenizer, RemoveLongFilter 40, LowerCaser, Stemmer French)
//! or title_en, text_en (en_stem, the same with Stemmer English: Tantivy's own), stored, with positions; id (u64,
//! fast), cat (u64, indexed and fast), lang (raw string). BM25 (k1 1.2, b 0.75). No stop words (Tantivy's stemming
//! tokenizers have none). A query searches the two fields of its language with Tantivy's QueryParser; the kinds:
//!   term, and          the words, conjunction by default     phrase     "w1 w2 w3"
//!   prefix             FuzzyTermQuery::new_prefix(p, 0) on each field: the QueryParser has no one-term prefix
//!                      ("p"* needs two terms); constant score, like every automaton query in Tantivy
//!   fuzzy              FuzzyTermQuery(the word through the field's tokenizer, 1 edit, transposition 1) on each
//!                      field; constant score
//!   term-filter, and-filter   the same as term/and AND cat = K (a ConstScoreQuery of score 0)
//!   judged             the words, disjunction by default
//! The searcher runs a query on one thread. The latency of a query: parse, search (top 20 by score), the ids read
//! from the fast field, by Instant. WARM passes over the file first, untimed.
use std::fs::File;
use std::io::{BufRead, BufReader, Write};
use std::time::Instant;
use tantivy::collector::TopDocs;
use tantivy::query::{BooleanQuery, ConstScoreQuery, FuzzyTermQuery, Occur, Query, QueryParser, TermQuery};
use tantivy::schema::{
    Field, IndexRecordOption, NumericOptions, Schema, TextFieldIndexing, TextOptions, STRING,
};
use tantivy::tokenizer::{Language, LowerCaser, RemoveLongFilter, SimpleTokenizer, Stemmer, TextAnalyzer};
use tantivy::{Index, IndexReader, ReloadPolicy, Term, TantivyDocument};

fn register(index: &Index) {
    index.tokenizers().register(
        "fr_stem",
        TextAnalyzer::builder(SimpleTokenizer::default())
            .filter(RemoveLongFilter::limit(40))
            .filter(LowerCaser)
            .filter(Stemmer::new(Language::French))
            .build(),
    );
}

fn schema() -> Schema {
    let mut b = Schema::builder();
    b.add_u64_field("id", NumericOptions::default().set_fast());
    b.add_u64_field("cat", NumericOptions::default().set_indexed().set_fast());
    b.add_text_field("lang", STRING);
    for (l, tok) in [("fr", "fr_stem"), ("en", "en_stem")] {
        let o = TextOptions::default()
            .set_indexing_options(
                TextFieldIndexing::default().set_tokenizer(tok).set_index_option(IndexRecordOption::WithFreqsAndPositions),
            )
            .set_stored();
        b.add_text_field(&format!("title_{l}"), o.clone());
        b.add_text_field(&format!("text_{l}"), o);
    }
    b.build()
}

fn load(docs: &str, dir: &str, threads: usize) -> tantivy::Result<()> {
    std::fs::create_dir_all(dir)?;
    let index = Index::create_in_dir(dir, schema())?;
    register(&index);
    let s = index.schema();
    let f = |n: &str| s.get_field(n).unwrap();
    let (id, cat, lang) = (f("id"), f("cat"), f("lang"));
    let fields = [("fr", f("title_fr"), f("text_fr")), ("en", f("title_en"), f("text_en"))];
    let t0 = Instant::now();
    let mut w = index.writer_with_num_threads::<TantivyDocument>(threads, threads * 200_000_000)?;
    let mut n = 0u64;
    for line in BufReader::with_capacity(1 << 20, File::open(docs)?).lines() {
        let line = line?;
        let v: serde_json::Value = serde_json::from_str(&line).expect("a JSON line");
        let l = v["lang"].as_str().unwrap();
        let (_, title, text) = fields.iter().find(|x| x.0 == l).expect("lang fr or en");
        let mut d = TantivyDocument::new();
        d.add_u64(id, v["id"].as_u64().unwrap());
        d.add_u64(cat, v["cat"].as_u64().unwrap());
        d.add_text(lang, l);
        d.add_text(*title, v["title"].as_str().unwrap());
        d.add_text(*text, v["text"].as_str().unwrap());
        w.add_document(d)?;
        n += 1;
    }
    w.commit()?;
    w.wait_merging_threads()?;
    let secs = t0.elapsed().as_secs_f64();
    println!("tantivy load docs {n} secs {secs:.2} docs_per_s {:.0} threads {threads}", n as f64 / secs);
    Ok(())
}

fn words(s: &str) -> String {
    // letters and digits only, lower case: AND, OR, NOT in capitals would be operators of the QueryParser
    s.chars().map(|c| if c.is_alphanumeric() { c } else { ' ' }).collect::<String>().to_lowercase()
}

struct Lang {
    fields: [Field; 2],
    or: QueryParser,
    and: QueryParser,
    tok: TextAnalyzer,
}

fn run(dir: &str, kind: &str, queries: &str, out: &str, warm: usize) -> tantivy::Result<()> {
    let index = Index::open_in_dir(dir)?;
    register(&index);
    let s = index.schema();
    let f = |n: &str| s.get_field(n).unwrap();
    let cat = f("cat");
    let lang = |l: &str, tok: &str| {
        let fields = [f(&format!("title_{l}")), f(&format!("text_{l}"))];
        let or = QueryParser::for_index(&index, fields.to_vec());
        let mut and = QueryParser::for_index(&index, fields.to_vec());
        and.set_conjunction_by_default();
        Lang { fields, or, and, tok: index.tokenizers().get(tok).unwrap() }
    };
    let mut langs = [("fr", lang("fr", "fr_stem")), ("en", lang("en", "en_stem"))];
    let reader: IndexReader = index.reader_builder().reload_policy(ReloadPolicy::Manual).try_into()?;
    let searcher = reader.searcher();
    let ids: Vec<_> = searcher.segment_readers().iter().map(|r| r.fast_fields().u64("id").unwrap()).collect();
    let qs: Vec<Vec<String>> = BufReader::new(File::open(queries)?)
        .lines()
        .map(|l| l.unwrap().split('\t').map(str::to_string).collect::<Vec<_>>())
        .filter(|v| v.len() == 4)
        .collect();
    let mut o = String::new();
    for _pass in 0..=warm {
        o.clear();
        for q in &qs {
            let t0 = Instant::now();
            let l = &mut langs.iter_mut().find(|x| x.0 == q[1]).expect("lang fr or en").1;
            let text = words(&q[2]);
            let mut query: Box<dyn Query> = match kind {
                "term" | "and" | "term-filter" | "and-filter" => l.and.parse_query(&text).expect("a query"),
                "phrase" => l.and.parse_query(&format!("\"{text}\"")).expect("a query"),
                "judged" => l.or.parse_query(&text).expect("a query"),
                "prefix" | "fuzzy" => {
                    let mut word = text.trim().to_lowercase();
                    if kind == "fuzzy" {
                        let analysed = {
                            let mut ts = l.tok.token_stream(&word);
                            ts.next().map(|t| t.text.clone())
                        };
                        if let Some(a) = analysed {
                            word = a;
                        }
                    }
                    let sub: Vec<(Occur, Box<dyn Query>)> = l
                        .fields
                        .iter()
                        .map(|&fd| {
                            let t = Term::from_field_text(fd, &word);
                            let q: Box<dyn Query> = if kind == "prefix" {
                                Box::new(FuzzyTermQuery::new_prefix(t, 0, true))
                            } else {
                                Box::new(FuzzyTermQuery::new(t, 1, true))
                            };
                            (Occur::Should, q)
                        })
                        .collect();
                    Box::new(BooleanQuery::new(sub))
                }
                _ => panic!("kind {kind}"),
            };
            if q[3] != "-" {
                let k: u64 = q[3].split_once('=').unwrap().1.parse().unwrap();
                let t = TermQuery::new(Term::from_field_u64(cat, k), IndexRecordOption::Basic);
                query = Box::new(BooleanQuery::new(vec![
                    (Occur::Must, query),
                    (Occur::Must, Box::new(ConstScoreQuery::new(Box::new(t), 0.0))),
                ]));
            }
            let top = searcher.search(&*query, &TopDocs::with_limit(20).order_by_score())?;
            let got: Vec<u64> = top.iter().map(|(_, a)| ids[a.segment_ord as usize].first(a.doc_id).unwrap()).collect();
            let us = t0.elapsed().as_micros();
            if got.is_empty() {
                o.push_str(&format!("{}\t0\t-1\t{us}\n", q[0]));
            }
            for (i, d) in got.iter().enumerate() {
                o.push_str(&format!("{}\t{}\t{d}\t{us}\n", q[0], i + 1));
            }
        }
    }
    File::create(out)?.write_all(o.as_bytes())?;
    Ok(())
}

fn main() -> tantivy::Result<()> {
    let a: Vec<String> = std::env::args().collect();
    match (a.len(), a.get(1).map(String::as_str)) {
        (5, Some("load")) => load(&a[2], &a[3], a[4].parse().unwrap()),
        (7, Some("run")) => run(&a[2], &a[3], &a[4], &a[5], a[6].parse().unwrap()),
        _ => {
            eprintln!("ft-tantivy load DOCS DIR THREADS | run DIR KIND QUERIES OUT WARM");
            std::process::exit(2)
        }
    }
}
