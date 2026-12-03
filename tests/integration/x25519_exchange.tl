;# Two separate OS draws, both roles, and the consuming secret sink.
(import stdlib.crypto_x25519 as x)
(import stdlib.crypto_secret as s)

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk alice)
      (match (x.generate)
        [(KeyErr _)
          (x.close-ephemeral alice)
          2]
        [(KeyOk bob)
          (let
            [a (x.public-key (& alice))]
            [b (x.public-key (& bob))]
            (match (x.agree alice (__tl_bytes-view b 0 32))
              [(AgreementErr _)
                (x.close-ephemeral bob)
                3]
              [(Agreed first)
                (match (x.agree bob (__tl_bytes-view a 0 32))
                  [(AgreementErr _)
                    (x.close-shared first)
                    4]
                  [(Agreed second)
                    (match (s.bytes-new 64)
                      [(SecretBytesErr _)
                        (x.close-shared first)
                        (x.close-shared second)
                        5]
                      [(SecretBytesOk owned)
                        (with
                          ([sink owned s.close-bytes])
                          (match (x.write-secret! first (&mut sink) 0)
                            [(SecretErr _)
                              (x.close-shared second)
                              6]
                            [(SecretOk)
                              (match (x.write-secret! second (&mut sink) 32)
                                [(SecretErr _) 7]
                                [(SecretOk)
                                  (match (unsafe
                                    (s.bytes-read-pointer (& sink) 0 64))
                                    [(SecretReadErr _) 8]
                                    [(SecretReadOk data)
                                      (if (=
                                        (unsafe
                                          (s.difference-bits
                                            data
                                            (ptr-offset data 32)
                                            32))
                                        (cast 0 : u64))
                                        42
                                        9)])])]))])])]))])]))