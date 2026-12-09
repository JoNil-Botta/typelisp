;# Authenticated TLS 1.3 client reactor. Each operation transfers the single
;# session owner. Transport acknowledgements count bytes in the exposed suffix.
(import stdlib.arena)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_p256_ecdh as ecdh)
(import stdlib.crypto_random as random)
(import stdlib.net.tls_client_hello as hello)
(import stdlib.net.tls_client_keys as keys)
(import stdlib.net.tls_client_verify as verify)
(import stdlib.net.tls_transcript as transcript)
(import stdlib.net.tls_wire as wire)
(import stdlib.tls_record as record)
(import stdlib.tls_schedule as schedule)
(import stdlib.x509)
(import stdlib.x509_trust as trust)

;: Caller-supplied certificate policy, identity and time. The verifier returns
;: an opaque signing key only on successful path and service identity checks.
(defstruct Authentication
  (anchors trust.Anchors)
  (references x509.ServiceReferences)
  (policy verify.Policy)
  (now-ms i64)
  (verify
    (->
      (& chain wire.TlsCertificate)
      (& c trust.Anchors)
      (& c x509.ServiceReferences)
      verify.Policy
      i64
      verify.Verification)))

;: Both draws are explicit. The production provider uses OS entropy for both.
(defstruct Randomness
  (fill (-> (&mut out bytes) random.ResultFillRandom))
  (generate (-> ecdh.KeyGenResult)))

;: Use the operating system for the nonce and the ephemeral private key.
(define (system-randomness) : Randomness
  (Randomness random.fill-random! ecdh.generate))

;: The next authenticated-protocol transition expected from the peer.
(defenum Phase
  (ServerHello)
  (EncryptedExtensions)
  (CertificateOrRequest)
  (Certificate)
  (CertificateVerify)
  (Finished)
  (Connected)
  (Terminated))

;: Local termination and peer alerts are distinct from transport truncation.
(defenum End
  (Live)
  (LocalAlert i64)
  (PeerAlert i64)
  (Truncated)
  (Canceled)
  (TimedOut)
  (IoFailure))

;: The handshake owns the ephemeral key until ServerHello installs traffic keys.
(defenum Exchange
  (:cleanup close-exchange)
  (NoExchange)
  (Ephemeral ecdh.KeyPair (:owned))
  (Handshake schedule.TlsHandshake (:owned)))

;: The active read epoch, if protected server records are expected.
(defenum Receiver
  (:cleanup close-receiver)
  (NoReceiver)
  (Reading record.TlsReadEpoch (:owned)))

;: A partial KeyUpdate owns both write epochs until the final acknowledgment.
(defenum Sender
  (:cleanup close-sender)
  (NoSender)
  (Writing record.TlsWriteEpoch (:owned))
  (Updating record.TlsPendingUpdate (:owned) bool))

;: The verified leaf is retained until CertificateVerify checks its signature.
(defenum Identity
  (NoLeaf)
  (Leaf verify.VerifiedLeaf))

;: A generation holds only the traffic material derived by its KeyUpdate.
;: The initial plaintext scratch buffer belongs to the connection arena.
(unsafe
  (define (destroy-generation [handle : i64]) : unit
    (unless
      (= handle 0)
      (unsafe
        ;; lint-allow: raw-arena-op -- the move-only Generation retires after all keys and pending output allocated in it.
        (arena.tl_arena_destroy handle)))))

;: Own the arena containing one traffic-key generation.
(defstruct Generation
  (:cleanup close-generation)
  (handle i64 (:cleanup destroy-generation) (:opaque)))

;: Wipe unread application data on owner drop as well as on consume.
(define (wipe-buffer [buffer : buf.ByteBuf]) : unit
  (record.clear-plaintext! (&mut buffer)))

;: Bounded state and pending data, including one record of incoming application bytes.
(defstruct Client
  (:cleanup close)
  (read-generation Generation (:owned) (:opaque))
  (write-generation Generation (:owned) (:opaque))
  (pending-generation Generation (:owned) (:opaque))
  (exchange Exchange (:owned) (:opaque))
  (rx Receiver (:owned) (:opaque))
  (tx Sender (:owned) (:opaque))
  (phase Phase (:opaque))
  (end End (:opaque))
  (auth Authentication (:opaque))
  (offer hello.Offer (:opaque))
  (random buf.ByteBuf (:opaque))
  (history transcript.TlsTranscript (:opaque))
  (records wire.TlsRecordReader (:opaque))
  (messages wire.TlsHandshakeReader (:opaque))
  (identity Identity (:opaque))
  (rejection verify.Rejection (:opaque))
  (alpn buf.ByteBuf (:opaque))
  (retried bool (:opaque))
  (client-cert bool (:opaque))
  (peer-closed bool (:opaque))
  (local-closed bool (:opaque))
  (response-due bool (:opaque))
  (awaiting-update bool (:opaque))
  (out buf.ByteBuf (:opaque))
  (sent i64 (:opaque))
  (app buf.ByteBuf (:cleanup wipe-buffer) (:opaque))
  (consumed i64 (:opaque))
  (frame buf.ByteBuf (:opaque)))

;: Construction either returns one session owner or a typed startup error.
(defenum Start
  (:must-use)
  (:cleanup close-start)
  (Started Client (:owned))
  (InvalidConfiguration)
  (RandomFailed)
  (StartFailed))

;: Hash locally generated messages through the same complete-frame authority.
(define (absorb-local!
  [history : (&mut transcript.TlsTranscript)]
  [frame : (& bytes)]
  [limits : wire.TlsWireLimits]) : bool
  (let
    [reader (wire.handshake-reader-new limits)]
    (match (wire.handshake-reader-feed! (&mut reader) frame)
      [(wire.TlsWireErr _) (return false)]
      [_ unit])
    (match (wire.handshake-reader-next! (&mut reader))
      [(wire.TlsHandshakeReady _ _)
        (match (transcript.absorb! history (& reader))
          [(transcript.TlsTranscriptOk) true]
          [_ false])]
      [_ false])))

;: Construct and queue a fresh ClientHello. Empty legacy session ID disables
;: compatibility mode. Each wire and transcript budget is checked before use.
(define (start
  [offer : hello.Offer]
  [auth : Authentication]
  [rng : Randomness]
  [limits : wire.TlsWireLimits]
  [budget : transcript.TlsTranscriptLimits]) : Start
  (unless
    (and
      (wire.limits-valid? (& limits))
      (hello.valid-offer? (& offer))
      (hello.fits? (& offer) 0 (& limits) budget.max-frame-body)
      (>= limits.max-plaintext-fragment 5)
      (>= limits.max-ciphertext-fragment 22))
    (return (InvalidConfiguration)))
  (when
    (< budget.max-frame-body limits.max-handshake-body)
    (set! limits.max-handshake-body budget.max-frame-body))
  (let
    [history
      (match (transcript.new budget)
        [(transcript.TlsTranscriptNewOk value) value]
        [_ (return (InvalidConfiguration))])]
    [nonce (buf.from-array (__tl_make-array u8 32))]
    (match (rng.fill (buf.as-mut-bytes (&mut nonce)))
      [(random.ErrFillRandom _) (return (RandomFailed))]
      [_ unit])
    (match (rng.generate)
      [(ecdh.KeyGenErr _) (RandomFailed)]
      [(ecdh.KeyGenOk pair)
        (let
          [message
            (hello.encode
              (& offer)
              (buf.as-bytes (& nonce))
              (ecdh.public-share (& pair))
              (buf.str-as-bytes ""))]
          (unless
            (absorb-local! (&mut history) (buf.as-bytes (& message)) limits)
            (ecdh.close-key-pair pair)
            (return (StartFailed)))
          (Started
            (Client
              (Generation 0)
              (Generation 0)
              (Generation 0)
              (Ephemeral pair)
              (NoReceiver)
              (NoSender)
              (ServerHello)
              (Live)
              auth
              offer
              nonce
              history
              (wire.record-reader-new limits)
              (wire.handshake-reader-new limits)
              (NoLeaf)
              (verify.NoRejection)
              (buf.new)
              false
              false
              false
              false
              false
              false
              (wire.encode-handshake-records
                (buf.new)
                wire.legacy-version-tls12
                (buf.as-bytes (& message))
                limits.max-plaintext-fragment)
              0
              (buf.with-capacity limits.max-plaintext-fragment)
              0
              (buf.with-capacity (+ 5 limits.max-ciphertext-fragment)))))])))

;: The transport writes at most this suffix, then acknowledges the exact count.
(define (pending [c : (& c Client)]) : (& c bytes)
  (match (& c.tx)
    [(Updating update _) (record.pending-bytes update)]
    [_
      (buf.bytes-slice-view
        (buf.as-bytes (& c.out))
        c.sent
        (- (buf.len (& c.out)) c.sent))]))

;: Return authenticated application data held until consume or termination.
(define (application-data [c : (& c Client)]) : (& c bytes)
  (buf.as-bytes (& c.app)))

;: True only after path, identity, signature and server Finished verification.
(define (authenticated? [c : (& Client)]) : bool
  (match c.phase
    [(Connected) true]
    [_ false]))

;: True after the authenticated peer sends close_notify.
(define (peer-closed? [c : (& Client)]) : bool
  c.peer-closed)

;: Why the verifier rejected the server chain, or NoRejection.
(define (certificate-rejection [c : (& c Client)]) : (& c verify.Rejection)
  (& c.rejection))

;: Inspect the terminal status without consuming pending alert output.
(define (termination [c : (& c Client)]) : (& c End)
  (& c.end))

;: Return the authenticated ALPN selection or an empty view.
(define (negotiated-alpn [c : (& c Client)]) : (& c bytes)
  (if (authenticated? c)
    (buf.as-bytes (& c.alpn))
    (buf.str-as-bytes "")))

;: Number of input bytes accepted by the most recent feed or write.
(define (consumed-input [c : (& Client)]) : i64
  c.consumed)

;: Return the receive credit after consuming the entire borrowed app fragment.
(define (consume! [c : (&mut Client)]) : unit
  (record.clear-plaintext! (&mut c.app)))

(unsafe
  (define (queue-alert! [c : (&mut Client)] [level : i64] [code : i64]) : unit
    (let
      [alert (wire.encode-alert (buf.new) level code)]
      (match c.tx
        [(NoSender)
          (let
            [frame
              (wire.encode-record
                (buf.new)
                wire.content-type-alert
                wire.legacy-version-tls12
                (buf.as-bytes (& alert)))]
            (wire.buffer-append!
              (&mut c.out)
              (buf.as-bytes (& frame))
              0
              (buf.len (& frame))))]
        [(Writing writer)
          (match (record.protect!
            (&mut writer)
            wire.content-type-alert
            (buf.as-bytes (& alert))
            0)
            [(record.Protected frame)
              (wire.buffer-append!
                (&mut c.out)
                (buf.as-bytes (& frame))
                0
                (buf.len (& frame)))]
            [_ unit])]
        [_ unit]))))

;: Release every live secret. Ciphertext already staged for a safe fatal alert
;: may finish draining after the session is terminal.
(define (terminate [c : Client] [reason : End]) : Client
  (when
    (match reason
      [(Live) true]
      [_ false])
    (return c))
  (when
    (match c.phase
      [(Terminated) true]
      [_ false])
    (return c))
  (let
    [available (= (buf.bytes-length (pending (& c))) 0)]
    (set! c.out.len 0)
    (set! c.sent 0)
    (match reason
      [(Canceled)
        (when
          (and available (not c.local-closed))
          (unless
            (authenticated? (& c))
            (unsafe
              (queue-alert!
                (&mut c)
                wire.alert-level-warning
                wire.alert-user-canceled)))
          (unsafe
            (queue-alert!
              (&mut c)
              wire.alert-level-warning
              wire.alert-close-notify)))]
      [(LocalAlert code)
        (when
          (and available (not c.local-closed))
          (unsafe
            (queue-alert! (&mut c) wire.alert-level-fatal code)))]
      [_ unit])
    (close-exchange c.exchange)
    (set! c.exchange (NoExchange))
    (close-sender c.tx)
    (set! c.tx (NoSender))
    (close-receiver c.rx)
    (set! c.rx (NoReceiver))
    (close-generation c.read-generation)
    (set! c.read-generation (Generation 0))
    (close-generation c.write-generation)
    (set! c.write-generation (Generation 0))
    (close-generation c.pending-generation)
    (set! c.pending-generation (Generation 0))
    (consume! (&mut c))
    (transcript.close! (&mut c.history))
    (set! c.phase (Terminated))
    (set! c.end reason)
    c))

;: EOF without the authenticated close_notify is a truncation.
(define (eof [c : Client]) : Client
  (if c.peer-closed
    c
    (terminate c (Truncated))))

;: Largest protected plaintext including inner type allowed by both budgets.
(define (inner-limit [limits : (& wire.TlsWireLimits)]) : i64
  (if (< (- limits.max-ciphertext-fragment 16) (record.max-inner-length))
    (- limits.max-ciphertext-fragment 16)
    (record.max-inner-length)))

;: Record and transcript readers must hold the same complete server message.
(define (held-body [c : (& c Client)]) : (& c bytes)
  (wire.handshake-body (wire.handshake-reader-message (& c.messages))))

(unsafe
  (define (absorb-held! [c : (&mut Client)]) : bool
    (match (transcript.absorb! (&mut c.history) (& c.messages))
      [(transcript.TlsTranscriptOk) true]
      [_ false])))

;: Queue the second ClientHello after an authenticated-by-transcript HRR shape.
(unsafe
  (define (retry!
    [c : (&mut Client)]
    [cookie : (& bytes)]
    [limits : wire.TlsWireLimits]) : i64
    (unless
      (hello.fits?
        (& c.offer)
        (buf.bytes-length cookie)
        (& limits)
        c.history.limits.max-frame-body)
      (return wire.alert-illegal-parameter))
    (match (transcript.hello-retry! (&mut c.history) (& c.messages))
      [(transcript.TlsTranscriptErr _) (return wire.alert-illegal-parameter)]
      [_ unit])
    (match c.exchange
      [(Ephemeral pair)
        (let
          [message
            (hello.encode
              (& c.offer)
              (buf.as-bytes (& c.random))
              (ecdh.public-share (& pair))
              cookie)]
          (unless
            (absorb-local! (&mut c.history) (buf.as-bytes (& message)) limits)
            (return wire.alert-internal-error))
          (set!
            c.out
            (wire.encode-handshake-records
              (buf.new)
              wire.legacy-version-tls12
              (buf.as-bytes (& message))
              c.records.limits.max-plaintext-fragment))
          (set! c.sent 0)
          (set! c.retried true)
          0)]
      [_ wire.alert-internal-error])))

(unsafe
  (define (server-hello [c : Client]) : Client
    (unless
      (wire.handshake-reader-at-record-boundary? (& c.messages))
      (return (terminate c (LocalAlert wire.alert-unexpected-message))))
    (match (hello.server-choice
      (held-body (& c))
      (& c.records.limits)
      c.retried)
      [(hello.NegotiationError code) (terminate c (LocalAlert code))]
      [(hello.Retry cookie)
        (let
          [code
            (unsafe
              (retry! (&mut c) (buf.as-bytes (& cookie)) c.records.limits))]
          (if (= code 0)
            c
            (terminate c (LocalAlert code))))]
      [(hello.PeerShare peer)
        (unless
          (unsafe
            (absorb-held! (&mut c)))
          (return (terminate c (LocalAlert wire.alert-internal-error))))
        (let
          [limit (inner-limit (& c.records.limits))]
          (match (ann c.exchange : Exchange)
            [(Ephemeral pair)
              (set! c.exchange (NoExchange))
              (match (keys.handshake
                pair
                (buf.as-bytes (& peer))
                (& c.history)
                limit)
                [(keys.InstallFailed code) (terminate c (LocalAlert code))]
                [(keys.HandshakeKeys state reader writer)
                  (close-exchange c.exchange)
                  (set! c.exchange (Handshake state))
                  (close-receiver c.rx)
                  (set! c.rx (Reading reader))
                  (close-sender c.tx)
                  (set! c.tx (Writing writer))
                  (set! c.phase (EncryptedExtensions))
                  c])]
            [(Handshake old)
              (schedule.close-handshake old)
              (set! c.exchange (NoExchange))
              (terminate c (LocalAlert wire.alert-internal-error))]
            [(NoExchange)
              (set! c.exchange (NoExchange))
              (terminate c (LocalAlert wire.alert-internal-error))]))])))

;: Validate all recognized CertificateRequest extension bodies used by this profile.
(define (request-alert [body : (& bytes)] [limits : (& wire.TlsWireLimits)]) : i64
  (match (wire.decode-certificate-request body limits)
    [(wire.TlsCertificateRequestErr error) error.alert]
    [(wire.TlsCertificateRequestOk request)
      (unless
        (= (buf.len (& request.context)) 0)
        (return wire.alert-illegal-parameter))
      (let
        [i : i64 0]
        (while (< i (array-length request.extensions))
          (let
            [kind (array-ref request.extensions i).ext-type]
            [data : (& request bytes)
              (wire.extension-data (& request.extensions) i)]
            (cond
              [(or
                  (= kind wire.extension-signature-algorithms)
                  (= kind wire.extension-signature-algorithms-cert))
                (match (wire.decode-signature-schemes data limits)
                  [(wire.TlsCodesErr error) (return error.alert)]
                  [_ unit])]
              [(= kind wire.extension-certificate-authorities)
                (match (wire.decode-certificate-authorities data limits)
                  [(wire.TlsBytesListErr error) (return error.alert)]
                  [_ unit])]
              [else unit]))
          (set! i (+ i 1)))
        0)]))

;: Check the encrypted handshake sequence before adding the frame to the hash.
(unsafe
  (define (check-message!
    [c : (&mut c Client)]
    [kind : i64]
    [policy : verify.Policy]) : i64
    (cond
      [(and
        (= kind wire.handshake-encrypted-extensions)
        (match c.phase
          [(EncryptedExtensions) true]
          [_ false]))
        (match (hello.encrypted-extensions
          (held-body c)
          (& c.records.limits)
          (& c.offer))
          [(wire.TlsBytesErr error) (return error.alert)]
          [(wire.TlsBytesOk selection) (set! c.alpn selection)])
        (set! c.phase (CertificateOrRequest))]
      [(and
        (= kind wire.handshake-certificate-request)
        (match c.phase
          [(CertificateOrRequest) true]
          [_ false]))
        (let
          [code (request-alert (held-body c) (& c.records.limits))]
          (unless (= code 0) (return code)))
        (set! c.client-cert true)
        (set! c.phase (Certificate))]
      [(and
        (= kind wire.handshake-certificate)
        (match c.phase
          [(or (CertificateOrRequest) (Certificate)) true]
          [_ false]))
        (match (wire.decode-certificate (held-body c) (& c.records.limits))
          [(wire.TlsCertificateErr error) (return error.alert)]
          [(wire.TlsCertificateOk chain)
            (when
              (= (array-length chain.entries) 0)
              (return wire.alert-decode-error))
            (let
              [code (verify.server-certificate-metadata-alert (& chain))]
              [authenticate c.auth.verify]
              (unless (= code 0) (return code))
              (match (authenticate
                (& chain)
                (& c.auth.anchors)
                (& c.auth.references)
                policy
                c.auth.now-ms)
                [(verify.Rejected code why)
                  (set! c.rejection why)
                  (return (verify.rejection-alert code))]
                [(verify.Verified leaf) (set! c.identity (Leaf leaf))]))])
        (set! c.phase (CertificateVerify))]
      [(and
        (= kind wire.handshake-certificate-verify)
        (match c.phase
          [(CertificateVerify) true]
          [_ false]))
        (match (wire.decode-certificate-verify (held-body c))
          [(wire.TlsCertificateVerifyErr error) (return error.alert)]
          [(wire.TlsCertificateVerifyOk cv)
            (match c.identity
              [(NoLeaf) (return wire.alert-internal-error)]
              [(Leaf leaf)
                (let
                  [code
                    (verify.certificate-verify (& leaf) (& c.history) (& cv))]
                  (unless (= code 0) (return code)))])])
        (set! c.phase (Finished))]
      [else (return wire.alert-unexpected-message)])
    (if (unsafe
      (absorb-held! c))
      0
      wire.alert-internal-error)))

;: Split local handshake bytes into protected records at the configured bounds.
(unsafe
  (define (send-handshake!
    [c : (&mut Client)]
    [message : (& bytes)]
    [limits : wire.TlsWireLimits]) : bool
    (unless (absorb-local! (&mut c.history) message limits) (return false))
    (match c.tx
      [(Writing writer)
        (let
          [i : i64 0]
          [n (buf.bytes-length message)]
          [limit (- (inner-limit (& c.records.limits)) 1)]
          (when
            (> limit c.records.limits.max-plaintext-fragment)
            (set! limit c.records.limits.max-plaintext-fragment))
          (while (< i n)
            (let
              [take
                (if (< (- n i) limit)
                  (- n i)
                  limit)]
              (match (record.protect!
                (&mut writer)
                wire.content-type-handshake
                (buf.bytes-slice-view message i take)
                0)
                [(record.ProtectFailed _) (return false)]
                [(record.Protected bytes)
                  (wire.buffer-append!
                    (&mut c.out)
                    (buf.as-bytes (& bytes))
                    0
                    (buf.len (& bytes)))])
              (set! i (+ i take))))
          true)]
      [_ false])))

(unsafe
  (define (finish [c : Client]) : Client
    (unless
      (wire.handshake-reader-at-record-boundary? (& c.messages))
      (return (terminate c (LocalAlert wire.alert-unexpected-message))))
    (match (ann c.exchange : Exchange)
      [(Handshake state)
        (set! c.exchange (NoExchange))
        (let
          [code (keys.finished-alert (& state) (& c.history) (held-body (& c)))]
          (unless
            (= code 0)
            (schedule.close-handshake state)
            (return (terminate c (LocalAlert code)))))
        (unless
          (unsafe
            (absorb-held! (&mut c)))
          (schedule.close-handshake state)
          (return (terminate c (LocalAlert wire.alert-internal-error))))
        (match (keys.application
          state
          (& c.history)
          (inner-limit (& c.records.limits)))
          [(keys.ApplicationFailed)
            (terminate c (LocalAlert wire.alert-internal-error))]
          [(keys.ApplicationKeys remaining reader writer)
            (close-receiver c.rx)
            (set! c.rx (Reading reader))
            (when
              c.client-cert
              (let
                [empty
                  (wire.encode-certificate
                    (buf.new)
                    (&
                      (wire.TlsCertificate
                        (buf.new)
                        (__tl_make-array wire.TlsCertificateEntry 0))))]
                (unless
                  (unsafe
                    (send-handshake!
                      (&mut c)
                      (buf.as-bytes (& empty))
                      c.records.limits))
                  (schedule.close-client-handshake remaining)
                  (record.close-write writer)
                  (return (terminate c (LocalAlert wire.alert-internal-error))))))
            (match (keys.client-finished remaining (& c.history))
              [(wire.TlsBytesErr error)
                (record.close-write writer)
                (terminate c (LocalAlert error.alert))]
              [(wire.TlsBytesOk message)
                (unless
                  (unsafe
                    (send-handshake!
                      (&mut c)
                      (buf.as-bytes (& message))
                      c.records.limits))
                  (record.close-write writer)
                  (return (terminate c (LocalAlert wire.alert-internal-error))))
                (close-sender c.tx)
                (set! c.tx (Writing writer))
                (set! c.phase (Connected))
                c])])]
      [(Ephemeral pair)
        (ecdh.close-key-pair pair)
        (set! c.exchange (NoExchange))
        (terminate c (LocalAlert wire.alert-unexpected-message))]
      [(NoExchange)
        (set! c.exchange (NoExchange))
        (terminate c (LocalAlert wire.alert-unexpected-message))])))

;: Feed authenticated contents into the bounded handshake or application buffer.
;: Error descriptions are positive for local errors, negative for peer errors.
(unsafe
  (define (receive-content!
    [c : (&mut Client)]
    [kind : i64]
    [content : (& bytes)]) : i64
    (when
      (> (buf.bytes-length content) c.records.limits.max-plaintext-fragment)
      (return wire.alert-record-overflow))
    (match (wire.handshake-reader-note-record! (&mut c.messages) kind)
      [(wire.TlsWireErr error) (return error.alert)]
      [_ unit])
    (cond
      [(= kind wire.content-type-handshake)
        (match (wire.handshake-reader-feed! (&mut c.messages) content)
          [(wire.TlsWireErr error) error.alert]
          [_ 0])]
      [(= kind wire.content-type-alert)
        (match (wire.decode-alert content)
          [(wire.TlsAlertErr error) error.alert]
          [(wire.TlsAlertOk alert)
            (cond
              [(= alert.description wire.alert-user-canceled) 0]
              [(and
                (= alert.description wire.alert-close-notify)
                (authenticated? c))
                (set! c.peer-closed true)
                0]
              [else (- 0 (+ 1 alert.description))])])]
      [(and (= kind wire.content-type-application-data) (authenticated? c))
        (let
          [n (buf.bytes-length content)]
          (wire.buffer-append! (&mut c.app) content 0 n)
          0)]
      [else wire.alert-unexpected-message])))

;: Process every complete handshake message in this record before the next
;: record can be decrypted. KeyUpdate framing is also checked by the epoch.
(unsafe
  (define (messages [c : Client] [peer-update : bool]) : Client
    (while true
      (match (wire.handshake-reader-next! (&mut c.messages))
        [(wire.TlsHandshakeNeedMore) (break)]
        [(wire.TlsHandshakeFailed error)
          (return (terminate c (LocalAlert error.alert)))]
        [(wire.TlsHandshakeReady kind _)
          (cond
            [(authenticated? (& c))
              (unless
                (or
                  (= kind wire.handshake-new-session-ticket)
                  (and
                    peer-update
                    (= kind wire.handshake-key-update)
                    (wire.handshake-reader-at-record-boundary? (& c.messages))))
                (return
                  (terminate c (LocalAlert wire.alert-unexpected-message))))]
            [(and
                (= kind wire.handshake-server-hello)
                (match c.phase
                  [(ServerHello) true]
                  [_ false]))
              (set!
                c
                (unsafe
                  (server-hello c)))]
            [(and
                (= kind wire.handshake-finished)
                (match c.phase
                  [(Finished) true]
                  [_ false]))
              (set!
                c
                (unsafe
                  (finish c)))]
            [else
              (let
                [policy : verify.Policy c.auth.policy]
                [code
                  (unsafe
                    (check-message! (&mut c) kind policy))]
                (unless (= code 0) (return (terminate c (LocalAlert code)))))])
          (when
            (match c.phase
              [(Terminated) true]
              [_ false])
            (return c))]))
    c))

;: Translate an authenticated record result into a terminal alert when needed.
(define (content-result [c : Client] [code : i64]) : Client
  (cond
    [(> code 0) (terminate c (LocalAlert code))]
    [(< code 0) (terminate c (PeerAlert (- -1 code)))]
    [else c]))

;: The record layer retains its connection-owned plaintext buffer. All newly
;: allocated receive traffic material belongs exclusively to the successor.
(unsafe
  (define (rotate-read
    [c : Client]
    [update : record.TlsPeerKeyUpdate]
    [requested : bool]) : Client
    (let
      [handle (arena.tl_arena_make_small)]
      [owner : arena.Arena
        (unsafe
          (arena.from-raw-handle handle))]
      [outcome (in-arena owner (record.accept-key-update update))]
      (close-generation c.read-generation)
      (set! c.read-generation (Generation handle))
      (match outcome
        [(record.PeerUpdateAlert code) (terminate c (LocalAlert code))]
        [(record.PeerUpdated next)
          (close-receiver c.rx)
          (set! c.rx (Reading next))
          (set! c.awaiting-update false)
          (when
            (and
              requested
              (not
                (match (& c.tx)
                  [(Updating _ false) true]
                  [_ false])))
            (set! c.response-due true))
          (unsafe
            (messages c true))]))))

(unsafe
  (define (protected-input [c : Client]) : Client
    (set! c.frame.len 0)
    (wire.buffer-append!
      (&mut c.frame)
      (buf.as-bytes (& c.records.header-bytes))
      0
      5)
    (wire.buffer-append!
      (&mut c.frame)
      (wire.record-reader-fragment (& c.records))
      0
      c.records.header.length)
    (match (ann c.rx : Receiver)
      [(NoReceiver)
        (set! c.rx (NoReceiver))
        (terminate c (LocalAlert wire.alert-unexpected-message))]
      [(Reading reader)
        (set! c.rx (NoReceiver))
        (match (record.unprotect reader (buf.as-bytes (& c.frame)))
          [(record.ReceiveAlert code) (terminate c (LocalAlert code))]
          [(record.Authenticated event)
            (let
              [kind (record.event-type (& event))]
              [code
                (unsafe
                  (receive-content!
                    (&mut c)
                    kind
                    (record.event-content (& event))))]
              (if c.peer-closed
                (begin
                  (record.close-event event)
                  (close-generation c.read-generation)
                  (set! c.read-generation (Generation 0)))
                (begin
                  (close-receiver c.rx)
                  (set! c.rx (Reading (record.continue-read event)))))
              (if (and (= code 0) (= kind wire.content-type-handshake))
                (unsafe
                  (messages c false))
                (content-result c code)))]
          [(record.AuthenticatedKeyUpdate update)
            (unless
              (authenticated? (& c))
              (record.close-peer-key-update update)
              (return (terminate c (LocalAlert wire.alert-unexpected-message))))
            (let
              [requested
                (= (record.update-request (& update)) wire.key-update-requested)]
              [code
                (unsafe
                  (receive-content!
                    (&mut c)
                    wire.content-type-handshake
                    (record.update-content (& update))))]
              (unless
                (= code 0)
                (record.close-peer-key-update update)
                (return (content-result c code)))
              (unsafe
                (rotate-read c update requested)))])])))

;: Accept at most one record from a transport read. An unacknowledged
;: ClientHello or unread application fragment applies backpressure. Once server
;: Finished verifies, input may continue while client Finished drains.
(define (feed [c : Client] [input : (& bytes)]) : Client
  (set! c.consumed 0)
  (when
    (match c.phase
      [(Terminated) true]
      [_ false])
    (return c))
  (when c.peer-closed (set! c.consumed (buf.bytes-length input)) (return c))
  (when (> (buf.len (& c.app)) 0) (return c))
  (when
    (and
      (match c.phase
        [(ServerHello) true]
        [_ false])
      (> (buf.bytes-length (pending (& c))) 0))
    ;; Before the first ClientHello is sent, even the compatibility CCS is illegal.
    (when
      (and
        (not c.retried)
        (> (buf.bytes-length input) 0)
        (= (wire.read-be input 0 1) wire.content-type-change-cipher-spec))
      (return (terminate c (LocalAlert wire.alert-unexpected-message))))
    (return c))
  (let
    [protected
      (match (& c.rx)
        [(Reading _) true]
        [_ false])]
    (match (wire.record-reader-next! (&mut c.records) input protected)
      [(wire.TlsRecordFailed error) (terminate c (LocalAlert error.alert))]
      [(wire.TlsRecordNeedMore taken)
        (set! c.consumed taken)
        c]
      [(wire.TlsRecordComplete taken header)
        (set! c.consumed taken)
        (cond
          [(= header.content-type wire.content-type-change-cipher-spec)
            (if (authenticated? (& c))
              (terminate c (LocalAlert wire.alert-unexpected-message))
              c)]
          [protected
            (unsafe
              (protected-input c))]
          [else
            (match (wire.handshake-reader-note-record!
              (&mut c.messages)
              header.content-type)
              [(wire.TlsWireErr error)
                (return (terminate c (LocalAlert error.alert)))]
              [_ unit])
            (if (= header.content-type wire.content-type-handshake)
              (match (wire.handshake-reader-feed!
                (&mut c.messages)
                (wire.record-reader-fragment (& c.records)))
                [(wire.TlsWireErr error) (terminate c (LocalAlert error.alert))]
                [_
                  (unsafe
                    (messages c false))])
              (match (wire.decode-alert
                (wire.record-reader-fragment (& c.records)))
                [(wire.TlsAlertErr error)
                  (terminate c (LocalAlert error.alert))]
                [(wire.TlsAlertOk alert)
                  (if (= alert.description wire.alert-user-canceled)
                    c
                    (terminate c (PeerAlert alert.description)))]))])])))

;: Begin one old-key update if transport has no pending output.
(define (schedule-update [c : Client] [response : bool]) : Client
  (unless
    (and
      (authenticated? (& c))
      (not c.local-closed)
      (= (buf.bytes-length (pending (& c))) 0))
    (return c))
  (let
    [request (and (not response) (not c.awaiting-update) (not c.response-due))]
    [answer (or response c.response-due)]
    (match (ann c.tx : Sender)
      [(Writing writer)
        (set! c.tx (NoSender))
        (set! c.response-due false)
        (let
          [handle (arena.tl_arena_make_small)]
          [owner : arena.Arena
            (unsafe
              (arena.from-raw-handle handle))]
          [outcome
            (in-arena
              owner
              (let
                [encoded
                  (wire.encode-key-update
                    (buf.new)
                    (if request
                      wire.key-update-requested
                      wire.key-update-not-requested))]
                (record.begin-key-update
                  writer
                  (buf.as-bytes (& encoded))
                  0
                  answer)))]
          (close-generation c.pending-generation)
          (set! c.pending-generation (Generation handle))
          (match outcome
            [(record.UpdatePending update)
              (close-sender c.tx)
              (set! c.tx (Updating update request))
              c]
            [(record.UpdateIgnored old)
              (close-generation c.pending-generation)
              (set! c.pending-generation (Generation 0))
              (close-sender c.tx)
              (set! c.tx (Writing old))
              c]
            [(record.UpdateRejected _ old)
              (close-sender c.tx)
              (set! c.tx (Writing old))
              (terminate c (LocalAlert wire.alert-internal-error))]
            [(record.UpdateClosed _) (terminate c (IoFailure))]))]
      [(Updating old request)
        (set! c.tx (Updating old request))
        c]
      [(NoSender)
        (set! c.tx (NoSender))
        (terminate c (IoFailure))])))

;: Advance only by bytes accepted by the transport. Zero indicates would-block.
(define (acknowledge [c : Client] [count : i64]) : Client
  (let
    [n (buf.bytes-length (pending (& c)))]
    (unless (and (>= count 0) (<= count n)) (return (terminate c (IoFailure))))
    (when (= count 0) (return c))
    (match (ann c.tx : Sender)
      [(Updating update request)
        (set! c.tx (NoSender))
        (match (record.acknowledge! (&mut update) count)
          [(record.RecordRejected _)
            (record.cancel-key-update update)
            (return (terminate c (IoFailure)))]
          [_ unit])
        (close-sender c.tx)
        (match (record.commit-key-update update)
          [(record.UpdateIncomplete old) (set! c.tx (Updating old request))]
          [(record.UpdateCommitted writer)
            (when request (set! c.awaiting-update true))
            (close-generation c.write-generation)
            (set! c.write-generation c.pending-generation)
            (set! c.pending-generation (Generation 0))
            (set! c.tx (Writing writer))])]
      [(Writing writer)
        (set! c.tx (Writing writer))
        (set! c.sent (+ c.sent count))]
      [(NoSender)
        (set! c.tx (NoSender))
        (set! c.sent (+ c.sent count))])
    (when (= count n) (set! c.sent 0) (set! c.out.len 0))
    c))

;: Check pending work before every application write. A pending response is
;: coalesced and emitted before application data. Retry the write after drain.
(define (prepare-write [c : Client]) : Client
  (when
    (or
      (not (authenticated? (& c)))
      c.local-closed
      (> (buf.bytes-length (pending (& c))) 0))
    (return c))
  (when c.response-due (return (schedule-update c true)))
  (when
    (match (& c.tx)
      [(Writing writer)
        (<= (record.write-records-remaining writer) (cast 1 : u64))]
      [_ false])
    (return (schedule-update c false)))
  c)

(unsafe
  (define (seal! [c : (&mut Client)] [kind : i64] [content : (& bytes)]) : bool
    (match c.tx
      [(Writing writer)
        (wire.buffer-reserve! (&mut c.out) (+ 22 (buf.bytes-length content)))
        (match (record.protect-into! (&mut writer) kind content 0 (&mut c.out))
          [(record.RecordOk) true]
          [_ false])]
      [_ false])))

;: Queue at most one bounded fragment. consumed-input is the number of source
;: bytes accepted, including zero when a prior record or KeyUpdate is pending.
(define (write [c : Client] [source : (& bytes)]) : Client
  (set! c (prepare-write c))
  (set! c.consumed 0)
  (unless
    (and
      (authenticated? (& c))
      (not c.local-closed)
      (= (buf.bytes-length (pending (& c))) 0))
    (return c))
  (let
    [n (buf.bytes-length source)]
    [limit (- (inner-limit (& c.records.limits)) 1)]
    (when (> n limit) (set! n limit))
    (when
      (> n c.records.limits.max-plaintext-fragment)
      (set! n c.records.limits.max-plaintext-fragment))
    (when (= n 0) (return c))
    (unless
      (unsafe
        (seal!
          (&mut c)
          wire.content-type-application-data
          (buf.bytes-slice-view source 0 n)))
      (return (terminate c (LocalAlert wire.alert-internal-error))))
    (set! c.consumed n)
    c))

;: Queue close_notify after earlier bytes are acknowledged. The read half stays live.
(define (close-write [c : Client]) : Client
  (set! c (prepare-write c))
  (unless
    (and
      (authenticated? (& c))
      (not c.local-closed)
      (= (buf.bytes-length (pending (& c))) 0))
    (return c))
  (let
    [alert
      (wire.encode-alert
        (buf.new)
        wire.alert-level-warning
        wire.alert-close-notify)]
    (unless
      (unsafe
        (seal! (&mut c) wire.content-type-alert (buf.as-bytes (& alert))))
      (return (terminate c (LocalAlert wire.alert-internal-error)))))
  (close-sender c.tx)
  (set! c.tx (NoSender))
  (close-generation c.write-generation)
  (set! c.write-generation (Generation 0))
  (set! c.local-closed true)
  c)

;: When both directions can progress, output carries the input readiness bit.
;: A terminal alert can still have pending transport output.
(defenum Event
  (NeedInput)
  (NeedOutput i64 bool)
  (ApplicationAvailable i64)
  (UpdateResponseDue)
  (PeerClosed)
  (Failed End))

;: True after queuing the local close_notify.
(define (local-closed? [c : (& Client)]) : bool
  c.local-closed)

;: Report the next operation the transport or application can perform.
(define (poll [c : (& Client)]) : Event
  (let
    [n (buf.bytes-length (pending c))]
    (cond
      [(> (buf.len (& c.app)) 0) (ApplicationAvailable (buf.len (& c.app)))]
      [(> n 0) (NeedOutput n (and (authenticated? c) (not c.peer-closed)))]
      [(match c.phase
          [(Terminated) true]
          [_ false])
        (match c.end
          [(LocalAlert code) (Failed (LocalAlert code))]
          [(PeerAlert code) (Failed (PeerAlert code))]
          [(Truncated) (Failed (Truncated))]
          [(Canceled) (Failed (Canceled))]
          [(TimedOut) (Failed (TimedOut))]
          [_ (Failed (IoFailure))])]
      [(and c.response-due (not c.local-closed)) (UpdateResponseDue)]
      [c.peer-closed (PeerClosed)]
      [else (NeedInput)])))

;: Would-block and system-call interruption preserve every byte cursor.
(defenum TransportStatus
  (WouldBlock)
  (Interrupted)
  (EndOfStream)
  (Timeout)
  (Cancel)
  (TransportError))

;: Deliver an out-of-band transport event to the session.
(define (transport-status [c : Client] [status : TransportStatus]) : Client
  (match status
    [(or (WouldBlock) (Interrupted)) c]
    [(EndOfStream) (eof c)]
    [(Timeout) (terminate c (TimedOut))]
    [(Cancel) (terminate c (Canceled))]
    [(TransportError) (terminate c (IoFailure))]))