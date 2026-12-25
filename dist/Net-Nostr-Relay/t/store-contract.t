use strictures 2;
use Test::More;
use lib 't/lib';
use TestFixtures qw(make_event);
use Net::Nostr::RelayStore;
use Net::Nostr::RelayStore::Test qw(run_storage_contract_tests);

{
    package Local::UnknownCount;
    use parent 'Net::Nostr::RelayStore';
    sub event_count { return undef }
    sub store { die "attempted write before confirming empty store" }
}

my $used = Net::Nostr::RelayStore->new;
$used->store(make_event());

for my $case (
    [{}, qr/name/],
    [{name => []}, qr/name/],
    [{name => 'bad', factory => {}}, qr/factory/],
    [{name => 'bad', factory => sub { die 'called' }, typo => 1}, qr/unknown/],
    [{name => 'bad', factory => sub { return {} }}, qr/store/],
    [{name => 'bad', factory => sub { return $used }}, qr/empty/],
    [{name => 'unknown', factory => sub { Local::UnknownCount->new }}, qr/factory must return an empty/],
) {
    eval { run_storage_contract_tests(%{$case->[0]}) };
    like($@, $case->[1], 'invalid contract test configuration');
}

run_storage_contract_tests(
    name => 'in-memory relay store',
    factory => sub { Net::Nostr::RelayStore->new },
);
is($used->event_count, 1, 'nonempty store rejected before modifying it');

# Exercise the optional query_cursor branch before the first SQL backend.
{
    package Local::CursorStore;
    use parent 'Net::Nostr::RelayStore';
    sub query_cursor {
        my ($self, $filter) = @_;
        die 'cursor takes an unlimited filter' if defined $filter->limit;
        my $rows = $self->query([$filter]);
        return sub { shift @$rows };
    }
}
run_storage_contract_tests(
    name => 'cursor adapter',
    factory => sub { Local::CursorStore->new },
);
done_testing;
