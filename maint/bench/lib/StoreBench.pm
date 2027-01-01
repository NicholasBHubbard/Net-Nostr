package StoreBench;
use strictures 2;
use Digest::SHA qw(sha256_hex);
use File::Spec ();
use File::Temp ();
use Time::HiRes ();
use Net::Nostr::Event;
use Net::Nostr::Filter;
use Net::Nostr::RelayStore;

my $clock = eval { Time::HiRes::CLOCK_MONOTONIC() };
sub _now {
    return defined $clock ? Time::HiRes::clock_gettime($clock) : Time::HiRes::time();
}

sub _summary {
    my ($values, $units, $unit) = @_;
    my @sorted = sort { $a <=> $b } @$values;
    die "Missing or negative timing sample\n" unless @sorted && $sorted[0] >= 0;
    my $seconds = 0;
    $seconds += $_ for @sorted;
    return {
        samples => scalar @sorted, seconds => $seconds, units => $units, unit => $unit,
        per_second => $seconds ? $units / $seconds : undef,
        map { ("p${_}_ms" => 1000 * $sorted[int((@sorted * $_ - 1) / 100)]) } (50, 95, 99)
    };
}

sub _pg {
    require DBI;
    my $db = DBI->connect($ENV{NOSTR_BENCH_PG_DSN}, undef, undef,
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $db->do('SET client_min_messages TO WARNING');
    return $db;
}

sub _with_store {
    my ($name, $code) = @_;
    return $code->(Net::Nostr::RelayStore->new) if $name eq 'memory';
    if ($name eq 'sqlite') {
        require Net::Nostr::RelayStore::SQLite;
        my $dir = File::Temp->newdir;
        my $file = File::Spec->catfile("$dir", 'bench.sqlite');
        my $open = sub {
            my $store = Net::Nostr::RelayStore::SQLite->new(database => $file);
            $store->deploy_schema;
            return $store;
        };
        return $code->($open->(), $open->(), $file);
    }
    die "Unknown backend\n" unless $name eq 'postgres';
    require Net::Nostr::RelayStore::Postgres;
    my $db = _pg();
    my $schema = 'nostr_bench_' . $$ . '_' . int(rand(1_000_000_000));
    $db->do("CREATE SCHEMA $schema");
    my $result = eval {
        my @stores;
        for my $conn ($db, _pg()) {
            $conn->do("SET search_path TO $schema");
            my $store = Net::Nostr::RelayStore::Postgres->new(dbh => $conn);
            $store->deploy_schema;
            push @stores, $store;
        }
        $code->(@stores, $schema);
    };
    my $error = $@;
    eval {
        $db->rollback if !$db->{AutoCommit};
        $db->do("DROP SCHEMA $schema CASCADE");
        1;
    } or die "$error" . "Cleanup failed for $schema: $@";
    die $error if $error;
    return $result;
}

sub _size {
    my ($name, $store, $report) = @_;
    return if $name eq 'memory';
    my $db = $store->dbh;
    if ($name eq 'sqlite') {
        $report->{engine} = $db->selectrow_array('SELECT sqlite_version()');
        $report->{driver} = "$DBD::SQLite::VERSION";
        $report->{database_bytes} = $db->selectrow_array('PRAGMA page_size')
            * $db->selectrow_array('PRAGMA page_count');
    } else {
        $report->{engine} = $db->selectrow_array('SHOW server_version');
        $report->{driver} = "$DBD::Pg::VERSION";
        $report->{database_bytes} = 0 + $db->selectrow_array(q{
            SELECT pg_total_relation_size('nostr_events') + pg_total_relation_size('nostr_tags')
                 + pg_total_relation_size('nostr_schema')
        });
    }
}

sub _peak_rss {
    return undef unless $^O eq 'linux';
    open my $fh, '<', '/proc/self/status' or return undef;
    while (<$fh>) { return 0 + $1 if /^VmHWM:\s+(\d+) kB/ }
    return undef;
}

# The input is a backfill, newest first with four events per second.
# Hash the seed and row number instead of relying on platform-specific rand.
use constant _LATEST => 1_700_000_000;
sub _fixture {
    my ($seed, $i, $common_tag) = @_;
    my $hash = sha256_hex("$seed/$i");
    my $author = $i % 11 ? 1 + hex(substr($hash, 0, 4)) % 1023 : 0;
    my $topic = $i % 101 ? 1 + hex(substr($hash, 4, 4)) % 255 : 0;
    my @tags = (['t', "topic$topic"]);
    push @tags, ['t', 'common'], ['t', "row$i"] if $common_tag;
    return Net::Nostr::Event->new(
        pubkey => sha256_hex("$seed/author/$author"),
        created_at => _LATEST - int($i / 4),
        kind => $i % 10 < 7 ? 1 : $i % 2 ? 7 : 4,
        tags => \@tags,
        content => "$i " . ($hash x (1 + hex(substr($hash, 8, 1)) % 6)),
    );
}

sub _measure {
    my ($times, $label, $code) = @_;
    my $start = _now();
    my $value = $code->();
    my $elapsed = _now() - $start;
    push @{$times->{$label}}, $elapsed if $times;
    return $value;
}

sub _load {
    my ($store, $config, $times) = @_;
    my ($n, $size, $seed) = @{$config}{qw(events batch_size seed)};
    my $hot = sha256_hex("$seed/author/0");
    # Keep both boundaries inside the fixture and below the 20-row limit.
    # Very small fixtures may have only one distinct timestamp.
    my $span = int(($n - 1) / 4);
    my $middle = _LATEST - int($span / 2);
    my $radius = $span >= 4 ? 1 : 0;
    my ($since, $until) = ($middle - $radius, $middle + $radius);
    my %filters = (
        author => { authors => [$hot] }, kind => { kinds => [1] },
        tag => { '#t' => ['topic0'] }, time_range => { since => $since, until => $until },
    );
    if ($config->{common_tag}) {
        $filters{tag_common} = { '#t' => ['common'] };
        $filters{tag_repeated} = { '#t' => [('common') x 32] };
    }
    my %queries = map { $_ => [Net::Nostr::Filter->new(%{$filters{$_}}, limit => 20)] } keys %filters;
    $queries{overlap} = [@{$queries{author}}, @{$queries{tag}}];

    my $digest = Digest::SHA->new(256);
    my (@batch, %expected, $point);
    my ($count, $loaded) = (0, 0);
    for (my $base = 0; $base < $n; $base += 4) {
        my $end = $base + 3 < $n ? $base + 3 : $n - 1;
        my @group = map { _fixture($seed, $_, $config->{common_tag}) } $base .. $end;
        # Independent reference, bounded by the query limits. Record each
        # filter's top 20 before taking the union in NIP-01 order.
        for my $e (sort { $a->id cmp $b->id } @group) {
            $point //= $e;
            $digest->add($e->id);
            my %matches = (
                author => $e->pubkey eq $hot, kind => $e->kind == 1,
                tag => $e->_tags->[0][1] eq 'topic0',
                time_range => $e->created_at >= $since && $e->created_at <= $until,
            );
            $count++ if $matches{author} || $matches{tag};
            my $selected = 0;
            for my $name (qw(author kind tag time_range)) {
                next unless $matches{$name} && @{$expected{$name} //= []} < 20;
                push @{$expected{$name}}, $e->id;
                $selected = 1 if $name eq 'author' || $name eq 'tag';
            }
            push @{$expected{overlap}}, $e->id if $selected;
            push @{$expected{tag_common}}, $e->id
                if $config->{common_tag} && @{$expected{tag_common} //= []} < 20;
        }
        for my $e (@group) {
            push @batch, $e;
            $loaded++;
            next if @batch < $size && $loaded < $n;
            _measure($times, 'insert_batch', sub {
                $store->with_transaction(sub {
                    $store->store($_) or die "insert mismatch\n" for @batch;
                });
            });
            @batch = ();
        }
    }
    die "load count mismatch\n" unless $store->event_count == $n;
    $expected{tag_repeated} = $expected{tag_common} if $config->{common_tag};
    return ($point, \%queries, \%expected, $count, $digest->hexdigest);
}

sub _check_query {
    my ($store, $record, $name, $query, $expected) = @_;
    my $rows = _measure($record, $name, sub { $store->query($query) });
    die "$name query mismatch\n"
        unless join(',', map { $_->id } @$rows) eq join(',', @$expected);
}

sub _reads {
    my ($store, $config, $times, $point, $queries, $expected, $count, $digest) = @_;
    for my $sample (0 .. $config->{samples}) {
        my $record = $sample ? $times : undef;
        my $row = _measure($record, 'lookup', sub { $store->get_by_id($point->id) });
        die "lookup mismatch\n" unless $row && $row->id eq $point->id;
        for my $name (sort keys %$queries) {
            _check_query($store, $record, $name, $queries->{$name}, $expected->{$name});
        }
    }
    my $total = _measure($times, 'count', sub { $store->count($queries->{overlap}) });
    die "count mismatch\n" unless $total == $count;
    my $all = Net::Nostr::Filter->new;
    my $seen = Digest::SHA->new(256);
    my $rows = _measure($times, 'history', sub {
        my $next = $store->history_cursor($all);
        my $n = 0;
        while (my $row = $next->()) { $seen->add($row->id); $n++ }
        return $n;
    });
    die "history mismatch\n" unless $rows == $config->{events} && $seen->hexdigest eq $digest;
}

sub _mutations {
    my ($store, $config, $times) = @_;
    my $pk = sha256_hex("$config->{seed}/mutations");
    my $event = sub {
        my ($kind, $i) = @_;
        return Net::Nostr::Event->new(pubkey => $pk, kind => $kind, tags => [['d','item']],
            content => "mutation $i", created_at => _LATEST + $i);
    };
    for my $i (1 .. $config->{samples}) {
        my $note = $event->(1, $i);
        _measure($times, 'insert_one', sub { $store->store($note) }) or die "insert mismatch\n";
        my $removed = _measure($times, 'delete_one', sub { $store->delete_by_id($note->id) });
        die "delete mismatch\n" unless $removed && $removed->id eq $note->id;
        my @notes = map { $event->(1, $i * 10 + $_) } 0 .. 9;
        my @ids = map { $_->id } @notes;
        $store->with_transaction(sub { $store->store($_) or die "bulk setup mismatch\n" for @notes });
        my $deleted = _measure($times, 'delete_bulk', sub { $store->delete_matching($pk, \@ids, [], 0) });
        die "bulk delete mismatch\n" unless $deleted == @ids && !grep { $store->get_by_id($_) } @ids;
    }
    for my $kind (0, 30023) {
        my $label = $kind ? 'addressable' : 'replaceable';
        my $lookup = $kind ? sub { $store->find_addressable($pk, $kind, 'item') }
                           : sub { $store->find_replaceable($pk, $kind) };
        my $old = $event->($kind, 0);
        $store->store($old) or die "$label setup mismatch\n";
        for my $i (1 .. $config->{samples}) {
            my $new = $event->($kind, $i);
            _measure($times, $label, sub {
                $store->with_transaction(sub {
                    my $found = $lookup->();
                    die "$label lookup mismatch\n" unless $found && $found->id eq $old->id;
                    $store->delete_by_id($found->id) or die "$label delete mismatch\n";
                    $store->store($new) or die "$label insert mismatch\n";
                });
            });
            die "$label mismatch\n" if $store->get_by_id($old->id) || $lookup->()->id ne $new->id;
            $old = $new;
        }
        $store->delete_by_id($old->id) or die "$label cleanup mismatch\n";
    }
}

# Deliberately overlap two connections. The second writer must fail
# promptly while the first still owns the row (or the SQLite write lock).
sub _contention {
    my ($store, $other, $config, $times) = @_;
    my $db = $other->dbh;
    if ($db->{Driver}{Name} eq 'SQLite') {
        $db->sqlite_busy_timeout(20);
    } else {
        $db->{pg_errorlevel} = 2;
        $db->do("SET lock_timeout TO '20ms'");
    }
    my $conflicts = 0;
    for my $i (1 .. $config->{samples}) {
        my $row = Net::Nostr::Event->new(pubkey => sha256_hex("writer/$i"),
            kind => 1, created_at => _LATEST, content => "contended $i");
        $store->with_transaction(sub {
            $store->store($row) or die "writer mismatch\n";
            my $found = _measure($times, 'concurrent_read', sub { $other->get_by_id($row->id) });
            die "concurrent read saw uncommitted data\n" if $found;
            my $ok = eval { $other->store($row); 1 };
            die "unexpected concurrent write success\n" if $ok;
            die $@ unless $@ =~ /database is locked|55P03/;
            $conflicts++;
        });
        die "committed read mismatch\n" unless $other->get_by_id($row->id);
        $store->delete_by_id($row->id) or die "writer cleanup mismatch\n";
    }
    return $conflicts;
}

sub _run {
    my ($name, $config) = @_;
    return _with_store($name, sub {
        my ($store, $other) = @_;
        my %times;
        my @reference = _load($store, $config, \%times);
        my %report = (backend => $name, history_sha256 => $reference[-1], database_bytes => undef);
        _size($name, $store, \%report);
        my $compare_vacuum = $name eq 'postgres' && $config->{common_tag};
        if ($compare_vacuum) {
            $store->dbh->do("ANALYZE $_") for qw(nostr_events nostr_tags);
        }
        _reads($store, $config, \%times, @reference);
        if ($compare_vacuum) {
            $store->dbh->do("VACUUM ANALYZE $_") for qw(nostr_events nostr_tags);
            my (undef, $queries, $expected) = @reference;
            for my $sample (0 .. $config->{samples}) {
                for my $label (qw(tag_common tag_repeated)) {
                    _check_query($store, $sample ? \%times : undef, "${label}_vacuumed",
                        $queries->{$label}, $expected->{$label});
                }
            }
        }
        _mutations($store, $config, \%times);
        $report{conflicts} = _contention($store, $other, $config, \%times) if $other;
        $report{count} = 0 + $store->event_count;
        die "final size mismatch\n" unless $report{count} == $config->{events};
        for my $label (keys %times) {
            my $samples = $times{$label};
            my ($units, $unit) = $label eq 'insert_batch' || $label eq 'history'
                ? ($config->{events}, 'events') : (scalar @$samples, 'operations');
            $report{metrics}{$label} = _summary($samples, $units, $unit);
        }
        $report{peak_rss_kib} = _peak_rss();
        return \%report;
    });
}

1;
