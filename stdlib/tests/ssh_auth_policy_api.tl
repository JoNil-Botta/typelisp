;# Black-box checks of the public, semantic SSH userauth action boundary.
(import stdlib.ssh_auth_policy as auth)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)

(define (token [slot : u64]) : auth.IdentityToken
  (auth.IdentityToken 1 1 slot))

(define (one [algorithm : auth.Algorithm]) : auth.AlgorithmOrder
  (auth.AlgorithmOrder (array algorithm (auth.Ed25519) (auth.Ed25519)) 1))

(define (caps-rsa) : auth.AlgorithmOrder
  (auth.AlgorithmOrder
    (array (auth.RsaSha256) (auth.RsaSha512) (auth.Ed25519))
    2))

;; Canonical wire-shaped fixtures with synthetic public bytes. No credential
;; or codec is used by this test to produce the semantic identity facts.
(define (ed-blob [marker : u8]) : buf.ByteBuf
  (let
    [out (buf.from-array (__tl_make-array u8 51))]
    [name : String "ssh-ed25519"]
    [name-bytes : (& name bytes) (buf.str-as-bytes (& name))]
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 3 11)
    (for [i (iterator.range 0 11)]
      (buf.bytes-set!
        (buf.as-mut-bytes (&mut out))
        (+ 4 i)
        (buf.bytes-ref name-bytes i)))
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 18 32)
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 50 marker)
    out))

(define (rsa-blob-width [marker : u8] [width : i64]) : buf.ByteBuf
  (let
    [size (+ 20 width)]
    [out (buf.from-array (__tl_make-array u8 size))]
    [name : String "ssh-rsa"]
    [name-bytes : (& name bytes) (buf.str-as-bytes (& name))]
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 3 7)
    (for [i (iterator.range 0 7)]
      (buf.bytes-set!
        (buf.as-mut-bytes (&mut out))
        (+ 4 i)
        (buf.bytes-ref name-bytes i)))
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 14 1)
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 15 3)
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 18 (cast (/ width 256) : u8))
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 19 (cast (% width 256) : u8))
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) 20 127)
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) (- size 1) marker)
    out))

(define (rsa-blob [marker : u8]) : buf.ByteBuf
  (rsa-blob-width marker 128))

(define (ed [slot : u64] [marker : u8]) : auth.Identity
  (auth.Identity
    (token slot)
    (auth.Ed25519Key)
    (ed-blob marker)
    (one (auth.Ed25519))))

(define (rsa [slot : u64] [marker : u8] [supported : auth.AlgorithmOrder]) : auth.Identity
  (auth.Identity (token slot) (auth.RsaKey 128) (rsa-blob marker) supported))

(define (config) : auth.Config
  (auth.Config "jäne" (auth.default-order) (auth.default-limits) 1000 false))

(define (new [cfg : auth.Config] [caps : auth.ServerAlgorithms] [wide : bool]) : auth.State
  (match (auth.configure cfg (auth.Extensions 4 caps) wide 0)
    [(ConfiguredAuth s) s]
    [(ConfigError _)
      (test.assert-true false "valid userauth configuration")
      (new (config) (auth.Unadvertised) false)]))

(define (action-name [action : auth.Action]) : String
  (match action
    [(Waiting) "waiting"]
    [(RequestUserauthService) "service"]
    [(EnumerateIdentities) "identities"]
    [(Probe _) "probe"]
    [(Sign _) "sign"]
    [(SendSignedRequest _) "send"]
    [(DeliverBanner _ _) "banner"]
    [(Authenticated _) "authenticated"]
    [(Stopped) "stopped"]
    [(Failed e)
      (match e
        [(InvalidConfiguration) "config-error"]
        [(ServiceError) "service-error"]
        [(InvalidIdentity) "identity-error"]
        [(NoIdentity) "no-identity"]
        [(NoCompatibleAlgorithm) "no-compatible"]
        [(NoSupportedMethod) "no-method"]
        [(AllCandidatesRefused) "all-refused"]
        [(AdditionalAuthenticationRequired) "additional-auth"]
        [(PeerDisconnect) "disconnect"]
        [(Timeout) "timeout"]
        [(Canceled) "canceled"]
        [(ResourceExhausted) "resource"]
        [(ProtocolViolation) "protocol"]
        [(ProviderFailed failure)
          (match failure
            [(Unsupported) "unsupported"]
            [(Refused) "refused"]
            [(Unavailable) "unavailable"]
            [(Locked) "locked"]
            [(Stale) "stale"]
            [(InvalidState) "invalid-state"]
            [(ProviderResource) "provider-resource"]
            [(ProviderDeadline) "provider-deadline"]
            [(InternalCorrupt) "provider-corrupt"]
            [(ProviderCanceled) "provider-canceled"])])]))

(define (expect [action : auth.Action] [want : String]) : unit
  (test.assert-owned-string-eq (action-name action) want "userauth action"))

(define (request [action : auth.Action]) : auth.Request
  (match action
    [(or (Probe req) (Sign req) (SendSignedRequest req)) req]
    [_
      (test.assert-true false "expected an attempt action")
      (auth.Request 0 "" (token 0) (auth.Ed25519Key) (auth.Ed25519) (buf.new))]))

(define (begin! [s : (&mut auth.State)]) : unit
  (expect (auth.command! s (auth.Start) 1) "service")
  (expect (auth.peer! s (auth.ServiceAccepted "ssh-userauth") 2) "identities"))

(define (accept-ed! [s : (&mut auth.State)]) : auth.Action
  (let
    [blob (ed-blob 9)]
    (auth.peer! s (auth.PublicKeyOk (auth.Ed25519) (buf.as-bytes (& blob))) 4)))

;; Entries in this matrix are driven only through public transitions.
(define (state-at [phase : i64]) : auth.State
  (let
    [s (new (config) (auth.Unadvertised) true)]
    [keys (array (ed 11 9) (rsa 12 3 (caps-rsa)))]
    (when
      (>= phase 1)
      (expect (auth.command! (&mut s) (auth.Start) 1) "service"))
    (when
      (>= phase 2)
      (expect
        (auth.peer! (&mut s) (auth.ServiceAccepted "ssh-userauth") 2)
        "identities"))
    (when
      (>= phase 3)
      (expect
        (auth.command!
          (&mut s)
          (auth.Identities (auth.identity-snapshot (& keys)))
          3)
        "probe"))
    (when (>= phase 4) (expect (accept-ed! (&mut s)) "sign"))
    (when
      (>= phase 5)
      (expect
        (auth.command!
          (&mut s)
          (auth.ProviderCompleted 1 (auth.SignatureReady))
          5)
        "send"))
    (when
      (>= phase 6)
      (expect (auth.command! (&mut s) (auth.SignedRequestSent 1) 6) "waiting"))
    (when
      (>= phase 7)
      (expect
        (auth.peer!
          (&mut s)
          (auth.Extension
            (auth.BeforeSuccess)
            (auth.Extensions 5 (auth.Unadvertised)))
          7)
        "waiting"))
    (when
      (>= phase 8)
      (expect (auth.peer! (&mut s) (auth.Success) 8) "authenticated"))
    s))

(define (peer-case! [s : (&mut auth.State)] [event : i64]) : auth.Action
  (let
    [blob (ed-blob 9)]
    [methods (auth.Methods 1 true)]
    [snapshot (auth.Extensions 5 (auth.Unadvertised))]
    (match event
      [0 (auth.peer! s (auth.ServiceAccepted "ssh-userauth") 9)]
      [1 (auth.peer! s (auth.ServiceRejected) 9)]
      [2
        (auth.peer!
          s
          (auth.PublicKeyOk (auth.Ed25519) (buf.as-bytes (& blob)))
          9)]
      [3 (auth.peer! s (auth.Failure methods false) 9)]
      [4 (auth.peer! s (auth.Failure methods true) 9)]
      [5 (auth.peer! s (auth.Success) 9)]
      [6 (auth.peer! s (auth.Extension (auth.BeforeSuccess) snapshot) 9)]
      [7 (auth.peer! s (auth.Extension (auth.InAuth) snapshot) 9)]
      [8 (auth.peer! s (auth.Banner "notice\n" "en") 9)]
      [9 (auth.peer! s (auth.TransportControl) 9)]
      [10 (auth.peer! s (auth.Disconnect) 9)]
      [11 (auth.peer! s (auth.TimedOut) 9)]
      [_ (auth.peer! s (auth.InvalidMessage) 9)])))

(define (command-case! [s : (&mut auth.State)] [command : i64]) : auth.Action
  (let
    [keys (array (ed 11 9))]
    (match command
      [0 (auth.command! s (auth.Start) 9)]
      [1
        (auth.command! s (auth.Identities (auth.identity-snapshot (& keys))) 9)]
      [2 (auth.command! s (auth.EnumerationFailed (auth.Unavailable)) 9)]
      [3 (auth.command! s (auth.ProviderCompleted 1 (auth.SignatureReady)) 9)]
      [4
        (auth.command!
          s
          (auth.ProviderCompleted 1 (auth.SigningFailed (auth.Unsupported)))
          9)]
      [5 (auth.command! s (auth.SignedRequestSent 1) 9)]
      [6 (auth.command! s (auth.Tick) 9)]
      [_ (auth.command! s (auth.Cancel) 9)])))

(define (transition-table) : unit
  (let
    ;; Columns advance from configured through authenticated in state-at order.
    [peer-table
      (array
        (array
          "service-error"
          "identities"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "protocol"
          "service-error")
        (array
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "protocol"
          "service-error")
        (array
          "protocol"
          "protocol"
          "protocol"
          "sign"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol")
        (array
          "protocol"
          "protocol"
          "protocol"
          "probe"
          "protocol"
          "protocol"
          "probe"
          "protocol"
          "protocol")
        (array
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "additional-auth"
          "protocol"
          "protocol")
        (array
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "authenticated"
          "authenticated"
          "protocol")
        (array
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "waiting"
          "protocol"
          "protocol")
        (array
          "protocol"
          "protocol"
          "protocol"
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "protocol"
          "protocol")
        (array
          "protocol"
          "banner"
          "banner"
          "banner"
          "banner"
          "banner"
          "banner"
          "protocol"
          "stopped")
        (array
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "protocol"
          "stopped")
        (array
          "disconnect"
          "disconnect"
          "disconnect"
          "disconnect"
          "disconnect"
          "disconnect"
          "disconnect"
          "disconnect"
          "stopped")
        (array
          "timeout"
          "timeout"
          "timeout"
          "timeout"
          "timeout"
          "timeout"
          "timeout"
          "timeout"
          "stopped")
        (array
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"))]
    [command-table
      (array
        (array
          "service"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "service-error"
          "stopped")
        (array
          "protocol"
          "protocol"
          "probe"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "stopped")
        (array
          "protocol"
          "protocol"
          "unavailable"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "stopped")
        (array
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "send"
          "protocol"
          "protocol"
          "protocol"
          "stopped")
        (array
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "probe"
          "protocol"
          "protocol"
          "protocol"
          "stopped")
        (array
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "protocol"
          "waiting"
          "protocol"
          "protocol"
          "stopped")
        (array
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "waiting"
          "stopped")
        (array
          "canceled"
          "canceled"
          "canceled"
          "canceled"
          "canceled"
          "canceled"
          "canceled"
          "canceled"
          "stopped"))]
    (for [phase (iterator.range 0 9)]
      (let
        [s (state-at phase)]
        (test.assert-bool-eq
          (auth.awaiting-probe? (& s))
          (= phase 3)
          "wire PK_OK context"))
      (for [event (iterator.range 0 (length peer-table))]
        (let
          [s (state-at phase)]
          [label
            (str_cat.str-cat
              "peer event "
              (string.int->string event)
              " phase "
              (string.int->string phase))]
          (test.assert-string-eq
            (& (action-name (peer-case! (&mut s) event)))
            (& (array-ref (array-ref peer-table event) phase))
            label)))
      (for [command (iterator.range 0 (length command-table))]
        (let
          [s (state-at phase)]
          [label
            (str_cat.str-cat
              "command "
              (string.int->string command)
              " phase "
              (string.int->string phase))]
          (test.assert-string-eq
            (& (action-name (command-case! (&mut s) command)))
            (& (array-ref (array-ref command-table command) phase))
            label))))))

(define (initial-extension-after-service-request) : unit
  (match (auth.configure
    (config)
    (auth.Extensions 0 (auth.Unadvertised))
    true
    0)
    [(ConfigError _)
      (test.assert-true false "configure before initial EXT_INFO")]
    [(ConfiguredAuth s)
      (expect (auth.command! (&mut s) (auth.Start) 1) "service")
      (expect
        (auth.peer!
          (&mut s)
          (auth.Extension
            (auth.AfterInitialNewKeys)
            (auth.Extensions 1 (auth.Advertised false false true)))
          2)
        "waiting")
      (expect
        (auth.peer! (&mut s) (auth.ServiceAccepted "ssh-userauth") 3)
        "identities")
      (let
        [keys (array (rsa 12 3 (caps-rsa)))]
        (match (auth.command!
          (&mut s)
          (auth.Identities (auth.identity-snapshot (& keys)))
          4)
          [(Probe req)
            (test.assert-owned-string-eq
              (auth.algorithm-name req.algorithm)
              "rsa-sha2-256"
              "first EXT_INFO filters probe")]
          [_ (test.assert-true false "expected an RSA probe")]))
      (expect
        (auth.peer!
          (&mut s)
          (auth.Extension (auth.InAuth) (auth.Extensions 2 (auth.Unadvertised)))
          5)
        "waiting")]))

(define (requests-and-extensions) : unit
  (let
    [s (state-at 3)]
    [blob (ed-blob 9)]
    (expect
      (auth.peer!
        (&mut s)
        (auth.Extension
          (auth.InAuth)
          (auth.Extensions 7 (auth.Advertised false true false)))
        4)
      "waiting")
    (expect (auth.peer! (&mut s) (auth.TransportControl) 4) "waiting")
    (let
      [sign
        (request
          (auth.peer!
            (&mut s)
            (auth.PublicKeyOk (auth.Ed25519) (buf.as-bytes (& blob)))
            5))]
      (test.assert-owned-string-eq sign.user "jäne" "username byte spelling")
      (test.assert-true (= sign.token.slot 11) "frozen token")
      (test.assert-i64-eq sign.attempt 1 "frozen attempt")
      (test.assert-true
        (auth.same-bytes? (buf.as-bytes (& sign.blob)) (buf.as-bytes (& blob)))
        "frozen bytes"))
    (expect
      (auth.command!
        (&mut s)
        (auth.ProviderCompleted 1 (auth.SignatureReady))
        6)
      "send")
    (expect (auth.command! (&mut s) (auth.SignedRequestSent 1) 7) "waiting")
    (let
      [probe
        (request
          (auth.peer! (&mut s) (auth.Failure (auth.Methods 1 true) false) 8))]
      (test.assert-true
        (= probe.token.slot 12)
        "replacement applies only to next candidate")
      (test.assert-owned-string-eq
        (auth.algorithm-name probe.algorithm)
        "rsa-sha2-512"
        "replacement membership")
      (test.assert-i64-eq
        probe.attempt
        2
        "attempts retained across replacement")))
  (let
    [s (state-at 7)]
    (match (auth.peer! (&mut s) (auth.Success) 9)
      [(Authenticated proof)
        (test.assert-true
          (= proof.extensions.generation 5)
          "final replacement generation")
        (test.assert-i64-eq proof.attempt 1 "proof corresponds to sent request")]
      [_ (test.assert-true false "expected proof")]))
  (let
    [s (state-at 3)]
    [blob (ed-blob 10)]
    (expect
      (auth.peer!
        (&mut s)
        (auth.PublicKeyOk (auth.Ed25519) (buf.as-bytes (& blob)))
        4)
      "protocol")
    (expect (auth.peer! (&mut s) (auth.Success) 5) "protocol")
    (expect (auth.command! (&mut s) (auth.SignedRequestSent 1) 5) "stopped"))
  (let
    [s (state-at 3)]
    [blob (ed-blob 9)]
    (expect
      (auth.peer!
        (&mut s)
        (auth.PublicKeyOk (auth.RsaSha256) (buf.as-bytes (& blob)))
        4)
      "protocol"))
  (let
    [s (state-at 4)]
    (expect
      (auth.command!
        (&mut s)
        (auth.ProviderCompleted 2 (auth.SignatureReady))
        5)
      "protocol"))
  (let
    [s (state-at 5)]
    (expect (auth.command! (&mut s) (auth.SignedRequestSent 2) 7) "protocol"))
  (let
    [s (state-at 3)]
    (expect
      (auth.peer!
        (&mut s)
        (auth.Extension (auth.InAuth) (auth.Extensions 4 (auth.Unadvertised)))
        4)
      "protocol"))
  (let
    [s (new (config) (auth.Unadvertised) false)]
    [keys (array (ed 11 9))]
    (begin! (&mut s))
    (expect
      (auth.command!
        (&mut s)
        (auth.Identities (auth.identity-snapshot (& keys)))
        3)
      "probe")
    (expect
      (auth.peer!
        (&mut s)
        (auth.Extension (auth.InAuth) (auth.Extensions 5 (auth.Unadvertised)))
        4)
      "protocol"))
  (for [phase (iterator.range 3 7)]
    (let
      [s (state-at phase)]
      (expect
        (auth.peer!
          (&mut s)
          (auth.Extension (auth.InAuth) (auth.Extensions 5 (auth.Unadvertised)))
          9)
        "waiting")
      (expect
        (auth.peer!
          (&mut s)
          (auth.Extension (auth.InAuth) (auth.Extensions 6 (auth.Unadvertised)))
          9)
        "protocol"))))

(define (provider-outcomes) : unit
  (let
    [classes
      (array
        (auth.Unsupported)
        (auth.Refused)
        (auth.Unavailable)
        (auth.Locked)
        (auth.Stale)
        (auth.InvalidState)
        (auth.ProviderResource)
        (auth.ProviderDeadline)
        (auth.InternalCorrupt)
        (auth.ProviderCanceled))]
    [names
      (array
        "unsupported"
        "refused"
        "unavailable"
        "locked"
        "stale"
        "invalid-state"
        "provider-resource"
        "provider-deadline"
        "provider-corrupt"
        "provider-canceled")]
    (for [i (iterator.range 0 (length classes))]
      (for [phase (iterator.range 0 9)]
        (let
          [s (state-at phase)]
          [reason (array-ref classes i)]
          (test.assert-owned-string-eq
            (action-name
              (auth.command! (&mut s) (auth.EnumerationFailed reason) 9))
            (cond
              [(= phase 2) (string.copy (& (array-ref names i)))]
              [(= phase 8) "stopped"]
              [else "protocol"])
            "enumeration failure")))
      (for [phase (iterator.range 0 9)]
        (let
          [s (state-at phase)]
          [reason (array-ref classes i)]
          (test.assert-owned-string-eq
            (action-name
              (auth.command!
                (&mut s)
                (auth.ProviderCompleted 1 (auth.SigningFailed reason))
                9))
            (cond
              [(= phase 8) "stopped"]
              [(and (= phase 4) (= i 0)) "probe"]
              [(= phase 4) (string.copy (& (array-ref names i)))]
              [else "protocol"])
            "provider outcome")))))
  (let
    [cfg (config)]
    (set! cfg.retry-refusal true)
    (let
      [s (new cfg (auth.Unadvertised) false)]
      [keys (array (ed 11 9) (ed 12 11))]
      (begin! (&mut s))
      (expect
        (auth.command!
          (&mut s)
          (auth.Identities (auth.identity-snapshot (& keys)))
          3)
        "probe")
      (expect (accept-ed! (&mut s)) "sign")
      (expect
        (auth.command!
          (&mut s)
          (auth.ProviderCompleted 1 (auth.SigningFailed (auth.Refused)))
          5)
        "probe"))))

(define (duplicate-rsa-blobs) : unit
  (let
    [keys (__tl_make-array auth.Identity 256)]
    (for [i (iterator.range 0 256)]
      (set!
        (array-ref keys i)
        (auth.Identity
          (token (cast i : u64))
          (auth.RsaKey 256)
          (rsa-blob-width 5 256)
          (one (auth.RsaSha512)))))
    (for [kind (iterator.range 0 3)]
      (when
        (= kind 1)
        (set! (array-ref keys 0).algorithms (one (auth.RsaSha256))))
      (when (= kind 2) (set! (array-ref keys 255).token (token 1)))
      (let
        [cfg (config)]
        (set! cfg.limits.identities 256)
        (set! cfg.limits.candidates 256)
        (set! cfg.limits.total-blob-bytes (* 256 276))
        (let
          [s (new cfg (auth.Unadvertised) false)]
          [_ (begin! (&mut s))]
          [action
            (auth.command!
              (&mut s)
              (auth.Identities (auth.identity-snapshot (slice-view keys 0 256)))
              3)]
          (if (= kind 2)
            (expect action "identity-error")
            (match action
              [(Probe req)
                (test.assert-true (= req.token.slot 0) "first RSA token")
                (test.assert-owned-string-eq
                  (auth.algorithm-name req.algorithm)
                  (if (= kind 0)
                    "rsa-sha2-512"
                    "rsa-sha2-256")
                  "first RSA tuple")]
              [_
                (test.assert-true false "duplicate RSA blobs fit default work")]))
          (when
            (= kind 1)
            (match (auth.peer!
              (&mut s)
              (auth.Failure (auth.Methods 1 true) false)
              4)
              [(Probe req)
                (test.assert-true (= req.token.slot 1) "first RSA/512 token")
                (test.assert-owned-string-eq
                  (auth.algorithm-name req.algorithm)
                  "rsa-sha2-512"
                  "second RSA tuple")]
              [_
                (test.assert-true false "second algorithm on the same RSA blob")]))
          (when
            (< kind 2)
            (expect
              (auth.peer! (&mut s) (auth.Failure (auth.Methods 1 true) false) 5)
              "all-refused")))))))

(define (limits-and-invalid-inputs) : unit
  (let
    [s (state-at 1)]
    (expect (auth.peer! (&mut s) (auth.ServiceAccepted "") 2) "service-error"))
  (let
    [s (state-at 1)]
    (expect
      (auth.peer! (&mut s) (auth.ServiceAccepted "ssh-connection") 2)
      "service-error"))
  (let
    [s (state-at 2)]
    [keys (array (ed 11 9))]
    (expect
      (auth.command!
        (&mut s)
        (auth.Identities (auth.identity-snapshot (slice-view (& keys) 0 0)))
        3)
      "no-identity"))
  (for [kind (iterator.range 0 5)]
    (let
      [s (state-at 2)]
      [key (ed 11 9)]
      (match kind
        [0 (set! key.algorithms (one (auth.RsaSha256)))]
        [1 (set! key.format (auth.RsaKey 0))]
        [2 (set! key.token.generation 0)]
        [3 (set! key.blob.len 1000000)]
        [_
          (set!
            key.algorithms
            (auth.AlgorithmOrder
              (array (auth.Ed25519) (auth.Ed25519) (auth.Ed25519))
              2))])
      (let
        [keys (array (ed 12 5) key)]
        (expect
          (auth.command!
            (&mut s)
            (auth.Identities (auth.identity-snapshot (& keys)))
            3)
          "identity-error"))))
  (let
    [s (state-at 2)]
    [keys (array (ed 11 9) (ed 11 3))]
    (expect
      (auth.command!
        (&mut s)
        (auth.Identities (auth.identity-snapshot (& keys)))
        3)
      "identity-error"))
  (for [phase (iterator.range 3 7)]
    (when
      (or (= phase 3) (= phase 6))
      (let
        [s (state-at phase)]
        (expect
          (auth.peer! (&mut s) (auth.Failure (auth.Methods 3 false) false) 9)
          "no-method"))))
  (let
    [s (state-at 3)]
    (expect
      (auth.peer! (&mut s) (auth.Failure (auth.Methods 129 true) false) 4)
      "resource"))
  (let
    [s (state-at 3)]
    (expect
      (auth.peer! (&mut s) (auth.Failure (auth.Methods 0 true) false) 4)
      "protocol"))
  (let
    [s (state-at 4)]
    (expect (auth.command! (&mut s) (auth.Cancel) 5) "canceled")
    (expect
      (auth.command!
        (&mut s)
        (auth.ProviderCompleted 1 (auth.SignatureReady))
        6)
      "stopped")
    (expect (auth.peer! (&mut s) (auth.Success) 7) "protocol"))
  (let
    [s (state-at 6)]
    (expect (auth.peer! (&mut s) (auth.TransportControl) 999) "waiting")
    (expect (auth.peer! (&mut s) (auth.Success) 1000) "timeout"))
  (let
    [s (state-at 6)]
    (expect (auth.command! (&mut s) (auth.Tick) 5) "protocol"))
  (for [kind (iterator.range 0 8)]
    (let
      [cfg (config)]
      (match kind
        [0
          (set! cfg.limits.identities 1)
          (set! cfg.limits.candidates 2)
          (set! cfg.limits.attempts 2)
          (set! cfg.limits.provider-actions 3)]
        [1 (set! cfg.limits.total-blob-bytes 101)]
        [2 (set! cfg.limits.blob-bytes 50)]
        [3
          (set! cfg.limits.candidates 1)
          (set! cfg.limits.attempts 1)
          (set! cfg.limits.provider-actions 2)]
        [4
          (set! cfg.limits.attempts 1)
          (set! cfg.limits.provider-actions 2)]
        [5 (set! cfg.limits.provider-actions 1)]
        [6 (set! cfg.limits.work 8)]
        [_ (set! cfg.limits.replacements 0)])
      (let
        [s (new cfg (auth.Unadvertised) true)]
        [keys (array (ed 11 9) (ed 12 11))]
        (begin! (&mut s))
        (let
          [action
            (auth.command!
              (&mut s)
              (auth.Identities (auth.identity-snapshot (& keys)))
              3)]
          (cond
            [(= kind 4)
              (expect action "probe")
              (expect
                (auth.peer!
                  (&mut s)
                  (auth.Failure (auth.Methods 1 true) false)
                  4)
                "resource")]
            [(= kind 7)
              (expect action "probe")
              (expect
                (auth.peer!
                  (&mut s)
                  (auth.Extension
                    (auth.InAuth)
                    (auth.Extensions 5 (auth.Unadvertised)))
                  4)
                "resource")]
            [else (expect action "resource")])))))
  (for [kind (iterator.range 0 4)]
    (let
      [cfg (config)]
      (match kind
        [0 (set! cfg.user "")]
        [1 (set! cfg.order.count 4)]
        [2 (set! cfg.deadline 0)]
        [_ (set! cfg.limits.attempts -1)])
      (test.assert-true
        (match (auth.configure
          cfg
          (auth.Extensions 0 (auth.Unadvertised))
          false
          0)
          [(ConfigError (InvalidConfiguration)) true]
          [_ false])
        "invalid configuration cannot emit actions"))))

(define (invalid-utf8) : unit
  (let
    [bad (buf.push (buf.new) 255)]
    [cfg (config)]
    [s (state-at 2)]
    (set! cfg.user (buf.bytes-to-string (buf.as-bytes (& bad))))
    (test.assert-true
      (match (auth.configure
        cfg
        (auth.Extensions 0 (auth.Unadvertised))
        false
        0)
        [(ConfigError (InvalidConfiguration)) true]
        [_ false])
      "invalid UTF-8 username")
    (let
      [banner (buf.bytes-to-string (buf.as-bytes (& bad)))]
      (expect (auth.peer! (&mut s) (auth.Banner (& banner) "") 3) "protocol"))))

(define (banners) : unit
  (let
    [cfg (config)]
    (set! cfg.limits.banners 2)
    (set! cfg.limits.banner-bytes 12)
    (set! cfg.limits.banner-lines 3)
    (let
      [s (new cfg (auth.Unadvertised) false)]
      (begin! (&mut s))
      (match (auth.peer! (&mut s) (auth.Banner "a\r\nb" "en") 3)
        [(DeliverBanner message lang)
          (test.assert-owned-string-eq message "a\r\nb" "banner bytes")
          (test.assert-owned-string-eq lang "en" "banner language")]
        [_ (test.assert-true false "expected banner")])
      (expect (auth.peer! (&mut s) (auth.Banner "last" "") 4) "banner")
      (expect (auth.peer! (&mut s) (auth.Banner "" "") 5) "resource")))
  (let
    [cfg (config)]
    (set! cfg.limits.banner-lines 1)
    (let
      [s (new cfg (auth.Unadvertised) false)]
      (begin! (&mut s))
      (expect (auth.peer! (&mut s) (auth.Banner "a\rb" "") 3) "resource"))))

(define (main) : i32
  (transition-table)
  (initial-extension-after-service-request)
  (requests-and-extensions)
  (provider-outcomes)
  (duplicate-rsa-blobs)
  (limits-and-invalid-inputs)
  (banners)
  (invalid-utf8)
  42)