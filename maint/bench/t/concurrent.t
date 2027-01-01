use strictures 2;
use Test::More;
use JSON ();
use File::Spec ();
use File::Temp ();
use IPC::Open2 qw(open2);
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib map { "$FindBin::Bin/../../../dist/Net-Nostr-$_/lib" }
    qw(Core Relay RelayStore-SQLite RelayStore-Postgres);

my $script = "$FindBin::Bin/../concurrent.pl";
ok(-f $script, 'concurrent benchmark exists') or BAIL_OUT('no runner');
sub run_cli {
    open my $fh, '-|', $^X, $script, @_ or die $!;
    local $/;
    my $out = <$fh>;
    my $ok = close $fh;
    return ($ok, $out);
}

{
    local $ENV{NOSTR_BENCH_PG_DSN};
    my $errors = File::Temp->new;
    open my $saved, '>&', \*STDERR or die $!;
    open STDERR, '>&', $errors or die $!;
    for my $args ([qw(--backend postgres)], [qw(--backend all)], [qw(--backend memory)],
        [qw(--workers 0)], ['--workers', '1,,2'], ['--workers', '1,1'], [qw(--workers 65)],
        [qw(--readers -1)], [qw(--readers 65)], [qw(--samples 0)], [qw(--events 1.5)],
        [qw(--seed invalid)], [qw(--sqlite-journal off)], ['--sqlite-journal', 'wal;'],
        [qw(--backend postgres --sqlite-journal wal)], ['unexpected']) {
        my ($ok, $out) = run_cli('--events', 5, '--samples', 1, '--workers', 1, @$args, '--json');
        ok(!$ok && !length($out), "no report for @$args");
    }
    open STDERR, '>&', $saved or die $!;
    seek $errors, 0, 0 or die $!;
    local $/;
    my $messages = <$errors>;
    like($messages, qr/Set NOSTR_BENCH_PG_DSN/, 'explain PostgreSQL setup');
    is(scalar(() = $messages =~ /Invalid sqlite-journal/g), 3, 'reject invalid modes and PostgreSQL-only use');
}

require StoreBench::Concurrent;
subtest 'SQLite durable journal selection' => sub {
    plan skip_all => 'install DBD::SQLite' unless eval { require DBD::SQLite; 1 };
    my $dir = File::Temp->newdir;
    my $target = File::Spec->catfile("$dir", 'test.sqlite');
    require Net::Nostr::RelayStore::SQLite;
    my $db = Net::Nostr::RelayStore::SQLite->new(database => $target)->dbh;
    my $wal = $db->selectrow_array('PRAGMA journal_mode=WAL') eq 'wal';
    my $digest;
    for my $mode ('delete', ($wal ? 'wal' : ())) {
        my ($ok, $out) = run_cli(qw(--backend sqlite --workers 2 --readers 1 --events 12 --samples 3 --json),
            '--sqlite-journal', $mode);
        ok($ok, "run concurrent $mode") or next;
        my $run = JSON::decode_json($out)->{runs}[0];
        is_deeply($run->{durability}, {journal_mode=>$mode, synchronous=>2}, 'reported effective settings');
        $digest //= $run->{history_sha256};
        is($run->{history_sha256}, $digest, 'journal selection preserves final history');
    }
    $db->do('PRAGMA synchronous = OFF');
    my $defaults = StoreBench::Concurrent::_durability($db, {backend=>'sqlite'});
    is($defaults->{synchronous}, 0, 'omitting the option preserves connection settings');
    StoreBench::Concurrent::_durability($db, {backend=>'sqlite', sqlite_journal=>'delete'});
    is($db->selectrow_array('PRAGMA synchronous'), 2, 'explicit selection forces FULL');
    is($db->selectrow_array('PRAGMA journal_mode'), 'delete', 'coordinator set the mode');
    eval { StoreBench::Concurrent::_connect({backend=>'sqlite', target=>$target, sqlite_journal=>'wal'}) };
    like($@, qr/journal mode/, 'worker refuses a mismatched database');
    eval { StoreBench::Concurrent::_connect({backend=>'sqlite', target=>$target, sqlite_journal=>'delete',
        durability=>{journal_mode=>'delete', synchronous=>0}}) };
    like($@, qr/durability differs for synchronous/, 'worker checks synchronization against coordinator');
    my $memory = Net::Nostr::RelayStore::SQLite->new(database => ':memory:')->dbh;
    eval { StoreBench::Concurrent::_durability($memory, {backend=>'sqlite', sqlite_journal=>'wal'}) };
    like($@, qr/journal mode/, 'detect silent SQLite fallback');
};

subtest 'retry only a known transient failure, with a finite budget' => sub {
    for my $case (['sqlite','database is locked'], ['postgres','ERROR:  40001: serialization failure'],
                  ['postgres','ERROR:  40P01: deadlock'], ['postgres','ERROR:  55P03: lock timeout']) {
        my ($driver,$error) = @$case;
        my %stats;
        my $attempts = 0;
        my $result = StoreBench::Concurrent::_retry($driver, \%stats, sub {
            die "$error\n" if !$attempts++;
            return 0;
        }, 1);
        is($result, 0, 'false success returned');
        is($attempts, 2, 'retried once');
        is($stats{retries}, 1, 'record retry');
        is($stats{conflicts}, 1, 'record conflict');
        eval { StoreBench::Concurrent::_retry($driver, \%stats, sub { die "$error\n" }, 0) };
        like($@, qr/\Q$error\E/, 'exhaustion surfaces failure');
        is($stats{retries}, 1, 'no phantom retry');
    }
    my $n = 0;
    eval { StoreBench::Concurrent::_retry('postgres', {}, sub { $n++; die "lost commit response\n" }, 2) };
    is($@, "lost commit response\n", 'unknown outcome propagates');
    is($n, 1, 'never replay uncertain commit');
    {
        no warnings 'redefine';
        local *Time::HiRes::sleep = sub {};
        my $tries = 0;
        my $result = eval { StoreBench::Concurrent::_retry('sqlite', {}, sub {
            die "database is locked\n" if $tries++ < 33;
            return 'committed';
        }) };
        is($result, 'committed', 'default budget handles sustained lock contention');
    }
    my $changed = "database changed during cursor scan\n";
    for my $reading (0, 1) {
        my $calls = 0;
        my $value = eval { StoreBench::Concurrent::_retry('sqlite', {}, sub {
            die $changed unless $calls++;
            return 'fresh';
        }, 1, $reading) };
        is($reading ? $value : $@, $reading ? 'fresh' : $changed, 'only restart invalidated reads');
    }
};

subtest 'aggregate uses writer wall time and excludes idle reads' => sub {
    my $stats = StoreBench::Concurrent::_aggregate([
        {start=>1, end=>4, latency=>[1,2], conflicts=>1, retries=>1, retried=>1},
        {start=>2, end=>5, latency=>[1,2], conflicts=>0, retries=>0, retried=>0},
    ], [{reads=>[[0,0.1,1],[2,0.05,2],[3,0.1],[5,0.2,3]]}]);
    is($stats->{writes}{per_second}, 1, 'four commits in four elapsed seconds');
    is($stats->{writes}{p95_ms}, 2000, 'pooled writer latencies');
    is($stats->{writes}{attempts}, 5, 'include aborted attempts');
    is($stats->{writes}{retry_rate}, 0.25, 'fraction of logical writes retried');
    is($stats->{writes}{conflict_rate}, 0.2, 'fraction of attempts that conflicted');
    is($stats->{reads}{samples}, 2, 'reads started while writers active');
    is($stats->{reads}{p95_ms}, 100, 'pooled read tail');
    is($stats->{reads}{retries}, 2, 'exclude retries before and after writer interval');
    is($stats->{reads}{retry_rate}, 0.5, 'count read retried twice only once');
    my $idle = StoreBench::Concurrent::_aggregate([
        {start=>1, end=>2, latency=>[1], conflicts=>0, retries=>0, retried=>0},
    ], [{reads=>[[0,0.1],[2,0.1]]}]);
    is_deeply($idle->{reads}, {samples=>0}, 'no invented latency if no read starts during writing');
};

subtest 'worker failure stops the phase and reaps the other children' => sub {
    my $stub = File::Temp->new;
    print {$stub} <<'WORKER';
use JSON ();
$| = 1;
my $cfg = JSON::decode_json(scalar <STDIN>);
exit 1 if $cfg->{phase} eq 'setup' && $cfg->{id} == 1;
print "ready\n";
exit 0 unless <STDIN>;
exit 1 if $cfg->{id} == 1;
WORKER
    close $stub or die $!;
    for my $phase (qw(setup insert)) {
        eval { StoreBench::Concurrent::_phase({phase=>$phase, workers=>1, readers=>1}, "$stub") };
        like($@, qr/worker .*failed/, "propagate $phase failure");
        is(waitpid(-1, 0), -1, 'no workers left');
    }
};

subtest 'each deletion target needs exactly one successful writer' => sub {
    my $stub = File::Temp->new;
    print {$stub} <<'WORKER';
use JSON ();
$| = 1;
my $cfg = JSON::decode_json(scalar <STDIN>);
print "ready\n";
exit 0 unless <STDIN>;
my $counts = $cfg->{reports}[$cfg->{id} - 1];
print JSON::encode_json({start=>1, end=>3, latency=>[1,1], retries=>0, retried=>0,
    conflicts=>0, deleted=>1, deletions=>$counts}), "\n";
WORKER
    close $stub or die $!;
    my $phase = sub {
        StoreBench::Concurrent::_phase({workers=>2, readers=>0, phase=>'race',
            samples=>2, reports=>[@_]}, "$stub");
    };
    is($phase->([1,0], [0,1])->{deleted}, 2, 'different winners for different targets');
    for my $reports ([[1,0],[1,0]], [[2,0],[-1,1]], [[0,1],[0,0]], [[1,0],[0]]) {
        eval { $phase->(@$reports) };
        like($@, qr/deletion/, 'reject duplicate, invalid or missing per-target counts');
    }
};

sub hold_gate {
    my ($dir) = @_;
    my $gate = File::Spec->catfile("$dir", 'running');
    my $pid = open2(my $from, my $to, $^X, '-e', <<'HOLDER', $gate);
use Fcntl qw(:flock);
use POSIX ();
open my $gate, '>', shift or die $!;
flock($gate, LOCK_EX) or die $!;
$| = 1;
print "ready\n";
scalar <STDIN>;
POSIX::_exit(0);
HOLDER
    is(scalar <$from>, "ready\n", 'coordinator owns the lock');
    return ($gate, sub {
        close $to or die $!;
        waitpid($pid, 0);
    });
}

subtest 'workers stop when the coordinator exits without cleaning up' => sub {
    my $dir = File::Temp->newdir;
    my ($gate, $stop) = hold_gate($dir);
    my $cfg = {phase=>'insert', backend=>'sqlite', gate=>$gate, seed=>8};
    my $first = StoreBench::Concurrent::_event($cfg, 1, 1, 1);
    $cfg->{timeline} = [$first->id];
    my $calls = 0;
    no warnings 'redefine';
    local *Net::Nostr::RelayStore::query = sub {
        die "orphan kept reading\n" if ++$calls > 2;
        $stop->() if $calls == 2;
        return [$first];
    };
    my $read = StoreBench::Concurrent::_reader($cfg, Net::Nostr::RelayStore->new);
    my $write = StoreBench::Concurrent::_writer({%$cfg, samples=>2}, Net::Nostr::RelayStore->new, 1);
    eval { $read->() };
    is($@, '', 'no further queries after coordinator exit');
    is($calls, 2, 'warmup and one active read');
    ok(-f $gate, 'stale file still exists');
    $stop->() if $calls < 2;
    eval { $write->() };
    like($@, qr/coordinator stopped/, 'writer abandons outstanding work');
};

subtest 'reader warms up, retries a full query, and reports only timed reads' => sub {
    my $dir = File::Temp->newdir;
    my ($gate, $stop) = hold_gate($dir);
    my $cfg = {phase=>'insert', backend=>'sqlite', gate=>$gate, seed=>8};
    my $store = Net::Nostr::RelayStore->new;
    my $first = StoreBench::Concurrent::_event($cfg, 1, 1, 1);
    $store->store($first);
    $cfg->{timeline} = [$first->id];
    my $query = $store->can('query');
    my $calls = 0;
    no warnings 'redefine';
    local *Net::Nostr::RelayStore::query = sub {
        ++$calls;
        die "database changed during cursor scan\n" if $calls == 2;
        $stop->() if $calls == 3;
        die "reader did not stop\n" if $calls > 3;
        return $query->(@_);
    };
    my $read = StoreBench::Concurrent::_reader($cfg, $store);
    is($calls, 1, 'one untimed warmup');
    my $report = $read->();
    is($calls, 3, 'invalidated read restarted');
    is(scalar @{$report->{reads}}, 1, 'one logical read');
    is($report->{reads}[0][2], 1, 'retry attached to timed read');
};

subtest 'insert readers require the full fixture page and retain visible notes' => sub {
    my $cfg = {phase=>'insert', backend=>'sqlite', seed=>42};
    my $store = Net::Nostr::RelayStore->new;
    my (undef, undef, $expected) = StoreBench::_load($store, {%$cfg, events=>100, batch_size=>100}, undef);
    $cfg->{timeline} = $expected->{kind};
    my $page = $store->query([Net::Nostr::Filter->new(kinds=>[1], limit=>20)]);
    is(scalar @$page, 20, 'full warmup available');
    {
        no warnings 'redefine';
        local *Net::Nostr::RelayStore::query = sub { [$page->[0]] };
        eval { StoreBench::Concurrent::_reader($cfg, $store) };
        like($@, qr/timeline warmup/, 'reject truncated warmup');
    }
    my %last;
    StoreBench::Concurrent::_check_read('insert', $page, \%last);
    eval { StoreBench::Concurrent::_check_read('insert', [$page->[0]], \%last) };
    like($@, qr/timeline snapshot/, 'reject a single result after a full page');

    my %short;
    StoreBench::Concurrent::_check_read('insert', [$page->[2]], \%short);
    StoreBench::Concurrent::_check_read('insert', [@$page[1,2]], \%short);
    eval { StoreBench::Concurrent::_check_read('insert', [@$page[0,1]], \%short) };
    like($@, qr/timeline snapshot/, 'a short page cannot lose a note as it grows');
    StoreBench::Concurrent::_check_read('insert', $page, \%short);
    my $new = StoreBench::Concurrent::_event($cfg, 1, 1, 1);
    StoreBench::Concurrent::_check_read('insert', [$new, @$page[0..18]], \%short);
    pass('a new insertion may displace the oldest note at the limit');
};

subtest 'reader catches duplicate, missing and regressing versions' => sub {
    my $event = sub {
        Net::Nostr::Event->new(pubkey => 'a' x 64, kind => $_[0], created_at => $_[1],
            content => "v$_[1]", tags => [['d','item']]);
    };
    my ($note, $article, $old) = ($event->(0, 5), $event->(30023, 5), $event->(0, 4));
    my %last;
    eval { StoreBench::Concurrent::_check_read('race', [$old, $article], {}) };
    like($@, qr/snapshot/, 'reject torn snapshot even on first read');
    StoreBench::Concurrent::_check_read('race', [$note, $article], \%last);
    for my $bad ([$note], [$note,$note], [$old,$article]) {
        eval { StoreBench::Concurrent::_check_read('race', $bad, \%last) };
        like($@, qr/snapshot/, 'invalid coordinate snapshot rejected');
    }
    for my $bad ([], [$note, $note], [$old, $note]) {
        eval { StoreBench::Concurrent::_check_read('insert', $bad, {}) };
        like($@, qr/snapshot/, 'invalid timeline rejected');
    }
};

subtest 'compare ordered history with the expected winners and backfill' => sub {
    my $cfg = {events=>1, workers=>2, samples=>1, seed=>8};
    my @inserts = map { StoreBench::Concurrent::_event($cfg, 1, $_, 1) } 1, 2;
    my @winners = map { my $kind = $_;
        (sort { $a->id cmp $b->id } map { StoreBench::Concurrent::_event($cfg, $kind, $_, 1) } 1, 2)[0]
    } (0, 30023);
    my $original = StoreBench::_fixture(8, 0);
    my $digest = Digest::SHA::sha256_hex($original->id);
    my @rows = ((sort { $a->id cmp $b->id } @inserts, @winners), $original);
    my $store = Net::Nostr::RelayStore->new;
    $store->store($_) for @rows;
    my ($count) = StoreBench::Concurrent::_verify($store, $cfg, $digest);
    is($count, 5, 'two winners, two inserts, one original');
    eval { StoreBench::Concurrent::_verify($store, $cfg, 'wrong') };
    like($@, qr/history mismatch/, 'reject modified baseline');
    {
        no warnings 'redefine';
        local *Net::Nostr::RelayStore::history_cursor = sub {
            my @wrong = @rows[1,0,2,3,4];
            return sub { shift @wrong };
        };
        eval { StoreBench::Concurrent::_verify($store, $cfg, $digest) };
        like($@, qr/history mismatch/, 'reject incorrect tie ordering');
    }
    $store->delete_by_id($winners[0]->id);
    $store->store(StoreBench::Concurrent::_event($cfg, 0, 0, 0));
    eval { StoreBench::Concurrent::_verify($store, $cfg, $digest) };
    like($@, qr/unexpected retained event/, 'reject stale replacement even when count matches');
};

my @options = (qw(--events 37 --samples 12 --seed 8 --workers), '1,2', qw(--readers 1 --json));
my %fingerprints;
for my $backend (qw(sqlite postgres)) {
    subtest "$backend concurrent workload" => sub {
        plan skip_all => 'install DBD::SQLite' if $backend eq 'sqlite' && !eval { require DBD::SQLite; 1 };
        plan skip_all => 'set NOSTR_BENCH_PG_DSN' if $backend eq 'postgres' && !$ENV{NOSTR_BENCH_PG_DSN};
        my ($ok,$out) = run_cli('--backend', $backend, @options);
        ok($ok, 'run live workers') or return;
        my $doc = JSON::decode_json($out);
        is_deeply([map { $_->{workers} } @{$doc->{runs}}], [1,2], 'independent scales');
        for my $run (@{$doc->{runs}}) {
            my $w = $run->{workers};
            is($run->{backend}, $backend, 'reported backend');
            is($run->{readers}, 1, 'reader alongside writers');
            my @settings = $backend eq 'sqlite' ? qw(journal_mode synchronous)
                : qw(fsync full_page_writes synchronous_commit);
            is_deeply([sort keys %{$run->{durability}}], \@settings, 'record database durability defaults');
            for my $phase (qw(insert race)) {
                my $m = $run->{$phase};
                is($m->{writes}{samples}, $w * 12, "$phase committed workload");
                cmp_ok($m->{writes}{per_second}, '>', 0, 'aggregate throughput');
                is($m->{writes}{attempts}, $m->{writes}{samples} + $m->{writes}{retries}, 'retry accounting');
                is($m->{writes}{conflicts}, $m->{writes}{retries}, 'all conflicts resolved');
                if ($m->{reads}{samples}) {
                    cmp_ok($m->{reads}{p95_ms}, '>=', $m->{reads}{p50_ms}, 'read latency percentiles');
                } else {
                    is_deeply($m->{reads}, {samples=>0}, 'short write window with no overlapping reads');
                }
            }
            is($run->{deleted}, 12, 'each shared target removed once');
            is($run->{count}, 37 + 12*$w + 2, 'background, all inserts and both winners');
            like($run->{history_sha256}, qr/\A[0-9a-f]{64}\z/, 'verified final history');
            $fingerprints{$w} //= $run->{history_sha256};
            is($run->{history_sha256},$fingerprints{$w},'deterministic across backends');
        }
        my ($solo,$text) = run_cli('--backend',$backend,qw(--events 1 --samples 2 --workers 1 --readers 0));
        ok($solo && $text =~ /$backend/ && $text =~ /race/ && $text =~ /retry/ && $text =~ /n\/a/,
            'human writer-only baseline');
        like($text, qr/reads\s+read_p50.*read_retry_pct/, 'human report includes read sample count and retry percentage');
    };
}
done_testing;
