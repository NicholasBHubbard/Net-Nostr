use strictures 2;
use Test::More;
use JSON ();
use lib 't/lib';
use TestFixtures qw(store_for event test_schema);
use Net::Nostr::Relay;

{
    package Local::Peer;
    sub send { push @{$_[0]}, JSON::decode_json($_[1]) }

    package Local::Relay;
    use parent 'Net::Nostr::Relay';
    sub broadcast {
        my ($self, $event) = @_;
        die 'not committed' unless $self->store->dbh->pg_ping == 1;
        push @{$self->{sent}}, $event->id;
    }
}

test_schema();
my ($a, $b) = map { store_for() } 1..2;
for my $kind (0, 30023) {
    for my $present (0, 1) {
        subtest "kind $kind competing writers, incumbent = $present" => sub {
            $a->clear;
            my ($old, $first, $other) = map {
                event($_, kind => $kind, tags => [['d', 'same']])
            } (10, 30, 20);
            $a->store($old) if $present;
            my ($left, $right) = map { Local::Relay->new(store => $_) } ($a, $b);
            my ($one, $two) = map { bless [], 'Local::Peer' } 1..2;
            $left->_connections({ c => $one });
            $right->_connections({ c => $two });
            my (@warnings, $calls);
            {
                # Pause A after its coordinate lookup. B publishes and
                # commits on an independent connection before A resumes.
                my $method = $kind ? 'find_addressable' : 'find_replaceable';
                my $original = $a->can($method);
                no strict 'refs';
                no warnings 'redefine';
                local *{"Net::Nostr::RelayStore::Postgres::$method"} = sub {
                    my $found = $original->(@_);
                    if ($_[0] == $a && !($calls++)) {
                        $right->_handle_event('c', $other);
                    }
                    return $found;
                };
                local $SIG{__WARN__} = sub { push @warnings, @_ };
                $left->_handle_event('c', $first);
            }
            is($calls, 1, 'no callback replay');
            is_deeply($right->{sent}, [$other->id], 'winner broadcast after commit');
            is_deeply($one->[-1], ['OK', $first->id, JSON::false, 'error: event storage failed'],
                'conflicting publisher receives generic error');
            like(join('', @warnings), qr/serializ/i, 'serialization conflict logged');
            ok(!$left->{sent}, 'aborted write never broadcast');
            is($a->event_count, 1, 'only winner stored');
            ok($a->get_by_id($other->id), 'winner visible to loser');
            $left->_handle_event('c', $first);
            is_deeply($left->{sent}, [$first->id], 'fresh submission succeeds');
            is($b->event_count, 1, 'one event after resubmission');
            ok($b->get_by_id($first->id), 'newest replaces winner');
        };
    }
}
done_testing;
