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

for tag, bits in (("k2048", 2048), ("k3072", 3072)):
    while True:
        p, q = prime(bits // 2), prime(bits // 2)
        if p != q and abs(p - q).bit_length() > bits // 2 - 100:
            break
    n = p * q
    assert n.bit_length() == bits
    d = pow(E, -1, math.lcm(p - 1, q - 1))
    k = (bits + 7) // 8
    for part, value in (("n", n), ("d", d), ("iqmp", pow(q, -1, p)), ("p", p), ("q", q)):
        emit("%s-%s" % (tag, part), hexstr(value))
    for hash_name in ("sha256", "sha512"):
        for name, message in MESSAGES:
            em = int.from_bytes(encode(hash_name, message, k), "big")
            s = pow(em, d, n)
            assert pow(s, E, n) == em
            emit("%s-%s-%s" % (tag, hash_name, name), hexstr(s, k))
