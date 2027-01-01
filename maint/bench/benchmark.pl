#!/usr/bin/env perl
use strictures 2;
use FindBin;
use lib "$FindBin::Bin/lib";
use lib map { "$FindBin::Bin/../../dist/Net-Nostr-$_/lib" }
    qw(Core Relay RelayStore-SQLite RelayStore-Postgres);
use Getopt::Long qw(GetOptions);
use JSON ();
use StoreBench ();

my $usage = <<'HELP';
Usage: perl maint/bench/benchmark.pl [options]
  --backend memory|sqlite|postgres|all  (default memory)
  --events N         rows to load (default 1000)
  --batch-size N     rows per transaction (default 100)
  --samples N        repetitions for short operations (default 20)
  --seed N           deterministic dataset seed (default 42)
  --common-tag       add ubiquitous and repeated tag lookups
  --json             print a machine-readable report
PostgreSQL requires NOSTR_BENCH_PG_DSN for a disposable test database.
HELP

my ($backend, $json, $help, $common_tag) = ('memory', 0, 0, 0);
my %config = (events => 1000, batch_size => 100, samples => 20, seed => 42);
Getopt::Long::Configure(qw(no_auto_abbrev no_ignore_case));
GetOptions(
    'backend=s' => \$backend, 'json' => \$json, 'help' => \$help,
    'events=s' => \$config{events}, 'batch-size=s' => \$config{batch_size},
    'samples=s' => \$config{samples}, 'seed=s' => \$config{seed},
    'common-tag' => \$common_tag,
) or die $usage;
if ($help) { print $usage; exit 0 }
die $usage if @ARGV || $backend !~ /\A(?:memory|sqlite|postgres|all)\z/;
for my $key (sort keys %config) {
    my $n = $config{$key};
    die "Invalid $key\n" unless $n =~ /\A[0-9]+\z/ && $n <= 2147483647
        && ($n > 0 || $key eq 'seed');
    $config{$key} = 0 + $n;
}
die "Set NOSTR_BENCH_PG_DSN to a PostgreSQL test database\n"
    if ($backend eq 'postgres' || $backend eq 'all')
    && ($ENV{NOSTR_BENCH_PG_DSN} // '') !~ /\Adbi:Pg:/;

$config{common_tag} = $common_tag;
my $codec = JSON->new->canonical;
my @runs;
if ($backend eq 'all') {
    # Each peak RSS must come from a fresh interpreter.
    for my $name (qw(memory sqlite postgres)) {
        open my $fh, '-|', $^X, $0, '--backend', $name, '--json',
            '--events', $config{events}, '--batch-size', $config{batch_size},
            '--samples', $config{samples}, '--seed', $config{seed},
            ($common_tag ? '--common-tag' : ()) or die $!;
        local $/;
        my $output = <$fh>;
        close $fh or die "$name benchmark failed\n";
        my $run = $codec->decode($output)->{runs}[0];
        die "$name history mismatch\n" if @runs && $run->{history_sha256} ne $runs[0]{history_sha256};
        push @runs, $run;
    }
} else {
    push @runs, StoreBench::_run($backend, \%config);
}

if ($json) {
    # Interpolating the seed into fixture strings can change its JSON type.
    my %numbers = map { $_ => 0 + $config{$_} } keys %config;
    print $codec->pretty->encode({version => 1, perl => "$^V", os => $^O, %numbers, runs => \@runs});
} else {
    print "$config{events} events, seed $config{seed}, batch size $config{batch_size}\n";
    for my $run (@runs) {
        printf "\n%s   peak RSS (KiB) %s   database (bytes) %s\n", $run->{backend},
            $run->{peak_rss_kib} // 'n/a', $run->{database_bytes} // 'n/a';
        printf "%-18s %7s %12s %12s %10s %10s %10s\n",
            qw(operation samples unit units/sec p50_ms p95_ms p99_ms);
        for my $name (sort keys %{$run->{metrics}}) {
            my $m = $run->{metrics}{$name};
            my $rate = defined $m->{per_second} ? sprintf('%.1f', $m->{per_second}) : 'n/a';
            printf "%-18s %7d %12s %12s %10.3f %10.3f %10.3f\n",
                $name, @{$m}{qw(samples unit)}, $rate, @{$m}{qw(p50_ms p95_ms p99_ms)};
        }
    }
}
