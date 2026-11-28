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
