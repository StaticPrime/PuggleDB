#!/bin/bash
# Downloads MongoDB's BSON corpus, the test data that proves PuggleDB's BSON, Extended JSON and shell-syntax code
# round-trips every value, into the package's test fixtures. The corpus isn't kept in this repository: it comes from
# MongoDB's specifications repository under its own license (Creative Commons Attribution-NonCommercial-ShareAlike 3.0
# United States), not the GPL, so it's downloaded only to run the tests on your own Mac. Without it, the corpus tests
# are skipped and every other test still runs.
#
#   Tools/fetch-bson-corpus.sh
set -euo pipefail

cd "$(dirname "$0")/.."
COMMIT=1b560cedc0e2390ac56e2ea01f95ad67d2fb2908
FOLDER=Packages/PuggleDBKit/Tests/PuggleDBKitTests/Fixtures/bson-corpus
FILES=(array binary boolean code code_w_scope datetime dbpointer dbref decimal128-1 decimal128-2 decimal128-3 decimal128-4 decimal128-5 decimal128-6 decimal128-7 document double int32 int64 maxkey minkey multi-type multi-type-deprecated null oid regex string symbol timestamp top undefined)

mkdir -p "$FOLDER"
for name in "${FILES[@]}"; do
    curl -fsSL "https://raw.githubusercontent.com/mongodb/specifications/$COMMIT/source/bson-corpus/tests/$name.json" \
        -o "$FOLDER/$name.json"
done
echo "Downloaded ${#FILES[@]} corpus files to $FOLDER (Git ignores them)."
