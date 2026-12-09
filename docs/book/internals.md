# Internals

`src/cepheus.mli` exports the engine's modules as `Cepheus.Value`, `Cepheus.Journal`, ... for the tests, the tools
and the benchmarks. They are not the API: they may change from one version to the next. This page lists what each
one offers. The modules with an interface file (`.mli`) come first, every name of it; the others (`Engine`, `Store`,
`Query`, `Resolve`, `Bulk`, `Snapshot`, `Pages`) expose their whole implementation, and only the names the tests and tools
use are listed.

```ocaml
open Cepheus

let () =
  (* a database on the simulated disk; a power loss; recovery keeps every confirmed group (G1) *)
  let sim = Sim_disk.create (Rng.make 42) in
  let disk = Sim_disk.disk sim in
  let db = Result.get_ok (open_on disk "db") in
  let[@warning "-8"] (Ok [ n ]) = declare db [ prop "counter/n" Tint ] in
  let r = Result.get_ok (write db [ Add (-1, n, Int 1) ]) in
  Sim_disk.crash sim;
  let db = Result.get_ok (open_on disk "db") in
  Printf.printf "after the power loss: group %d, value %s\n" (group (view db))
    (Value.to_string (List.hd (values (view db) (thing r (-1)) n)));
  close db;
  (* the check value of CRC-32C, and a histogram's percentiles, rounded up to their bucket *)
  Printf.printf "crc32c 123456789 = %08x\n" (Crc32c.string "123456789");
  let h = Histogram.create () in
  List.iter (Histogram.record h) [ 100; 200; 300; 1000; 5000 ];
  Printf.printf "p50 %d us, p99 %d us, max %d us, of %d\n" (Histogram.percentile h 0.5) (Histogram.percentile h 0.99)
    (Histogram.max h) (Histogram.total h)
```

```output
after the power loss: group 3, value 1
crc32c 123456789 = e3069283
p50 301 us, p99 5000 us, max 5000 us, of 5
```

## `Value`: values and types (`src/value.mli`)

| name | what it is |
|---|---|
| `type t` | `Int`, `Float`, `Bool`, `Text`, `Date`, `Money`, `Link`: `Cepheus.value` |
| `type typ` | `Tint`, `Tfloat`, `Tbool`, `Ttext`, `Tdate`, `Tmoney of int`, `Tlink`: `Cepheus.typ` |
| `has_type : typ -> t -> bool` | the value is of the type |
| `code : typ -> int` | the number that stores a type in `cepheus/type`: int 0, float 1, bool 2, text 3, date 4, link 6, money with d digits 5 + 16 d |
| `of_code : int -> typ option` | the reverse; `None` for an unknown code (money beyond 18 digits) |
| `typ_name : typ -> string` | `int`, `float`, `bool`, `text`, `date`, `money(d)`, `link` |
| `to_string : t -> string` | `42`, a float in hexadecimal (`%h`), `true`, a text quoted (`%S`), `date 1700000000000`, `money 120000`, `#65536` |
| `equal`, `compare` | floats by their 64 bits (`nan` equals itself, `0.0` differs from `-0.0`), the rest structurally |
| `encode : Buffer.t -> t -> unit`, `decode : Codec.reader -> t` | a value alone: a tag byte and the payload (the server's protocol; the journal codes a group's values in columns, [formats](formats.md#a-group)); `decode` raises `Codec.Short` |
| `inline : typ -> bool` | the index word is the value itself (int, date, money, bool, link); texts and floats are dictionary numbers |

## `Schema`: the table of properties (`src/schema.mli`)

| name | what it is |
|---|---|
| `type prop` | `{ name; typ; many; unique }`: `Cepheus.prop` |
| `p_name`, `p_type`, `p_many`, `p_unique`, `p_rule` | 1, 2, 3, 4, 5: the system properties |
| `first_prop`, `first_thing`, `last_thing`, `last_wide` | 16, 65,536, 2,147,483,647 ($2^{31} - 1$, the largest thing number of a narrow database) and 70,368,744,177,663 ($2^{46} - 1$, of a wide one) |
| `type t`, `initial` | a persistent table of properties and rules (a copy on change); the five system properties |
| `find`, `by_name`, `count` | a property by number, by name; one more than the largest number the table holds |
| `is_system p`, `is_prop_space e` | $1 \le p < 16$; $16 \le e < 65{,}536$ |
| `set`, `facts`, `system` | a changed table; the four facts that declare a property; the descriptions of 1 to 5 |
| `rules`, `rule`, `rule_by_name`, `set_rule`, `has_rules`, `rules_key` | the rules (thing -> name and canonical text); a key that changes when they change, by which their compiled form is cached |

## `Group`: the event (`src/group.mli`)

| name | what it is |
|---|---|
| `type kind` | `Retracted` 0, `Added` 1, `Derived` 2, `Underived` 3, `Now_asserted` 4, `Now_derived` 5: what a change does to its fact, the journal's kind byte ([rules](rules.md#derived-facts-are-in-the-journal)) |
| `type change` | `{ kind; e; p; v }`; `after kind` the state it leaves (0 absent, 1 asserted, 2 only derived), `present c` |
| `type t` | `{ n; time; by; why; first_new; count_new; changes }`: the group's number, the database's clock in ms, who, why, the first new thing and how many, the resolved changes |
| `encode`, `decode`, `equal` | the journal's coding of a group, format 2: its texts once, its changes in columns, in their order ([formats](formats.md#a-group)); `decode` raises `Codec.Short` on bytes that are not a group, never allocates for a count the bytes cannot hold |
| `type source`, `encode_source` | what the coding reads of a group's changes (kinds, things, the column of each value and the columns' properties and tags, the numbers, the floats' bits, the texts): from `t`'s array (`encode`), from a large group's arrays (`Resolve.encode_large`), or from a group's records and changes read by index (`encode_parts`), so all write the same bytes |
| `encode_parts b g ~n ~thing ~prop ~tag ~word ~text`, `tag_of_typ` | `encode` of the group with `n` more changes after its records, each `Derived`, read by index and never made records: a change of the rules' derived facts in its run of their own, read from the run's columns (`Engine`); columns and texts numbered in order of first use over every change, so the bytes are `encode`'s of the whole group. `tag_of_typ`: the tag of a type's values in the coding |
| `decode_v1` | the coding of format 1 (a change after the other), read only by `Journal.convert` |

## `Journal`: the write-ahead log (`src/journal.mli`)

| name | what it is |
|---|---|
| `exception Damaged of string` | durable data lost or changed; the message says where ([errors](errors.md#damaged-durable-data-lost-or-changed)) |
| `type position` | `{ segment; offset; next }`: a segment (by its first group), an offset in it, the group of the frame there |
| `max_body : int` | 256 MiB (268,435,456): the largest frame body; recovery takes a longer length field for damage |
| `segment_limit : int ref` | 64 MiB; the tests make it small |
| `window : int ref` | 4 MiB: the bytes of a segment a scan holds at once; the tests make it small (40 at least) |
| `create disk dir id` | a new journal, first group 1 |
| `recover ?frame ?after ~force disk dir id from on_group` | reads from `from` (the start without it) through the window, calls `frame` on each frame's position and `on_group` on each group, but for the frames whose groups are all `after` or before (checked by their CRCs, not decoded); with `force`, before replaying a group of the newest segment, writes that segment's newest frame again (its header if it holds no frame) and forces the segment and the directory (G13); cuts a torn tail durably, rebuilds the trailers of intact frames, returns the journal ready to append |
| `append j body first count` | one frame of `count` groups from `first`: written, then forced; on a failure, cuts the journal back to its last durable frame (forced; a failed cut is reported on stderr) and raises `Disk.Io`; every later append raises `Disk.Io` (G10, G13) |
| `type pending`, `begin_frame j len first count`, `body p buf off n`, `finish p`, `drop p` | a frame written by pieces (a large group's): its place taken at the end of the journal (in a new segment, made and forced now, when the current one would pass its limit); the body's pieces written in order, forced every `force_every` bytes (32 MiB); then the header, the trailer and an fsync; or the pieces taken back off the file, forced. A failure of `body`, `finish` or `drop` cuts the journal back and fails it, as `append`'s does. Nothing else may append between `begin_frame` and `finish` or `drop` |
| `written_body p` | the body's bytes written so far, read back (for the simulation) |
| `next_group`, `position`, `close` | the next group's number; where the next frame goes; closes |
| `verify disk dir id`, `read disk dir id f` | a strict full read: the number of groups; every group in order |
| `convert disk dir id` | reads each segment's header (40 bytes); every segment of format 1 rewritten in format 2 (written beside, forced, renamed over, the directory forced), its frames as they were; a frame that does not check is a torn tail in the newest segment (cut) and damage elsewhere (`Damaged`); returns the segments converted. `Engine.open_` calls it before anything reads the journal |
| `segment_name n` | `%020d.seg` |
| `write_us`, `fsync_us`, `clock` | histograms of each frame's `pwrite` and `fsync`, in µs; the time in µs |

## `Disk`: the file system as the engine sees it (`src/disk.mli`)

| name | what it is |
|---|---|
| `type fd`, `exception Io of string` | an open file; a failed call (`CALL PATH: REASON`) |
| `type t` | 16 operations: `exists`, `mkdir`, `readdir` (sorted), `openf path create`, `size`, `pread`, `pwrite` (exactly the bytes asked), `truncate`, `fsync`, `close`, `rename` (atomic), `remove`, `sync_dir` (makes a directory's names durable), `lock`, `unlock`, `now` (ms); and `parallel`: calls may come from several domains at once, each on its own files (`true` for the real disk; `false` for the simulated one, so that the engine makes them one after the other and a seed replays them) |
| `real` | the machine's file system (`lseek` then `read` or `write`; `lockf` locks, held in a table keyed by the lock file's device and inode, so that every path to one file is one lock) |
| `close_when_gone fd v` | a descriptor of `real` or `read_only` closed once `v` is garbage (a run's pages): the finaliser only puts it on a list with no lock, and the disk's next call on any file closes it, outside its lock; a finaliser that closed it itself ran inside that lock at times (an allocation of the same thread there) and raised EDEADLK |
| `read_all`, `write_file` | a whole file; a file written durably and atomically (beside it, fsync, rename, fsync of the directory) |

## `Sim_disk`: the simulated disk (`src/sim_disk.mli`)

| name | what it is |
|---|---|
| `create ?reverts rng`, `disk t` | a simulated disk drawing from a seeded generator (`reverts`: a failed fsync undoes the failed writes in memory, as Btrfs does; by default it keeps them, as ext4 and XFS do); the `Disk.t` the engine uses |
| `sector` | 512 bytes: the unit of loss and of tearing |
| `exception Crash`, `crash_after t n` | the $(n+1)$-th mutating call from now raises `Crash` instead of running: a crash inside a call |
| `type draw` | the choices of a power loss: `Names` (how many of a directory's name changes survive, a prefix), `Length` (a grown file's length), `Cut`, `Sector` (lost, kept or torn), `Tear` (how many bytes of a torn sector) |
| `crash ?choose t` | a power loss: files closed, locks released, each unsynced choice drawn at random or by `choose`, so a test can enumerate every outcome |
| `kill t` | the process dies, the machine stays up: what was written and not forced stays readable, to be lost at a later `crash` |
| `pending_names`, `flip_durable`, `fail_next_fsync`, `advance` | the name changes not synced; a silent bit flip in durable bytes (F3); the next fsync fails and the sectors written since the last fsync are marked clean without reaching the disk: a later fsync does not write them unless they are written again (F4); the clock moves |
| `fail_fsync_at ?crash_after t n`, `failures t` | the $(n+1)$-th fsync from now fails as above, and with `crash_after c` the process dies at the $(c+1)$-th mutating call after it; the fsyncs that failed so far |
| `durable_size`, `files`, `durable_bytes` | what is durable, for the checks |

## `Codec`, `Crc32c`, `Histogram`, `Rng`

| name | what it is |
|---|---|
| `Codec.put_varint`, `put_int`, `put_string`, `put_u64` | LEB128 varints (an int $\ge 0$ in 1 to 9 bytes), zigzag ints, length-prefixed strings, 8 bytes little-endian |
| `Codec.reader`, `get_varint`, `get_int`, `get_byte`, `get_string`, `get_u64`, `at_end`, `exception Short` | a bounded reader over bytes; every read past the end raises `Short` |
| `Pack.width x`, `Pack.mask w`, `Pack.bytes n w`, `Pack.get b bit w`, `Pack.put b bit x w` | bit packing: the bits of $x$ read as an unsigned 63-bit number (0 for 0, 63 for a negative); fields of $w \le 63$ bits one after the other, little-endian (field $i$ at bit $i \cdot w$), read by one unaligned 8-byte load, a shift and a mask when the field fits in it ($w \le 55$), byte by byte otherwise and near the end of the bytes; `put` writes into zero bits |
| `Pack.put_ints out n f`, `Pack.get_ints r n a at` | a column of n ints in blocks of 128, each a frame of reference or deltas, whichever is shorter ([formats](formats.md#a-group)): one pass a block finds both ranges, fields of up to 31 bits are packed by a running word written 4 bytes at a time; `get_ints` raises `Codec.Short` on bytes that are not a column |
| `Crc32c.bytes b off len`, `Crc32c.extend crc b off len`, `Crc32c.string s` | CRC-32C (`extend`: the CRC of the bytes whose CRC is `crc` followed by these, for a frame checked by pieces), reflected polynomial 0x82F63B78, by the processor's instruction: the module checks the bounds (`Invalid_argument "Crc32c.extend"` otherwise), then calls `src/crc32c_stubs.c` by pieces of at most 1 MiB, so that another domain asking for a collection waits at most about 0.1 ms (a C call never stops for the GC); about 9 GB/s here. Its initialisation fails with `Failure` on a processor without the instruction |
| `Histogram.create`, `record`, `merge_into`, `percentile h q`, `total`, `max`, `mean` | log-linear buckets as HdrHistogram: exact below 256, then 128 a power of two; a percentile is rounded up to its bucket's highest value, never above the largest recorded |
| `Rng.make`, `copy`, `next`, `int r n`, `bool`, `chance r p`, `pick`, `split` | SplitMix64 (Steele, Lea, Flood 2014): the same seed gives the same numbers on every machine; not for cryptography |

## The modules without an interface

| module | the names tests and tools use |
|---|---|
| `Engine` | `open_`, `start` (`?follow`: the hooks the syncer calls before a frame's write and after it is published, for the server's local readers), `stop`, `write`, `snapshot_live`; `whole b` (a batch's groups with all their changes: a change's derived facts in its run of their own are coded into its frame from the run's columns and kept in the batch's `rest`, made records only here, by the watch's thread); the deterministic steps the simulation drives: `prepare ?release` (`release i`: request i, a large group, is mapped and its operations can go), `commit`, `merge_begin` (`~all` for a full merge), `install`, `compact`, `close`; `plan`, `plan_all` and `plan_tier` (which runs a merge takes, and its level; `plan_tier`: the delta and the newest runs down to the last of the first level two runs share, for an idle writer), `tidy l` (the server's tick: an idle writer merges such a tier, in the background), `cap l` (the capacity of level l, `compact_min * ratio^l` saturated at `max_int`); `read_meta disk dir` (the database's id); settings `compact_min` (200,000), `ratio` (4), `frame_limit` (the largest frame body the writer makes: `Journal.max_body`; tests make it small); counters `merges`, `frames`; histograms `prepare_us`, `switch_us`, `merge_us`, `large_resolve_us`, `large_encode_us`, `large_merge_us`; `on_merge` (a hook the bank test uses to compare old and new views at each switch) |
| `Store` | the view (`runs`, newest first, each with its parts `a` and `t`, its groups `lo`, `hi` and its `level`; `delta`, `dict`, `schema`, `group`, `next_e`) and its reads: `iter_facts`, `iter_values`, `iter_things`, `iter_prop`, `iter_range`, `mem`, counts; `nth_bound v p w m` (the m-th fact of p from w in each run's index and in the delta, the nearest to w: where the index path's search for a window of m facts starts); the delta's facts of a property by value in `VM`, a balanced tree as `Map`'s whose nodes keep the sums of their subtree's net counts and additions (an order-statistic tree), so that `count_range` and `nth_bound` read the delta in $O(\log n)$; `set_sorted` (a group's changes applied to the delta together: ordered by (property, value, thing), by stable radix sorts of 11 bits a pass, `radix_by`, when there are 256 or more, by the comparisons below; a property the delta holds no value of gets its tree of values built at once from them in order, `VM.of_sorted`, in $O(n)$); the maps of ints of the delta (`IM`: by thing, a value's things, a thing's net counts) are the balanced trees of Stdlib's `Map.Make (Int)` written out, the same functions, with `IM.of_sorted` (the tree of sorted bindings in $O(n)$, a node a binding, where Map's ways from sorted keys copy a path a key or split and join by unions: about 65 words a binding against 6, measured); `iter_range_values` (the values of a range, each once: on one run with no change of the property, side by side, no table); `holders_from v p ?value ~desc ~from ()` (the things that hold p, or the fact (p, w), in the order of their ids from a thing on, each once: each part's column rank table a word of 32 things at a time, the rows of (p, w) from a binary search, the delta's from its map by value (at most 512 entries of p) or by thing (read only up to the runs' next thing), merged, each thing checked when the view has several runs or a change of p: a sort by a thing, a range of a thing) and `count_holders v p lo hi` (the facts of p of the things lo to hi: the rank tables and offsets, $O(1)$ a part); `value v typ w` and `text v i` (a word back to a value); `facts v` (the number of facts); `run_rows r` (a run's rows, which the levels weigh); `of_runs`; `add_texts v texts` (a large group's new texts at once: their ids from the first returned, one new view); the readers of one part (`base_*`), over format 8's sections: a lookup of a thing's property reads its column (`cthing`: a rank word; `crows`: one offset header; `cval`: a directory entry and a field; the entries held in `base.cols` by `ready`), its slices for the leapfrog (`slice_values`, `slice_things`, `read_values`, `read_things`) and for a level's candidates (`iter_slice_values`, `iter_slice_things`: the rows of a slice a level counted, read from its first row with no second lookup), `value1` (a one-valued property's one value), `iter_holders`, `iter_taken` (a property's things, its values, each once; its values read from the value index's rank words, a bit a value and no row decoded, when the property has one: `base_iter_indexed_values`); every fact of a thing reads the directory word and the block's page (its header's bytes; the record from the same page, or field by field for a block across pages), by property a row block's page or a value index; `hash s` (the texts' hash, [formats](formats.md#run-dirsnapshotslo-20-digits-hi-20-digitsrun)); `layout`, `rooms`, `offsets`, `of_offsets` (a part's sections, as a merge lays them out and a header lists them: 25 offsets in format 10, 24 in format 9, whose pairs' section is empty); the pairs (an index of two properties, `Schema.within`, run format 10): a part's section read once by `ready` into `base.prs` (12 words a pair), its readers `pr_find`, `pr_groups`, `pr_w1`, `pr_start`, `pr_w2`, `pr_e`, `pr_group` (a binary search of the groups' values), `pr_lower` (of a group's rows), `pr_mem`; the view's: `pair_ready v ~p1 ~p2` (declared, and held by every run), `pair_from v ~p1 ~p2 w1 ~desc ~from cell` (the things of w1 in p2's order from a value on, each run's rows merged with the delta's, a run's row checked against the delta and the newer runs' parts t), `pair_groups` (the values of p1, every run's and the delta's), `pair_part` (one run and no change of the pair: its groups read where they are, Each's way), `pr_cursor`, `pr_cw2`, `pr_ce` (a pair's rows read one after another, a block's directory entry read once); the delta's pairs `delta.dpr` (by p2: `byt`, each thing whose p1 or p2 changed since the delta began, its values of both; `byg`, a map of (w1, w2, thing) of those that hold both), kept by `pairs_after` at each change of a paired property's presence (in `change` and `set_sorted`; a thing's values read in the runs alone at its first change, `runs_one`) and made again by `pairs_reset` when a declaration changes (`Resolve.refresh`); `sort_ints` (ints sorted in place: a least-significant-digit radix sort of 11 bits a pass over their range, its passes bounded by the range's bits); the search entries (run format 11, 26 offsets a part): a part's section read once by `ready` into `base.srch` (the plugin's `Sread` reads the rest); the delta's `delta.dft` (`Search_hook`'s shapes), kept by `search_after` at each change of a searchable property (the plugin's analysis and `Postings.update`, through `Search_hook`) and made again by `search_reset` when a declaration changes |
| `Query` | `plan`, `rows`, `count`, `fold` (a level's source chosen by exact counts, but for a one-valued property of a bound thing, which offers at most one candidate and is taken before any pattern offering one or more without a lookup: a level where it is always taken reads that one value); checks left to the next level when its variable is theirs; a leaf (a one-valued field in no other pattern) placed after the filters that follow its thing (`order`), its value read once, at its thing's level, by the check that the thing has one (`kept`); slices (a pattern whose other side is known) intersected by `leapfrog` (galloping seeks, `gallop`) when the source is one of 2 or more and the others are at most 8 times it; a level's source that is a slice `choose` counted for the binding is read straight from its run's rows (`Store.iter_slice_things`, `iter_slice_values`), not looked up again; a variable that `Less` bounds by the bindings before it reads its bounds from arrays made once a question, and only for a question with such bounds (`dyn_y`, `dyn_g`, `dyn_s`), no closure at each binding; a level of `parallel_min` candidates or more (exact counts) split across up to `domains` domains wherever it comes in the order, and the first level of two candidates or more past the levels of one, when the planner expects `probe_more` (4) times `parallel_min` candidates of work or more, probed: its candidates run on the asking domain until their work, measured (`probe_min` at least), says the rest takes that much (`fold ?any_order`: a merge that does not depend on the bindings' order, one accumulator a domain; otherwise one a slice, merged in slice order); the budget the sum of every domain's candidates; settings `parallel_min` (20,000), `probe_more` (4), `probe_min` (1,024), `domains`; counters `work` (candidates enumerated, held to the Generic Join bound by the tests), `splits` and `probed_splits` (the levels split, and those a probe split); a question's `stop` (`Timeout`, `Cancelled`, `check` every `every` = 1,024 candidates, `now_ms`, the monotonic clock) |
| `Top` | `Sort`, `Limit` and `After` over rows of index words (`give`: the heap path and the index path, whose `lead` is a pair (`Within`: the question fixes p1, Sort's first key is p2; `pairs`, false for the tests; counter `paired`), a property by value or the things that hold one; `sort_rows`, rows held already); `sort_cut` (a buffer sorted and cut back to its first k and their copies); `sort_radix` (a whole sort of `radix_min` rows or more, 4,096, whose first keys are inline words: each row's key their words one after the other, each from its column's least, or its greatest when descending, in as many bits as the column's range needs, up to 62 bits; a least-significant-digit radix sort of 11 bits a pass, every pass's counts made in one read of the keys, a pass skipped when every key has the same digit there; the runs of equal keys sorted again by the comparisons when the key did not hold the whole order), counter `radix_sorts`; `sort_flat` and `compare_flat` (rows laid flat in one int array, `w` words a row: the leading keys that are inline words and missing in no row, one key in the bits their ranges need, each column's range read in a pass of its own, up to the last radix pass the first key needs with the row's number in the low bits, sorted as ints by `Store.sort_ints`; each run of equal keys by the comparisons when the key did not hold the whole order; below `flat_min` rows, 64, by the comparisons alone) |
| `Ask` | the questions with operators (`compile`, `fold`): `fold ~shared` when the step keeps no binding it is given, each domain's bindings then written into one buffer of its own (an accumulator `with_buffer`) rather than an array a binding, and with Optionals each value's row written into that buffer too, one after the other (`expand_shared`: no list of a thing's values, no copy a row; `expand`, for a step that keeps its bindings, copies them), the Nots checked with no closure a binding (`kept`): `Answer`'s folds and `Cepheus.ask`'s, whose rows a domain gathers in chunks of up to 256 (a block of the minor heap each) and lists once at the end from the last row back, a row of up to 4 columns made as an array literal |
| `Pool` | the domains of the process: `cap` (OCAMLRUNPARAM's d, 128), `margin` (16), `live`, `spawn` (counted), `try_spawn` (none past the budget); the questions' helpers (`help`, `limit`: the cores less one, `keep`: 1 s, parked in poll on a pipe), counters `alive`, `spawned`. No systhreads: the Cesia client's engine links it |
| `Writers` | the writers' domains (`run`, `writers`: the cores; a database's writer and syncer threads in the one with the fewest), `background` (a domain, or past the budget a thread of the asking domain: merges, changes of the rules), counter `writer_domains` |
| `Resolve` | `resolve` (the one function that checks and resolves a group, for the writer and for forks; a cascade's or a clear's facts of the linking things of one thing and one link, read in the view before any of them goes, retracted together by `Store.set_sorted`: `Facts`; the group's changes and their words gathered in two arrays that grow, `Out`, where two lists were reversed into arrays at the end), `replay` (a journal's group onto a view); `resolve_large` (the faster path of a large group: `Some` the same result, or `None` to go the ordinary way), `encode_large` (the group as `Group.encode` codes it, in a buffer: the writer's encoding domain codes it, then begins its frame and writes it by pieces of 1 MiB beside the merge), `replay_large`, setting `large_min` (20,000) |
| `Bulk` | a large group's facts in Bigarrays (thing int, property uint16, value int; by property value int and thing int, its derived flag the sign bit), in the group's order and by (property, value, thing), with their order by (thing, property, value) (`sorted`, or the permutation `order`); `in_order`, `by_thing` (a stable radix sort of the indexes), `make` (a counting sort by property in chunks, a stable radix sort of 11-bit digits by value; the group's texts are no longer sorted: the runs' dictionaries keep a hash table); `parallel k f` (f 0 .. f (k-1) taken in turn by `domains` domains, 4: one a core); settings `domains`, `chunk` (65,536 operations; tests make it small) |
| `Snapshot` | `merge ?busy ?bulk ?sync disk dir id view ~take ~level pos` (the one way to write a run; `~sync:false`: not forced at the end, for a large group's run, which its commit forces beside the frame), `force` (a run's file forced, once), `install` (forces a run not yet forced, then names it), `abandon`, `clean`, `load` (the chain), `check_and_build` (a run that fits in the cache read and checked by up to 4 domains), `name lo hi`; the column order written in the pass by thing (`columns`, `col_add`, `columns_end`: one rank table for the properties held by the same things); setting `sync_every` (8 MiB); counter `open_max` (pages open at once in a merge); `schema_of` (the schema of a view of runs, read from their property facts: `load`, and a local reader's runs); `file_page disk path k`, `file_pages disk path` (the file page that holds page k of a run's layout, the pages the file holds: for the tests of damage); the pairs written by the pass by thing (each thing's values of the paired properties the new run holds, against those below it, `Store.runs_one`: `prows`, `prow`), sorted (`prow_sorted`: a counting sort by w1 when its range is within a few times the rows, else a radix sort of 11 bits moving the rows; then each group by w2, stable) and written (`pairs_out`, `ptables`, `proom`); `format9` (for the tests: merges write format 9, as the version before did) |
| `El_ast` | the EL reasoner's input: OWL 2's class expressions and axioms over ints (`cls`, `axiom`, `item` with its `src`, `make`: the signature from the axioms); `top_property`, `bottom_property`; `text` (an expression's key) |
| `El_index` | `build`: every class expression interned once with its polarity (kinds `k_named` .. `k_atom`; a conjunction binary; Filler(r, x) for an existential's filler with ranges; Edge(r, b) for an assertion), the told axioms by left side (`told`, compressed rows), `conj_by`, `some_by`, `self_neg`; the properties (`sups`, the bit matrix `le`, `comp`: r1 ∘ r2 ⊑ s through super-properties, an entry s * 2 + 1 for a chain, s * 2 for a transitivity alone; `first`, `second`, `reflexive`, `ran`); SameIndividual's classes merged into one {a}; `lookup` (an expression's concept, none made); `report` |
| `El_sat` | `saturate ?threads ?caps ?seeds ix` (ELK's rules over contexts on several domains: atomic todo lists, an active flag a context, a shared stack, a pending count; links with a bit, made by a transitivity only; a conclusion a context holds already not sent, its sets read without a lock), `Stopped` past the caps; `unsat`, `subsumers`, `mem`, `inconsistent`; `iset` (sets of ints by open addressing) |
| `El_tax` | `build` (equivalence classes, strict subsumers, direct parents by marking), `iter_closure`, `iter_unsat`, `types` |
| `El_abox` | `saturate base input`: the contexts of a region of individuals over a saturation read and never written (`Full` when a region cannot decide); `types` |
| `El_just` | `module_of` (the reachability-based module), `entails`, `minimal items goal` (deletion by halves: the srcs of a minimal set) |
| `El_view` | the reasoner over a view: `vocab`, `enabled`, `is_output`, `read ?abox` (the ontology and its data as `El_ast`, each axiom's facts), `make_base` and `cached` (the ontology's saturation kept by identity or by its axioms), `region`, `realise`, `after` (a group's outputs: everything, a region, or nothing), `justification`, `caps`, `threads`; `impl` and `install` (the reasoner given to the core, at the plugin's load or at the start of a program that links `cepheus_dl`). These seven modules are the library `cepheus_dl` (`dl/`), built as the plugin `cepheus_dl.cmxs` |
| `El_hook` | the reasoner's place in the core: its names, `enabled` and `is_output` (no plugin needed to know the reasoner is on), `impl` (what the plugin gives: `tbox_change`, `after`, `justification`), `get` (the plugin `cepheus_dl` loaded at the first call through `Plugin.ensure`; refusals said as `Refused`), `load_seconds`; `Reason.el` and `Reason.why` call it |
| `Plugin` | the one way a plugin comes to a program: `carried` (the plugins the program carries, by name: set by the library `cepheus_plugins`, `plugins/carried.c`, which holds their bytes and makes each a sealed memfd), `ensure` (a plugin loaded once a process under a mutex, a refusal kept: `Not_carried`, `Other_build`, `Failed`), `load` (through the runtime's primitives of Dynlink, `caml_natdynlink_open`, `_register`, `_run`, `_getmap`, as Cesia loads its own: the magic number of OCaml 5.5, every imported interface's and implementation's CRC against the program's, units loaded once, then registered and initialised in their order) |
| `Pages` | `size` (16,384), `capacity`, `set_capacity`, `drop`; counters `misses` (pages read from the disk) and `hits` (reads of a page in memory that the policy counted), `room_pages`, `resident_pages` (cepheus status); trace mode `tracing`, `trace`, `traced` (the cache study) |

`Top.sort_radix` on the invoices of tutorial 14, sorted by `Sort: [Desc(t), d]` (the figure is drawn from the engine's own sort, checked against the comparisons' order):

![Top, a row's key: 1,100 minus its total in 17 bits, then its date from January 5 in milliseconds in 34 bits, 51 bits in one int, cut into 5 digits of 11 bits, digit 0 on the right sorted first. Left, the 11 invoices of 2028 as read, each with its 5 digits; right, the same invoices sorted, 1,100 first, then 1,000, 900, 700, 600, the four of 500 in the order of their dates, then 400 and 300.](images/sort-radix.svg)

## Full-text search (`Analyze`, `Postings`, `Sread`, `Sbuild`, `Search`; the plugin `cepheus_search`)

A text property made searchable (`Cepheus.search`, the fact `p cepheus/search "en"`) is indexed by five modules, all
of them in the plugin `cepheus_search` (`search/`, below):

| module | what it does |
|---|---|
| `Analyze` (plugin) | a text's words and the term each one is indexed by, in five steps: the word boundaries of UAX #29 (Unicode 16.0, on the raw UTF-8, byte offsets kept; a segment is a word when it holds a letter or a digit); folding by toNFKC_Casefold, then NFC, so that canonically equivalent texts give the same words ("Straße" is "strasse", a soft hyphen vanishes); French elision (l' d' qu' ...); the Snowball stop list and stemmer of the language (Porter 1980; Porter2 for English, Snowball's French); the diacritics stripped ("élève" meets "eleve"). Homoglyphs are left as they are: Cyrillic "а" is not Latin "a". The tables are generated from the Unicode Character Database by `tools/unicode/gen.py`; `test/analyze_test.ml` checks every line of WordBreakTest.txt, NormalizationTest.txt and the Snowball vocabularies (their stems as Snowball's own C gives them). `term`, `word`, `iter`, `snippet`'s marks |
| `Postings` (plugin) | a thing's **document** (its values of p, 100 positions apart) and its **entries**: for each term, tf, dl and the positions; the norm `""` with dl; each word as written (folded, not stemmed) under a key of its own, for prefixes and misspelt words. The delta's entries of each property (`dprop`): for each thing changed since the last merge, its document in the runs and in the view, and for each term the things whose two differ, in persistent maps (a view is a value): their shapes are the core's (`Search_hook`: a view holds them), the code that makes them the plugin's (`update`) |
| `Sread` (plugin) | the view's entries read: a part's search section (`sr_find`, `sr_segments`, `sr_term`: a term's record, a binary search of the segment's term blocks, then a scan of one block; `part_list`), and the view's: `search_ready v p lang` (every run holds p's entries in its language and version), `search_count` (df, or N and the dl summed for the norm), `search_list` (a term's things with tf, dl and positions), `search_words` (the words with a prefix), `search_word_lists` (the words for a fuzzy walk) |
| `Sbuild` (plugin) | the search sections of a run a merge writes, before the run is laid out (their rooms are their sizes): a copy, term after term and thing after thing, of the runs' and the delta's entries, the newest place deciding as for the facts (a term one run alone holds copied as its bytes are); a large group's new documents, and every document when a bottom merge takes a run without p's entries, analysed and inverted in memory on up to 4 domains (one lookup a word occurrence, each domain's terms sorted by itself, the lists joined on the domains: the single-pass in-memory inversion of Zobel and Moffat, "Inverted files for text search engines", 2006), 4 MiB of text a segment; a term of 65,536 entries or more in the merge's sources streamed, its sources read by cursors and its lists coded a block of 128 at a time, so that its memory is its coded bytes; a full collection when the heap has grown 256 MiB since the last (`tidy`: the domains that analyse end before the collector has done their share of their garbage) |
| `Search` (plugin) | the query (words, phrases, `OR`, `-`, `*`, `~`), its terms analysed as the field's values; a term's things from the view (`Sread.search_list`: the delta's list, then each run's additions and retractions, merged by thing, the newest place deciding); a phrase by the positions; a prefix as a stretch of the words' keys, a misspelt word by a Levenshtein automaton walking them (`Fuzzy`: the bit-parallel automaton of Wu and Manber 1992 on the band of Schulz and Mihov 2002, made deterministic as it is walked, transpositions counted as one edit as Lucene's); BM25F; the snippet |

**The plugin.** The analyzer with its Unicode tables and stemmers, `Sbuild`, `Search` and `Fuzzy` are the library
`cepheus_search` (`search/`), a plugin of its own, with `Postings` and `Sread`: the core holds only what keeps the
index in a view (the delta's entries in `Store`, their shapes in `Search_hook`; a run's search section found by `ready`;
`Lang`: the languages' names and codes) and two places the plugin fills as it starts, `Search_hook` (a field's
document and the delta's entries it changes, below `Store`) and `Fulltext` (a merge's sections, a Match, a
snippet). It is loaded by the first thing that needs it: a group that writes a searchable property (its analysis), a
merge of one, a Match, a snippet; once a process, whatever domain asks (`Plugin.ensure`). The `cepheus` command
carries it in its read-only data (`plugins/`: the file, stripped and linked so that only the symbols OCaml's loader
asks for are exported, is written into a sealed memfd at its first use and checked against the program's interfaces
and implementations before any of its code runs). So a program that never searches maps none of it, and its frame
descriptors, 4,280, are not among those every start relocates and hashes into the runtime's table (which
doubles past 65,536: 0.7 ms more at every start). A program without it (neither carried nor linked) refuses what
needs it with `Invalid`: a group of a database with a searchable property (Resolve, before anything is applied), a
Match (Ask), a snapshot and an open whose journal needs it (Engine); its client sends its Matches to the server
(`Client.local_for`) and stops following a database at the first group that writes a searchable property
(`Follower.Unsearchable`).

**Cesia's engine and the plugin.** Cesia fingerprints the whole engine (`native/cepheus-TAG.cmxs`, BLAKE2 of each byte
as it reads it) and maps it at the first call of every program that uses Cepheus; the plugin, 0.9 MB, would be paid at
that call by every program, searching or not. So on Linux the engine holds none of it: it is 5.10 MB against the
version before's 5.32 (search's share of the core, 0.15 MB, and less the copies that `-inline 200` made of the server
library's client side, 0.37 MB: `server/dune`), and a program's first call takes 21.0 ms against 22.7 (21 runs each
alternated, THP off, Cesia cf50cea2). A release publishes the plugin beside each engine, built with it
(`cepheus_search-TAG.cmxs`, listed in `cepheus_search-engines.txt`), and `cesia pkg` brings it with the engine and
locks it (`plugins` of `[native]`, Cesia 1.3): without it, a program sends its Matches to the server, and reads a
database with a searchable property through it. The engine carries the plugin's digest
(BLAKE2b-256, `search_link.ml`, written by the build), and the plugin is the file beside it,
`native/cepheus_search-TAG.cmxs`, the command's own. At the first search (`Plugin.beside`) the engine reads that file
once (a regular file, 64 MB at most, opened before it is looked at), compares its digest, and writes the bytes it
checked into a sealed memfd, which the loader maps: the file beside is never mapped, so a change to it after its check
changes nothing, and a file another build or another hand wrote is refused before anything runs. Cesia loads the
engine with its own loader, `RTLD_LOCAL`, so the engine first makes itself global (`dladdr`, then `dlopen` with
`RTLD_NOLOAD | RTLD_GLOBAL`: it finds the engine already there by its name, or loads nothing) and reads its own units'
CRCs from its header, which no map of the runtime holds, to check the plugin's against them. The engine exports the
symbols the plugin binds to and no other (`engine.map`: about 47, from the plugin's own undefined symbols;
`-Bsymbolic` binds the engine's own references inside it), and its build fails if it lacks one of them. Elsewhere than
Linux, the engine links the plugin in.

**The command's start.** Every unit's initialisation runs at each start, and each sits at the end of its unit's code;
the kernel maps a program's code by 64 KB around each page that runs (fault-around), so these scattered few KB made
about 60 such windows resident, 3.8 MB. The code is compiled with `-function-sections` and the command linked with
`bin/order.ld` (GNU ld's `--section-ordering-file`, 2.43 and later; elsewhere the default order): the initialisations
side by side, first. The bytes of the carried plugins sit first in the read-only data, each on 64 KB boundaries, so
that no read of the data a start needs brings them in.

**The scores.** For a thing x and a query's term t, over the fields f of the Match with their weights $w_f$
(Robertson, Zaragoza and Taylor 2004, BM25F; Robertson and Zaragoza 2009, eq. 3.15 and section 3.5):

$\mathit{tfw} = \sum_f w_f \mathit{tf}_f / (1 - b + b \mathit{dl}_f / \mathit{avgdl}_f)$ and
$\text{score}(x) = \sum_t \log(1 + (N - \mathit{df}_t + 0.5) / (\mathit{df}_t + 0.5)) \cdot \mathit{tfw} (k_1 + 1) / (\mathit{tfw} + k_1)$,

the logarithm natural, tfw the fields' counts of t, each weighted and normalised by its length, with $k_1 = 1.2$, $b = 0.75$ (Lucene's and Tantivy's defaults), N the documents of the fields,
$\mathit{df}_t$ those that hold t and $\mathit{avgdl}_f$ the field's mean length. A phrase counts its occurrences as its tf and sums its words' idf; a
prefix or a misspelt word scores its best expansion, times $1 - d / (L + 1)$ for an expansion at d edits of a word of
L letters. Every count is a sum of the counts of the view's runs and its delta (a run's dictionary holds each term's
entries and their sum), so N, df and the mean dl are exact at every view: the same view, the same scores, whatever
merges made its runs (Lucene, Tantivy and Elasticsearch count a deleted document until a merge drops it). A score
is a `Money` of 6 digits, whose words keep its order: Top sorts it as any value.

**A question with a Match.** `Ask` computes the Match once a view (every matching thing with its score, a sorted
array), binds x to its things as an `In` (the join takes it as x's source when it is the smallest, else checks each
candidate by a binary search), and the score as a variable derived from x, as a `Trunc`'s. A question sorted by the
score, best first, with a `Limit` and no other order walks the things in their scores' order (a heap made in $O(n)$,
each next thing in $O(\log n)$) and asks the rest of the question on them, a window at a time: a page reads its page's
things. The question's time is looked at after each term's list and every 256 documents a scan analyses.

The six notes of tutorial 16, merged into a run, the lists of the two terms of "late payment" read back from it, and
the scores the question gives:

![The six notes of tutorial 16, each with its id; two of them, #65538 and #65541, hold both "late" and "payment" and are marked. Below, the run's search entries for invoice/notes: the norm, N 6 with each document's length 9 8 12 4 7 7, summed 47; the list of "late", df 3, each entry with its thing, tf, dl and positions (#65536 tf 1 dl 9 positions 1; #65538 tf 2 dl 12 positions 0 8; #65541 tf 1 dl 7 positions 7); the list of "payment", df 2 (#65538 tf 1 dl 12 positions 1; #65541 tf 1 dl 7 positions 0). Beside them, the Match's scores: #65541 1.801, #65538 1.675.](images/search-layout.svg)

## The server's modules (`server/`, library `cepheus_server`)

| module | what it is |
|---|---|
| `Toml` | the part of TOML 1.0 that `cluster.toml` and `tokens.toml` use; an error names its line |
| `Config` | `cluster.toml` read and checked (`load`), its paths (`socket_path`, `tokens_path`, `database_dir`) |
| `Tokens` | `tokens.toml`: tokens (`generate`, `check`, `save`), rights (`right`, `can_read`, `can_write`) |
| `Origin` | the token, session, serial and floor a group carries in its `why` (`wrap`, `parse`, `why`) |
| `Wire` | the protocol: frames, requests and replies, their codings, the error codes |
| `Sessions` | the session table of a database (`start`, `finish`, `replay`), its checkpoint (`save`, `load`) |
| `Core` | the server without sockets: a connection's frames in (`input`), replies out, rights, writes to `submit`; a question's answer (`answer`), the same at the server and in a local reader |
| `Answer` | a question's answer as index words (`answer`, `stream`), the same at the server and in a local reader (a row with Optionals pushed cell by cell, a word or 0 and the mask after them, no row array); a Group's groups in a `table` of open addressing over the key words (linear probing, at most half full), their Count, Sum, Min and Max in one flat array, a table a domain merged at the end (`merge_tables`), the groups then in their keys' order (`sorted`); `Each` with `Limit: k`, a group's buffer of its first rows (`firsts`): a binding compared with the group's k-th row before it is made a row, and for k up to `small_each` (32) the buffer kept in the order, a row put at its place and those past the k-th but its copies dropped at once (for a larger k, cut back at 2k rows as `Top`'s heap); `Each` over a declared pair (`pair_plan`: `Each`'s column a variable c, `Sort`'s first key a variable d, patterns `[i p1 c]` and `[i p2 d]` with p2 within p1, the pair held by every run; a range on d, and on c when p1's words keep the values' order, read off the pair's words), `pair_rows`: each group's first k things in the order and those tied with the k-th read off the pair (one run: `Store.pr_cursor`, a block's directory entry read once for the rows of a group), each with its w1 and w2, in the order of the things (a bit a thing in a bitmap of their span when it is at most `dense`, 32, times their number, each one's place the bits set before it; a radix sort otherwise); `pair_question`: what the fold still reads, `Asked` (the question without `[i p1 c]`, or `[i p2 d]`, when c, or d, is in no other pattern: its variables numbered again, the step taking c's and d's words from the thing's w1 and w2, the thing found as the slice's next one or by a binary search), `Direct` (no pattern left: each thing a row), `Whole` (a question with `Not`, `Or`, `Optional` or `Trunc`, or a variable in no pattern, which the fold refuses as the join does); the question's rows laid flat (`flat`: one array a domain, a row's words one after another, no row nor group made while the join runs, merged by `flat_append`), sorted once by `Top.sort_flat`, then in that order each group's first k rows and their copies kept (a row's group from its c word, `index_of`: a table when the groups' values are dense, a binary search otherwise); a group short of k rows (a filter dropped some) takes more things, twice as many each round; with no window the answer is read from the flat rows, and no `Each` without a window makes a table of its rows' groups (`finish`); `use_pairs` and `pair_drop` false for the tests, counters `pair_each`, `pair_rounds`, `pair_asked`, `pair_direct`; the tickets that charge an answer's cells (`max_cells`, `pool_cells`) |
| `Agg` | the aggregates of protocol 9: exact sums (`Exact`: limbs of 30 bits), bags (`Bag`), selection (`select`: Hoare's FIND with Musser's bound), a group's `state` for a watch (Live), and the columns of Answer's tables (`col`: an int's exact sums in four ints a group, a group's state only once they would spill or for a float; every group's bag in one table of open addressing, or a table a group once they hold more than `own_min` (64) different values each on average, the domains' tables read together at the end, `by_group`) |
| `Window` | the windows of protocol 10 (`Wire.Over`): their checks (`check`), their types (`typ`), and `compute`, each window over rows given in `Sort`'s order: each group's rows listed by a counting sort of their groups, then one pass a window and a group (a running `Count`; `Sum` and `Avg` from exact sums, `Agg.add_value`, a sliding frame's leaving row taken out; `Min` and `Max` kept as they go, or over the last n rows by a monotone queue of the frame's candidates; `Rank` by the ties of the first keys; `Prev` by the place `back` rows before; one group's rows in their order, no counting sort); a page's `start` (the rows before it counted already, their sums, best values and places) from Answer's one fold of the rows before the cursor |
| `Live` | live questions, the same at the server and in a local reader: a hub of templates (`create`, `frame`, `durable`, `rebase`, `reset`, `stop`), a watch (`subscribe ?extra ?order`, `unsubscribe`); with `?order` (Sort and Limit) a window of its rows kept by the frames' rows and refilled by one page `Find` After its last row |
| `Net` | the process: listeners, I/O domains, a thread a connection, the limits of connections, follow streams (`follow_stream`), start, stop (`serve`) |
| `Follow` | a database's follow stream at the server: the visibility page (`page_path`, `open_page`), the writer's hooks (`hooks`: `before` a frame's write, `after` it is published), the readers' queues (`register`, `take`), the catch-up from the journal (`catch_up`), the view of remote reads (`view`) |
| `Follower` | a local reader's copy of a database: its runs from the files passed (`create`, `runs`), the frames applied (`frame`), the state visible under the page's number (`view`, `try_view`) |
| `Fdpass` | descriptors passed over a Unix socket (`send`, `recv`: SCM_RIGHTS) and a page mapped read-only and shared (`map_page`, `word`); its C is `server/fdpass_stubs.c` |
| `Client` | a client in OCaml (tests, benchmarks, `cepheus status`): `connect`, `open_db` (local reads over the Unix socket: `?local`), `get`, `find`, `write` with its session, `declare`, `watch ?order` and `next_push`, `status` |
| `Timings` | the times of the questions and writes at the server, a database each: `question`, `write` (a time recorded into the calling domain's slices of 10 s, no lock; true when it is past `[log] slow_ms`), `lines` (cepheus status: counts and sums since the start, p50, p99, maximum over 60 s); the slow log (`say`, at most 10 lines a second; `shape` of a question, `write_shape` and `write_text`, constants written `?`) |
| `Space` | what the data takes on the disk, for cepheus status: `statvfs` (its C is `server/space_stubs.c`), a database's journal and runs bytes, its merges |
| `Prometheus` | cepheus status in Prometheus's text exposition format 0.0.4 (`of_status`): families in base units, labels `database` and `peer`, summaries of the times |
| `Tls` | TLS 1.3 by OpenSSL on memory buffers (`server_ctx`, `client_ctx`, `handshake`, `read`, `write`, `make_cert`); its C, a core of plain C and its OCaml wrappers, is `server/tls_stubs.c` |
