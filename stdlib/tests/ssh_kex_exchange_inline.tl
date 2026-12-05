;; Byte-exact composed exchange: the recorded ssh-ed25519 client scalar goes
;; through crypto_x25519's test factory, then start, finish and accept must
;; reproduce Q_C, the session ID and keys A through D of the API fixture.
(import stdlib.ssh_kex_exchange as kex)
(import stdlib.tests.ssh_kex_exchange_api as fixture)
(import stdlib.crypto_x25519 as x25519)
(import stdlib.ssh_proposal as proposal)
(import stdlib.ssh_wire_core as wire)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.test)

(test
  ssh-kex-composed-fixed-ephemeral
  (let
    [scalar (fixture.hex-bytes (fixture.ed-client))]
    [expected-qc (fixture.hex-bytes (fixture.ed-qc))]
    [payload (fixture.hex-bytes (fixture.ed-reply))]
    [t (fixture.transcript)]
    [lim (wire.default-limits)]
    (match (x25519.test-key (buf.as-bytes (& scalar)))
      [(KeyErr _) (io.panic "test scalar")]
      [(KeyOk key)
        (match (kex.start
          (& (fixture.identity))
          (proposal.Ed25519)
          (& t)
          key
          (kex.Initial)
          (& lim))
          [(StartErr _) (io.panic "start")]
          [(Started init pending)
            (for [i (iterator.range 0 32)]
              (test.assert-true
                (=
                  (buf.bytes-ref (buf.as-bytes (& init)) (+ 5 i))
                  (buf.bytes-ref (buf.as-bytes (& expected-qc)) i))
                "Q_C"))
            (match (kex.finish
              pending
              (& (fixture.decoded (buf.as-bytes (& payload))))
              (buf.as-bytes (& payload))
              (& lim))
              [(VerifyErr e)
                (test.assert-i64-eq
                  (fixture.error-code e)
                  0
                  "composed exchange")]
              [(VerifyOk v)
                (fixture.check-candidate
                  (kex.candidate (& v))
                  (buf.as-bytes (& payload))
                  true)
                (match (kex.accept v)
                  [(AcceptErr _) (io.panic "accept")]
                  [(AcceptOk est)
                    (let
                      [id (fixture.check-keys est fixture.ed-keys)]
                      (fixture.check-session (& id) (fixture.ed-h))
                      (kex.close-session-id id))])])])])))