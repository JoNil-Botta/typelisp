#!/usr/bin/env python3
"""Regenerate the RSA CRT key fixtures embedded in stdlib/crypto_rsa_private.tl.

Standard library only, deterministic seed. Prints TypeLisp `(cfg test ...)`
definitions of minimal big-endian hex strings (OpenSSH unsigned component
form). Every expected representative comes from Python's `pow(m, d, n)`,
independent of the module under test.
Usage: python3 -I tests/fixtures/rsa-secret/generate_crt_keys.py
"""
import math
import random

RNG = random.Random(7356)
E = 65537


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


def prime(bits, top_two=True):
    """A prime of exactly `bits` bits coprime to E; OpenSSH-style top bits."""
    while True:
        c = RNG.getrandbits(bits) | (1 << (bits - 1)) | 1
        if top_two:
            c |= 1 << (bits - 2)
        if (c - 1) % E and probable_prime(c):
            return c


def hexstr(value):
    text = format(value, "x")
    return text if len(text) % 2 == 0 else "0" + text


def emit(name, value):
    print('(cfg test (define fx-%s : String "%s"))' % (name, hexstr(value)))


def key(tag, p, q, use_phi=False):
    n = p * q
    modulus = (p - 1) * (q - 1) if use_phi else math.lcm(p - 1, q - 1)
    d = pow(E, -1, modulus)
    for name, value in (("n", n), ("d", d), ("iqmp", pow(q, -1, p)), ("p", p), ("q", q)):
        emit("%s-%s" % (tag, name), value)
    return n, d


def signatures(tag, n, d):
    for index, m in enumerate((RNG.randrange(n), RNG.randrange(n), n - 1)):
        emit("%s-m%d" % (tag, index), m)
        emit("%s-s%d" % (tag, index), pow(m, d, n))


# Valid keys: 2048 with p > q and d mod lambda; 2048 with p < q and d mod
# phi; 3072; and a 2049-bit modulus with a one-bit factor imbalance.
p, q = sorted((prime(1024), prime(1024)), reverse=True)
n_a, d_a = key("a2048", p, q)
signatures("a2048", n_a, d_a)
p_a, q_a = p, q
p, q = sorted((prime(1024), prime(1024)))
n_b, d_b = key("b2048", p, q, use_phi=True)
signatures("b2048", n_b, d_b)
p, q = prime(1536), prime(1536)
n_c, d_c = key("c3072", p, q)
signatures("c3072", n_c, d_c)
while True:
    p, q = prime(1025), prime(1024)
    if (p * q).bit_length() == 2049:
        break
n_d, d_d = key("d2049", p, q)
signatures("d2049", n_d, d_d)

# Invalid keys. Each reaches exactly one rejection stage.
dup = prime(1024)
emit("dup-n", dup * dup)
emit("dup-p", dup)
while True:
    composite = prime(512) * prime(512)
    if composite.bit_length() == 1024 and (composite - 1) % E:
        break
assert not probable_prime(composite)
key("composite", composite, q_a)
while True:
    p, q = prime(1026), prime(1024)
    if (p * q).bit_length() == 2050:
        break
key("wide", p, q)
emit("a2048-n-plus-2", n_a + 2)
emit("a2048-d-plus-2", d_a + 2)
emit("a2048-iqmp-plus-1", pow(q_a, -1, p_a) + 1)
emit("a2048-p-plus-1", p_a + 1)

# Factor-separation boundary: odd non-prime factors around 2^(1024-100).
base = 3 * (1 << 1022) + 1
emit("sep-p", base)
for name, gap in (("below", (1 << 924) - 2), ("equal", 1 << 924), ("above", (1 << 924) + 2)):
    emit("sep-%s-q" % name, base + gap)
    emit("sep-%s-n" % name, base * (base + gap))

# Factor floor, checked directly against the policy with a 2046-bit bound.
emit("floor-p", (1 << 1022) + 1)
emit("floor-q", (1 << 1022) + (1 << 1000) + 1)
