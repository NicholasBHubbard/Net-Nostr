#!/usr/bin/env perl
use strictures 2;
use FindBin;
use lib "$FindBin::Bin/lib";
use lib map { "$FindBin::Bin/../../dist/Net-Nostr-$_/lib" }
    qw(Core Relay RelayStore-SQLite RelayStore-Postgres);
use Getopt::Long qw(GetOptions);
use JSON ();
use StoreBench::Concurrent ();

if (@ARGV == 1 && $ARGV[0] eq '--worker') {
    StoreBench::Concurrent::_worker();
    exit 0;
}

my $usage = <<'HELP';
Usage: perl maint/bench/concurrent.pl [options]
  --backend sqlite|postgres|all  (default sqlite)
  --sqlite-journal delete|wal    use FULL synchronization with this journal
  --workers 1,2,4,8,16           writer counts, 1 to 64
  --readers N                    continuous readers, 0 to 64 (default 1)
  --events N                     baseline events (default 1000)
  --samples N                    transactions per writer per phase (default 100)
  --seed N                       fixture seed (default 42)
  --json                         machine-readable output
PostgreSQL requires NOSTR_BENCH_PG_DSN for a disposable database.
HELP

my ($backend, $workers, $json, $help) = ('sqlite', '1,2,4,8,16', 0, 0);
my $journal;
my %config = (events => 1000, samples => 100, seed => 42, readers => 1);
Getopt::Long::Configure(qw(no_auto_abbrev no_ignore_case));
GetOptions('backend=s' => \$backend, 'workers=s' => \$workers,
    'sqlite-journal=s' => \$journal,
    'json' => \$json, 'help' => \$help,
    map { ("$_=s" => \$config{$_}) } keys %config) or die $usage;
if ($help) { print $usage; exit 0 }
die $usage if @ARGV || $backend !~ /\A(?:sqlite|postgres|all)\z/;
die "Invalid sqlite-journal (choose delete or wal for a SQLite run)\n"
    if defined $journal && ($backend eq 'postgres' || $journal !~ /\A(?:delete|wal)\z/);
die "Set NOSTR_BENCH_PG_DSN to a PostgreSQL test database\n"
    if $backend ne 'sqlite' && ($ENV{NOSTR_BENCH_PG_DSN} // '') !~ /\Adbi:Pg:/;
for my $key (keys %config) {
    my $v = $config{$key};
    die "Invalid $key\n" unless $v =~ /\A[0-9]+\z/
        && $v <= ($key eq 'readers' ? 64 : 2147483647)
        && ($v > 0 || $key eq 'readers' || $key eq 'seed');
    $config{$key} = 0 + $v;
}
my @counts = split /,/, $workers, -1;
my %seen;
die "Invalid workers\n" unless @counts;
for my $n (@counts) {
    die "Invalid workers\n" unless $n =~ /\A[1-9][0-9]?\z/ && $n <= 64 && !$seen{$n}++;
    $n = 0 + $n;
}
my @runs;
$config{sqlite_journal} = $journal if defined $journal;
for my $name ($backend eq 'all' ? qw(sqlite postgres) : ($backend)) {
    for my $n (@counts) {
        push @runs, StoreBench::Concurrent::_run($name, {%config, workers => $n}, $0);
    }
}

if ($json) {
    print JSON->new->canonical->pretty->encode({
        version => 1, perl => "$^V", os => $^O, %config, runs => \@runs,
    });
} else {
    print "$config{events} baseline events, $config{samples} transactions per writer per phase\n";
    print "SQLite journal $journal, synchronous FULL\n" if defined $journal;
    printf "%-10s %7s %7s %-7s %10s %10s %10s %15s %8s %10s %10s %14s\n",
        qw(backend writers readers phase commits/s write_p95 conflicts write_retry_pct reads read_p50 read_p95 read_retry_pct);
    for my $run (@runs) {
        for my $phase (qw(insert race)) {
            my ($w, $r) = @{$run->{$phase}}{qw(writes reads)};
            printf "%-10s %7d %7d %-7s %10.1f %10.3f %10d %15.2f %8d %10s %10s %14s\n",
                @{$run}{qw(backend workers readers)}, $phase, $w->{per_second}, $w->{p95_ms},
                $w->{conflicts}, 100 * $w->{retry_rate}, $r->{samples},
                (map { $r->{samples} ? sprintf('%.3f', $r->{$_}) : 'n/a' } qw(p50_ms p95_ms)),
                $r->{samples} ? sprintf('%.2f', 100 * $r->{retry_rate}) : 'n/a';
        }
    }
    print "Latency in milliseconds. Conflicts count failed write attempts. Retry percentages count operations retried at least once.\n";
}
