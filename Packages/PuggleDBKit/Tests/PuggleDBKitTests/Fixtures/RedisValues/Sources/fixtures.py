# Writes PuggleDB's Redis value fixtures: compressed samples made by each format's own encoder, pickles, MessagePack
# and Protocol Buffers messages. Run by make-fixtures.sh inside python:3.13-alpine; the output folder is the argument.
import collections
import datetime
import decimal
import gzip
import hashlib
import json
import os
import pickle
import random
import struct
import subprocess
import sys
import zlib

import cramjam
import msgpack

OUT = sys.argv[1]
manifest = {}


def write(relative, data):
    path = os.path.join(OUT, relative)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as file:
        file.write(data)


def run(arguments, data):
    return subprocess.run(arguments, input=data, stdout=subprocess.PIPE, check=True).stdout


# MARK: Originals

rng = random.Random(20261128)
words = ["pug", "biscuit", "nap", "walk", "ball", "rope", "treat", "sofa", "garden", "snore", "puddle", "squirrel",
         "blanket", "bark", "sniff", "zoom", "wiggle", "paw", "nose", "tail"]
lines = []
total = 0
index = 0
while total < 200_000:
    line = "%d,%s,%s,%d,%s %s %s\n" % (index, rng.choice(words), rng.choice(words), rng.randint(0, 99_999),
                                      rng.choice(words), rng.choice(words), rng.choice(words))
    lines.append(line)
    total += len(line)
    index += 1
text = "".join(lines).encode()[:200_000]



def de_bruijn(alphabet, n):
    """A sequence over the alphabet in which every n-symbol string appears exactly once (so nothing repeats)."""
    k = len(alphabet)
    a = [0] * k * n
    sequence = []

    def build(t, p):
        if t > n:
            if n % p == 0:
                sequence.extend(a[1:p + 1])
        else:
            a[t] = a[t - p]
            build(t + 1, p)
            for j in range(a[t - p] + 1, k):
                a[t] = j
                build(t + 1, t)

    build(1, 1)
    return bytes(alphabet[i] for i in sequence)


# Two 128 KiB blocks of identical sequences (two changing bytes, then 126 bytes that repeat): the second block's
# literal lengths, match lengths and offsets are each one code, so their tables are RLE.
base = bytes(rng.randrange(256) for _ in range(126))
rle_sequences = b"".join(bytes([i % 251, (i * 7) % 253]) + base for i in range(2048))
# A first block of data with no repeats (and a run to fill it), then a second whose literals are all "a", each followed
# by a copy from the first block.
unique = de_bruijn(b"ABCDEFGH", 5)
rle_literals = unique + b"Q" * (131_072 - len(unique)) + b"".join(
    b"a" + unique[(k * 7919) % (len(unique) - 24):(k * 7919) % (len(unique) - 24) + 24] for k in range(2000))
# Bytes in which no three repeat, so a block holds literals and no sequences.
no_sequences = de_bruijn(b"ABCDEFGHIJKLMNOP", 3)

originals = {
    "small.json": b'{"name":"Biscuit","breed":"pug","age":3,"toys":["ball","rope"],"bio":"Biscuit is a pug who likes long naps and short walks."}',
    "text.txt": text,
    "text-70k.txt": text[:70_000],
    "text-20k.txt": text[:20_000],
    "random.bin": bytes(rng.randrange(256) for _ in range(8192)),
    "run.bin": b"a" * 200_000,
    "low-symbols.bin": bytes(rng.randrange(4) for _ in range(4096)),
    "rle-sequences.bin": rle_sequences,
    "rle-literals.bin": rle_literals,
    "no-sequences.bin": no_sequences,
    "empty.bin": b"",
}
for name, data in originals.items():
    if len(data) <= 4096:
        write("Compression/" + name, data)


def add(name, algorithm, original, data, expect="ok"):
    write("Compression/" + name, data)
    source = originals[original] if isinstance(original, str) else original
    manifest[name] = {"algorithm": algorithm, "expect": expect, "size": len(source),
                      "sha256": hashlib.sha256(source).hexdigest()}


# MARK: Zstandard

for original, levels in [("small.json", ["-1", "-19"]), ("text.txt", ["-1", "-19"]), ("random.bin", ["-3"]), ("run.bin", ["-3"]),
                         ("low-symbols.bin", ["-3"]), ("rle-sequences.bin", ["-1"]), ("rle-literals.bin", ["-15"]),
                         ("no-sequences.bin", ["-3"]), ("empty.bin", ["-3"])]:
    for level in levels:
        add("%s%s.zst" % (original, level), "zstd", original, run(["zstd", "-q", "-c", level], originals[original]))
add("text.txt-no-check.zst", "zstd", "text.txt", run(["zstd", "-q", "-c", "-3", "--no-check"], originals["text.txt"]))
add("text-20k.txt-stream.zst", "zstd", "text-20k.txt", run(["sh", "-c", "cat | zstd -q -c -6 --no-content-size"], originals["text-20k.txt"]))
skippable = struct.pack("<II", 0x184D2A5E, 5) + b"skip!"
multi = run(["zstd", "-q", "-c", "-1"], originals["small.json"]) + skippable + run(["zstd", "-q", "-c", "-3"], originals["text-20k.txt"])
add("multi-frame.zst", "zstd", originals["small.json"] + originals["text-20k.txt"], multi)
os.makedirs("/tmp/samples", exist_ok=True)
for sample in range(300):
    with open("/tmp/samples/%d.json" % sample, "wb") as file:
        file.write(json.dumps({"id": sample, "name": rng.choice(words), "tags": rng.sample(words, 3), "score": rng.randint(0, 100)}).encode())
subprocess.run(["sh", "-c", "zstd -q --train /tmp/samples/* -o /tmp/dictionary --maxdict=1024 2>/dev/null"], check=True)
with open("/tmp/samples/7.json", "rb") as file:
    dictionary_sample = file.read()
add("dictionary.zst", "zstd", dictionary_sample, run(["zstd", "-q", "-c", "-D", "/tmp/dictionary"], dictionary_sample), expect="error")

# MARK: LZ4

for original in ["small.json", "text-20k.txt", "random.bin", "run.bin", "empty.bin"]:
    add("%s.lz4" % original, "lz4", original, run(["lz4", "-q", "-c"], originals[original]))
add("text-20k.txt-hc.lz4", "lz4", "text-20k.txt", run(["lz4", "-q", "-c", "-9"], originals["text-20k.txt"]))
add("text-70k.txt-linked.lz4", "lz4", "text-70k.txt", run(["lz4", "-q", "-c", "-BD", "-B4"], originals["text-70k.txt"]))
add("text-70k.txt-block-checksums.lz4", "lz4", "text-70k.txt", run(["lz4", "-q", "-c", "-BX", "-B4"], originals["text-70k.txt"]))
add("text-20k.txt-content-size.lz4", "lz4", "text-20k.txt",
    run(["sh", "-c", "cat > /tmp/in && lz4 -q -c --content-size --no-frame-crc /tmp/in"], originals["text-20k.txt"]))
add("text-20k.txt-legacy.lz4", "lz4", "text-20k.txt", run(["lz4", "-q", "-c", "-l"], originals["text-20k.txt"]))
multi = run(["lz4", "-q", "-c"], originals["small.json"]) + skippable + run(["lz4", "-q", "-c"], originals["text-20k.txt"])
add("multi-frame.lz4", "lz4", originals["small.json"] + originals["text-20k.txt"], multi)

# MARK: Brotli

for original, qualities in [("small.json", ["11"]), ("text-20k.txt", ["1", "11"]), ("random.bin", ["5"]), ("empty.bin", ["5"])]:
    for quality in qualities:
        add("%s-q%s.br" % (original, quality), "brotli", original, run(["brotli", "-c", "-q", quality], originals[original]))
add("text-70k.txt-window16.br", "brotli", "text-70k.txt", run(["brotli", "-c", "-q", "9", "--lgwin=16"], originals["text-70k.txt"]))

# MARK: GZIP

for original in ["small.json", "text-20k.txt", "random.bin", "empty.bin"]:
    add("%s.gz" % original, "gzip", original, gzip.compress(originals[original], compresslevel=6, mtime=0))
add("small.json-named.gz", "gzip", "small.json", run(["sh", "-c", "cat > /tmp/biscuit.json && gzip -9 -c /tmp/biscuit.json"], originals["small.json"]))
add("multi-member.gz", "gzip", originals["small.json"] + originals["text-20k.txt"],
    gzip.compress(originals["small.json"], mtime=0) + gzip.compress(originals["text-20k.txt"], mtime=0))
deflate = zlib.compressobj(9, zlib.DEFLATED, -15)
raw = deflate.compress(originals["small.json"]) + deflate.flush()
header = b"\x1f\x8b\x08" + bytes([0x04 | 0x08 | 0x10 | 0x02]) + struct.pack("<I", 0) + b"\x00\x03"
header += struct.pack("<H", 6) + b"PG\x02\x00hi" + b"biscuit.json\x00" + b"a pug\x00"
header += struct.pack("<H", zlib.crc32(header) & 0xFFFF)
add("small.json-all-flags.gz", "gzip", "small.json",
    header + raw + struct.pack("<II", zlib.crc32(originals["small.json"]), len(originals["small.json"])))

# MARK: zlib (PHP gzcompress)

for original, levels in [("small.json", [6]), ("text-20k.txt", [1, 9]), ("random.bin", [6]), ("empty.bin", [6])]:
    for level in levels:
        add("%s-%d.zlib" % (original, level), "phpGZCompress", original, zlib.compress(originals[original], level))
with_dictionary = zlib.compressobj(6, zlib.DEFLATED, 15, zdict=b"pug biscuit nap walk")
add("small.json-dictionary.zlib", "phpGZCompress", "small.json",
    with_dictionary.compress(originals["small.json"]) + with_dictionary.flush(), expect="error")

# MARK: Snappy

for original in ["small.json", "text-20k.txt", "random.bin", "run.bin", "empty.bin"]:
    add("%s.snappy" % original, "snappy", original, bytes(cramjam.snappy.compress_raw(originals[original])))
for original in ["small.json", "text-70k.txt"]:
    add("%s-framed.snappy" % original, "snappy", original, bytes(cramjam.snappy.compress(originals[original])))

write("Compression/manifest.json", json.dumps(manifest, indent=2, sort_keys=True).encode() + b"\n")

# MARK: Pickles


class Pug:
    def __init__(self):
        self.name = "Biscuit"
        self.age = 3
        self.toys = ["ball", "rope"]


class Slotted:
    __slots__ = ("x", "y")

    def __init__(self):
        self.x = 1
        self.y = 2

    def __getstate__(self):
        return (None, {"x": self.x, "y": self.y})

    def __setstate__(self, state):
        self.x = state[1]["x"]
        self.y = state[1]["y"]


shared = [1, 2]
everything = {
    "text": "héllo ☕",
    "int": 42,
    "negative": -7,
    "big": 2 ** 70,
    "big_negative": -(2 ** 70),
    "float": 0.1,
    "huge": 1e100,
    "infinity": float("inf"),
    "negative_zero": -0.0,
    "yes": True,
    "no": False,
    "nothing": None,
    "bytes": b"\x00\x01binary\xff",
    "bytearray": bytearray(b"pug"),
    "list": [1, "two", 3.0],
    "tuple": (1, 2),
    "set": {1, 2, 3},
    "frozenset": frozenset({4}),
    "nested": {"a": {"b": [None]}},
    "shared": [shared, shared],
    "datetime": datetime.datetime(2026, 11, 28, 16, 5, 9, 250000),
    "aware": datetime.datetime(2026, 11, 28, 16, 5, 9, tzinfo=datetime.timezone.utc),
    "india": datetime.datetime(2026, 1, 2, 3, 4, 5, tzinfo=datetime.timezone(datetime.timedelta(hours=5, minutes=30))),
    "date": datetime.date(2026, 11, 28),
    "time": datetime.time(16, 5, 9, 123456),
    "delta": datetime.timedelta(days=1, seconds=5),
    "decimal": decimal.Decimal("12345.6789"),
    "ordered": collections.OrderedDict([("z", 1), ("a", 2)]),
    "default": collections.defaultdict(list, {"k": [1]}),
    "counter": collections.Counter({"x": 2}),
    "pug": Pug(),
    "slotted": Slotted(),
    7: "int key",
}
for protocol in range(6):
    write("Pickle/everything-p%d.pickle" % protocol, pickle.dumps(everything, protocol=protocol))
recursive = [1]
recursive.append(recursive)
write("Pickle/recursive.pickle", pickle.dumps(recursive, protocol=4))
write("Pickle/text.pickle", pickle.dumps("just text", protocol=2))
write("Pickle/framed-big.pickle", pickle.dumps(list(range(3000)), protocol=5))

# MARK: MessagePack

sample = {
    "name": "Biscuit",
    "age": 3,
    "weight": 8.25,
    "good": True,
    "bad": False,
    "nothing": None,
    "toys": ["ball", "rope"],
    "owner": {"name": "Sam", "since": 2019},
    "negative": -33,
    "big": 18446744073709551615,
    "small": -9223372036854775808,
    "photo": b"\x89PNG\x00\x01",
    "unicode": "pug ☕",
}
write("MessagePack/sample.msgpack", msgpack.packb(sample, use_bin_type=True))
write("MessagePack/single-floats.msgpack", msgpack.packb([1.5, 0.1, -2.0], use_single_float=True))
write("MessagePack/ext.msgpack", msgpack.packb(msgpack.ExtType(5, b"\x01\x02\x03"), use_bin_type=True))
write("MessagePack/timestamps.msgpack", msgpack.packb([
    msgpack.Timestamp(1_764_345_909, 0),
    msgpack.Timestamp(1_764_345_909, 250_000_000),
    msgpack.Timestamp(-1, 500_000_000),
    msgpack.Timestamp(20_000_000_000, 1),
]))
write("MessagePack/sizes.msgpack", msgpack.packb({
    "str8": "x" * 40, "str16": "y" * 300,
    "array16": list(range(20)), "map16": {str(key): key for key in range(20)},
    "bin8": b"\x01" * 3, "bin16": b"\x02" * 300,
    "ints": [0, 127, 128, 255, 256, 65535, 65536, 4294967295, 4294967296, -1, -32, -33, -128, -129, -32768, -32769, -2147483648, -2147483649],
}, use_bin_type=True))
inner = msgpack.packb({"name": "Biscuit", "toys": ["ball", "rope"] * 20, "note": "compressed by a .NET app " * 10}, use_bin_type=True)
block = bytes(cramjam.lz4.compress_block(inner, store_size=False))
write("MessagePack/lz4-block.msgpack", msgpack.packb(msgpack.ExtType(99, b"\xd2" + struct.pack(">i", len(inner)) + block)))
half = len(inner) // 2
parts = [inner[:half], inner[half:]]
sizes = b"".join(msgpack.packb(len(part)) for part in parts)
blocks = [bytes(cramjam.lz4.compress_block(part, store_size=False)) for part in parts]
write("MessagePack/lz4-block-array.msgpack", msgpack.packb([msgpack.ExtType(98, sizes)] + blocks, use_bin_type=True))
write("MessagePack/lz4-inner.msgpack", inner)

# MARK: Protocol Buffers

here = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(here, "kennel.txt"), "rb") as file:
    kennel = file.read()
write("Protobuf/kennel.pb", run(["protoc", "--proto_path=" + here, "--encode=kennel.Kennel", "kennel.proto"], kennel))
write("Protobuf/owner.pb", run(["protoc", "--proto_path=" + here, "--encode=kennel.Owner", "kennel.proto"], b'name: "Sam" since: 2019'))
