# Quick start

In about ten minutes: build Cepheus, start a server, and run a first Cesia program that writes to a database and asks
it a question. Each command below was run as written; what follows a command is what it printed (`/home/you` stands
for your home directory). Running it in production: [the production guide](production.md).

## What you need

- Linux on x86-64 or arm64, with the processor's CRC-32C instruction ([limits](limits.md#files-and-the-platform)).
- OCaml 5 with dune, a C compiler, and the headers of OpenSSL 3 (the package `libssl-dev` on Debian and Ubuntu,
  `openssl-devel` on Fedora).
- The headers of libsodium 1.0.19 or later (`libsodium-dev`, `libsodium-devel`), for the [vault](vault.md)'s encryption.
  Ubuntu 22.04 and 24.04 have 1.0.18: there, build it from [its release](https://download.libsodium.org/libsodium/releases/)
  with `./configure && make && sudo make install && sudo ldconfig`.
- For the Cesia program: Cesia 1.3 or later. The package's **engine**, the OCaml part of the client, is compiled
  against the native interface of the Cesia that will load it ([the package](cesia.md#the-package)): Cepheus's release
  brings the engine built for each release of Cesia, and full-text search's plugin beside it, which `cesia pkg` fetches
  with the package. A Cesia built from its sources (Cesia's README, "From the sources"), here in `~/cesia`, takes the
  engine that step 1 builds against it, with the same OCaml.

## 1. Build and install

```sh
git clone --branch v0.2.0 https://github.com/www-celestial/cepheus.git ~/cepheus
cd ~/cepheus
export CESIA_NATIVE=~/cesia/_build/default/src/native/.cesia_native.objs/byte   # a Cesia built from its sources only
dune build --profile release
mkdir -p ~/.local/bin
install -m 755 _build/default/bin/main.exe ~/.local/bin/cepheus
cepheus
```

```text
usage: cepheus serve|stop --config FILE
       cepheus status [--format text|prometheus] --config FILE
       cepheus token add NAME [--database DB=read|write|read:KIND,...;add:KIND,...]... [--admin] --config FILE
       cepheus token list|remove [NAME] --config FILE
       cepheus cluster init|cert NAME --dir DIR [--host H]...
       cepheus cluster init|join|status | cluster add HOST:PORT [--wait S] | cluster remove NAME --config FILE
       cepheus replicate PEER --config FILE
       cepheus promote [--force] --config FILE
       cepheus db add NAME [--memory] | db drop NAME [--force] | db list --config FILE
       cepheus import|export DB ... --config FILE (cepheus import --help)
       cepheus load DIR FILE... | cepheus dump DIR (RDF: cepheus load --help)
       cepheus sparql DIR QUERY | cepheus sparql DIR --update UPDATE (cepheus sparql --help)
       cepheus erase DIR THING KIND [--why TEXT] | cepheus compact DIR (cepheus erase --help)
       cepheus widen DIR
       cepheus migrate DIR rename|retype|drop|alter ... (cepheus migrate --help)
       cepheus verify DIR
       cepheus backup --config FILE DEST
       cepheus restore SRC DIR [--to-group N | --to-time T] [--replace]
       cepheus verify|backup|restore --help
```

`v0.2.0` is the release of this book. `CESIA_NATIVE` names the folder of a Cesia's native interface (`cesia_v1.cmi`):
with it, the build also makes the engine, `_build/default/cesia/native/cepheus.cmxs`, which step 3 needs only with a
Cesia built from its sources; with a release of Cesia, leave it out. The build takes under a minute on 8 cores. `~/.local/bin` must be
in your `PATH`. `cepheus` is the one file to install: the code of the [EL reasoner](reasoner.md), of [SPARQL](sparql.md)
and of [full-text search](cesia.md#match-search-ranked) are plugins it carries inside itself, loaded by the first
group that classifies, the first SPARQL request and the first search, so that a server that does none of them holds none
of it ([its code, a plugin](reasoner.md#its-code-a-plugin)).

## 2. Start a server

A **cluster** is the set of servers that hold the same databases; a single machine is a cluster of one.
`cepheus cluster init` makes one in a folder: its certificates for TLS, and `cluster.toml`, its configuration, with
one database, `main`. A program shows a **token** to the server, which grants it rights database by database:

```sh
cepheus cluster init shop --dir ~/shop
cepheus token add app --database main=write --config ~/shop/cluster.toml > ~/shop/app.token
cepheus serve --config ~/shop/cluster.toml &
```

```text
/home/you/shop/srv1.pem
/home/you/shop/srv1.key
/home/you/shop/cluster.toml
cepheus: token app added to /home/you/shop/tokens.toml; it is shown only now
cepheus: ready in 29.6 ms: main at group 1; socket /home/you/shop/run/.s.cepheus.7400, tcp 127.0.0.1:7400; 4 I/O domains, at most 512 connections; server cph-s-1145b71ef8b792d9, cluster cph-c-fb63d087d53d9a15
```

The token itself went into `~/shop/app.token`: the server keeps only its hash, so it is shown once. The server
listens on a Unix socket in `~/shop/run` (programs of this machine) and on TCP port 7400 with TLS (other machines).
Every key of `cluster.toml` and every command: [the server](server.md#running-a-server).

## 3. A project for the program

A Cesia program takes the client as a dependency, the package `cesia/cepheus` of this repository, at the release
`v0.2.0`:

```sh
cd ~ && cesia new todo && cd todo
cesia pkg add github.com/www-celestial/cepheus@v0.2.0 cesia/cepheus
```

```text
std/ holds the libraries of Cesia 1.3.3.
Created todo. Run it: cd todo && cesia do run
deps/www-celestial/cepheus: v0.2.0, cesia/cepheus, its engine, its plugin cepheus_search, its plugin cepheus_dl, its plugin cepheus_formula.
```

`cesia pkg add` writes the table `[deps.cepheus]` at the end of `~/todo/cesia.toml`, puts the package in
`deps/www-celestial/cepheus`, with the engine that Cepheus's release built for this Cesia and, beside it,
[full-text search](cesia.md#match-search-ranked)'s plugin of the same build, and writes `cesia.lock`: the fingerprint of
each file of `deps/`, which Cesia checks before it loads one, and those of the engine and the plugin of each system. The
engine holds none of search's code (Cesia fingerprints the engine's every byte at each program's first call): it reads
the plugin at its first search, once its bytes match the digest it carries. Each later `cesia pkg install` keeps both.

A Cesia built from its sources has no engine in the release, since its OCaml is your own: `cesia pkg add` puts the
package and says where the engine and the plugin go. Put those of step 1 there, then install again, which keeps them
and writes their fingerprints in the lock:

```sh
mkdir -p deps/www-celestial/cepheus/native
tag=$(cesia run ~/cepheus/tools/tag.ce)
cp ~/cepheus/_build/default/cesia/native/cepheus.cmxs deps/www-celestial/cepheus/native/cepheus-$tag.cmxs
for p in cepheus_search cepheus_dl cepheus_formula; do
  cp ~/cepheus/_build/default/plugins/$p.cmxs deps/www-celestial/cepheus/native/$p-$tag.cmxs
done
cesia pkg install
```

## 4. A first program

Make `~/todo/todo.ce`:

```cesia norun
use deps/www-celestial/cepheus/cesia/cepheus
use std/io
use std/result
use std/sys

Task = cepheus.Kind("task", {Title: cepheus.Text(), Done: cepheus.Bool()})

db = result.Unwrap(cepheus.Connect(sys.Env("CEPHEUS_URL"), [Task], token = sys.Env("CEPHEUS_TOKEN")))

milk = result.Unwrap(cepheus.Insert(Task, {Title: "Buy milk", Done: false}, db, by = 1, why = "quick start"))
result.Unwrap(cepheus.Insert(Task, {Title: "Read the guide", Done: false}, db, by = 1, why = "quick start"))
result.Unwrap(cepheus.Update(Task, milk, {Done: true}, db, by = 1, why = "bought"))

open = cepheus.Find(2, (t, title) -> {
  Where: [[t, Task.Done, false], [t, Task.Title, title]],
  Give: {Task: t, Title: title},
}, db)
io.Print(open)
```

and run it with the address of the database and the token:

```sh
export CEPHEUS_URL="cepheus://localhost:7400/main?socket=$HOME/shop/run"
export CEPHEUS_TOKEN=$(cat ~/shop/app.token)
cesia run --allow native=cepheus,env todo.ce
```

```text
Ok([{Task: 65537, Title: "Read the guide"}])
```

What it did:

- `cepheus.Kind` names a sort of thing and its fields; `Connect` declares in the database the properties it lacks
  (`task/Title`, `task/Done`), in one write ([kinds](cesia.md#kinds-and-the-values-they-hold)).
- Each `Insert` and `Update` is a **group**: a write of several facts, all or nothing, answered once it is on the
  server's disk, and kept in the history with `by` and `why` ([Insert, Get, Update](cesia.md#insert-get-update)).
- `Find` is a question: the things whose `Done` is false, with their title. Its patterns are facts that must hold,
  its variables the function's parameters ([questions](cesia.md#find-questions)).
- `--allow native=cepheus,env` lets the program load the package's engine and read the two variables of its
  environment ([the permission](cesia.md#the-package)).

Run it again: it adds two more tasks, and the question finds both unfinished ones:

```text
Ok([{Task: 65537, Title: "Read the guide"}, {Task: 65539, Title: "Read the guide"}])
```

## 5. Stop, start, look

`cepheus status` shows what the server holds; it needs a token with `--admin`, which the server knows within a second
of its `token add` (it reads `tokens.toml` again each second when the file changed; a `status` sent sooner is refused
with `auth: unknown token`):

```sh
cepheus token add ops --admin --config ~/shop/cluster.toml > ~/shop/ops.token
CEPHEUS_TOKEN=$(cat ~/shop/ops.token) cepheus status --config ~/shop/cluster.toml
```

```text
server: cph-s-1145b71ef8b792d9
cluster: cph-c-fb63d087d53d9a15
uptime_ms: 21832
connections: 1
requests: 20
gc_minor: 2
gc_major: 0
stopping: false
questions.timed_out: 0
questions.cancelled: 0
questions.helpers: 0
domains: 7
domains.cap: 128
commit_buffer.rounds: 0
commit_buffer.frames: 0
commit_buffer.alone: 7
role: primary
disk.free_bytes: 9275858944
disk.size_bytes: 240065183744
slow_ms: 200
latency_window_s: 60
cache.capacity_bytes: 1073741824
cache.resident_bytes: 0
cache.hits: 0
cache.misses: 0
database.main.group: 8
database.main.facts: 36
database.main.resent: 0
database.main.followers: 0
database.main.frames: 7
database.main.follow_ns_a_frame: 8992
database.main.visible: 9
database.main.watches: 0
database.main.epoch: 1
database.main.journal_bytes: 1048
database.main.runs_bytes: 0
database.main.merges: 0
database.main.merge_us_sum: 0
database.main.merge_bytes: 0
database.main.derived_since: 1
database.main.derived_room_bytes: 0
database.main.questions: 1
database.main.questions_slow: 0
database.main.question_us_sum: 77
database.main.question_us_p50: 77
database.main.question_us_p99: 77
database.main.question_us_max: 77
database.main.question_samples: 1
database.main.writes: 7
database.main.writes_slow: 0
database.main.write_us_sum: 16892
database.main.write_us_p50: 2175
database.main.write_us_p99: 3724
database.main.write_us_max: 3724
database.main.write_samples: 7
```

Eight groups: the system's description of its properties, the declaration of the kind's two, and three writes for
each run of the program. What each line means, and which to watch: [the production guide](production.md#what-to-watch).

Stop the server, start it again, and run the program a third time:

```sh
cepheus stop --config ~/shop/cluster.toml
cepheus serve --config ~/shop/cluster.toml &
cd ~/todo && cesia run --allow native=cepheus,env todo.ce
```

```text
stopped (process 541045, 443 ms)
cepheus: ready in 1.7 ms: main at group 8; socket /home/you/shop/run/.s.cepheus.7400, tcp 127.0.0.1:7400; 4 I/O domains, at most 512 connections; server cph-s-1145b71ef8b792d9, cluster cph-c-fb63d087d53d9a15
Ok([{Task: 65537, Title: "Read the guide"}, {Task: 65539, Title: "Read the guide"}, {Task: 65541, Title: "Read the guide"}])
```

The groups were on the disk when each write was answered (G1, [guarantees](guarantees.md#g1-durability)); a clean
stop closed the database, so the start replayed nothing.

## Next

- [A real app](app.md): an app of invoices and clients on this stack, built step by step and run in production.
- [Concepts](concepts.md): facts, groups, views, questions, forks.
- [Cepheus from Cesia](cesia.md): every call of the client, `Write` with `Expect`, aggregates, live questions
  (`Watch`), forks for tests, reads in the program's own memory.
- [The server](server.md): `cluster.toml`, tokens and rights, TLS for programs on other machines.
- [The production guide](production.md): a service, backups, what to watch, upgrades, crashes.
