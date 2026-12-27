use strictures 2;
use Test::More;
use File::Temp qw(tempdir);
use lib 't/lib';
use TestFixtures qw(connect_db store_for event);

my $dir = tempdir(CLEANUP => 1);
my $file = "$dir/store.db";
my $reader = store_for(connect_db($file));
my $event = event(1, tags => [['t','one']]);

for my $committed (0, 1) {
    subtest "disconnect at commit, durable = $committed" => sub {
        my $db = connect_db($file);
        my $store = store_for($db);
        my ($calls, $rollbacks) = (0, 0);
        $db->{Callbacks} = {
            commit => sub {
                my ($writer) = @_;
                delete $writer->{Callbacks}{commit};
                $writer->commit if $committed;
                $writer->disconnect;
                die "lost commit response\n";
            },
            rollback => sub { $rollbacks++; return },
        };
        my $result = eval {
            $store->with_transaction(sub { $calls++; $store->store($event) });
        };
        is($@, "lost commit response\n", 'propagate original error');
        is($result, undef, 'no success result');
        is($calls, 1, 'no callback replay');
        is($rollbacks, 0, 'no rollback on dead connection');
        is($reader->event_count, $committed, 'independent reader sees actual outcome');
        eval { $store->with_transaction(sub { $calls++ }) };
        like($@, qr/active/, 'reject disconnected handle before native calls');
        is($calls, 1, 'no more callbacks');
    };
}

my $dbh = connect_db($file);
my $store = store_for($dbh);
$dbh->do('PRAGMA foreign_keys = ON');
$dbh->do('CREATE TABLE parent (id INTEGER PRIMARY KEY)');
$dbh->do('CREATE TABLE child (id INTEGER REFERENCES parent DEFERRABLE INITIALLY DEFERRED)');
eval {
    $store->with_transaction(sub {
        $store->clear;
        $dbh->do('INSERT INTO child VALUES (42)');
    });
};
like($@, qr/foreign key/i, 'real deferred failure at commit');
ok($dbh->{AutoCommit} && $dbh->sqlite_get_autocommit, 'both layers returned to autocommit');
is($store->event_count, 1, 'clear rolled back on writer');
is($reader->event_count, 1, 'clear rolled back for independent reader');
is($dbh->selectrow_array('SELECT count(*) FROM child'), 0, 'failed application write rolled back');

eval {
    $store->with_transaction(sub {
        $store->clear;
        $dbh->do('INSERT INTO parent VALUES (1)');
        eval { $dbh->do('INSERT OR ROLLBACK INTO parent VALUES (1)') };
    });
};
like($@, qr/ended before commit/, 'caught automatic rollback cannot report success');
is($reader->event_count, 1, 'automatic rollback restored event');

$dbh->do(q{CREATE TRIGGER break_tags BEFORE INSERT ON nostr_tags
           BEGIN SELECT RAISE(ABORT,'broken index'); END});
my $bad = event(2, tags => [['t','two']]);
eval { $store->store($bad) };
like($@, qr/broken index/, 'standalone tag insert error propagates');
is($store->event_count, 1, 'standalone store rolls back partial body');
eval {
    $store->with_transaction(sub {
        $store->clear;
        eval { $store->store($bad) };
    });
};
like($@, qr/broken index/, 'caught partial mutation still aborts outer transaction');
ok($reader->get_by_id($event->id), 'original event retained');
is($reader->event_count, 1, 'no partial body retained');

subtest 'failed cleanup cannot expose uncommitted rows' => sub {
    my $other = store_for();
    my $db = $other->dbh;
    $db->{Callbacks} = { rollback => sub { die "rollback failed\n" } };
    eval {
        $other->with_transaction(sub {
            $other->store($event);
            die "original failure\n";
        });
    };
    is($@, "original failure\n", 'preserves callback exception');
    eval { $other->get_by_id($event->id) };
    like($@, qr/transaction|AutoCommit/, 'refuse dirty read until caller recovers handle');
    $db->{Callbacks} = {};
    $db->rollback;
    is($other->event_count, 0, 'clean after explicit recovery');
};

done_testing;
