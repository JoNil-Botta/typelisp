;# Wycheproof ed25519_test.json (210 tests) and the 12 ed25519-speccheck cases
;# under strict-v1. See docs/ed25519.md for provenance and the record layout.
(import stdlib.crypto_ed25519 as ed)
(cfg compile-profile (import stdlib.profile))

(include-bin corpus "ed25519_vectors.bin")

(define failures : i64
  0)

(define (expect [ok : bool]) : unit
  (unless ok (set! failures (+ failures 1))))

(define (byte [offset : i64]) : i64
  (cast (array-ref corpus offset) : i64))

;; 0 valid, 11..14 key errors, 21..25 signature rejections.
(define (outcome
  [key : (& bytes)]
  [message : (& bytes)]
  [signature : (& bytes)]) : i64
  (match (ed.public-key-parse key)
    [(Ed25519KeyErr error)
      (match error
        [(Ed25519KeyWrongLength) 11]
        [(Ed25519KeyNonCanonical) 12]
        [(Ed25519KeyIdentity) 13]
        [(Ed25519KeyNotPrimeOrder) 14])]
    [(Ed25519KeyOk parsed)
      (match (ed.verify parsed message signature)
        [(Ed25519Valid) 0]
        [(Ed25519Invalid rejection)
          (match rejection
            [(Ed25519SignatureWrongLength) 21]
            [(Ed25519ScalarNotReduced) 22]
            [(Ed25519NonCanonicalR) 23]
            [(Ed25519RNotPrimeOrder) 24]
            [(Ed25519EquationMismatch) 25])]
        [(Ed25519HashFailure _) 99])]))

;; strict-v1 result of each speccheck case, by index.
(define (speccheck-expected [index : i64]) : i64
  (cond
    [(or (= index 6) (= index 7)) 22]
    [(or (= index 10) (= index 11)) 12]
    [else 14]))

(define (main) : i64
  (let
    [histogram : (Array i64 32) (make-array i64 32)]
    [offset : i64 0]
    [records : i64 0]
    [speccheck : i64 0]
    [_before : i64 (cfg compile-profile (profile.alloc-total) 0)]
    (while (< offset (array-length corpus))
      (let
        [source : i64 (byte offset)]
        [ident : i64 (+ (byte (+ offset 1)) (* 256 (byte (+ offset 2))))]
        [verdict : i64 (byte (+ offset 3))]
        [key-length : i64 (byte (+ offset 4))]
        [sig-length : i64 (byte (+ offset 5))]
        [msg-length : i64 (+ (byte (+ offset 6)) (* 256 (byte (+ offset 7))))]
        [key-start : i64 (+ offset 8)]
        [sig-start : i64 (+ key-start key-length)]
        [msg-start : i64 (+ sig-start sig-length)]
        [code : i64
          (outcome
            (__tl_bytes-view corpus key-start key-length)
            (__tl_bytes-view corpus msg-start msg-length)
            (__tl_bytes-view corpus sig-start sig-length))]
        (cond
          [(= source 1)
            (set! (array-ref histogram code) (+ (array-ref histogram code) 1))
            ; Upstream valid must verify; invalid must not; acceptable keys
            ; (small or mixed order) are rejected by strict-v1 key validation.
            (cond
              [(= verdict 0) (expect (= code 0))]
              [(= verdict 1) (expect (!= code 0))]
              [else (expect (or (= code 13) (= code 14)))])]
          [else
            (expect (= source 2))
            (expect (= code (speccheck-expected ident)))
            (set! speccheck (+ speccheck 1))])
        (set! records (+ records 1))
        (set! offset (+ msg-start msg-length))))
    (cfg compile-profile (expect (= (profile.alloc-total) _before)) unit)
    (expect (= records 222))
    (expect (= speccheck 12))
    ; Wycheproof category histogram documented in docs/ed25519.md.
    (expect (= (array-ref histogram 0) 117))
    (expect (= (array-ref histogram 13) 1))
    (expect (= (array-ref histogram 14) 29))
    (expect (= (array-ref histogram 21) 12))
    (expect (= (array-ref histogram 22) 17))
    (expect (= (array-ref histogram 23) 15))
    (expect (= (array-ref histogram 24) 12))
    (expect (= (array-ref histogram 25) 7)))
  (if (= failures 0)
    42
    1))