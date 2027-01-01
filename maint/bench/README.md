# Relay store benchmarks

Run from the repository root with the dependencies of Core, Relay and
the selected stores installed. The script loads the checkout's modules
and calls the storage APIs directly. The default memory run needs no DBI.
See [local measurements](RESULTS.md) for a comparison.

```sh
perl maint/bench/benchmark.pl
perl maint/bench/benchmark.pl --backend sqlite --events 10000 --samples 50
prove maint/bench/t/*.t
```

For PostgreSQL, use a disposable database where the role can create a
schema. Set connection parameters through libpq or DBI environment
variables. Each run creates its own schema, sets the connections' search
paths and drops the schema on success or a caught exception. A killed
process can leave a schema with a `nostr_bench_` prefix. SQLite uses a
fresh temporary directory. Check available space and RAM before large runs.

```sh
export NOSTR_BENCH_PG_DSN='dbi:Pg:dbname=nostr_bench'
prove maint/bench/t/*.t
perl maint/bench/benchmark.pl --backend all --events 20000 --common-tag
for n in 1000 10000 100000 1000000; do
    perl maint/bench/benchmark.pl --backend all --events "$n" \
        --seed 42 --batch-size 100 --samples 20 --json > "stores-$n.json" || exit 1
done
```

Use `--backend postgres` for PostgreSQL alone. In `benchmark.pl`, `all` runs each
backend in a fresh process and checks that their ordered history digests
agree. The test suite uses small datasets and checks correctness without
timing thresholds. It skips live PostgreSQL checks without a benchmark DSN.

## Workload

The input simulates a newest-first backfill with four events per second,
70% kind 1, 20% kind 7 and 10% kind 4. Every eleventh event belongs to
one author and every 101st carries the same topic. The seed controls other
authors, other topics and content. These are unsigned, trusted storage
fixtures. Network traffic, signature verification, authorization and relay
policy are outside the measurements.

With `--common-tag` every fixture also carries the topic `common` and
a unique topic. The `tag_common` and `tag_repeated` queries request the
same 20 newest events using one and 32 copies of the common value.
PostgreSQL runs `ANALYZE` on the freshly loaded benchmark tables before
reads, then repeats these two queries after `VACUUM ANALYZE` with the
suffix `_vacuumed`. Maintenance is outside the timers. Compare runs with
the same flag because the extra tags change event IDs and index sizes.

- `insert_batch` times transactions including commit. Fixture generation
  and independent expected-result calculations happen outside the timer.
  A final partial batch counts only its actual rows.
- `lookup` fetches a known id. `author`, `kind`, `tag` and `time_range`
  request up to 20 rows for the frequent author, kind 1, the shared topic
  and an inclusive three-second window in the middle of the backfill.
  This window contains at most 12 events, so dropping either bound
  changes the result. With fewer than five distinct timestamps the
  window narrows to one timestamp. `overlap` combines the author
  and topic with separate limits. Each read has one untimed warmup.
- `count` counts the entire author/topic union once, ignoring limits.
  `history` streams all retained events once, including the cost of
  hashing their ids. The run checks ordered ids, timestamp ties, limits,
  counts and the full history digest against the generated data.
- `insert_one` and `delete_one` add and remove a note. `delete_bulk`
  removes ten owned ids per operation. `replaceable` and `addressable`
  time a transaction that finds, removes and replaces a kind 0 or
  kind 30023 event at the same coordinate.
- On SQL stores, `concurrent_read` uses a second connection while a write
  is uncommitted. The reader must miss that id and find it after commit.
  A competing insert must hit a lock timeout with a 20 ms setting. JSON
  records the number of expected conflicts. This exercises transaction
  visibility and lock handling. It does not measure parallel throughput.

## Reading the report

JSON includes the configuration, Perl and SQL versions, measured seconds,
units and latency percentiles. Batch insert and full history rates use
events per second. Other rates use operations per second. Percentiles use
nearest rank in milliseconds per timed call, so one insert sample covers
a whole batch. With 20 samples p99 is the maximum. Count and history have
one observation each. Repeat runs to assess variability.

If all samples for an operation finish within a single clock tick,
`benchmark.pl` records zero elapsed seconds and reports `per_second` as
`null` in JSON or `n/a` in the table. Increase `--samples` for short
operations to give the clock more chances to resolve the interval.

Peak RSS is the Linux process high-water mark in KiB when available. It
includes Perl and excludes the separate PostgreSQL server. Database bytes
are measured immediately after load using SQLite page count times page
size or PostgreSQL total relation sizes including indexes. Logs and
temporary files are excluded. Record the filesystem, cache state, server
settings and host load when comparing runs.

## Concurrent writers and readers

Use [concurrent.pl](concurrent.pl) to measure independent processes on
one host sharing a SQLite file or PostgreSQL schema. Each worker opens
its own connection. The default run tests SQLite with 1, 2, 4, 8 and 16
writers and one additional reader. Use `--readers 0` for a write-only
baseline. Here `--backend all` runs both SQL stores sequentially. The
in-memory store is private to a single process.

```sh
perl maint/bench/concurrent.pl --workers 1,4 --readers 1
export NOSTR_BENCH_PG_DSN='dbi:Pg:dbname=nostr_bench'
for trial in 1 2 3; do
    for readers in 0 1; do
        for backend in sqlite postgres; do
            perl maint/bench/concurrent.pl --backend "$backend" --workers 1,2,4,8,16 \
                --readers "$readers" --events 1000 --samples 100 --seed 42 --json \
                > "concurrent-$trial-$readers-$backend.json" || exit 1
        done
    done
done
```

Each writer count gets a fresh backfill. Allow two coordinator connections
plus one per worker, enough memory for the prepared jobs and timing
samples, and a PostgreSQL role with schema creation privileges. Writer
counts must be distinct integers from 1 to 64. Reader counts range from
0 to 64. With many processes, check the database connection limit first.

### Disk placement and durability

For a disk comparison, point `TMPDIR` at a writable directory on the
intended volume before starting Perl. SQLite creates its temporary
database there. Check that Perl actually uses the directory, since
temporary file creation can fall back to another location. PostgreSQL
uses the server's data and WAL directories regardless of the client's
`TMPDIR`. Verify both locations on the server. A local socket says
nothing about where the database resides.

The following example assumes a local, disposable PostgreSQL cluster
with its connection environment already set. On Linux, `df -T` can
distinguish tmpfs from a disk filesystem.

```sh
TMPDIR=$(mktemp -d "$HOME/nostr-bench.XXXXXXXX") || exit 1
export TMPDIR
export PGDATABASE=nostr_bench
export NOSTR_BENCH_PG_DSN="dbi:Pg:dbname=$PGDATABASE"
perl -MFile::Temp -e 'my $d = File::Temp->newdir; print "$d\n"'
df -T "$TMPDIR"
psql -X -c 'SHOW data_directory' -c 'SHOW fsync' \
    -c 'SHOW synchronous_commit' -c 'SHOW full_page_writes'
perl maint/bench/concurrent.pl --backend sqlite --sqlite-journal delete --json
perl maint/bench/concurrent.pl --backend sqlite --sqlite-journal wal --json
perl maint/bench/concurrent.pl --backend postgres --json
```

Omitting `--sqlite-journal` preserves the driver's defaults. Passing
`delete` or `wal` selects that journal and sets `synchronous=FULL` on
the loading connection and every SQLite worker. The option works with
`--backend sqlite` and `--backend all`. PostgreSQL keeps its existing
settings. Each JSON run includes a `durability` object with SQLite's
`journal_mode` and numeric `synchronous` (2 means FULL), or PostgreSQL's
`fsync`, `synchronous_commit` and `full_page_writes`. Workers check
these values against the coordinator before timing. A mismatch or
unavailable journal mode stops the run.

For the [disk measurements](RESULTS.md#disk-backed-concurrency), repeat
the three-trial loop above with `TMPDIR` on disk and PostgreSQL's three
settings on. Repeat the SQLite trials with `--sqlite-journal wal` and
separate output filenames. Use `--sqlite-journal delete` for the first
SQLite series if the defaults differ from DELETE and FULL. Remove the
empty temporary directory after the last trial.

### Workload phases

Workers prepare their inputs and readers warm up before the coordinator
releases the group. The coordinator holds a lock on a temporary file
while writers run. Workers check the lock between operations so they
stop even if the coordinator exits unexpectedly. Use a temporary
directory on a filesystem that supports file locking.

Each writer runs `--samples` transactions per phase
as fast as it can. The two phases use the same database.

1. **Insert** adds independent kind 1 notes. Readers request the latest
   20 notes. The warmup must match the ordered IDs from the fixture.
   Readers check the order of each subsequent page. A previously visible
   note can disappear only when 20 newer notes displace it.
2. **Race** makes all writers compete over the same kind 0 and kind 30023
   coordinates. Every writer proposes a version of both at each step.
   Later timestamps win, with the lowest event ID breaking ties. The
   same transaction tries to delete a shared, owned kind 7 event for that
   step. Writers can progress at different speeds. Losing proposals can
   commit without changing any rows. Throughput includes those commits.
   Readers check that both current versions are present together,
   have matching timestamps and never go backwards.

For each target, exactly one writer must report deleting one event and
all other writers must report zero. The final check requires all
inserts, the two independently calculated winners, the original backfill
digest, and the correct history size and order. JSON includes a final
history digest for comparisons with the same seed, event count, writer
count and sample count.

### Timing and retries

Throughput uses elapsed time from the first writer starting to the last
writer finishing. Individual latencies include lock waits, retry delays
and commit. Only reads started within that interval contribute to the
report, including their full duration if they finish later. Inspect
`reads.samples` before using a percentile. Short runs can have no
overlapping reads, reported as zero samples and `n/a` in the table.
Increase `--samples` for more observations.

SQLite workers use a 5 ms busy timeout. They retry lock failures and
restart an entire read if a concurrent commit invalidates its cursor.
PostgreSQL workers use a 100 ms lock timeout and 30 s statement timeout.
They retry serialization failures, deadlocks and lock timeouts. Each
retry starts the operation from scratch with randomized exponential
backoff capped at 32 ms. Exhausting 128 retries, an unexpected error or
a failed correctness check stops the run. These settings belong to this
benchmark. Different timeout policies can change both rates and latency.

The table reports failed write attempts and the percentage of writes and
reads retried at least once. In JSON each phase has separate `writes`
and `reads` metrics. For nonempty samples, `conflict_rate` is the fraction
of attempts that failed and `retry_rate` is the fraction of logical
operations retried. One operation can incur multiple retries. Both rates
are fractions from 0 to 1.
