;# RFC 7748 section 5.2. Each step uses the production clamp and derivation.
(cfg test (import stdlib.crypto_x25519 as x))
(cfg test (import stdlib.crypto_secret as secret))

(cfg
  test
  (unsafe
    (define (step! [source : (& bytes)] [peer : (& bytes)] [out : (MutPtr u8)]) : i64
      (match (secret.fixed-from-bytes (secret.Secret32) source)
        [(SecretFixedErr _) (return 1)]
        [(SecretFixedOk owned)
          (match (unsafe
            (secret.transfer-fixed owned (secret.Secret32)))
            [(SecretNominalErr _) (return 2)]
            [(SecretNominalOk key)
              (with
                ([live key secret.close-nominal])
                (match (unsafe
                  (x.test-derive!
                    (& live)
                    peer
                    (ptr-cast out : (MutPtr (Array u8 32)))))
                  [(SecretErr _) (return 3)]
                  [(SecretOk) 0]))])]))))

(cfg
  test
  (define (main) : i64
    (let
      [n : i64 (cfg x25519-million 1000000 1000)]
      [scalar (make-array u8 32)]
      [peer (make-array u8 32)]
      [expected
        (cfg
          x25519-million
          (array
            124
            57
            17
            224
            171
            37
            134
            253
            134
            68
            151
            41
            126
            87
            94
            111
            59
            198
            1
            192
            136
            60
            48
            223
            95
            77
            210
            210
            79
            102
            84
            36)
          (array
            104
            76
            245
            155
            168
            51
            9
            85
            40
            0
            239
            86
            111
            47
            77
            60
            28
            56
            135
            196
            147
            96
            227
            135
            95
            46
            185
            77
            153
            83
            44
            81))]
      [first
        (array
          66
          44
          142
          122
          98
          39
          215
          188
          161
          53
          11
          62
          43
          183
          39
          159
          120
          151
          184
          123
          182
          133
          75
          120
          60
          96
          232
          3
          17
          174
          48
          121)]
      [i : i64 0]
      (set! (array-ref scalar 0) (cast 9 : u8))
      (set! (array-ref peer 0) (cast 9 : u8))
      (while (< i n)
        (let
          [saved scalar]
          (unsafe
            (x.clamp! (ptr-cast (ptr-addr-of scalar) : (MutPtr u8))))
          (with-arena
            step
            (let
              [rc
                (unsafe
                  (step!
                    (__tl_bytes-view scalar 0 32)
                    (__tl_bytes-view peer 0 32)
                    (ptr-cast (ptr-addr-of scalar) : (MutPtr u8))))]
              (unless (= rc 0) (return rc))))
          (set! peer saved))
        (when
          (= i 0)
          (let
            [j : i64 0]
            (while (< j 32)
              (when
                (!= (array-ref scalar j) (cast (array-ref first j) : u8))
                (return 4))
              (set! j (+ j 1)))))
        (set! i (+ i 1)))
      (let
        [j : i64 0]
        (while (< j 32)
          (when
            (!= (array-ref scalar j) (cast (array-ref expected j) : u8))
            (return 5))
          (set! j (+ j 1))))
      0)))