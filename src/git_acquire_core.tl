;; One fresh upload-pack exchange checked against the capabilities the
;; session negotiated, then an optional checkout staged and published through
;; one retained directory owner. The caller owns the transport, the arena and
;; the rooted parent and destination. Events carry no names, IDs or text.
(import git_checkout_materialize_core as checkout)
(import git_checkout_plan_core as plan)
(import git_object_core as git)
(import git_pack_core as pack)
(import git_pkt_line_core as pkt)
(import git_protocol_core as proto)
(import stdlib.byte_buf as bytes)
(import stdlib.fs_rooted as rooted)
(import stdlib.iterator)
(import stdlib.string)

(defstruct Limits
  (protocol proto.GitProtocolLimits)
  (objects git.GitObjectLimits)
  (pack pack.GitPackLimits)
  (max-list-bytes i64)
  (max-wire-bytes i64)
  (max-chunk-bytes i64)
  (max-request-bytes i64))

(define (default-limits) : Limits
  (Limits
    (proto.git-protocol-default-limits)
    (git.GitObjectLimits 16777216 1024 0 0 65536 16 17)
    (pack.default-limits)
    8388608
    100663296
    pkt.git-pkt-max-length
    4096))

(defenum Input
  (Chunk String)
  (End)
  (ReadFailed))

;; Reads are called only on demand. A read must honor the byte ceiling.
;; A successful write consumes all of its bytes. End marks the end of the
;; transport's bounded response body, including after Git's terminal flush.
(defstruct Wire
  (read (-> i64 Input))
  (write (-> (& str) bool))
  (keep-going (-> bool)))

;; Ways the negotiated session differs from what the coordinator requires.
(defenum CapabilityError
  ;; The advertised, requested, pinned or fetched object formats differ.
  (FormatMismatch)
  ;; The fetch was planned for another protocol version than advertised.
  (VersionMismatch)
  ;; The fetch was planned for other than exactly the selected want.
  (WantCount)
  ;; A shallow boundary without negotiated deepen, at another commit, or
  ;; after the first one.
  (UnexpectedShallow))

;; The one shallow boundary a depth-one fetch may report.
(defenum Boundary
  (Unbounded)
  (At git.GitObjectId))

(defenum Error
  (InvalidLimits)
  (Capability CapabilityError)
  (InvalidPin)
  (Unadvertised)
  (Unborn)
  (SymbolicRef)
  (InvalidPeel)
  (WrongKind)
  (ObjectVerification)
  (Protocol pkt.GitProtocolError)
  (Pack pack.GitPackError)
  (Transport)
  (Remote)
  (WireLimit)
  (RequestLimit)
  (Cancelled)
  (Plan plan.Error)
  (Stage rooted.Status)
  (Materialize checkout.Error)
  (Publish rooted.Mutation))

;; Binds the object format when the caller already knows it, such as from a
;; lock. An exact ID pin always binds it through its length.
(defenum Expect
  (Any)
  (Exactly git.GitObjectFormat))

;; The capabilities the fetch actually uses, as planned by the session.
(defstruct Negotiated
  (version proto.GitProtocolVersion)
  (format git.GitObjectFormat)
  (deepen bool)
  (ofs-delta bool)
  (no-progress bool))

(defenum RefKind
  (Branch)
  (Tag)
  (ExactId))

;; Progress a caller may observe, in order. A failure ends the stream.
(defenum Event
  (Resolve RefKind)
  (Negotiate proto.GitProtocolVersion git.GitObjectFormat bool)
  (PackReceived i64)
  (PackVerified i64)
  (CheckoutStaged i64)
  (Published))

(defstruct Selection
  (want git.GitObjectId (:opaque))
  (peel git.GitAdvertisedPeeled (:opaque))
  (allow-tag bool (:opaque)))

(defenum ResultSelection
  (:must-use)
  (Ok Selection)
  (Err Error))

(defstruct Verified
  (store pack.GitPackStore (:opaque))
  (commit git.GitVerifiedCommit (:opaque))
  (negotiated Negotiated (:opaque)))

(defenum ResultVerified
  (:must-use)
  (Ok Verified)
  (Err Error))

(defenum Status
  (:must-use)
  (Ok)
  (Err Error))

(defenum ResultNegotiated
  (:must-use)
  (Ok Negotiated)
  (Err Error))

(define (verified-commit [source : (& owner Verified)]) : (&
    owner
    git.GitVerifiedCommit)
  (& source.commit))

(define (verified-store [source : (& owner Verified)]) : (&
    owner
    pack.GitPackStore)
  (& source.store))

(define (verified-negotiated [source : (& owner Verified)]) : (&
    owner
    Negotiated)
  (& source.negotiated))

(define (same-format?
  [left : (& git.GitObjectFormat)]
  [right : (& git.GitObjectFormat)]) : bool
  (=
    (git.git-object-id-bytes (proto.git-protocol-format-copy left))
    (git.git-object-id-bytes (proto.git-protocol-format-copy right))))

(define (version-copy [version : (& proto.GitProtocolVersion)]) : proto.GitProtocolVersion
  (match version
    [(V0) (V0)]
    [(V1) (V1)]
    [(V2) (V2)]))

(define (version-code [version : (& proto.GitProtocolVersion)]) : i64
  (match version
    [(V0) 0]
    [(V1) 1]
    [(V2) 2]))

(define (ref-kind [pin : (& git.GitRevSelector)]) : RefKind
  (match pin
    [(ExactId _) (RefKind.ExactId)]
    [(Branch _) (RefKind.Branch)]
    [(Tag _) (RefKind.Tag)]))

;; Branch and tag selectors use the full typed Git ref names. Exact IDs
;; require a bounded unfiltered listing since ls-refs cannot filter by ID.
(define (pin-prefix [pin : (& git.GitRevSelector)]) : String
  (match pin
    [(ExactId _) ""]
    [(Branch name) (string.copy name)]
    [(Tag name) (string.copy name)]))

(define (valid-pin? [pin : (& git.GitRevSelector)]) : bool
  (match pin
    [(ExactId hex)
      (let
        [format : git.GitObjectFormat
          (if (= (string.string-length hex) 40)
            (Sha1)
            (Sha256))]
        (match (git.git-object-id-from-hex format hex)
          [(Ok id) (not (proto.git-protocol-zero-id? format (& id.hex)))]
          [(Err _) false]))]
    [(Branch name)
      (and
        (proto.git-protocol-starts-with? name "refs/heads/")
        (proto.git-protocol-ref-prefix-valid? name)
        (git.git-object-refname-valid? name false))]
    [(Tag name)
      (and
        (proto.git-protocol-starts-with? name "refs/tags/")
        (proto.git-protocol-ref-prefix-valid? name)
        (git.git-object-refname-valid? name false))]))

;; Fail before any want when the advertisement cannot serve the request.
(define (check-advert
  [pin : (& git.GitRevSelector)]
  [expect : (& Expect)]
  [advert : (& proto.GitAdvertisement)]) : Status
  (let
    [width
      (git.git-object-id-bytes
        (proto.git-protocol-format-copy (& advert.format)))]
    (match expect
      [(Exactly format)
        (unless
          (same-format? format (& advert.format))
          (return (Err (Capability (FormatMismatch)))))]
      [(Any) unit])
    (match pin
      [(ExactId hex)
        (unless
          (= (string.string-length hex) (* 2 width))
          (return (Err (Capability (FormatMismatch)))))]
      [_ unit])
    (Ok)))

;; The session's planned fetch must use the advertised version and format and
;; ask for exactly the selected want.
(define (negotiated
  [session : (& session proto.GitSession)]
  [selected : (& Selection)]) : ResultNegotiated
  (let
    [facts (proto.git-session-facts session)]
    [advert : (& session proto.GitAdvertisement) (& session.advert)]
    (unless
      (= (version-code (& facts.version)) (version-code (& advert.version)))
      (return (Err (Capability (VersionMismatch)))))
    (unless
      (and
        (same-format? (& facts.format) (& advert.format))
        (same-format? (& facts.format) (& selected.want.format)))
      (return (Err (Capability (FormatMismatch)))))
    (unless (= facts.want-count 1) (return (Err (Capability (WantCount)))))
    (Ok
      (Negotiated
        facts.version
        facts.format
        facts.deepen
        facts.ofs-delta
        facts.no-progress))))

(define (ls-options [pin : (& git.GitRevSelector)] [max-bytes : i64]) : proto.GitLsRefsOptions
  (let
    [prefixes : (__tl_dyn-array String) (__tl_make-array String 0)]
    [prefix (pin-prefix pin)]
    (unless (string.eq (& prefix) "") (__tl_array-push! prefixes prefix))
    (proto.GitLsRefsOptions prefixes true max-bytes)))

(define (fetch-options) : proto.GitFetchOptions
  (proto.GitFetchOptions true false false))

(define (wants [selected : (& Selection)]) : (__tl_dyn-array String)
  (let
    [ids : (__tl_dyn-array String) (__tl_make-array String 0)]
    (__tl_array-push! ids (string.copy (& selected.want.hex)))
    ids))

(define (exact-want-permitted? [advert : (& proto.GitAdvertisement)]) : bool
  (match (& advert.version)
    ;; These two permissions are defined by legacy upload-pack. V2's
    ;; ref-in-want is a different request and does not authorize an exact ID.
    [(V2) false]
    [_
      (or
        (proto.git-advertisement-has-capability?
          advert
          "allow-tip-sha1-in-want")
        (proto.git-advertisement-has-capability?
          advert
          "allow-reachable-sha1-in-want"))]))

(define (advertises-id?
  [ref : (& git.GitAdvertisedRef)]
  [id : (& git.GitObjectId)]) : bool
  (or
    (string.eq (& ref.id.hex) (& id.hex))
    (match (& ref.peeled)
      [(Present other) (string.eq (& other.hex) (& id.hex))]
      [(Absent) false])))

(define (legacy-symbolic?
  [advert : (& advert proto.GitAdvertisement)]
  [name : (& str)]) : bool
  (for [i (iterator.range 0 (array-length advert.capabilities))]
    (let
      [cap : (& advert proto.GitCapability)
        (& (array-ref advert.capabilities i))]
      (when
        (and
          (string.eq (& cap.key) "symref")
          (proto.git-protocol-starts-with? (& cap.value) name)
          (=
            (proto.git-protocol-find (& cap.value) 58 0)
            (string.string-length name)))
        (return true))))
  false)

(define (select
  [pin : (& git.GitRevSelector)]
  [advert : (& proto.GitAdvertisement)]
  [refs : (& refs (__tl_dyn-array proto.GitLsRef))]
  [limits : (& git.GitObjectLimits)]) : ResultSelection
  (unless (valid-pin? pin) (return (Err (InvalidPin))))
  (when
    (> (array-length refs) limits.max-refs)
    (return (Err (Protocol (RefLimit)))))
  (let
    [format (proto.git-protocol-format-copy (& advert.format))]
    [name (pin-prefix pin)]
    [allow-tag
      (match pin
        [(Tag _) true]
        [_ false])]
    (match pin
      [(ExactId hex)
        (let
          [id
            (match (git.git-object-id-from-hex format hex)
              [(Ok value) value]
              [(Err _) (return (Err (InvalidPin)))])]
          (for [i (iterator.range 0 (array-length refs))]
            (match (& (array-ref refs i))
              [(Ref ref)
                (when
                  (and
                    (advertises-id? ref (& id))
                    (not
                      (or ref.has-symref (legacy-symbolic? advert (& ref.name)))))
                  (return (Ok (Selection id (Absent) false))))]
              [(Unborn _ _) unit]))
          (if (exact-want-permitted? advert)
            (Ok (Selection id (Absent) false))
            (Err (Unadvertised))))]
      [_
        ;; Exact comparison also filters servers that ignored ref-prefix.
        ;; A selected alias may hide its target outside the listing.
        (for [i (iterator.range 0 (array-length refs))]
          (match (& (array-ref refs i))
            [(Unborn ref-name _)
              (when (string.eq ref-name (& name)) (return (Err (Unborn))))]
            [(Ref ref)
              (when
                (string.eq (& ref.name) (& name))
                (when
                  (or ref.has-symref (legacy-symbolic? advert (& name)))
                  (return (Err (SymbolicRef))))
                (return
                  (Ok
                    (Selection
                      (git.git-object-id-copy format (& ref.id))
                      (match (& ref.peeled)
                        [(Absent) (git.Absent)]
                        [(Present id)
                          (git.Present (git.git-object-id-copy format id))])
                      allow-tag))))]))
        (Err (Unadvertised))])))

(define (read!
  [session : (&mut proto.GitSession)]
  [wire : (& Wire)]
  [limits : (& Limits)]
  [received : (&mut i64)]
  [terminal : bool]) : Status
  (match (wire.read limits.max-chunk-bytes)
    [(ReadFailed) (Err (Transport))]
    [(End)
      (proto.git-session-end-of-input! session)
      (Ok)]
    [(Chunk chunk)
      (let
        [size (string.string-length (& chunk))]
        (when terminal (return (Err (Protocol (TrailingBytes)))))
        (when
          (or
            (<= size 0)
            (> size limits.max-chunk-bytes)
            (> size (- limits.max-wire-bytes (deref received))))
          (return (Err (WireLimit))))
        (set! (deref received) (+ (deref received) size))
        (proto.git-session-feed! session (& chunk))
        (Ok))]))

(define (send [wire : (& Wire)] [request : (& str)] [limits : (& Limits)]) : Status
  (cond
    [(> (string.string-length request) limits.max-request-bytes)
      (Err (RequestLimit))]
    [(wire.write request) (Ok)]
    [else (Err (Transport))]))

(define (bounded-record
  [store : (& store pack.GitPackStore)]
  [id : git.GitObjectId]
  [ceiling : i64]) : git.ResultGitObjectRecord
  (match (pack.lookup-id store (& id))
    [(Missing) (Missing)]
    [(Found row)
      (if (> (string.string-length (& row.content)) ceiling)
        (Missing)
        (Ok
          (git.GitObjectRecord
            id
            (pack.entry-kind (pack.kind-code (& row.kind)))
            (string.copy (& row.content)))))]))

(define (resolve-commit
  [store : (& store pack.GitPackStore)]
  [want : (& git.GitObjectId)]
  [limits : (& git.GitObjectLimits)]) : git.ResultGitVerifiedCommit
  ;; The want was already validated against the advertisement and permissions.
  ;; The resolver also requires an advertisement row as its lookup seed.
  (let
    [format (proto.git-protocol-format-copy (& want.format))]
    [ceiling limits.max-object-bytes]
    [refs : (__tl_dyn-array git.GitAdvertisedRef)
      (__tl_make-array git.GitAdvertisedRef 0)]
    ;; The resolver uses the closure synchronously. Capture the referent
    ;; address, not the stack slot of the borrow, across its plain callback ABI.
    [address : (Ptr pack.GitPackStore)
      (unsafe
        (ptr-read
          (ptr-cast (ptr-addr-of store) : (Ptr (Ptr pack.GitPackStore)))))]
    (__tl_array-push!
      refs
      (git.GitAdvertisedRef
        "HEAD"
        (git.git-object-id-copy format want)
        false
        ""
        (Absent)))
    (git.git-object-resolve-verified-commit
      format
      (git.ExactId (string.copy (& want.hex)))
      (& refs)
      limits
      (lambda ([hex : String]) : git.ResultGitObjectRecord
        (match (git.git-object-id-from-hex format (& hex))
          [(Err _) (Missing)]
          [(Ok id)
            (unsafe
              (bounded-record
                (ptr-read
                  (ptr-cast
                    (ptr-addr-of address)
                    : (Ptr (& store pack.GitPackStore))))
                id
                ceiling))]))
      (checkout.native-digest format))))

(define (verify
  [store : pack.GitPackStore]
  [selected : (& selected Selection)]
  [negotiated : Negotiated]
  [limits : (& git.GitObjectLimits)]) : ResultVerified
  (let
    [want : (& selected git.GitObjectId) (& selected.want)]
    [tag
      (match (pack.lookup-id (& store) want)
        [(Missing) (return (Err (ObjectVerification)))]
        [(Found row)
          (match (& row.kind)
            [(Commit) false]
            [(Tag) true]
            [_ (return (Err (WrongKind)))])])]
    (when (and tag (not selected.allow-tag)) (return (Err (WrongKind))))
    (match (resolve-commit (& store) want limits)
      [(Err _) (Err (ObjectVerification))]
      [(Ok commit)
        (match (& selected.peel)
          [(Present peeled)
            (let
              [verified (git.git-verified-commit-id (& commit))]
              (unless
                (and tag (string.eq (& peeled.hex) (& verified.hex)))
                (return (Err (InvalidPeel)))))]
          [(Absent) unit])
        (Ok (Verified store commit negotiated))])))

(define (start-pack [selected : (& Selection)] [limits : pack.GitPackLimits]) : pack.GitPackNew
  (pack.new (proto.git-protocol-format-copy (& selected.want.format)) limits))

;; A depth-one fetch may cut history only at the verified commit itself.
(define (check-boundary
  [source : (& source Verified)]
  [boundary : (& Boundary)]) : Status
  (let
    [commit : (& source git.GitObjectId)
      (git.git-verified-commit-id (& source.commit))]
    (match boundary
      [(At id)
        (unless
          (string.eq (& id.hex) (& commit.hex))
          (return (Err (Capability (UnexpectedShallow)))))]
      [(Unbounded) unit])
    (Ok)))

;; Call only after the transport and Git session both confirm completion.
(define (finish-pack
  [reader : pack.GitPackReader]
  [selected : (& selected Selection)]
  [negotiated : Negotiated]
  [boundary : (& Boundary)]
  [limits : (& git.GitObjectLimits)]
  [keep-going : (-> bool)]
  [observe : (-> Event unit)]) : ResultVerified
  (match (pack.finish reader (& (make-array git.GitObjectRecord 0)) keep-going)
    [(Err error) (Err (Pack error))]
    [(Ok store)
      (match (verify store selected negotiated limits)
        [(Err error) (Err error)]
        [(Ok source)
          (try (check-boundary (& source) boundary))
          (observe (PackVerified (pack.object-count (& source.store))))
          (Ok source)])]))

(define (receive-pack
  [session : (&mut proto.GitSession)]
  [selected : (& selected Selection)]
  [reader : pack.GitPackReader]
  [wire : (& Wire)]
  [limits : (& Limits)]
  [received : (&mut i64)]
  [observe : (-> Event unit)]) : ResultVerified
  (let
    [pack-bytes : i64 0]
    [boundary : Boundary (Unbounded)]
    (while (wire.keep-going)
      (match (proto.git-session-step! session)
        [(NeedInput) (try (read! session wire limits received false))]
        [(Send request)
          ;; The only request after the wants is the planned fetch: check what
          ;; it negotiated before any byte of it reaches the server.
          (let
            [facts (try (negotiated session selected))]
            (observe
              (Negotiate
                (version-copy (& facts.version))
                (proto.git-protocol-format-copy (& facts.format))
                facts.deepen)))
          (try (send wire (& request) limits))]
        [(PackBytes chunk)
          (+= pack-bytes (string.string-length (& chunk)))
          (let
            [step
              (pack.feed-exact!
                (&mut reader)
                (bytes.str-as-bytes (& chunk))
                wire.keep-going)]
            (match step.progress
              [(Error error) (return (Err (Pack error)))]
              [_ unit]))]
        [(Complete _)
          (unless session.eof (try (read! session wire limits received true)))
          (let
            [facts (try (negotiated session selected))]
            (observe (PackReceived pack-bytes))
            (return
              (finish-pack
                reader
                selected
                facts
                (& boundary)
                (& limits.objects)
                wire.keep-going
                observe)))]
        [(Progress _) unit]
        [(Shallow id)
          ;; Hold at most one boundary: a second one fails on arrival.
          (unless
            (and
              (proto.git-session-facts session).deepen
              (match (& boundary)
                [(Unbounded) true]
                [(At _) false]))
            (return (Err (Capability (UnexpectedShallow)))))
          (set! boundary (At id))]
        [(Failed error) (return (Err (Protocol error)))]
        [(RemoteFailed _) (return (Err (Remote)))]
        [_ (return (Err (Protocol (UnexpectedPacket))))]))
    (Err (Cancelled))))

(define (limits-valid? [limits : (& Limits)]) : bool
  (and
    (git.git-object-limits-valid? (& limits.objects))
    (> limits.objects.max-refs 0)
    (> limits.protocol.max-refs 0)
    (> limits.protocol.max-capabilities 0)
    (<= limits.protocol.max-refs 65536)
    (<= limits.protocol.max-capabilities 256)
    (>= limits.protocol.max-text-bytes 0)
    (>= limits.protocol.max-progress-bytes 0)
    (> limits.max-list-bytes 0)
    (> limits.max-wire-bytes 0)
    (> limits.max-chunk-bytes 0)
    (<= limits.max-chunk-bytes pkt.git-pkt-max-length)
    (> limits.max-request-bytes 0)))

;; The lock planner can pass an ExactId for a previously selected commit.
;; Callers perform cache admission for that key before constructing the wire.
(define (acquire
  [pin : (& git.GitRevSelector)]
  [expect : (& Expect)]
  [wire : (& Wire)]
  [limits : Limits]
  [observe : (-> Event unit)]) : ResultVerified
  (unless (limits-valid? (& limits)) (return (Err (InvalidLimits))))
  (unless (valid-pin? pin) (return (Err (InvalidPin))))
  (let
    [received : i64 0]
    [session
      (proto.git-session-new-ls-refs
        (ls-options pin limits.max-list-bytes)
        (fetch-options)
        limits.protocol)]
    (while (wire.keep-going)
      (match (proto.git-session-step! (&mut session))
        [(NeedInput)
          (try (read! (&mut session) wire (& limits) (&mut received) false))]
        [(Send request) (try (send wire (& request) (& limits)))]
        [(Refs refs)
          (try (check-advert pin expect (& session.advert)))
          (let
            [selected
              (try (select pin (& session.advert) (& refs) (& limits.objects)))]
            (observe (Resolve (ref-kind pin)))
            (proto.git-session-want! (&mut session) (wants (& selected)))
            (match (start-pack (& selected) limits.pack)
              [(Err error) (return (Err (Pack error)))]
              [(Ok reader)
                (return
                  (receive-pack
                    (&mut session)
                    (& selected)
                    reader
                    wire
                    (& limits)
                    (&mut received)
                    observe))]))]
        [(Failed error) (return (Err (Protocol error)))]
        [(RemoteFailed _) (return (Err (Remote)))]
        [_ (return (Err (Protocol (UnexpectedPacket))))]))
    (Err (Cancelled))))

;; --- checkout and publication ------------------------------------------------
(defenum ResultCheckout
  (:must-use)
  (Ok String)
  (Err Error))

(define (source-lookup
  [store : (& pack.GitPackStore)]
  [format : git.GitObjectFormat]
  [hex : (& str)]
  [ceiling : i64]) : plan.SourceResult
  (match (git.git-object-id-from-hex format hex)
    [(Err _) (Missing)]
    [(Ok id)
      (match (pack.lookup-id store (& id))
        [(Missing) (Missing)]
        [(Found row)
          (let
            [size (string.string-length (& row.content))]
            (if (> size ceiling)
              (OverLimit)
              (Object
                (git.GitObjectRecord
                  id
                  (pack.entry-kind (pack.kind-code (& row.kind)))
                  (string.copy (& row.content)))
                size)))])]))

(define (synced? [result : (& rooted.Mutation)]) : bool
  (and
    (match (& result.flush)
      [(or (Ok) (Closed)) true]
      [_ false])
    (match (& result.close)
      [(or (Ok) (Closed)) true]
      [_ false])))

;; Exclusively create the stage, write the plan through that one owner and
;; publish the same owner. Linux publication first reopens parent/name and
;; compares it with the owner; Windows renames through the owner itself. The
;; caller excludes other mutators of the stage name until this returns. A
;; failed stage is removed through the owner, best effort; a renamed one never
;; is.
(define (stage-and-publish
  [checked : (& checked plan.Plan)]
  [parent : (& rooted.Directory)]
  [stage-name : (& str)]
  [destination : (& rooted.Directory)]
  [target : (& str)]
  [lookup : (-> String i64 plan.SourceResult)]
  [cancel : (-> bool)]
  [options : checkout.Options]
  [observe : (-> Event unit)]) : ResultCheckout
  (with
    ([stage
        (rooted.create-directory parent stage-name cancel)
        rooted.drop-directory])
    (let
      [status (rooted.directory-status (& stage))]
      (unless (rooted.ok? status.operation) (return (Err (Stage status))))
      (let
        [failure : Error
          (match (checkout.materialize-into
            checked
            (& stage)
            lookup
            cancel
            options)
            [(Err error) (Materialize error)]
            [(Ok inventory)
              (observe (CheckoutStaged (plan.plan-usage checked).entries))
              (if (cancel)
                (Cancelled)
                (let
                  [result
                    (rooted.publish-directory!
                      parent
                      stage-name
                      (&mut stage)
                      destination
                      target
                      cancel)]
                  ;; After the rename the retained owner may be the published
                  ;; `target` itself (Windows renames through it), so a
                  ;; committed publication is never cleaned up: a flush or
                  ;; close failure is reported alone.
                  (when
                    (rooted.ok? result.operation)
                    (unless
                      (synced? (& result))
                      (return (Err (Publish result))))
                    (observe (Published))
                    (return (Ok (string.copy inventory))))
                  (Publish result)))])]
        (rooted.remove-owned-tree! parent stage-name (&mut stage))
        (Err failure)))))

;; Plan the verified commit's tree from its own pack and publish it as
;; `target` under `destination` through a stage named `stage-name` in `parent`.
(define (checkout!
  [source : (& source Verified)]
  [parent : (& rooted.Directory)]
  [stage-name : (& str)]
  [destination : (& rooted.Directory)]
  [target : (& str)]
  [limits : plan.Limits]
  [cancel : (-> bool)]
  [options : checkout.Options]
  [observe : (-> Event unit)]) : ResultCheckout
  (when (cancel) (return (Err (Cancelled))))
  (let
    [store : (& source pack.GitPackStore) (& source.store)]
    [verified : (& source git.GitVerifiedCommit) (& source.commit)]
    [format (plan.object-format (git.git-verified-commit-id verified))]
    ;; Planning and staging call the lookup synchronously before this borrow
    ;; ends. Only the opaque address crosses their plain callback ABI.
    [address : (Ptr pack.GitPackStore)
      (unsafe
        (ptr-read
          (ptr-cast (ptr-addr-of store) : (Ptr (Ptr pack.GitPackStore)))))]
    [read
      (lambda ([hex : String] [ceiling : i64]) : plan.SourceResult
        (if (cancel)
          (Missing)
          (unsafe
            (source-lookup
              (ptr-read
                (ptr-cast
                  (ptr-addr-of address)
                  : (Ptr (& source pack.GitPackStore))))
              format
              (& hex)
              ceiling))))]
    (match (plan.build-plan
      verified
      limits
      read
      (checkout.native-digest format))
      [(Err error)
        (if (cancel)
          (Err (Cancelled))
          (Err (Plan error)))]
      [(Ok checked)
        (stage-and-publish
          (& checked)
          parent
          stage-name
          destination
          target
          read
          cancel
          options
          observe)])))