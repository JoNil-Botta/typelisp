#!/usr/bin/env python3
"""Regenerate the RSASSA-PKCS1-v1_5 vectors embedded in stdlib/crypto_rsa_sign.tl.

Standard library only, deterministic seed. Prints TypeLisp `(cfg test ...)`
definitions of big-endian hex strings: two-prime keys in OpenSSH component
form, messages, and for SHA-256 and SHA-512 each signature pow(EM, d, n) at
exactly the modulus octet width. EM is built here from hashlib digests and
the RFC 8017 section 9.2 note 1 DigestInfo prefixes, independent of the
module under test.
Usage: python3 -I tests/fixtures/rsa-secret/generate_sign_vectors.py
"""
import hashlib
import math
import random

RNG = random.Random(7358)
E = 65537
PREFIX = {
    "sha256": bytes.fromhex("3031300d060960864801650304020105000420"),
    "sha512": bytes.fromhex("3051300d060960864801650304020305000440"),
}


def probable_prime(n):
    if n < 2:
        return False
    for small in (2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37):
        if n % small == 0:
            return n == small
    d, s = n - 1, 0
    while d % 2 == 0:
        d, s = d // 2, s + 1
    for _ in range(40):
        x = pow(RNG.randrange(2, n - 1), d, n)
        if x in (1, n - 1):
            continue
        for _ in range(s - 1):
            x = x * x % n
            if x == n - 1:
                break
        else:
            return False
    return True


def prime(bits):
    """A prime of exactly `bits` bits, top two bits set, coprime to E."""
    while True:
        c = RNG.getrandbits(bits) | (3 << (bits - 2)) | 1
        if (c - 1) % E and probable_prime(c):
            return c


def hexstr(value, width=None):
    text = format(value, "x")
    if width is not None:
        text = text.rjust(2 * width, "0")
    return text if len(text) % 2 == 0 else "0" + text


def emit(name, text):
    print('(cfg test (define fx-%s : String "%s"))' % (name, text))


def encode(hash_name, message, k):
    t = PREFIX[hash_name] + hashlib.new(hash_name, message).digest()
    assert k >= len(t) + 11
    return b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t


MESSAGES = (
    ("empty", b""),
    ("abc", b"abc"),
    # Longer than one SHA-512 block (128 bytes) and four SHA-256 blocks.
    ("long", bytes(RNG.getrandbits(8) for _ in range(300))),
)
for name, message in MESSAGES:
    emit("msg-%s" % name, message.hex())

def make_key(tag, bits, make_prime):
    while True:
        p, q = make_prime(bits // 2), make_prime(bits // 2)
        if p != q and abs(p - q).bit_length() > bits // 2 - 100:
            break
    n = p * q
    assert n.bit_length() == bits
    d = pow(E, -1, math.lcm(p - 1, q - 1))
    for part, value in (("n", n), ("d", d), ("iqmp", pow(q, -1, p)), ("p", p), ("q", q)):
        emit("%s-%s" % (tag, part), hexstr(value))
    return n, d


def sign(n, d, hash_name, message):
    k = (n.bit_length() + 7) // 8
    em = int.from_bytes(encode(hash_name, message, k), "big")
    s = pow(em, d, n)
    assert pow(s, E, n) == em
    return s, k


KEYS = {}
for tag, bits in (("k2048", 2048), ("k3072", 3072)):
    KEYS[tag] = make_key(tag, bits, prime)
    for hash_name in ("sha256", "sha512"):
        for name, message in MESSAGES:
            s, k = sign(*KEYS[tag], hash_name, message)
            emit("%s-%s-%s" % (tag, hash_name, name), hexstr(s, k))

# Everything below is appended with its own stream so the vectors above
# stay byte-identical.
RNG2 = random.Random(73582)
SIEVE = [c for c in range(3, 20000, 2) if all(c % f for f in range(3, int(c**0.5) + 1, 2))]


def probable_prime2(n):
    if any(n % f == 0 for f in SIEVE):
        return False
    d, s = n - 1, 0
    while d % 2 == 0:
        d, s = d // 2, s + 1
    for _ in range(40):
        x = pow(RNG2.randrange(2, n - 1), d, n)
        if x in (1, n - 1):
            continue
        for _ in range(s - 1):
            x = x * x % n
            if x == n - 1:
                break
        else:
            return False
    return True


def prime2(bits):
    while True:
        c = RNG2.getrandbits(bits) | (3 << (bits - 2)) | 1
        if (c - 1) % E and probable_prime2(c):
            return c


# The 4096 and 8192 classes: one signature per hash.
for tag, bits in (("k4096", 4096), ("k8192", 8192)):
    n, d = make_key(tag, bits, prime2)
    for hash_name, name, message in (("sha256", "abc", b"abc"), ("sha512", "long", MESSAGES[2][1])):
        s, k = sign(n, d, hash_name, message)
        emit("%s-%s-%s" % (tag, hash_name, name), hexstr(s, k))

# I2OSP: a 2048-bit SHA-256 signature whose leading octet is zero.
n, d = KEYS["k2048"]
for counter in range(1 << 16):
    message = b"leading zero %d" % counter
    s, k = sign(n, d, "sha256", message)
    if s < 1 << (8 * (k - 1)):
        emit("msg-leading-zero", message.hex())
        emit("k2048-sha256-leading-zero", hexstr(s, k))
        break
else:
    raise SystemExit("no leading-zero signature found")
