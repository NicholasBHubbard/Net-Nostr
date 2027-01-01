package StoreBench::Concurrent;
use strictures 2;
use Digest::SHA qw(sha256_hex);
use File::Spec ();
use File::Temp ();
use IPC::Open2 qw(open2);
use JSON ();
use List::Util qw(min max sum);
use Time::HiRes ();
use StoreBench ();

my $json = JSON->new->ascii;

# Only retry after a known transient failure. A disconnected client may
# already have committed, so an ambiguous outcome must fail the whole run.
sub _retry {
    my ($backend, $stats, $code, $budget, $reading) = @_;
    $budget //= 128;
    for my $attempt (0 .. $budget) {
        my $value = eval { $code->() };
        my $error = $@;
        return $value unless $error;
        my $transient = $backend eq 'sqlite'
            ? ($error =~ /database is locked/ || ($reading && $error =~ /database changed during cursor scan/))
            : $error =~ /\b(?:40001|40P01|55P03):/;
        die $error unless $transient;
        $stats->{conflicts}++;
        die $error if $attempt == $budget;
        $stats->{retries}++;
        $stats->{retried}++ unless $attempt;
        Time::HiRes::sleep(rand(0.001 * 2 ** min($attempt, 5)));
    }
}

sub _metrics {
    my ($times, $seconds, $conflicts, $retries, $retried) = @_;
    my $n = @$times;
    return {samples => 0} unless $n;
    my $m = StoreBench::_summary($times, $n, 'operations');
    # Overlapping calls contribute individual latencies but share elapsed time.
    $m->{seconds} = $seconds;
    $m->{per_second} = $n / $seconds;
    $m->{attempts} = $n + $retries;
    $m->{conflicts} = $conflicts;
    $m->{retries} = $retries;
    $m->{retried} = $retried;
    $m->{conflict_rate} = $conflicts / $m->{attempts};
    $m->{retry_rate} = $retried / $n;
    return $m;
}

sub _aggregate {
    my ($writers, $readers) = @_;
    my $start = min(map { $_->{start} } @$writers);
    my $end = max(map { $_->{end} } @$writers);
    my $elapsed = $end - $start;
    die "Invalid writer interval\n" unless $elapsed > 0;
    my @writes = map { @{$_->{latency}} } @$writers;
    my @totals;
    for my $key (qw(conflicts retries retried)) {
        push @totals, sum(map { $_->{$key} } @$writers);
    }
    my (@reads, $retry_count, $retried);
    $retry_count = $retried = 0;
    for my $reader (@$readers) {
        for my $sample (@{$reader->{reads}}) {
            next if $sample->[0] < $start || $sample->[0] >= $end;
            push @reads, $sample->[1];
            $retry_count += $sample->[2] // 0;
            $retried++ if $sample->[2];
        }
    }
    return {
        writes => _metrics(\@writes, $elapsed, @totals),
        reads => _metrics(\@reads, $elapsed, $retry_count, $retry_count, $retried),
    };
}

# All benchmark writes sort ahead of the deterministic backfill.
sub _event {
    my ($cfg, $kind, $worker, $step) = @_;
    my $author = $kind == 1 ? "writer/$worker" : 'shared';
    return Net::Nostr::Event->new(
        pubkey => sha256_hex("$cfg->{seed}/$author"),
        kind => $kind, created_at => StoreBench::_LATEST() + 1 + $step,
        content => "$kind/$worker/$step", tags => [['d','item']],
    );
}

sub _newer {
    my ($a, $b) = @_;
    return $a->created_at > $b->created_at
        || ($a->created_at == $b->created_at && $a->id lt $b->id);
}

# The caller starts a fresh transaction on every attempt. A losing
# proposal still participates in the race to delete the shared note.
sub _race {
    my ($store, $note, $article, $target) = @_;
    my $pk = $note->pubkey;
    return $store->with_transaction(sub {
        for my $next ($note, $article) {
            my $old = $next->kind == 0 ? $store->find_replaceable($pk, 0)
                : $store->find_addressable($pk, 30023, 'item');
            die "missing incumbent\n" unless $old;
            next unless _newer($next, $old);
            $store->delete_by_id($old->id) or die "replacement delete failed\n";
            $store->store($next) or die "replacement insert failed\n";
        }
        return $store->delete_matching($pk, [$target->id], [], 0);
    });
}

sub _check_read {
    my ($phase, $rows, $last) = @_;
    if ($phase eq 'insert') {
        die "empty timeline snapshot\n" unless @$rows && @$rows <= 20;
        for my $i (0 .. $#$rows) {
            die "invalid timeline snapshot\n" if $rows->[$i]->kind != 1
                || ($i && !_newer($rows->[$i-1], $rows->[$i]));
        }
        die "timeline snapshot regressed\n" if $last->{1} && _newer($last->{1}, $rows->[0]);
        $last->{1} = $rows->[0];
    } else {
        my %current = map { $_->kind => $_ } @$rows;
        die "invalid coordinate snapshot\n"
            unless @$rows == 2 && $current{0} && $current{30023}
                && $current{30023}->d_tag eq 'item'
                && $current{0}->pubkey eq $current{30023}->pubkey
                && $current{0}->created_at == $current{30023}->created_at;
        for my $kind (0, 30023) {
            die "coordinate snapshot regressed\n"
                if $last->{$kind} && _newer($last->{$kind}, $current{$kind});
        }
        %$last = %current;
    }
}

# Only the coordinator switches SQLite journal mode. Synchronization is
# connection-local, so configure it on each worker before timing starts.
sub _durability {
    my ($db, $cfg, $worker) = @_;
    if ($cfg->{backend} eq 'postgres') {
        return { map { $_ => scalar $db->selectrow_array("SHOW $_") }
            qw(fsync full_page_writes synchronous_commit) };
    }
    my $mode = $cfg->{sqlite_journal};
    if (defined $mode) {
        $db->selectrow_array($mode eq 'wal' ? 'PRAGMA journal_mode=WAL' : 'PRAGMA journal_mode=DELETE')
            unless $worker;
        $db->do('PRAGMA synchronous=FULL');
    }
    my $actual = $db->selectrow_array('PRAGMA journal_mode');
    my $sync = $db->selectrow_array('PRAGMA synchronous');
    die "SQLite journal mode $mode unavailable (got $actual)\n" if defined $mode && $actual ne $mode;
    die "SQLite synchronous FULL unavailable\n" if defined $mode && $sync != 2;
    return {journal_mode => $actual, synchronous => 0 + $sync};
}

sub _connect {
    my ($cfg) = @_;
    my $store;
    if ($cfg->{backend} eq 'sqlite') {
        require Net::Nostr::RelayStore::SQLite;
        $store = Net::Nostr::RelayStore::SQLite->new(database => $cfg->{target});
        $store->dbh->sqlite_busy_timeout(30_000);
    } else {
        require Net::Nostr::RelayStore::Postgres;
        my $db = StoreBench::_pg();
        $db->do('SET search_path TO ' . $db->quote_identifier($cfg->{target}));
        $db->do("SET statement_timeout TO '30s'");
        $db->{pg_errorlevel} = 2; # include SQLSTATE even after rollback
        $store = Net::Nostr::RelayStore::Postgres->new(dbh => $db);
    }
    my $settings = _durability($store->dbh, $cfg, 1);
    for my $key (keys %$settings) {
        die "worker durability differs for $key\n" unless $settings->{$key} eq $cfg->{durability}{$key};
    }
    $store->deploy_schema;
    if ($cfg->{backend} eq 'sqlite') {
        $store->dbh->sqlite_busy_timeout(5);
    } else {
        $store->dbh->do("SET lock_timeout TO '100ms'");
    }
    return $store;
}

sub _writer {
    my ($cfg, $store, $id) = @_;
    my $insert = $cfg->{phase} eq 'insert';
    my @jobs;
    for my $step (1 .. $cfg->{samples}) {
        if ($insert) {
            my $row = _event($cfg, 1, $id, $step);
            push @jobs, sub { $store->store($row) or die "insert failed\n"; return 0 };
        } else {
            my @events = (_event($cfg, 0, $id, $step), _event($cfg, 30023, $id, $step),
                          _event($cfg, 7, 0, $step));
            push @jobs, sub { _race($store, @events) };
        }
    }
    return sub {
        my %stats = (deleted => 0, retries => 0, conflicts => 0, retried => 0);
        $stats{start} = StoreBench::_now();
        for my $job (@jobs) {
            my $start = StoreBench::_now();
            $stats{deleted} += _retry($cfg->{backend}, \%stats, $job);
            push @{$stats{latency}}, StoreBench::_now() - $start;
        }
        $stats{end} = StoreBench::_now();
        return \%stats;
    };
}

sub _reader {
    my ($cfg, $store) = @_;
    my $filter = $cfg->{phase} eq 'insert'
        ? Net::Nostr::Filter->new(kinds => [1], limit => 20)
        : Net::Nostr::Filter->new(kinds => [0, 30023]);
    my $read = sub { $store->query([$filter]) };
    my %last;
    _check_read($cfg->{phase}, _retry($cfg->{backend}, {}, $read, undef, 1), \%last);
    return sub {
        my @reads;
        my $done = File::Spec->catfile($cfg->{dir}, 'done');
        while (!-e $done) {
            die "benchmark coordinator stopped\n" unless -d $cfg->{dir};
            my %stats;
            my $start = StoreBench::_now();
            my $rows = _retry($cfg->{backend}, \%stats, $read, undef, 1);
            push @reads, [$start, StoreBench::_now() - $start, $stats{retries} // 0];
            _check_read($cfg->{phase}, $rows, \%last);
        }
        return {reads => \@reads};
    };
}

sub _worker {
    $| = 1;
    my $cfg = $json->decode(scalar <STDIN>);
    my $store = _connect($cfg);
    my $job = $cfg->{id} <= $cfg->{workers}
        ? _writer($cfg, $store, $cfg->{id}) : _reader($cfg, $store);
    print "ready\n";
    my $go = <STDIN>;
    return unless defined $go && $go eq "go\n";
    print $json->encode($job->()), "\n";
}

# Use fresh interpreters so DBI handles never cross the process boundary.
# Each child acknowledges setup before the parent releases the group.
sub _phase {
    my ($cfg, $script) = @_;
    my $dir = File::Temp->newdir;
    my $done = File::Spec->catfile("$dir", 'done');
    my (@children, @writers, @readers);
    local $SIG{PIPE} = 'IGNORE' unless $^O eq 'MSWin32';
    my $ok = eval {
        for my $id (1 .. $cfg->{workers} + $cfg->{readers}) {
            my $pid = open2(my $from, my $to, $^X, $script, '--worker');
            push @children, {pid => $pid, from => $from, to => $to};
            print {$to} $json->encode({%$cfg, dir => "$dir", id => $id}), "\n" or die $!;
        }
        for my $child (@children) {
            my $from = $child->{from};
            die "worker setup failed\n" unless (readline($from) // '') eq "ready\n";
        }
        for my $child (reverse @children) {
            my $to = delete $child->{to};
            print {$to} "go\n" or die $!;
            close $to or die $!;
        }
        for my $i (0 .. $#children) {
            if ($i == $cfg->{workers}) {
                open my $stop, '>', $done or die $!;
                close $stop or die $!;
            }
            my $child = $children[$i];
            my $from = delete $child->{from};
            my $line = <$from>;
            close $from;
            my $pid = delete $child->{pid};
            die "worker $pid failed during $cfg->{phase}\n"
                unless waitpid($pid, 0) == $pid && $? == 0 && defined $line;
            my $result = $json->decode($line);
            if ($i < $cfg->{workers}) {
                die "incomplete writer\n" unless @{$result->{latency}} == $cfg->{samples};
                push @writers, $result;
            } else {
                push @readers, $result;
            }
        }
        1;
    };
    unless ($ok) {
        my $error = $@;
        # Unblock readers, workers waiting for start, and blocked pipe writes
        # before reaping children and allowing schema cleanup.
        if (open my $stop, '>', $done) { close $stop }
        for my $child (@children) {
            close $child->{to} if $child->{to};
            close $child->{from} if $child->{from};
        }
        waitpid($_->{pid}, 0) for grep { $_->{pid} } @children;
        die $error;
    }
    my $stats = _aggregate(\@writers, \@readers);
    $stats->{deleted} = sum(map { $_->{deleted} } @writers);
    return $stats;
}

sub _verify {
    my ($store, $cfg, $baseline) = @_;
    my %pending;
    for my $id (1 .. $cfg->{workers}) {
        for my $step (1 .. $cfg->{samples}) {
            $pending{_event($cfg, 1, $id, $step)->id} = 1;
        }
    }
    for my $kind (0, 30023) {
        # The last round has the greatest timestamp. Break ties by ID,
        # independently of commit order and the writer's comparison code.
        my ($winner) = sort map { _event($cfg, $kind, $_, $cfg->{samples})->id } 1 .. $cfg->{workers};
        $pending{$winner} = 1;
    }
    my $expected = $cfg->{events} + keys %pending;
    die "final size mismatch\n" unless $store->event_count == $expected;
    my $digest = Digest::SHA->new(256);
    my $original = Digest::SHA->new(256);
    my $next = $store->history_cursor(Net::Nostr::Filter->new);
    my $n = 0;
    my $prev;
    while (my $event = $next->()) {
        die "final history mismatch: out of order\n" if $prev && !_newer($prev, $event);
        $prev = $event;
        $digest->add($event->id);
        $n++;
        if ($event->created_at > StoreBench::_LATEST()) {
            die "unexpected retained event\n" unless delete $pending{$event->id};
        } else {
            $original->add($event->id);
        }
    }
    die "final history mismatch\n" if %pending || $n != $expected || $original->hexdigest ne $baseline;
    return ($n, $digest->hexdigest);
}

sub _run {
    my ($backend, $cfg, $script) = @_;
    return StoreBench::_with_store($backend, sub {
        my ($store, undef, $target) = @_;
        my %report = (backend => $backend, workers => $cfg->{workers}, readers => $cfg->{readers});
        my %pool = (%$cfg, backend => $backend, target => $target);
        $pool{durability} = $report{durability} = _durability($store->dbh, \%pool);
        my @fixture = StoreBench::_load($store, {%$cfg, batch_size => 100}, undef);
        StoreBench::_size($backend, $store, \%report);
        $report{insert} = _phase({%pool, phase => 'insert'}, $script);
        $store->with_transaction(sub {
            for my $kind (0, 30023) {
                $store->store(_event($cfg, $kind, 0, 0)) or die "incumbent setup failed\n";
            }
            for my $step (1 .. $cfg->{samples}) {
                $store->store(_event($cfg, 7, 0, $step)) or die "deletion setup failed\n";
            }
        });
        $report{race} = _phase({%pool, phase => 'race'}, $script);
        $report{deleted} = $report{race}{deleted};
        die "shared deletion count mismatch\n" unless $report{deleted} == $cfg->{samples};
        @report{qw(count history_sha256)} = _verify($store, $cfg, $fixture[-1]);
        return \%report;
    });
}

1;
