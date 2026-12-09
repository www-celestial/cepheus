# File formats

Every file of a database, byte by byte, as `src/journal.ml`, `src/group.ml`, `src/value.ml`, `src/codec.ml` and
`src/snapshot.ml` write it.

All integers little-endian. CRC is CRC-32C (Castagnoli), as an unsigned 32-bit number: the iSCSI checksum of RFC 3720
(section 12.1), polynomial 0x1EDC6F41 (0x11EDC6F41 with its $x^{32}$ term, as the RFC writes it), computed bit-reflected
(0x82F63B78), starting from 0xFFFFFFFF and complemented at the end; the CRC of the 9 bytes `123456789` is 0xE3069283,
and RFC 3720's examples (appendix B.4) give the values it prints, read as little-endian numbers (`test/unit.ml` checks
them). The processor's own instruction computes it (`src/crc32c_stubs.c`); the format does not depend on how.

## `DIR/cepheus`

`"cepheus database\n"` (17 bytes) | id (16 bytes) | CRC of the 33 bytes before (4 bytes): format 1, a **narrow**
database (its thing numbers up to $2^{31} - 1$). Format 2, a **wide** one (up to $2^{46} - 1$, its runs of format 12):
`"cepheus database 2\n"` (19 bytes) | id (16 bytes) | flags u64 (bit 0: wide) | CRC of the 43 bytes before (4 bytes).
Written with a temporary file (`DIR/cepheus.tmp`), fsync, rename, fsync of the directory: once at the database's
making, and once more at its switch to format 2, before the first frame or run that needs it (the group that makes a
number past $2^{31} - 1$, or `cepheus widen DIR`). The two states are F1's (Rae et al., "Online, Asynchronous Schema
Change in F1", VLDB 2013): a binary from before the wide numbers reads format 1 and refuses format 2 at its first read
(`DIR/cepheus is not a Cepheus database file`), before it touches any other file; this one refuses a format above 2,
saying it is newer.

## `DIR/lock`

An empty file, created at the first open. An open takes an exclusive `lockf` lock on it (`F_TLOCK`: it fails at once
rather than wait) and keeps it until `close`, or until the process dies and the kernel releases it.

## `DIR/closed`

Empty. Left by a clean close (every frame and name durable, no fsync failed) and removed by the next open, which then
skips the fsyncs a recovery after a crash needs (G5). Its creation is not forced, nor its removal but in a database
that has `shared`, where the open forces the directory before it writes anything (a marker a power loss brought back
would let an open without the server's buffer go on).

## `DIR/shared`

Empty. Made by the first open of the database by a server, whose commit buffer forces the journal from then on
([the server](server.md#many-databases-one-fsync-the-commit-buffer)), and kept while a server opens it; removed by an
open in a program's own process (`Cepheus.open_`) after a clean close. Its creation and its removal are forced (the
directory's fsync). An open in a program's own process refuses a database that has `shared` and no `closed` (`Busy`):
its newest confirmed frames may be in the server's `DATA/server.wal.1` or `.2` alone.

## `DIR/erasures`

The erasures recorded and not yet compacted ([erasing](api.md#erasing-the-right-to-be-forgotten)): present only while
there are some.

```text
"cepheus erasures\n" | count int | each: group int | thing int | kind string | CRC-32C of the bytes before u32
```

Written whole once an erase group is durable (and by an open that replays one, before a run holds its group): beside
(`DIR/erasures.tmp`), forced, renamed over, the directory forced. The compaction removes it once its erasures are done;
a crash before leaves it, and the next open compacts again. A file that does not check is damage (the open refuses).

## Journal segment `DIR/journal/<first group, 20 digits>.seg`

```text
header, 40 bytes:  0 magic "CPHJ" (0x4A485043) u32 | 4 format u32 (2) | 8 database id, 16 bytes
                   | 24 first group u64 | 32 zero u32 | 36 CRC of bytes 0..36 u32
frames, one after the other:
  header, 28 bytes: 0 magic "CPHF" (0x46485043) u32 | 4 body length u32 | 8 first group u64 | 16 group count u32
                    | 20 body CRC u32 | 24 CRC of bytes 0..24 u32
  body: the groups, each encoded as below
  trailer, 16 bytes: 0 body length u32 | 4 body CRC u32 | 8 header CRC u32 | 12 magic "CPHT" (0x54485043) u32
```

A frame's body is at most 256 MiB (268,435,456 bytes, `Journal.max_body`): the writer refuses a group whose encoding
would pass it (`Invalid`), and recovery takes a longer length field for a header that does not check. Recovery reads a
segment through a window of 4 MiB (`Journal.window`): a frame that fits is checked and decoded where it lies, a longer
one is checked by its CRC piece by piece (`Crc32c.extend`) and read whole only when its groups must be replayed.

A frame is written in one `pwrite` and forced, except a large group's, which is alone in its frame and written by
pieces as it is encoded, beside its merge: the body first (forced every 32 MiB on the way), then the header, then the
trailer, then the fsync. The bytes on the disk are the same either way; the order matters for a crash: before the
header, the pieces do not make a frame and recovery cuts them as a torn tail; after it, the frame checks, and a missing
trailer is rebuilt from its header. A trailer is never written before its header (behind a header that does not
check, a trailer that checks would read as damage).

A segment is created with its header, forced, and its directory forced, before any frame goes in. A new segment
starts when the next frame would take the current one past 64 MiB (67,108,864 bytes); it is made before the old one
is closed, so that a failure leaves the journal on the old segment. An erasure's compaction starts one too, with
nothing in flight, so that every segment before it is sealed.

**An erasure's compaction** is the one time a segment is written again (beside the old one, `NAME.seg.tmp`, forced,
renamed over it, the directory forced, as the conversion of format 1 below): each sealed segment that holds a change
of an erased fact (a change of thing x, of a property of kind k, in a group up to the erasure's, of a fact not in the
state now) is written with the same header and the same frames, each frame's groups coded again without those
changes. Every group stays, with its number, time, `by`, `why` and new things; a group that lost changes holds the
**trace** first (kind 6 on thing 0, kind `""`), which erases nothing. A segment with no such change is not written,
so a compaction done again (after a crash) writes nothing more. The runs resume in the newest segment, after the
rotation, whose offsets never move.

## A group

Varints are LEB128 (7 bits a byte, low first); "int" is a zigzag varint (0, -1, 1, -2... → 0, 1, 2, 3...).

A group is coded in **columns** (journal format 2): its header, the texts it uses (each once), then its changes as
columns of numbers, one column for the kinds, one for the things, one for the column of each change's value, then
each value column. The changes keep their order: replay applies them one after the other, and a group may hold two
changes of one fact (a fact added, then retracted, in the same write), or a property's facts retracted before the
property itself.

```text
number varint | time int (ms) | by int | why string | first new thing varint | count of new things varint
| count of changes n varint
| if n > 0:
    texts:   count varint | each text: string        (the group's texts, each once, in order of first use)
    columns: count varint | each: property varint | tag byte
    kinds:   n ints (a column, below): the kind of each change
    things:  n ints: the thing of each change
    cols:    n ints: the column of each change's value, a place in the list above
    then each column's values, in the order of its changes:
      tag 1 (Float): 8 bytes each (the IEEE bits)
      any other tag: an int column of its values: Int, Date, Money, Link: the number; Bool (tag 2): 0 or 1;
                     Text (tag 4): the text's place in the group's texts
kind   = 0 an asserted fact retracted | 1 a fact asserted | 2 a fact derived by a rule | 3 a derived fact without a
         proof any more | 4 a derived fact now asserted too | 5 an asserted fact retracted that a rule still derives
         | 6 an erasure's marker (not a fact): thing x, property 11 (cepheus/erase), the kind's name as a Text; first
         in its group, replayed first (x's asserted facts of the kind removed)
tag    = Value.encode's byte: 0 Int | 1 Float | 2 Bool | 4 Text | 5 Date | 6 Money | 7 Link (one column a
         property and tag: a property's values are all of its type, so one column a property in practice)
string = length varint | bytes (UTF-8 by convention; Cepheus does not look inside)
```

**An int column** of m numbers is coded in blocks of 128 (the last one shorter). Each block is a byte (bits 0-6 the
bit width w, at most 63; bit 7 the mode), then:

- mode 0, a **frame of reference**: the block's least value $b$ (an int), then each value minus $b$ in $w$ bits;
- mode 1, **deltas**: the first value (an int), the least difference $d$ between a value and the one before it (an
  int), then for each later value its difference from the one before minus $d$, in $w$ bits.

The coder takes the mode that makes the block shorter. Fields of $w$ bits follow one another, little-endian: field $i$
holds bits $i \cdot w$ .. $i \cdot w + w - 1$ of the block's bit stream, bit $k$ of the stream being bit $k \bmod 8$ of byte $\lfloor k / 8 \rfloor$; the
block ends at its last whole byte. Differences are taken modulo $2^{63}$, as the engine's 63-bit integers wrap, so any
values come back exactly (a block that holds both the least and the greatest int takes 63 bits a value).

A large group's frame is coded by the same function from the group's arrays, so its bytes are those `Group.encode`
writes for the same group; so is the frame of a change of the rules whose derived facts are in a run of their own,
those facts read from the run's columns ([rules](rules.md#changes-of-the-rules-in-the-background)). At 10 M facts
the load's first group (9.4 M changes) takes 21.6 MB in format 2, against 94.1 MB in format 1 ([benchmarks](benchmarks.md)).

A **change of the schema** ([changing your data](changes.md)) is groups as any, with no new format: its state is
facts of the property things, `cepheus/was` (property 13, a text, many: the former names) and `cepheus/migration`
(property 14, a text, one): `fill P S HOLDER UNTIL CURSOR` on the new property of a change of type while it fills
(the old property P, the stamp S, the lease's holder and end in milliseconds, the last thing converted, -1 once the
walk is done), `migrated Q` on an old property retired by it (Q the new one), `dropped` on a dropped one; a suffix
` left` once the sweep left facts that a link with `refuse` keeps. A retired property's name is `N~P` (P its id),
its old name N in `cepheus/was`; the property of a fill is `N~new`, its stamp `N~stamp`. A version before them reads
such a journal up to the first group that uses property 13 or 14, and stops there ("damaged: group N uses property
14, which does not exist"), as with `cepheus/search` below: nothing is lost, and this version opens it again (checked
with main's binary, 4576475, on a copy of a database renamed, retyped and dropped by `cepheus migrate`).

**Format 1** coded the changes one after the other (`kind byte | thing varint | property varint | value`, the value
as a tag byte then its varint or string). A journal of format 1 is **converted once at open**, before anything reads
it: each such segment is rewritten in format 2, its frames as they were (the same first group and count each, their
bodies coded again), written beside the old one (`NAME.seg.tmp`), forced, renamed over it, and the directory forced.
A crash during the conversion leaves each segment whole in one format or the other; the next open converts the rest
and removes a leftover `.seg.tmp`. To find them, the open reads the 40-byte header of each segment, and nothing more
of a segment of format 2. A frame of format 1 that does not check is cut if it is the newest segment's torn
tail (nothing that checks is written after it) and refused as damage otherwise, as recovery decides. The runs of a
database of format 1 are of formats 5 and 6, which open sets aside (below), so the offsets they name in the old
segments are never used.

## Run `DIR/snapshots/<lo, 20 digits>-<hi, 20 digits>.run`

A run holds the changes of groups lo+1 .. hi on top of the state at group lo (lo = 0: a bottom run, the whole state
at hi). The database's state on disk is a chain of runs from 0, each resting on the end of the one below it, plus the
journal after the newest one. Format 11 holds each fact three times: by thing, by property and value, and by property
and thing (the **column order**: each property's rows apart, in thing order), and, for each text property, its
distinct texts in the order of their bytes (the **text order**: `Prefix`), and, for each declared pair of properties
(`cepheus/within`, [`Cepheus.within`](api.md#an-index-of-two-properties-within)), the things of each value of the one
in the order of their values of the other (the **pairs**), and, for each searchable text property (`cepheus/search`,
[`Cepheus.search`](api.md#search-an-index-of-words)), the things whose values hold each word (the **search
entries**). It codes every section with a **frame
of reference** (Goldstein et al. 1998,
Zukowski et al. 2006): a block of values is stored as a base and, for each value, its difference from the base in as
many bits as the block's largest difference needs (the bit packing of the journal's columns, above); any value is
read in $O(1)$ without decoding its neighbours.

```text
header, 4096 bytes:  0 magic "CPHS" (0x53485043) u32 | 4 format u32 (11; 12 in a wide database) | 8 database id, 16 bytes
  | then u64 fields from 24: hi | lo | level | next thing | journal segment | journal offset | journal group at that
    offset | first text id s0
  | part a: rows n | thing range ne | things k | properties np | texts ns | text bytes | hash bits | its 26 section
    offsets (below, the last one the part's end)
  | part t: rows n | thing range ne | things k | properties np | its 26 section offsets
  | layout length | file pages P
  | 608 CRC of the page table u32 | 612 CRC of bytes 0..612 u32 | zeros to 4096
pages: P pages of 16 KiB at 4096 + 16384 f
page table, at 4096 + 16384 P: for each page k of the layout (ceil(layout length / 16384) of them), 8 bytes: the file
  page f that holds it (u32; 0xFFFFFFFF: none, the page reads as zeros) | the page's CRC-32C (u32)
```

**The layout and the file.** A merge knows its counts only once it is done, so it lays a run out by upper bounds of
each section (from the rows, things and texts of its sources): the layout is an address space where each section has
its room. Only the pages of the layout that hold bytes go to the file, packed in the order the merge finished them;
the page table says where each is. So a run takes on the disk the bytes it holds (the 10 M-fact bottom run: 54.4 MB
in the file for a layout of 1,118 MB), and no file system support for sparse files is needed. A page of the layout that
no file page holds reads as zeros; no read of a run ever reaches one but past a section's last field.

**The sections of a part**, in this order, each at a multiple of 8 bytes:

```text
erank   (ceil(ne/32) + 1) u64     the rank table of things
tdir    (thing blocks + 1) u64    the byte offset of each thing block from tdata; the last, the end of the last block
tdata                             the thing blocks
poff    (np + 1) u64              the first row (by property) of each property; the last, n
pblk    (np + 1) u64              the first row block of each property
pdist   np u64                    the distinct values of each property
pidx    np x 32 bytes             each property's value index: vlo i64 | first rank word u64 (-1: no index)
                                  | rank words u64 | first offset block u64
vdir    (row blocks + 1) x 16     each row block: its byte offset from vdata u64 | its first value i64
vdata                             the row blocks
vrank   u64 words                 the value indexes' rank tables
vmh     16 bytes a block          the value indexes' row offsets (a monotone sequence, below): block headers
vmb                               their bits
smh     16 bytes a block          the texts' byte offsets (a monotone sequence): headers
smb                               their bits
sblob   text bytes + 8            the texts, one after the other
shash   4 x 2^hash bits           the texts' hash table (u32: a text's index from s0, plus 1; 0: empty)
cp      np x 64 bytes             each property's column: tlo | rank | words | q0 | dir | data | mh | mb (u64 each)
crank   u64 words                 the columns' rank tables
cdir    16 bytes a block          the columns' block directories
cdata                             the columns' values
cmh     16 bytes a block          the columns' row offsets (a monotone sequence): headers
cmb                               their bits
tord    (np + 1) u64, then u32s   the text order: each property's first entry (the last, the count of all), then the
                                  distinct texts of each text property's rows in the part, as text ids, in the order
                                  of their bytes (part t: only the np + 1 zeros)
pairs   8 + 96 q bytes, tables    the pairs (format 10): their count q, an entry each, then each one's tables (below)
search  16 + 64 q bytes, ...      the search entries (format 11): their count q, an entry each, each one's segments,
                                  then the segments' term blocks (below)
```

**The text order** (format 9). The merge gathers each text property's distinct text ids as it writes that property's
rows (in value order, so each id once), reads each text once, sorts them by their bytes (UTF-8: the order of their
code points), and writes the ids. The texts that start with a prefix are one stretch of it, found by two binary
searches, each step a text read through the cache; a view's texts with a prefix are the union of every run's stretch
and of the delta's texts of the property (at most a merge's threshold of them, looked at one by one): a superset of
the texts its facts hold, which the join then checks. Four bytes a distinct text a run.

**The pairs** (format 10). For each pair the schema declares when the merge writes the run (`p2 cepheus/within p1`:
p1 and p2 one-valued properties of one kind, p2 an int, a date, money, a link or a bool, whose words keep the order of
its values), the rows (w1, w2, e) of the things e whose pair the run changes: in part a, as they are at the run's end
(w1 e's value of p1, w2 its value of p2), when e holds both there and they differ from below the run; in part t, as they
are below the run, when e held both there and they differ at its end. So a run adds only pairs absent below it and
retracts only pairs present below it, as its facts; a bottom run holds in part a the pair of every thing that has both,
and nothing in part t. The rows are sorted by (w1, w2, e): the things of each value of p1 in the order of their values
of p2, ties by thing (Graefe, "Modern B-Tree Techniques", 2011: a key of two columns).

```text
pairs (at the part's 24th offset, to the 25th):
  0 q u64                      the pairs the part holds, by p2
  8 q entries of 12 u64:       p1 | p2 | rows n | groups g | w1 headers | w1 bits | first rows' headers | first rows'
                               bits | dir | data | 0 | 0  (each table's byte in the run; g = 0 when n = 0)
  each pair's tables, in that order, each at a multiple of 8:
    w1           the groups' values of p1, strictly increasing: a monotone sequence (below) of g entries
    first rows   a monotone sequence of g + 1 entries, from 0 to n: group j's rows are first(j) .. first(j + 1) - 1
    dir          24 bytes a block of 128 rows (the last one shorter): its least w2 i64 | its least thing i64 | the byte
                 of its bits from data lsl 16 lor ww lsl 8 lor we (u64)
    data         each block: its rows' w2 - least w2 in ww bits each, to a whole byte, then their e - least thing in
                 we bits each, to a whole byte (fields of w bits as the columns', w at most 63)
```

The section has the room of a bound of each pair's rows (the facts of p1 and p2 the merge takes, a row a thing at
most), each table the room of that bound; only the bytes it holds go to the file. A view reads a pair only when the
schema declares it and every one of its runs holds it in part a (a run of format 9, or one written while the pair was
not declared, holds none: the plain join answers the questions, with the same rows). A row (w1, w2, e) of a run is the
view's when no newer run holds it in part t and the delta has no change of e's p1 or p2; the delta's own are the
view's (`Store.pair_from`). The rows of one w1 are found by a binary search of the groups' values ($O(\log g)$ fields,
then two offsets), those from a value of w2 by one of the group's rows; "the 3 latest invoices of each client" reads 3
rows a client. 245,000 invoices take 1.9 MB (7.8 bytes a row: dates of 38 bits, things of 18).

**The search entries** (format 11). For each text property the schema declares searchable when the merge writes the
run (`p cepheus/search "fr"`: [`Cepheus.search`](api.md#search-an-index-of-words)), each thing's values of p are its
**document**, which the analyzer cuts into terms (stems, folded: [internals](internals.md#full-text-search-analyze-postings-sread-sbuild-search-the-plugin-cepheus_search)).
The run holds the document's **entries**: for each term t of it, (t, thing) with the term's count in the document
tf, the document's length dl and the term's positions; for the norm, the term "", ("", thing) with dl; for each
word as it is written, folded but not stemmed (its prefix and fuzzy searches look for it), (word key, thing) with
nothing more. As the facts and the pairs: part a holds the entries of the things whose document the run changes, as
they are at its end, when they differ from below the run; part t those entries as they are below the run, when they
differ at its end. So a run adds only entries absent below it and retracts only entries present below it, and every
count a score needs (the things that hold a term, the documents, the sum of their lengths) is a sum of the runs'
counts and the delta's, exact at every view, whatever the runs' layout.

```text
search (at the part's 25th offset, to its end; empty when no property is searchable):
  0 q u64                      the properties it indexes, by id
  8 H u64                      the byte of its body from the section's start
  16 q entries of 8 u64:       p | its analyzer's code (fr 1, en 2, simple 3) | the analyzer's version | segments m |
                               the byte of its first segment's entry from the section's start | 0 | 0 | 0
  then each segment's entry, 8 u64: terms T | term blocks B | the byte of their directory from the body | its least
                               thing | its greatest thing | 0 | 0 | 0
  H the body: each segment's term blocks, then their directory (B u64: each block's byte from the body)
term block (up to 64 terms in the order of their bytes):
  count c (varint) | the records' bytes (varint) | c records: the term, coded from the one before it (the bytes it
  shares with it, the rest's length, the rest: varint, varint, bytes; the block's first shares none) | its entries n |
  a sum (dl for the norm "", tf otherwise) | its list's bytes (varints) | then the c lists, one after the other
a word's key:  0x01 | the word | 0x00 | k, the bytes the term shares with the word's start (u8) | the term's rest
a list of n entries:
  n <= 4   n, then each entry: its thing's difference from the one before (the first whole) | tf | dl | its
           positions, each its difference from the one before (varints; a word's: its thing alone)
  n > 4    n, then the things, tf, dl as columns (blocks of 128, a frame of reference or deltas, as the journal's
           columns), P the positions (varint), and every entry's positions as differences in one column
           (a word's list: its things alone; the norm's: tf 0 and no position)
```

The segments of a part hold increasing, disjoint ranges of things, so a term's entries in a part are its lists in the
segments' order. A merge that takes runs which all hold p's entries copies them, term after term, the newest place of
an entry deciding its state, as for the facts: a term only one run holds is copied as its bytes are, the others
decoded, merged and coded again (a term of 65,536 entries or more in its sources streamed, a block of 128 at a time:
its memory is its coded bytes); a large group's new documents are analysed by the merge on up to 4 domains (when the
merge takes nothing else, 4 MiB of text at a time, a segment each). A bottom merge that takes a run without p's
entries (written before p was declared searchable, or of format 10) analyses every document of p again, 4 MiB of text
at a time, a segment each. A view reads p's entries only when every one of its
runs holds them in its language and version; until then a `Match` on p analyses its facts (the same rows and scores,
slower). The section's room is its exact size: it is made before the run is laid out, in a spool (memory, a file
beside the run past 16 MiB).

Part a holds the facts the run adds, part t the facts of the runs below it that it retracts (empty in a bottom run);
a run adds only facts absent below it and retracts only facts present below it, so every count of a view is a sum of
the runs' counts. Part t has no texts (ns 0). A run holds the texts s0 .. s0+ns-1: those interned between the run
below it and itself. A value word is the value itself for int, date, money, link and bool (0/1), a text id for text,
and the text id of its 8 IEEE bytes for a float.

**By thing.** `erank` is a rank table (Jacobson 1989): word $j$ holds, in its low 32 bits, which of the things $32j$ ..
$32j + 31$ the part holds, and in its high 32 bits how many things it holds below $32j$; the last word holds $k$. The slot of
thing $e$ is its rank. The slots are grouped in **thing blocks** of 128 (slot $s$ is in block $\lfloor s / 128 \rfloor$). In a block, a
property that every slot has at most once is a **field** of each slot's record when that takes no more bits than a
column of its own (an invoice's client, date, status and total: a lookup reads one field of the invoice's record);
any other property is a **column** of the block (its slots' offsets and its values: a client's follows, or the
properties of the few clients among a block of invoices).

```text
thing block (at tdata + tdir[s / 128]; a block that fits in a page never crosses one: the merge starts it on the next
page otherwise):
  0 B u16 (its slots) | 2 m u16 (its entries) | 4 hv u8 (1: a record's first bit says its slot has values in a
  column) | 5 zero bytes to 8 | 8 R u32 (the bits of a record) | 12 zero u32
  | 16: m entries of 16 bytes, by property: p u16 | wv u8 (bits a value, the flag included) | mode u8 (bit 7: each
        value's lowest bit is its derived flag; bit 6: a field of the records, bit 5: with a bit "present" before it;
        otherwise bits 0-5: bits of a residual, 0 when every slot has c values) | c u32 (a field: its bit in a record;
        a column: the least count) | base i64 (the least value)
  | m u32: each column's data, its byte from the block's start (0 for a field)
  | at 16 + 20 m, rounded up to 8: B records of R bits: [the "has values in a column" bit] then each field
  | each column's data: B + 1 residuals of wr bits (when wr > 0), then its values, by slot, sorted within a slot
```

A field is its value's difference from the entry's base, after a bit "present" when some slot lacks the property.
A column's slot $k$ has the values $c k + \mathit{res}_k$ .. $c (k+1) + \mathit{res}_{k+1} - 1$ of the column (no residuals when every slot
has $c$ values). A value flagged as derived (a rule's, not asserted: [rules](rules.md)) keeps its flag in the lowest
bit of its value bits; an entry with no derived value spends no bit on it. Values of a slot for one property are
contiguous and sorted, so a membership test is a binary search on fields of fixed width. A thing with thousands of
values makes a block larger than a page: its header (a few hundred bytes) is copied once a lookup and the rest read
from the pages field by field, so a lookup stays $O(\log n)$.

**By property.** `poff[p]..poff[p+1]` are the rows of property p (value word, thing), sorted by value then thing;
`pdist[p]` counts its distinct values. Each property's rows are cut in **row blocks** of 128 (property p's first is
block `pblk[p]`); a block never crosses a page:

```text
row block (at vdata + vdir[j].offset; its first value vdir[j].first):
  0 wv u8 (bits a value, the flag included) | 1 fl u8 (1: each value's lowest bit is its derived flag)
  | 2 wt u8 (bits a thing) | 3 gaps u8 | 4 the least thing u32 (format 12: 4 zeros, 8 the least thing u64)
  | 8 (format 12: 16): the values, each its difference from the block's first value in wv bits (sorted, so the block's first is its
    least), rounded up to a byte | then the things, wt bits each:
      gaps 0: each its difference from the least thing;
      gaps 1: a row whose value is the row before's: its thing minus the thing before minus 1; the other rows: their
              thing minus the least (the writer takes this coding when it takes fewer bits: long runs of one value)
```

A property has a **value index** when its rank table takes at most 2 bytes a row (or 4 KiB): links, texts, dates,
small ints. `pidx[p]` gives vlo, the least value the merge could meet for $p$, and its rank words in `vrank`: word $j$
tells which of the values $\mathit{vlo} + 32j$ .. $\mathit{vlo} + 32j + 31$ $p$ takes (low 32 bits) and how many it takes below them (high
32 bits); the last word holds pdist. Offset $q$ of $p$'s offsets (a monotone sequence starting at block `pidx[p]` first
offset block) is the first row, from `poff[p]`, of $p$'s $q$-th distinct value, and offset pdist the rows of $p$. So the
rows of $(p, w)$ are found with one rank word and two offsets, $O(1)$, whatever the rows; without an index, by a binary
search of the row blocks' first values, then one inside a block.

**By column (the column order).** Each property's rows (thing, value) apart from the others', in thing order, the
values of one thing sorted: vertical partitioning (Abadi, Marcus, Madden, Hollenbach, VLDB 2007), a column of the
property alone. Every lookup of a thing's property in a part (its values, their count, a membership test) reads here;
the thing blocks serve "every fact of a thing" (one block, all its properties) and the merges. Entry `cp[p]`:

```text
tlo    the thing of bit 0 of p's first rank word (a multiple of 32)
rank   the byte (in the run) of p's first rank word; -1: p has no rows in the part (the other fields unused)
words  its rank words: word j holds which of the things tlo + 32j .. tlo + 32j + 31 hold p (low 32 bits) and how
       many things of p come before them (high 32 bits); the last word holds the things of p (its bits 0)
q0     the first thing of p (by rank, from 0) that has several values; the things of p when none has
dir    the byte of p's block directory: block j (rows 128j .. 128j + 127): u64 (its byte from data) lsl 16 | mode
       lsl 8 | wv, then its base i64; mode bit 0: each value's lowest bit is its derived flag; bit 1: the values are
       coded from their thing (value - thing); wv the bits a value, its flag included
data   the byte of p's values, bit-packed block after block
mh mb  p's row offsets, a monotone sequence (below) of things - q0 + 1 entries, from 0 to rows - q0; unused when q0
       is the things of p
```

The $q$-th thing of $p$ has the row $q$ alone while $q < q_0$; from $q_0$ on, its rows are
$q_0 + m(q - q_0)$ .. $q_0 + m(q - q_0 + 1) - 1$. So a property whose things all have one value (an invoice's client, total, status, date) has no offsets at all:
its row is its thing's rank. Row $r$ of $p$ is field $r \bmod 128$ of block $\lfloor r / 128 \rfloor$: its value is the block's base plus the
field (plus the thing, in a block coded from the thing: an invoice's client is its own id minus 1 to 20, 5 bits
instead of 8). Properties held by the same things share one rank table (`rank` the same byte): the 10 M-fact run has
two, the clients' and the invoices'. The column order takes 13.9 MB of that run (values 11.4, rank tables 1.2,
directories 1.25, offsets 0.01): a lookup of an invoice's client reads one rank word, one directory entry and one
field.

**A monotone sequence** (offsets that never decrease) is stored in blocks of 128: a header of 16 bytes a block (its
first value i64, then a u64 holding the width $w$ in its low byte and the byte offset of the block's bits above it),
and the block's bits apart; entry $q$ is the header of block $\lfloor q / 128 \rfloor$ plus field $q \bmod 128$ of $w$ bits.

**The dictionary.** `soff` (a monotone sequence of ns + 1 offsets) gives the bytes of text s0+i: `sblob[soff i ..
soff (i+1))`. `shash` is an open-addressing hash table with linear probing (Knuth, TAOCP vol. 3, 6.4) of $2^b$ slots
($b$ the least with $2^b \ge 2\, \mathit{ns}$: at most half full): a text's slot is the low $b$ bits of its hash, the next one when it
is taken. The hash of a text $s$ of $n$ bytes, in 63-bit arithmetic (OCaml's ints: modulo $2^{63}$), with $K =$
0x2545F4914F6CDD1D (the multiplier of xorshift64*, Vigna 2016):

```text
h := n * K
for each group g of 7 bytes of s (little-endian; the last group padded with zeros): h := (h xor g) * K
h := h xor (h lsr 32); h := h * K; h := h xor (h lsr 29)
```

A text is found by probing from its slot until the slot is empty (not there) or holds a text equal to it: about 1.5
probes for a text that is there (Knuth 6.4, at half load). Nothing reads the texts in byte order: format 6's sorted
list of ids (`ssort`) is gone.

**Writing.** A merge is the one way to write a run (`Snapshot.merge`): the delta, the newest runs of the view, and a
large group's sorted facts, merged in the order of each section and streamed into `<lo>-<hi>.run.tmp`. The pairs are
noted as the pass by thing writes each thing's facts of p1 and p2 (the values below the run read in the runs it rests
on, for a run that is not a bottom one), held in memory (24 bytes a row, and as much again for their sort), sorted by
a radix sort by w1, then each group's rows by w2, and written after the text order. The columns
are written by the pass by thing (its rows arrive in thing order for each property); the presence of each property's
things is kept as one bit a thing until the pass ends, then written as rank tables, one for the properties held by the
same things; a page of the
layout goes out (its CRC computed, written as the next file page, admitted to the cache, but for a large group's run,
read later from the file) as soon as all its bytes are written. Then the page table, the header, an fsync (while
clients write, the file is also forced every 8 MiB on the way, so that no journal fsync waits behind hundreds of MB
of a merge's dirty pages), and, once the run's group is durable in the journal, the rename to its name and an fsync of
the directory; only then are the runs it replaced removed, and every other run outside the chain (G12). No run is
kept aside as a fallback: the journal holds every group, so a run found damaged at an open is set aside and its groups
replayed from the journal. A `.tmp` file found at open is a merge a crash interrupted: it is removed. The derived
facts of a large change of the rules ([rules](rules.md#changes-of-the-rules-in-the-background)) are written
the same way, alone, into `<lo>-<hi>.run.change.tmp`, at level 0 and not forced: that run is provisional, its state no
group's, so it is never renamed; its file goes once a merge that took it is installed (or when the change ends without
its install, or at close), and at open as any `.tmp` file. An open refuses a named run whose level is 0. The journal
holds the change's frame with every derived fact, so nothing on the disk depends on that file.

**Opening.** Open takes, among the chains the names allow, the one that reaches the newest group with the fewest
runs, and checks each run: its header, its page table (by its CRC, and that it maps each file page at most once),
the order of its sections, its rank tables, the thing blocks' directory (in order, within its room), the property
offsets, the row blocks (as many as each property's rows need, in order), the value indexes (within their room), the
text offsets, each column (its entry within its sections, its rank table's counts, its offsets from 0 to its rows
each larger than the one before, its blocks in order and within their room, its rows those of the property by value),
and the pairs (their count and entries within the section, each pair two property ids and by p2, its counts, its
tables in order within the section, its groups' values strictly increasing, its first rows from 0 to its rows, its
blocks' bits in order within its data);
a run that does not check is set aside and the choice made again without it. A run that fits in the cache is read and
checked whole at open; a larger one has the pages its checks read (its tables) read and checked first, when the
cache has room for them all. Either way the pages are read in the file's order, the file pages that follow one another
in one read (up to 1 MiB), by up to 4 domains from 64 pages (each its own descriptor; the CRC is most of a warm open,
the disk's latency most of a cold one). Replay starts at the
journal position of the newest run's header, whose group may come before the run's own: a background merge starts
from a view that runs ahead of the disk, and its position is the end of the last durable frame. The groups up to the
run's are read and skipped. A journal that ends before the newest run's group is damage (the run's group was durable
before its file got its name).

A page is the unit of the cache: it is read from the file whole (16,384 bytes at 4096 + 16384 f, f from the page
table), checked against its CRC, and only then served. A field of 2, 4 or 8 bytes in a table is aligned to its size,
so none crosses a page; a bit-packed field may, and is then read from both pages.

**Format 10** (format 11 without the search entries: 25 section offsets a part, the header's CRCs at 592 and 596) is
read as it is, at open, with nothing replayed: its parts hold no search entry, so a `Match` on a view that holds such a
run analyses the facts, and the next bottom merge (`Cepheus.snapshot`) writes the entries. A version that reads format
10 sets a run of format 11 aside (it says "an earlier format (11)") and replays the journal, whose format did not
change; a database whose journal holds a fact of `cepheus/search` (property 10) stops at the group of the declaration
("damaged: group N uses property 10, which does not exist") after it has replayed the groups before it, the runs of
format 11 dropped; nothing is lost: the version that knows `search` opens the database again, the same facts and
answers. Checked with main's binary (0b44b84) and this one on copies of a database of 700 groups (a run of format 11
and groups after it in the journal): with a searchable property, main's open stops at the declaration's group as
above, and this version then opens the copy with the same 2,000 facts (the same digest of every fact); without one,
main opens it (the run set aside, the journal replayed) with the same facts, and this version again after it.

**Format 9** (format 10 without the pairs: 24 section offsets a part, the header's CRCs at 576 and 580) is read as it
is, at open, with nothing replayed: its parts hold no pair, so a view that holds such a run reads no pair, and the
next merge that rewrites it writes format 10 (`Cepheus.snapshot` rewrites every run). A version that reads format 9
sets a run of format 10 aside (it says "an earlier format (10)") and replays the journal, whose format did not change;
a database whose journal holds a fact of `cepheus/within` (property 9) does not open there: that version knows no
property 9, as one before `cepheus/to` knew no property 7. It stops at the group of the declaration ("damaged: group
N uses property 9, which does not exist") after it has replayed the groups before it and merged them into runs of
format 9, the run of format 10 dropped; nothing is lost, since the journal holds every group: the version that knows
`within` opens the database again, the same facts and answers, and reads the pair again once a merge has rewritten
those runs. Checked with main's binary (ec4bb86) and this one on copies of a database of 1 million facts: the facts and
the answers of `Each` with `Limit: 3` and `Limit: 1` and of a client's two pages the same at every step, both ways.

**Format 8** (format 9 without the text order) and **format 7** (format 8 without the column order) are set aside
at open in the same way: their groups replayed from the journal (a 10 M-fact database from format 7: 5.2 s, once),
the first merge writing format 10. A version that reads format 8 sets a run of format 9 aside the same way (it says
"an earlier format (9)") and replays the journal, whose format did not change.

**Formats 5 and 6** (every fact twice in fixed words: by thing a u16 property and an i64 value, by property an i64
value and a u32 thing, a dense u64 offset a thing slot; format 6 the flag of a derived fact in bit 63 of the value
words; 24.6 bytes a fact at 10 M facts) are set aside at open, as formats 1 to 4 were: the runs are caches of the
journal, which holds every group, so their groups are replayed (a 10 M-fact database replays in about the time of its
load) and the first merge writes the current format.

**Format 12: a wide database.** A wide database's things are far apart (numbers past $2^{31}$, made over years and
most of them deleted since, or a database switched by `cepheus widen`): a rank table of format 11, a word every 32
numbers from 0, would be as long as the numbers are large. Format 12 is format 11 with three changes, and is written
only by a wide database (its meta file of format 2), so a narrow database's runs stay readable by every binary:

- every rank table (the part's `erank`, and each column's) keeps only its **chunks** of 512 numbers that hold a thing,
  as Roaring bitmaps keep only their containers that hold a value (Chambi, Lemire, Kaser and Godin, "Better bitmap
  performance with Roaring bitmaps", 2016): its count of chunks $c$ u64 | their keys (number `lsr` 9, increasing) $c$
  u64 | their words, 16 a chunk ($16c$ u64, format 11's words: the presence bits of 32 numbers, the things before them
  in the table `lsl` 32) | the count of its things `lsl` 32. A chunk is found by its key at once when the keys follow
  one another (a dense part), else by a binary search; a number in no chunk is held by none, and the things below it
  are those before the next chunk. A column's entry holds 0 where format 11 holds its first thing, and its count of
  chunks where format 11 holds its words; `erank`'s room is $8 (2 + 17 \min(k + 1, ne / 512 + 1))$ bytes;
- a row block's header is 16 bytes: its least thing a u64 at 8;
- a merge steps from a thing that a source holds to the next one (`Store.base_next`), not over every number.

The run is the in-memory format: 64-bit little-endian machines only. The journal is the portable format. Format 4 (one
snapshot `<group>.snap` holding the whole base, with a dense table of offsets by thing) and the earlier ones are set
aside at open (they are caches): the journal is replayed, and the first merge removes them. Format 1 also kept the link
facts by target (`roff`, `rp`, `re`); format 2 had one CRC per MiB and was mapped whole; format 3 had no journal group
in its header.

## The vault `DIR/vault/`

The keys' file, the packs, their indexes, a record and a node, byte by byte: [the vault](vault.md#formats).

## The server's files

**A group's origin** (in its `why`, for groups written through the server; [server](server.md#writes-applied-once-sessions-g14)):

```text
why = "\000cph1\000" (6 bytes) | session varint | serial varint | floor varint | token name (varint length, bytes)
    | the program's why (the rest)
```

A `why` that does not start with the 6 bytes is the program's alone. The server refuses a program's `why` that starts
with them.

**`DATA/NAME/sessions`**, the session table's checkpoint (written beside, forced, renamed, the directory forced):

```text
magic "cepheus sessions\n" (17 bytes) | format varint (1) | group varint (every receipt up to it is here)
| count varint | each session: id varint | token name (length, bytes) | floor varint | highest applied serial varint
                 | time of its last write (zigzag, ms) | count varint | each receipt: serial, group, first new thing (varints)
| CRC-32C u32 LE of everything before
```

A checkpoint whose CRC does not match is ignored: the journal is read from its start instead.

**`DATA/cepheus.lock`**: the server's pid in decimal and a newline, under an exclusive `lockf` lock while it runs.
**`DATA/cepheus.server`**: the server's id (`cph-s-` and 16 hex digits) and a newline.

**`DATA/server.wal.1` and `DATA/server.wal.2`**, the commit buffer's two files, which alternate (`src/wal.ml`;
[the server](server.md#many-databases-one-fsync-the-commit-buffer)):

```text
file   = header, 40 bytes: 0 magic "CPHW" (0x57485043) u32 | 4 format u32 (1) | 8 generation u64 | 16 zero, 20 bytes
                           | 36 CRC of the 36 bytes before
       | rounds, from offset 40
round  = header, 28 bytes: 0 magic "CPHR" (0x52485043) u32 | 4 body length u32 | 8 round number u64 (0, 1, 2... in
                           its file) | 16 entries u32 | 20 body CRC u32 | 24 CRC of the 24 bytes before
       | body: entries, each: database id (16 bytes, as in DIR/cepheus) | length u32 | one frame of that database's
                           journal, whole (header, groups, trailer: the bytes its segment holds)
       | trailer, 16 bytes: body length u32 | body CRC u32 | header CRC u32 | magic "CPHT" (0x54485043)
```

A file is begun with its header and its first round together: written beside as `server.wal.N.tmp`, forced, renamed
to its name, the directory forced, so that a crash leaves either the old file or the new one, whole. The next rounds
are appended to it, each forced. The newer file has the higher generation. Both files are removed at a server's start
(once each database's journal holds their frames, forced) and at a clean stop (once every journal is forced): a data
directory at rest has neither. At recovery, every round of the older file must check; in the newer file, the first
round that does not check is a torn tail (the round in flight at the crash, never confirmed) if no round written whole
follows it, and damage otherwise, as in a journal; a file whose header does not check is damage.

**`DATA/raft/`**, a Raft cluster's log and state (`server/raftlog.ml`; [the server](server.md#a-cluster-of-three-raft)),
the folder 0700, every file 0600:

```text
state    = magic "cepheus raft state\n" (19 bytes) | term u64 | vote (varint length, a peer's name; empty: none)
         | repair u64 (0, or the newest index a damaged log may have acknowledged) | CRC-32C u32 of everything before
log.<first index, 20 digits> = header, 52 bytes: 0 magic "CPHL" (0x4C485043) u32 | 4 format u32 (1)
                           | 8 first index u64 | 16 term of the entry before it u64 | 24 cluster id (22 bytes)
                           | 46 two zero bytes | 48 CRC of the 48 bytes before
         | rounds
round    = header, 36 bytes: 0 magic "CPHE" (0x45485043) u32 | 4 body length u32 | 8 first index u64 | 16 count u32
                           | 20 commit index u64 (the one known when its entries were given to the disk, never
                             past the round's last entry: entries no truncation can remove)
                           | 28 body CRC u32 | 32 CRC of the 32 bytes before
         | body: count entries, each: term u64 | length u32 | bytes
         | trailer, 16 bytes: body length u32 | body CRC u32 | header CRC u32 | magic "CPHT" (0x54485043)
entry    = empty: a leader's no-op
         | 0x01 | the database's id (16 bytes) | one frame of its journal, whole
         | 0x02 | the database's id | the frame's length u64 | this piece's offset in it u64 | the piece's bytes
                           (a frame past 1 MiB, in pieces of 1 MiB that follow each other among the database's
                           entries, of one term: applied whole at its last piece)
         | 0x03 | the database's id | varint count | key entries of its vault, 112 bytes each (a domain's key sealed
                           by the master key) | varint count | (varint length | a sealed record of the vault)...
         | 0x04 | the database's id | varint owner (a domain of its vault erased)
copy/index = magic "cepheus raft copy\n" (18 bytes) | index u64 | its term u64 | the peer it came from (varint
             length, a name) | CRC-32C u32 of everything before
```

`state` is written beside, forced, renamed over and the directory forced; one that does not check refuses the start.
A server that starts with no `state` is fresh (a new cluster's, or one whose data was lost): it writes none until a
majority's answers end its freshness ([the server](server.md#a-server-started-on-an-empty-data-directory)).
`copy.partial/` holds a copy of the databases being taken from a peer (removed at the next start, or by the next
try); `copy/` one whole and checked, its `index` written before the folder took its name (the commit point): at the
next start each `copy/NAME/` replaces `DATA/NAME/`, the log is made to start after the index (every `log.*` removed,
one empty segment written), then `copy/` is removed, so that a crash anywhere repeats what was not done.
A round is the entries of one fsync. At recovery, in the newest segment, the first round that does not check is a
torn tail (cut) if no round header that checks follows it and no trailer puts a whole round there; anything else is
damage: the segment and those after it are renamed `*.damaged` (kept), the rounds before the damage are written
again under the segment's name, and `state` records `repair` (the 2018 rule).

