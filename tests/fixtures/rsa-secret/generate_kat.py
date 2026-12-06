#!/usr/bin/env python3
"""Regenerate the known-answer vectors embedded in stdlib/crypto_rsa_arith.tl.

Standard library only, deterministic seed. Prints TypeLisp `(cfg test ...)`
definitions of big-endian hex strings; every expected value comes from
Python's integer arithmetic and `pow`, independent of the kernel.
Usage: python3 -I tests/fixtures/rsa-secret/generate_kat.py
"""
import random

RNG = random.Random(7443)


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
        a = RNG.randrange(2, n - 1)
        x = pow(a, d, n)
        if x in (1, n - 1):
            continue
        for _ in range(s - 1):
            x = x * x % n
            if x == n - 1:
                break
        else:
            return False
    return True


def strong_probable(n, base):
    d, s = n - 1, 0
    while d % 2 == 0:
        d, s = d // 2, s + 1
    x = pow(base, d, n)
    if x in (1, n - 1):
        return True
    for _ in range(s - 1):
        x = x * x % n
        if x == n - 1:
            return True
    return False


def prime(bits):
    while True:
        c = RNG.getrandbits(bits) | (1 << (bits - 1)) | 1
        if probable_prime(c):
            return c


def emit(name, value, octets):
    print('(cfg test (define kat-%s : String "%s"))' % (name, format(value, "0%dx" % (2 * octets))))


def factor_vectors(tag, class_bits, prime_bits, full):
    octets = class_bits // 16
    p = prime(prime_bits)
    a = RNG.randrange(p)
    b = RNG.randrange(p)
    dense = RNG.getrandbits(class_bits // 2) | (1 << (class_bits // 2 - 1))
    sparse = (1 << (prime_bits - 3)) | (1 << 77) | 5
    maximum = (1 << (class_bits // 2)) - 1
    wide = RNG.getrandbits(class_bits + 256)
    for name, value, width in (
        ("p", p, octets),
        ("a", a, octets),
        ("b", b, octets),
        ("ab", a * b % p, octets),
        ("dense", dense, octets),
        ("a-dense", pow(a, dense, p), octets),
        ("sparse", sparse, octets),
        ("a-sparse", pow(a, sparse, p), octets),
        ("a-max", pow(a, maximum, p), octets),
        ("a-inv", pow(a, p - 2, p), octets),
        ("wide", wide, octets * 2 + 32),
        ("wide-p", wide % p, octets),
        ("ones-p", ((1 << (class_bits + 256)) - 1) % p, octets),
        ("near", (((1 << (class_bits + 256)) - 1) // p) * p - 1, octets * 2 + 32),
        ("near-p", ((((1 << (class_bits + 256)) - 1) // p) * p - 1) % p, octets),
    ):
        if full or name in ("p", "a", "b", "ab", "dense", "a-dense", "a-max", "a-inv"):
            emit("%s-%s" % (tag, name), value, width)


def crt_vectors():
    e = 65537
    while True:
        p, q = prime(1024), prime(1024)
        if p != q and (p * q).bit_length() == 2048 and (p - 1) % e and (q - 1) % e:
            break
    n = p * q
    d = pow(e, -1, (p - 1) * (q - 1))
    m = RNG.randrange(n)
    s = pow(m, d, n)
    composite = prime(512) * prime(512)
    assert not strong_probable(composite, 2) and not strong_probable(561, 2)
    for name, value, width in (
        ("p", p, 128),
        ("q", q, 128),
        ("n", n, 256),
        ("dp", d % (p - 1), 128),
        ("dq", d % (q - 1), 128),
        ("qinv", pow(q, -1, p), 128),
        ("m", m, 256),
        ("s", s, 256),
        ("composite", composite, 128),
        ("carmichael", 561, 128),
    ):
        emit("crt-%s" % name, value, width)


factor_vectors("f1024", 2048, 1024, True)
factor_vectors("f1536", 3072, 1530, False)
factor_vectors("f2048", 4096, 2048, False)
crt_vectors()


def modulus_vectors(tag, bits):
    """A full-width odd public modulus with s and m = s^e mod n for the
    release fault check; no factorization is needed."""
    octets = bits // 8
    n = RNG.getrandbits(bits) | (1 << (bits - 1)) | 1
    s = RNG.randrange(n)
    for name, value in (("n", n), ("s", s), ("m", pow(s, 65537, n))):
        emit("%s-%s" % (tag, name), value, octets)


# Appended after the original vectors so their seeded stream is unchanged.
factor_vectors("f4096", 8192, 4096, False)
modulus_vectors("m8192", 8192)
