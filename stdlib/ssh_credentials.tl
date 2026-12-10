;# Bounded public-key credential providers. The driver owns the frozen identity
;# snapshot, the call budget and all accepted output. Backends own their context
;# and offer borrowed data through admission functions. The caller constructs
;# the full signing preimage and owns cancellation policy and the deadline.
(import stdlib.atomic)
(import stdlib.byte_buf as buf)
(import stdlib.comptime)
(import stdlib.crypto_operation_poll as operation)
(import stdlib.io)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_wire_core as wire)
(import stdlib.vector)

;: The strong signing subset of the wire codec's open algorithm names.
(defenum SignatureAlgorithm
  (Ed25519)
  (RsaSha256)
  (RsaSha512))

;: Stable failure classes. No backend-provided diagnostics cross this boundary.
(defenum Failure
  (Unavailable)
  (Locked)
  (Refused)
  (Unsupported)
  (Stale)
  (Canceled)
  (ResourceLimit)
  (Deadline)
  (InvalidState)
  (Corrupt))

;: Status of an operation with no result payload.
(defenum Status
  (:must-use)
  (Done)
  (Failed Failure))

;: Copy a stable failure code out of borrowed state.
(define (copy-failure [reason : (& Failure)]) : Failure
  (match reason
    [(Unavailable) Unavailable]
    [(Locked) Locked]
    [(Refused) Refused]
    [(Unsupported) Unsupported]
    [(Stale) Stale]
    [(Canceled) Canceled]
    [(ResourceLimit) ResourceLimit]
    [(Deadline) Deadline]
    [(InvalidState) InvalidState]
    [(Corrupt) Corrupt]))

;: Copy a status out of a borrowed place.
(define (copy-status [status : (& Status)]) : Status
  (match status
    [(Done) Done]
    [(Failed why) (Failed (copy-failure (& why)))]))

;: Stable diagnostic labels. They carry no provider or caller data.
(define (failure-label [reason : Failure]) : String
  (match reason
    [(Unavailable) "unavailable"]
    [(Locked) "locked"]
    [(Refused) "refused"]
    [(Unsupported) "unsupported"]
    [(Stale) "stale"]
    [(Canceled) "canceled"]
    [(ResourceLimit) "resource-limit"]
    [(Deadline) "deadline"]
    [(InvalidState) "invalid-state"]
    [(Corrupt) "internal-corrupt"]))

;: Per-provider caps. Aggregate blob bytes and candidates count all entries,
;: including identical keys from different sources. Calls count dispatches.
(defstruct Limits
  (identities i64)
  (blob-bytes i64)
  (total-blob-bytes i64)
  (algorithms i64)
  (candidates i64)
  (preimage-bytes i64)
  (signature-bytes i64)
  (calls i64))

;: Limits for a small identity set and ordinary SSH userauth requests.
(define (default-limits) : Limits
  (Limits 32 8192 65536 2 64 262144 2048 65))

;: Copy the provider's caps into a bounded enumeration sink.
(define (copy-limits [lim : (& Limits)]) : Limits
  (Limits
    lim.identities
    lim.blob-bytes
    lim.total-blob-bytes
    lim.algorithms
    lim.candidates
    lim.preimage-bytes
    lim.signature-bytes
    lim.calls))

;: Maximum bytes of a single provider public-key blob.
(define max-key-bytes : i64
  262144)

;: Maximum aggregate bytes of the admitted public-key blobs.
(define max-total-key-bytes : i64
  16777216)

;: Maximum bytes of a caller-owned signing preimage.
(define max-preimage-bytes : i64
  16777216)

;: Maximum bytes of an admitted raw signature.
(define max-signature-bytes : i64
  262144)

;: Check nonnegative bounds and the maximum supported capacities.
(define (limits-valid? [lim : (& Limits)]) : bool
  (and
    (>= lim.identities 0)
    (<= lim.identities 256)
    (>= lim.blob-bytes 0)
    (<= lim.blob-bytes max-key-bytes)
    (>= lim.total-blob-bytes 0)
    (<= lim.total-blob-bytes max-total-key-bytes)
    (>= lim.algorithms 0)
    (<= lim.algorithms 2)
    (>= lim.candidates 0)
    (<= lim.candidates 512)
    (>= lim.preimage-bytes 0)
    (<= lim.preimage-bytes max-preimage-bytes)
    (>= lim.signature-bytes 0)
    (<= lim.signature-bytes max-signature-bytes)
    (>= lim.calls 0)))

;: A sticky cancellation source shared by the caller and its call context.
(defstruct Cancellation
  (flag atomic.AtomicI64Buffer (:opaque)))

;: Create a fresh, initially clear cancellation source.
(define (cancellation) : Cancellation
  (Cancellation (atomic.i64-buffer 1)))

;: Request cooperative cancellation for all calls using this source.
(define (cancel! [source : (& Cancellation)]) : unit
  (atomic.atomic-i64-store! (& source.flag) 0 1))

;: Caller-owned remaining work and an absolute monotonic deadline in ms.
;: A negative deadline represents an already expired deadline.
(defstruct CallControl
  (:lifetimes r)
  (cancel (& r Cancellation) (:opaque))
  (deadline-ms i64 (:opaque))
  (work-left i64 (:opaque)))

;: Create a call context with the given work budget and absolute deadline.
(define (call-control
  [source : (& cancel-life Cancellation)]
  [deadline-ms : i64]
  [work : i64]) : (CallControl cancel-life)
  (CallControl source deadline-ms work))

;: Borrow the caller's cancellation source and deadline for synchronous crypto.
(define (operation-control [control : (& (CallControl r))]) : (operation.Poll r)
  (operation.until (& control.cancel.flag) control.deadline-ms))

;: Translate a public operation stop into the credential vocabulary.
(define (stop-failure [why : operation.StopReason]) : Failure
  (match why
    [(Canceled) Canceled]
    [(Deadline) Deadline]
    [(ClockUnavailable) Unavailable]))

;: Check cancellation and deadline without spending work.
(define (poll [control : (& (CallControl cancel-life))]) : Status
  (match (operation.check-deadline (& control.cancel.flag) control.deadline-ms)
    [(Continue) Done]
    [(Stop why) (Failed (stop-failure why))]))

;: Cooperative checkpoint. Charge before bounded work, including any scans.
;: A noninterruptible backend operation must reserve its work before starting.
(define (checkpoint!
  [control : (&mut ctl (CallControl cancel-life))]
  [work : i64]) : Status
  (match (poll (& (deref control)))
    [(Failed why) (return (Failed why))]
    [(Done) unit])
  (when
    (or (< work 0) (< control.work-left work))
    (return (Failed ResourceLimit)))
  (set! control.work-left (- control.work-left work))
  Done)

;: A copyable logical reference, scoped to a provider instance and generation.
(defstruct IdentityToken
  (instance i64 (:opaque))
  (generation i64 (:opaque))
  (slot i64 (:opaque))
  (serial i64 (:opaque)))

;: The ordered algorithm set offered for one key. The driver validates every
;: member, including order and duplication, against the canonical key blob.
(defenum Algorithms
  (One SignatureAlgorithm)
  (Two SignatureAlgorithm SignatureAlgorithm))

;: One canonical, validated identity in the frozen public snapshot.
(defstruct Identity
  (token IdentityToken (:opaque))
  (source i64 (:opaque))
  (blob buf.ByteBuf (:opaque))
  (parsed key.KeyBlob (:opaque))
  (algorithms Algorithms (:opaque))
  (width i64 (:opaque)))

;: Capacity-sized driver storage with a contiguous live prefix.
(defstruct Snapshot
  (slots (__tl_dyn-array Identity) (:opaque))
  (count i64 (:opaque)))

;: Allocate bounded snapshot storage before admitting any identity.
(define (new-snapshot [capacity : i64]) : Snapshot
  (Snapshot (__tl_make-array Identity capacity) 0))

;: Borrow only the live prefix of the snapshot's storage.
(define (snapshot-view [snapshot : (& s Snapshot)]) : (& s (Slice Identity))
  (slice-view snapshot.slots 0 snapshot.count))

;: Copy the identity's logical token for a later sign call.
(define (identity-token [identity : (& Identity)]) : IdentityToken
  (IdentityToken
    identity.token.instance
    identity.token.generation
    identity.token.slot
    identity.token.serial))

;: Public provenance is the zero-based enumeration position.
(define (identity-position [identity : (& Identity)]) : i64
  identity.token.slot)

;: Borrow the exact canonical public key blob stored in the snapshot.
(define (identity-public-blob [identity : (& Identity)]) : (& bytes)
  (buf.as-bytes (& identity.blob)))

;: Wire offsets are relative to identity-public-blob.
(define (identity-key [identity : (& Identity)]) : (& key.KeyBlob)
  (& identity.parsed))

;: Copy the ordered algorithms supported by the public key.
(define (identity-algorithms [identity : (& Identity)]) : Algorithms
  (copy-algorithms (& identity.algorithms)))

;: Copy a bounded algorithm set out of borrowed storage.
(define (copy-algorithms [set : (& Algorithms)]) : Algorithms
  (match set
    [(One a) (One (copy-algorithm (& a)))]
    [(Two a b) (Two (copy-algorithm (& a)) (copy-algorithm (& b)))]))

;: Copy a signing algorithm from borrowed storage.
(define (copy-algorithm [algorithm : (& SignatureAlgorithm)]) : SignatureAlgorithm
  (match algorithm
    [(Ed25519) Ed25519]
    [(RsaSha256) RsaSha256]
    [(RsaSha512) RsaSha512]))

;: Return a stable internal discriminator for a signing algorithm.
(define (algorithm-index [algorithm : (& SignatureAlgorithm)]) : i64
  (match algorithm
    [(Ed25519) 0]
    [(RsaSha256) 1]
    [(RsaSha512) 2]))

;: Return the SSH wire name for this signing algorithm.
(define (algorithm-name [algorithm : SignatureAlgorithm]) : String
  (match algorithm
    [(Ed25519) (key.ed25519-name)]
    [(RsaSha256) (key.rsa-sha256-name)]
    [(RsaSha512) (key.rsa-sha512-name)]))

;: A checked conversion from a complete SSH wire name to a signing algorithm.
(defenum AlgorithmResult
  (:must-use)
  (SigningAlgorithm SignatureAlgorithm)
  (InvalidSigningAlgorithm))

;: Accept only Ed25519 and the two RSA SHA-2 signature names.
(define (algorithm-from-name [name : (& bytes)]) : AlgorithmResult
  (match (key.classify-signature-name
    name
    (& (wire.SshSpan 0 (buf.bytes-length name))))
    [(Ed25519Signature) (SigningAlgorithm Ed25519)]
    [(RsaSha256Signature) (SigningAlgorithm RsaSha256)]
    [(RsaSha512Signature) (SigningAlgorithm RsaSha512)]
    [_ InvalidSigningAlgorithm]))

;: Whether the ordered algorithm set contains the exact selection.
(define (supports?
  [algorithms : (& Algorithms)]
  [algorithm : SignatureAlgorithm]) : bool
  (let
    [index (algorithm-index (& algorithm))]
    (match algorithms
      [(One a) (= index (algorithm-index (& a)))]
      [(Two a b)
        (or (= index (algorithm-index (& a))) (= index (algorithm-index (& b))))])))

;: Check that the set contains distinct, key-compatible algorithms.
(define (algorithms-valid? [algorithms : Algorithms] [rsa : bool]) : bool
  (match algorithms
    [(One a)
      (if rsa
        (> (algorithm-index (& a)) 0)
        (= (algorithm-index (& a)) 0))]
    [(Two a b)
      (and
        rsa
        (> (algorithm-index (& a)) 0)
        (> (algorithm-index (& b)) 0)
        (not (= (algorithm-index (& a)) (algorithm-index (& b)))))]))

;: Borrow the caller's control and retain the first failure for the operation.
(defstruct Admission
  (:lifetimes ctl cancel-life)
  (:opaque)
  (control (&mut ctl (CallControl cancel-life)))
  (status Status))

;: Retain the first failed admission or backend work charge.
(define (latch-failure!
  [admission : (&mut (Admission ctl cancel-life))]
  [reason : Failure]) : Status
  (match admission.status
    [(Failed why) (Failed (copy-failure (& why)))]
    [(Done)
      (set! admission.status (Failed (copy-failure (& reason))))
      (Failed reason)]))

;: Charge the caller budget and retain failure before any further admission.
(define (admission-checkpoint!
  [admission : (&mut (Admission ctl cancel-life))]
  [work : i64]) : Status
  (match admission.status
    [(Failed why) (Failed (copy-failure (& why)))]
    [(Done)
      (match (checkpoint! admission.control work)
        [(Failed why) (latch-failure! admission why)]
        [(Done) Done])]))

;: Borrowed admission state for checking and charging bounded backend I/O.
(defstruct WorkBudget
  (:lifetimes r ctl cancel-life)
  (admission (&mut r (Admission ctl cancel-life)) (:opaque)))

;: The absolute monotonic deadline shared with cancellable backend I/O.
(define (work-deadline-ms [budget : (& (WorkBudget r ctl cancel-life))]) : i64
  budget.admission.control.deadline-ms)

;: The caller's sticky cancellation source for backend I/O.
(define (work-cancellation [budget : (& (WorkBudget r ctl cancel-life))]) : (&
    cancel-life
    atomic.AtomicI64Buffer)
  (& budget.admission.control.cancel.flag))

;: The amount of caller work available for backend I/O.
(define (work-remaining [budget : (& (WorkBudget r ctl cancel-life))]) : i64
  budget.admission.control.work-left)

;: Charge caller work and retain the first failed checkpoint.
(define (work-checkpoint!
  [budget : (&mut (WorkBudget r ctl cancel-life))]
  [work : i64]) : Status
  (admission-checkpoint! budget.admission work))

;: Driver-owned identity admission state and immutable capacity limits.
(defstruct IdentitySink
  (:lifetimes ctl cancel-life)
  (:opaque)
  (admission (Admission ctl cancel-life))
  (snapshot Snapshot)
  (limits Limits)
  (instance i64)
  (generation i64)
  (blob-bytes i64)
  (candidates i64))

;: Charge backend work against the caller's enumeration budget.
(define (enumeration-checkpoint!
  [sink : (&mut (IdentitySink ctl cancel-life))]
  [work : i64]) : Status
  (admission-checkpoint! (&mut sink.admission) work))

;: Borrow the caller's work and deadline during bounded enumeration I/O.
(define (enumeration-budget [sink : (&mut s (IdentitySink ctl cancel-life))]) : (WorkBudget
    s
    ctl
    cancel-life)
  (WorkBudget (&mut sink.admission)))

;: Search only the retained identities for a duplicate backend source.
(define (has-source? [snapshot : (& s Snapshot)] [source : i64]) : bool
  (let
    [items : (& s (Slice Identity)) (snapshot-view snapshot)]
    [index : i64 0]
    (while (< index (length items))
      (when (= (array-ref items index).source source) (return true))
      (set! index (+ index 1)))
    false))

;: Admit one identity. Source is a backend-local logical identity number.
;: A duplicate source poisons the snapshot. An identical key from a different
;: source keeps its own slot and token. Limits apply before the blob is copied.
(define (admit-identity!
  [sink : (&mut s (IdentitySink ctl cancel-life))]
  [source : i64]
  [blob : (& bytes)]
  [algorithms : Algorithms]) : Status
  (match sink.admission.status
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (let
    [count sink.snapshot.count]
    [length (buf.bytes-length blob)]
    [entries : i64
      (match algorithms
        [(One _) 1]
        [(Two _ _) 2])]
    (when
      (or
        (>= count sink.limits.identities)
        (> length sink.limits.blob-bytes)
        (> length (- sink.limits.total-blob-bytes sink.blob-bytes))
        (> entries sink.limits.algorithms)
        (> entries (- sink.limits.candidates sink.candidates)))
      (return (latch-failure! (&mut sink.admission) ResourceLimit)))
    (match (enumeration-checkpoint! sink (+ count (+ length entries)))
      [(Failed why) (return (Failed why))]
      [(Done) unit])
    (when (< source 0) (return (latch-failure! (&mut sink.admission) Corrupt)))
    (when
      (has-source? (& sink.snapshot) source)
      (return (latch-failure! (&mut sink.admission) Corrupt)))
    (let
      [wire-limits (wire.default-limits)]
      (match (key.key-blob blob (& (wire.SshSpan 0 length)) (& wire-limits))
        [(InvalidKey _) (latch-failure! (&mut sink.admission) Corrupt)]
        [(Key parsed)
          (let
            [width : i64
              (match parsed.key
                [(Ed25519 _) 64]
                [(Rsa _ modulus) modulus.magnitude.count]
                [(OtherFormat _)
                  (return (latch-failure! (&mut sink.admission) Unsupported))])]
            [rsa
              (match parsed.key
                [(Rsa _ _) true]
                [_ false])]
            (unless
              (algorithms-valid? algorithms rsa)
              (return (latch-failure! (&mut sink.admission) Corrupt)))
            (set!
              (array-ref sink.snapshot.slots count)
              (Identity
                (IdentityToken sink.instance sink.generation count (+ count 1))
                source
                (buf.from-bytes blob)
                parsed
                algorithms
                width))
            (set! sink.snapshot.count (+ count 1))
            (set! sink.blob-bytes (+ sink.blob-bytes length))
            (set! sink.candidates (+ sink.candidates entries))
            Done)]))))

;: Consume an encoded SSH signature and overwrite its live bytes.
(define (wipe-encoded-signature [buffer : buf.ByteBuf]) : unit
  ;; Encoded signatures include two SSH string lengths and a nonempty name.
  (let
    [length buffer.len]
    [out (buf.as-mut-bytes (&mut buffer))]
    [index : i64 0]
    (when
      (>= length 4)
      (unsafe
        (let
          [data (buf.bytes-mut-data out)]
          (while (<= index (- length 4))
            (volatile-store!
              (ptr-cast (ptr-offset data index) : (MutPtr u32))
              (cast 0 : u32))
            (set! index (+ index 4)))
          (when
            (< index length)
            (volatile-store!
              (ptr-cast (ptr-offset data (- length 4)) : (MutPtr u32))
              (cast 0 : u32))))))))

;: Owned, validated SSH signature. Release it after framing to wipe its bytes.
(defstruct Signature
  (:cleanup wipe-signature)
  (algorithm SignatureAlgorithm (:opaque))
  (data buf.ByteBuf (:opaque) (:cleanup wipe-encoded-signature))
  (parsed key.SignatureBlob (:opaque)))

;: Return the exact signing algorithm associated with the result.
(define (signature-algorithm [signature : (& Signature)]) : SignatureAlgorithm
  (copy-algorithm (& signature.algorithm)))

;: Borrow the validated nested SSH signature blob for framing.
(define (signature-wire [signature : (& Signature)]) : (& bytes)
  (buf.as-bytes (& signature.data)))

;: Borrow just the signature octets, without the wire algorithm or length.
(define (signature-bytes [signature : (& Signature)]) : (& bytes)
  (wire.span-bytes (signature-wire signature) (& signature.parsed.signature)))

;: Return an owned signature or a redacted failure.
(defenum SignResult
  (:must-use)
  (:cleanup drop-sign-result)
  (Signed Signature (:owned))
  (SignFailed Failure))

;: Track whether the callback emitted a bounded, validated candidate.
(defenum Draft
  (Empty)
  (Candidate buf.ByteBuf key.SignatureBlob))

;: Driver-owned admission state for at most one exact-width signature.
(defstruct SignSink
  (:lifetimes ctl cancel-life)
  (:opaque)
  (admission (Admission ctl cancel-life))
  (algorithm i64)
  (width i64)
  (retire bool)
  (draft Draft))

;: Charge backend work against the caller's signing budget.
(define (signing-checkpoint!
  [sink : (&mut (SignSink ctl cancel-life))]
  [work : i64]) : Status
  (admission-checkpoint! (&mut sink.admission) work))

;: Borrow the caller's work and deadline during bounded signing I/O.
(define (signing-budget [sink : (&mut s (SignSink ctl cancel-life))]) : (WorkBudget
    s
    ctl
    cancel-life)
  (WorkBudget (&mut sink.admission)))

;: Retire the provider after this call when its backend cannot be reused.
;: The original failure is still reported to the caller.
(define (retire-signing! [sink : (&mut (SignSink ctl cancel-life))]) : unit
  (set! sink.retire true))

;: Check the selected algorithm, exact width and budget before encoding.
(define (admit-signature!
  [sink : (&mut (SignSink ctl cancel-life))]
  [algorithm : SignatureAlgorithm]
  [signature : (& bytes)]) : Status
  (match sink.admission.status
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (unless
    (match (& sink.draft)
      [(Empty) true]
      [_ false])
    (return (latch-failure! (&mut sink.admission) Corrupt)))
  (let
    [length (buf.bytes-length signature)]
    (unless
      (and
        (= length sink.width)
        (= (algorithm-index (& algorithm)) sink.algorithm))
      (return (latch-failure! (&mut sink.admission) Corrupt)))
    (match (signing-checkpoint! sink length)
      [(Failed why) (return (Failed (copy-failure (& why))))]
      [(Done) unit])
    (let
      [name (algorithm-name algorithm)]
      [wire-limits (wire.default-limits)]
      (match (key.encode-signature
        (buf.str-as-bytes (& name))
        signature
        (& wire-limits))
        [(BlobError _) (latch-failure! (&mut sink.admission) Corrupt)]
        [(Bytes data)
          (match (key.signature-blob
            (buf.as-bytes (& data))
            (& (wire.SshSpan 0 data.len))
            (& wire-limits))
            [(InvalidSignature _)
              (wipe-encoded-signature data)
              (latch-failure! (&mut sink.admission) Corrupt)]
            [(Signature parsed)
              (set! sink.draft (Candidate data parsed))
              Done])]))))

;: Mock inputs are owned fixture data. Source numbers stay inside the adapter.
(defstruct MockIdentity
  (source i64)
  (blob buf.ByteBuf)
  (algorithms Algorithms))

;: Specify a deterministic cancellation point in a scripted sign call.
(defenum MockTiming
  (Immediate)
  (CancelAtCheckpoint)
  (CancelAfterOutput))

;: Script signature emission and failure, including malformed output.
(defenum MockReply
  (Reply SignatureAlgorithm buf.ByteBuf)
  (ReplyThenFail SignatureAlgorithm buf.ByteBuf Failure)
  (ReplyTwice SignatureAlgorithm buf.ByteBuf)
  (Reject Failure))

;: One expected signing call with public test bytes and simulated work.
(defstruct MockStep
  (source i64)
  (algorithm SignatureAlgorithm)
  (preimage buf.ByteBuf)
  (work i64)
  (timing MockTiming)
  (reply MockReply))

(import (vector.vector MockIdentity core) as mock_identities)
(import (vector.vector MockStep core) as mock_steps)

;: Owned identity offers and signing steps for the mock backend.
(defstruct MockScript
  (offers mock_identities.Vec (:opaque))
  (steps mock_steps.Vec (:opaque))
  (fixture-capacity i64 (:opaque))
  (enumeration-end Status (:opaque))
  (close-result Status (:opaque)))

;: Build a script. Enumeration may fail after some successful offers.
(define (mock-script [enumeration-end : Status] [close-result : Status]) : MockScript
  (MockScript
    (mock_identities.new)
    (mock_steps.new)
    0
    enumeration-end
    close-result))

;: Check both the live length and retained storage. Capacity bounds also
;: reject a short fixture backed by an oversized allocation.
(define (fixture-fits? [bytes : (& buf.ByteBuf)] [limit : i64]) : bool
  (and
    (>= bytes.len 0)
    (<= bytes.len (buf.capacity bytes))
    (<= (buf.capacity bytes) limit)))

;: Move a prebuilt fixture into the ordered identity script.
(define (mock-add-identity!
  [script : (&mut MockScript)]
  [identity : MockIdentity]) : Status
  (let
    [capacity (buf.capacity (& identity.blob))]
    (when
      (or
        (>= (mock_identities.len (& script.offers)) 257)
        (not (fixture-fits? (& identity.blob) (+ max-key-bytes 1)))
        (> capacity (- (+ max-total-key-bytes 1) script.fixture-capacity)))
      (return (Failed ResourceLimit)))
    (mock_identities.push-ref! (&mut script.offers) identity)
    (set! script.fixture-capacity (+ script.fixture-capacity capacity))
    Done))

;: Measure the reply's retained capacity, or return -1 for an invalid buffer.
(define (mock-reply-capacity [reply : (& MockReply)]) : i64
  (match reply
    [(or (Reply _ bytes) (ReplyThenFail _ bytes _) (ReplyTwice _ bytes))
      (if (fixture-fits? bytes (+ max-signature-bytes 1))
        (buf.capacity bytes)
        -1)]
    [(Reject _) 0]))

;: Move a prebuilt signing step into the mock's bounded script.
(define (mock-add-step! [script : (&mut MockScript)] [step : MockStep]) : Status
  (let
    [preimage (buf.capacity (& step.preimage))]
    [reply (mock-reply-capacity (& step.reply))]
    (when
      (or
        (>= (mock_steps.len (& script.steps)) 1024)
        (not (fixture-fits? (& step.preimage) max-preimage-bytes))
        (< reply 0)
        (>
          (+ preimage reply)
          (- (+ max-total-key-bytes 1) script.fixture-capacity)))
      (return (Failed ResourceLimit)))
    (mock_steps.push-ref! (&mut script.steps) step)
    (set!
      script.fixture-capacity
      (+ script.fixture-capacity (+ preimage reply)))
    Done))

;: The observer outlives the provider so lexical cleanup is observable.
(defstruct MockObserver
  (counts atomic.AtomicI64Buffer (:opaque)))

;: Counts of actual backend invocations observed by a test.
(defstruct MockCounts
  (enumerations i64)
  (signs i64)
  (closes i64))

;: Create an observer for backend dispatch and cleanup counts.
(define (mock-observer) : MockObserver
  (MockObserver (atomic.i64-buffer 3)))

;: Read the observed enumeration, signing and close counts.
(define (mock-counts [observer : (& MockObserver)]) : MockCounts
  (MockCounts
    (atomic.atomic-i64-load (& observer.counts) 0)
    (atomic.atomic-i64-load (& observer.counts) 1)
    (atomic.atomic-i64-load (& observer.counts) 2)))

;: Move-owned mock data and the next signing step index.
(defstruct MockContext
  (:lifetimes r)
  (observer (& r MockObserver) (:opaque))
  (script MockScript (:opaque))
  (step i64 (:opaque)))

;: Offer the scripted identities in order, then report the scripted status.
(define (mock-enumerate!
  [context : (&mut c (MockContext r))]
  [sink : (&mut (IdentitySink ctl cancel-life))]) : Status
  (atomic.atomic-i64-add! (& context.observer.counts) 0 1)
  (let
    [offers : (& c (Slice MockIdentity))
      (mock_identities.view (& context.script.offers))]
    [index : i64 0]
    (while (< index (length offers))
      (match (offer-mock-identity! sink (& (array-ref offers index)))
        [(Failed why) (return (Failed (copy-failure (& why))))]
        [(Done) unit])
      (set! index (+ index 1))))
  (copy-status (& context.script.enumeration-end)))

;: Forward one mock fixture through the common identity sink.
(define (offer-mock-identity!
  [sink : (&mut (IdentitySink ctl cancel-life))]
  [identity : (& MockIdentity)]) : Status
  (admit-identity!
    sink
    identity.source
    (buf.as-bytes (& identity.blob))
    (copy-algorithms (& identity.algorithms))))

;: Compare the complete byte sequence, including length and interior zeros.
(define (same-preimage? [left : (& bytes)] [right : (& bytes)]) : bool
  (let
    [n (buf.bytes-length left)]
    [index : i64 0]
    (unless (= n (buf.bytes-length right)) (return false))
    (while (< index n)
      (unless
        (= (buf.bytes-ref left index) (buf.bytes-ref right index))
        (return false))
      (set! index (+ index 1)))
    true))

;: Feed scripted output through the common bounded signature sink.
(define (mock-reply!
  [sink : (&mut (SignSink ctl cancel-life))]
  [reply : (& MockReply)]) : Status
  (match reply
    [(Reject why) (Failed (copy-failure (& why)))]
    [(Reply algorithm bytes)
      (admit-signature!
        sink
        (copy-algorithm (& algorithm))
        (buf.as-bytes bytes))]
    [(ReplyThenFail algorithm bytes why)
      (match (admit-signature!
        sink
        (copy-algorithm (& algorithm))
        (buf.as-bytes bytes))
        [(Failed error) (Failed error)]
        [(Done) (Failed (copy-failure (& why)))])]
    [(ReplyTwice algorithm bytes)
      (let
        [_ignored-status
          (admit-signature!
            sink
            (copy-algorithm (& algorithm))
            (buf.as-bytes bytes))]
        unit)
      (let
        [_ignored-status
          (admit-signature!
            sink
            (copy-algorithm (& algorithm))
            (buf.as-bytes bytes))]
        unit)
      Done]))

;: Check the scripted selection and exact bytes with cooperative work charges.
(define (mock-step!
  [step : (& MockStep)]
  [source : i64]
  [algorithm : SignatureAlgorithm]
  [preimage : (& input bytes)]
  [sink : (&mut (SignSink ctl cancel-life))]) : Status
  (when
    (match step.timing
      [(CancelAtCheckpoint) true]
      [_ false])
    (cancel! sink.admission.control.cancel))
  (match (signing-checkpoint! sink step.work)
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (match (signing-checkpoint! sink (buf.bytes-length preimage))
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (unless
    (and
      (= step.source source)
      (= (algorithm-index (& step.algorithm)) (algorithm-index (& algorithm)))
      (same-preimage? (buf.as-bytes (& step.preimage)) preimage))
    (return (Failed Corrupt)))
  (let
    [status (mock-reply! sink (& step.reply))]
    (when
      (match step.timing
        [(CancelAfterOutput) true]
        [_ false])
      (cancel! sink.admission.control.cancel))
    status))

;: Consume the next scripted step after a verified driver dispatch.
(define (mock-sign!
  [context : (&mut c (MockContext r))]
  [source : i64]
  [algorithm : SignatureAlgorithm]
  [preimage : (& input bytes)]
  [sink : (&mut (SignSink ctl cancel-life))]) : Status
  (atomic.atomic-i64-add! (& context.observer.counts) 1 1)
  (let
    [index context.step]
    (when
      (>= index (mock_steps.len (& context.script.steps)))
      (return (Failed Refused)))
    (set! context.step (+ index 1))
    (let
      [steps : (& c (Slice MockStep))
        (mock_steps.view (& context.script.steps))]
      (mock-step! (& (array-ref steps index)) source algorithm preimage sink))))

;: Record the mock close and return its configured redacted status.
(define (mock-close! [context : (&mut (MockContext r))]) : Status
  (atomic.atomic-i64-add! (& context.observer.counts) 2 1)
  (copy-status (& context.script.close-result)))

;: Track the enumerate-once lifecycle independently of remaining call budget.
(defenum Phase
  (Created)
  (Enumerated)
  (Closed))

;: Common lifecycle and token validation facts for every typed registration.
(defstruct ProviderState
  (limits Limits (:opaque))
  (instance i64 (:opaque))
  (generation i64 (:opaque))
  (phase Phase (:opaque))
  (calls-left i64 (:opaque))
  (snapshot Snapshot (:opaque)))

;: Return initialized provider state or a redacted construction failure.
(defenum StateResult
  (:must-use)
  (StateReady ProviderState)
  (StateFailed Failure))

;: Protect the monotonic instance counter from external mutation.
(defstruct InstanceSequence
  (:opaque)
  (last i64))

;: Process-wide storage for the non-reusing provider instance sequence.
(define instance-sequence : InstanceSequence
  (InstanceSequence 0))

;: Advance a nonnegative sequence, reserving zero for exhaustion.
(define (next-instance [current : i64]) : i64
  (if (= current 9223372036854775807)
    0
    (+ current 1)))

;: Reserve a provider instance number with bounded retries under contention.
;: Zero indicates exhaustion or contention beyond the retry budget.
(define (allocate-instance!) : i64
  (let
    [attempt : i64 0]
    (while (< attempt 32)
      (let
        [current
          (unsafe
            (atomic-load (ptr-addr-of instance-sequence.last)))]
        [next (next-instance current)]
        (when (= next 0) (return 0))
        (when
          (=
            current
            (unsafe
              (atomic-cas! (ptr-addr-of instance-sequence.last) current next)))
          (return next)))
      (set! attempt (+ attempt 1)))
    0))

;: Initialize a fresh provider before transferring control to the backend.
(define (new-provider-state [lim : Limits]) : StateResult
  (unless (limits-valid? (& lim)) (return (StateFailed ResourceLimit)))
  (let
    [instance (allocate-instance!)]
    (when (= instance 0) (return (StateFailed ResourceLimit)))
    (StateReady
      (ProviderState lim instance 1 Created lim.calls (new-snapshot 0)))))

;: Invalidate all token copies before invoking a backend's close hook.
(define (retire-state! [state : (&mut ProviderState)]) : bool
  (when (= state.generation 0) (return false))
  (set! state.generation 0)
  (set! state.phase Closed)
  (set! state.snapshot.count 0)
  true)

;: Check cancellation, deadline and budgets before spending one backend call.
(define (charge-dispatch!
  [state : (&mut ProviderState)]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (match (checkpoint! control 1)
    [(Failed why) (return (Failed why))]
    [(Done) unit])
  (when (= state.calls-left 0) (return (Failed ResourceLimit)))
  (set! state.calls-left (- state.calls-left 1))
  Done)

;: Keep the opaque sink exclusively accessible through a borrowed handle.
(defstruct EnumerationCall
  (:lifetimes ctl cancel-life)
  (sink (IdentitySink ctl cancel-life) (:opaque)))

;: Indicate whether to enumerate, skip dispatch or close after preflight failure.
(defenum EnumerationStart
  (:lifetimes ctl cancel-life)
  (:must-use)
  (Enumerate (EnumerationCall ctl cancel-life))
  (SkipEnumeration Failure)
  (AbortEnumeration Failure))

;: Validate the lifecycle and charge before allocating a provisional snapshot.
(define (begin-enumeration!
  [state : (&mut ProviderState)]
  [control : (&mut ctl (CallControl cancel-life))]) : (EnumerationStart
    ctl
    cancel-life)
  (match state.phase
    [(Created) unit]
    [(Enumerated) (return (SkipEnumeration InvalidState))]
    [(Closed) (return (SkipEnumeration Stale))])
  (match (charge-dispatch! state control)
    [(Failed why) (return (AbortEnumeration why))]
    [(Done) unit])
  (match (checkpoint! control state.limits.identities)
    [(Failed why) (return (AbortEnumeration why))]
    [(Done) unit])
  (Enumerate
    (EnumerationCall
      (IdentitySink
        (Admission control Done)
        (new-snapshot state.limits.identities)
        (copy-limits (& state.limits))
        state.instance
        state.generation
        0
        0))))

;: Borrow the provisional identity sink for the enumeration callback.
(define (enumeration-sink [call : (&mut s (EnumerationCall ctl cancel-life))]) : (&mut
    s
    (IdentitySink ctl cancel-life))
  (&mut call.sink))

;: Publish the snapshot only when the callback and all admissions succeeded.
(define (finish-enumeration!
  [state : (&mut ProviderState)]
  [call : (EnumerationCall ctl cancel-life)]
  [callback : Status]) : Status
  (match (enumeration-checkpoint! (&mut call.sink) 0)
    [(Failed why) (return (Failed why))]
    [(Done) unit])
  (match callback
    [(Failed why) (return (Failed why))]
    [(Done) unit])
  (set! state.snapshot call.sink.snapshot)
  (set! state.phase Enumerated)
  Done)

;: Borrow the frozen ordered public snapshot.
(define (identity-state-view [state : (& p ProviderState)]) : (&
    p
    (Slice Identity))
  (snapshot-view (& state.snapshot)))

;: Compare every logical token component with the retained identity.
(define (check-token? [token : IdentityToken] [identity : (& Identity)]) : bool
  (and
    (= token.instance identity.token.instance)
    (= token.generation identity.token.generation)
    (= token.slot identity.token.slot)
    (= token.serial identity.token.serial)))

;: Whether a backend failure invalidates the provider's live snapshot.
(define (terminal? [why : (& Failure)]) : bool
  (match why
    [(or (Canceled) (Deadline) (Corrupt) (Stale)) true]
    [_ false]))

;: Validated private backend identity number and exact signature width.
(defenum Selection
  (:must-use)
  (Selected i64 i64)
  (FailedSelection Failure))

;: Resolve a live token and selected algorithm before backend dispatch.
(define (sign-selection
  [state : (& s ProviderState)]
  [token : IdentityToken]
  [algorithm : SignatureAlgorithm]) : Selection
  (unless
    (and
      (= token.instance state.instance)
      (= token.generation state.generation)
      (>= token.slot 0)
      (< token.slot state.snapshot.count))
    (return (FailedSelection Stale)))
  (let
    [items : (& s (Slice Identity)) (snapshot-view (& state.snapshot))]
    [identity : (& s Identity) (& (array-ref items token.slot))]
    (unless (check-token? token identity) (return (FailedSelection Stale)))
    (unless
      (supports? (& identity.algorithms) algorithm)
      (return (FailedSelection Unsupported)))
    (Selected identity.source identity.width)))

;: Keep signature admission and its borrow of the budget together until completion.
(defstruct SigningCall
  (:lifetimes ctl cancel-life)
  (sink (SignSink ctl cancel-life) (:opaque))
  (algorithm SignatureAlgorithm (:opaque)))

;: Indicate whether to sign, skip dispatch or close after preflight failure.
(defenum SigningStart
  (:lifetimes ctl cancel-life)
  (:must-use)
  (Sign i64 (SigningCall ctl cancel-life))
  (SkipSigning Failure)
  (AbortSigning Failure))

;: Resolve the live token and charge for one bounded signing dispatch.
(define (begin-signing!
  [state : (&mut ProviderState)]
  [token : IdentityToken]
  [algorithm : SignatureAlgorithm]
  [length : i64]
  [control : (&mut ctl (CallControl cancel-life))]) : (SigningStart
    ctl
    cancel-life)
  (match state.phase
    [(Created) (return (SkipSigning InvalidState))]
    [(Closed) (return (SkipSigning Stale))]
    [(Enumerated) unit])
  (match (checkpoint! control 0)
    [(Failed why)
      (return
        (if (terminal? (& why))
          (AbortSigning why)
          (SkipSigning why)))]
    [(Done) unit])
  (match (sign-selection state token algorithm)
    [(FailedSelection why) (SkipSigning why)]
    [(Selected source width)
      (when
        (or
          (> width state.limits.signature-bytes)
          (> length state.limits.preimage-bytes))
        (return (SkipSigning ResourceLimit)))
      (match (charge-dispatch! state control)
        [(Failed why)
          (if (terminal? (& why))
            (AbortSigning why)
            (SkipSigning why))]
        [(Done)
          (Sign
            source
            (SigningCall
              (SignSink
                (Admission control Done)
                (algorithm-index (& algorithm))
                width
                false
                Empty)
              algorithm))])]))

;: Borrow the signature sink for the signing callback.
(define (signing-sink [call : (&mut s (SigningCall ctl cancel-life))]) : (&mut
    s
    (SignSink ctl cancel-life))
  (&mut call.sink))

;: Whether the backend asked to retire after the current signing operation.
(define (signing-retired? [call : (& (SigningCall ctl cancel-life))]) : bool
  call.sink.retire)

;: Check the callback and caller control again before releasing any signature.
(define (finish-signing!
  [call : (SigningCall ctl cancel-life)]
  [callback : Status]) : SignResult
  (let
    [status
      (match (signing-checkpoint! (&mut call.sink) 0)
        [(Failed why) (Failed why)]
        [(Done)
          (match callback
            [(Done)
              (if call.sink.retire
                (Failed Stale)
                Done)]
            [(Failed why) (Failed why)])])]
    (match call.sink.draft
      [(Empty)
        (match status
          [(Failed why) (SignFailed why)]
          [(Done) (SignFailed Corrupt)])]
      [(Candidate data parsed)
        (match status
          [(Failed why)
            (wipe-encoded-signature data)
            (SignFailed why)]
          [(Done) (Signed (Signature call.algorithm data parsed))])])))

;: Emit a typed provider for the context supplied by a backend module.
;: The context type is written using the generated module's `adapter` alias
;: and may name the lifetimes it borrows from its environment. Choose a distinct
;: dotted module name and instantiate the registration in one source module.
;: For example:
;: `(import (credentials.backend backend_module (adapter.Context r)
;:     adapter.enumerate! adapter.sign! adapter.close! example.provider) as provider)`
;: The hooks are statically checked at dispatch. `provider.open` consumes
;: the context, including when registration fails. Its resources are released
;: by the close hook. The context itself must be a regular aggregate without
;: compiler-managed cleanup fields.
(defmacro (backend
  [adapter-module : Expr]
  [context-type : Expr]
  [enumerate-hook : Expr]
  [sign-hook : Expr]
  [close-hook : Expr]
  [name : Expr]) : Module
  (let
    [lifetimes
      (match context-type
        [(comptime.Expr.Call _ args) args]
        [_ (comptime.expr-list-empty)])]
    [borrowed? (> (comptime.expr-list-length lifetimes) 0)]
    [metadata
      (if borrowed?
        (comptime.expr-list-cons
          `(:lifetimes ,@lifetimes)
          (comptime.expr-list-empty))
        (comptime.expr-list-empty))]
    [backend-type
      (if borrowed?
        `(Backend ,@lifetimes)
        `Backend)]
    [provider-type
      (if borrowed?
        `(Provider ,@lifetimes)
        `Provider)]
    [result-type
      (if borrowed?
        `(OpenResult ,@lifetimes)
        `OpenResult)]
    `(begin
      (module ,name)
      (import stdlib.ssh_credentials as credentials)
      (import stdlib.byte_buf as buf)
      (import ,adapter-module as adapter)
      (defstruct Backend
        ,@metadata
        (context ,context-type (:opaque))
        (state credentials.ProviderState (:opaque)))
      (defstruct Provider
        ,@metadata
        (:cleanup release-provider)
        (backend ,backend-type (:opaque) (:cleanup dispose-backend)))
      (defenum OpenResult
        ,@metadata
        (:cleanup drop-open-result)
        (Opened ,provider-type (:owned))
        (OpenFailed credentials.Failure))
      (define (open [context : ,context-type] [lim : credentials.Limits]) : ,result-type
        (match (credentials.new-provider-state lim)
          [(StateReady state) (Opened (Provider (Backend context state)))]
          [(StateFailed why)
            (let
              [_closed (,close-hook (&mut context))]
              unit)
            (OpenFailed why)]))
      (define (close-backend! [backend : (&mut ,backend-type)]) : credentials.Status
        (if (credentials.retire-state! (&mut backend.state))
          (,close-hook (&mut backend.context))
          (Failed Stale)))
      (define (dispose-backend [backend : ,backend-type]) : unit
        (close-backend! (&mut backend))
        unit)
      (define (close! [provider : (&mut p ,provider-type)]) : credentials.Status
        (close-backend! (&mut provider.backend)))
      (define (enumerate!
        [provider : (&mut p ,provider-type)]
        [control : (&mut ctl (credentials.CallControl cancel-life))]) : credentials.Status
        (match (credentials.begin-enumeration!
          (&mut provider.backend.state)
          control)
          [(SkipEnumeration why) (Failed why)]
          [(AbortEnumeration why)
            (close! provider)
            (Failed why)]
          [(Enumerate call)
            (let
              [callback
                (,enumerate-hook
                  (&mut provider.backend.context)
                  (credentials.enumeration-sink (&mut call)))]
              [status
                (credentials.finish-enumeration!
                  (&mut provider.backend.state)
                  call
                  callback)]
              (match (& status)
                [(Failed _) (close! provider)]
                [(Done) credentials.Status.Done])
              status)]))
      (define (identity-view [provider : (& p ,provider-type)]) : (&
          p
          (Slice credentials.Identity))
        (credentials.identity-state-view (& provider.backend.state)))
      (define (sign!
        [provider : (&mut p ,provider-type)]
        [token : credentials.IdentityToken]
        [algorithm : credentials.SignatureAlgorithm]
        [preimage : (& input bytes)]
        [control : (&mut ctl (credentials.CallControl cancel-life))]) : credentials.SignResult
        (match (credentials.begin-signing!
          (&mut provider.backend.state)
          token
          algorithm
          (buf.bytes-length preimage)
          control)
          [(SkipSigning why) (SignFailed why)]
          [(AbortSigning why)
            (close! provider)
            (SignFailed why)]
          [(Sign source call)
            (let
              [callback
                (,sign-hook
                  (&mut provider.backend.context)
                  source
                  algorithm
                  preimage
                  (credentials.signing-sink (&mut call)))]
              [retire (credentials.signing-retired? (& call))]
              [result (credentials.finish-signing! call callback)]
              (match (& result)
                [(SignFailed why)
                  (when
                    (or retire (credentials.terminal? (& why)))
                    (let
                      [_closed (close! provider)]
                      unit))]
                [_ unit])
              result)])))))

;: Move the script into a context for the mock's typed registration.
(define (mock-context [script : MockScript] [observer : (& r MockObserver)]) : (MockContext
    r)
  (MockContext observer script 0))

(import (backend
  stdlib.ssh_credentials
  (adapter.MockContext r)
  adapter.mock-enumerate!
  adapter.mock-sign!
  adapter.mock-close!
  stdlib.ssh_credentials.inline_mock_backend) as mock)

(test
  credential-token-validation
  (let
    [observer (mock-observer)]
    [cancel (cancellation)]
    [control (call-control (& cancel) 9223372036854775807 4096)]
    [script (mock-script Done Done)]
    [public (buf.from-string "12345678901234567890123456789012")]
    [empty (buf.with-capacity 0)]
    (match (key.encode-ed25519
      (buf.as-bytes (& public))
      (& (wire.default-limits)))
      [(Bytes data)
        (match (mock-add-identity!
          (&mut script)
          (MockIdentity 0 data (One Ed25519)))
          [(Done) unit]
          [_ (io.panic "credential token conformance")])]
      [_ (io.panic "credential token conformance")])
    (match (mock.open (mock-context script (& observer)) (default-limits))
      [(Opened owner)
        (with
          ([provider owner mock.release-provider])
          (match (mock.enumerate! (&mut provider) (&mut control))
            [(Done) unit]
            [_ (io.panic "credential token conformance")])
          (let
            [instance
              (array-ref (mock.identity-view (& provider)) 0).token.instance]
            [bad
              (array
                (IdentityToken instance 0 0 1)
                (IdentityToken instance 2 0 1)
                (IdentityToken instance 1 -1 1)
                (IdentityToken instance 1 1 1)
                (IdentityToken instance 1 0 2))]
            [index : i64 0]
            (while (< index (length bad))
              (match (mock.sign!
                (&mut provider)
                (array-ref bad index)
                Ed25519
                (buf.as-bytes (& empty))
                (&mut control))
                [(SignFailed (Stale)) unit]
                [(Signed signature)
                  (wipe-signature signature)
                  (io.panic "invalid token reached signing")]
                [(SignFailed _)
                  (io.panic "invalid token produced the wrong failure")])
              (set! index (+ index 1)))))]
      [_ (io.panic "credential token conformance")])
    (let
      [counts (mock-counts (& observer))]
      (unless
        (and (= counts.signs 0) (= counts.closes 1))
        (io.panic "credential token conformance")))))

(test
  credential-instance-exhaustion
  (unless
    (and
      (= (next-instance 9223372036854775806) 9223372036854775807)
      (= (next-instance 9223372036854775807) 0))
    (io.panic "credential token conformance")))