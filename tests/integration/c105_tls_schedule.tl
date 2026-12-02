;; Ordinary source-stdlib consumer. The framing-only transcript makes this a
;; small exercise of the public move and boundary APIs for both targets.
(import stdlib.crypto_hkdf_sha256 as hkdf)
(import stdlib.crypto_secret as secret)
(import stdlib.net.tls_transcript as transcript)
(import stdlib.net.tls_wire as wire)
(import stdlib.tls_schedule as schedule)

(define (append-frame
  [state : (&mut state transcript.TlsTranscript)]
  [frame : (& frame bytes)]) : bool
  (let
    [reader : wire.TlsHandshakeReader
      (wire.handshake-reader-new (wire.default-limits))]
    (match (wire.handshake-reader-feed! (&mut reader) frame)
      [(TlsWireOk) unit]
      [_ (return false)])
    (match (wire.handshake-reader-next! (&mut reader))
      [(TlsHandshakeReady _ _) unit]
      [_ (return false)])
    (match (transcript.absorb! state (& reader))
      [(TlsTranscriptOk) true]
      [_ false])))

(define (finish
  [transition : schedule.TlsApplicationTransition]
  [client-hash : (Ptr transcript.TlsTranscriptHash)]) : i64
  (match transition
    [(ApplicationRejected _ state)
      (schedule.close-handshake state)
      10]
    [(ApplicationReady pending application)
      (match (schedule.into-application-parts application)
        [(TlsApplicationParts client server exporter)
          (schedule.close-application-traffic server)
          (match (schedule.update-traffic client)
            [(TrafficUpdated next) (schedule.close-application-traffic next)]
            [(TrafficUpdateRejected _ original)
              (schedule.close-application-traffic original)
              (schedule.close-client-handshake pending)
              (hkdf.close-okm exporter)
              (return 11)])
          (hkdf.close-okm exporter)
          (match (unsafe
            (schedule.client-finished pending client-hash))
            [(ClientFinishedReady _) 42]
            [(ClientFinishedRejected _ state)
              (schedule.close-client-handshake state)
              12])])]))

(define (main) : i64
  (let
    [state : transcript.TlsTranscript
      (match (transcript.new (transcript.default-limits))
        [(TlsTranscriptNewOk value) value]
        [_ (return 1)])]
    [hello : (Array u8 4)
      (array (cast 2 : u8) (cast 0 : u8) (cast 0 : u8) (cast 0 : u8))]
    [certificate-verify : (Array u8 4)
      (array (cast 15 : u8) (cast 0 : u8) (cast 0 : u8) (cast 0 : u8))]
    [zeros : (Array u8 32) (make-array u8 32)]
    [finished : (Array u8 36)
      (array
        20
        0
        0
        32
        113
        144
        125
        50
        4
        85
        92
        116
        89
        194
        23
        197
        145
        229
        7
        246
        18
        148
        93
        234
        137
        57
        161
        27
        154
        94
        23
        30
        230
        246
        98
        167)]
    (unless (append-frame (&mut state) (__tl_bytes-view hello 0 4)) (return 2))
    (let
      [hello-hash : (Ptr transcript.TlsTranscriptHash)
        (match (transcript.snapshot-boundary
          (& state)
          (transcript.ThroughServerHello))
          [(TlsTranscriptHashOk value) value]
          [_ (return 3)])]
      (unless
        (append-frame (&mut state) (__tl_bytes-view certificate-verify 0 4))
        (return 4))
      (let
        [before-finished : (Ptr transcript.TlsTranscriptHash)
          (match (transcript.snapshot-boundary
            (& state)
            (transcript.BeforeServerFinished))
            [(TlsTranscriptHashOk value) value]
            [_ (return 5)])]
        (unless
          (append-frame (&mut state) (__tl_bytes-view finished 0 36))
          (return 6))
        (let
          [server-hash : (Ptr transcript.TlsTranscriptHash)
            (match (transcript.snapshot-boundary
              (& state)
              (transcript.ThroughServerFinished))
              [(TlsTranscriptHashOk value) value]
              [_ (return 7)])]
          [client-hash : (Ptr transcript.TlsTranscriptHash)
            (match (transcript.snapshot-boundary
              (& state)
              (transcript.BeforeClientFinished))
              [(TlsTranscriptHashOk value) value]
              [_ (return 8)])]
          [shared : secret.SecretBytes
            (match (secret.bytes-from-bytes (__tl_bytes-view zeros 0 32) 32)
              [(SecretBytesOk value) value]
              [_ (return 9)])]
          (match (unsafe
            (schedule.start-handshake (& shared) hello-hash))
            [(ErrHandshake _)
              (secret.close-bytes shared)
              13]
            [(OkHandshake handshake)
              (secret.close-bytes shared)
              (match (unsafe
                (schedule.verify-server-finished
                  (& handshake)
                  before-finished
                  (__tl_bytes-view finished 4 32)))
                [(OkVerify true)
                  (finish
                    (unsafe
                      (schedule.advance-application handshake server-hash))
                    client-hash)]
                [_
                  (schedule.close-handshake handshake)
                  14])]))))))