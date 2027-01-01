use strictures 2;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib map { "$FindBin::Bin/../../../dist/Net-Nostr-$_/lib" }
    qw(Core Relay RelayStore-SQLite RelayStore-Postgres);
use JSON ();
use File::Temp qw(tempdir);

my $script = "$FindBin::Bin/../benchmark.pl";
ok(-f $script, 'benchmark entry point');
sub run_cli {
    open my $fh, '-|', $^X, $script, @_ or die $!;
    local $/;
    my $output = <$fh>;
    my $ok = close $fh;
    return ($ok, $output);
}

my @options = qw(--events 73 --batch-size 16 --samples 3 --seed 42 --json);
my ($ok, $json) = run_cli('--backend', 'memory', @options);
ok($ok, 'run memory benchmark') or BAIL_OUT('cannot run benchmark');
my $result = JSON::decode_json($json);
is($result->{events}, 73, 'requested size');
is($result->{seed}, 42, 'reported seed');
ok($json =~ /"seed"\s*:\s*42\b/, 'seed stays numeric in single-backend JSON');
my $memory = $result->{runs}[0];
is($memory->{backend}, 'memory', 'memory alone');
like($memory->{history_sha256}, qr/\A[0-9a-f]{64}\z/, 'ordered history fingerprint');
my $stats = $memory->{metrics};
for my $name (qw(insert_batch insert_one lookup author kind tag time_range overlap count
                 history replaceable addressable delete_one delete_bulk)) {
    my $stat = $stats->{$name};
    ok($stat, "measured $name") or next;
    cmp_ok($stat->{seconds}, '>=', 0, 'nonnegative elapsed time');
    if ($stat->{seconds}) {
        cmp_ok($stat->{per_second}, '>', 0, 'positive throughput');
    } else {
        is($stat->{per_second}, undef, 'no rate below timer resolution');
    }
    cmp_ok($stat->{p50_ms}, '<=', $stat->{p95_ms}, 'ordered percentiles');
    cmp_ok($stat->{p95_ms}, '<=', $stat->{p99_ms}, 'ordered tail');
}
is($stats->{insert_batch}{samples}, 5, 'partial last batch');
is($stats->{insert_batch}{units}, 73, 'all rows counted');
is($stats->{history}{units}, 73, 'full scan');
is($stats->{kind}{samples}, 3, 'warmup excluded');
is($stats->{insert_one}{samples}, 3, 'standalone inserts');
is($memory->{database_bytes}, undef, 'no file size for memory');
is($memory->{count}, 73, 'mutations restore fixture size');
my ($dense_ok, $dense_json) = run_cli('--backend', 'memory', @options, '--common-tag');
ok($dense_ok, 'run the common-tag workload');
if ($dense_ok) {
    my $report = JSON::decode_json($dense_json);
    is($report->{common_tag}, 1, 'record dense workload in report');
    my $dense = $report->{runs}[0];
    isnt($dense->{history_sha256}, $memory->{history_sha256}, 'extra tags change fixtures');
    is($dense->{metrics}{tag_common}{samples}, 3, 'measure ubiquitous tag');
    is($dense->{metrics}{tag_repeated}{samples}, 3, 'measure duplicate values');
}

my (undef, $again) = run_cli('--backend', 'memory', @options, '--batch-size', 7);
is(JSON::decode_json($again)->{runs}[0]{history_sha256}, $memory->{history_sha256},
    'deterministic including timestamp ties across batch boundaries');
my (undef, $other) = run_cli('--backend', 'memory', @options, '--seed', 43);
isnt(JSON::decode_json($other)->{runs}[0]{history_sha256}, $memory->{history_sha256}, 'seed changes data');
my ($human_ok, $human) = run_cli(qw(--events 1 --samples 1));
ok($human_ok && $human =~ /memory/ && $human =~ /p95/ && $human =~ /history/, 'smallest human report');

{
    local $ENV{NOSTR_BENCH_PG_DSN};
    my $errors = File::Temp->new;
    open my $saved, '>&', \*STDERR or die $!;
    open STDERR, '>&', $errors or die $!;
    for my $args ([qw(--events 0)], [qw(--events 2.5)], [qw(--batch-size -1)], [qw(--samples 0)],
                  [qw(--seed invalid)], [qw(--backend unknown)], [qw(--backend postgres)],
                  [qw(--backend all)], ['unexpected']) {
        my ($success, $out) = run_cli(@$args, '--json');
        ok(!$success && !length($out), "no result for @$args");
    }
    open STDERR, '>&', $saved or die $!;
    seek $errors, 0, 0 or die $!;
    local $/;
    like(scalar <$errors>, qr/Set NOSTR_BENCH_PG_DSN/, 'explain how to enable PostgreSQL');
}

require StoreBench;
subtest 'one-sample reports survive operations shorter than a clock tick' => sub {
    no warnings 'redefine';
    local *StoreBench::_now = sub { 1 };
    for my $format ('text', 'json') {
        local @ARGV = (qw(--events 1 --samples 1), ($format eq 'json' ? '--json' : ()));
        my ($output, $error) = ('', '');
        {
            local *STDOUT;
            open STDOUT, '>', \$output or die $!;
            do $script;
            $error = $@;
        }
        is($error, '', "complete $format report with a coarse clock") or next;
        if ($format eq 'json') {
            my $lookup = JSON::decode_json($output)->{runs}[0]{metrics}{lookup};
            is($lookup->{seconds}, 0, 'retain the measured interval');
            ok(exists $lookup->{per_second} && !defined $lookup->{per_second}, 'unresolved rate is null');
        } else {
            like($output, qr/^lookup\s+1\s+operations\s+n\/a\s/m, 'no invented throughput');
        }
    }
    eval { StoreBench::_summary([-1], 1, 'operations') };
    ok($@, 'still reject backwards time');
};
my $summary = StoreBench::_summary([0.004, 0.001, 0.003, 0.002], 20);
is($summary->{p50_ms}, 2, 'nearest rank median');
is($summary->{p95_ms}, 4, 'nearest rank tail');
is(int($summary->{per_second} + 0.5), 2000, 'total units divided by total time');
{
    no warnings 'redefine';
    my $query = Net::Nostr::RelayStore->can('query');
    local *Net::Nostr::RelayStore::query = sub { [reverse @{$query->(@_)}] };
    eval { StoreBench::_run('memory', {events => 73, batch_size => 16, seed => 42, samples => 1}) };
    like($@, qr/mismatch/, 'fail closed on reordered results');
}

for my $bound (qw(since until both exclusive_since exclusive_until)) {
    no warnings 'redefine';
    my $query = Net::Nostr::RelayStore->can('query');
    local *Net::Nostr::RelayStore::query = sub {
        my ($store, $filters) = @_;
        if (defined $filters->[0]->since) {
            my $args = $filters->[0]->_copy_args;
            delete $args->{since} if $bound eq 'since' || $bound eq 'both';
            delete $args->{until} if $bound eq 'until' || $bound eq 'both';
            $args->{since}++ if $bound eq 'exclusive_since';
            $args->{until}-- if $bound eq 'exclusive_until';
            $filters = [Net::Nostr::Filter->new($args)];
        }
        return $query->($store, $filters);
    };
    eval { StoreBench::_run('memory', {events => 73, batch_size => 16, seed => 42, samples => 1}) };
    like($@, qr/time_range query mismatch/, "detect mishandled bounds: $bound");
}

SKIP: {
    skip 'DBD::SQLite unavailable', 1 unless eval { require DBD::SQLite; 1 };
    subtest 'isolated SQLite database' => sub {
        my $dir = tempdir(CLEANUP => 1);
        local $ENV{TMPDIR} = $dir;
        my ($success, $output) = run_cli('--backend', 'sqlite', @options);
        ok($success, 'SQLite ran') or return;
        my $sql = JSON::decode_json($output)->{runs}[0];
        is($sql->{history_sha256}, $memory->{history_sha256}, 'same ordered events as memory');
        cmp_ok($sql->{database_bytes}, '>', 0, 'database size');
        is($sql->{metrics}{concurrent_read}{samples}, 3, 'reader on second connection');
        is($sql->{conflicts}, 3, 'contending writers detected');
        opendir my $dh, $dir or die $!;
        is_deeply([grep { !/^\.\.?$/ } readdir $dh], [], 'temporary files removed');
        closedir $dh;
    };
}

SKIP: {
    skip 'set NOSTR_BENCH_PG_DSN for live comparison', 1 unless $ENV{NOSTR_BENCH_PG_DSN};
    subtest 'isolated PostgreSQL schemas and comparison' => sub {
        require DBI;
        my $db = DBI->connect($ENV{NOSTR_BENCH_PG_DSN}, undef, undef, {RaiseError => 1});
        my $schemas = sub { $db->selectcol_arrayref(
            q{SELECT nspname FROM pg_namespace WHERE nspname LIKE 'nostr_bench_%' ORDER BY 1}) };
        my $before = $schemas->();
        my ($success, $output) = run_cli('--backend', 'all', @options);
        ok($success, 'all backends ran') or return;
        my $runs = JSON::decode_json($output)->{runs};
        is_deeply([map { $_->{backend} } @$runs], [qw(memory sqlite postgres)], 'backend order');
        is_deeply([map { $_->{history_sha256} } @$runs], [($memory->{history_sha256}) x 3],
            'identical history on all stores');
        cmp_ok($runs->[2]{database_bytes}, '>', 0, 'table and index size');
        is($runs->[2]{conflicts}, 3, 'PostgreSQL contention');
        my ($ok, $out) = run_cli('--backend', 'all', @options, '--common-tag');
        ok($ok, 'common tag fixture agrees across all backends');
        if ($ok) {
            my $dense = JSON::decode_json($out)->{runs};
            is_deeply([map { $_->{metrics}{tag_common}{samples} } @$dense],
                [3, 3, 3], 'all workers use the common tag option');
            is($dense->[2]{metrics}{tag_common_vacuumed}{samples}, 3,
                'repeat PostgreSQL common tag scan after vacuum');
            is($dense->[2]{metrics}{tag_repeated_vacuumed}{samples}, 3,
                'repeat PostgreSQL duplicate scan after vacuum');
        }
        eval { StoreBench::_with_store('postgres', sub { die "interrupted\n" }) };
        is($@, "interrupted\n", 'propagate failure');
        is_deeply($schemas->(), $before, 'cleanup on success and failure');
    };
}
done_testing;
