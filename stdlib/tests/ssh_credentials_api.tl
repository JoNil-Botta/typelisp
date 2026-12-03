;# Public conformance fixture for the bounded SSH credential provider.
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_wire_core as wire)
(import stdlib.string)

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

(define (first-token [provider : (& p (credentials.Provider r))]) : credentials.IdentityToken
  (let
    [view : (& p (Slice credentials.Identity))
      (credentials.identity-view provider)]
    (credentials.identity-token (& (array-ref view 0)))))

(define (opened
  [script : credentials.MockScript]
  [observer : (& r credentials.MockObserver)]
  [lim : credentials.Limits]) : (credentials.Provider r)
  (match (credentials.open-mock script observer lim)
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
          credentials.release-provider])
      (expect
        (= 0 (length (credentials.identity-view (& provider))))
        "created view")
      (expect
        (done? (credentials.enumerate! (&mut provider) (&mut control)))
        "enumerate")
      (match (credentials.enumerate! (&mut provider) (&mut control))
        [(Failed (InvalidState)) unit]
        [_ (io.panic "enumerated twice")])
      (let
        [tokens (read-snapshot (& provider))]
        [duplicate (tuple-ref tokens 0)]
        [rsa (tuple-ref tokens 1)]
        (match (credentials.sign!
          (&mut provider)
          duplicate
          RsaSha512
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (Unsupported)) unit]
          [_ (io.panic "key/algorithm mismatch")])
        (match (credentials.sign!
          (&mut provider)
          duplicate
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (Refused)) unit]
          [_ (io.panic "refusal")])
        (match (credentials.sign!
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
        (match (credentials.close! (&mut provider))
          [(Failed (Unavailable)) unit]
          [_ (io.panic "explicit close result")])
        (match (credentials.close! (&mut provider))
          [(Failed (Stale)) unit]
          [_ (io.panic "closed twice")])
        (expect
          (= 0 (length (credentials.identity-view (& provider))))
          "closed view")
        (match (credentials.sign!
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

(define (read-snapshot [provider : (& p (credentials.Provider r))]) : (Tuple
    credentials.IdentityToken
    credentials.IdentityToken)
  (let
    [view : (& p (Slice credentials.Identity))
      (credentials.identity-view provider)]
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
  [provider : (&mut (credentials.Provider r))]
  [token : credentials.IdentityToken]
  [algorithm : credentials.SignatureAlgorithm]
  [input : (& bytes)]
  [control : (&mut (credentials.CallControl cancel-life))]) : unit
  (match (credentials.sign! provider token algorithm input control)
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
      ([provider (opened script (& observer) lim) credentials.release-provider])
      (match (credentials.enumerate! (&mut provider) (&mut control))
        [(Failed why)
          (expect
            (string.eq
              (credentials.failure-label expected)
              (credentials.failure-label why))
            "enumeration failure class")]
        [_ (io.panic "enumeration should fail")])
      (expect
        (= 0 (length (credentials.identity-view (& provider))))
        "partial snapshot escaped")
      (match (credentials.enumerate! (&mut provider) (&mut control))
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
    [input
      (if use-wrong-bytes
        (buf.from-string "wrong exact input")
        (preimage))]
    (if rsa
      (add-rsa! (&mut script) 1)
      (add-ed! (&mut script) 1))
    (step! (&mut script) 1 algorithm timing work reply)
    (with
      ([provider (opened script (& observer) lim) credentials.release-provider])
      (expect
        (done? (credentials.enumerate! (&mut provider) (&mut control)))
        "sign setup enumerate")
      (let
        [token (first-token (& provider))]
        (match (credentials.sign!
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
            (match (credentials.sign!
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
          credentials.release-provider]
        [second
          (opened second-script (& other) (credentials.default-limits))
          credentials.release-provider])
      (expect
        (done? (credentials.enumerate! (&mut provider) (&mut control)))
        "first provider")
      (let
        [token (first-token (& provider))]
        [input (preimage)]
        (match (credentials.sign!
          (&mut second)
          token
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (InvalidState)) unit]
          [_ (io.panic "sign before enumerate")])
        (expect
          (done? (credentials.enumerate! (&mut second) (&mut control)))
          "second provider")
        (match (credentials.sign!
          (&mut second)
          token
          Ed25519
          (buf.as-bytes (& input))
          (&mut control))
          [(SignFailed (Stale)) unit]
          [_ (io.panic "cross-instance token")])
        (credentials.cancel! (& cancel))
        (match (credentials.sign!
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
    (match (credentials.enumerate! (&mut provider) (&mut control))
      [(Failed (Canceled)) (expect canceled "unexpected cancellation")]
      [(Failed (Deadline)) (expect (= deadline -1) "unexpected deadline")]
      [(Failed (ResourceLimit)) (expect (= work 0) "unexpected work failure")]
      [_ (io.panic "pre-call failure missing")])
    (let
      [counts (credentials.mock-counts (& observer))]
      (expect
        (and (= counts.enumerations 0) (= counts.closes 1))
        "pre-call dispatch"))
    (credentials.release-provider provider)))

(define (main) : i64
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