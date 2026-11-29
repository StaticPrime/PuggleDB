#!/bin/sh
# Makes the Redis TLS test identities in this folder: a test CA, a server certificate it signs for localhost and
# redis.test, a client certificate it signs, and a second CA that signs nothing here. They unlock nothing anywhere.
#
# macOS refuses TLS server certificates valid for more than 825 days, even under a CA of one's own, so the server
# certificate expires about two years after it's made. When the tests that check it start failing for that reason,
# run this script again (with OpenSSL 3) and commit what it writes:
#
#     Packages/PuggleDBKit/Tests/PuggleDBKitTests/Fixtures/RedisTLS/regenerate.sh
#
# The CA is kept (ca-key.pem) so a new server certificate needn't change ca.pem; pass --new-ca to replace it too.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ "${1:-}" = "--new-ca" ] || [ ! -f ca-key.pem ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout ca-key.pem -out ca.pem -days 36500 \
        -subj "/CN=PuggleDB Redis test CA/O=puggledb-test-key" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/other-ca-key.pem" -out other-ca.pem -days 36500 \
        -subj "/CN=PuggleDB Redis other test CA/O=puggledb-test-key" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
fi

# The server: 825 days, the longest macOS accepts.
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout server-key.pem -out "$work/server.csr" \
    -subj "/CN=localhost/O=puggledb-test-key"
printf "subjectAltName=DNS:localhost,DNS:redis.test\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature\nbasicConstraints=critical,CA:FALSE\n" > "$work/server.ext"
openssl x509 -req -in "$work/server.csr" -CA ca.pem -CAkey ca-key.pem -set_serial "0x$(openssl rand -hex 8)" -out server.pem -days 825 \
    -extfile "$work/server.ext"
openssl pkcs12 -export -inkey server-key.pem -in server.pem -name puggledb-test-key -out server.p12 -passout pass:puggle \
    -certpbe AES-256-CBC -keypbe AES-256-CBC -macalg sha256

# The client: what a server that asks for client certificates checks against ca.pem.
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/client-key.pem" -out "$work/client.csr" \
    -subj "/CN=puggledb-client/O=puggledb-test-key"
printf "extendedKeyUsage=clientAuth\nkeyUsage=critical,digitalSignature\nbasicConstraints=critical,CA:FALSE\n" > "$work/client.ext"
openssl x509 -req -in "$work/client.csr" -CA ca.pem -CAkey ca-key.pem -set_serial "0x$(openssl rand -hex 8)" -out "$work/client.pem" -days 36500 \
    -extfile "$work/client.ext"
openssl pkcs12 -export -inkey "$work/client-key.pem" -in "$work/client.pem" -name puggledb-test-key -out client.p12 -passout pass:puggle \
    -certpbe AES-256-CBC -keypbe AES-256-CBC -macalg sha256
chmod 644 ./*.pem ./*.p12
