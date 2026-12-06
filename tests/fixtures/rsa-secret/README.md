# RSA secret-kernel fixture generators

These seeded Python generators produce the vectors embedded in the inline tests of
`stdlib/crypto_rsa_arith.tl`, `stdlib/crypto_rsa_private.tl` and `stdlib/crypto_rsa_sign.tl`.
They are kept here as source, not as committed `.py` files, because the repository's
implementation language is TypeLisp only. To rerun one, copy its block into a file under
`target/exp/<slug>/` and run `python3 -I target/exp/<slug>/<name>.py`; it prints the TypeLisp
fixture text to standard output.

## `generate_kat.py`

```python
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
```

## `generate_crt_keys.py`

```python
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
```

## `generate_sign_vectors.py`

```python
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
```
