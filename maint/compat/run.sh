#!/usr/bin/env bash
# Run from either repository with the path to a Net-Blossom checkout.
set -euo pipefail
: "${NOSTR_TEST_PG_DSN:?Set NOSTR_TEST_PG_DSN to a disposable PostgreSQL database}"
if [[ $# != 1 || ! -d "$1/dist/Net-Blossom" ]]; then
    echo "Usage: $0 /path/to/Net-Blossom" >&2
    exit 1
fi

blossom=$(cd "$1" && pwd)
cd "$(dirname "$0")/../.."
distributions=(
    "$PWD"/dist/Net-Nostr-{Core,Relay,RelayStore-SQLite,RelayStore-Postgres}
    "$blossom"/dist/Net-Blossom{,-Server,-Server-Backend-SQLite,-Server-Backend-Postgres}
)

# Prefer the checked-out code even if a released copy is already installed.
for dist in "${distributions[@]}"; do
    module=${dist##*/}
    if [[ ! -f "$dist/lib/${module//-//}.pm" ]]; then
        echo "Missing module in $dist" >&2
        exit 1
    fi
    export PERL5LIB="$dist/lib${PERL5LIB:+:$PERL5LIB}"
done

export NET_NOSTR_BLOSSOM_COMPAT_TESTING=1
for driver in SQLite Postgres; do
    echo "Testing shared $driver handles"
    (
        cd "dist/Net-Nostr-RelayStore-$driver"
        prove -lv t/author/blossom.t ../../maint/compat/t/shared-handle.t :: "$driver"
    )
done
