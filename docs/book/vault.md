# The file vault

A database often has files beside its facts: a scanned invoice, a contract, a photo, a log. The **vault** keeps their
bytes inside Cepheus, so that they are stored, checked, secured and copied with the database rather than beside it.
A file is a thing of a **file kind** with five facts (its name, size, media type, owner and the root of its bytes);
its bytes are in the database's vault, cut into chunks that are stored once, compressed, and sealed with a key of
their owner. This page is the whole of it: how to use it, how it works and why, its formats byte by byte, what it
guarantees, its security, and what it costs beside reading the same files from the file system.

Terms are explained at their first use and in the [glossary](glossary.md).

## From Cesia

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/math
use std/result
use std/sys
use std/text
use std/value

Person = cepheus.Kind("person", {Name: cepheus.Text()})
Scans = cepheus.Files("scan")
db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Person, Scans], token = sys.Env("CEPHEUS_TOKEN")))
ada = result.Unwrap(cepheus.Insert(Person, {Name: "Ada Martin"}, db))
log = text.Join("", ["line $(math.Mod(k, 100)) of the log\n" for k in 0..19999])
f = result.Unwrap(cepheus.Put(Scans, "app.log", log, db, type = "text/plain", owner = ada))
meta = result.Unwrap(cepheus.Get(Scans, f, db))
io.Print(meta.Name, meta.Size, meta.Type, meta.Owner == ada, value.Len(meta.Content))
io.Print(result.Unwrap(cepheus.Read(Scans, f, db)) == log)
io.Print(cepheus.Read(Scans, f, db, from = 7, len = 10))
(* the same bytes again: their chunks are found stored, the root is the same *)
again = result.Unwrap(cepheus.Put(Scans, "copy.log", log, db, owner = ada))
io.Print(result.Unwrap(cepheus.Get(Scans, again, db)).Content == meta.Content)
io.Print(result.Unwrap(cepheus.List(Scans, db)))
(* its facts retracted; its bytes stay while the history cites them *)
result.Unwrap(cepheus.Delete(Scans, again, db))
(* Ada's key destroyed: every file she owned is unreadable, everywhere *)
result.Unwrap(cepheus.Erase(ada, db))
io.Print(cepheus.Read(Scans, f, db, len = 10))
```

```text
app.log 378000 text/plain true 64
true
Ok("of the log")
true
[{Id: 65537, Name: "app.log", Size: 378000, Type: "text/plain"}, {Id: 65538, Name: "copy.log", Size: 378000, Type: "application/octet-stream"}]
Err({Kind: "cepheus", Code: "erased", Message: "the files of domain 65536 were erased (its key is destroyed)"})
```

- `cepheus.Files(name)` is a kind like any other, with the fields `Name`, `Size`, `Type`, `Owner` and `Content` (the
  root of its bytes, 32 bytes in hexadecimal): give it to `Connect`, and ask questions on it as on any kind.
  `List(kind, db)` is the question
  `Find(4, (f, n, s, t) -> {Where: [[f, kind.Name, n], [f, kind.Size, s], [f, kind.Type, t]], Give: {Id: f, Name: n, Size: s, Type: t}}, db)`.
- `Put` returns once the bytes and the facts are on the server's disk: the server takes the bytes in pieces, holds a
  few MiB of them at most, and nothing of the file is visible until every byte it needs is forced to the disk; only
  then may a fact cite its root. Sent again after a broken connection, it is applied once (G14): its bytes are found
  stored, its group answered again.
- `Read` with `from` and `len` reads only the chunks under the range, each checked as it is read.
- **Rights are the kind's** ([G16](server.md#rights-g16)): a token that may add to `scan` may put a scan; one that
  may read `scan` may read its bytes; `Erase` needs a token that writes the whole database (it cannot be undone), and
  an owner: the database's own key, under the files of no owner, is never erased (`invalid`).
- `cold = true` stores a file read seldom smaller (Zstandard rather than LZ4), at a slower put.
- A fork holds no file: files are kept in a server's vault (`Put` on a fork is an Err of Code `invalid`).

Inside the server, the vault is the library `cepheus_vault` (module `Cepheus_vault.Vault`).

## How it works

![Top, a file of 1,500,000 bytes as a bar of 19 chunks of different sizes, cut by the vault's chunker; the 2 chunks under the range of a Read of 65,536 bytes from byte 1,000,000 are highlighted. Middle, the same file with 100 bytes inserted at byte 400,000: only the chunk at the insertion is new, in red, and the 18 others are found stored. Bottom, a chunk's way: named by a keyed BLAKE2b-256, compressed by LZ4, sealed by AEGIS-256, stored once as a record of a pack.](images/vault-chunks.svg)

### Chunks cut by their content

A file is cut into **chunks** by **FastCDC** (Xia, Zhou, Jiang, Feng, Hua, Hu, Liu, Zhang, "FastCDC: a Fast and Efficient
Content-Defined Chunking Approach for Data Deduplication", USENIX ATC 2016). A **Gear hash** rolls over the bytes,
h = 2h + G[byte] with G a fixed table of 256 random words: bit k of h depends on the last k + 1 bytes only, since each
doubling pushes the older bytes out at the top. A chunk ends after a byte where the bits of h under a mask (bits 44 to
61: a window of 45 to 62 bytes) are all zero: with a mask of k bits, a chance of 2^-k at each byte. Where a cut falls
depends on the bytes around it and nowhere else: a byte inserted at the start of a file moves the cuts near it only,
and every chunk after it is found again (fixed-size chunks would all shift: in the tests, 24 MB with 100 bytes
inserted at two places, over 97 % of the copy's bytes are found again with FastCDC, under 30 % with fixed 64 KiB
chunks).

**Normalized chunking** (the paper's section 3.3, level 2) keeps the sizes close to 64 KiB: no cut in a chunk's first
16 KiB; a mask of 18 bits up to 64 KiB (a cut is rare); 14 bits after it (soon); a cut at 256 KiB. The chance of a cut
between 16 and 64 KiB is 1 - (1 - 2^-18)^49152 ≈ 17 %, then a geometric tail of mean 2^14 = 16 KiB: a mean of about
0.17 × 40 + 0.83 × 80 ≈ 73 KiB (measured on random bytes: within 10 % of it, tested).

### Names, and each chunk stored once

A chunk's **name** is its **BLAKE2b-256** (Aumasson, Neves, Wilcox-O'Hearn, Winnerlein, "BLAKE2: simpler, smaller, fast
as MD5", ACNS 2013; RFC 7693) **keyed** by a key of its domain (libsodium's `crypto_generichash` with a key). A chunk
whose name the vault holds is not stored again: **deduplication**. 256 bits by the birthday bound: with n chunks,
P(two names alike) ≈ n² / 2^257; for 2^40 chunks (64 PiB) that is 2^-177; an adversary who makes files needs about
2^128 tries for a collision. A collision would let one chunk stand for another: so 256 bits, not 128.

The key matters for privacy. A plain hash of the bytes would let anyone who holds the vault's files test whether a
known file is there (hash it, look for the name), and two people's identical files would share a chunk: the known
weakness of deduplicated storage (Harnik, Pinkas, Shulman-Peleg, "Side Channels in Cloud Services: Deduplication in
Cloud Storage", IEEE Security & Privacy 2010; convergent encryption, Douceur et al., ICDCS 2002). Keyed by the owner's
domain, a name says nothing without the key, and chunks are deduplicated **inside a domain only**, never between two:
privacy before space (the design's choice 19).

A **domain** is the thing whose key seals a file: its owner (a person, a shared folder), or 0, the database's own.

### Compressed, warm or cold, never again

Each chunk is compressed when that saves at least 1/32 of it, else kept as it is:

- **warm** (the default): **LZ4** 1.10.0 (Collet), whose decoder runs at gigabytes a second;
- **cold** (`cold = true`): **Zstandard** 1.5.7 at level 9 (Collet, Kucherawy, RFC 8878), a third smaller on text,
  slower to write.

A chunk is compressed once, when it is stored; a read decodes it and never writes it again. Both libraries are the
official ones, fuzzed by OSS-Fuzz, vendored at those versions in `vendor/` and compiled with their symbols hidden
(the system's libcrypto links the system's libzstd, which keeps its own). The decision to use C for them, and the
measures behind it, are in the design (the OCaml LZ4 decoder written first ran at half liblz4's speed, and no Zstandard
decoder exists in OCaml). No entropy test chooses the codec: both codecs give up fast on bytes that do not compress
(LZ4 at over 3 GB/s on a PDF), so the test would cost more than it saves.

### Sealed: AEGIS-256 under the owner's key

Each domain has a random 32-byte key, kept in the vault's `keys` file sealed by the server's **master key** (32 bytes
in `vault.key`, beside `cluster.toml`, never in the data). From the domain's key, libsodium's `crypto_kdf` (BLAKE2b)
derives three subkeys: one names chunks, one names nodes, one seals.

A chunk is sealed by **AEGIS-256** (Wu and Preneel, "AEGIS: A Fast Authenticated Encryption Algorithm", SAC 2013;
draft-irtf-cfrg-aegis-aead), libsodium's `crypto_aead_aegis256`: an **authenticated encryption** whose 256-bit tag
checks every byte. Its 256-bit **nonce** (the number used once that an encryption needs) is the chunk's name: a
**synthetic nonce**, as SIV (Rogaway and Shrimpton, "A Provable-Security Treatment of the Key-Wrap Problem",
EUROCRYPT 2006): two encryptions under one key share a nonce only for the same bytes, which then give the same
sealed bytes. So a chunk is sealed into the same bytes wherever it is sealed, and a copy of a vault can be checked byte
for byte without its keys. The record's header (format, kind, codec, domain, raw length) and its name are
authenticated with it: a record moved, or a field changed, does not open.

Why AEGIS-256 rather than XChaCha20-Poly1305 (RFC 8439 with a 192-bit nonce), the usual choice: measured here with
libsodium 1.0.22 on 64 KiB, AEGIS-256 seals at 5.7 to 5.9 GB/s and opens at 5.8 GB/s, XChaCha20-Poly1305 at 1.1 GB/s
both ways (AES-256-GCM: 1.2 to 1.4 GB/s, and only a 96-bit nonce, too short to derive from a name). A 64 KiB chunk
opens in 11 µs rather than 58: a 4 KiB read of a file costs a fifth of what it would. AEGIS needs the processor's AES
instructions to be fast (every x86-64 since 2010 and every ARMv8 with its cryptography extension have them).

### Packs, and their indexes

Records are appended to **packs**, files of 64 MiB at most that are never changed once written (as the packs of Git
or restic): a file written in one go is laid out in one sequence, and read in one. A pack that is full is forced to
the disk, then its **index** is written beside it (each record's name, offset and length): an open reads the indexes,
not the packs. A pack without an index (the one being written when the process died) is read whole at the next open,
each record checked by its CRCs, forced (a process killed leaves records in the page cache that no fsync covered,
and a later file may find them stored and cite them), and indexed then; nothing is ever appended to it again, so no
byte that was written is ever written over. The table of names to places is in memory: about 100 bytes a record (a
TB of files at 73 KiB a chunk: 1.4 GB of memory; an index on disk is for later).

### A file is a tree of nodes

A file's chunks are listed by **nodes**: a node lists up to 1,024 children (a name and the bytes under it), a node of
level 0 lists chunks, a node of level k nodes of level k - 1. The **root** names the file: a file of 1 GB is about
14,000 chunks under 14 nodes under its root. A node is sealed and stored as a chunk is (and found again: two equal
files share their root). A range is read by walking from the root to the chunks under it, each node choosing its
children by a binary search of their ends: a 4 KiB read reads one chunk (two where it crosses a cut), whatever the
file's size. Nodes and chunks
once read are kept in memory, decoded (96 MiB, a third of it for nodes, by CLOCK: Corbató 1968): a chunk read again
is served without the disk, the tag or the codec, since it was checked when it was read. An erasure empties both, and
a hit is served only while its domain is not erased (a read that decoded a chunk just before an erasure may add it
after).

### Every read is checked

A chunk read from the disk is checked before any byte of it is given: its header's CRC-32C, the name it carries
(the one asked for: a record moved over another is refused), its tag (AEGIS-256 checks every byte, in constant time),
the codec's output length, and the CRC-32C of the raw bytes, kept inside the sealed bytes (a codec gone wrong is
refused too). A chunk that fails is an error `damaged`, never a byte served; storing the same file again rewrites a
damaged chunk (a chunk found stored is read again and checked before a new file cites it).

### Writing a file, and a crash

1. The writer cuts the bytes, names each chunk, and appends the chunks it does not find, then the nodes.
2. `finish` forces the pack (and, for a new pack, its directory), and only then returns the root. The fsync is
   shared by the puts that finish at once (**group commit**, as a database's log: Gray and Reuter, *Transaction
   Processing*, 1993, 9.4.7): it runs outside the lock that appends, one at a time; a put that finishes while
   another's fsync runs waits for it, and returns without one of its own when its records were appended before that
   fsync began. A failed fsync stops the vault (a later fsync may succeed without writing the pages the failed one
   dropped: Rebello et al., ATC 2020).
3. The server then writes the file's facts as any group (G1 to G3).

A crash before step 2 ends leaves chunks that no fact cites: they are harmless (and taken back by a later cleaning of
the vault, not built yet). A crash after it leaves a file whose bytes are all there, and maybe no facts yet. No fact
ever cites a chunk that is not on the disk ([G22](guarantees.md#g22-files-are-durable-before-their-facts)).

### Erasing an owner

`Erase(owner)` writes the keys' file again without the owner's key, and with a mark that the domain is erased (it is
never made again: a new file of that owner is refused). Every chunk of the owner's files is then sealed by a key that
exists nowhere: unreadable on this disk, in a replica, in a backup of the packs ("crypto-shredding"). What it does not
erase: the files' facts (their names, sizes, types) stay in the journal as any fact does, until the files are erased
as things: `cepheus.Erase(file, db, kind = Scans)` of each ([erasing](cesia.md#erasing-a-thing-the-right-to-be-forgotten));
a server destroys the key of every thing an `Erase` erases that owns files, so erasing the owner as a thing
(`cepheus.Erase(ada, db, kind = Person)`) destroys its key too. The old keys' file's blocks may
stay on a flash disk or a copy-on-write file system until they are reused. What destroys those for sure is a new master key (the keys sealed again under it, the old one
destroyed): not built yet.

Erasing a thing in a kind destroys the key that exists at that moment, and no other. A thing that owned no file then may
own one later (it keeps facts of another kind, or it is written again under its number): its key is made after the
erasure, and must survive it, though the server tells itself the erasure again, at its compaction and at each start
until then, so that a crash never leaves an old key. So each key carries its **date**: the number of the group the
database was at when the key was made. An erasure of group g destroys a key dated before g; one dated g or later was
made after it. The date is in the key's entry, sealed with it, and goes with it to a replica, a Raft follower or a
backup, which all decide the same. While an old key could not be destroyed (`vault.key` missing, a failed disk), its
owner takes no file.

A key made by version 0.1.0 has no date. The first start gives it one, the group the database is at: every erasure after
that finds it older. An erasure that was already waiting at that start may have come before the key or after it, and
nothing on the disk says which. A lost file cannot be given back, a key can still be destroyed: the key stays, and the
log names the thing (`the vault key of erased thing N is kept`). The same doubt exists on a Raft member whose log ends
with an erasure it has not applied, and on a replica behind its primary: the key they may name stays without a date, on
the disk, until the erasure is applied, so that a restart in between forgets nothing.

A start does not read the whole keys' file to know that no key lacks a date: a **mark** every 1,024 keys says that all
those before it have one, and the start reads the end of the file back to the last mark. An older version that writes
the file again leaves no mark, and what it appends comes after the last one: the next start sees both. If the disk is
full when the dates are to be written, they hold in memory, files are taken as before, and the dates are written once
there is room, without a restart.

### Copies: what a replica lacks, by Merkle trees

A replica needs the records it lacks, and only those. The vault's names are uniform 256-bit values: the first 16 bits
put each in one of 65,536 leaves of a **Merkle tree** (Merkle, "A Digital Signature Based on a Conventional Encryption
Function", CRYPTO 1987), a leaf's digest the BLAKE2b-256 of its names sorted, a node's the BLAKE2b-256 of its 16
children's (four levels under the root). Two copies compare their trees from the root down, only where the digests
differ, as the anti-entropy of Dynamo (DeCandia et al., SOSP 2007): for d records one copy lacks among n, at most 64
digests a difference and the names of at most d leaves cross, rather than n names. Records are copied as they are
(sealed: the copy checks them by their CRCs, and needs no key to store them); the domains' keys go sealed by the master
key, which the copies of one cluster share, and an erasure goes with them. Built and tested between two vaults of one
process.

### Copies: what a replica pulls, by a file's tree

Between servers the copy follows the facts. A replica ([the server](server.md#the-vaults-files-on-a-replica)), before
it applies a group that adds a file (a `KIND/Content` fact, the root of the file's tree), pulls what its vault lacks of
that tree from its primary: `Vault.copy_file` walks the tree from the root, asks the names it lacks in batches (at
most 4,096 at a time), and checks each record as the vault checks its own: its CRC, then opened under its domain's key
(asked once, sealed by the master key the two servers share) and its name recomputed from the bytes, so that a record
changed on the way, or another one sent under the name, is refused and nothing of it kept. The records are written
and forced before the group is applied: a fact never names a file the replica lacks (G22). A tree held already asks
nothing; one held in part asks only the rest, as a chunk shared with an earlier file is held once. An erased domain is
refused, and its erasure taken: the primary sends its erasures on the stream too. In a Raft cluster the records go
through the log instead ([the server](server.md#the-vaults-files-in-a-cluster)).

## Formats

```text
DIR/vault/                      0700
DIR/vault/lock                  held while the vault is open
DIR/vault/keys                  "CPHVKEYS" | u32 format (1) | u32 CRC-32C of the 12 bytes before, then entries of 112 bytes:
                                  u32 CRC-32C of bytes 4-111 | u8 op (1 a key, 2 erased) | u8 dated (0, 1) | 2 zero bytes |
                                  u64 domain | a nonce (32; dated: u64 the group the key was made at, 24 random) | the key sealed by the master key, AEGIS-256 (32 + 32), op and domain
                                  authenticated; written again whole (beside, renamed) by an erasure, appended otherwise
                                a mark, after 1024 keys: an erased entry of domain 2^62 - 1, then "CPHDATED" | u64 its own offset |
                                  u64 the newest date before it: every key before it has a date
DIR/vault/packs/N.pack          "CPHVPACK" | u32 format | u32 CRC, then records
DIR/vault/packs/N.idx           "CPHVIDX1" | u32 format | u32 the pack's checked length | u32 count |
                                  (name 32 | u32 offset | u32 length) a record | u32 CRC-32C of everything before
record                          0  u32 CRC-32C of bytes 4-63      16 u32 raw length        32 the name (32 bytes)
                                4  u8 format (1)                  20 u32 sealed length
                                5  u8 kind: 1 chunk, 2 node       24 u32 CRC-32C of the sealed bytes
                                6  u8 codec: 0, 1 LZ4, 2 Zstd     28 u32 0
                                7  u8 0       8 u64 domain
                                then the sealed bytes: AEGIS-256 (nonce: the name; authenticated: bytes 4-19 and the
                                name) of u32 CRC-32C of the raw bytes | the codec's output
node (its raw bytes)            u8 level | varint count (<= 1024) | (name 32 | varint size) a child
```

All integers are little-endian. A file's `Content` fact is its root's name in 64 lower-case hexadecimal digits.

## Guarantees

- **G22 Files are durable before their facts.** A fact never cites a chunk or a node that is not on the disk: `finish`
  forces every record a file needs (and the name of a new pack) before it returns, and the facts are written after
  it; recovery never drops a forced record (a pack without its index is read again whole, nothing is cut).
- **G23 No wrong byte is served.** A byte of a file is given only from a record whose tag and raw CRC check, under the
  name asked for; otherwise `damaged`. A random change passes the tag with a probability of 2^-256.
- **G24 An erased owner's files are unreadable.** After `Erase`, no read of this vault, or of a copy that took its
  keys since, gives a byte of the owner's files: `erased`.

Their tests: a power loss simulated at random points of puts (120 seeds, three
crashes each, torn and lost sectors, every file finished before it read back), `kill -9` of a process that puts files
of up to 40 MB and writes their facts (20 rounds: every cited file read back exact, every confirmed one there), bits
changed in packs, records moved over others, keys erased and copied.

## Security

| threat | what stops it | test |
|---|---|---|
| a byte changed on the disk, by a fault or a person | the tag (AEGIS-256) and the CRCs of every record read | damage tests, 20,000 records changed at random |
| a record moved or copied over another | the name in its header, authenticated, compared with the one asked for | the moved-record test |
| a copy of the data, a stolen disk | everything sealed; the domains' keys sealed by the master key, which is not in the data | the keys' file holds no plain key |
| guessing whether a file is stored (dedup as an oracle) | names keyed by the domain; no deduplication between domains | domains never share a chunk |
| a token that may not read the kind | Load checks the right on the kind's Content; a root is never taken from the client, only from the fact | rights tests of the server |
| an erased owner | the key gone from the keys' file, a domain never made again | erase tests |
| a huge file, many puts | 1 TiB a file, 4 puts at once a connection, names 4 KiB, types 255 bytes, frames 16 MiB | bounds tests |
| a malformed record, node or frame | every length checked before a byte is read or written; the codecs' outputs bounded; a Zstandard window of 1 MiB at most | the OCaml fuzzer, `test/fuzz_vault.c` under libFuzzer and the sanitizers, 24,000 changed requests |
| a key in a log | keys are never logged; the master key's file is refused if others may read it, or if it is a link | |
| timing | the tag is checked in constant time by libsodium; the master key's entries opened, not compared | |

The C the vault runs is the vendored LZ4 and Zstandard, libsodium, and `vault/vault_stubs.c` (a hundred lines that
convert values, with every offset checked in OCaml before the call), fuzzed with libFuzzer:

```text
clang -g -O1 -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all -DCEPHEUS_VAULT_CORE_ONLY \
  -I vendor/zstd-1.5.7/lib test/fuzz_vault.c vault/vault_stubs.c vault/lz4_lib.c vault/zstd_lib.c -lsodium \
  -o fuzz_vault && ./fuzz_vault -max_len=300000 -max_total_time=300
```

## What it does not do yet

- **Cleaning**: chunks no fact cites (a put interrupted, the files of an erased owner) stay in the packs until a
  cleaning marks what the facts and the history cite and writes the packs again (as `restic prune`).
- **Repair from a copy**: a replica pulls every file its groups name and a Raft cluster's servers apply them from the
  log, but a chunk damaged on one server is not repaired from another yet; nor does a replica compare whole trees
  (above) to find what it lacks outside the files of its groups.
- **A new master key** (every domain's key sealed again), and the journal's erasure of personal facts.
- **An index of the names on disk** rather than in memory, for vaults of many terabytes.
