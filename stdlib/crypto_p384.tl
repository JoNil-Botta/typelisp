;# P-384 (secp384r1) parameters for public, variable-time arithmetic.
;#
;# `curve` supplies `crypto_prime_curve`'s arithmetic with the P-384 constants;
;# that module's header states the contract. Only public data (signatures,
;# digests, public keys) may reach it: there is no secret-scalar path for P-384.
;#
;# Usage: internal TLS/X.509 cryptography modules.
(import stdlib.crypto_prime_curve as prime_curve)

;: The field prime p = 2^384 - 2^128 - 2^96 + 2^32 - 1 (SP 800-186 3.2.1.4).
(define (field-modulus) : prime_curve.Modulus
  (prime_curve.Modulus
    (array
      0xffffffff
      0x00000000
      0x00000000
      0xffffffff
      0xfffffffe
      0xffffffff
      0xffffffff
      0xffffffff
      0xffffffff
      0xffffffff
      0xffffffff
      0xffffffff)
    (array
      0x00000001
      0xfffffffe
      0x00000000
      0x00000002
      0x00000000
      0xfffffffe
      0x00000000
      0x00000002
      0x00000001
      0x00000000
      0x00000000
      0x00000000)
    (cast 1 : u64)
    12))

;: The group order n = 0xffffffffffffffffffffffffffffffffffffffffffffffff
;: c7634d81f4372ddf581a0db248b0a77aecec196accc52973.
(define (order-modulus) : prime_curve.Modulus
  (prime_curve.Modulus
    (array
      0xccc52973
      0xecec196a
      0x48b0a77a
      0x581a0db2
      0xf4372ddf
      0xc7634d81
      0xffffffff
      0xffffffff
      0xffffffff
      0xffffffff
      0xffffffff
      0xffffffff)
    (array
      0x19b409a9
      0x2d319b24
      0xdf1aa419
      0xff3d81e5
      0xfcb82947
      0xbc3e483a
      0x4aab1cc5
      0xd40d4917
      0x28266895
      0x3fb05b7a
      0x2b39bf21
      0x0c84ee01)
    (cast 0xe88fdc45 : u64)
    12))

;: The P-384 parameters. The residues are the Montgomery forms of 1, of
;: b = 0xb3312fa7e23ee7e4988e056be3f82d19181d9c6efe814112
;:       0314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef, and of the generator
;: Gx = 0xaa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b98
;:        59f741e082542a385502f25dbf55296c3a545e3872760ab7,
;: Gy = 0x3617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147c
;:        e9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5f.
(define (curve) : prime_curve.Curve
  (prime_curve.Curve
    (field-modulus)
    (order-modulus)
    (prime_curve.Residue
      (array
        0x00000001
        0xffffffff
        0xffffffff
        0x00000000
        0x00000001
        0x00000000
        0x00000000
        0x00000000
        0x00000000
        0x00000000
        0x00000000
        0x00000000))
    (prime_curve.Residue
      (array
        0x9d412dcc
        0x08118871
        0x7a4c32ec
        0xf729add8
        0x1920022e
        0x77f2209b
        0x94938ae2
        0xe3374bee
        0x1f022094
        0xb62b21f4
        0x604fbff9
        0xcd08114b))
    (prime_curve.Residue
      (array
        0x49c0b528
        0x3dd07566
        0xa0d6ce38
        0x20e378e2
        0x541b4d6e
        0x879c3afc
        0x59a30eff
        0x64548684
        0x614ede2b
        0x812ff723
        0x299e1513
        0x4d3aadc2))
    (prime_curve.Residue
      (array
        0x4b03a4fe
        0x23043dad
        0x7bb4a9ac
        0xa1bfa8bf
        0x2e83b050
        0x8bade756
        0x68f4ffd9
        0xc6c35219
        0x3969a840
        0xdd800226
        0x5a15c5e9
        0x2b78abc2))))