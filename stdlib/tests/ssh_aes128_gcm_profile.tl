; Invoke with --cfg compile-profile and argument "report" to print per-packet
; measurements. Both directions advance. Setup and frame construction are
; outside the timed regions. The driver also checks every decrypted body.
(import stdlib.ssh_aes128_gcm as ssh)
(import stdlib.ssh_wire_core as wire)
(import stdlib.tests.ssh_aes128_gcm_api as api)
(import stdlib.tests.ssh_wire_core_api as fixture)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.profile)

(define (report
  [name : String]
  [body : i64]
  [rounds : i64]
  [ticks : i64]
  [allocated : i64]) : unit
  (let
    [hz : i64 (profile.ticks-per-second)]
    (io.println
      "{} body={} rounds={} ns/op={} body-bytes/sec={} allocated-bytes/op={}"
      name
      body
      rounds
      (/ (* 1000 (/ (* ticks 1000000) hz)) rounds)
      (/ (* (* body rounds) hz) ticks)
      (/ allocated rounds))))

(define (measure
  [s : (&mut ssh.SshSealState)]
  [r : (&mut ssh.SshOpenState)]
  [n : i64]
  [rounds : i64]
  [print-report : bool]) : unit
  (let
    [payload : buf.ByteBuf (buf.with-capacity (- n 5))]
    [padding : buf.ByteBuf (fixture.hex "12345678")]
    [seal-ticks : i64 0]
    [open-ticks : i64 0]
    [seal-bytes : i64 0]
    [open-bytes : i64 0]
    (set! payload.len (- n 5))
    (match (wire.encode-frame
      (& (wire.SshFrameAesGcm))
      (buf.as-bytes (& payload))
      (buf.as-bytes (& padding))
      (& (wire.default-limits)))
      [(SshFrameOk frame)
        (let
          [aad : (& frame bytes) (api.part (& frame) 0 4)]
          [body : (& frame bytes) (api.part (& frame) 4 n)]
          (for [i (iterator.range 0 rounds)]
            (let
              [sequence : u32 (ssh.seal-usage s).sequence]
              [initial : i64 (profile.alloc-total)]
              [start : i64 (profile.now-ticks)]
              (match (ssh.seal! s sequence aad body)
                [(Sealed packet _)
                  (+= seal-ticks (- (profile.now-ticks) start))
                  (+= seal-bytes (- (profile.alloc-total) initial))
                  (let
                    [before : i64 (profile.alloc-total)]
                    [at : i64 (profile.now-ticks)]
                    (match (ssh.open!
                      r
                      sequence
                      (ssh.header (& packet))
                      (ssh.ciphertext (& packet))
                      (ssh.tag (& packet)))
                      [(Opened plaintext _ _)
                        (+= open-ticks (- (profile.now-ticks) at))
                        (+= open-bytes (- (profile.alloc-total) before))
                        (unless
                          (fixture.bytes-eq? (buf.as-bytes (& plaintext)) body)
                          (io.panic "profile plaintext"))]
                      [_ (io.panic "profile open")]))]
                [_ (io.panic "profile seal")]))))]
      [_ (io.panic "profile frame")])
    (when
      print-report
      (report "seal" n rounds seal-ticks seal-bytes)
      (report "open" n rounds open-ticks open-bytes))))

(define (main) : i64
  (let
    [policy : ssh.SshPolicy
      (ssh.SshPolicy
        (ssh.SshVolume 1000 100000 4000000)
        (ssh.SshVolume 2000 200000 8000000)
        (ssh.SshVolume 4 128 4096))]
    [verbose : bool (> (io.arg-count) 1)]
    (match (ssh.new-seal
      (ssh.ClientSeal
        (ssh.ClientToServer
          (api.material (api.key-hex false) (api.iv-hex false))))
      (cast 0 : u32)
      policy
      (& (wire.default-limits)))
      [(SealStateOk s)
        (match (ssh.new-open
          (ssh.ServerOpen
            (ssh.ClientToServer
              (api.material (api.key-hex false) (api.iv-hex false))))
          (cast 0 : u32)
          policy
          (& (wire.default-limits)))
          [(OpenStateOk r)
            (measure
              (&mut s)
              (&mut r)
              16
              (if verbose
                256
                1)
              verbose)
            (measure
              (&mut s)
              (&mut r)
              16384
              (if verbose
                16
                1)
              verbose)
            (ssh.close-open r)]
          [_ (io.panic "profile receive key")])
        (ssh.close-seal s)]
      [_ (io.panic "profile send key")])
    42))