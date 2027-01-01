# Local relay store measurements

SQLite handled the most inserts among the persistent stores at each size.
At one million events SQLite loaded about 7,000 events/s and PostgreSQL
about 1,700. PostgreSQL streamed full history about 19% faster at that
size. The original PostgreSQL tag query grew from 1.9 ms to 184 ms as
the dataset grew. The [PostgreSQL profile](#postgresql-profile) below
compares the original and revised queries on the same data.

## Conditions

One local run per backend and size on Linux with an Intel Core i7-1355U,
Perl 5.44.0, SQLite 3.55.0 with DBD::SQLite 1.79, and PostgreSQL 17.12
with DBD::Pg 3.21.2 over a Unix socket. Both databases were on tmpfs.
The runs shared the host with other processes. These figures do not
predict disk durability costs or throughput under multiple clients.

The [workload](README.md) used seed 42, batches of 100 and 20 samples per
short operation. The table uses the memory store from `c6b4202` and the
unchanged SQL stores from `4bc612d`. All three stores agreed on history at every
size. All SQL runs observed 20 expected write conflicts. The million-row
runs used separate invocations and their digests were checked afterwards.

## Measurements

Load and history are events per second. Filter columns are median
milliseconds for a limit of 20 per filter. Count is one elapsed time in
milliseconds. RSS and database sizes are MiB. RSS excludes the PostgreSQL
server. See [measurements.csv](measurements.csv) for all operations,
including latency percentiles and sample counts.

| Events | Store | Load | History | Kind | Author | Tag | Overlap | Count | RSS | DB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | Memory | 68,874 | 556,700 | 0.112 | 0.366 | 0.048 | 0.436 | 0.3 | 18.7 | — |
| 1,000 | SQLite | 12,673 | 27,531 | 1.011 | 1.050 | 0.667 | 1.692 | 5.1 | 23.2 | 1.4 |
| 1,000 | PostgreSQL | 1,536 | 36,061 | 1.828 | 1.921 | 1.939 | 7.099 | 4.9 | 22.5 | 2.4 |
| 10,000 | Memory | 51,670 | 507,166 | 0.114 | 0.185 | 0.405 | 0.607 | 4.4 | 35.0 | — |
| 10,000 | SQLite | 9,772 | 26,817 | 0.949 | 0.952 | 1.056 | 2.041 | 51.6 | 23.6 | 13.9 |
| 10,000 | PostgreSQL | 1,964 | 32,990 | 1.351 | 1.376 | 2.968 | 9.966 | 63.7 | 22.5 | 21.2 |
| 100,000 | Memory | 40,981 | 498,617 | 0.118 | 0.209 | 5.731 | 5.922 | 47.1 | 203.9 | — |
| 100,000 | SQLite | 7,328 | 27,300 | 0.984 | 0.985 | 1.114 | 2.084 | 478.1 | 23.8 | 139.5 |
| 100,000 | PostgreSQL | 1,779 | 26,045 | 1.552 | 1.614 | 22.409 | 13.820 | 722.0 | 22.7 | 225.5 |
| 1,000,000 | Memory | 33,542 | 494,256 | 0.117 | 0.204 | 1.118 | 1.318 | 533.5 | 1,884.7 | — |
| 1,000,000 | SQLite | 7,041 | 27,019 | 0.876 | 0.882 | 0.971 | 1.875 | 4,370.8 | 25.0 | 1,378.4 |
| 1,000,000 | PostgreSQL | 1,699 | 32,069 | 1.450 | 1.707 | 184.276 | 25.028 | 6,919.2 | 23.9 | 2,346.6 |

## Memory profile

On the merged baseline (`4bc612d`), five instrumented kind queries over
10,000 events averaged 77.5 ms each. Timing `_sort_events` accounted for
76.6 ms, sorting 7,000 candidates per call to return just 20. After the
change the same profile recorded zero candidate sorts and 0.125 ms per
call. The final union still uses the required timestamp and id ordering.

At 100,000 rows the uninstrumented median fell from 1,160.596 to 0.118 ms
for kind and from 100.135 to 0.209 ms for author. The single count went
from 203.9 to 47.1 ms. The store now skips ordering candidates for counts
and tries the time index when the expected scan length fits within the
selected bucket. If recent events yield too few matches it falls back
to the complete bucket. This explains the lower tag latency at one
million rows than at 100,000 with this particular distribution. The
larger bucket made the time index worthwhile.

## PostgreSQL profile

This follow-up compares the PostgreSQL implementation at `63ecf61` with
the revised cursor queries. Both used the same tables on the local
PostgreSQL 17.12 server described above. The seed 42 fixtures were
bulk-loaded with `COPY` and both tables were analyzed before profiling.
Their ordered ID digests matched the original benchmark. Loading was
outside the measurements. The table above and CSV retain the original
end-to-end runs.
The CSV's original `time_range` samples used the newest 11 seconds.
The current workload uses an interior window so that the limit cannot
hide a missing time bound. Those timings are not directly comparable.

All times below are milliseconds. Tag and author/topic overlap are
medians of 20 calls after one warmup, with a limit of 20 per filter.
Count is one uninstrumented call for the entire author/topic union.

| Events | Operation | Original | Revised |
| ---: | --- | ---: | ---: |
| 100,000 | Tag | 12.865 | 1.724 |
| 100,000 | Overlap | 19.743 | 14.482 |
| 100,000 | Count | 641 | 532 |
| 1,000,000 | Tag | 231.984 | 2.422 |
| 1,000,000 | Overlap | 22.589 | 9.141 |
| 1,000,000 | Count | 7,227 | 5,346 |

At one million rows, `EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)` on
`DECLARE ... NO SCROLL CURSOR` showed the original tag plan sorting
9,901 matches and spilling 5,216 KiB to temporary storage. Ordering
by the timestamp and ID in `nostr_tag_lookup` removed that sort. The
cursor can deliver the first batch without reading all matches. For
the overlap query PostgreSQL used `Merge Append` and `Unique` on keys
from the author and tag indexes before joining to event bodies. These
plans depend on PostgreSQL statistics and the distribution of values.

Both counts returned 99,910. Removing the ordering requirement let
PostgreSQL scan the events table sequentially and check a hashed set
of tag matches. The store stops checking each event at its first exact
match. In a separate instrumented run, decoding and validating the
99,910 candidate bodies still took 2.59 seconds out of 6.11 seconds.
The count still checks expiration and exact tag values in Perl. These
measurements cover direct store calls. Relay authorization has its own
per-event checks.

## Common and repeated tags

The review fixture used 20,000 events with a common tag, one of ten
group tags and a unique tag on each event. Each query requested up to
20 matches. The table gives median milliseconds for seven calls against
the same PostgreSQL 17.12 tables, first after `COPY` and `ANALYZE`, then
after `VACUUM ANALYZE`. The comparison starts at `1b03512`.

| Query | Fresh, before | Fresh, fixed | Vacuumed, before | Vacuumed, fixed |
| --- | ---: | ---: | ---: | ---: |
| Common tag | 27.29 | 2.03 | 1.99 | 2.04 |
| Same value 32 times | 881.07 | 2.16 | 8.55 | 3.80 |
| Unique tag | 1.20 | 1.16 | 1.66 | 1.75 |

The original plan for 32 repeated values used 32 tag scans and, on
fresh tables, 32 sorts. Both revised plans used a single ordered index
scan with no sort. The direct join lets PostgreSQL plan for the first
cursor fetch. Different statistics can still produce different plans.

Use `--common-tag` for a similar comparison through the normal store
insertion path. That workload keeps the seeded topic distribution and
adds the common and unique tags. With 20,000 events, all three stores
returned the same ordered history.

## Concurrent writers and readers

With 16 writers and a continuous reader, PostgreSQL committed 5,964
independent inserts/s, about 4.8 times SQLite's 1,243. PostgreSQL
needed no insert retries. SQLite led with a single writer. At two
writers the medians crossed, with considerable variation across trials.

When all writers competed for the same two coordinates and deletions,
throughput stopped scaling. At 16 writers with a reader, PostgreSQL
retried 74.6% of transactions and SQLite retried 40.3%. SQLite committed
652 transactions/s and PostgreSQL committed 565. PostgreSQL kept read
p95 lower in this case, at 4.60 ms versus 8.95 ms. A losing proposal
can commit without changing anything. These rates include such commits.

The [concurrent workload](README.md#concurrent-writers-and-readers)
ran against the stores from `7d6839e` on Linux, Intel Core i7-1355U,
Perl 5.44.0 and DBI 1.651. SQLite 3.55.0 used DBD::SQLite 1.79 with the
default delete journal and full synchronization. PostgreSQL 17.12 used
DBD::Pg 3.16.0 over a local Unix socket with fsync and synchronous commit
enabled. Both databases used tmpfs. Results depend on host scheduling,
lock timeouts and retry policy. Disk-backed and remote deployments
can behave differently.

Each of three trials started each configuration with 1,000 events,
seed 42 and 100 transactions per writer per phase. A preliminary SQLite
run exhausted a 32-retry limit. All reported trials used the same
128-retry budget. All 60 runs passed the history checks. The ordered
event IDs matched across stores, trials and reader counts at each
writer count. See [concurrency.csv](concurrency.csv) for the 120 phase
reports, including conflict rates and final history digests.

The tables show medians of three trials. Alone/s and Mixed/s are commits
per second with zero and one reader respectively. The remaining columns
describe runs with one reader. Latencies are milliseconds including
retries. Reads gives the range of sample counts across trials. A dash
marks a comparison where at least one trial had fewer than 20 reads.
Even the larger samples describe short runs on a shared host.

### Independent inserts

| Writers | Store | Alone/s | Mixed/s | Write p95 | Writes retried | Reads | Read p95 | Reads retried |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | SQLite | 4,937 | 3,460 | 0.40 | 0.0% | 1–7 | — | — |
| 1 | PostgreSQL | 2,295 | 1,891 | 0.72 | 0.0% | 35–65 | 1.54 | 0.0% |
| 2 | SQLite | 3,856 | 2,914 | 1.57 | 1.0% | 5–8 | — | — |
| 2 | PostgreSQL | 4,207 | 3,347 | 0.81 | 0.0% | 36–42 | 2.31 | 0.0% |
| 4 | SQLite | 2,502 | 2,079 | 8.17 | 8.0% | 15–26 | — | — |
| 4 | PostgreSQL | 5,576 | 5,530 | 0.97 | 0.0% | 36–42 | 2.22 | 0.0% |
| 8 | SQLite | 1,746 | 1,667 | 19.78 | 19.4% | 29–119 | 18.26 | 44.5% |
| 8 | PostgreSQL | 5,706 | 5,245 | 1.92 | 0.0% | 45–46 | 3.86 | 0.0% |
| 16 | SQLite | 1,540 | 1,243 | 41.88 | 45.7% | 212–248 | 17.14 | 38.5% |
| 16 | PostgreSQL | 6,607 | 5,964 | 4.31 | 0.0% | 71–73 | 4.03 | 0.0% |

### Shared replacements and deletions

| Writers | Store | Alone/s | Mixed/s | Write p95 | Writes retried | Reads | Read p95 | Reads retried |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | SQLite | 1,123 | 790 | 2.28 | 0.0% | 1–46 | — | — |
| 1 | PostgreSQL | 476 | 314 | 4.82 | 0.0% | 323–445 | 1.20 | 0.0% |
| 2 | SQLite | 1,568 | 908 | 2.59 | 1.5% | 40–49 | 19.95 | 14.3% |
| 2 | PostgreSQL | 520 | 483 | 10.29 | 33.0% | 406–421 | 1.38 | 0.0% |
| 4 | SQLite | 1,856 | 742 | 19.28 | 10.0% | 129–181 | 6.95 | 9.3% |
| 4 | PostgreSQL | 852 | 778 | 14.24 | 49.8% | 384–532 | 1.66 | 0.0% |
| 8 | SQLite | 1,528 | 696 | 37.18 | 22.4% | 338–366 | 6.17 | 6.7% |
| 8 | PostgreSQL | 835 | 649 | 34.50 | 69.6% | 556–619 | 2.91 | 0.0% |
| 16 | SQLite | 1,363 | 652 | 112.35 | 40.3% | 599–645 | 8.95 | 7.3% |
| 16 | PostgreSQL | 646 | 565 | 74.35 | 74.6% | 885–1070 | 4.60 | 0.0% |

## DBI scope

Keep the store implementations separate for now. Net::Nostr and
Net::Blossom both check for idle handles and manage transactions, but
their policies differ. For example, Blossom configures the PostgreSQL
handle's UTF-8 and error modes while Nostr adapts to the caller's UTF-8
mode and requires exception reporting. Shared compatibility tests cover
that boundary. These measurements do not isolate any common DBI overhead
that would justify introducing a shared runtime dependency.
