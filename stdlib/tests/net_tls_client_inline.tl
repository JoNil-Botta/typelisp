;# Replay an independent P-256 OpenSSL server against the production reactor.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_p256_ecdh as ecdh)
(import stdlib.crypto_random as random)
(import stdlib.io)
(import stdlib.profile)
(import stdlib.net.tls_client as tls)
(import stdlib.net.tls_client_hello as hello)
(import stdlib.net.tls_client_keys as keys)
(import stdlib.tls_record as record)
(import stdlib.net.tls_client_verify as verify)
(import stdlib.net.tls_wire as wire)
(import stdlib.net.tls_transcript as history)
(import stdlib.string)
(import stdlib.test)
(import stdlib.tls_schedule as schedule)
(import stdlib.x509)
(import stdlib.x509_path as path)
(import stdlib.x509_trust as trust)

(include-str root "stdlib/tests/fixtures/tls_client/root.pem.in")
(include-str trace "stdlib/tests/fixtures/tls_client/openssl.trace.in")

(define (row-hex [corpus : (& corpus str)] [name : (& str)]) : (& corpus str)
  (let
    [i : i64 0]
    [n (string-length name)]
    (while (< i (string-length corpus))
      (let
        [end (string.index-of-byte corpus i (cast 10 : u8))]
        (when (< end 0) (io.panic "invalid fixture line"))
        (when
          (and
            (> (- end i) n)
            (= (string-ref corpus (+ i n)) ' ')
            (string.eq (string.slice-view corpus i n) name))
          (return
            (string.slice-view corpus (+ i (+ n 1)) (- end (+ i (+ n 1))))))
        (set! i (+ end 1))))
    (io.panic "missing fixture row")))

(cfg
  test
  (define (row [corpus : (& str)] [name : (& str)]) : buf.ByteBuf
    (schedule.hex-bytes (row-hex corpus name))))

(cfg
  test
  (define (data [name : (& str)]) : buf.ByteBuf
    (row (& trace) name)))

(define (nonce! [out : (&mut out bytes)]) : random.ResultFillRandom
  (let
    [i : i64 0]
    (while (< i (buf.bytes-mut-length out))
      (buf.bytes-set! out i (cast i : u8))
      (set! i (+ i 1)))
    (random.OkFillRandom)))

(define (one! [out : (&mut chunk bytes)]) : random.CryptoRandomHostStep
  (random.wipe! out)
  (buf.bytes-set! out 31 (cast 1 : u8))
  (random.CryptoRandomHostFilled 32))

(cfg
  test
  (define (key) : ecdh.KeyGenResult
    (ecdh.generate-from (ecdh.Injected 1 one!))))

(define (make-authentication
  [host : (& str)]
  [now : i64]
  [ca : (& str)]
  [inject : bool]) : tls.Authentication
  (let
    [refs (x509.service-references-new)]
    [limits (x509.service-identity-default-limits)]
    [anchors
      (match (trust.load-pem
        (trust.empty)
        "fixture"
        (buf.str-as-bytes ca)
        (trust.default-limits))
        [(trust.AnchorsOk value) value]
        [_ (io.panic "invalid anchor fixture")])]
    (match (x509.service-reference host)
      [(x509.ServiceReferenceOk ref)
        (match (x509.service-reference-add! (&mut refs) ref limits)
          [(x509.ServiceReferenceAdded) unit]
          [_ (io.panic "invalid reference list")])]
      [_ (io.panic "invalid test reference")])
    (tls.Authentication
      anchors
      refs
      (verify.Policy (x509.default-limits) (path.default-limits) limits)
      now
      (if inject
        injected-rejection
        verify.verify))))

(define (authentication [host : (& str)] [now : i64] [ca : (& str)]) : tls.Authentication
  (make-authentication host now ca false))

(cfg
  test
  (define (open [host : (& str)] [now : i64]) : tls.Client
    (match (tls.start
      (hello.Offer "localhost" (buf.from-bytes (buf.str-as-bytes "h2")))
      (authentication host now (& root))
      (tls.Randomness nonce! key)
      (wire.default-limits)
      (history.default-limits))
      [(tls.Started c) c]
      [_ (io.panic "client start")])))

(define (sent [c : tls.Client] [expected : (& buf.ByteBuf)] [step : i64]) : tls.Client
  (let
    [i : i64 0]
    [n (buf.len expected)]
    (while (< i n)
      (let
        [k
          (if (< (- n i) step)
            (- n i)
            step)]
        (test.assert-true
          (trust.bytes-equal?
            (tls.pending (& c))
            (buf.bytes-slice-view (buf.as-bytes expected) i (- n i)))
          "unacknowledged ciphertext suffix")
        (set! c (tls.acknowledge c k))
        (set! i (+ i k))))
    c))

(define (received [c : tls.Client] [input : (& buf.ByteBuf)] [step : i64]) : tls.Client
  (let
    [i : i64 0]
    [n (buf.len input)]
    (while (< i n)
      (let
        [k
          (if (< (- n i) step)
            (- n i)
            step)]
        (set! c (tls.feed c (buf.bytes-slice-view (buf.as-bytes input) i k)))
        (match (tls.termination (& c))
          [(tls.Live) unit]
          [_ (return c)])
        (test.assert-true
          (> (tls.consumed-input (& c)) 0)
          "input makes progress")
        (set! i (+ i (tls.consumed-input (& c))))))
    c))

(cfg
  test
  (define (hello-sent [host : (& str)] [now : i64]) : tls.Client
    (sent (open host now) (& (data "client")) 1)))

(cfg
  test
  (define (after-hello [host : (& str)] [now : i64]) : tls.Client
    (received (hello-sent host now) (& (data "server")) 1)))

(define now : i64
  1798761600000)

(cfg
  test
  (define (establish [flight : (& str)] [chunk : i64]) : tls.Client
    (let
      [c (after-hello "localhost" now)]
      (set! c (tls.write c (buf.str-as-bytes "premature")))
      (test.assert-i64-eq (tls.consumed-input (& c)) 0 "outbound gate")
      (set! c (received c (& (data flight)) chunk))
      (test.assert-true
        (tls.authenticated? (& c))
        "authenticated server Finished")
      (test.assert-true
        (trust.bytes-equal? (tls.negotiated-alpn (& c)) (buf.str-as-bytes "h2"))
        "authenticated ALPN")
      c)))

(cfg
  test
  (define (exchange [flight : (& str)] [chunk : i64]) : tls.Client
    (let
      [c (establish flight chunk)]
      ;; Server may send immediately, with client Finished still partially pending.
      (set! c (received c (& (data "response")) chunk))
      (test.assert-true
        (trust.bytes-equal?
          (tls.application-data (& c))
          (buf.str-as-bytes "response"))
        "early server write after authenticated Finished")
      (tls.consume! (&mut c))
      (set! c (tls.write c (buf.str-as-bytes "request")))
      (test.assert-i64-eq
        (tls.consumed-input (& c))
        0
        "client Finished ordered first")
      (set! c (sent c (& (data "client_finished")) chunk))
      (set! c (tls.write c (buf.str-as-bytes "request")))
      (test.assert-i64-eq (tls.consumed-input (& c)) 7 "request accepted")
      (sent c (& (data "request")) chunk))))

(define (expect-alert [c : tls.Client] [code : i64]) : unit
  (test.assert-true (not (tls.authenticated? (& c))) "authentication cleared")
  (test.assert-i64-eq
    (buf.bytes-length (tls.application-data (& c)))
    0
    "no plaintext after failure")
  (match (tls.termination (& c))
    [(tls.LocalAlert value) (test.assert-i64-eq value code "fatal TLS alert")]
    [_ (io.panic "expected fatal TLS alert")])
  (tls.close c))

(test
  c165-tls-authenticated-records
  (tls.close (exchange "flight" 1))
  (tls.close (exchange "combined" 65535))
  (tls.close (exchange "split" 7)))

(test
  c165-tls-authentication-failures
  (expect-alert
    (received (after-hello "wrong.test" now) (& (data "combined")) 53)
    wire.alert-bad-certificate)
  (expect-alert
    (received
      (after-hello "localhost" 1924992000000)
      (& (data "combined"))
      65535)
    wire.alert-certificate-expired)
  (expect-alert
    (received (after-hello "localhost" now) (& (data "bad_signature")) 65535)
    wire.alert-decrypt-error)
  (expect-alert
    (received (after-hello "localhost" now) (& (data "bad_finished")) 65535)
    wire.alert-decrypt-error)
  (expect-alert
    (received (after-hello "localhost" now) (& (data "early")) 65535)
    wire.alert-unexpected-message)
  (expect-alert
    (received (after-hello "localhost" now) (& (data "misaligned")) 65535)
    wire.alert-unexpected-message)
  (expect-alert
    (received (establish "combined" 65535) (& (data "bad_tag")) 65535)
    wire.alert-bad-record-mac))

(test
  c165-tls-updates
  (let
    [c (exchange "combined" 65535)]
    (set! c (received c (& (data "update")) 3))
    (set! c (received c (& (data "update_again")) 1))
    (set! c (tls.write c (buf.str-as-bytes "next")))
    (test.assert-i64-eq
      (tls.consumed-input (& c))
      0
      "update ordered before write")
    (set! c (sent c (& (data "update_reply")) 1))
    (set! c (tls.write c (buf.str-as-bytes "next")))
    (set! c (sent c (& (data "updated_app")) 2))
    (set! c (received c (& (data "new_read")) 5))
    (test.assert-true
      (trust.bytes-equal?
        (tls.application-data (& c))
        (buf.str-as-bytes "again"))
      "updated receive key")
    (tls.close c)))

(test
  c165-tls-closure
  (let
    [c (exchange "combined" 65535)]
    (set! c (tls.close-write c))
    (set! c (sent c (& (data "client_close")) 1))
    (set! c (received c (& (data "peer_canceled")) 1))
    (test.assert-true (not (tls.peer-closed? (& c))) "wait for close_notify")
    (set! c (received c (& (data "peer_close_after_cancel")) 1))
    (test.assert-true (tls.peer-closed? (& c)) "clean close")
    (set! c (tls.feed c (buf.str-as-bytes "ignored")))
    (test.assert-i64-eq (tls.consumed-input (& c)) 7 "ignore after close")
    (tls.close c))
  (let
    [c (exchange "combined" 4096)]
    (set! c (tls.feed c (buf.str-as-bytes "x")))
    (set! c (tls.eof c))
    (match (tls.termination (& c))
      [(tls.Truncated) unit]
      [_ (io.panic "expected truncation")])
    (tls.close c))
  (expect-alert
    (received (exchange "combined" 4096) (& (data "post_auth")) 4096)
    wire.alert-unexpected-message))

(include-str rotations "stdlib/tests/fixtures/tls_client/epochs.trace.in")
(include-str retry-trace "stdlib/tests/fixtures/tls_client/retry.trace.in")
(include-str ec-root "stdlib/tests/fixtures/tls_client/ec-root.pem.in")

(test
  c165-tls-key-update-live-bytes
  (let
    [c (exchange "combined" 65535)]
    [first (row (& rotations) "batch0")]
    [second (row (& rotations) "batch1")]
    [third (row (& rotations) "batch2")]
    [response (row (& rotations) "after")]
    (set! c (received c (& first) 27))
    (let
      [warm (profile.alloc-live)]
      (set! c (received c (& second) 27))
      (test.assert-i64-eq
        (profile.alloc-live)
        warm
        "second 64 peer updates retire their arenas")
      (set! c (received c (& third) 27))
      (test.assert-i64-eq
        (profile.alloc-live)
        warm
        "third 64 peer updates retire their arenas"))
    (set! c (received c (& response) 1))
    (test.assert-true
      (trust.bytes-equal?
        (tls.application-data (& c))
        (buf.str-as-bytes "after 192 updates"))
      "read after rotation batches")
    (tls.close c)))

(cfg
  test
  (define (retry-data [name : (& str)]) : buf.ByteBuf
    (row (& retry-trace) name)))

(cfg
  test
  (define (retry-start) : tls.Client
    (match (tls.start
      (hello.Offer "localhost" (buf.from-bytes (buf.str-as-bytes "h2")))
      (authentication "localhost" now (& ec-root))
      (tls.Randomness nonce! key)
      (wire.default-limits)
      (history.default-limits))
      [(tls.Started c) (sent c (& (data "client")) 1)]
      [_ (io.panic "client start")])))

(cfg
  test
  (define (after-retry) : tls.Client
    (let
      [c (received (retry-start) (& (retry-data "hrr")) 1)]
      (sent c (& (retry-data "client2")) 1))))

(test
  c165-tls-cookie-retry-empty-certificate
  (let
    [c (received (after-retry) (& (retry-data "server")) 7)]
    (set! c (received c (& (retry-data "flight")) 1))
    (test.assert-true (tls.authenticated? (& c)) "ECDSA after retry")
    (set! c (sent c (& (retry-data "clientflight")) 1))
    (tls.close c))
  (expect-alert
    (received (after-retry) (& (retry-data "hrr")) 4096)
    wire.alert-unexpected-message)
  (expect-alert
    (received
      (received (after-retry) (& (retry-data "server")) 1)
      (& (retry-data "bad_alpn"))
      31)
    wire.alert-illegal-parameter)
  (expect-alert
    (received
      (received (after-retry) (& (retry-data "server")) 1)
      (& (retry-data "key_mismatch"))
      31)
    wire.alert-illegal-parameter))

;; The retry capture's handshake again, with the server flight named `flight`.
(cfg
  test
  (define (retried-flight [flight : (& str)]) : tls.Client
    (received
      (received (after-retry) (& (retry-data "server")) 4096)
      (& (retry-data flight))
      4096)))

(test
  c295-tls-sha384-schemes
  ;; ecdsa_secp384r1_sha384 from a P-384 leaf, itself signed with
  ;; ecdsa-with-SHA384 by the P-256 root.
  (let
    [c (retried-flight "p384")]
    (test.assert-true (tls.authenticated? (& c)) "P-384 CertificateVerify")
    (set! c (sent c (& (retry-data "p384_client")) 4096))
    (tls.close c))
  ;; rsa_pss_rsae_sha384 from the RSA leaf.
  (let
    [c (received (after-hello "localhost" now) (& (data "rsa_sha384")) 4096)]
    (test.assert-true (tls.authenticated? (& c)) "RSA-PSS-SHA384")
    (tls.close c))
  (expect-alert (retried-flight "p384_bad_signature") wire.alert-decrypt-error)
  ;; TLS 1.3 fixes the curve with the hash: valid ECDSA signatures over the
  ;; other pairs are still an illegal choice for the key.
  (expect-alert
    (retried-flight "p384_wrong_scheme")
    wire.alert-illegal-parameter)
  (expect-alert
    (retried-flight "p256_wrong_scheme")
    wire.alert-illegal-parameter))

(cfg
  test
  (define (code-list-is? [data : (& bytes)] [expected : (& str)]) : bool
    (let
      [bytes (schedule.hex-bytes expected)]
      (trust.bytes-equal? data (buf.as-bytes (& bytes))))))

;; The offer names exactly the schemes `tls_client_verify` and `x509_path`
;; implement.
(test
  c295-tls-offered-signatures
  (let
    [h (production-hello)]
    [signatures
      (wire.find-extension (& h.extensions) wire.extension-signature-algorithms)]
    [certificate
      (wire.find-extension
        (& h.extensions)
        wire.extension-signature-algorithms-cert)]
    (test.assert-true
      (and
        (>= signatures 0)
        (code-list-is?
          (wire.extension-data (& h.extensions) signatures)
          "00080804040308050503"))
      "signature_algorithms")
    (test.assert-true
      (and
        (>= certificate 0)
        (code-list-is?
          (wire.extension-data (& h.extensions) certificate)
          "000c080404030805050304010501"))
      "signature_algorithms_cert")))

(define (failed-draw [_out : (&mut out bytes)]) : random.ResultFillRandom
  (random.ErrFillRandom (random.CryptoRandomInterruptionExhausted 128)))

(define (failed-key) : ecdh.KeyGenResult
  (ecdh.KeyGenErr (ecdh.RejectionExhausted 128)))

(test
  c165-tls-randomness-and-transport
  (match (tls.start
    (hello.Offer "" (buf.new))
    (authentication "localhost" now (& root))
    (tls.Randomness failed-draw key)
    (wire.default-limits)
    (history.default-limits))
    [(tls.RandomFailed) unit]
    [(tls.Started c)
      (tls.close c)
      (io.panic "random accepted")]
    [_ (io.panic "wrong RNG error")])
  (match (tls.start
    (hello.Offer "" (buf.new))
    (authentication "localhost" now (& root))
    (tls.Randomness nonce! failed-key)
    (wire.default-limits)
    (history.default-limits))
    [(tls.RandomFailed) unit]
    [(tls.Started c)
      (tls.close c)
      (io.panic "key accepted")]
    [_ (io.panic "wrong key error")])
  (let
    [c (open "localhost" now)]
    [first (data "client")]
    (set! c (tls.acknowledge c 1))
    (set! c (tls.transport-status c (tls.Interrupted)))
    (set! c (tls.transport-status c (tls.WouldBlock)))
    (test.assert-true
      (trust.bytes-equal?
        (tls.pending (& c))
        (buf.bytes-slice-view
          (buf.as-bytes (& first))
          1
          (- (buf.len (& first)) 1)))
      "interruption preserves cursor")
    (set! c (tls.transport-status c (tls.Timeout)))
    (match (tls.termination (& c))
      [(tls.TimedOut) unit]
      [_ (io.panic "timeout")])
    (test.assert-i64-eq
      (buf.bytes-length (tls.pending (& c)))
      0
      "no interleaved alert in partial record")
    (tls.close c))
  (let
    [c (hello-sent "localhost" now)]
    (set! c (tls.transport-status c (tls.Cancel)))
    (match (tls.termination (& c))
      [(tls.Canceled) unit]
      [_ (io.panic "cancellation")])
    (let
      [expected (schedule.hex-bytes "1503030002015a15030300020100")]
      (test.assert-true
        (trust.bytes-equal? (tls.pending (& c)) (buf.as-bytes (& expected)))
        "user canceled followed by close_notify"))
    (tls.close c)))

(test
  c165-tls-negotiation-errors
  (expect-alert
    (received (open "localhost" now) (& (schedule.hex-bytes "140303000101")) 1)
    wire.alert-unexpected-message)
  (let
    [server (data "server")]
    ;; The independent P-256 ServerHello has an empty legacy session ID.
    (let
      [suite
        (buf.set! (buf.from-bytes (buf.as-bytes (& server))) 44 (cast 2 : u8))]
      (expect-alert
        (received (hello-sent "localhost" now) (& suite) 1)
        wire.alert-illegal-parameter))
    (let
      [downgrade
        (schedule.hex-bytes
          "160303002a020000260303000000000000000000000000000000000000000000000000000000000000000000c02f00")]
      (expect-alert
        (received (hello-sent "localhost" now) (& downgrade) 1)
        wire.alert-protocol-version)))
  (expect-alert
    (received
      (hello-sent "localhost" now)
      (& (schedule.hex-bytes "140303000102"))
      1)
    wire.alert-unexpected-message)
  (expect-alert
    (received
      (establish "combined" 31)
      (& (schedule.hex-bytes "140303000101"))
      1)
    wire.alert-unexpected-message)
  (let
    [c
      (received
        (hello-sent "localhost" now)
        (& (schedule.hex-bytes "15030300020128"))
        1)]
    (match (tls.termination (& c))
      [(tls.PeerAlert 40) unit]
      [_ (io.panic "peer fatal error at warning level")])
    (tls.close c)))

(test
  c165-tls-crossed-key-updates
  (let
    [c (exchange "combined" 65535)]
    [request (row (& rotations) "cross_request")]
    (set! c (tls.schedule-update c false))
    (test.assert-true
      (trust.bytes-equal? (tls.pending (& c)) (buf.as-bytes (& request)))
      "client requests update")
    (set! c (tls.acknowledge c 1))
    (set! c (received c (& (data "update")) 1))
    (let
      [suffix
        (buf.from-bytes
          (buf.bytes-slice-view
            (buf.as-bytes (& request))
            1
            (- (buf.len (& request)) 1)))]
      (set! c (sent c (& suffix) 1)))
    (set! c (tls.write c (buf.str-as-bytes "next")))
    (test.assert-i64-eq
      (tls.consumed-input (& c))
      0
      "response precedes application data")
    (set! c (sent c (& (row (& rotations) "cross_reply")) 1))
    (set! c (received c (& (row (& rotations) "cross_peer_reply")) 1))
    (set! c (tls.write c (buf.str-as-bytes "next")))
    (set! c (sent c (& (row (& rotations) "cross_write")) 1))
    (set! c (received c (& (data "new_read")) 1))
    (test.assert-true
      (trust.bytes-equal?
        (tls.application-data (& c))
        (buf.str-as-bytes "again"))
      "both directions advanced twice")
    (tls.close c)))

(include-str rfc "stdlib/tests/fixtures/tls_client/rfc8448.trace.in")

(cfg
  test
  (define (rfc-scalar! [out : (&mut chunk bytes)]) : random.CryptoRandomHostStep
    (let
      [scalar (row (& rfc) "scalar")]
      [i : i64 0]
      (while (< i 32)
        (buf.bytes-set! out i (buf.bytes-ref (buf.as-bytes (& scalar)) i))
        (set! i (+ i 1)))
      (random.CryptoRandomHostFilled 32))))

(test
  c165-tls-rfc8448-retry-epochs
  (let
    [t (schedule.new-transcript)]
    [peer (row (& rfc) "point")]
    [sf (row (& rfc) "sf")]
    [cf (row (& rfc) "cf")]
    [client-flight (row (& rfc) "client_flight")]
    [pair
      (match (ecdh.generate-from (ecdh.Injected 1 rfc-scalar!))
        [(ecdh.KeyGenOk value) value]
        [_ (io.panic "RFC P-256 scalar")])]
    (schedule.append-frame (&mut t) (row-hex (& rfc) "ch") false)
    (schedule.append-frame (&mut t) (row-hex (& rfc) "retry") true)
    (schedule.append-frame (&mut t) (row-hex (& rfc) "ch2") false)
    (schedule.append-frame (&mut t) (row-hex (& rfc) "sh") false)
    (match (keys.handshake
      pair
      (buf.as-bytes (& peer))
      (& t)
      (record.max-inner-length))
      [(keys.HandshakeKeys state reader writer)
        (let
          [encrypted (row (& rfc) "server_flight")]
          [expected (row (& rfc) "plaintext")]
          (match (record.unprotect reader (buf.as-bytes (& encrypted)))
            [(record.Authenticated event)
              (test.assert-true
                (trust.bytes-equal?
                  (record.event-content (& event))
                  (buf.as-bytes (& expected)))
                "RFC server handshake traffic")
              (record.close-event event)]
            [(record.AuthenticatedKeyUpdate update)
              (record.close-peer-key-update update)
              (io.panic "unexpected update")]
            [_ (io.panic "RFC server handshake record")]))
        (schedule.append-frame (&mut t) (row-hex (& rfc) "ee") false)
        (schedule.append-frame (&mut t) (row-hex (& rfc) "cert") false)
        (schedule.append-frame (&mut t) (row-hex (& rfc) "cv") false)
        (test.assert-i64-eq
          (keys.finished-alert
            (& state)
            (& t)
            (buf.bytes-slice-view (buf.as-bytes (& sf)) 4 32))
          0
          "published server Finished")
        (schedule.append-frame (&mut t) (row-hex (& rfc) "sf") false)
        (match (keys.application state (& t) (record.max-inner-length))
          [(keys.ApplicationKeys remaining app-reader app-writer)
            (record.close-read app-reader)
            (record.close-write app-writer)
            (match (keys.client-finished remaining (& t))
              [(wire.TlsBytesOk message)
                (test.assert-true
                  (trust.bytes-equal?
                    (buf.as-bytes (& message))
                    (buf.as-bytes (& cf)))
                  "published client Finished")
                (match (record.protect!
                  (&mut writer)
                  wire.content-type-handshake
                  (buf.as-bytes (& message))
                  0)
                  [(record.Protected frame)
                    (test.assert-true
                      (trust.bytes-equal?
                        (buf.as-bytes (& frame))
                        (buf.as-bytes (& client-flight)))
                      "published client record")]
                  [_ (io.panic "RFC client record")])]
              [_ (io.panic "RFC client Finished")])]
          [_ (io.panic "RFC application epochs")])
        (record.close-write writer)]
      [_ (io.panic "RFC handshake keys")])))

(define (production-hello) : wire.TlsClientHello
  (match (tls.start
    (hello.Offer "" (buf.new))
    (authentication "localhost" now (& root))
    (tls.system-randomness)
    (wire.default-limits)
    (history.default-limits))
    [(tls.Started live)
      (with
        ([c live tls.close])
        (let
          [raw (tls.pending (& c))]
          [limits (wire.default-limits)]
          (match (wire.decode-client-hello
            (buf.bytes-slice-view raw 9 (- (buf.bytes-length raw) 9))
            (& limits))
            [(wire.TlsClientHelloOk h) h]
            [_ (io.panic "production ClientHello encoding")])))]
    [_ (io.panic "system randomness")]))

(test
  c165-tls-production-randomness
  (let
    [a (production-hello)]
    [b (production-hello)]
    [i (wire.find-extension (& a.extensions) wire.extension-key-share)]
    [j (wire.find-extension (& b.extensions) wire.extension-key-share)]
    (test.assert-i64-eq (buf.len (& a.random)) 32 "ClientHello.random width")
    (test.assert-true
      (not
        (trust.bytes-equal?
          (buf.as-bytes (& a.random))
          (buf.as-bytes (& b.random))))
      "fresh nonce")
    (test.assert-true (and (>= i 0) (>= j 0)) "initial P-256 share")
    (test.assert-true
      (not
        (trust.bytes-equal?
          (wire.extension-data (& a.extensions) i)
          (wire.extension-data (& b.extensions) j)))
      "fresh ephemeral share")))

(include-str negotiation "stdlib/tests/fixtures/tls_client/negotiation.trace.in")

(cfg
  test
  (define (reject-server [name : (& str)] [alert : i64]) : unit
    (expect-alert
      (received (hello-sent "localhost" now) (& (row (& negotiation) name)) 7)
      alert)))

(test
  c165-tls-server-parameters
  (reject-server "bad_version" wire.alert-protocol-version)
  (reject-server "bad_legacy" wire.alert-illegal-parameter)
  (reject-server "bad_sid" wire.alert-illegal-parameter)
  (reject-server "compression" wire.alert-illegal-parameter)
  (reject-server "bad_group" wire.alert-illegal-parameter)
  (reject-server "duplicate" wire.alert-illegal-parameter)
  (reject-server "psk" wire.alert-unsupported-extension)
  (reject-server "no_share" wire.alert-missing-extension)
  (reject-server "retry_noop" wire.alert-illegal-parameter)
  (reject-server "retry_shared_group" wire.alert-illegal-parameter)
  (expect-alert
    (received
      (after-hello "localhost" now)
      (& (row (& negotiation) "early_selection"))
      7)
    wire.alert-unsupported-extension)
  (expect-alert
    (received
      (after-hello "localhost" now)
      (& (row (& negotiation) "unoffered_extension"))
      7)
    wire.alert-unsupported-extension)
  (expect-alert
    (received
      (after-hello "localhost" now)
      (& (row (& negotiation) "protected_ccs"))
      7)
    wire.alert-unexpected-message))

(define (split-write
  [c : tls.Client]
  [expected : (& buf.ByteBuf)]
  [split : i64]) : tls.Client
  (let
    [n (buf.len expected)]
    [k (% split (+ (buf.len expected) 1))]
    (test.assert-true
      (trust.bytes-equal? (tls.pending (& c)) (buf.as-bytes expected))
      "initial ciphertext")
    (set! c (tls.acknowledge c k))
    (test.assert-true
      (trust.bytes-equal?
        (tls.pending (& c))
        (buf.bytes-slice-view (buf.as-bytes expected) k (- n k)))
      "partial ciphertext")
    (tls.acknowledge c (- n k))))

(cfg
  test
  (define (check-split
    [flight : (& buf.ByteBuf)]
    [ch : (& buf.ByteBuf)]
    [sh : (& buf.ByteBuf)]
    [cf : (& buf.ByteBuf)]
    [k : i64]) : unit
    (let
      [c (split-write (open "localhost" now) ch k)]
      [n (buf.len flight)]
      (set! c (received c sh 65535))
      (set! c (tls.feed c (buf.bytes-slice-view (buf.as-bytes flight) 0 k)))
      (test.assert-i64-eq (tls.consumed-input (& c)) k "first read")
      (unless
        (= k n)
        (test.assert-true
          (not (tls.authenticated? (& c)))
          "incomplete Finished")
        (set!
          c
          (tls.feed c (buf.bytes-slice-view (buf.as-bytes flight) k (- n k)))))
      (test.assert-true (tls.authenticated? (& c)) "both reads authenticate")
      (tls.close (split-write c cf k)))))

(test
  c165-tls-every-partial-split
  (let
    [flight (data "combined")]
    [ch (data "client")]
    [sh (data "server")]
    [cf (data "client_finished")]
    [k : i64 0]
    (while (<= k (buf.len (& flight)))
      (with-arena scratch (check-split (& flight) (& ch) (& sh) (& cf) k))
      (set! k (+ k 1)))))

(test
  c165-tls-post-handshake-messages
  (let
    [c (received (exchange "combined" 65535) (& (data "ticket")) 1)]
    (match (tls.poll (& c))
      [(tls.NeedInput) unit]
      [_ (io.panic "ignored ticket consumed")])
    (test.assert-true
      (tls.authenticated? (& c))
      "ticket preserves application stream")
    (tls.close c))
  (expect-alert
    (received (exchange "combined" 65535) (& (data "post_auth")) 1)
    wire.alert-unexpected-message))

(cfg
  test
  (define (with-limits [limits : wire.TlsWireLimits] [ca : (& str)]) : tls.Client
    (match (tls.start
      (hello.Offer "localhost" (buf.from-bytes (buf.str-as-bytes "h2")))
      (authentication "localhost" now ca)
      (tls.Randomness nonce! key)
      limits
      (history.default-limits))
      [(tls.Started c)
        (received (sent c (& (data "client")) 1) (& (data "server")) 1)]
      [_ (io.panic "limits: start")])))

(test
  c165-tls-policy-and-alert-output
  (let
    [limits (wire.default-limits)]
    (set! limits.max-plaintext-fragment 256)
    (expect-alert
      (received (with-limits limits (& root)) (& (data "combined")) 31)
      wire.alert-record-overflow))
  (expect-alert
    (received
      (with-limits (wire.default-limits) (& ec-root))
      (& (data "combined"))
      31)
    wire.alert-unknown-ca)
  (let
    [c (received (after-hello "localhost" now) (& (data "bad_signature")) 31)]
    (set! c (sent c (& (row (& negotiation) "bad_signature_alert")) 1))
    (match (tls.poll (& c))
      [(tls.Failed (tls.LocalAlert code))
        (test.assert-i64-eq
          code
          wire.alert-decrypt-error
          "terminal signature error")]
      [_ (io.panic "terminal after alert drain")])
    (set! c (tls.transport-status c (tls.Cancel)))
    (test.assert-i64-eq
      (buf.bytes-length (tls.pending (& c)))
      0
      "terminal alert sent once")
    (tls.close c)))

(include-str limit-trace "stdlib/tests/fixtures/tls_client/limits.trace.in")

(cfg
  test
  (define (limit-row [name : (& str)]) : buf.ByteBuf
    (row (& limit-trace) name)))

(define (injected-rejection
  [chain : (& chain wire.TlsCertificate)]
  [_anchors : (& c trust.Anchors)]
  [_references : (& c x509.ServiceReferences)]
  [_policy : verify.Policy]
  [code : i64]) : verify.Verification
  (test.assert-true
    (> (array-length chain.entries) 0)
    "verifier received a leaf")
  (test.assert-true (!= code -999) "verifier called before frame accepted")
  (verify.Rejected code (verify.MalformedChain)))

(cfg
  test
  (define (start-bounded
    [auth : tls.Authentication]
    [limits : wire.TlsWireLimits]
    [budget : history.TlsTranscriptLimits]) : tls.Start
    (tls.start
      (hello.Offer "localhost" (buf.from-bytes (buf.str-as-bytes "h2")))
      auth
      (tls.Randomness nonce! key)
      limits
      budget)))

(define (wire-budget [n : i64]) : wire.TlsWireLimits
  (let
    [limits (wire.default-limits)]
    (set! limits.max-handshake-body n)
    limits))

(define (frame-budget [n : i64]) : history.TlsTranscriptLimits
  (let
    [limits (history.default-limits)]
    (set! limits.max-frame-body n)
    limits))

(cfg
  test
  (define (verifier-client
    [wire-body : i64]
    [transcript-body : i64]
    [code : i64]) : tls.Client
    (match (start-bounded
      (make-authentication "localhost" code (& root) true)
      (wire-budget wire-body)
      (frame-budget transcript-body))
      [(tls.Started c)
        (received (sent c (& (data "client")) 1) (& (data "server")) 7)]
      [_ (io.panic "bounded client start")])))

(cfg
  test
  (define (check-rejection
    [injected : i64]
    [expected : i64]
    [alert-row : (& str)]) : unit
    (let
      [c
        (received (verifier-client 4096 4096 injected) (& (data "combined")) 17)]
      (expect-alert (sent c (& (limit-row alert-row)) 1) expected))))

(cfg
  test
  (define (check-certificate-admission
    [input : (& str)]
    [expected : i64]
    [alert-row : (& str)]) : unit
    (let
      [c (received (verifier-client 4096 4096 -999) (& (limit-row input)) 1)]
      (expect-alert (sent c (& (limit-row alert-row)) 1) expected))))

(test
  c165-tls-certificate-admission
  (check-certificate-admission
    "empty_server"
    wire.alert-decode-error
    "decode_alert")
  (check-certificate-admission
    "server_context"
    wire.alert-illegal-parameter
    "parameter_alert")
  (check-certificate-admission
    "leaf_extension"
    wire.alert-unsupported-extension
    "extension_alert")
  (check-certificate-admission
    "issuer_extension"
    wire.alert-unsupported-extension
    "extension_alert"))

(test
  c165-tls-verifier-boundary
  (check-rejection
    wire.alert-access-denied
    wire.alert-access-denied
    "denied_alert")
  (check-rejection
    wire.alert-close-notify
    wire.alert-bad-certificate
    "bad_cert_alert")
  (check-rejection
    wire.alert-user-canceled
    wire.alert-bad-certificate
    "bad_cert_alert")
  (check-rejection 256 wire.alert-bad-certificate "bad_cert_alert")
  (check-rejection -1 wire.alert-bad-certificate "bad_cert_alert")
  (check-rejection 255 wire.alert-bad-certificate "bad_cert_alert"))

(cfg
  test
  (define (check-header-cap [wire-body : i64] [transcript-body : i64]) : unit
    (let
      [c
        (received
          (verifier-client wire-body transcript-body -999)
          (& (limit-row "cert_prefix"))
          1)]
      (match (tls.poll (& c))
        [(tls.NeedInput) unit]
        [_ (io.panic "partial Certificate header")])
      (expect-alert
        (received c (& (limit-row "cert_header_end")) 1)
        wire.alert-decode-error)
      (expect-alert
        (received
          (verifier-client wire-body transcript-body -999)
          (& (data "combined"))
          65535)
        wire.alert-decode-error))))

(test
  c165-tls-handshake-body-budget
  ;; The captured Certificate has 834 body bytes plus its four-byte header.
  (check-header-cap 4096 833)
  (check-header-cap 833 4096)
  (let
    [c
      (received
        (verifier-client 834 834 wire.alert-access-denied)
        (& (limit-row "cert_prefix"))
        1)]
    (set! c (received c (& (limit-row "cert_header_end")) 1))
    (expect-alert
      (received c (& (limit-row "cert_body")) 1)
      wire.alert-access-denied)))

(cfg
  test
  (define (check-invalid-record-limit [plain : i64] [cipher : i64]) : unit
    (let
      [limits (wire.default-limits)]
      (set! limits.max-plaintext-fragment plain)
      (set! limits.max-ciphertext-fragment cipher)
      (match (start-bounded
        (authentication "localhost" now (& root))
        limits
        (history.default-limits))
        [(tls.InvalidConfiguration) unit]
        [_ (io.panic "undersized KeyUpdate limit accepted")]))))

(test
  c165-tls-minimum-control-record
  (check-invalid-record-limit 4 22)
  (check-invalid-record-limit 5 21)
  (let
    [limits (wire.default-limits)]
    (set! limits.max-plaintext-fragment 5)
    (set! limits.max-ciphertext-fragment 22)
    (match (start-bounded
      (authentication "localhost" now (& root))
      limits
      (history.default-limits))
      [(tls.Started c)
        (set! c (sent c (& (limit-row "client5")) 1))
        (set! c (received c (& (limit-row "server5")) 7))
        (set! c (received c (& (limit-row "flight5")) 31))
        (test.assert-true
          (tls.authenticated? (& c))
          "minimum record limits authenticate")
        (let
          [finished (buf.bytes-length (tls.pending (& c)))]
          (set! c (tls.acknowledge c finished)))
        (set! c (tls.schedule-update c false))
        (tls.close (sent c (& (limit-row "update5")) 1))]
      [_ (io.panic "minimum control record limits rejected")])))