;# Public conformance fixture for the bounded SSH credential provider.
(import stdlib.atomic)
(import stdlib.byte_buf as buf)
(import stdlib.tests.ssh_credentials_backend_fixture as adapter)
(import stdlib.io)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_wire_core as wire)
(import stdlib.string)
(import (credentials.backend
  stdlib.ssh_credentials
  (adapter.MockContext r)
  adapter.mock-enumerate!
  adapter.mock-sign!
  adapter.mock-close!
  stdlib.ssh_credentials.mock_backend) as mock)
(import (credentials.backend
  stdlib.tests.ssh_credentials_backend_fixture
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  ssh_credentials_api.registered) as registered)

(define (expect [ok : bool] [message : String]) : unit
  (unless ok (io.panic message)))

(define (done? [status : credentials.Status]) : bool
  (match status
    [(Done) true]
    [_ false]))

(define (ed-key) : buf.ByteBuf
  (let
    [bytes (buf.from-string "12345678901234567890123456789012")]
    (match (key.encode-ed25519
      (buf.as-bytes (& bytes))
      (& (wire.default-limits)))
      [(Bytes data) data]
      [_ (io.panic "invalid Ed25519 fixture")])))

(define (rsa-key) : buf.ByteBuf
  (let
    [exponent (buf.push (buf.with-capacity 1) (cast 3 : u8))]
    [modulus
      (buf.push (buf.push (buf.with-capacity 2) (cast 128 : u8)) (cast 1 : u8))]
    (match (key.encode-rsa
      (buf.as-bytes (& exponent))
      (buf.as-bytes (& modulus))
      (& (wire.default-limits)))
      [(Bytes data) data]
      [_ (io.panic "invalid RSA fixture")])))

(define (preimage) : buf.ByteBuf
  (let
    [id : String "id"]
    [prefix : String "exact prefix"]
    (wire.push-string
      (wire.push-string (buf.new) (buf.str-as-bytes (& id)))
      (buf.str-as-bytes (& prefix)))))

(define (ed-signature [width : i64]) : buf.ByteBuf
  (let
    [data (buf.with-capacity width)]
    [index : i64 0]
    (while (< index width)
      (set! data (buf.push data (cast (+ index 1) : u8)))
      (set! index (+ index 1)))
    data))

(define (add-ed! [script : (&mut credentials.MockScript)] [source : i64]) : unit
  (expect
    (done?
      (credentials.mock-add-identity!
        script
        (credentials.MockIdentity source (ed-key) (One Ed25519))))
    "add Ed25519"))

(define (add-rsa! [script : (&mut credentials.MockScript)] [source : i64]) : unit
  (expect
    (done?
      (credentials.mock-add-identity!
        script
        (credentials.MockIdentity source (rsa-key) (Two RsaSha512 RsaSha256))))
    "add RSA"))

(define (step!
  [script : (&mut credentials.MockScript)]
  [source : i64]
  [algorithm : credentials.SignatureAlgorithm]
  [timing : credentials.MockTiming]
  [work : i64]
  [reply : credentials.MockReply]) : unit
  (expect
    (done?
      (credentials.mock-add-step!
        script
        (credentials.MockStep source algorithm (preimage) work timing reply)))
    "add mock step"))

(define (first-token [provider : (& p (mock.Provider r))]) : credentials.IdentityToken
  (let
    [view : (& p (Slice credentials.Identity)) (mock.identity-view provider)]
    (credentials.identity-token (& (array-ref view 0)))))

(define (opened
  [script : credentials.MockScript]
  [observer : (& r credentials.MockObserver)]
  [lim : credentials.Limits]) : (mock.Provider r)
  (match (mock.open (credentials.mock-context script observer) lim)
    [(Opened provider) provider]
    [_ (io.panic "mock open failed")]))

(define (signature-is-ed? [signature : (& credentials.Signature)]) : bool
  (match (credentials.signature-algorithm signature)
    [(Ed25519)
      (=
        (buf.bytes-ref (credentials.signature-bytes signature) 63)
        (cast 64 : u8))]
    [_ false]))

(define (test-success) : unit
  (let
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 4096)]
    [script (credentials.mock-script Done (Failed Unavailable))]
    [input (preimage)]
    (add-ed! (&mut script) 5)
    (add-ed! (&mut script) 7)
    (add-rsa! (&mut script) 11)
    (step! (&mut script) 7 Ed25519 Immediate 1 (Reject Refused))
    (step!
      (&mut script)
      7
      Ed25519
      Immediate
      1
      (Reply Ed25519 (ed-signature 64)))
    (step!
      (&mut script)
      11
      RsaSha512
      Immediate
      1
      (Reply RsaSha512 (buf.from-string "12")))
    (step!
      (&mut script)
      11
      RsaSha256
      Immediate
      1
      (Reply RsaSha256 (buf.from-string "34")))
    (with
      ([provider
          (opened script (& observer) (credentials.default-limits))
          mock.release-provider])
      (expect (= 0 (length (mock.identity-view (& provider)))) "created view")
      (expect
        (done? (mock.enumerate! (&mut provider) (&mut control)))
        "enumerate")
      (match (mock.enumerate! (&mut provider) (&mut control))
        [(Failed (InvalidState)) unit]
        [_ (io.panic "enumerated twice")])
      (let
        [tokens (read-snapshot (& provider))]
        [duplicate (tuple-ref tokens 0)]
        [rsa (tuple-ref tokens 1)]
        (match (mock.sign!
          (&mut provider)
          duplicate
          RsaSha512
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (Unsupported)) unit]
          [_ (io.panic "key/algorithm mismatch")])
        (match (mock.sign!
          (&mut provider)
          duplicate
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (Refused)) unit]
          [_ (io.panic "refusal")])
        (match (mock.sign!
          (&mut provider)
          duplicate
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(Signed signature)
            (expect (signature-is-ed? (& signature)) "Ed25519 result")
            (credentials.wipe-signature signature)]
          [_ (io.panic "Ed25519 result missing")])
        (sign-rsa!
          (&mut provider)
          rsa
          RsaSha512
          (buf.as-bytes (& input))
          (&mut control))
        (sign-rsa!
          (&mut provider)
          rsa
          RsaSha256
          (buf.as-bytes (& input))
          (&mut control))
        (match (mock.close! (&mut provider))
          [(Failed (Unavailable)) unit]
          [_ (io.panic "explicit close result")])
        (match (mock.close! (&mut provider))
          [(Failed (Stale)) unit]
          [_ (io.panic "closed twice")])
        (expect (= 0 (length (mock.identity-view (& provider)))) "closed view")
        (match (mock.sign!
          (&mut provider)
          duplicate
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (Stale)) unit]
          [_ (io.panic "closed sign")]))
      unit)
    (let
      [counts (credentials.mock-counts (& observer))]
      (expect
        (and (= counts.enumerations 1) (= counts.signs 4) (= counts.closes 1))
        "dispatch and close counts"))))

(define (read-snapshot [provider : (& p (mock.Provider r))]) : (Tuple
    credentials.IdentityToken
    credentials.IdentityToken)
  (let
    [view : (& p (Slice credentials.Identity)) (mock.identity-view provider)]
    (expect (= (length view) 3) "snapshot count")
    (let
      [first : (& p credentials.Identity) (& (array-ref view 0))]
      [second : (& p credentials.Identity) (& (array-ref view 1))]
      [rsa : (& p credentials.Identity) (& (array-ref view 2))]
      (expect
        (and
          (= (credentials.identity-position first) 0)
          (= (credentials.identity-position second) 1))
        "duplicate provenance")
      (expect
        (= (buf.bytes-length (credentials.identity-public-blob second)) 51)
        "canonical public blob")
      (match (credentials.identity-algorithms rsa)
        [(Two (RsaSha512) (RsaSha256)) unit]
        [_ (io.panic "RSA algorithm order")])
      (tuple
        (credentials.identity-token second)
        (credentials.identity-token rsa)))))

(define (sign-rsa!
  [provider : (&mut (mock.Provider r))]
  [token : credentials.IdentityToken]
  [algorithm : credentials.SignatureAlgorithm]
  [input : (& bytes)]
  [control : (&mut (credentials.CallControl cancel-life))]) : unit
  (match (mock.sign! provider token algorithm input control)
    [(Signed signature)
      (let
        [blob (credentials.signature-wire (& signature))]
        [format (credentials.algorithm-name algorithm)]
        (match (key.signature-blob
          blob
          (& (wire.SshSpan 0 (buf.bytes-length blob)))
          (& (wire.default-limits)))
          [(Signature parsed)
            (expect
              (and
                (= parsed.signature.count 2)
                (wire.span-equals? blob (& parsed.algorithm) format))
              "RSA result algorithm and modulus width")]
          [_ (io.panic "invalid RSA signature framing")]))
      (credentials.wipe-signature signature)]
    [_ (io.panic "RSA result missing")]))

(define (test-enumeration
  [lim : credentials.Limits]
  [duplicate : bool]
  [end : credentials.Status]
  [expected : credentials.Failure]) : unit
  (let
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 4096)]
    [script (credentials.mock-script end Done)]
    (add-ed! (&mut script) 5)
    (add-ed!
      (&mut script)
      (if duplicate
        5
        7))
    (with
      ([provider (opened script (& observer) lim) mock.release-provider])
      (match (mock.enumerate! (&mut provider) (&mut control))
        [(Failed why)
          (expect
            (string.eq
              (credentials.failure-label expected)
              (credentials.failure-label why))
            "enumeration failure class")]
        [_ (io.panic "enumeration should fail")])
      (expect
        (= 0 (length (mock.identity-view (& provider))))
        "partial snapshot escaped")
      (match (mock.enumerate! (&mut provider) (&mut control))
        [(Failed (Stale)) unit]
        [_ (io.panic "failed enumeration resurrected")]))
    (let
      [counts (credentials.mock-counts (& observer))]
      (expect
        (and (= counts.enumerations 1) (= counts.closes 1))
        "enumeration close count"))))

(define (test-sign-failure
  [rsa : bool]
  [timing : credentials.MockTiming]
  [reply : credentials.MockReply]
  [work : i64]
  [expected : credentials.Failure]
  [expected-calls : i64]
  [lim : credentials.Limits]
  [use-wrong-bytes : bool]) : unit
  (let
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 4096)]
    [script (credentials.mock-script Done Done)]
    [algorithm : credentials.SignatureAlgorithm
      (if rsa
        RsaSha512
        Ed25519)]
    [input (preimage)]
    (when
      use-wrong-bytes
      (buf.bytes-set! (buf.as-mut-bytes (&mut input)) 5 (cast 120 : u8)))
    (if rsa
      (add-rsa! (&mut script) 1)
      (add-ed! (&mut script) 1))
    (step! (&mut script) 1 algorithm timing work reply)
    (with
      ([provider (opened script (& observer) lim) mock.release-provider])
      (expect
        (done? (mock.enumerate! (&mut provider) (&mut control)))
        "sign setup enumerate")
      (let
        [token (first-token (& provider))]
        (match (mock.sign!
          (&mut provider)
          token
          algorithm
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed why)
            (expect
              (string.eq
                (credentials.failure-label expected)
                (credentials.failure-label why))
              "sign failure class")]
          [_ (io.panic "unexpected signature")])
        (match (& expected)
          [(or (Corrupt) (Canceled))
            (match (mock.sign!
              (&mut provider)
              token
              algorithm
              (buf.as-bytes (& input))
              (&mut control))
              [(SignFailed (Stale)) unit]
              [_ (io.panic "terminal sign failure resurrected")])]
          [_ unit])))
    (let
      [counts (credentials.mock-counts (& observer))]
      (expect
        (and (= counts.signs expected-calls) (= counts.closes 1))
        "sign failure call counts"))))

(define (test-stale-and-cancel) : unit
  (let
    [observer (credentials.mock-observer)]
    [other (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 4096)]
    [script (credentials.mock-script Done Done)]
    [second-script (credentials.mock-script Done Done)]
    (add-ed! (&mut script) 1)
    (add-ed! (&mut second-script) 1)
    (with
      ([provider
          (opened script (& observer) (credentials.default-limits))
          mock.release-provider]
        [second
          (opened second-script (& other) (credentials.default-limits))
          mock.release-provider])
      (expect
        (done? (mock.enumerate! (&mut provider) (&mut control)))
        "first provider")
      (let
        [token (first-token (& provider))]
        [input (preimage)]
        (match (mock.sign!
          (&mut second)
          token
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (InvalidState)) unit]
          [_ (io.panic "sign before enumerate")])
        (expect
          (done? (mock.enumerate! (&mut second) (&mut control)))
          "second provider")
        (match (mock.sign!
          (&mut second)
          token
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (Stale)) unit]
          [_ (io.panic "cross-instance token")])
        (credentials.cancel! (& cancel))
        (match (mock.sign!
          (&mut provider)
          token
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (Canceled)) unit]
          [_ (io.panic "cancel before dispatch")])))
    (let
      [counts (credentials.mock-counts (& observer))]
      [other-counts (credentials.mock-counts (& other))]
      (expect
        (and
          (= counts.signs 0)
          (= counts.closes 1)
          (= other-counts.signs 0)
          (= other-counts.closes 1))
        "stale and canceled counts"))))

(define (test-precall [canceled : bool] [deadline : i64] [work : i64]) : unit
  (let
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) deadline work)]
    [provider
      (opened
        (credentials.mock-script Done Done)
        (& observer)
        (credentials.default-limits))]
    (when canceled (credentials.cancel! (& cancel)))
    (match (mock.enumerate! (&mut provider) (&mut control))
      [(Failed (Canceled)) (expect canceled "unexpected cancellation")]
      [(Failed (Deadline)) (expect (= deadline -1) "unexpected deadline")]
      [(Failed (ResourceLimit)) (expect (= work 0) "unexpected work failure")]
      [_ (io.panic "pre-call failure missing")])
    (let
      [counts (credentials.mock-counts (& observer))]
      (expect
        (and (= counts.enumerations 0) (= counts.closes 1))
        "pre-call dispatch"))
    (mock.release-provider provider)))

(define (registered-token [provider : (& p (registered.Provider r))]) : credentials.IdentityToken
  (let
    [view : (& p (Slice credentials.Identity))
      (registered.identity-view provider)]
    (credentials.identity-token (& (array-ref view 0)))))

(define (test-registered-backend) : unit
  (let
    [closes (atomic.i64-buffer 1)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 4096)]
    [input (buf.push (buf.with-capacity 1) (cast 42 : u8))]
    [limits (credentials.default-limits)]
    (match (registered.open
      (adapter.Context (& closes) (ed-key) (ed-signature 64) EmitTwice)
      limits)
      [(Opened owner)
        (with
          ([provider owner registered.release-provider])
          (expect
            (done? (registered.enumerate! (&mut provider) (&mut control)))
            "registered enumeration")
          (let
            [token (registered-token (& provider))]
            (match (registered.sign!
              (&mut provider)
              token
              Ed25519
              (buf.as-bytes (& input))
              (&mut control))
              [(SignFailed (Corrupt)) unit]
              [_ (io.panic "ignored duplicate signature escaped")]))
          (match (registered.close! (&mut provider))
            [(Failed (Stale)) unit]
            [_
              (io.panic "duplicate signature did not close registered backend")]))]
      [_ (io.panic "registered backend open")])
    (expect
      (= (atomic.atomic-i64-load (& closes) 0) 1)
      "registered failure closes exactly once")
    (match (registered.open
      (adapter.Context (& closes) (ed-key) (ed-signature 64) FailEnumeration)
      (credentials.default-limits))
      [(Opened owner)
        (with
          ([provider owner registered.release-provider])
          (match (registered.enumerate! (&mut provider) (&mut control))
            [(Failed (ResourceLimit)) unit]
            [_ (io.panic "first enumeration sink failure was not retained")])
          (expect
            (= (length (registered.identity-view (& provider))) 0)
            "failed enumeration published identities"))]
      [_ (io.panic "registered backend open")])
    (expect
      (= (atomic.atomic-i64-load (& closes) 0) 2)
      "registered enumeration failure closes exactly once")
    (match (registered.open
      (adapter.Context (& closes) (ed-key) (ed-signature 64) EmitOnce)
      (credentials.default-limits))
      [(Opened owner)
        (with
          ([provider owner registered.release-provider])
          (expect
            (done? (registered.enumerate! (&mut provider) (&mut control)))
            "registered enumeration")
          (let
            [token (registered-token (& provider))]
            [small (credentials.call-control (& cancel) 9223372036854775807 64)]
            (match (registered.sign!
              (&mut provider)
              token
              Ed25519
              (buf.as-bytes (& input))
              (&mut small))
              [(SignFailed (ResourceLimit)) unit]
              [_ (io.panic "admission escaped caller budget")])
            (match (registered.sign!
              (&mut provider)
              token
              Ed25519
              (buf.as-bytes (& input))
              (&mut control))
              [(Signed signature)
                (expect
                  (signature-is-ed? (& signature))
                  "registered signature bytes")
                (credentials.wipe-signature signature)]
              [_ (io.panic "registered signature rejected")]))
          (match (registered.close! (&mut provider))
            [(Failed (Locked)) unit]
            [_ (io.panic "registered close status")]))]
      [_ (io.panic "registered backend open")])
    (expect
      (= (atomic.atomic-i64-load (& closes) 0) 3)
      "registered explicit close is idempotent")
    (match (registered.open
      (adapter.Context (& closes) (ed-key) (ed-signature 64) EmitOnce)
      (credentials.default-limits))
      [(Opened owner) (registered.release-provider owner)]
      [_ (io.panic "registered backend open")])
    (expect
      (= (atomic.atomic-i64-load (& closes) 0) 4)
      "registered lexical cleanup closes")
    (match (registered.open
      (adapter.Context (& closes) (ed-key) (ed-signature 64) EmitOnce)
      (credentials.Limits -1 0 0 0 0 0 0 0))
      [(OpenFailed (ResourceLimit)) unit]
      [_ (io.panic "invalid registered open limits")])
    (expect
      (= (atomic.atomic-i64-load (& closes) 0) 5)
      "failed registration closes context")))

(define (test-mock-fixture-limits) : unit
  (let
    [script (credentials.mock-script Done Done)]
    [oversized-key (buf.with-capacity 262146)]
    [oversized-preimage (buf.with-capacity 16777217)]
    [oversized-reply (buf.with-capacity 262146)]
    (match (credentials.mock-add-identity!
      (&mut script)
      (credentials.MockIdentity 0 oversized-key (One Ed25519)))
      [(Failed (ResourceLimit)) unit]
      [_ (io.panic "oversized key storage retained")])
    (match (credentials.mock-add-step!
      (&mut script)
      (credentials.MockStep
        0
        Ed25519
        oversized-preimage
        0
        Immediate
        (Reject Refused)))
      [(Failed (ResourceLimit)) unit]
      [_ (io.panic "oversized preimage storage retained")])
    (match (credentials.mock-add-step!
      (&mut script)
      (credentials.MockStep
        0
        Ed25519
        (preimage)
        0
        Immediate
        (Reply Ed25519 oversized-reply)))
      [(Failed (ResourceLimit)) unit]
      [_ (io.panic "oversized reply storage retained")])
    (expect
      (done?
        (credentials.mock-add-step!
          (&mut script)
          (credentials.MockStep
            0
            Ed25519
            (buf.with-capacity 16777216)
            0
            Immediate
            (Reject Refused))))
      "maximum preimage fixture capacity")
    (match (credentials.mock-add-identity!
      (&mut script)
      (credentials.MockIdentity 0 (ed-key) (One Ed25519)))
      [(Failed (ResourceLimit)) unit]
      [_ (io.panic "fixture aggregate capacity exceeded")])
    (expect
      (done?
        (credentials.mock-add-identity!
          (&mut script)
          (credentials.MockIdentity 0 (buf.with-capacity 1) (One Ed25519))))
      "bounded malformed fixture")
    (let
      [closes (credentials.mock-observer)]
      [cancel (credentials.cancellation)]
      [control (credentials.call-control (& cancel) 9223372036854775807 4096)]
      (with
        ([provider
            (opened script (& closes) (credentials.default-limits))
            mock.release-provider])
        (match (mock.enumerate! (&mut provider) (&mut control))
          [(Failed (Corrupt)) unit]
          [_ (io.panic "malformed fixture was not exercised")])))))

(define (test-wire-names) : unit
  (let
    [ed (key.ed25519-name)]
    [sha256 (key.rsa-sha256-name)]
    [sha512 (key.rsa-sha512-name)]
    [sha1 (key.rsa-key-name)]
    [unknown : String "rsa-sha2-512-extra"]
    (match (credentials.algorithm-from-name (buf.str-as-bytes (& ed)))
      [(SigningAlgorithm (Ed25519)) unit]
      [_ (io.panic "Ed25519 wire name")])
    (match (credentials.algorithm-from-name (buf.str-as-bytes (& sha256)))
      [(SigningAlgorithm (RsaSha256)) unit]
      [_ (io.panic "RSA SHA-256 wire name")])
    (match (credentials.algorithm-from-name (buf.str-as-bytes (& sha512)))
      [(SigningAlgorithm (RsaSha512)) unit]
      [_ (io.panic "RSA SHA-512 wire name")])
    (match (credentials.algorithm-from-name (buf.str-as-bytes (& sha1)))
      [(InvalidSigningAlgorithm) unit]
      [_ (io.panic "SHA-1 wire name accepted for signing")])
    (match (credentials.algorithm-from-name (buf.str-as-bytes (& unknown)))
      [(InvalidSigningAlgorithm) unit]
      [_ (io.panic "unknown wire name accepted for signing")])))

(define (main) : i64
  (test-wire-names)
  (test-registered-backend)
  (test-mock-fixture-limits)
  (test-success)
  (test-stale-and-cancel)
  (test-precall true 9223372036854775807 1)
  (test-precall false -1 1)
  (test-precall false 9223372036854775807 0)
  (test-enumeration (credentials.default-limits) true Done Corrupt)
  (test-enumeration (credentials.default-limits) false (Failed Locked) Locked)
  (test-enumeration
    (credentials.Limits 1 51 102 1 2 32 64 2)
    false
    Done
    ResourceLimit)
  (test-enumeration
    (credentials.Limits 2 50 102 1 2 32 64 2)
    false
    Done
    ResourceLimit)
  (test-enumeration
    (credentials.Limits 2 51 101 1 2 32 64 2)
    false
    Done
    ResourceLimit)
  (test-enumeration
    (credentials.Limits 2 51 102 0 2 32 64 2)
    false
    Done
    ResourceLimit)
  (test-enumeration
    (credentials.Limits 2 51 102 1 1 32 64 2)
    false
    Done
    ResourceLimit)
  (test-sign-failure
    false
    CancelAtCheckpoint
    (Reject Refused)
    1
    Canceled
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    CancelAfterOutput
    (Reply Ed25519 (ed-signature 64))
    1
    Canceled
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    Immediate
    (Reply Ed25519 (ed-signature 63))
    1
    Corrupt
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    Immediate
    (Reply Ed25519 (ed-signature 65))
    1
    Corrupt
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    Immediate
    (Reply RsaSha256 (ed-signature 64))
    1
    Corrupt
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    Immediate
    (ReplyTwice Ed25519 (ed-signature 64))
    1
    Corrupt
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    Immediate
    (ReplyThenFail Ed25519 (ed-signature 64) Unavailable)
    1
    Unavailable
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    Immediate
    (Reject Refused)
    4097
    ResourceLimit
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    Immediate
    (Reject Refused)
    1
    Corrupt
    1
    (credentials.default-limits)
    true)
  (test-sign-failure
    true
    Immediate
    (Reply RsaSha512 (buf.from-string "1"))
    1
    Corrupt
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    true
    Immediate
    (Reply RsaSha512 (buf.from-string "123"))
    1
    Corrupt
    1
    (credentials.default-limits)
    false)
  (test-sign-failure
    false
    Immediate
    (Reject Refused)
    1
    ResourceLimit
    0
    (credentials.Limits 1 51 51 1 1 19 64 2)
    false)
  (test-sign-failure
    false
    Immediate
    (Reject Refused)
    1
    ResourceLimit
    0
    (credentials.Limits 1 51 51 1 1 22 63 2)
    false)
  (test-sign-failure
    false
    Immediate
    (Reject Refused)
    1
    ResourceLimit
    0
    (credentials.Limits 1 51 51 1 1 22 64 1)
    false)
  (expect
    (string.eq (credentials.failure-label Corrupt) "internal-corrupt")
    "stable error label")
  42)