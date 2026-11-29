# Test fixtures

`bson-corpus/` holds MongoDB's BSON corpus, which the BSON corpus tests read to prove that PuggleDB's BSON, Extended
JSON and shell-syntax code round-trips every value. It isn't kept in this repository, because it comes under its own
license (Creative Commons Attribution-NonCommercial-ShareAlike 3.0 United States), not the GPL. To run those tests,
download it first:

    Tools/fetch-bson-corpus.sh

Git ignores the folder. Without it, the corpus tests are skipped and everything else runs.

`SSHKeys/` holds private keys made only for the SSH tests, in each format and encryption PuggleDB reads (and a few it
refuses). They were generated for this repository, unlock nothing anywhere, and are named `puggledb-test-key`. A secret
scanner that reports them can be told they're test data. The encrypted ones' passphrase is in the tests.

`PostgresTLS/` holds identities made only for the PostgreSQL tests: `server.p12`, the scripted server's self-signed
certificate for localhost, and `client.p12`, a client certificate for the user certuser (both open with the password
`puggle` and are named `puggledb-test-key`). `signatures/` holds certificates signed with each signature algorithm, whose
hashes channel binding uses. Like the SSH keys, they unlock nothing anywhere.

`RedisTLS/` holds identities made only for the Redis tests: `ca.pem` (with its key, `ca-key.pem`), the test CA;
`server.pem` and `server-key.pem`, a server certificate it signed for localhost and redis.test, also as `server.p12` for
the scripted server; `client.p12`, a client certificate it signed; and `other-ca.pem`, a CA that signed none of them.
The .p12 files open with the password `puggle`. macOS refuses server certificates valid for more than 825 days, so the
server certificate expires (March 2029); `regenerate.sh` makes new ones. Like the SSH keys, they unlock nothing anywhere.

`PostgresExplain/` holds plans PostgreSQL 17 wrote for `EXPLAIN (FORMAT JSON, ANALYZE, BUFFERS)`, which the EXPLAIN
tests read: scans, every kind of join, aggregates, sorts, window functions, CTEs, InitPlans and SubPlans, parallel
workers, JIT and triggers. `queries.sql` has the tables they ran on and the query behind each file.
