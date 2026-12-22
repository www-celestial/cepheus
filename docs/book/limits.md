# Limits and defaults

Every bound and every default value of the engine, with where it is set in the code. The settings named `Module.x`
are internal references (`Cepheus.Engine.compact_min := ...`), for tests and benchmarks; an application uses the
defaults, and the cache's size (`set_cache`).

## Things, properties, values

| what | limit or default | where |
|---|---|---|
| thing numbers | from 65,536 up, dense, in the order things are made | `Schema.first_thing` |
| thing numbers | up to 2,147,483,647 ($2^{31} - 1$) in a **narrow** database, every database until it passes them: its runs (format 11) keep a row block's least thing in 4 bytes and a rank word for every 32 numbers from 0. The group that makes a number past it makes the database **wide**, once and for good, as `cepheus widen DIR` does: its meta file of format 2, its runs of format 12. A wide database goes up to 70,368,744,177,663 ($2^{46} - 1$): the reasoner keys a fact by its thing and its property in one 63-bit `int` (thing `lsl 16` lor property). A group that would make a larger number is refused with `Invalid "thing numbers end at 70368744177663: this group would make #N"`; nothing wraps ([wide thing numbers](production.md#wide-thing-numbers)) | `Schema.last_thing`, `Schema.last_wide`, `Store.widened`, `Resolve.resolve` |
| property numbers | 16 to 65,535 (a thing block's entry stores its property in 2 bytes): 65,520 properties a database; `declare` takes the lowest free one | `Schema.first_prop`, `Snapshot.tblock_flush` |
| system properties | 1 `cepheus/name`, 2 `cepheus/type`, 3 `cepheus/many`, 4 `cepheus/unique`, 5 `cepheus/rule`, 6 `cepheus/same`, 7 `cepheus/to`, 8 `cepheus/delete`, 9 `cepheus/within`, 10 `cepheus/search`, 11 `cepheus/erase` (an erasure's marker, never a fact), 12 `cepheus/keep`, 13 `cepheus/was` (a property's former names), 14 `cepheus/migration` (a change of the schema's state); 0 and 15 reserved | `Schema.system` |
| a change of the schema | a fill converts 500 things a group (`Migrate.batch`), its lease 30 s, renewed at every group (`Migrate.lease`; another program waits for it in steps of 0.25 s at most); the sweep retracts 1,000 facts a group (`Migrate.sweep_batch`), a server sweeps every 10 s when a retired property holds facts; one change of type of a property at a time; a former name never given again; the names with `~` the changes' own | `Migrate`, `Net` |
| `Int`, `Date`, `Money` | 63-bit signed integers: $-2^{62}$ to $2^{62} - 1$ | OCaml's `int` |
| `Money` digits | 0 to 18 (`Tmoney 19` is refused: unknown type code) | `Value.of_code` |
| `Float` | any IEEE double; each distinct value takes a dictionary entry of 8 bytes | `Store.float_key` |
| `Text` | any bytes, any length a group can hold (below); through the server, 16,773,120 bytes at most (the frame limit less 4 KiB: a thing of one such fact comes back in a frame), else `too_large` | `Core.max_text` |
| a name (of a property, of a rule) | through the server, 255 bytes at most, else `invalid`: names are sent whole to every program that opens the database | `Core.max_name` |
| distinct texts and floats | below $2^{32}$ a run (a run's hash table holds a text's place in 4 bytes) | `Snapshot.merge` |
| values of one thing for one property | below $2^{32}$ in a run (a thing block's entry counts in 4 bytes); a merge that would pass it fails with `Invalid_argument` | `Snapshot.tblock_flush` |
| `by` | any `int` (0 by default) | `Cepheus.write` |
| `why` | any text (`""` by default) | `Cepheus.write` |
| a searchable text | the first 1,048,576 bytes of a value analysed (the rest kept, not searchable); a word of more than 255 bytes skipped, its position counted; a thing's values of the property one document, 100 positions between two values (a phrase never spans two); invalid UTF-8 bytes read as separators; languages `fr`, `en`, `simple` (stored as 1, 2, 3) | `Analyze.max_bytes`, `Analyze.max_word`, `Postings.gap` |
| search entries | a term's list in a run: its things, tf, dl and positions, a list of 4 entries or fewer as varints, longer ones as columns of 128; a term block of 64 terms; a rebuild or a large group merged alone inverts 4 MiB of text at a time, a segment each (about 120 MB of lists while they are made); a merge streams a term of 65,536 entries or more in its sources, a block of 128 at a time; a merge's search sections spooled in memory, to a file beside the run past 16 MiB | `Store.term_block`, `Postings.short`, `Sbuild.chunk_bytes`, `Sbuild.stream_min`, `Sbuild.spill` |

## Writes

| what | limit or default | where |
|---|---|---|
| one group | its encoding must stay within 256 MiB (268,435,456 bytes, the largest frame body): a larger group is refused with `Invalid "a group of N bytes is over the frame limit of 268435456"`, and the writer goes on | `Journal.max_body`, `Engine.too_large` |
| several groups at once | the groups resolved together go into one frame only while its body stays within 256 MiB: a group that would pass it waits for the next frame, and a large group starts a frame of its own, so a frame never passes the limit | `Engine.frame_limit`, `Engine.prepare`, `Engine.writer` |
| a large group | 20,000 operations or more, all `Add`: the faster path (arrays, sorts, a run merged at once; with rules, its facts a sorted prefix of the working set and its derived facts merged into its orders); below, or on any doubt (a rule that derives with a `Not` or an aggregate, a constraint broken, a second value of a one-valued property), the ordinary path | `Resolve.large_min`, `Reason.bulk` |
| derived changes of a group | at most $100{,}000 + 100 \times \text{its asserted changes}$, else refused, naming the rule that derived the most | `rule_budget` (`Reason.budget_base`, `Reason.budget_per`) |
| derived changes of a change of the rules or the ontology | at most $100{,}000 + 100 \times \text{its asserted changes} + 4 \times \text{the database's facts}$ | `change_budget` (`Reason.change_per`) |
| candidates the rules read in a group or a change | at most 10 times its budget of derived changes (a group of one fact: 1,001,000), else refused, naming the rule | `work_budget` (`Reason.work_per`) |
| a `Delete` and the links it follows | the facts they read and retract (a thing's facts of the kind, each thing that links to it, the linking things' facts) at most $10 \times (100{,}000 + 100 \times \text{the group's operations})$, 1,001,000 for one `Delete`; past it the group is refused whole, nothing done (delete the linking things first, in groups of their own); then the frame limit above, for the retractions they make | `work_budget`, `rule_budget`, `Resolve.resolve` |
| links that name a kind | the kind a thing is of: a fact a write asserted (none a rule gives); no rule gives such a link; a link's kind and `on_delete` do not change on a database that has them (a migration, not built yet); checked on the faster path of a load too, which leaves the group to the ordinary path on a link to a thing that becomes of the kind in the group | `Resolve`, `Schema.link` |
| changes in the background | one at a time (the next waits); none beside a background merge; the writer waits for one more than 65,536 groups behind; one with new things is computed in its group | `Engine.change_backlog` |
| rounds on several domains | from 20,000 facts a round, up to 4 domains (`Bulk.domains`), rules without `Not` and aggregates, in a group the writer reasons itself (not a change in the background) | `Reason.par_min` |
| a rule | 1 pattern or more, at most 64 variables; a pattern's property a constant, or a variable bound by a pattern whose property is a constant | `Rules.check` |
| a small relation (unfolded on) | at most 10,000 facts, by exact counts; at most 10,000 rules unfolded from one rule | `Reason.small_limit`, `Reason.unfold_limit` |
| a template | one `every` pattern a rule, no `Not` or aggregate beside it; a list of at most 64 members (a group that makes a longer one is refused, naming the rule); no rule gives a list's property | `Reason.template_limit`, `Rules.check` |
| equality (`cepheus/same`) | two values are never the same thing, nor two properties, nor a thing a rule names; no `Not` or aggregate in a rule set that makes things the same; with equality the closure modules, the path of loads and the rounds on several domains are off | `Reason.apply_merges`, `Resolve` |
| OWL 2 RL (`Cepheus.Owl`) | property chains of two links (a longer one through properties of the program's); `owl/HasValue` a thing and `owl/TargetValue` a text (other values: a rule of the program's); AllDifferent, AllDisjointClasses, AllDisjointProperties as their pairs; `Why` gives the rewriting of an equality, not the equality's own proof; from Cesia (`cesia/cepheus/owl`) no `Why`, and the n-ary axioms written as their pairs by the program | `src/owl.ml` |
| the EL reasoner's saturation | at most 200,000,000 conclusions and 600 s (checked every 4,096 conclusions on each domain), else the group is refused; on `Bulk.threads` domains, one below 20,000 concepts | `El_view.caps`, `El_sat.saturate` |
| the EL reasoner's properties | at most 65,535 after its chains of three or more are cut in two (its links hold a property in 16 bits) | `El_sat.saturate` |
| the EL reasoner's input | a union on a left side split into at most 64 alternatives (beyond, read as a whole); an anonymous expression read to a depth of 64 (deeper, a named class) | `El_index.alternatives`, `El_view.read` |
| the EL reasoner's kept saturation | the last one made, for the ontology of the last view that needed it (a process, all its databases) | `El_view.cache` |
| the EL reasoner's code | a plugin, `cepheus_dl.cmxs`, carried inside the `cepheus` command (as SPARQL's engine, below), loaded once a process at the first group that needs it, whatever domains ask at once; on Linux from a sealed memfd opened as `/proc/self/fd/N` (`/proc` needed), elsewhere from a file of `TMPDIR` (else `/tmp`), mode 0600, removed once loaded; of this very build (the CRCs of every interface and implementation it uses); never unloaded; a program that does not carry it refuses the group that needs it | `El_hook.get`, `Plugin.ensure`, `Plugin.load`, `plugins/carried.c` |
| full-text search's code | a plugin, `cepheus_search`, inside the `cepheus` command (its read-only data, made a sealed memfd at its first use), loaded once a process at the first group that writes a searchable property, the first merge of one, the first Match or snippet; of this very build (the CRCs of every interface and implementation it uses); never unloaded. A program without it (an OCaml program that links neither `cepheus_plugins` nor `cepheus_search`) refuses those with `Invalid`. Cesia's engine holds none of it on Linux: the file `native/cepheus_search-TAG.cmxs` beside it, a regular file of 64 MB at most, read once at the first search, checked against the BLAKE2b-256 digest the engine carries, its bytes loaded from a sealed memfd | `Search_hook.load`, `Plugin.ensure`, `Plugin.beside` |
| a closure module | prp-trp, or the linear pair over another property, with distinct variables, no constant, no range; on a property of links that takes many values, none unique; one module a property | `Reason.find_modules` |
| operations in a group | no other limit; every `Expect` is checked against the state before the group | |
| a batch | up to 4,096 waiting writes resolved at once | `Engine.max_batch` |
| a frame | the batches resolved during an fsync join the waiting frame until its body passes 8 MiB; then the writer waits for the fsync | `Engine.max_frame` |
| a segment | a new segment begins when the next frame would take the current one past 64 MiB | `Journal.segment_limit` |
| frame overhead | 44 bytes (a 28-byte header and a 16-byte trailer) | `Journal.fh`, `Journal.ft` |
| segment header | 40 bytes | `Journal.seg_header` |
| writers | one per database, a thread beside its syncer's; the writers of every database of the process share the writers' domains, as many as the cores by default (a new database takes the one with the fewest databases; a domain whose databases all closed ends): a server of 200 databases holds 8 of them on 8 cores | `Engine.start`, `Writers.run`, `Writers.writers` |

## Merges and runs

| what | limit or default | where |
|---|---|---|
| when a merge starts | when the changes since the last merge pass 200,000 | `Engine.compact_min` (200,000), `Engine.needs_compaction` |
| levels | level $l$ (1, 2, 3, ...) holds at most $200{,}000 \times 4^l$ rows: 800,000, 3.2 M, 12.8 M, 51.2 M, ...; a run's rows are its additions and its retractions | `Engine.ratio` (4), `Engine.cap` |
| what a merge takes | the delta and the newest runs, down to the first level whose capacity holds them all; one run is written there | `Engine.plan` |
| a large group's merge | the delta and the newest runs of the levels below the one that holds it; its run stays beside that level's runs until 16 of them would lie side by side, then all are merged | `Engine.tier` (16), `Engine.plan_large` |
| runs a merge takes | at most 31 (the pass by thing keeps a thing's sources in the bits of an integer, two a run); a database has at most 16 plus one a level | `Snapshot.max_take` |
| `snapshot` | the delta and every run into one run, at the deepest level among the runs or deeper if they do not fit there; nothing if there is one run and no group since the last merge | `Engine.plan_all`, `Engine.snapshot` |
| what counts as a change | every addition or retraction applied since the last merge (one undone later counts twice) | `Store.change` (`dn`) |
| catch-up | the merge replays the groups written meanwhile until it is fewer than 256 behind; then the writer replays the rest and switches | `Engine.catch_up` |
| a merge's fsyncs | every 8 MiB while the journal is writing, else once at the end | `Snapshot.sync_every` |
| after a failed merge | the next one waits until the delta has grown by another threshold | `Engine.finish_merge` |
| run files kept | the chain from 0 to the newest group (no fallback outside it: the journal rebuilds any run); a merge's file is one more while it is written | `Snapshot.install` |
| run header | 4,096 bytes | `Snapshot.header` |
| page | 16 KiB (16,384 bytes) | `Pages.bits` (14) |
| page table | 8 bytes a page of the run's layout (the file page that holds it, its CRC) | `Snapshot.merge` |
| thing block, row block, offsets block | 128 things, 128 rows of a property, 128 offsets | `Store.tb` |
| run format | 11, and 12 in a wide database (its rank tables in chunks of 512 numbers, a row block's least thing in 8 bytes); runs of formats 9 and 10 are read as they are (format 9: no pairs), those of formats 5 to 8 and the snapshots of formats 1 to 4 (`<group>.snap`) are set aside at open, the journal replayed, and the first merge removes them; a run of a format above 12 refuses the open (`Invalid "... newer than this binary ..."`), no file changed | `Snapshot.format`, `Snapshot.format_wide` |
| meta file `DIR/cepheus` | format 1 (narrow) or 2 (wide); a format above 2 refuses the open, saying it is newer; a binary from before the wide numbers refuses format 2 at its first read (`DIR/cepheus is not a Cepheus database file`), no file changed | `Engine.meta_format` |
| pairs (`within`) | any number of declared pairs, a property within one other; a merge holds the rows of each pair of its run in memory while it writes it, 24 bytes a row and as much again for their sort (a bottom run of 2.5 M invoices: about 120 MB); a pair is read only when every run holds it | `Snapshot.merge`, `Store.pair_ready` |
| journal format | 2; a journal of format 1 is converted once at open | `Journal.format`, `Journal.convert` |

## Memory and the cache

| what | limit or default | where |
|---|---|---|
| the cache | 1 GiB (65,536 pages) for the whole process, or an eighth of its memory limit when less | `Pages.capacity`, `Pages.default_capacity`, `set_cache` |
| smallest cache | 16 pages (256 KiB): `set_cache` rounds below up | `Pages.set_capacity` |
| S3-FIFO's small queue | a tenth of the cache | `Pages.make_room` |
| ghost queue | as many keys as the cache has pages | `Pages.make_room` |
| a page's counter | 2 bits (0 to 3) | `Pages.touch` |
| pages in memory | under 1.25 times the cache: a full collection after each quarter of the cache evicted (256 pages, 4 MiB, at least) | `Pages.room` |
| the heap during a search build | a full collection when the major heap has grown 256 MiB past its size after the last one, checked after each chunk of analysis, every 1,024 terms of a copy and at the build's end; then malloc's free pages go back to the system | `Sbuild.tidy` |
| a run read whole at open | when its pages fit in the cache | `Snapshot.check_and_build` |
| a larger run's tables read at open | when their pages fit in the room the cache has left; read in the file's order, up to 64 file pages (1 MiB) a read, by up to 4 domains from 64 pages | `Snapshot.check_and_build` |
| a merge | the cache, at most 2 page buffers for each of the 18 streams of the pass by property (11 measured), 25 bytes a page of the new run's layout, the block being coded, and the new run's text hash table (8 bytes a text) | theory |
| a large group | the caller's list of operations (72 bytes an `Add` and its value: 883 MB for 9.4 M), 18 bytes a fact in the group's order and 16 by property (Bigarrays; 14 and 12 when the peak below was measured, before the things took 8 bytes), the radix sort's room for its largest property on each of 2 domains, and the receipt (a pair a new thing), the group's journal coding (21.6 MB at 9.4 M facts, built in memory, then written by pieces of 1 MiB): about 1.5 GB at the peak of a load of 10 M facts in two groups, of which 0.88 GB is the caller's list | measured |
| the delta | about 170 bytes a change, until the next merge | measured |
| the runs | about 5.4 bytes a fact at 10 M facts (the bench's data), read through the cache; 17 bytes a page of a run's layout for the cache's tables | measured |
| recovery | each segment through a window of 4 MiB; a frame longer than the window is checked by pieces and read whole only to replay its groups; a frame that does not check is read whole from its offset to the segment's end, to decide torn or damaged | `Journal.window`, `Journal.scan` |
| `verify` | the same window; every frame decoded, a longer one read whole | `Journal.read` |

## Questions

| what | limit or default | where |
|---|---|---|
| variables | at most 64, the wire's bound (below); the planner's estimates keep the bound variables in the bits of an `int`, 0 to 62: the 64th is placed by a flag of its own and estimated as unbound | `Query.order` |
| the order of the variables | the best order for its estimated work, by a dynamic program over the subsets of the variables that are neither a thing's field nor a constant's (those have a known place), for up to 12 of them ($n 2^{n-1}$ steps); greedy beyond | `Query.order`, `Query.dp_max` |
| parallel questions | a level of 20,000 candidates or more (exact counts), wherever it comes in the order; or the first level of two candidates or more past the levels of one, when the planner expects 80,000 candidates of work or more (4 times 20,000: an estimate asks for more than a count), once its candidates' work, measured (1,024 candidates at least), says the rest takes 80,000 or more at the same rate, and 2 candidates a domain are left | `Query.parallel_min`, `Query.probe_more`, `Query.probe_min` |
| domains of a question | the machine's recommended count, at most 8: its own and up to 7 of the process's helpers (below) | `Query.domains` |
| the questions' helpers | the domains that help large questions, shared by every question of the process: the cores less one (7 on 8), within what the runtime's cap leaves (below); parked between questions, each leaves after 1 s without one; a question that finds none free runs on fewer domains, its own at least, never fails for want of one | `Pool.limit`, `Pool.keep`, `Pool.help` |
| a question's time | the server's `[clients] question_timeout`, 0 to 604,800 seconds (0: none), 30 by default; a program's `timeout` (`Find`, `Watch`'s first answer) is taken when shorter, and when longer only from an admin token; from the request's start; looked at every 1,024 candidates of each domain (a read of the monotonic clock); past it, the question ends `timeout` ("the question took more than N s"), its rows sent before it (a streamed Find) ended by the error | `Config.default_question_timeout`, `Core.question_seconds`, `Query.every`, `Query.check` |
| a question whose program left | the program's connection looked at (poll(2), `POLLRDHUP`: its side closed) at most every 10 ms of the question's checks: the question stops, its domains back in the pool, nothing sent; the server's status counts it (`questions.cancelled`) | `Query.look_ms`, `Fdpass.peer_closed` |
| slices | $\min(\text{candidates}, 16 \times \text{domains})$, taken in turn from a shared counter; each with its accumulator, merged in slice order, but for a Group's (one table a domain, its sums and bags not depending on the order) | `Query.fold`, `Answer.table` |
| the leapfrog of a level | the slices among a variable's first 62 patterns whose count is at most 8 times the source's; its other patterns are checked one by one | `Query.fold` |
| the property of a pattern | a constant: no variable in the property position | `Query.pattern` |
| Sort, Limit, After | keys: columns of the select, one a column at most; Limit 1 to 100,000 rows a page (0 on the wire: none), plus the copies of its last row, for `Find` and `Watch` alike (a watch holds that many rows); After needs Sort and a value of its type for every column, else `invalid`; a watch takes no After, no Limit without Sort, and neither with aggregates | `Top.check`, `Top.max_limit`, `Live.subscribe` |
| Prefix | 1 to 1,024 bytes; a text variable that a pattern gives as its value | `Ask.max_prefix` |
| Match | at the top of Where only, at most one score variable each, numbered with the Truncs; its fields searchable texts of the database, each weight a float; a query of 1 to 1,024 bytes and at most 64 words, phrases and alternatives, with a word not after `-`; a prefix stands for the 512 most frequent words that start with it among the first 16,384 of each run's dictionary and of the delta (in byte order), a fuzzy word for at most 2,048 words within its edits, either then for its 128 most frequent terms; the question's time looked at after each term's list and every 256 documents a scan analyses; no `Watch` (a write moves every score); BM25 with k1 1.2 and b 0.75 | `Search.max_query`, `Search.max_clauses`, `Search.max_candidates`, `Store.prefix_scan`, `Search.max_expansions`, `Search.k1`, `Search.b` |
| Not, Or, And, In | Not and And: 1 to 4 patterns and conditions; Or: 2 to 4 alternatives; In: at most 100,000 values (a page's rows at most: a page's ids go back in one question); at most 64 operators and their items in a question, and its Ors at most 64 questions to ask (the product of their alternatives); no Not, Or or Optional inside Not and Or | `Ask.compile`, `Ask.max_in`, `Ask.max_operators`, `Ask.max_conjunctions` |
| Less, LessOrEqual | two variables of one type (int, float, date, money, text, link; not bool), each bound by a pattern (or a Not's own); at the top, in a Not, in an alternative of Or. Two large sets that nothing else joins are a cross product: $n^2/2$ pairs kept of $n$ values a side, which the question's time and, at the server, its work budget (below) bound as any cross product's | `Ask.types`, `Query.fold` |
| Optional | at the top of Where only; its thing a variable a pattern binds, or a thing; its value a variable in no other item, one of the question's first 62 (the mask of a row's missing cells is an `int`), and at most 62 columns in the Give of such a question; no Sum, Min or Max of its variable; a missing cell is the link $-2^{62}$ on the wire | `Ask.compile`, `Ask.max_optional_var`, `Ask.projector`, `Value.missing` |
| a Sum of a group (`Count`, `Sum`, `Min`, `Max`, and a report's) | of ints or money, exact while its total is an Int, within $-2^{62}$ to $2^{62} - 1$ ($\pm 4.6 \times 10^{18}$): money of scale s sums to $2^{62} / 10^s$ units, 46 quadrillion of `Money(2)`, 4.6 of `Money(18)`. Kept as OCaml adds ints, modulo $2^{63}$, with the times it wrapped beside it (a word a group's Sum, made at its first wrap), so a total is refused exactly when it is no Int, whatever the order of its rows and the cores that add them: `invalid` (`Sum of NAME passed the 63 bits of an Int in the group K: ...`), whatever the page, and a watch of it ends with that error at the frame that takes it past them; never wrapped around. `Count()` cannot pass them: it adds 1 a binding, and $2^{62}$ bindings take 146 years at one a nanosecond (the server's work budget, below, ends a question far before) | `Agg.wrapped`, `Answer.check_sums`, `Live.check_sums` |
| a report's aggregates | `Avg`, `Variance`, `Stddev`: two exact sums a group (integers of 30-bit parts: a few words for ints, dates and money; as many as the floats' exponents span, at most about 140 parts); `Count(x)`, `Values`, `Quantile`: a group's different values with their counts, two words each in a table at most half full, four cells each charged to the answer (below): past its bound, `too_large`. Selection of a quantile in about linear time, at most $O(d \log d)$ for d different values (a sort after $2 \log_2 d$ partitions); `Values` sorted, $O(d \log d)$. `Avg`, `Variance` and `Stddev` are exact past 63 bits (their sums have as many parts as they need); a `Quantile` between two values stays between them (their difference in floats when it passes the ints). A watch of a report keeps the same a group, by difference, its cells counted in the watches' bound (below) when it starts. Of an Optional's variable: `Count(x)` and `Values` only | `Agg`, `Answer.report`, `Live.kept` |
| windows and `Each` (protocol 10) | at most 64 windows a select; `last` and `back` 1 to 100,000 rows; a window needs `Sort`, `Each` needs `Sort` and `Limit` or a window, and takes no `After`. A window costs one pass of its rows ($O(n)$, whatever its frame: exact sums added and taken out, a monotone queue for `Min` and `Max`), on the rows the answer holds (the first k for a `Limit` alone, else every row), whose cells and the windows' values are charged to the answer. `Each` with `Limit: k`: for k up to 32, a group's first k rows (and the copies of its k-th) held in the order, a row put at its place (k comparisons at most); for a larger k, at most 2k rows a group, $O(n \log k)$ comparisons at worst; about one comparison a row once a group holds its k, a binding past its k-th made into no row; groups' keys and rows charged. A page after a cursor: one fold of the rows before it, none held but the last `max(last - 1, back)` of them and, for `Rank(dense = true)`, their different places. A running sum past 63 bits: `invalid` in a row the answer gives, naming its column. No watch | `Window`, `Answer` (Over) |
| Trunc | units second to millennium; an IANA zone name of letters, digits, `_`, `-`, `+` and `/` (no empty part, `.` or `..`), at most 255 bytes, read from `$TZDIR` or `/usr/share/zoneinfo` (a file of at most 4 MiB, no leap seconds), each zone once a process (at most 4,096 kept); its variables numbered after the question's, at most 62 variables and Truncs together; at the top of Where only; a key of Give and Sort, never a condition. A date of the least ones ($-2^{62}$ ms, 146 million years before 1970) whose unit starts before the least date is `invalid`, naming its property (its start is no date); a unit never starts after its date, so none passes the largest | `Zone`, `Zone.least_second`, `Ask.derived` |
| a range of a float | floats as bounds; each candidate checked in IEEE 754's totalOrder (a float's index word is a number of the dictionary, in no order of values), where an int's, a date's or money's range is read from the sorted index | `Query.compile` |
| a range of a thing | `Above`, `Below` and `Between` take a thing's id (an Int); its pattern's value a variable: the candidates read from the range's first thing in the property's column (each part's rank table, a word of 32 things a step), and counted there for the planner from the rank tables and offsets ($O(1)$ a part; the delta's things one by one up to 256, past them an upper bound, the delta's additions of the property); its value a constant of 64 things or more: read from the range's first by two binary searches a run, fewer each checked | `Query.seek_min`, `Store.holders_from`, `Store.count_holders`, `Store.delta_look` |
| a question's work at the server | 1,000,000,000 lookups of its join a domain its first level is split into (every domain when that level has 20,000 candidates or more, one otherwise: as before the splits of deeper levels), the candidates of every domain that takes part added together, each at its looks (every 1,024 candidates) and at its end, so that it is the same whatever the number of domains that take part, its Nots' own questions together counted against it: its candidates at most that over the most patterns one variable has (each candidate is looked up in every other pattern of its variable), so a question that repeats a pattern does not multiply its work within the budget; past it, `too_large` ("the question passed the server's budget"); a watch past it at a frame ends with `too_large`; a program reading in its own memory has none | `Answer.question_budget`, `Answer.work_budget`, `Query.Over_budget` |
| the patterns of a question over the wire | at most 64 (as many as its variables may be), refused before they are decoded (`invalid`, and the connection closes; the Cesia client refuses such a question before it sends it) | `Wire.max_patterns` |
| an answer the server holds | 8,388,608 cells (rows times columns) while it is built: a Find with Sort or with aggregates, a watch's first answer (under its hub's lock, four cells a cell: its rows become values); past it, `too_large`. A Give without Sort past it (or past the pool) is never refused for its size: it is asked again and its rows coded as the join finds them, in frames of about 1 MiB, on one domain, none held, so a cross product of patterns that share no variable (the AGM bound of their product's size, Atserias, Grohe and Marx 2008) streams at no memory cost; within it, it is held as before (on several domains when large). A heap of Sort and Limit counts $\max(64, 2k)$ rows of each of its slices at most; a program reading in its own memory has no bound | `Answer.max_cells`, `Answer.stream` |
| the answers being built at once | 33,554,432 cells, every connection's held answers together (the connections run their questions at the same time); past it, `too_large` ("ask again in a moment"). Measured at 8,388,608 cells, the peak above the server's base: 128 MiB sorted, 167 MiB grouped, 57 MiB a watch's: the four of them about 0.7 GiB, under a tenth of the documented unit's `MemoryMax` | `Answer.pool_cells`, `Answer.charge` |
| the heap path | a buffer of at most $\max(64, 2k)$ rows a domain before it is sorted and cut back to $k$ | `Top.push` |
| the index path | the first key an int, a date, money, a link or a text that a pattern gives as its value, or the thing of a pattern (a page of a kind by its ids, of the fewest-facts pattern the thing has); a first window of $k$ facts ($k$ things for a thing, $k + 1$ after a cursor), each next one at least twice the one before, or what the rows found so far say the page needs (a text's: the next texts in byte order, merged over the runs and the delta, the heap answering when the delta holds more values of the property than the estimate; a thing's: the next things of its property, or of its constant value, in the order of their ids from the cursor and within the question's ranges on it, merged over the runs and the delta: the delta's from its map by value when it holds at most 512 entries of the property, else from its map by thing, read up to the runs' next thing); a budget of half the planner's estimate of the question (`Query.estimate`), in facts or things read, past which the heap path answers; taken when the estimate is over $4k$ | `Top.give`, `Top.lead`, `Store.holders_from`, `Store.delta_few` |

## Files and the platform

| what | limit or default | where |
|---|---|---|
| processes | one engine per database: an exclusive `lockf` lock on `DIR/lock`, kept until close or death; inside one process, a table of the held locks keyed by the lock file's device and inode, so every path to the directory is one database | `Disk.real.lock` |
| `DIR/cepheus` | 37 bytes: 17 of magic, 16 of id, 4 of CRC | `Engine.read_meta` |
| file descriptors | one for the journal's current segment, one for each run file a live view holds (closed when no view holds the run any longer and the garbage collector frees it) | `Snapshot.check_and_build` |
| run files | 64-bit little-endian machines (the in-memory layout); the journal is portable | formats |
| durability | relies on `fsync` meaning durable, for files and for directories (Linux and its usual file systems) | [operations](operations.md#disks) |
| OCaml | 5 (domains), with `unix` and `threads`, and its C compiler for `src/crc32c_stubs.c` and `src/clock_stubs.c` | `src/dune` |
| domains a process | the runtime's cap, 128 in OCaml 5.5 (`OCAMLRUNPARAM=d=N` raises it, read when the program starts; Cepheus reads the same variable): Cepheus spawns at most the cap less 16 (left to the program's own domains); a domain it may do without (a merge, a change of the rules, the parts of a snapshot's reads, a helper of a question) is not spawned past it, and its work runs on a thread of the domain that asked, or on fewer domains. Each domain costs every minor collection a little (it stops them all): Cepheus keeps few | `Pool.cap`, `Pool.margin`, `Pool.try_spawn`, `Writers.background` |
| processor | x86-64 with SSE4.2 (part of the x86-64-v2 level; Intel since Nehalem, 2008, AMD since Bulldozer, 2011), or arm64 with the CRC32 instructions (optional in ARMv8.0, required from ARMv8.1), on Linux or macOS; another one is refused when the program starts, another architecture does not build | `src/crc32c_stubs.c` |

## The server

| what | limit or default | where |
|---|---|---|
| a frame | at most 16 MiB of body (a length over it is answered `too_large` and the connection closes before the body is read); before Hello, 4 KiB (a Hello is a few hundred bytes); a header of 10 bytes | `Wire.max_frame`, `Core.max_hello`, `Wire.header` |
| a connection's reading buffer | 64 KiB, grown to a longer frame once a token was shown, back to 64 KiB once it is used; the buffers' bytes beyond their 64 KiB, server-wide: 64 MiB (four frames of 16 MiB), a connection that would pass it waiting for room before it reads on | `Net.base`, `Net.max_reading` |
| writes in flight a connection | 1,024 (stated in Welcome); at the limit the server stops reading the socket | `Core.create ~max_inflight` |
| replies not yet sent a connection | past 1 MiB, the server decodes no more of its requests until they are sent (a program that sends many requests and reads nothing holds a MiB and one reply of the server's memory); sent in pieces of 64 KiB, the output's memory given back past a chunk | `Core.max_out`, `Net.serve_conn` |
| a Find's reply | frames of about 1 MiB of rows (all but the last with the flag more); a Give without Sort past its cells sends each frame before it finds the next rows; a row longer than a frame by itself (texts of nearly 16 MiB side by side) ends it `too_large`, and a watch the same way | `Core.chunk`, `Core.stream_rows`, `Wire.add_push` |
| a Get's and an Open's reply | one frame, as before; when it would pass the frame limit, frames of about 1 MiB of facts or properties, all but the last with the flag more, which the clients join | `Core.send_items`, `Client.join` |
| a Write's receipt | within a frame: a group whose new things' receipt would pass it is refused (`too_large`) before it is applied; a group under 400,000 operations is not counted (40 bytes of receipt an operation at most) | `Core.write_bounds` |
| watches | 1,024 a connection (as its writes in flight), 65,536 the server (about 1.3 KB a watch of a shared question, measured: 85 MiB); what their windows and groups keep counts as cells: a connection's at most one answer's (8,388,608), the server's at most 33,554,432; past any, the Watch is `too_large`, and a watch the server ended (`lagging`, ...) no longer counts | `Core.max_watches`, `Core.max_server_watches`, `Live.kept` |
| variables of a question over the wire | 64 | `Wire.get_query` |
| a session's receipts | at most 4,096; forgotten an hour after the session's last write | `Sessions.max_receipts`, `Sessions.expiry_ms` |
| the session checkpoint | written every second while writes come, and at stop | `Net.checkpoint` |
| tokens.toml | read again within a second of a change | `Net.serve`'s ticker |
| a token | 32 random bytes, `cph_` and 43 characters of base64url; at most 256 characters are looked at | `Tokens.generate`, `Tokens.check` |
| I/O domains | `[clients] domains`, 1 to 64; default $\min(4, \text{cores} / 2)$ | `Config.default_domains` |
| the page cache | `[storage] cache`, default 1 GiB or an eighth of the memory limit when less | `Config.of_toml` |
| the Unix socket | `.s.cepheus.PORT`, PORT the port of `listen` or 7400; its whole path at most 107 bytes (Linux's `sun_path` holds 108 with its final zero: unix(7)), else the server does not start, and a program's connection is refused, each naming the path and its length | `Config.socket_name`, `Net.unix_listener`, `Client.open_socket` |
| databases a server | no bound of their own: 200 tested (each a writer and a syncer thread in the writers' domains, its journal and runs open); the process's descriptors (`ulimit -n`) and threads bound them | `Writers.run`, `test/server_limits.ml` |
| a database's name | lower-case letters, digits, `_` and `-`, 64 at most | `Config.valid_name` |
| databases added or dropped while the server runs | one change at a time (the catalog's lock); each written to `DATA/databases.toml` and forced before its reply; a replica asks for its primary's catalog every second; a database's index in the server is never given again within a run (a dropped one leaves a hole of a pointer) | `Net.add_database`, `Replica.catalog_s`, `Core.add` |
| a database closed when idle | `[storage] idle_close`, 0 (never, the default) to 604,800 seconds (a week); looked at once a second by the ticker; a single server's only (a replica's primary and a Raft cluster keep every database open); never a memory database; opened again at its next Open or request, at its index | `Config.max_idle_close`, `Net.park_idle`, `Net.wake` |
| a memory database | no bound of its own: its runs and journal take the machine's memory (`database.NAME.memory_bytes`), merged as on a disk; empty at each start | `Mem_disk`, `Net.open_memory` |
| a time to live (`Expire`) | 0 seconds to a hundred years (3,162,240,000 s), from the write's commit; a memory database's things only; the sweeper looks ten times a second and deletes 1,000 things a group, again until none is due; a request on the database deletes those due first; about 100 bytes of memory a thing with a time to live | `Core.max_expire_s`, `Net.sweep_batch`, `Expiry` |
| peers | 1: a single server; 2: a primary and its replica; 3 or more: a Raft cluster ([below](#a-raft-cluster)); a server whose `DATA/raft/members` exists is a Raft cluster's member (grown by `cepheus cluster init`, or waiting to join) | `Config.of_toml`, `Cluster.is_raft` |
| TLS | 1.3 only; certificates: ECDSA P-256, the CA valid 3,650 days, the others 825 | `server/tls_stubs.c`, `bin/main.ml` |
| the connections' threads | one a connection (and one more while it has writes in flight) | `Net.connection` |
| a local reader's queue | 64 MiB of frames not yet sent; past it the reader is cut off and follows again | `Follow.max_behind` |
| descriptors a message | 64 (a database with more runs than that cannot be followed; a database has at most 16 plus one a level) | `Fdpass.max_fds` |
| the visibility page | 4 KiB a database (`/dev/shm/cepheus-ID.visible`), the number in its first 8 bytes | `Fdpass.page_size`, `Follow.page_path` |
| a local reader's page cache | 256 MiB, set for the process when it follows its first database (`Client.local_cache`); it holds the pages of the newest runs: a run a merge replaced leaves it at once, as the server's do | `Client.follow`, `Follower.chain` |
| a follow stream's frames | the writer's frame, in wire frames of at most 1 MiB of groups (the flag `more`) | `Net.piece` |
| connections | `[clients] max_connections`, 1 to 65,536; default 512; over it a new connection takes the slot of the oldest one that has shown no token (closed without a word), else is closed at its accept (`too_many_connections` over the Unix socket) | `Config.default_max_connections`, `Net.serve`, `Net.take_oldest` |
| an idle connection | `[clients] idle_timeout` seconds, 0 to 604,800 (0: no limit); default 600: a whole request within it from the previous request, and what the server sends taken within it; before Hello, 10 s from the accept (or `idle_timeout` when shorter, whatever it is) for the TLS handshake and the Hello; the clock checked after every read, inside the TLS handshake and a TLS record too | `Config.default_idle_timeout`, `Net.hello_s`, `Net.timeouts` |
| a client's handshake | 5 s for connect, TLS and Hello (and a follow stream's Follow and Start), then the socket waits as long as it must; past it the attempt is given up as broken and tried again within the retry budget | `Client.handshake_timeout` |
| a client's retry budget | 30 s of tries to connect again after a broken connection; then `unreachable` (a write in flight was applied once or not at all) | `Client.retry_budget` |
| the log of slow questions and writes | `[log] slow_ms`, 0 to 3,600,000 ms (0: none); default 200: a question or a write at the server of that time or more gets a line, its constants written `?`; at most 10 lines a second (the next one counts those left out), each cut at 2,000 bytes, a write's properties the first 8 | `Config.default_slow_ms`, `Timings.lines_a_second`, `Timings.max_line` |
| the times of `cepheus status` | a question's and a write's at the server, from the request read to the reply coded (a write's once its group is durable); p50, p99 and the maximum over the last 60 s (six slices of 10 s: 50 to 60 s of values), within 1/32 above (3.1 %), up to 2^34 µs (4.8 hours: a longer time counts there, the maximum exact); counts and sums since the start; a domain's slices its own, 960 counters (7.5 KiB) each, made at their first value: a database timed by d I/O domains holds 2 × 6 × d of them at most (360 KiB for d = 4) | `Timings.bits`, `Timings.slice_us`, `Timings.slices` |
| a status's cost | a readdir and a stat a file of each database's journal and runs (a segment is 64 MiB: 16 a GiB of journal), a statvfs, the copy of each domain's slices; no lock of the server held while it is read | `Space`, `Timings.lines` |

## A Raft cluster

| what | limit | where |
|---|---|---|
| a group | 256 MiB, as on a single server; a frame past 1 MiB goes through the log in pieces of 1 MiB, applied whole at its last piece; a request is 16 MiB on the wire (a larger group: a change of the rules' consequences) | `Cluster.frame_limit`, `Cluster.piece` |
| an Append | 1 MiB of entries (at least one); 1,024 entries or 8 MiB in flight to a follower | `Raft.max_append_bytes`, `Raft.max_inflight`, `Raft.max_inflight_bytes` |
| the log's segments | 16 MiB: a new segment begins when the next round would pass it (a round larger than that is a segment of its own) | `Raftlog.segment_limit` |
| the log's start | cut each second, by whole segments, behind what every journal holds forced and every server holds (the floor); a server silent for 5 minutes, or one that needs a copy, is not waited for | `Cluster.floor_ms`, `Raft.floor` |
| a copy of the databases | frames of 1 MiB; refused when it would leave less than 64 MiB free; the source keeps its log after the copy's index for 60 s after its last byte; a refused or broken one tried again after 1 s, doubling up to 30 s | `Catchup.margin`, `Catchup.pin_ms`, `Cluster.start_fetch` |
| a file's records | entries of about 1 MiB, at most 16 MiB of them waiting for their commit at a time; a follower without the cluster's `vault.key` tries again every 2 s | `Cluster.files_commit`, `Cluster.vault_retry` |
| a handover at a clean stop | at most two election timeouts (1 s), then the stop goes on | `Raft.hand_over` |
| a damaged server's repair | it asks every peer once an election timeout (0.5 to 1 s); `Entries` of 1 MiB at most | `Raft.tick`, `Raft.give` |
| a fresh server (no Raft state) | asks every heartbeat (50 ms) until ⌊n/2⌋ + 1 other servers that are not fresh answered, or a majority of fresh ones | `Raft.end_fresh` |
| members | 64 at most in a list; one change at a time (a second one `busy` until the first is committed); a server added is a learner until it caught up: a round of the log to its end that ends within an election timeout (0.5 s); the leader looks for learners to promote every 50 ms; `cepheus cluster add` waits 3,600 s for it by default (`--wait`); `cepheus cluster init` waits 120 s for the server back as a leader | `Cluster.max_members`, `Raft.caught_up`, `Cluster.promote_loop` |
| a read at any member (ReadIndex) | the leader's index confirmed (from its lease, or by a round of heartbeats with `lease = false`; reads that come together share a round) and applied within two election timeouts (1 s), else `no_leader` | `Raft.read_index`, `Cluster.read_barrier` |
| the leader's lease | 9/10 of the minimum election timeout (450 ms) from the newest heartbeat a majority of the voters answered; clocks within 10 % of each other; `[cluster] lease = false`: none | `Raft.lease_ms`, `Config.lease` |
| the peer protocol | version 7; a peer of version 2 to 6 is taken, never sent what a later version adds (5: the catalog of the databases added and dropped; 6: a wide database's frames; 7: the members and the reads by index); a change of the members is refused while a member it keeps speaks 6 or older | `Replica.version`, `Replica.oldest` |

## The file vault

| what | limit or default | where |
|---|---|---|
| a chunk | 16 KiB to 256 KiB, about 73 KiB on average (FastCDC, normal size 64 KiB); the last of a file shorter | `Chunker.min_size`, `normal`, `max_size` |
| a node | 1,024 children at most (about 42 KB) | `Vault.fanout` |
| a pack | closed when its next record would pass 64 MiB | `Vault.pack_limit` |
| packs open for reading | 64 at once; past it, those not being read are closed | `Vault.max_open` |
| decoded nodes and chunks kept | 96 MiB in all, a third of it for nodes (CLOCK each) | `Vault.open_ ?cache` |
| compression | kept when it saves at least 1/32 of a chunk; warm LZ4 (acceleration 1), cold Zstandard level 9 | `Vault.encode`, `Vault.zstd_level` |
| a Zstandard frame's window | 1 MiB at most (a frame that asks for more is refused) | `vault_stubs.c` |
| a file | 1 TiB (2^40 bytes) through the server | `Files.max_size` |
| files being put at once | 4 a connection | `Files.max_puts` |
| a file's name, its type | 4,096 bytes, 255 bytes | `Files.max_name`, `Files.max_type` |
| a Put's pieces, a Load's frames | 1 MiB each (the client's); a frame 16 MiB at most | `Client.piece`, `Core.chunk`, `Wire.max_frame` |
| the index in memory | about 100 bytes a record | `Vault.index` |
| the master key | 32 bytes in `vault.key`, mode 0600 (refused if others may read it, or if it is a link) | `Files.master_file` |

## RDF

| what | limit or default | where |
|---|---|---|
| triples a group of a load | 250,000 (`--group N`, 1,000 at least); a statement cut inside past 4 times that, 1,000,000 at most (or the group's own size) | `Rdf_load.default` |
| a term of a document (an IRI, a literal, a name, a blank node's label, an XML text or attribute's value) | at a server 16 MiB, then the load stops with a syntax error; none for the command and the OCaml library | `Rdf_src.served` |
| a child of an RDF/XML or OWL/XML root, all it holds (and a root node element that is not `rdf:RDF`) | at a server 16 MiB, then the load stops with a syntax error; none for the command and the OCaml library (it is held whole in memory) | `Rdf_src.served` |
| IRIs a load keeps in memory | two generations of 1,000,000 names | `Rdf_load.options.cache` |
| nesting of Turtle's `[ ]` and `( )`, RDF/XML's elements, JSON | 256 | `max_depth` |
| a JSON-LD document | 256 MiB (read whole) | `Rdf_load.options.max_json` |
| XML entities | flat internal ones only, 1,000 at most, 16 MiB expanded in all | `Rdf_xml` |
| a remote JSON-LD context | none without a loader; the command's `--fetch-contexts`: HTTPS, 1 MiB, 10 s, no redirect | `bin/rdf_cmd.ml` |
| remote contexts in a chain | 32 | `Rdf_json.max_remote` |
| a list (the last step) | 100,000 members | `Rdf_owl` |
| the pairs of `AllDifferent`, `AllDisjointClasses`, `AllDisjointProperties` | 1,000,000 a load from Cesia or at a server (unbounded from the command), written in groups of 100,000; an axiom past them is named, not reasoned | `Rdf_owl.max_pairs` |
| lists several axioms name (`owl:unionOf`, `owl:intersectionOf`, `owl:oneOf`, `owl:hasKey`, `owl:members`, `owl:propertyChainAxiom`…) | the members read again for each axiom after the first: 1,000,000 a load from Cesia or at a server (unbounded from the command), the facts in groups of about 100,000, an axiom's members in one; an axiom past them is named, not reasoned | `Rdf_owl.max_pairs` |
| predicates times kinds | the 65,520 property ids, shared with rules | `Schema` |
| a load at a server | groups of 1 to 1,000,000 triples (0: the server's 250,000); one load a database at a time, two a connection; its digest 16 lowercase hexadecimal digits, checked against the bytes the server hashes (a document that does not give it is refused, what it wrote taken back) | `Server_rdf.max_group`, `max_loads` |
| a new version (`replaces`) | 1,000,000 triples, read whole to find the difference | `Rdf_load.max_replace` |
| nesting of the functional syntax's and OWL/XML's expressions | 256 | `Rdf_ofn.read ~max_depth` |
| a dump in the functional syntax or OWL/XML, a module | the whole graph's triples in memory: at a server 1,000,000 at most (`too_large` past them: dump Turtle or N-Quads, which stream); a module without `data` reads no individual's facts | `Rdf_out.max_owl_triples`, `Rdf_axioms.axioms` |
| the replies of a load (its groups) and of `Loads` (the records) | parts of about a MiB, joined by the client | `Server_rdf.loaded_parts`, `records_parts` |

## Formulas, the history and the knowledge tool

| what | limit or default | where |
|---|---|---|
| the steps of one formula's evaluation (each call, each cell read or built, each turn of a function's loop, each comparison of a sort, each step of a regex match, each 64 bytes of text read, built or compared, each 8 bytes of a text a function takes apart into characters, each byte of a text put in the order of the Unicode collation) | 1,000,000 by default: at most 3 s of one processor, under 1 s for most formulas; a database sets its own with `cepheus.FormulaSteps(db, steps)`, 1 to 10,000,000 (at most 30 s and some 600 MB of cells); then `#CALC!` | `Formula_hook.default_steps`, `max_steps`, `Formula_clock.steps` |
| decimals of `FIXED`, `DOLLAR`; characters of `BASE`, `DEC2BIN`/`HEX`/`OCT`, of a Roman numeral; `FACT`, `PERMUT`'s factors, `FACTDOUBLE`; `DOLLARDE`'s denominator | 127; 255; 255; 170, 300; $10^{18}$ (Excel's where it has one), then `#VALUE!` or `#NUM!` | `Fx_text.max_decimals`, `Fx_math.max_places` |
| the patterns the regular expressions keep compiled | 256, and 1,000,000 units of their programs; past either, all are dropped and compiled again when met | `Regex.max_cache_units` |
| the cells of one array | 1,000,000, then `#CALC!` | `Fx_value.max_cells` |
| calls nested while evaluating | 256, then `#CALC!` | `Fx_value.max_depth` |
| a formula nested when read from its text | 10,000 | `Expr.max_depth` |
| a text a formula makes | 32,767 characters (Excel's), then `#VALUE!` | `Fx_value.max_text` |
| a formula's text in a question over the wire | 65,536 bytes | `Wire.max_formula` |
| a rate found by iteration (`RATE`, `IRR`, `XIRR`, `YIELD`) | 100 Newton steps to 1e-10, then bisection; else `#NUM!` | `Fx_fin.max_iter` |
| the series and continued fractions of the distributions | 100,000 terms | `Fx_stat.max_iter` |
| `Optional`s in a rule | 4 (16 variants) | `Rules.max_optionals` |
| a formula's zone and language without `Locale` | UTC, `en`; `TODAY()` is `#N/A` | `Rules.default_env` |
| the nodes of a `Why` | 1 to 100,000 (1,000 by default): the prover stops there, the premises left one `{More: n}`; a fact met twice is proved once | `Wire.why_limit`, `Reason.why_within` |
| the facts of one `Why`'s answer | 8 MiB, the premises past it one `{More: n}` | `Wire.max_proof_bytes` |
| changes undone for one past view (`At`) | 1,000,000, past which `too_old` names the oldest group reached | `History.cap` |
| the groups of one `Groups` or `History` call; of one `Revert`; the things of one `Restore` | 1 to 1,000 (50 by default); at most 1,000 changes a group at a server; 1,000; 1,000 | `Wire.max_groups`, `max_changes` |
| the views a connection holds (`At`, `Suppose`) | 16; one unused for 600 s is closed | `Wire.max_views`, `Views.idle` |
| the changes a `Suppose` view holds at a server (written in it, and derived from them) | 1,000,000, then `too_large` | `History.cap` |
| the changes all the views of a server hold (undone for `At`, held by `Suppose`), every connection's | 4,000,000, then `too_large` until a view closes | `Views.budget` |
| the changes read to find the groups of a `Revert` | 1,000,000, past which `too_old` names the group reached | `History.cap` |
| properties and rules of a database | the numbers 16 to 65,535, shared; `Schema(db).Free` counts those left | `Schema` |

## SPARQL

| what | limit or default | where |
|---|---|---|
| a query, an update | 1 MiB of text; groups, expressions and paths nested 256 deep; a path of 1,000 steps; 10,000 triple patterns | `Sparql_parse.max_length`, `max_depth`, `max_path_steps`, `max_triples` |
| the solutions a step of a query holds | 1,000,000 (`[sparql] max_rows` on the server) | `Sparql_eval.default_limits` |
| the nodes a path's closure reaches from one start | 1,000,000 | `Sparql_eval.default_limits` |
| a join asked row by row (a bind join) | a left side of at most 256 solutions | `Sparql_eval.default_limits` |
| the changes of an update | 1,000,000 (one group) | `Sparql_update.default_options` |
| a query's or an update's time | the server's `question_timeout` (30 s); none by default in a program | `[clients] question_timeout` |
| a request's body, its head | 16 MiB (`[sparql] max_body`); 64 KiB and 30 s | `sparql/plugin/sparql_http.ml` |
| connections, requests | 256 at once (`[sparql] max_connections`); `[sparql] rate` a second a token (none by default) | `sparql/plugin/sparql_http.ml` |
| SERVICE, LOAD | off; SERVICE to the endpoints of `[sparql] service` only (curl: no redirect, 64 MiB, the query's time) | `sparql/plugin/sparql_http.ml` |
| a regular expression | 65,536 bytes, 20,000 steps of its program; no back-reference (the core's one engine, the formulas' too) | `Regex.max_program` |
| SPARQL's engine | a plugin, `cepheus_sparql.cmxs`, carried inside the `cepheus` command as the reasoner's (above), loaded only by `cepheus sparql` and by a server with `[sparql]` (before its databases open: one that cannot load it does not start, saying why) | `Sparql_hook.load`, `Plugin.ensure` |
