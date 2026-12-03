;# Independent Python integer oracle, 88 fixed-size records.
(import stdlib.crypto_curve25519_field as fe)
(import stdlib.crypto_secret as secret)
(cfg compile-profile (import stdlib.profile))

(include-bin corpus "curve25519_vectors.bin")

(define failures : i64
  0)
(define record-offset : i64
  0)

(define (expect [ok : bool]) : unit
  (unless ok (set! failures (+ failures 1))))

(define (byte [offset : i64]) : u8
  (array-ref corpus (+ record-offset offset)))

(define (flag [n : i64]) : u64
  (secret.mask-u64 (cast (byte (+ 384 n)) : u64)))

(unsafe
  (define (load! [dst : (MutPtr u8)] [column : i64]) : unit
    (let
      [i : i64 0]
      (while (< i 32)
        (unsafe
          (ptr-write! (ptr-offset dst i) (byte (+ (* 32 column) i))))
        (set! i (+ i 1))))))

(unsafe
  (define (check!
    [work : fe.FieldWorkspace]
    [buf : (MutPtr u8)]
    [v : fe.Tight]
    [column : i64]) : unit
    (unsafe
      (fe.encode! (ptr-cast buf : (MutPtr (Array u8 32))) v work))
    (let
      [i : i64 0]
      (while (< i 32)
        (expect
          (=
            (unsafe
              (ptr-read (ptr-offset buf i)))
            (byte (+ (* 32 column) i))))
        (set! i (+ i 1))))))

(define (exercise
  [work : fe.FieldWorkspace]
  [a-bytes : (MutPtr u8)]
  [b-bytes : (MutPtr u8)]
  [out : (MutPtr u8)]) : unit
  (unsafe
    (let
      [a : fe.Tight (fe.left work)]
      [b : fe.Tight (fe.right work)]
      [r : fe.Tight (fe.result-slot work)]
      [ap : (Ptr (Array u8 32)) (ptr-cast a-bytes : (Ptr (Array u8 32)))]
      [bp : (Ptr (Array u8 32)) (ptr-cast b-bytes : (Ptr (Array u8 32)))]
      (load! a-bytes 0)
      (load! b-bytes 1)
      (expect (= (fe.canonical-mask (fe.decode-canonical! r ap)) (flag 0)))
      (if (= (flag 0) (cast 0 : u64))
        (expect (= (fe.zero-mask r work) (bit-not (cast 0 : u64))))
        (check! work out r 2))
      (fe.decode-rfc7748! a ap)
      (fe.decode-rfc7748! b bp)
      (check! work out a 2)
      (check! work out b 3)
      (expect
        (=
          (fe.canonical-mask
            (fe.decode-canonical! r (ptr-cast out : (Ptr (Array u8 32)))))
          (bit-not (cast 0 : u64))))
      (expect (= (fe.equal-mask r b work) (bit-not (cast 0 : u64))))
      (expect (= (fe.equal-mask a b work) (flag 3)))
      (expect (= (fe.parity-mask a work) (flag 4)))
      (expect (= (fe.zero-mask a work) (bit-not (flag 1))))
      (let
        [mode : i64 0]
        (while (< mode 3)
          (let
            [d : fe.Tight
              (if (= mode 0)
                r
                (if (= mode 1)
                  a
                  b))]
            [loose : fe.Loose (fe.loose-result work)]
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.add! loose a b)
            (fe.carry! d loose)
            (check! work out d 4)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.subtract! loose a b)
            (fe.carry! d loose)
            (check! work out d 5)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.negate! loose a)
            (fe.carry! d loose)
            (check! work out d 6)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.multiply! d a b work)
            (check! work out d 7)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.square! d a work)
            (check! work out d 8)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.multiply-121665! d a)
            (check! work out d 9)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (expect (= (fe.invert-or-zero! d a work) (flag 1)))
            (check! work out d 10)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (expect (= (fe.sqrt-ratio! d a b work) (flag 2)))
            (check! work out d 11)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.select! d (cast 0 : u64) a b)
            (check! work out d 3)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.select! d (bit-not (cast 0 : u64)) a b)
            (check! work out d 2)
            (fe.decode-rfc7748! a ap)
            (fe.decode-rfc7748! b bp)
            (fe.freeze! d a)
            (check! work out d 2)
            (set! mode (+ mode 1)))))
      (fe.decode-rfc7748! a ap)
      (fe.decode-rfc7748! b bp)
      (fe.swap! (cast 0 : u64) a b)
      (check! work out a 2)
      (check! work out b 3)
      (fe.swap! (bit-not (cast 0 : u64)) a b)
      (check! work out a 3)
      (check! work out b 2)
      (fe.swap! (bit-not (cast 0 : u64)) a a)
      (check! work out a 3)
      (fe.decode-rfc7748! a ap)
      (fe.multiply! a a a work)
      (check! work out a 8)
      (fe.decode-rfc7748! a ap)
      (fe.select! a (flag 1) a a)
      (check! work out a 2)
      (expect (= (fe.sqrt-ratio! a a a work) (flag 1)))
      (expect (= (fe.parity-mask a work) (cast 0 : u64)))
      (fe.square! a a work)
      (ptr-write! b-bytes (cast 1 : u8))
      (let
        [i : i64 1]
        (while (< i 32)
          (ptr-write! (ptr-offset b-bytes i) (cast 0 : u8))
          (set! i (+ i 1))))
      (fe.decode-rfc7748! b bp)
      (expect (= (fe.equal-mask a b work) (flag 1))))))

(define callback-count : i64
  0)

(define (secret-product
  [work : fe.FieldWorkspace]
  [left : (MutPtr u8)]
  [right : (MutPtr u8)]
  [out : (MutPtr u8)]) : unit
  (unsafe
    (expect (= (fe.zero-mask (fe.left work) work) (bit-not (cast 0 : u64))))
    (expect (= (fe.zero-mask (fe.right work) work) (bit-not (cast 0 : u64))))
    (expect
      (= (fe.zero-mask (fe.result-slot work) work) (bit-not (cast 0 : u64)))))
  (unsafe
    (let
      [a : fe.Tight
        (fe.decode-rfc7748!
          (fe.left work)
          (ptr-cast left : (Ptr (Array u8 32))))]
      [b : fe.Tight
        (fe.decode-rfc7748!
          (fe.right work)
          (ptr-cast right : (Ptr (Array u8 32))))]
      (fe.multiply! a a b work)
      (fe.encode! (ptr-cast out : (MutPtr (Array u8 32))) a work)))
  (set! callback-count (+ callback-count 1)))

(define (quad-product
  [work : fe.FieldWorkspace]
  [extra : (& (Array fe.Tight 4))]
  [left : (MutPtr u8)]
  [right : (MutPtr u8)]
  [out : (MutPtr u8)]) : unit
  (unsafe
    (let
      [i : i64 0]
      (while (< i 4)
        (let
          [slot (array-ref extra i)]
          (expect (= (fe.zero-mask slot work) (bit-not (cast 0 : u64))))
          (ptr-write! out (cast (+ i 1) : u8))
          (fe.decode-rfc7748! slot (ptr-cast out : (Ptr (Array u8 32))))
          unit)
        (set! i (+ i 1)))
      (set! i 0)
      (while (< i 4)
        (fe.encode!
          (ptr-cast out : (MutPtr (Array u8 32)))
          (array-ref extra i)
          work)
        (expect (= (ptr-read out) (cast (+ i 1) : u8)))
        (set! i (+ i 1)))))
  (secret-product work left right out))

(unsafe
  (define (exercise-owner! [owner : (&mut secret.SecretBytes)] [quad : bool]) : secret.SecretStatus
    (unsafe
      (if quad
        (fe.with-secret-field-quad! owner quad-product)
        (fe.with-secret-field! owner secret-product)))))

(define (check-owner [capacity : i64] [required : i64]) : unit
  (set! callback-count 0)
  (match (secret.bytes-new capacity)
    [(secret.SecretBytesErr _) (expect false)]
    [(secret.SecretBytesOk owner-owned)
      (with
        ([owner owner-owned secret.close-bytes])
        (unsafe
          (match (exercise-owner! (&mut owner) (= required 1456))
            [(secret.SecretOk) (expect false)]
            [(secret.SecretErr _) (expect (= callback-count 0))])
          (match (secret.bytes-write-pointer (&mut owner) 0 capacity)
            [(secret.SecretWriteErr _) (expect false)]
            [(secret.SecretWriteOk base)
              (ptr-write! base (cast 3 : u8))
              (ptr-write! (ptr-offset base 32) (cast 5 : u8))
              (let
                [i : i64 96]
                (while (< i capacity)
                  (ptr-write! (ptr-offset base i) (cast 255 : u8))
                  (set! i (+ i 1))))])
          (match (secret.bytes-set-length! (&mut owner) 64)
            [(secret.SecretOk) unit]
            [(secret.SecretErr _) (expect false)])
          (match (exercise-owner! (&mut owner) (= required 1456))
            [(secret.SecretErr _)
              (expect (and (= capacity (- required 1)) (= callback-count 0)))]
            [(secret.SecretOk)
              (expect (and (= capacity required) (= callback-count 1)))
              (match (secret.bytes-set-length! (&mut owner) capacity)
                [(secret.SecretOk) unit]
                [(secret.SecretErr _) (expect false)])
              (match (secret.bytes-read-pointer (& owner) 0 capacity)
                [(secret.SecretReadErr _) (expect false)]
                [(secret.SecretReadOk base)
                  (expect (= (ptr-read (ptr-offset base 64)) (cast 15 : u8)))
                  (let
                    [i : i64 65]
                    (while (< i capacity)
                      (expect (= (ptr-read (ptr-offset base i)) (cast 0 : u8)))
                      (set! i (+ i 1))))])])))]))

(define (main) : i64
  (let
    [_start : i64 (cfg compile-profile (profile.alloc-total) 0)]
    (check-owner 1135 1136)
    (check-owner 1136 1136)
    (check-owner 1455 1456)
    (check-owner 1456 1456)
    (cfg compile-profile (expect (> (profile.alloc-total) _start)) unit)
    (let
      [_before : i64 (cfg compile-profile (profile.alloc-total) 0)]
      (while (< record-offset (array-length corpus))
        (unsafe
          (fe.with-public-field! exercise))
        (set! record-offset (+ record-offset 389)))
      (cfg compile-profile (expect (= (profile.alloc-total) _before)) unit)))
  (if (= failures 0)
    42
    1))