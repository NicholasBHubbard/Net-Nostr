use strictures 2;
use Test::More;
use lib 't/lib';
use TestFixtures qw(make_event);
use Net::Nostr::Filter;
use Net::Nostr::RelayStore;

my $store = Net::Nostr::RelayStore->new;
for my $invalid (undef, {}, [], 'all') {
    eval { $store->history_cursor($invalid) };
    like($@, qr/Net::Nostr::Filter/, 'reject invalid filter at open');
}
my $filter = Net::Nostr::Filter->new(kinds => [1], limit => 2);
eval { $store->history_cursor($filter, 1) };
like($@, qr/filter/i, 'reject extra arguments');

my @events = map { make_event(kind => 1, created_at => $_, tags => [['expiration','1']]) } reverse 1..5;
$store->store($_) for @events;
{
    no warnings 'redefine';
    local *Net::Nostr::RelayStore::all_events = sub { die 'copied all events' };
    local *Net::Nostr::RelayStore::query = sub { die 'materialized results' };
    local *Net::Nostr::RelayStore::_candidates_for = sub { die 'copied candidate set' };
    my $match = Net::Nostr::Filter->can('matches');
    my $calls = 0;
    local *Net::Nostr::Filter::matches = sub { $calls++; $match->(@_) };
    my $next = $store->history_cursor($filter);
    is($calls, 0, 'open without scanning');
    $filter->limit(0);
    is($next->(), $events[0], 'reads expired history using original filter');
    is($calls, 1, 'only examines the first row');
    is($next->(), $events[1], 'second match');
    is(scalar $next->(), undef, 'limit reached');
    is($calls, 2, 'no lookahead after limit');
    is(scalar $next->(), undef, 'stable exhaustion');
}
for my $op (qw(insert delete clear rollback)) {
    my $db = Net::Nostr::RelayStore->new;
    $db->store($_) for @events;
    my $next = $db->history_cursor(Net::Nostr::Filter->new);
    is($next->(), $events[0], "$op starts with newest");
    is($db->store($events[0]), 0, 'duplicate does not invalidate cursor');
    is($next->(), $events[1], 'read continues');
    if ($op eq 'insert') { $db->store(make_event(kind => 1, created_at => 10)) }
    elsif ($op eq 'delete') { $db->delete_by_id($events[0]->id) }
    elsif ($op eq 'clear') { $db->clear }
    else { eval { $db->with_transaction(sub { $db->clear; die "abort\n" }) } }
    eval { $next->() };
    like($@, qr/changed/i, "$op cannot silently skip or repeat a row");
}
done_testing;
