use strictures 2;
use Test::More;
use lib 't/lib';
use TestFixtures qw(make_event);
use Net::Nostr::Relay;

my $relay = Net::Nostr::Relay->new;
my $private = make_event(kind => 78, created_at => 40);
my $expired = make_event(kind => 1, created_at => 50, tags => [['expiration','1']]);
my @public = map { make_event(kind => 1, created_at => $_) } (30, 20, 10);
$relay->events([$private, $expired, @public]);
$relay->_authenticated({owner => {$private->pubkey => 1}});
my $first = Net::Nostr::Filter->new(limit => 1);
my $second = Net::Nostr::Filter->new(kinds => [1], limit => 2);
my @filters = ($first, $second);

sub collect {
    my @rows;
    my $count = $relay->each_visible(filters => \@filters, emit => sub { push @rows, $_[0] }, @_);
    is($count, scalar @rows, 'count is the number delivered');
    return \@rows;
}
is_deeply(collect(), [@public[0,1]], 'anonymous, authorize before limits, deduplicate');
is_deeply(collect(connection_id => 'owner'), [$private,@public[0,1]], 'authenticated owner');
is_deeply(collect(connection_id => 'other', ignore_limits => 1), \@public, 'unlimited still respects access and expiry');
is($first->limit, 1, 'filter unchanged');
@filters = (Net::Nostr::Filter->new(limit => 0));
is_deeply(collect(), [], 'zero limit');
is_deeply(collect(ignore_limits => 1), \@public, 'local sync can ignore zero limit');
@filters = ($first);
my $connection_id = 'owner';
my @events;
my $count = $relay->each_visible(
    connection_id => $connection_id,
    filters => \@filters,
    emit => sub { push @events, $_[0] },
);
is_deeply(\@events, [$private], 'authenticated selection example');
is($count, 1, 'example count');
my $with_hints = Net::Nostr::Relay->new(eose_hints => 1);
$with_hints->events([$public[0], make_event(kind => 2, created_at => 30), $public[1]]);
is($with_hints->each_visible({ filters => \@filters, emit => sub {} }), 2,
    'includes boundary ties when hints enabled');
my $emitted = 0;
for my $bad (
    {filters => []}, {filters => [$first, {}]}, {filters => $first}, {emit => []},
    {connection_id => []}, {connection_id => ''}, {ignore_limits => 2}, {typo => 1},
) {
    eval { $relay->each_visible(filters => \@filters, emit => sub { $emitted++ }, %$bad) };
    like($@, qr/filters|emit|connection_id|ignore_limits|unknown/, 'invalid option rejected');
}
is($emitted, 0, 'validate before emitting any event');
my $cause = bless {}, 'Local::Failure';
eval { $relay->each_visible(filters => \@filters, emit => sub { die $cause }) };
is($@, $cause, 'callback exception propagates unchanged');

{
    package Local::Cursor;
    sub query_cursor {
        my $self = shift;
        my $i = 0;
        return sub { die "interrupted\n" if $i == 2; return $self->{rows}[$i++] };
    }
}
my $stream = Net::Nostr::Relay->new(store => bless({rows => [$private, @public]}, 'Local::Cursor'));
my @got;
eval { $stream->each_visible(filters => [$second], emit => sub { push @got, $_[0] }) };
is($@, "interrupted\n", 'partial cursor failure goes to caller');
is_deeply(\@got, [$public[0]], 'only authorized rows before failure');
done_testing;
