#!/bin/sh
# Regenerates the Redis value fixtures with each format's own encoder, in Docker: the Zstandard, LZ4 and Brotli
# command-line encoders, Python's gzip, zlib and pickle modules (and its MessagePack and Snappy packages), the
# Protocol Buffers compiler, PHP's serialize and gzcompress, and a JDK's ObjectOutputStream. Then it removes the
# images it pulled.
set -e
fixtures="$(cd "$(dirname "$0")/.." && pwd)"
docker run --rm --name puggledb-test-values-python -v "$fixtures:/fixtures" python:3.13-alpine sh -c \
    "apk add --no-cache zstd lz4 brotli protobuf-dev >/dev/null && pip install --quiet --root-user-action=ignore msgpack cramjam && python /fixtures/Sources/fixtures.py /fixtures"
docker run --rm --name puggledb-test-values-php -v "$fixtures:/fixtures" php:8.4-cli-alpine php /fixtures/Sources/fixtures.php /fixtures
docker run --rm --name puggledb-test-values-java -v "$fixtures:/fixtures" -w /tmp eclipse-temurin:21-jdk-alpine sh -c \
    "cp /fixtures/Sources/Fixtures.java . && javac Fixtures.java && java Fixtures /fixtures"
docker rmi python:3.13-alpine php:8.4-cli-alpine eclipse-temurin:21-jdk-alpine
