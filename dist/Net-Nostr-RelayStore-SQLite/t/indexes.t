use strictures 2;
use Test::More;
use lib 't/lib';
use TestFixtures qw(store_for);
use Net::Nostr::Filter;

my $store = store_for();
my $dbh = $store->dbh;
my $pk = 'a' x 64;
my $last;
$store->with_transaction(sub {
    for my $i (1..1024) {
        $last = Net::Nostr::Event->new(
            pubkey => $pk, kind => 1, created_at => $i,
            content => "record $i", tags => [['topic_id', "$i"]],
        );
        $store->store($last);
    }
});
is($store->event_count, 1024, 'no default eviction');
is($store->count([Net::Nostr::Filter->new(limit => 1)]), 1024, 'exact unlimited count');
is_deeply($store->get_by_id($last->id)->to_hash, $last->to_hash, 'local unsigned event round trip');

for my $case (
    [{}, qr/nostr_time/],
    [{authors => [$pk]}, qr/nostr_author/],
    [{kinds => [1]}, qr/nostr_kind/],
    [{ids => [$last->id]}, qr/SEARCH .*id=\?/i],
    [{'#topic_id' => ['1024']}, qr/SEARCH .*name=\?.*value=\?/i],
) {
    my ($args, $index) = @$case;
    my ($sql, @bind) = Net::Nostr::RelayStore::SQLite::_scan_sql($args);
    my $plan = join "\n", map { $_->[3] } @{$dbh->selectall_arrayref("EXPLAIN QUERY PLAN $sql", undef, @bind)};
    like($plan, $index, 'ordered scan or indexed lookup');
    unlike($plan, qr/TEMP B-TREE/i, 'no temporary sort');
    my $next = $store->query_cursor(Net::Nostr::Filter->new($args));
    is($next->()->id, $last->id, 'newest result first');
}

done_testing;
