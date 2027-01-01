use strictures 2;
use Test::More;
use Digest::SHA qw(sha256_hex);
use Scalar::Util qw(refaddr);
use lib 't/lib';
use TestFixtures qw(connect_db event);
use Net::Nostr::Filter;
use Net::Blossom::Server;

# Run once from each distribution root to use its own database fixtures.
my ($driver) = @ARGV;
die "expected SQLite or Postgres\n"
    unless defined $driver && ($driver eq 'SQLite' || $driver eq 'Postgres');
my $pg = $driver eq 'Postgres';
my $relay = "Net::Nostr::RelayStore::$driver";
my $backend = "Net::Blossom::Server::Backend::$driver";
for my $class ($relay, $backend) {
    (my $file = "$class.pm") =~ s{::}{/}g;
    require $file;
}

sub idle {
    my ($db) = @_;
    return $db->{Active} && $db->{AutoCommit}
        && ($pg ? $db->pg_ping == 1 : $db->sqlite_get_autocommit);
}

sub handoff {
    my ($db, $owner, $peer, $immediate) = @_;
    my $check_locking = sub {
        my ($when) = @_;
        return if $pg;
        is(0 + $db->{sqlite_use_immediate_transaction}, $immediate,
            "SQLite locking preference preserved after $when");
    };
    my $entered = 0;
    $owner->with_transaction(sub {
        $db->do('INSERT INTO receipts VALUES (1)');
        my $nested = eval { $peer->with_transaction(sub { ++$entered }); 1 };
        ok(!$nested && !$entered, 'peer refuses to join the transaction');
    });
    $check_locking->('commit');
    is($db->selectrow_array('SELECT count(*) FROM receipts'), 1, 'owner can still commit');

    my $failure = bless {}, 'Local::Failure';
    eval {
        $owner->with_transaction(sub {
            $db->do('DELETE FROM receipts');
            die $failure;
        });
    };
    is(refaddr($@), refaddr($failure), 'rollback preserves the original exception');
    $check_locking->('callback exception');
    $peer->with_transaction(sub {
        is($db->selectrow_array('SELECT count(*) FROM receipts'), 1, 'peer sees rollback');
        $db->do('DELETE FROM receipts');
    });
    $check_locking->('peer commit');
    ok(idle($db), 'peer returns the shared handle idle');

    # Distinguish a deferred constraint failure from a rejected INSERT.
    my @steps;
    my $callbacks = $db->{Callbacks};
    $db->{Callbacks} = { commit => sub { push @steps, 'commit'; return } };
    eval {
        $owner->with_transaction(sub {
            push @steps, 'callback';
            my $rows = $db->do('INSERT INTO pending VALUES (2)');
            push @steps, 'insert' if $rows == 1;
        });
    };
    my $error = $@;
    $db->{Callbacks} = $callbacks;
    is_deeply(\@steps, [qw(callback insert commit)], 'one successful insert then one commit attempt');
    like($error, qr/foreign key/i, 'deferred constraint fails at commit');
    $check_locking->('failed commit');
    $peer->with_transaction(sub {
        is($db->selectrow_array('SELECT count(*) FROM pending'), 0, 'no pending write leaked');
        $db->do('INSERT INTO receipts VALUES (3)');
    });
    $check_locking->('peer recovery');
    is($db->selectrow_array('SELECT id FROM receipts'), 3, 'peer can commit after recovery');
    $db->do('DELETE FROM receipts');
    ok(idle($db), 'both transaction layers recovered');
}

for my $construct (qw(Nostr Blossom)) {
    for my $deploy (qw(Nostr Blossom)) {
        subtest "$driver constructs $construct first, deploys $deploy first" => sub {
            my $db = $pg ? TestFixtures::unicode_schema() : connect_db(':memory:');
            my ($events, $storage);
            my %new = (
                Nostr   => sub { $events = $relay->new(dbh => $db) },
                Blossom => sub { $storage = $backend->new(
                    dbh => $db, base_url => 'https://cdn.example.test/files',
                ) },
            );
            my %other = (Nostr => 'Blossom', Blossom => 'Nostr');
            $new{$construct}->();
            $new{$other{$construct}}->();
            my %stores = (Nostr => $events, Blossom => $storage);
            $stores{$deploy}->deploy_schema;
            $stores{$other{$deploy}}->deploy_schema;
            my $metadata = $storage->metadata_store;
            is($events->dbh, $db, 'relay uses supplied handle');
            is($metadata->dbh, $db, 'metadata uses supplied handle');
            is($storage->blob_store->dbh, $db, 'blob store uses supplied handle');

            $db->do('CREATE TEMP TABLE receipts (id INTEGER PRIMARY KEY)');
            $db->do('CREATE TEMP TABLE pending (id INTEGER REFERENCES receipts(id) DEFERRABLE INITIALLY DEFERRED)');
            for my $immediate ($pg ? (undef) : (0, 1)) {
                my $mode = $pg ? '' : " (SQLite immediate=$immediate)";
                $db->{sqlite_use_immediate_transaction} = $immediate unless $pg;
                subtest "Nostr owns the transaction$mode" => sub {
                    handoff($db, $events, $metadata, $immediate);
                };
                subtest "Blossom owns the transaction$mode" => sub {
                    handoff($db, $metadata, $events, $immediate);
                };
            }

            # Both stores must keep the original schema after a search path change.
            $db->do('SET search_path TO pg_catalog') if $pg;
            my $note = event(1);
            $events->store($note);
            my $bytes = "shared\0blob\n";
            my $hash = sha256_hex($bytes);
            my $server = Net::Blossom::Server->new(storage => $storage);
            ok($server->receive_blob($bytes, pubkey => $note->pubkey)->created, 'fresh upload');
            ok(!$server->receive_blob($bytes, pubkey => $note->pubkey)->created, 'duplicate upload');
            is($events->get_by_id($note->id)->id, $note->id, 'event survives both uploads');
            ok($events->clear, 'relay reports successful cleanup');
            is($events->event_count, 0, 'cleanup removed the event');
            is($metadata->owner_count($hash), 1, 'event cleanup preserves the owner');
            my $storage_key = $metadata->find_blob($hash)->{storage_key};
            $events->store($note);
            $events->store(event(2));
            my $cursor = $events->history_cursor(Net::Nostr::Filter->new);
            my $body = $storage->get_blob($hash)->body;
            if ($pg) {
                is($body->getline, $bytes, 'clone streams the original bytes');
                $body->close;
                is($db->pg_ping, 3, 'closing the clone leaves the relay cursor open');
                my $called = 0;
                my $ok = eval { $metadata->with_transaction(sub { ++$called }); 1 };
                ok(!$ok && !$called, 'cannot write during the relay read transaction');
                is($cursor->()->created_at, 2, 'cursor remains usable');
                undef $cursor;
                ok(!$db->{pg_enable_utf8}, 'relay preserves Blossom byte mode');
            }
            else {
                is($body, $bytes, 'SQLite returns the original bytes');
                is($cursor->()->created_at, 2, 'blob read preserves cursor');
            }
            ok($storage->delete_blob($hash), 'Blossom reports successful deletion');
            is($metadata->owner_count($hash), 0, 'deletion removed the owner');
            is(scalar $metadata->find_blob($hash), undef, 'deletion removed the metadata');
            # The backend lookup alone would hide an orphan once the metadata is gone.
            ok(!defined $storage->blob_store->get_blob($storage_key), 'deletion removed the body');
            unless ($pg) {
                eval { $cursor->() };
                like($@, qr/database changed/, 'SQLite invalidates a scan after a blob write');
            }
            is($events->event_count, 2, 'blob deletion preserves relay rows');
            ok(idle($db), 'both stores leave the handle idle');
        };
    }
}

for my $setting ($pg ? qw(pg_placeholder_dollaronly) : qw(HandleSetErr count_changes)) {
    subtest "reject $setting on a shared handle" => sub {
        my $db = $pg ? connect_db() : connect_db(':memory:');
        my $events = $relay->new(dbh => $db);
        my $storage = $backend->new(dbh => $db, base_url => 'https://cdn.example.test');
        $events->deploy_schema;
        $storage->deploy_schema;
        if ($setting eq 'count_changes') { $db->do('PRAGMA count_changes = ON') }
        elsif ($pg) { $db->{pg_placeholder_dollaronly} = 1 }
        else { $db->{HandleSetErr} = sub { 1 } }

        my $nostr_error = $setting eq "HandleSetErr" ? qr/no error handlers/ : qr/$setting/;
        eval { $relay->new(dbh => $db) };
        like($@, $nostr_error, 'Nostr rejects at construction');
        eval { $backend->new(dbh => $db, base_url => 'https://cdn.example.test') };
        like($@, qr/$setting/, 'Blossom rejects at construction');
        eval { $events->store(event(3)) };
        like($@, $nostr_error, 'Nostr rechecks before writing');
        my $called = 0;
        eval { $storage->metadata_store->with_transaction(sub { ++$called }) };
        like($@, qr/$setting/, 'Blossom rechecks before writing');
        is($called, 0, 'callback never entered');
        ok(idle($db), 'rejection leaves the connection idle');
    };
}
done_testing;
