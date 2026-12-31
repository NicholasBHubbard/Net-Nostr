# Relay store benchmarks

Run from the repository root with the dependencies of Core, Relay and
the selected stores installed. The script loads the checkout's modules
and calls the storage APIs directly. The default memory run needs no DBI.
See [local measurements](RESULTS.md) for a comparison.

```sh
perl maint/bench/benchmark.pl
perl maint/bench/benchmark.pl --backend sqlite --events 10000 --samples 50
prove maint/bench/t/bench.t
```

For PostgreSQL, use a disposable database where the role can create a
schema. Set connection parameters through libpq or DBI environment
variables. Each run creates its own schema, sets both connections' search
paths and drops the schema on success or a caught exception. A killed
process can leave a schema with a `nostr_bench_` prefix. SQLite uses a
fresh temporary directory. Check available space and RAM before large runs.

```sh
export NOSTR_BENCH_PG_DSN='dbi:Pg:dbname=nostr_bench'
prove maint/bench/t/bench.t
perl maint/bench/benchmark.pl --backend all --events 20000 --common-tag
for n in 1000 10000 100000 1000000; do
    perl maint/bench/benchmark.pl --backend all --events "$n" \
        --seed 42 --batch-size 100 --samples 20 --json > "stores-$n.json" || exit 1
done
```

Use `--backend postgres` for PostgreSQL alone. The `all` mode runs each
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

Peak RSS is the Linux process high-water mark in KiB when available. It
includes Perl and excludes the separate PostgreSQL server. Database bytes
are measured immediately after load using SQLite page count times page
size or PostgreSQL total relation sizes including indexes. Logs and
temporary files are excluded. Record the filesystem, cache state, server
settings and host load when comparing runs.
