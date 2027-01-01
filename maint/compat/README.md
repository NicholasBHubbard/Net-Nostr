# Net::Blossom compatibility tests

The [Blossom compatibility workflow](../../.github/workflows/blossom.yml)
tests each Net::Nostr pull request to `main` and each push to `main`
against Net::Blossom’s `main` branch. The job prints both commit IDs so
you can reproduce the exact pair locally.

## Running locally

Use the dependencies of the Core, Relay and both SQL store distributions
from Net::Nostr, plus Net::Blossom, its server and both SQL backends.
The workflow shows the installation commands. The runner puts both
checkouts ahead of installed copies on `PERL5LIB`.

Use a disposable PostgreSQL database with permission to create schemas.
The tests create and drop their own schemas. SQLite uses in-memory databases.
Set connection details through libpq environment variables or the DBI DSN.

From the Net::Nostr root with Net::Blossom checked out next to it, run

```sh
export NOSTR_TEST_PG_DSN='dbi:Pg:dbname=postgres'
maint/compat/run.sh ../Net-Blossom
```

From the Net::Blossom checkout, the equivalent command is
`../Net-Nostr/maint/compat/run.sh .` with the same environment.

## Coverage

The runner enables `NET_NOSTR_BLOSSOM_COMPAT_TESTING=1` and runs each
store’s `t/author/blossom.t` and the shared [handle tests](t/shared-handle.t)
from that distribution’s root. A missing backend or PostgreSQL DSN fails
the run. Outside this mode, the author tests can skip when their optional
prerequisites are absent. Net::Blossom remains optional for Net::Nostr users.

The shared suite varies construction and deployment order independently.
It checks which store owns a transaction, whether its peer can recover after
rollback or a failed commit, and whether event and blob operations preserve
each other’s data. It verifies that cleanup removes the intended events,
blob metadata, owners and stored bytes. A DBI callback confirms the failed
commit was attempted after a successful insert.

SQLite tests exercise both locking preferences across transaction handoffs
and verify that scans detect intervening writes. PostgreSQL downloads use
a clone while the relay holds its cursor on the shared handle.
