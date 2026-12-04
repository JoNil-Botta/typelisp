;# Exercise the consuming public lifecycle for every fixed-size fixture.
(cfg test (import stdlib.crypto_x25519 as x))
(import stdlib.crypto_secret as s)
(cfg test (import stdlib.io))
(cfg test (import stdlib.string))

(include-bin corpus "vectors.bin")

(define record : i64
  0)

;: Frame the same 32 network-order bytes as a positive SSH mpint in secret
;: storage. Check the four-byte big-endian size, sign pad and payload.
(define (check-mpint [live : (&mut s.SecretBytes)] [bytes : (Ptr u8)]) : bool
  (unsafe
    (let
      [start : i64 0]
      [expected : i64 0]
      (while (and
        (< start 32)
        (= (ptr-read (ptr-offset bytes start)) (cast 0 : u8)))
        (set! start (+ start 1)))
      (let
        [pad : i64
          (if (and
            (< start 32)
            (>= (ptr-read (ptr-offset bytes start)) (cast 128 : u8)))
            1
            0)]
        [size (+ (- 32 start) pad)]
        (match (s.bytes-write-pointer live 32 37)
          [(SecretWriteErr _) false]
          [(SecretWriteOk dst)
            (ptr-write! (ptr-offset dst 3) (cast size : u8))
            (s.copy-secret-range!
              (ptr-offset bytes start)
              (ptr-offset dst (+ 4 pad))
              (- 32 start))
            (while (and
              (< expected 32)
              (= (array-ref corpus (+ record (+ 64 expected))) (cast 0 : u8)))
              (set! expected (+ expected 1)))
            (let
              [signed : i64
                (if (and
                  (< expected 32)
                  (>=
                    (array-ref corpus (+ record (+ 64 expected)))
                    (cast 128 : u8)))
                  1
                  0)]
              [i : i64 0]
              (while (< i (+ 4 size))
                (let
                  [want
                    (cond
                      [(< i 3) (cast 0 : u8)]
                      [(= i 3) (cast (+ (- 32 expected) signed) : u8)]
                      [(< i (+ 4 signed)) (cast 0 : u8)]
                      [else
                        (array-ref
                          corpus
                          (+ (+ record 64) (+ expected (- i (+ 4 signed)))))])]
                  (unless (= (ptr-read (ptr-offset dst i)) want) (return false)))
                (set! i (+ i 1)))
              true)])))))

(cfg
  test
  (define (check-record) : bool
    (match (x.test-key (__tl_bytes-view corpus record 32))
      [(KeyErr _) false]
      [(KeyOk key)
        (let
          [share (x.public-key (& key))]
          (when
            (or (= record 192) (= record 288))
            (let
              [i : i64 0]
              (while (< i 32)
                (unless
                  (= (array-ref share i) (array-ref corpus (+ record (+ 64 i))))
                  (x.close-ephemeral key)
                  (return false))
                (set! i (+ i 1)))))
          (match (x.agree key (__tl_bytes-view corpus (+ record 32) 32))
            [(AgreementErr (PeerRejected))
              (let
                [i : i64 0]
                (while (< i 32)
                  (unless
                    (= (array-ref corpus (+ record (+ 64 i))) (cast 0 : u8))
                    (return false))
                  (set! i (+ i 1)))
                true)]
            [(AgreementErr _) false]
            [(Agreed shared)
              (match (s.bytes-new 69)
                [(SecretBytesErr _)
                  (x.close-shared shared)
                  false]
                [(SecretBytesOk owned)
                  (with
                    ([live owned s.close-bytes])
                    (match (x.write-secret! shared (&mut live) 0)
                      [(SecretErr _) false]
                      [(SecretOk)
                        (match (unsafe
                          (s.bytes-read-pointer (& live) 0 32))
                          [(SecretReadErr _) false]
                          [(SecretReadOk data)
                            (let
                              [i : i64 0]
                              [nonzero false]
                              (while (< i 32)
                                (unless
                                  (=
                                    (unsafe
                                      (ptr-read (ptr-offset data i)))
                                    (array-ref corpus (+ record (+ 64 i))))
                                  (return false))
                                (when
                                  (!=
                                    (array-ref corpus (+ record (+ 64 i)))
                                    (cast 0 : u8))
                                  (set! nonzero true))
                                (set! i (+ i 1)))
                              (and nonzero (check-mpint (&mut live) data)))])]))])]))])))

(cfg
  test
  (define (identity-check) : i64
    (let
      [seed (make-array u8 32)]
      (match (x.test-key (__tl_bytes-view seed 0 32))
        [(KeyErr _) 1]
        [(KeyOk a)
          (let
            [peer (x.public-key (& a))]
            (match (x.agree a (__tl_bytes-view peer 0 32))
              [(AgreementErr _) 2]
              [(Agreed first)
                (match (x.test-key (__tl_bytes-view seed 0 32))
                  [(KeyErr _)
                    (x.close-shared first)
                    3]
                  [(KeyOk b)
                    (match (x.agree b (__tl_bytes-view peer 0 32))
                      [(AgreementErr _)
                        (x.close-shared first)
                        4]
                      [(Agreed second)
                        (let
                          [same (= first second)]
                          (x.close-shared first)
                          (x.close-shared second)
                          (if same
                            11
                            42))])])]))]))))

(cfg
  test
  (define (main) : i64
    (unless (= (identity-check) 42) (return 2))
    (while (< record (length corpus))
      (unless
        (with-arena vector (check-record))
        (io.print-error (& (string.int->string record)))
        (return 1))
      (set! record (+ record 96)))
    0))