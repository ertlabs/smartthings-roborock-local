# -*- coding: utf-8 -*-
"""Runs src/roborock.lua in a real Lua and checks the frames it builds against
ones built by python-roborock, byte for byte.

The Edge platform modules are not available off-hub, so the few this file
touches are stubbed: st.security is backed by the same AES the reference uses,
st.json by Python's, cosock and log by nothing at all. What is under test --
the framing, the key schedule, the CRC, the padding, the parser -- is the real
code that ships.

    python -m pip install lupa pycryptodome python-roborock
    python tests/frames_test.py
"""
import io
import json as pyjson
import os
import sys

from Crypto.Cipher import AES
from lupa import LuaRuntime

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "src")

# encoding=None keeps Lua strings as Python bytes. Frames are binary and do not
# survive being decoded as text.
lua = LuaRuntime(encoding=None, unpack_returned_tuples=True)


def _aes(data, key, opts, encrypt):
    cipher = opts[b"cipher"]
    iv = opts[b"iv"] if b"iv" in dict(opts) else b"\0" * 16
    if cipher == b"aes128-ecb":
        engine = AES.new(key, AES.MODE_ECB)
    elif cipher == b"aes128-cbc":
        engine = AES.new(key, AES.MODE_CBC, iv)
    else:
        return None
    return engine.encrypt(data) if encrypt else engine.decrypt(data)


security = lua.eval(b"{}")
security[b"encrypt_bytes"] = lambda d, k, o: _aes(d, k, o, True)
security[b"decrypt_bytes"] = lambda d, k, o: _aes(d, k, o, False)

st_json = lua.eval(b"{}")


def _encode(table):
    # The driver only ever encodes flat objects, which is all this needs to be.
    out = {}
    for key, value in table.items():
        key = key.decode() if isinstance(key, bytes) else key
        if hasattr(value, "items"):
            value = {
                (k.decode() if isinstance(k, bytes) else k):
                    (v.decode() if isinstance(v, bytes) else v)
                for k, v in value.items()
            }
        elif isinstance(value, bytes):
            value = value.decode()
        out[key] = value
    return pyjson.dumps(out, separators=(",", ":")).encode()


st_json[b"encode"] = _encode
st_json[b"decode"] = lambda s: lua.table_from(pyjson.loads(s.decode()))

log = lua.eval(b"{}")
for level in (b"info", b"warn", b"debug", b"error"):
    log[level] = lambda *a: None

loaded = lua.eval(b"package.loaded")
loaded[b"st.security"] = security
loaded[b"st.json"] = st_json
loaded[b"log"] = log
loaded[b"cosock"] = lua.eval(b"{ socket = {} }")

# The source is handed to Lua as text rather than loaded by path: this tree
# lives under a directory with non-ASCII characters in its name, and the path
# does not survive the trip into the Lua state intact.
compile_lua = lua.eval(b"function(src, name) return assert(load(src, name)) end")


def load_module(name):
    with io.open(os.path.join(SRC, name + ".lua"), encoding="utf-8") as handle:
        source = handle.read().encode("utf-8")
    module = compile_lua(source, name.encode())()
    loaded[name.encode()] = module
    return module


load_module("md5")
rb = load_module("roborock")

KEY = b"TESTKEY123456789"
TS = 1700000000


def reference(seq, random, ts, protocol, payload):
    from roborock.protocol import create_local_encoder
    from roborock.roborock_message import RoborockMessage

    encode = create_local_encoder(local_key=KEY.decode(), connect_nonce=random, ack_nonce=None)
    return encode(RoborockMessage(protocol=protocol, version=b"1.0", random=random,
                                  seq=seq, timestamp=ts, payload=payload))


CASES = [
    ("hello, empty payload", 1, 12345, TS, 0, b""),
    ("ping, empty payload", 2, 12345, TS, 2, b""),
    ("one block of payload", 3, 12345, TS, 101,
     b'{"dps":{"101":"{\\"id\\":10001,\\"method\\":\\"get_status\\",\\"params\\":[]}"},"t":1700000000}'),
    ("the local command protocol, 4", 7, 31000, TS, 4,
     b'{"dps":{"101":"{\\"id\\":12345,\\"method\\":\\"get_status\\",\\"params\\":[]}"},"t":1700000000}'),
    ("payload spanning many blocks", 9, 20000, TS, 4,
     b'{"dps":{"101":"' + b"x" * 300 + b'"},"t":1700000000}'),
    ("payload exactly on a block boundary", 10, 20000, TS, 4, b"A" * 32),
]

failures = 0
print("%-40s %s" % ("case", "result"))
print("-" * 58)

for name, seq, random, ts, protocol, payload in CASES:
    ours = rb._build(seq, random, ts, protocol, payload, KEY)
    # The library distinguishes "no payload" (None) from "a payload of zero
    # bytes" (b""), and only the first leaves out the length field. Its own
    # hello passes neither, i.e. None, which is the short form the device
    # answered to over the wire.
    theirs = reference(seq, random, ts, protocol, payload or None)
    ok = ours == theirs
    failures += 0 if ok else 1
    print("%-40s %s" % (name, "same" if ok else "DIFFERENT"))
    if not ok:
        print("    reference:", theirs.hex())
        print("    ours     :", ours.hex())

PAYLOAD = b'{"dps":{"102":"{\\"id\\":42,\\"result\\":[\\"ok\\"]}"},"t":1700000000}'


def check(name, condition):
    global failures
    failures += 0 if condition else 1
    print("%-40s %s" % (name, "same" if condition else "DIFFERENT"))


frame = rb._build(11, 20000, TS, 4, PAYLOAD, KEY)
frames, leftover = rb._parse(frame, KEY)
check("round trip through the parser",
      len(frames) == 1 and frames[1][b"text"] == PAYLOAD and leftover == b"")

# What a real socket hands back: more than one frame per read, and the last
# one cut in half.
pair = frame + rb._build(12, 20000, TS, 4, PAYLOAD, KEY)
frames, leftover = rb._parse(pair + frame[:10], KEY)
check("two frames and a partial one", len(frames) == 2 and leftover == frame[:10])

# An empty-payload frame has no length field at all, so the parser has to
# stop at 21 bytes rather than read a length that is not there.
frames, leftover = rb._parse(rb._build(13, 20000, TS, 0, b"", KEY), KEY)
check("empty frame parses as empty",
      len(frames) == 1 and frames[1][b"text"] == b"" and frames[1][b"protocol"] == 0)

expected = "".join(("%08x" % TS)[i] for i in [5, 6, 3, 7, 1, 2, 0, 4]).encode()
check("timestamp shuffle", rb._scrambled_timestamp(TS) == expected)

# CRC-32 of "123456789" is the standard check value for this polynomial.
check("crc32 check value", rb._crc32(b"123456789") == 0xCBF43926)

print()
print("FAILURES:", failures)
sys.exit(1 if failures else 0)
