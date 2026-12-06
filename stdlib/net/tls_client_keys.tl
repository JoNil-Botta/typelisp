;# Install traffic epochs at the verified TLS transcript boundaries.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_hkdf_sha256 as hkdf)
(import stdlib.crypto_p256_ecdh as ecdh)
(import stdlib.crypto_p256_secret as curve)
(import stdlib.crypto_secret as secret)
(import stdlib.net.tls_transcript as transcript)
(import stdlib.net.tls_wire as wire)
(import stdlib.tls_record as record)
(import stdlib.tls_schedule as schedule)

;: The client writes with the client handshake traffic key and reads with the server key.
(defenum Installed
  (:cleanup close-installed)
  (:must-use)
  (HandshakeKeys
    schedule.TlsHandshake
    (:owned)
    record.TlsReadEpoch
    (:owned)
    record.TlsWriteEpoch
    (:owned))
  (InstallFailed i64))

;: Install the two one-time record handoffs. Retire partially installed keys on failure.
(define (install [state : schedule.TlsHandshake] [limit : i64]) : Installed
  (match (schedule.take-client-handshake-keys! (&mut state))
    [(schedule.HandshakeRecordKeysRejected _)
      (schedule.close-handshake state)
      (InstallFailed wire.alert-internal-error)]
    [(schedule.HandshakeRecordKeysReady client)
      (match (record.write-handshake client limit)
        [(record.WriteFailed _)
          (schedule.close-handshake state)
          (InstallFailed wire.alert-internal-error)]
        [(record.WriteReady writer)
          (match (schedule.take-server-handshake-keys! (&mut state))
            [(schedule.HandshakeRecordKeysRejected _)
              (record.close-write writer)
              (schedule.close-handshake state)
              (InstallFailed wire.alert-internal-error)]
            [(schedule.HandshakeRecordKeysReady server)
              (match (record.read-handshake server limit)
                [(record.ReadFailed _)
                  (record.close-write writer)
                  (schedule.close-handshake state)
                  (InstallFailed wire.alert-internal-error)]
                [(record.ReadReady reader) (HandshakeKeys state reader writer)])])])]))

;: Consume the ephemeral scalar once the complete ServerHello is available.
(define (handshake
  [pair : ecdh.KeyPair]
  [peer : (& bytes)]
  [history : (& transcript.TlsTranscript)]
  [limit : i64]) : Installed
  (with
    ([ephemeral pair ecdh.close-key-pair]
      [x (secret.fixed-zero (secret.Secret32)) secret.close-fixed])
    (match (ecdh.agree! (& ephemeral) peer (&mut x))
      [(curve.DeriveErr _)
        (return (InstallFailed wire.alert-illegal-parameter))]
      [(curve.DeriveOk) unit])
    (match (secret.bytes-new 32)
      [(secret.SecretBytesErr _) (InstallFailed wire.alert-internal-error)]
      [(secret.SecretBytesOk owner)
        (with
          ([shared owner secret.close-bytes])
          (match (secret.fixed-copy-range!
            (& x)
            (secret.Secret32)
            0
            (&mut shared)
            0
            32)
            [(secret.SecretErr _)
              (return (InstallFailed wire.alert-internal-error))]
            [(secret.SecretOk) unit])
          (match (transcript.snapshot-boundary
            history
            (transcript.ThroughServerHello))
            [(transcript.TlsTranscriptHashErr _)
              (InstallFailed wire.alert-internal-error)]
            [(transcript.TlsTranscriptHashOk snapshot)
              (match (unsafe
                (schedule.start-handshake (& shared) snapshot))
                [(schedule.ErrHandshake _)
                  (InstallFailed wire.alert-internal-error)]
                [(schedule.OkHandshake state) (install state limit)])]))])))

;: Authenticate the server Finished before advancing the transcript or exposing traffic.
(define (finished-alert
  [state : (& schedule.TlsHandshake)]
  [history : (& transcript.TlsTranscript)]
  [body : (& bytes)]) : i64
  (unless (= (buf.bytes-length body) 32) (return wire.alert-decode-error))
  (match (transcript.snapshot-boundary
    history
    (transcript.BeforeServerFinished))
    [(transcript.TlsTranscriptHashErr _) wire.alert-internal-error]
    [(transcript.TlsTranscriptHashOk snapshot)
      (match (unsafe
        (schedule.verify-server-finished state snapshot body))
        [(schedule.OkVerify true) 0]
        [(schedule.OkVerify false) wire.alert-decrypt-error]
        [_ wire.alert-internal-error])]))

;: Keys for the server's next record and the client's first application write.
(defenum Application
  (:cleanup close-application)
  (:must-use)
  (ApplicationKeys
    schedule.TlsClientHandshake
    (:owned)
    record.TlsReadEpoch
    (:owned)
    record.TlsWriteEpoch
    (:owned))
  (ApplicationFailed))

;: Derive at server Finished. The client handshake writer still protects the
;: optional empty Certificate and client Finished.
(define (application
  [state : schedule.TlsHandshake]
  [history : (& transcript.TlsTranscript)]
  [limit : i64]) : Application
  (match (transcript.snapshot-boundary
    history
    (transcript.ThroughServerFinished))
    [(transcript.TlsTranscriptHashErr _)
      (schedule.close-handshake state)
      (ApplicationFailed)]
    [(transcript.TlsTranscriptHashOk snapshot)
      (match (unsafe
        (schedule.advance-application state snapshot))
        [(schedule.ApplicationRejected _ old)
          (schedule.close-handshake old)
          (ApplicationFailed)]
        [(schedule.ApplicationReady finish app)
          (match (schedule.into-application-parts app)
            [(schedule.TlsApplicationParts client server exporter)
              (hkdf.close-okm exporter)
              (match (record.read-application server limit)
                [(record.ReadFailed _)
                  (schedule.close-client-handshake finish)
                  (schedule.close-application-traffic client)
                  (ApplicationFailed)]
                [(record.ReadReady reader)
                  (match (record.write-application client limit)
                    [(record.WriteFailed _)
                      (schedule.close-client-handshake finish)
                      (record.close-read reader)
                      (ApplicationFailed)]
                    [(record.WriteReady writer)
                      (ApplicationKeys finish reader writer)])])])])]))

;: Compute the client's Finished after its optional empty Certificate.
(define (client-finished
  [state : schedule.TlsClientHandshake]
  [history : (& transcript.TlsTranscript)]) : wire.TlsBytesResult
  (match (transcript.snapshot-boundary
    history
    (transcript.BeforeClientFinished))
    [(transcript.TlsTranscriptHashErr _)
      (schedule.close-client-handshake state)
      (wire.TlsBytesErr (wire.TlsWireError 0 0 wire.alert-internal-error))]
    [(transcript.TlsTranscriptHashOk snapshot)
      (match (unsafe
        (schedule.client-finished state snapshot))
        [(schedule.ClientFinishedRejected _ old)
          (schedule.close-client-handshake old)
          (wire.TlsBytesErr (wire.TlsWireError 0 0 wire.alert-internal-error))]
        [(schedule.ClientFinishedReady tag)
          (wire.TlsBytesOk
            (wire.encode-finished (buf.new) (__tl_bytes-view tag.octets 0 32)))])]))