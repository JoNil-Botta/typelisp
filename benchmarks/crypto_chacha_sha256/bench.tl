;# benchmarks/crypto_chacha_sha256/bench.tl - ChaCha20 + chained SHA-256 kernel.
;#
;# Equivalent to benchmarks/crypto_chacha_sha256/baseline.c. Verifies the RFC 8439
;# Section 2.3.2 ChaCha20 block test vector and FIPS 180-4 SHA-256 "abc" vector,
;# then encrypts a deterministic heap-allocated byte buffer in rounds with RFC 8439
;# ChaCha20 (20 rounds, 16x u32 ARX state) chained with FIPS 180-4 SHA-256 (64-round
;# u32 compression), asserts byte-exact ChaCha20 decrypt roundtrip on the final
;# round, and prints a wrapping 64-bit FNV-1a checksum.
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector u8 core) as u8vec)

(define cc-hash-basis : u64
  0xcbf29ce484222325)
(define cc-hash-prime : u64
  1099511628211)
(define cc-sha256-k : (Array u32 64)
  (array
    0x428a2f98
    0x71374491
    0xb5c0fbcf
    0xe9b5dba5
    0x3956c25b
    0x59f111f1
    0x923f82a4
    0xab1c5ed5
    0xd807aa98
    0x12835b01
    0x243185be
    0x550c7dc3
    0x72be5d74
    0x80deb1fe
    0x9bdc06a7
    0xc19bf174
    0xe49b69c1
    0xefbe4786
    0x0fc19dc6
    0x240ca1cc
    0x2de92c6f
    0x4a7484aa
    0x5cb0a9dc
    0x76f988da
    0x983e5152
    0xa831c66d
    0xb00327c8
    0xbf597fc7
    0xc6e00bf3
    0xd5a79147
    0x06ca6351
    0x14292967
    0x27b70a85
    0x2e1b2138
    0x4d2c6dfc
    0x53380d13
    0x650a7354
    0x766a0abb
    0x81c2c92e
    0x92722c85
    0xa2bfe8a1
    0xa81a664b
    0xc24b8b70
    0xc76c51a3
    0xd192e819
    0xd6990624
    0xf40e3585
    0x106aa070
    0x19a4c116
    0x1e376c08
    0x2748774c
    0x34b0bcb5
    0x391c0cb3
    0x4ed8aa4a
    0x5b9cca4f
    0x682e6ff3
    0x748f82ee
    0x78a5636f
    0x84c87814
    0x8cc70208
    0x90befffa
    0xa4506ceb
    0xbef9a3f7
    0xc67178f2))

(define (cc-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) cc-hash-prime))

(define (cc-rotl32 [x : u32] [n : u32]) : u32
  (bit-or (shl x n) (shr x (- 32 n))))

(define (cc-rotr32 [x : u32] [n : u32]) : u32
  (bit-or (shr x n) (shl x (- 32 n))))

(define (cc-load-le32 [buf : (& (Slice u8))] [off : i64]) : u32
  (bit-or
    (cast (array-ref buf off) : u32)
    (shl (cast (array-ref buf (+ off 1)) : u32) 8)
    (shl (cast (array-ref buf (+ off 2)) : u32) 16)
    (shl (cast (array-ref buf (+ off 3)) : u32) 24)))

(define (cc-xor-le32 [buf : (&mut (Slice u8))] [off : i64] [k : u32]) : unit
  (let
    [cur : u32
      (bit-or
        (cast (array-ref buf off) : u32)
        (shl (cast (array-ref buf (+ off 1)) : u32) 8)
        (shl (cast (array-ref buf (+ off 2)) : u32) 16)
        (shl (cast (array-ref buf (+ off 3)) : u32) 24))]
    [v : u32 (bit-xor cur k)]
    (set! (array-ref buf off) (cast (bit-and v 255) : u8))
    (set! (array-ref buf (+ off 1)) (cast (bit-and (shr v 8) 255) : u8))
    (set! (array-ref buf (+ off 2)) (cast (bit-and (shr v 16) 255) : u8))
    (set! (array-ref buf (+ off 3)) (cast (bit-and (shr v 24) 255) : u8))))

(define (cc-load-be32 [buf : (& (Slice u8))] [off : i64]) : u32
  (bit-or
    (shl (cast (array-ref buf off) : u32) 24)
    (shl (cast (array-ref buf (+ off 1)) : u32) 16)
    (shl (cast (array-ref buf (+ off 2)) : u32) 8)
    (cast (array-ref buf (+ off 3)) : u32)))

(define (cc-store-be32 [buf : (&mut (Slice u8))] [off : i64] [v : u32]) : unit
  (set! (array-ref buf off) (cast (bit-and (shr v 24) 255) : u8))
  (set! (array-ref buf (+ off 1)) (cast (bit-and (shr v 16) 255) : u8))
  (set! (array-ref buf (+ off 2)) (cast (bit-and (shr v 8) 255) : u8))
  (set! (array-ref buf (+ off 3)) (cast (bit-and v 255) : u8)))

(define (cc-qr
  [x : (&mut (Array u32 16))]
  [ia : i64]
  [ib : i64]
  [ic : i64]
  [id : i64]) : unit
  (let
    [a : u32 (array-ref x ia)]
    [b : u32 (array-ref x ib)]
    [c : u32 (array-ref x ic)]
    [d : u32 (array-ref x id)]
    (set! a (+ a b))
    (set! d (cc-rotl32 (bit-xor d a) 16))
    (set! c (+ c d))
    (set! b (cc-rotl32 (bit-xor b c) 12))
    (set! a (+ a b))
    (set! d (cc-rotl32 (bit-xor d a) 8))
    (set! c (+ c d))
    (set! b (cc-rotl32 (bit-xor b c) 7))
    (set! (array-ref x ia) a)
    (set! (array-ref x ib) b)
    (set! (array-ref x ic) c)
    (set! (array-ref x id) d)))

(define (cc-chacha20-block
  [key : (& (Array u32 8))]
  [counter : u32]
  [nonce : (& (Array u32 3))]
  [out : (&mut (Array u32 16))]) : unit
  (let
    [init : (Array u32 16)
      (array
        0x61707865
        0x3320646e
        0x79622d32
        0x6b206574
        (array-ref key 0)
        (array-ref key 1)
        (array-ref key 2)
        (array-ref key 3)
        (array-ref key 4)
        (array-ref key 5)
        (array-ref key 6)
        (array-ref key 7)
        counter
        (array-ref nonce 0)
        (array-ref nonce 1)
        (array-ref nonce 2))]
    [x : (Array u32 16) init]
    [r : i64 0]
    (while (< r 10)
      (cc-qr (&mut x) 0 4 8 12)
      (cc-qr (&mut x) 1 5 9 13)
      (cc-qr (&mut x) 2 6 10 14)
      (cc-qr (&mut x) 3 7 11 15)
      (cc-qr (&mut x) 0 5 10 15)
      (cc-qr (&mut x) 1 6 11 12)
      (cc-qr (&mut x) 2 7 8 13)
      (cc-qr (&mut x) 3 4 9 14)
      (set! r (+ r 1)))
    (let
      [i : i64 0]
      (while (< i 16)
        (set! (array-ref out i) (+ (array-ref x i) (array-ref init i)))
        (set! i (+ i 1))))))

(define (cc-chacha20-xor
  [buf : (&mut (Slice u8))]
  [n : i64]
  [key : (& (Array u32 8))]
  [init-counter : u32]
  [nonce : (& (Array u32 3))]) : unit
  (let
    [ks : (Array u32 16) (make-array u32 16)]
    [ctr : u32 init-counter]
    [off : i64 0]
    (while (<= (+ off 64) n)
      (cc-chacha20-block key ctr nonce (&mut ks))
      (let
        [w : i64 0]
        (while (< w 16)
          (cc-xor-le32 buf (+ off (* w 4)) (array-ref ks w))
          (set! w (+ w 1))))
      (set! ctr (+ ctr 1))
      (set! off (+ off 64)))
    (when
      (< off n)
      (cc-chacha20-block key ctr nonce (&mut ks))
      (let
        [j : i64 0]
        [rem : i64 (- n off)]
        (while (< j rem)
          (let
            [word : u32 (array-ref ks (shr j 2))]
            [shift : u32 (cast (shl (bit-and j 3) 3) : u32)]
            [kb : u8 (cast (bit-and (shr word shift) 255) : u8)]
            (set!
              (array-ref buf (+ off j))
              (bit-xor (array-ref buf (+ off j)) kb)))
          (set! j (+ j 1)))))))

(define (cc-sha256-compress
  [state : (&mut (Array u32 8))]
  [block : (& (Slice u8))]
  [off : i64]) : unit
  (let
    [w : (Array u32 64) (make-array u32 64)]
    [i : i64 0]
    (while (< i 16)
      (set! (array-ref w i) (cc-load-be32 block (+ off (* i 4))))
      (set! i (+ i 1)))
    (while (< i 64)
      (let
        [w15 : u32 (array-ref w (- i 15))]
        [w2 : u32 (array-ref w (- i 2))]
        [s0 : u32 (bit-xor (cc-rotr32 w15 7) (cc-rotr32 w15 18) (shr w15 3))]
        [s1 : u32 (bit-xor (cc-rotr32 w2 17) (cc-rotr32 w2 19) (shr w2 10))]
        (set!
          (array-ref w i)
          (+ (array-ref w (- i 16)) s0 (array-ref w (- i 7)) s1)))
      (set! i (+ i 1)))
    (let
      [a : u32 (array-ref state 0)]
      [b : u32 (array-ref state 1)]
      [c : u32 (array-ref state 2)]
      [d : u32 (array-ref state 3)]
      [e : u32 (array-ref state 4)]
      [f : u32 (array-ref state 5)]
      [g : u32 (array-ref state 6)]
      [h : u32 (array-ref state 7)]
      [r : i64 0]
      (while (< r 64)
        (let
          [s1 : u32 (bit-xor (cc-rotr32 e 6) (cc-rotr32 e 11) (cc-rotr32 e 25))]
          [ch : u32 (bit-xor (bit-and e f) (bit-and (bit-not e) g))]
          [t1 : u32 (+ h s1 ch (array-ref cc-sha256-k r) (array-ref w r))]
          [s0 : u32 (bit-xor (cc-rotr32 a 2) (cc-rotr32 a 13) (cc-rotr32 a 22))]
          [maj : u32 (bit-xor (bit-and a b) (bit-and a c) (bit-and b c))]
          [t2 : u32 (+ s0 maj)]
          (set! h g)
          (set! g f)
          (set! f e)
          (set! e (+ d t1))
          (set! d c)
          (set! c b)
          (set! b a)
          (set! a (+ t1 t2)))
        (set! r (+ r 1)))
      (set! (array-ref state 0) (+ (array-ref state 0) a))
      (set! (array-ref state 1) (+ (array-ref state 1) b))
      (set! (array-ref state 2) (+ (array-ref state 2) c))
      (set! (array-ref state 3) (+ (array-ref state 3) d))
      (set! (array-ref state 4) (+ (array-ref state 4) e))
      (set! (array-ref state 5) (+ (array-ref state 5) f))
      (set! (array-ref state 6) (+ (array-ref state 6) g))
      (set! (array-ref state 7) (+ (array-ref state 7) h)))))

(define (cc-sha256
  [data : (& (Slice u8))]
  [n : i64]
  [out : (&mut (Array u32 8))]) : unit
  (set! (array-ref out 0) 0x6a09e667)
  (set! (array-ref out 1) 0xbb67ae85)
  (set! (array-ref out 2) 0x3c6ef372)
  (set! (array-ref out 3) 0xa54ff53a)
  (set! (array-ref out 4) 0x510e527f)
  (set! (array-ref out 5) 0x9b05688c)
  (set! (array-ref out 6) 0x1f83d9ab)
  (set! (array-ref out 7) 0x5be0cd19)
  (let
    [off : i64 0]
    [tail : (Array u8 64) (make-array u8 64)]
    (while (<= (+ off 64) n)
      (cc-sha256-compress out data off)
      (set! off (+ off 64)))
    (let
      [rem : i64 (- n off)]
      [i : i64 0]
      (while (< i rem)
        (set! (array-ref tail i) (array-ref data (+ off i)))
        (set! i (+ i 1)))
      (set! (array-ref tail rem) 128)
      (when
        (>= rem 56)
        (cc-sha256-compress out (& tail) 0)
        (set! i 0)
        (while (< i 64)
          (set! (array-ref tail i) 0)
          (set! i (+ i 1))))
      (let
        [bits : u64 (shl (cast n : u64) 3)]
        (cc-store-be32 (&mut tail) 56 (cast (shr bits 32) : u32))
        (cc-store-be32 (&mut tail) 60 (cast bits : u32))
        (cc-sha256-compress out (& tail) 0)))))

(define (cc-self-test) : unit
  (let
    [key : (Array u32 8)
      (array
        0x03020100
        0x07060504
        0x0b0a0908
        0x0f0e0d0c
        0x13121110
        0x17161514
        0x1b1a1918
        0x1f1e1d1c)]
    [nonce : (Array u32 3) (array 0x09000000 0x4a000000 0x00000000)]
    [blk : (Array u32 16) (make-array u32 16)]
    [exp-cc : (Array u32 16)
      (array
        0xe4e7f110
        0x15593bd1
        0x1fdd0f50
        0xc47120a3
        0xc7f4d1c7
        0x0368c033
        0x9aaa2204
        0x4e6cd4c3
        0x466482d2
        0x09aa9f07
        0x05d7c214
        0xa2028bd9
        0xd19c12b5
        0xb94e16de
        0xe883d0cb
        0x4e3c50a2)]
    [abc : (Array u8 3) (array 97 98 99)]
    [dig : (Array u32 8) (make-array u32 8)]
    [exp-sha : (Array u32 8)
      (array
        0xba7816bf
        0x8f01cfea
        0x414140de
        0x5dae2223
        0xb00361a3
        0x96177a9c
        0xb410ff61
        0xf20015ad)]
    [i : i64 0]
    (cc-chacha20-block (& key) 1 (& nonce) (&mut blk))
    (while (< i 16)
      (when
        (!= (array-ref blk i) (array-ref exp-cc i))
        (io.panic "chacha20 rfc8439 vector mismatch"))
      (set! i (+ i 1)))
    (cc-sha256 (& abc) 3 (&mut dig))
    (set! i 0)
    (while (< i 8)
      (when
        (!= (array-ref dig i) (array-ref exp-sha i))
        (io.panic "sha256 fips180-4 vector mismatch"))
      (set! i (+ i 1)))))

(define (cc-zero-vec [n : i64]) : u8vec.Vec
  (let
    [v : u8vec.Vec (u8vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u8vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (cc-bench [buf-len : i64] [rounds : i64]) : u64
  (cc-self-test)
  (let
    [buf : u8vec.Vec (cc-zero-vec buf-len)]
    [snap : u8vec.Vec (cc-zero-vec buf-len)]
    [key : (Array u32 8)
      (array
        0x243f6a88
        0x85a308d3
        0x13198a2e
        0x03707344
        0xa4093822
        0x299f31d0
        0x082efa98
        0xec4e6c89)]
    [nonce : (Array u32 3) (array 0x452821e6 0x38d01377 0xbe5466cf)]
    [digest : (Array u32 8) (make-array u32 8)]
    [state : u64 0x9e3779b97f4a7c15]
    [acc : u64 cc-hash-basis]
    [i : i64 0]
    [round : i64 0]
    (let
      [bv : (&mut buf (Slice u8)) (u8vec.view-mut (&mut buf))]
      (while (< i buf-len)
        (set! state (+ (* state 6364136223846793005) 1442695040888963407))
        (set! (array-ref bv i) (cast (shr state 56) : u8))
        (set! i (+ i 1))))
    (while (< round rounds)
      (when
        (= round (- rounds 1))
        (let
          [bv : (& buf (Slice u8)) (u8vec.view (& buf))]
          [sv : (&mut snap (Slice u8)) (u8vec.view-mut (&mut snap))]
          (set! i 0)
          (while (< i buf-len)
            (set! (array-ref sv i) (array-ref bv i))
            (set! i (+ i 1)))))
      (let
        [ctr : u32 (cast (+ round 1) : u32)]
        (cc-chacha20-xor
          (u8vec.view-mut (&mut buf))
          buf-len
          (& key)
          ctr
          (& nonce))
        (cc-sha256 (u8vec.view (& buf)) buf-len (&mut digest))
        (set! i 0)
        (while (< i 8)
          (set! acc (cc-mix acc (cast (array-ref digest i) : u64)))
          (set! i (+ i 1)))
        (let
          [bv : (& buf (Slice u8)) (u8vec.view (& buf))]
          [step : i64
            (if (>= buf-len 32)
              (/ buf-len 8)
              4)]
          [pos : i64 0]
          (while (<= (+ pos 4) buf-len)
            (set! acc (cc-mix acc (cast (cc-load-le32 bv pos) : u64)))
            (set! pos (+ pos step))))
        (if (= round (- rounds 1))
          (begin
            (cc-chacha20-xor
              (u8vec.view-mut (&mut buf))
              buf-len
              (& key)
              ctr
              (& nonce))
            (let
              [bv : (& buf (Slice u8)) (u8vec.view (& buf))]
              [sv : (& snap (Slice u8)) (u8vec.view (& snap))]
              (set! i 0)
              (while (< i buf-len)
                (when
                  (!= (array-ref bv i) (array-ref sv i))
                  (io.panic "chacha20 roundtrip mismatch"))
                (set! i (+ i 1)))))
          (begin
            (set! i 0)
            (while (< i 8)
              (set! (array-ref key i) (array-ref digest i))
              (set! i (+ i 1)))
            (set!
              (array-ref nonce 0)
              (bit-xor (array-ref digest 0) (cast round : u32)))
            (set! (array-ref nonce 1) (+ (array-ref digest 3) 0x9e3779b9))
            (set! (array-ref nonce 2) (bit-xor (array-ref digest 7) 0x85ebca6b)))))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [buf-len : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (cc-bench buf-len rounds))
    0))