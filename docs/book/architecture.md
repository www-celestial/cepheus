# Under the hood

How the engine is built, part by part, for a reader who wants to know what happens when a program writes and reads.
The model it serves is in [concepts](concepts.md), and what it promises in [guarantees](guarantees.md).

```text
client threads              the writer's domain                                  the disk
write db ops ─► queue ─► writer: resolves a batch on the working view
                         (types, new ids, one value, unique, Expect)
                                │ the batch's groups, encoded
                                ▼
                         syncer: one frame, pwrite, fsync ─────────────────► DIR/journal/<n>.seg
                                │
                                ▼
                         publishes the new view (one atomic store), wakes the clients of that frame

readers: view db ─► a view = the runs (pages of run files, through the cache), newest first + the delta (persistent maps)

a merge domain: the delta and the newest runs, merged in order ─► DIR/snapshots/<lo>-<hi>.run.tmp ─ fsync, rename ─►
                one run, at the first level that holds them all; the runs it replaced are removed
```

## The journal: a write-ahead log

A **write-ahead log** is a file where every change is written, and made durable, before it counts: after a crash the
database replays it and loses nothing that was confirmed. Cepheus's log is the **journal**: one per database, in
segment files of up to 64 MiB, only ever appended to. Each group is written once, already checked and resolved, so
recovery only applies the groups in order.

**Durable** means on the disk itself, not in the system's memory: a write is confirmed only after an **fsync**, the
system call that returns once the disk holds the bytes. The journal is a sequence of **frames**, each the unit of one
write and one fsync, holding whole groups only, so a group is in one frame or in none. Every frame carries a CRC-32C, a
checksum that any changed byte would break, computed by the processor's own instruction.

**Group commit.** An fsync costs the same for one group as for a thousand, so the groups that arrive while one fsync
runs wait together and share the next one. The writer works in two stages: a *writer* thread checks and resolves the
waiting writes, while a *syncer* thread writes the batch as one frame, forces it, publishes the new view and answers
the clients of that frame. With many clients, the disk is the limit, not the engine.

## Recovery: torn writes and damage

**Recovery** is what an open does after a crash: it rebuilds the state from the runs on disk and the journal after
them, reading the frames in order and checking each one's CRCs. A frame that does not check is either a **torn
write**, a frame the power cut while it was written, never confirmed, which recovery cuts off; or **damage**, bytes
that were once durable and changed, which recovery refuses to drop in silence: the open fails with `Damaged`, naming
the file and the offset. The two are told apart by signs that the frame was once written whole, such as a valid frame
after it. After a failed fsync the writer stops and cuts the journal back to its last durable frame, so the disk stays
the truth.

## Indexes: the runs and the delta

A view is two things:

- the **runs**: the facts as of the last merges, sorted and compressed, in files read through the cache, newest
  first. A run keeps each fact in three orders: by thing (every fact of an invoice together), by property then value
  (the things whose city is Lyon) and by property then thing (one field of many things). Texts are numbered once in a
  dictionary; a lookup is a few bit tests and a binary search, never a walk of a list.
- the **delta**: the changes since the last merge, in **persistent maps**, trees that are never changed in place: a
  change makes a new version that shares every untouched node with the old one.

Because the delta is persistent and runs never change, a view is a value: keeping one costs nothing, and a fork is a
view with a delta of its own.

## Runs on disk

A **run file** holds one run: the changes of a range of groups on top of the state below them, in pages of 16 KiB,
each with its CRC in the file's page table. The runs of a database form a chain from the first group. Runs are caches
of the journal: they spare a restart the replay of everything before them, and a run that does not check at open is
set aside and its groups replayed from the journal, so a damaged run costs time, never a fact.

## Merges: a leveled log-structured merge-tree

A **log-structured merge-tree** keeps recent writes in a small structure in memory, the delta, and moves them in bulk
into large sorted runs on disk, by merging sorted runs instead of updating pages in place. Cepheus keeps its runs in
**levels**, each four times larger than the one above, and one run a level (**leveling**), so that a read visits few
runs. A merge starts when the delta holds 200,000 changes; it runs in a domain of its own, beside the writes, streams
the new run into a file, then switches the views to it at once. A crash at any point leaves the runs before it or the
runs after it, whole (G12). `snapshot` merges everything into one run.

## Large groups

A load is the same `write`, in a few large groups. A group of 20,000 additions or more takes a faster path to the same
result: its facts go into compact arrays out of the garbage collector's sight, are numbered, sorted on several cores
and merged at once into a run file, while another core writes the group's frame in the journal. On any doubt, such as
a value already taken, the group goes the ordinary way, which decides as always, errors included.

## Pages and the cache

The runs are read in pages of 16 KiB through one cache for the process, Cepheus's own: its size is `set_cache` (1 GiB
by default, or an eighth of the memory the process may use when that is less). Every page is checked against its CRC
when it comes from the disk, so a damaged page is never served, a disk error comes back as an error, and a database
larger than memory works. When the cache is full, the pages to drop are chosen by **S3-FIFO**, a policy that lets the
pages of one long scan leave without pushing out the pages read again and again.

## One writer, threads and domains

Each database has exactly one writer, held by one process. One writer means no locks between writers, no deadlock, and
a total order of the groups with no gap, which is what makes the journal a history that can be replayed and copied to
a replica. Separate databases write in parallel. OCaml 5 runs code in parallel through **domains**, each on its own
core: the writers have domains of their own, so that no client's work slows them, and readers read their views from
any domain with no lock.

## Questions

A question is a conjunctive query: patterns joined on their variables ([concepts](concepts.md#questions)). Cepheus
answers with **Generic Join**, a worst-case optimal join: it binds one variable at a time, each time from the pattern
that offers the fewest candidates, read as exact counts from the indexes, and keeps a candidate only if every other
pattern on that variable accepts it. On a chain of patterns it does what nested index lookups would; on a cycle, such
as the triangles of a graph, it never builds more rows than the answer can hold. Each answer comes out once (G11).

## Rules

A rule derives facts from facts (Datalog), and the writer keeps the derived facts in the view, as facts, at each
group: after the group's own changes, it decides what to retract and runs the rules on what was added, and the derived
changes join the group's frame. Replay applies them and evaluates nothing. A change of the rules is computed in the
background, as a merge is, and installed as one group. The whole of it: [rules](rules.md).
