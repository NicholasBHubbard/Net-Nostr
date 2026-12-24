use strictures 2;
use Test::More;
use lib 't/lib';
use TestFixtures qw(make_event);
use Net::Nostr::Relay;
use Net::Nostr::Filter;

{
    package Local::Store;
    sub query { die 'unexpected materialization' }
    sub query_cursor {
        my ($self, $filter) = @_;
        die 'premature limit' if defined $filter->limit;
        my $rows = $self->{rows}{$filter->kinds->[0]};
        my $i = 0;
        return sub {
            $self->{reads}++;
            return $rows->[$i++];
        };
    }
    package Local::Relay;
    our @ISA = ('Net::Nostr::Relay');
    sub _can_read { $_[2]->created_at != 99 }
}

my @events = map { make_event(created_at => $_, content => "$_") } reverse 1 .. 99;
my $store = bless {rows => {1 => \@events, 2 => [@events[1,2]]}}, 'Local::Store';
my $relay = Local::Relay->new(store => $store, eose_hints => 1);
sub filter { Net::Nostr::Filter->new(kinds => [$_[0]], limit => $_[1]) }
sub check {
    my ($name, $filters, $ignore, $expected, $more) = @_;
    my @times;
    my $actual = $relay->_each_visible('conn', $filters, $ignore, sub { push @times, $_[0]->created_at });
    is_deeply(\@times, $expected, $name);
    is(!!$actual, !!$more, "$name: more");
}
check('authorize before limit', [filter(1,1)], 0, [98], 1);
cmp_ok($store->{reads}, '<=', 3, 'stops at first omitted visible event');
check('overlap consumes both limits', [filter(1,1), filter(2,2)], 0, [98,97], 1);
check('covered omission', [filter(2,1), filter(2,2)], 0, [98,97], 0);
check('zero', [filter(2,0)], 0, [], 1);
check('COUNT union', [filter(1,0), filter(2,1)], 1, [reverse 1 .. 98], 0);
done_testing;
