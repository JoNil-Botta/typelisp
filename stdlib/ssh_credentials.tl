;# Bounded public-key credential providers. The driver owns the frozen identity
;# snapshot, the call budget and all accepted output. Backends own their context
;# and offer borrowed data through admission functions. The caller constructs
;# the full signing preimage and owns cancellation policy and the deadline.
(import stdlib.atomic)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as memory)
(import stdlib.io)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_wire_core as wire)
(import stdlib.time)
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

;: Check nonnegative bounds and the maximum supported capacities.
(define (limits-valid? [lim : (& Limits)]) : bool
  (and
    (>= lim.identities 0)
    (<= lim.identities 256)
    (>= lim.blob-bytes 0)
    (<= lim.blob-bytes 262144)
    (>= lim.total-blob-bytes 0)
    (<= lim.total-blob-bytes 16777216)
    (>= lim.algorithms 0)
    (<= lim.algorithms 2)
    (>= lim.candidates 0)
    (<= lim.candidates 512)
    (>= lim.preimage-bytes 0)
    (<= lim.preimage-bytes 16777216)
    (>= lim.signature-bytes 0)
    (<= lim.signature-bytes 262144)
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

;: Cooperative checkpoint. Charge before bounded work, including any scans.
;: A noninterruptible backend operation must reserve its work before starting.
(define (checkpoint!
  [control : (&mut ctl (CallControl cancel-life))]
  [work : i64]) : Status
  (when
    (not (= (atomic.atomic-i64-load (& control.cancel.flag) 0) 0))
    (return (Failed Canceled)))
  (match (time.monotonic-ms)
    [(OkTimeMs now)
      (when (>= now control.deadline-ms) (return (Failed Deadline)))]
    [_ (return (Failed Unavailable))])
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
    [(Ed25519) "ssh-ed25519"]
    [(RsaSha256) "rsa-sha2-256"]
    [(RsaSha512) "rsa-sha2-512"]))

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

;: Driver-owned identity admission state and immutable capacity limits.
(defstruct IdentitySink
  (snapshot Snapshot (:opaque))
  (limits Limits (:opaque))
  (instance i64 (:opaque))
  (generation i64 (:opaque))
  (blob-bytes i64 (:opaque))
  (candidates i64 (:opaque))
  (status Status (:opaque)))

;: Admit one identity. Source is a backend-local logical identity number.
;: A duplicate source poisons the snapshot. An identical key from a different
;: source keeps its own slot and token. Limits apply before the blob is copied.
(define (offer-identity!
  [sink : (&mut s IdentitySink)]
  [control : (&mut ctl (CallControl cancel-life))]
  [source : i64]
  [blob : (& bytes)]
  [algorithms : Algorithms]) : Status
  (match sink.status
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (let
    [status (admit-identity! sink control source blob algorithms)]
    (set! sink.status status)
    status))

;: Validate budgets, source uniqueness and key compatibility before copying.
(define (admit-identity!
  [sink : (&mut s IdentitySink)]
  [control : (&mut ctl (CallControl cancel-life))]
  [source : i64]
  [blob : (& bytes)]
  [algorithms : Algorithms]) : Status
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
      (return (Failed ResourceLimit)))
    (match (checkpoint! control (+ count (+ length entries)))
      [(Failed why) (return (Failed (copy-failure (& why))))]
      [(Done) unit])
    (when (< source 0) (return (Failed Corrupt)))
    (let
      [items : (& s (Slice Identity)) (snapshot-view (& sink.snapshot))]
      [index : i64 0]
      (while (< index count)
        (when
          (= (array-ref items index).source source)
          (return (Failed Corrupt)))
        (set! index (+ index 1))))
    (let
      [wire-limits (wire.default-limits)]
      (match (key.key-blob blob (& (wire.SshSpan 0 length)) (& wire-limits))
        [(InvalidKey _) (Failed Corrupt)]
        [(Key parsed)
          (let
            [width : i64
              (match parsed.key
                [(Ed25519 _) 64]
                [(Rsa _ modulus) modulus.magnitude.count]
                [(OtherFormat _) (return (Failed Unsupported))])]
            [rsa
              (match parsed.key
                [(Rsa _ _) true]
                [_ false])]
            (unless
              (algorithms-valid? algorithms rsa)
              (return (Failed Corrupt)))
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

;: Consume an owned signature buffer and overwrite its live bytes.
(define (wipe-buffer [buffer : buf.ByteBuf]) : unit
  (memory.wipe! (buf.as-mut-bytes (&mut buffer))))

;: Owned, validated SSH signature. Release it after framing to wipe its bytes.
(defstruct Signature
  (:cleanup wipe-signature)
  (algorithm SignatureAlgorithm (:opaque))
  (data buf.ByteBuf (:opaque) (:cleanup wipe-buffer))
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
  (:cleanup drop-sign-result)
  (Signed Signature (:owned))
  (SignFailed Failure))

;: Track whether the callback emitted a bounded, validated candidate.
(defenum Draft
  (Empty)
  (Candidate buf.ByteBuf key.SignatureBlob))

;: Driver-owned admission state for at most one exact-width signature.
(defstruct SignSink
  (algorithm i64 (:opaque))
  (width i64 (:opaque))
  (status Status (:opaque))
  (draft Draft (:opaque)))

;: Admit a single signature of exactly the selected algorithm and key width.
;: The driver validates the bounded wire representation before it can escape.
(define (offer-signature!
  [sink : (&mut SignSink)]
  [control : (&mut ctl (CallControl cancel-life))]
  [algorithm : SignatureAlgorithm]
  [signature : (& bytes)]) : Status
  (match sink.status
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (let
    [status (admit-signature! sink control algorithm signature)]
    (set! sink.status status)
    status))

;: Check the selected algorithm, exact width and budget before encoding.
(define (admit-signature!
  [sink : (&mut SignSink)]
  [control : (&mut ctl (CallControl cancel-life))]
  [algorithm : SignatureAlgorithm]
  [signature : (& bytes)]) : Status
  (unless
    (match (& sink.draft)
      [(Empty) true]
      [_ false])
    (return (Failed Corrupt)))
  (let
    [length (buf.bytes-length signature)]
    (unless
      (and
        (= length sink.width)
        (= (algorithm-index (& algorithm)) sink.algorithm))
      (return (Failed Corrupt)))
    (match (checkpoint! control length)
      [(Failed why) (return (Failed (copy-failure (& why))))]
      [(Done) unit])
    (let
      [name (algorithm-name algorithm)]
      [wire-limits (wire.default-limits)]
      (match (key.encode-signature
        (buf.str-as-bytes (& name))
        signature
        (& wire-limits))
        [(BlobError _) (Failed Corrupt)]
        [(Bytes data)
          (match (key.signature-blob
            (buf.as-bytes (& data))
            (& (wire.SshSpan 0 data.len))
            (& wire-limits))
            [(InvalidSignature _)
              (wipe-buffer data)
              (Failed Corrupt)]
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
  (enumeration-end Status (:opaque))
  (close-result Status (:opaque)))

;: Build a script. Enumeration may fail after some successful offers.
(define (mock-script [enumeration-end : Status] [close-result : Status]) : MockScript
  (MockScript
    (mock_identities.new)
    (mock_steps.new)
    enumeration-end
    close-result))

;: Move a prebuilt fixture into the ordered identity script.
(define (mock-add-identity!
  [script : (&mut MockScript)]
  [identity : MockIdentity]) : Status
  (when
    (>= (mock_identities.len (& script.offers)) 257)
    (return (Failed ResourceLimit)))
  (mock_identities.push-ref! (&mut script.offers) identity)
  Done)

;: Move a prebuilt signing step into the mock's bounded script.
(define (mock-add-step! [script : (&mut MockScript)] [step : MockStep]) : Status
  (when
    (>= (mock_steps.len (& script.steps)) 1024)
    (return (Failed ResourceLimit)))
  (mock_steps.push-ref! (&mut script.steps) step)
  Done)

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
  [sink : (&mut IdentitySink)]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (atomic.atomic-i64-add! (& context.observer.counts) 0 1)
  (let
    [offers : (& c (Slice MockIdentity))
      (mock_identities.view (& context.script.offers))]
    [index : i64 0]
    (while (< index (length offers))
      (match (offer-mock-identity! sink control (& (array-ref offers index)))
        [(Failed why) (return (Failed (copy-failure (& why))))]
        [(Done) unit])
      (set! index (+ index 1))))
  (copy-status (& context.script.enumeration-end)))

;: Forward one mock fixture through the common identity sink.
(define (offer-mock-identity!
  [sink : (&mut IdentitySink)]
  [control : (&mut ctl (CallControl cancel-life))]
  [identity : (& MockIdentity)]) : Status
  (offer-identity!
    sink
    control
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
  [sink : (&mut SignSink)]
  [control : (&mut ctl (CallControl cancel-life))]
  [reply : (& MockReply)]) : Status
  (match reply
    [(Reject why) (Failed (copy-failure (& why)))]
    [(Reply algorithm bytes)
      (offer-signature!
        sink
        control
        (copy-algorithm (& algorithm))
        (buf.as-bytes bytes))]
    [(ReplyThenFail algorithm bytes why)
      (match (offer-signature!
        sink
        control
        (copy-algorithm (& algorithm))
        (buf.as-bytes bytes))
        [(Failed error) (Failed error)]
        [(Done) (Failed (copy-failure (& why)))])]
    [(ReplyTwice algorithm bytes)
      (offer-signature!
        sink
        control
        (copy-algorithm (& algorithm))
        (buf.as-bytes bytes))
      (offer-signature!
        sink
        control
        (copy-algorithm (& algorithm))
        (buf.as-bytes bytes))]))

;: Check the scripted selection and exact bytes with cooperative work charges.
(define (mock-step!
  [step : (& MockStep)]
  [source : i64]
  [algorithm : SignatureAlgorithm]
  [preimage : (& input bytes)]
  [sink : (&mut SignSink)]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (when
    (match step.timing
      [(CancelAtCheckpoint) true]
      [_ false])
    (cancel! control.cancel))
  (match (checkpoint! control step.work)
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (match (checkpoint! control (buf.bytes-length preimage))
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (unless
    (and
      (= step.source source)
      (= (algorithm-index (& step.algorithm)) (algorithm-index (& algorithm)))
      (same-preimage? (buf.as-bytes (& step.preimage)) preimage))
    (return (Failed Corrupt)))
  (let
    [status (mock-reply! sink control (& step.reply))]
    (when
      (match step.timing
        [(CancelAfterOutput) true]
        [_ false])
      (cancel! control.cancel))
    status))

;: Consume the next scripted step after a verified driver dispatch.
(define (mock-sign!
  [context : (&mut c (MockContext r))]
  [source : i64]
  [algorithm : SignatureAlgorithm]
  [preimage : (& input bytes)]
  [sink : (&mut SignSink)]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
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
      (mock-step!
        (& (array-ref steps index))
        source
        algorithm
        preimage
        sink
        control))))

;: Record the mock close and return its configured redacted status.
(define (mock-close! [context : (&mut (MockContext r))]) : Status
  (atomic.atomic-i64-add! (& context.observer.counts) 2 1)
  (copy-status (& context.script.close-result)))

;: Typed operation table paired with one uniquely owned backend context.
;: Adding a backend extends this closed registration. The driver receives
;: the context by checked borrow for every call.
(defstruct BackendOps
  (:lifetimes r)
  (enumerate
    (->
      (&mut ctx (MockContext r))
      (&mut sink IdentitySink)
      (&mut ctl (CallControl cancel-life))
      Status)
    (:opaque))
  (sign
    (->
      (&mut ctx (MockContext r))
      i64
      SignatureAlgorithm
      (& input bytes)
      (&mut sink SignSink)
      (&mut ctl (CallControl cancel-life))
      Status)
    (:opaque))
  (close (-> (&mut ctx (MockContext r)) Status) (:opaque)))

;: Own a typed adapter context and its vetted operation table together.
(defstruct Backend
  (:lifetimes r)
  (context (MockContext r) (:opaque))
  (ops (BackendOps r) (:opaque)))

;: Invoke enumeration with temporary exclusive borrows of its sink and context.
(define (dispatch-enumerate!
  [backend : (&mut ctx (Backend r))]
  [output : (&mut sink IdentitySink)]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (backend.ops.enumerate (&mut backend.context) output control))

;: Invoke signing with a temporary immutable borrow of the exact preimage.
(define (dispatch-sign!
  [backend : (&mut ctx (Backend r))]
  [source : i64]
  [algorithm : SignatureAlgorithm]
  [preimage : (& input bytes)]
  [output : (&mut sink SignSink)]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (backend.ops.sign
    (&mut backend.context)
    source
    algorithm
    preimage
    output
    control))

;: Track the enumerate-once lifecycle independently of remaining call budget.
(defenum Phase
  (Created)
  (Enumerated)
  (Closed))

;: Keep the backend, lifecycle and token validation facts in one owner.
(defstruct ProviderState
  (:lifetimes r)
  (backend (Backend r) (:opaque))
  (limits Limits (:opaque))
  (instance i64 (:opaque))
  (generation i64 (:opaque))
  (phase Phase (:opaque))
  (calls-left i64 (:opaque))
  (snapshot Snapshot (:opaque)))

;: One serialized cleanup owner for one backend instance.
(defstruct Provider
  (:lifetimes r)
  (:cleanup release-provider)
  (state (ProviderState r) (:opaque) (:cleanup dispose-provider)))

;: Return the move-only provider owner or a redacted construction failure.
(defenum OpenResult
  (:lifetimes r)
  (:cleanup drop-open-result)
  (Opened (Provider r) (:owned))
  (OpenFailed Failure))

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

;: Move the script into a new mock adapter using the same lifecycle and
;: admission functions as other registrations.
(define (open-mock
  [script : MockScript]
  [observer : (& r MockObserver)]
  [lim : Limits]) : (OpenResult r)
  (unless (limits-valid? (& lim)) (return (OpenFailed ResourceLimit)))
  (let
    [instance (allocate-instance!)]
    (when (= instance 0) (return (OpenFailed ResourceLimit)))
    (Opened
      (Provider
        (ProviderState
          (Backend
            (MockContext observer script 0)
            (BackendOps mock-enumerate! mock-sign! mock-close!))
          lim
          instance
          1
          Created
          lim.calls
          (new-snapshot 0))))))

;: Poison the generation and invoke the backend close hook once.
(define (close-state! [state : (&mut ctx (ProviderState r))]) : Status
  (when (= state.generation 0) (return (Failed Stale)))
  ;; Invalidate all token copies before releasing backend resources.
  (set! state.generation 0)
  (set! state.phase Closed)
  (set! state.snapshot.count 0)
  (state.backend.ops.close (&mut state.backend.context)))

;: Lexical cleanup closes the provider and discards the close status.
(define (dispose-provider [state : (ProviderState r)]) : unit
  (close-state! (&mut state))
  unit)

;: Close once. A repeated close returns Stale, even if cleanup failed.
(define (close! [provider : (&mut (Provider r))]) : Status
  (close-state! (&mut provider.state)))

;: Check cancellation, deadline and budgets before spending one backend call.
(define (charge-dispatch!
  [state : (&mut ctx (ProviderState r))]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (match (checkpoint! control 1)
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (when (= state.calls-left 0) (return (Failed ResourceLimit)))
  (set! state.calls-left (- state.calls-left 1))
  Done)

;: Enumerate at most once. Failure closes the provider and publishes no
;: partial identities.
(define (enumerate!
  [provider : (&mut p (Provider r))]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (match provider.state.phase
    [(Created) unit]
    [(Enumerated) (return (Failed InvalidState))]
    [(Closed) (return (Failed Stale))])
  (let
    [status (enumerate-state! (&mut provider.state) control)]
    (when
      (match status
        [(Failed _) true]
        [_ false])
      (let
        [_closed (close! provider)]
        unit))
    status))

;: Build a provisional snapshot and publish it only on complete success.
(define (enumerate-state!
  [state : (&mut ctx (ProviderState r))]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (match (charge-dispatch! state control)
    [(Failed why) (return (Failed (copy-failure (& why))))]
    [(Done) unit])
  (match (checkpoint! control state.limits.identities)
    [(Failed why) (return (Failed why))]
    [(Done) unit])
  (let
    [sink
      (IdentitySink
        (new-snapshot state.limits.identities)
        (copy-limits (& state.limits))
        state.instance
        state.generation
        0
        0
        Done)]
    [callback (dispatch-enumerate! (&mut state.backend) (&mut sink) control)]
    (match (checkpoint! control 0)
      [(Failed why) (return (Failed (copy-failure (& why))))]
      [(Done) unit])
    (match sink.status
      [(Failed why) (return (Failed (copy-failure (& why))))]
      [(Done) unit])
    (match callback
      [(Failed why) (return (Failed (copy-failure (& why))))]
      [(Done) unit])
    (set! state.snapshot sink.snapshot)
    (set! state.phase Enumerated)
    Done))

;: Borrow the frozen ordered public snapshot. The borrow prevents concurrent
;: sign/close and the view is empty before enumeration and after close.
(define (identity-view [provider : (& p (Provider r))]) : (& p (Slice Identity))
  (snapshot-view (& provider.state.snapshot)))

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

;: Sign only the selected algorithm over the exact immutable caller view.
;: A late cancellation or deadline discards/wipes the candidate and closes
;: the provider. Refusal and unsupported algorithms leave the snapshot live.
(define (sign!
  [provider : (&mut (Provider r))]
  [token : IdentityToken]
  [algorithm : SignatureAlgorithm]
  [preimage : (& input bytes)]
  [control : (&mut ctl (CallControl cancel-life))]) : SignResult
  (match provider.state.phase
    [(Created) (return (SignFailed InvalidState))]
    [(Closed) (return (SignFailed Stale))]
    [(Enumerated) unit])
  (match (checkpoint! control 0)
    [(Failed why)
      (when
        (terminal? (& why))
        (let
          [_closed (close! provider)]
          unit))
      (return (SignFailed why))]
    [(Done) unit])
  (let
    [selection (sign-selection (& provider.state) token algorithm)]
    (match selection
      [(FailedSelection why) (SignFailed why)]
      [(Selected source width)
        (let
          [result
            (sign-state!
              (&mut provider.state)
              source
              width
              algorithm
              preimage
              control)]
          (match (& result)
            [(SignFailed why)
              (when
                (terminal? (& why))
                (let
                  [_closed (close! provider)]
                  unit))]
            [_ unit])
          result)])))

;: Validated private backend identity number and exact signature width.
(defenum Selection
  (Selected i64 i64)
  (FailedSelection Failure))

;: Resolve a live token and selected algorithm before backend dispatch.
(define (sign-selection
  [state : (& s (ProviderState r))]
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

;: Run the admitted signing operation and wipe unusable output.
(define (sign-state!
  [state : (&mut ctx (ProviderState r))]
  [source : i64]
  [width : i64]
  [algorithm : SignatureAlgorithm]
  [preimage : (& input bytes)]
  [control : (&mut ctl (CallControl cancel-life))]) : SignResult
  (when
    (or
      (> width state.limits.signature-bytes)
      (> (buf.bytes-length preimage) state.limits.preimage-bytes))
    (return (SignFailed ResourceLimit)))
  (match (charge-dispatch! state control)
    [(Failed why) (return (SignFailed (copy-failure (& why))))]
    [(Done) unit])
  (let
    [sink (SignSink (algorithm-index (& algorithm)) width Done Empty)]
    [callback
      (dispatch-sign!
        (&mut state.backend)
        source
        algorithm
        preimage
        (&mut sink)
        control)]
    [status (sign-completion! (& sink) callback control)]
    (match sink.draft
      [(Empty)
        (match status
          [(Failed why) (SignFailed why)]
          [(Done) (SignFailed Corrupt)])]
      [(Candidate data parsed)
        (match status
          [(Failed why)
            (wipe-buffer data)
            (SignFailed why)]
          [(Done) (Signed (Signature algorithm data parsed))])])))

;: Check the deadline, cancellation and sink result before accepting output.
(define (sign-completion!
  [sink : (& SignSink)]
  [callback : Status]
  [control : (&mut ctl (CallControl cancel-life))]) : Status
  (match (checkpoint! control 0)
    [(Failed why) (return (Failed why))]
    [(Done) unit])
  (match sink.status
    [(Failed why) (Failed (copy-failure (& why)))]
    [(Done) callback]))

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
    (match (open-mock script (& observer) (default-limits))
      [(Opened owner)
        (with
          ([provider owner release-provider])
          (match (enumerate! (&mut provider) (&mut control))
            [(Done) unit]
            [_ (io.panic "credential token conformance")])
          (let
            [instance provider.state.instance]
            [bad
              (array
                (IdentityToken instance 0 0 1)
                (IdentityToken instance 2 0 1)
                (IdentityToken instance 1 -1 1)
                (IdentityToken instance 1 1 1)
                (IdentityToken instance 1 0 2))]
            [index : i64 0]
            (while (< index (length bad))
              (match (sign!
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