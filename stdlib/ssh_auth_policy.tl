;# Bounded SSH client public-key userauth policy (RFC 4252, 8308, and 8332).
;# The transport adapter supplies complete, validated semantic messages and
;# retains the full extension snapshot identified by each generation. The
;# identity adapter supplies canonical public blobs and checked key metadata.
;# Feed actions back through the local commands after enumeration, signing,
;# and actual signed-request send. All timestamps use one monotonic clock.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)

;: The only v1 request/signature algorithms. RSA key format is independent.
(defenum Algorithm
  (Ed25519)
  (RsaSha512)
  (RsaSha256))

;: Checked public format. RSA width is the unsigned modulus width in bytes.
(defenum KeyFormat
  (Ed25519Key)
  (RsaKey i64))

;: One to three distinct algorithms in preference order. Only the live prefix is used.
(defstruct AlgorithmOrder
  (entries (Array Algorithm 3))
  (count i64))

;: The default local preference within each identity.
(define (default-order) : AlgorithmOrder
  (AlgorithmOrder (array (Ed25519) (RsaSha512) (RsaSha256)) 3))

;: A provider-local logical identifier. Instance and generation are nonzero.
;: Its components confer no authority.
(defstruct IdentityToken
  (instance u64)
  (generation u64)
  (slot u64))

;: A semantic identity from the provider adapter. Blob framing and modulus
;: validation are required before handoff. The policy checks the fact bounds
;: and the format/algorithm pairing before copying any live bytes.
(defstruct Identity
  (token IdentityToken)
  (format KeyFormat)
  (blob buf.ByteBuf)
  (algorithms AlgorithmOrder))

;: Project only the supported names from the validated transport name-list.
;: An advertised list with no supported names differs from omission.
(defenum ServerAlgorithms
  (Unadvertised)
  (Advertised bool bool bool))

;: Complete replacement of the auth-facing extension projection.
;: The transport owns the full snapshot for the given generation.
(defstruct Extensions
  (generation u64)
  (algorithms ServerAlgorithms))

;: The transport identifies the initial post-NEWKEYS slot or the one later slot.
(defenum ExtensionTiming
  (BeforeSuccess)
  (InAuth)
  (AfterInitialNewKeys))

;: Caller bounds. Candidate slots bound enumeration before deduplication.
;: Work covers messages, scans, byte validation, comparisons, and copies.
(defstruct Limits
  (user-bytes i64)
  (identities i64)
  (blob-bytes i64)
  (total-blob-bytes i64)
  (candidates i64)
  (attempts i64)
  (provider-actions i64)
  (replacements i64)
  (work i64)
  (methods i64)
  (banners i64)
  (banner-bytes i64)
  (banner-lines i64))

;: Default per-exchange bounds. Time is supplied separately by the caller.
(define (default-limits) : Limits
  (Limits 256 32 4096 65536 64 16 17 1 8000000 128 8 32768 256))

;: Deadline is exclusive, in the same units as the monotonic event times.
;: Only an explicit refusal policy permits a retry after provider refusal.
(defstruct Config
  (user String)
  (order AlgorithmOrder)
  (limits Limits)
  (deadline i64)
  (retry-refusal bool))

;: Redacted outcomes from an external identity or signing operation.
(defenum ProviderError
  (Unsupported)
  (Refused)
  (Unavailable)
  (Locked)
  (Stale)
  (InvalidState)
  (ProviderResource)
  (ProviderDeadline)
  (InternalCorrupt)
  (ProviderCanceled))

;: Success means the adapter has checked and retained the provider signature.
(defenum ProviderOutcome
  (SignatureReady)
  (SigningFailed ProviderError))

;: Continuation list projected by the wire adapter after grammar validation.
(defstruct Methods
  (count i64)
  (publickey bool))

;: Receive only the decoded semantic event. An incomplete message, or method
;: message 60 decoded outside the probe context, is InvalidMessage.
(defenum PeerEvent
  (:lifetimes input)
  (ServiceAccepted (& input str))
  (ServiceRejected)
  (PublicKeyOk Algorithm (& input bytes))
  (Failure Methods bool)
  (Success)
  (Extension ExtensionTiming Extensions)
  (Banner (& input str) (& input str))
  (TransportControl)
  (Disconnect)
  (TimedOut)
  (InvalidMessage))

;: Borrowed input to the one enumeration command for this exchange.
(defstruct IdentitySnapshot
  (:lifetimes input)
  (keys (& input (Slice Identity)) (:opaque)))

;: Wrap the live identity slice without allocating or taking ownership.
(define (identity-snapshot [keys : (& input (Slice Identity))]) : (IdentitySnapshot
    input)
  (IdentitySnapshot keys))

;: An attempt number correlates local acknowledgements with their action.
;: It starts at one and is unique within this exchange.
(defenum Command
  (:lifetimes input)
  (Start)
  (Identities (IdentitySnapshot input))
  (EnumerationFailed ProviderError)
  (ProviderCompleted i64 ProviderOutcome)
  (SignedRequestSent i64)
  (Tick)
  (Cancel))

;: Stable failure categories carry no peer text or identity data.
(defenum AuthError
  (InvalidConfiguration)
  (ServiceError)
  (InvalidIdentity)
  (NoIdentity)
  (NoCompatibleAlgorithm)
  (NoSupportedMethod)
  (AllCandidatesRefused)
  (AdditionalAuthenticationRequired)
  (ProviderFailed ProviderError)
  (PeerDisconnect)
  (Timeout)
  (Canceled)
  (ResourceExhausted)
  (ProtocolViolation))

;: Exact public fields for an unsigned probe, signing, or signed send.
;: The service field of each publickey request is always ssh-connection.
(defstruct Request
  (attempt i64)
  (user String)
  (token IdentityToken)
  (format KeyFormat)
  (algorithm Algorithm)
  (blob buf.ByteBuf))

;: Semantic success. The session adapter owns transport capability creation.
(defstruct Proof
  (attempt i64)
  (algorithm Algorithm)
  (extensions Extensions))

;: One ordered action per input. Stopped consumes no further work. A late
;: authentication packet may instead report a protocol/service error.
(defenum Action
  (Waiting)
  (RequestUserauthService)
  (EnumerateIdentities)
  (Probe Request)
  (Sign Request)
  (SendSignedRequest Request)
  (DeliverBanner String String)
  (Authenticated Proof)
  (Failed AuthError)
  (Stopped))

;: SSH service requested before authentication.
(define service-name : String
  "ssh-userauth")

;: SSH service requested within every publickey request.
(define destination-service : String
  "ssh-connection")

;: Unique spelling for each strong request and signature algorithm.
(define (algorithm-name [algorithm : Algorithm]) : String
  (match algorithm
    [(Ed25519) "ssh-ed25519"]
    [(RsaSha512) "rsa-sha2-512"]
    [(RsaSha256) "rsa-sha2-256"]))

;: Copy a strong algorithm out of borrowed state.
(define (copy-algorithm [algorithm : (& Algorithm)]) : Algorithm
  (match algorithm
    [(Ed25519) (Ed25519)]
    [(RsaSha512) (RsaSha512)]
    [(RsaSha256) (RsaSha256)]))

;: Tag for membership bookkeeping within the three supported algorithms.
(define (algorithm-bit [algorithm : Algorithm]) : i64
  (match algorithm
    [(Ed25519) 1]
    [(RsaSha512) 2]
    [(RsaSha256) 4]))

;: Return zero for an invalid order, otherwise its membership mask.
(define (order-mask [order : (& AlgorithmOrder)]) : i64
  (unless (and (>= order.count 1) (<= order.count 3)) (return 0))
  (let
    [mask : i64 0]
    (for [i (iterator.range 0 order.count)]
      (let
        [bit (algorithm-bit (array-ref order.entries i))]
        (when (!= (bit-and mask bit) 0) (return 0))
        (set! mask (bit-or mask bit))))
    mask))

;: Test one strong algorithm against the current server capability set.
(define (allowed? [server : (& ServerAlgorithms)] [algorithm : Algorithm]) : bool
  (match server
    [(Unadvertised) true]
    [(Advertised ed rsa512 rsa256)
      (match algorithm
        [(Ed25519) ed]
        [(RsaSha512) rsa512]
        [(RsaSha256) rsa256])]))

;: Copy the bounded projection for the authenticated handoff.
(define (copy-extensions [snapshot : (& Extensions)]) : Extensions
  (Extensions
    snapshot.generation
    (match (& snapshot.algorithms)
      [(Unadvertised) (Unadvertised)]
      [(Advertised ed rsa512 rsa256) (Advertised ed rsa512 rsa256)])))

;: One canonical public key and the algorithms already assigned to it.
(defstruct PublicKey
  (format KeyFormat)
  (blob buf.ByteBuf)
  (mask i64))

;: An immutable candidate apart from its permanent probe-attempt bit.
(defstruct Candidate
  (key-index i64)
  (token IdentityToken)
  (algorithm Algorithm)
  (attempted bool))

;: States at action boundaries.
(defenum Phase
  (Configured)
  (AwaitService)
  (AwaitIdentities)
  (AwaitProbe)
  (AwaitProvider)
  (AwaitSend)
  (AwaitSignedResponse)
  (AwaitImmediateSuccess)
  (Terminal))

;: Internal counters and retained public inputs for one exchange.
(defstruct Machine
  (config Config)
  (phase Phase)
  (extensions Extensions)
  (in-auth-extension bool)
  (public-keys (__tl_dyn-array PublicKey))
  (candidates (__tl_dyn-array Candidate))
  (count i64)
  (active i64)
  (attempts i64)
  (provider-actions i64)
  (replacements i64)
  (banners i64)
  (banner-bytes i64)
  (banner-lines i64)
  (work-left i64)
  (last-time i64))

;: One state machine, advanced exclusively with local commands or peer events.
(defstruct State
  (machine Machine (:opaque)))

;: Checked construction before any action can be emitted.
(defenum ConfigResult
  (:must-use)
  (ConfiguredAuth State)
  (ConfigError AuthError))

;: Hard bounds protect frame/allocation size even with a permissive caller.
(define (valid-limits? [l : (& Limits)]) : bool
  (and
    (> l.user-bytes 0)
    (<= l.user-bytes 4096)
    (> l.identities 0)
    (<= l.identities 256)
    (> l.blob-bytes 0)
    (<= l.blob-bytes 262144)
    (> l.total-blob-bytes 0)
    (<= l.total-blob-bytes 16777216)
    (> l.candidates 0)
    (<= l.candidates (* 2 l.identities))
    (> l.attempts 0)
    (<= l.attempts l.candidates)
    (> l.provider-actions 0)
    (<= l.provider-actions (+ 1 l.attempts))
    (>= l.replacements 0)
    (<= l.replacements 1)
    (> l.work 0)
    (> l.methods 0)
    (<= l.methods 262144)
    (>= l.banners 0)
    (<= l.banners 1024)
    (>= l.banner-bytes 0)
    (<= l.banner-bytes 1048576)
    (>= l.banner-lines 0)
    (<= l.banner-lines l.banner-bytes)))

;: Test UTF-8 without changing the original bytes.
(define (valid-text? [text : (& str)]) : bool
  (match (utf8.validate text)
    [(Valid) true]
    [_ false]))

;: Validate and freeze the user, limits, local order, and initial extensions.
;: In-auth replacement is enabled only by the validated transport negotiation.
(define (configure
  [config : Config]
  [extensions : Extensions]
  [in-auth-extension : bool]
  [now : i64]) : ConfigResult
  (let
    [n (string-length config.user)]
    (unless
      (and
        (valid-limits? (& config.limits))
        (> n 0)
        (<= n config.limits.user-bytes)
        (!= (order-mask (& config.order)) 0)
        (>= now 0)
        (> config.deadline now))
      (return (ConfigError (InvalidConfiguration))))
    (when (> n config.limits.work) (return (ConfigError (ResourceExhausted))))
    (unless
      (valid-text? (& config.user))
      (return (ConfigError (InvalidConfiguration))))
    (let
      [work (- config.limits.work n)]
      (ConfiguredAuth
        (State
          (Machine
            config
            (Configured)
            extensions
            in-auth-extension
            (__tl_make-array PublicKey 0)
            (__tl_make-array Candidate 0)
            0
            -1
            0
            0
            0
            0
            0
            0
            work
            now))))))

;: Release retained public data on every terminal transition.
(define (finish! [s : (&mut Machine)]) : unit
  (set! s.phase (Terminal))
  (set! s.active -1)
  (set! s.count 0)
  (set! s.config.user "")
  (set! s.public-keys (__tl_make-array PublicKey 0))
  (set! s.candidates (__tl_make-array Candidate 0)))

;: Finish with one stable error.
(define (fail! [s : (&mut Machine)] [why : AuthError]) : Action
  (finish! s)
  (Failed why))

;: Charge work before performing an operation.
(define (charge! [s : (&mut Machine)] [work : i64]) : bool
  (when (or (< work 0) (> work s.work-left)) (return false))
  (-= s.work-left work)
  true)

;: Keep a single monotonic deadline across all controls and retries.
(define (advance-clock! [s : (&mut Machine)] [now : i64]) : Action
  (cond
    [(< now s.last-time) (fail! s (ProtocolViolation))]
    [(>= now s.config.deadline) (fail! s (Timeout))]
    [(not (charge! s 1)) (fail! s (ResourceExhausted))]
    [else
      (set! s.last-time now)
      (Waiting)]))

;: Compare bounded public blobs byte-for-byte.
(define (same-bytes? [left : (& bytes)] [right : (& bytes)]) : bool
  (let
    [n (buf.bytes-length left)]
    (unless (= n (buf.bytes-length right)) (return false))
    (for [i (iterator.range 0 n)]
      (unless (= (buf.bytes-ref left i) (buf.bytes-ref right i)) (return false)))
    true))

;: Validate the format/algorithm relationship and the supplied width fact.
(define (valid-key? [format : (& KeyFormat)] [mask : i64] [size : i64]) : bool
  (match format
    [(Ed25519Key) (and (= mask 1) (= size 51))]
    [(RsaKey width)
      (and
        (!= mask 0)
        (= (bit-and mask 1) 0)
        (> width 0)
        (<= width (- size 20)))]))

;: Equal logical identity across one immutable provider snapshot.
(define (same-token? [left : (& IdentityToken)] [right : (& IdentityToken)]) : bool
  (and
    (= left.instance right.instance)
    (= left.generation right.generation)
    (= left.slot right.slot)))

;: Reject inconsistent metadata on repeated canonical blobs.
(define (same-format? [left : (& KeyFormat)] [right : (& KeyFormat)]) : bool
  (match left
    [(Ed25519Key)
      (match right
        [(Ed25519Key) true]
        [_ false])]
    [(RsaKey n)
      (match right
        [(RsaKey m) (= n m)]
        [_ false])]))

;: Copy the three logical token components without retaining a reference.
(define (copy-token [token : (& IdentityToken)]) : IdentityToken
  (IdentityToken token.instance token.generation token.slot))

;: Copy the checked semantic format and unsigned width.
(define (copy-format [format : (& KeyFormat)]) : KeyFormat
  (match format
    [(Ed25519Key) (Ed25519Key)]
    [(RsaKey n) (RsaKey n)]))

;: Copy the active request from retained storage, after charging for the copy.
(define (active-request [s : (& state Machine)]) : Request
  (let
    [entry (& (array-ref s.candidates s.active))]
    [key (& (array-ref s.public-keys entry.key-index))]
    (Request
      s.attempts
      (string.copy (& s.config.user))
      (copy-token (& entry.token))
      (copy-format (& key.format))
      (copy-algorithm (& entry.algorithm))
      (buf.from-bytes (buf.as-bytes (& key.blob))))))

;: Account for the public copy in an action before creating it.
(define (charge-request! [s : (&mut Machine)]) : bool
  (let
    [entry (array-ref s.candidates s.active)]
    [n (array-ref s.public-keys entry.key-index).blob.len]
    (charge! s (+ n (string-length s.config.user)))))

;: Find the first unattempted candidate eligible under the latest snapshot.
;: The immutable list keeps its local order even if a replacement admits an
;: earlier entry. A probe permanently burns exactly one tuple.
(define (probe-next! [s : (&mut Machine)] [exhausted : AuthError]) : Action
  (for [i (iterator.range 0 s.count)]
    (unless (charge! s 1) (return (fail! s (ResourceExhausted))))
    (let
      [entry (array-ref s.candidates i)]
      (when
        (and
          (not entry.attempted)
          (allowed? (& s.extensions.algorithms) entry.algorithm))
        (when
          (or
            (>= s.attempts s.config.limits.attempts)
            (>= s.provider-actions s.config.limits.provider-actions))
          (return (fail! s (ResourceExhausted))))
        (set! s.active i)
        (unless (charge-request! s) (return (fail! s (ResourceExhausted))))
        (set! (array-ref s.candidates i).attempted true)
        (+= s.attempts 1)
        (set! s.phase (AwaitProbe))
        (return (Probe (active-request s))))))
  (fail! s exhausted))

;: Validate the whole snapshot before allocating or emitting a probe.
;: Check token uniqueness independently of canonical public key reuse.
(define (install! [s : (&mut Machine)] [keys : (& keys (Slice Identity))]) : Action
  (let
    [n (length keys)]
    [order-count s.config.order.count]
    [policy (order-mask (& s.config.order))]
    [total : i64 0]
    [raw-count : i64 0]
    (when (= n 0) (return (fail! s (NoIdentity))))
    (when
      (> n s.config.limits.identities)
      (return (fail! s (ResourceExhausted))))
    (for [i (iterator.range 0 n)]
      (let
        [key : (& keys Identity) (& (array-ref keys i))]
        [size key.blob.len]
        [mask (order-mask (& key.algorithms))]
        (unless (charge! s 1) (return (fail! s (ResourceExhausted))))
        (unless
          (and
            (> size 0)
            (<= size (buf.capacity (& key.blob)))
            (!= key.token.instance 0)
            (!= key.token.generation 0)
            (valid-key? (& key.format) mask size))
          (return (fail! s (InvalidIdentity))))
        (when
          (or
            (> size s.config.limits.blob-bytes)
            (> size (- s.config.limits.total-blob-bytes total))
            (> key.algorithms.count (- s.config.limits.candidates raw-count)))
          (return (fail! s (ResourceExhausted))))
        (+= total size)
        (+= raw-count key.algorithms.count)))
    (for [i (iterator.range 0 n)]
      (let
        [token (& (array-ref keys i).token)]
        (for [j (iterator.range 0 i)]
          (unless (charge! s 1) (return (fail! s (ResourceExhausted))))
          (when
            (same-token? token (& (array-ref keys j).token))
            (return (fail! s (InvalidIdentity)))))))
    ;; Charge table initialization and local algorithm visits up front.
    (unless
      (charge! s (+ n raw-count (* order-count n)))
      (return (fail! s (ResourceExhausted))))
    (let
      [public-keys (__tl_make-array PublicKey n)]
      [entries (__tl_make-array Candidate raw-count)]
      [unique : i64 0]
      [count : i64 0]
      (for [i (iterator.range 0 n)]
        (let
          [key : (& keys Identity) (& (array-ref keys i))]
          [bytes : (& keys bytes) (buf.as-bytes (& key.blob))]
          [supported (bit-and policy (order-mask (& key.algorithms)))]
          [index unique]
          (for [j (iterator.range 0 unique)]
            (unless (charge! s 1) (return (fail! s (ResourceExhausted))))
            (let
              [earlier (& (array-ref public-keys j))]
              (when
                (= key.blob.len earlier.blob.len)
                (unless
                  (charge! s key.blob.len)
                  (return (fail! s (ResourceExhausted))))
                (when
                  (same-bytes? bytes (buf.as-bytes (& earlier.blob)))
                  (unless
                    (same-format? (& key.format) (& earlier.format))
                    (return (fail! s (InvalidIdentity))))
                  (set! index j)
                  (break)))))
          (when
            (= index unique)
            (unless
              (charge! s key.blob.len)
              (return (fail! s (ResourceExhausted))))
            (set!
              (array-ref public-keys index)
              (PublicKey (copy-format (& key.format)) (buf.from-bytes bytes) 0))
            (+= unique 1))
          ;; Append only newly supported tuples in provider/local preference order.
          (let
            [seen (array-ref public-keys index).mask]
            [mask (bit-and supported (bit-not seen))]
            (set! (array-ref public-keys index).mask (bit-or seen supported))
            (for [j (iterator.range 0 order-count)]
              (let
                [algorithm (array-ref s.config.order.entries j)]
                (when
                  (!= (bit-and mask (algorithm-bit algorithm)) 0)
                  (set!
                    (array-ref entries count)
                    (Candidate index (copy-token (& key.token)) algorithm false))
                  (+= count 1)))))))
      (set! s.public-keys public-keys)
      (set! s.candidates entries)
      (set! s.count count)
      (probe-next! s (NoCompatibleAlgorithm)))))

;: Accept only an exact echo of the frozen probe, then request one signature.
(define (pk-ok! [s : (&mut Machine)] [algorithm : Algorithm] [blob : (& bytes)]) : Action
  (unless
    (match s.phase
      [(AwaitProbe) true]
      [_ false])
    (return (fail! s (ProtocolViolation))))
  (let
    [entry (array-ref s.candidates s.active)]
    [size (array-ref s.public-keys entry.key-index).blob.len]
    (unless
      (and
        (= (algorithm-bit algorithm) (algorithm-bit entry.algorithm))
        (= (buf.bytes-length blob) size))
      (return (fail! s (ProtocolViolation))))
    (unless (charge! s size) (return (fail! s (ResourceExhausted))))
    (unless
      (same-bytes?
        blob
        (buf.as-bytes (& (array-ref s.public-keys entry.key-index).blob)))
      (return (fail! s (ProtocolViolation))))
    (unless
      (and
        (< s.provider-actions s.config.limits.provider-actions)
        (charge-request! s))
      (return (fail! s (ResourceExhausted))))
    (+= s.provider-actions 1)
    (set! s.phase (AwaitProvider))
    (Sign (active-request s))))

;: Handle exactly one provider result for the outstanding attempt.
(define (signed!
  [s : (&mut Machine)]
  [attempt : i64]
  [outcome : ProviderOutcome]) : Action
  (unless
    (and
      (= attempt s.attempts)
      (match s.phase
        [(AwaitProvider) true]
        [_ false]))
    (return (fail! s (ProtocolViolation))))
  (match outcome
    [(SignatureReady)
      (unless (charge-request! s) (return (fail! s (ResourceExhausted))))
      (set! s.phase (AwaitSend))
      (SendSignedRequest (active-request s))]
    [(SigningFailed error)
      (if (match error
        [(Unsupported) true]
        [(Refused) s.config.retry-refusal]
        [_ false])
        (probe-next! s (ProviderFailed error))
        (fail! s (ProviderFailed error)))]))

;: Keep one request outstanding until its legal peer response arrives.
(define (failure! [s : (&mut Machine)] [methods : Methods] [partial : bool]) : Action
  (unless
    (match s.phase
      [(or (AwaitProbe) (AwaitSignedResponse)) true]
      [_ false])
    (return (fail! s (ProtocolViolation))))
  (when
    (> methods.count s.config.limits.methods)
    (return (fail! s (ResourceExhausted))))
  (when
    (or (< methods.count 0) (and (= methods.count 0) methods.publickey))
    (return (fail! s (ProtocolViolation))))
  (cond
    [partial
      (match s.phase
        [(AwaitSignedResponse) (fail! s (AdditionalAuthenticationRequired))]
        [_ (fail! s (ProtocolViolation))])]
    [(not methods.publickey) (fail! s (NoSupportedMethod))]
    [else (probe-next! s (AllCandidatesRefused))]))

;: Replace the membership projection without changing the active request.
(define (extension!
  [s : (&mut Machine)]
  [timing : ExtensionTiming]
  [snapshot : Extensions]) : Action
  (unless
    (> snapshot.generation s.extensions.generation)
    (return (fail! s (ProtocolViolation))))
  (match timing
    [(AfterInitialNewKeys)
      (unless
        (and
          (= s.extensions.generation 0)
          (= snapshot.generation 1)
          (match s.phase
            [(or (Configured) (AwaitService)) true]
            [_ false]))
        (return (fail! s (ProtocolViolation))))
      (set! s.extensions snapshot)
      (return (Waiting))]
    [(BeforeSuccess)
      (unless
        (match s.phase
          [(AwaitSignedResponse) true]
          [_ false])
        (return (fail! s (ProtocolViolation))))]
    [(InAuth)
      (unless
        (and s.in-auth-extension (> s.attempts 0))
        (return (fail! s (ProtocolViolation))))])
  (unless (= s.replacements 0) (return (fail! s (ProtocolViolation))))
  (when
    (>= s.replacements s.config.limits.replacements)
    (return (fail! s (ResourceExhausted))))
  (+= s.replacements 1)
  (set! s.extensions snapshot)
  (when
    (match timing
      [(BeforeSuccess) true]
      [_ false])
    (set! s.phase (AwaitImmediateSuccess)))
  (Waiting))

;: A complete banner can be delivered during the userauth service only.
(define (banner!
  [s : (&mut Machine)]
  [text : (& text str)]
  [language : (& str)]) : Action
  (let
    [n (string-length text)]
    [lang (string-length language)]
    [left (- s.config.limits.banner-bytes s.banner-bytes)]
    (when
      (or (>= s.banners s.config.limits.banners) (> n left) (> lang (- left n)))
      (return (fail! s (ResourceExhausted))))
    (unless
      (charge! s (+ (* 3 n) (* 2 lang)))
      (return (fail! s (ResourceExhausted))))
    (unless
      (and (valid-text? text) (valid-text? language))
      (return (fail! s (ProtocolViolation))))
    (let
      [v : (& text bytes) (buf.str-as-bytes text)]
      [lines : i64
        (if (= n 0)
          0
          1)]
      [after-cr false]
      (for [i (iterator.range 0 n)]
        (let
          [b (cast (buf.bytes-ref v i) : i64)]
          (when (or (= b 13) (and (= b 10) (not after-cr))) (+= lines 1))
          (set! after-cr (= b 13))))
      (when
        (> lines (- s.config.limits.banner-lines s.banner-lines))
        (return (fail! s (ResourceExhausted))))
      (+= s.banners 1)
      (+= s.banner-bytes (+ n lang))
      (+= s.banner-lines lines)
      (DeliverBanner (string.copy text) (string.copy language)))))

;: The wire adapter may decode method-specific message 60 as PK_OK only
;: while a publickey probe is outstanding.
(define (awaiting-probe? [state : (& State)]) : bool
  (match state.machine.phase
    [(AwaitProbe) true]
    [_ false]))

;: Advance the exclusive planner with an explicit caller command.
(define (command!
  [state : (&mut state State)]
  [command : (Command input)]
  [now : i64]) : Action
  (let
    [s : (&mut state Machine) (&mut state.machine)]
    (when
      (match s.phase
        [(Terminal) true]
        [_ false])
      (return (Stopped)))
    (when
      (match command
        [(Cancel) true]
        [_ false])
      (return (fail! s (Canceled))))
    (match (advance-clock! s now)
      [(Waiting) unit]
      [(Failed error) (return (Failed error))]
      [_ (return (fail! s (ProtocolViolation)))])
    (match command
      [(Start)
        (unless
          (match s.phase
            [(Configured) true]
            [_ false])
          (return (fail! s (ServiceError))))
        (set! s.phase (AwaitService))
        (RequestUserauthService)]
      [(Identities snapshot)
        (if (match s.phase
          [(AwaitIdentities) true]
          [_ false])
          (install! s snapshot.keys)
          (fail! s (ProtocolViolation)))]
      [(EnumerationFailed error)
        (if (match s.phase
          [(AwaitIdentities) true]
          [_ false])
          (fail! s (ProviderFailed error))
          (fail! s (ProtocolViolation)))]
      [(ProviderCompleted attempt outcome) (signed! s attempt outcome)]
      [(SignedRequestSent attempt)
        (unless
          (and
            (= attempt s.attempts)
            (match s.phase
              [(AwaitSend) true]
              [_ false]))
          (return (fail! s (ProtocolViolation))))
        (set! s.phase (AwaitSignedResponse))
        (Waiting)]
      [(Tick) (Waiting)]
      [(Cancel) (fail! s (Canceled))])))

;: Feed complete peer events in arrival order. After the RFC replacement slot,
;: success must be the next peer packet. The adapter handles post-auth traffic.
(define (peer!
  [state : (&mut state State)]
  [event : (PeerEvent input)]
  [now : i64]) : Action
  (let
    [s : (&mut state Machine) (&mut state.machine)]
    (when
      (match s.phase
        [(Terminal) true]
        [_ false])
      (return
        (match event
          [(or (ServiceAccepted _) (ServiceRejected)) (Failed (ServiceError))]
          [(or (Success) (PublicKeyOk _ _) (Failure _ _) (Extension _ _)
               (InvalidMessage))
            (Failed (ProtocolViolation))]
          [_ (Stopped)])))
    (match event
      [(Disconnect) (return (fail! s (PeerDisconnect)))]
      [(TimedOut) (return (fail! s (Timeout)))]
      [_ unit])
    (match (advance-clock! s now)
      [(Waiting) unit]
      [(Failed error) (return (Failed error))]
      [_ (return (fail! s (ProtocolViolation)))])
    (when
      (and
        (match s.phase
          [(AwaitImmediateSuccess) true]
          [_ false])
        (not
          (match event
            [(Success) true]
            [_ false])))
      (return (fail! s (ProtocolViolation))))
    (match event
      [(ServiceAccepted name)
        (unless
          (and
            (match s.phase
              [(AwaitService) true]
              [_ false])
            (string.eq name (& service-name)))
          (return (fail! s (ServiceError))))
        (+= s.provider-actions 1)
        (set! s.phase (AwaitIdentities))
        (EnumerateIdentities)]
      [(ServiceRejected) (fail! s (ServiceError))]
      [(PublicKeyOk algorithm blob) (pk-ok! s algorithm blob)]
      [(Failure methods partial) (failure! s methods partial)]
      [(Success)
        (unless
          (match s.phase
            [(or (AwaitSignedResponse) (AwaitImmediateSuccess)) true]
            [_ false])
          (return (fail! s (ProtocolViolation))))
        (let
          [proof
            (Proof
              s.attempts
              (copy-algorithm (& (array-ref s.candidates s.active).algorithm))
              (copy-extensions (& s.extensions)))]
          (finish! s)
          (Authenticated proof))]
      [(Extension timing snapshot) (extension! s timing snapshot)]
      [(Banner text language)
        (if (match s.phase
          [(Configured) false]
          [_ true])
          (banner! s text language)
          (fail! s (ProtocolViolation)))]
      [(TransportControl) (Waiting)]
      [(Disconnect) (fail! s (PeerDisconnect))]
      [(TimedOut) (fail! s (Timeout))]
      [(InvalidMessage) (fail! s (ProtocolViolation))])))