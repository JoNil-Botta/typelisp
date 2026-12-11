;; The native acquisition coordinator (#7081): one fresh upload-pack session,
;; over any transport that feeds the session sink below, resolves a pin to one
;; verified commit in a verified object store, and only that commit's tree is
;; materialized into a stage the caller's cache transaction owns and publishes.
;; The caller owns the transport, the arena and the stage. Events, reports and
;; errors carry no names, IDs, paths, credentials or peer text.
(import git_checkout_inventory_core as inv)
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
    301989888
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

;; Why no connection to the remote could be opened.
(defenum ConnectFault
  (Dns)
  (Refused)
  (Unreachable)
  (TlsHandshake)
  (TlsVerify)
  (TimedOut)
  (Other))

;; Why a transport stopped, as a closed reason without peer bytes.
(defenum Fault
  (Connect ConnectFault)
  (Io)
  (Refused)
  (HttpStatus)
  (Redirect)
  (Authentication)
  (Framing)
  (TimedOut)
  (ExitStatus))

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
  (Transport Fault)
  (Remote)
  (WireLimit)
  (RequestLimit)
  (Cancelled)
  (Plan plan.Error)
  (Materialize checkout.Error)
  (Inventory))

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
  (CheckoutStaged i64))

;; Where a coordinated acquisition is, or where it stopped. A phase begins only
;; after every earlier one finished.
(defenum Phase
  (Resolving)
  (Negotiating)
  (Fetching)
  (Verifying)
  (Planning)
  (Materializing)
  (Indexing)
  (Done))

;; The phase reached and bounded counters of one acquisition.
(defstruct Report
  (phase Phase)
  (refs i64)
  (pack-bytes i64)
  (objects i64)
  (entries i64)
  (inventory-bytes i64))

(define (new-report) : Report
  (Report (Resolving) 0 0 0 0 0))

;; What one session resolves and fetches. `expect` binds the object format
;; when the caller already knows it, such as from a lock.
(defstruct Request
  (pin git.GitRevSelector)
  (expect Expect)
  (limits Limits))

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

;; Branch and tag selectors use the full typed Git ref names. Exact IDs have
;; no prefix, since ls-refs cannot filter by ID: v2 skips the listing and
;; legacy servers advertise every ref anyway.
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

(define (ls-options [pin : (& git.GitRevSelector)] [max-bytes : i64]) : proto.GitLsRefsOptions
  (let
    [prefixes : (__tl_dyn-array String) (__tl_make-array String 0)]
    [prefix (pin-prefix pin)]
    [named : bool (not (string.eq (& prefix) ""))]
    (when named (__tl_array-push! prefixes prefix))
    (proto.GitLsRefsOptions prefixes true max-bytes named)))

(define (fetch-options) : proto.GitFetchOptions
  (proto.GitFetchOptions true false false))

(define (wants [selected : (& Selection)]) : (__tl_dyn-array String)
  (let
    [ids : (__tl_dyn-array String) (__tl_make-array String 0)]
    (__tl_array-push! ids (string.copy (& selected.want.hex)))
    ids))

(define (exact-want-permitted? [advert : (& proto.GitAdvertisement)]) : bool
  (match (& advert.version)
    ;; V2 upload-pack serves any object it has to a `want`; an object it lacks
    ;; is a remote error. The fetched commit is verified against the pin.
    ;; Legacy upload-pack needs one of these two permissions.
    [(V2) true]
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

;; --- transport-independent session sink -------------------------------------
;; Every transport drives one session from `new-session` and hands its events
;; here: the listed refs to `open`, the planned fetch to `planned!` (before the
;; request leaves where the transport exposes it, otherwise before its first
;; response event), pack bytes to `pack!`, shallow boundaries to `shallow!`
;; and completion to `complete`. The transport owns sockets, credentials and
;; framing; the sink sees only typed session events.
(defstruct Fetch
  (selected Selection (:opaque))
  (reader pack.GitPackReader (:opaque))
  (version proto.GitProtocolVersion (:opaque))
  (format git.GitObjectFormat (:opaque))
  (planned bool (:opaque))
  (deepen bool (:opaque))
  (boundary Boundary (:opaque)))

(defenum ResultFetch
  (:must-use)
  (Ok Fetch)
  (Err Error))

(defenum ResultSession
  (:must-use)
  (Ok proto.GitSession)
  (Err Error))

;; The ls-refs session every transport runs for `request`.
(define (new-session [request : (& Request)]) : ResultSession
  (unless (limits-valid? (& request.limits)) (return (Err (InvalidLimits))))
  (unless (valid-pin? (& request.pin)) (return (Err (InvalidPin))))
  (Ok
    (proto.git-session-new-ls-refs
      (ls-options (& request.pin) request.limits.max-list-bytes)
      (fetch-options)
      (proto.GitProtocolLimits
        request.limits.protocol.max-refs
        request.limits.protocol.max-capabilities
        request.limits.protocol.max-text-bytes
        request.limits.protocol.max-progress-bytes))))

;; Select the pin from the session's validated listing and prepare the pack
;; reader. Fails before any want when the advertisement cannot serve it.
(define (open
  [request : (& Request)]
  [pack-limits : pack.GitPackLimits]
  [advert : (& proto.GitAdvertisement)]
  [refs : (& refs (__tl_dyn-array proto.GitLsRef))]
  [report : (&mut Report)]
  [observe : (-> Event unit)]) : ResultFetch
  (try (check-advert (& request.pin) (& request.expect) advert))
  (let
    [selected
      (try (select (& request.pin) advert refs (& request.limits.objects)))]
    (set! report.refs (array-length refs))
    (observe (Resolve (ref-kind (& request.pin))))
    (match (start-pack (& selected) pack-limits)
      [(Err error) (Err (Pack error))]
      [(Ok reader)
        (set! report.phase (Negotiating))
        (Ok
          (Fetch
            selected
            reader
            (version-copy (& advert.version))
            (proto.git-protocol-format-copy (& advert.format))
            false
            false
            (Unbounded)))])))

;; The one want of an opened fetch.
(define (fetch-wants [fetch : (& Fetch)]) : (__tl_dyn-array String)
  (wants (& fetch.selected)))

;; The planned fetch must use the advertised version and format and ask for
;; exactly the selected want.
(define (check-facts [fetch : (& Fetch)] [facts : (& proto.GitFetchFacts)]) : ResultNegotiated
  (unless
    (= (version-code (& facts.version)) (version-code (& fetch.version)))
    (return (Err (Capability (VersionMismatch)))))
  (unless
    (and
      (same-format? (& facts.format) (& fetch.format))
      (same-format? (& facts.format) (& fetch.selected.want.format)))
    (return (Err (Capability (FormatMismatch)))))
  (unless (= facts.want-count 1) (return (Err (Capability (WantCount)))))
  (Ok
    (Negotiated
      (version-copy (& facts.version))
      (proto.git-protocol-format-copy (& facts.format))
      facts.deepen
      facts.ofs-delta
      facts.no-progress)))

;; Check the planned fetch once.
(define (planned!
  [fetch : (&mut Fetch)]
  [facts : (& proto.GitFetchFacts)]
  [report : (&mut Report)]
  [observe : (-> Event unit)]) : Status
  (when fetch.planned (return (Ok)))
  (let
    [checked (try (check-facts fetch facts))]
    (set! fetch.planned true)
    (set! fetch.deepen checked.deepen)
    (set! report.phase (Fetching))
    (observe
      (Negotiate
        (version-copy (& checked.version))
        (proto.git-protocol-format-copy (& checked.format))
        checked.deepen))
    (Ok)))

(define (pack!
  [fetch : (&mut Fetch)]
  [chunk : (& str)]
  [keep-going : (-> bool)]
  [report : (&mut Report)]) : Status
  (+= report.pack-bytes (string.string-length chunk))
  (let
    [step
      (pack.feed-exact!
        (&mut fetch.reader)
        (bytes.str-as-bytes chunk)
        keep-going)]
    (match step.progress
      [(Error error) (Err (Pack error))]
      [_ (Ok)])))

;; Hold at most one boundary, of a negotiated deepen: a second one fails on
;; arrival.
(define (shallow! [fetch : (&mut Fetch)] [id : git.GitObjectId]) : Status
  (unless
    (and
      fetch.deepen
      (match (& fetch.boundary)
        [(Unbounded) true]
        [(At _) false]))
    (return (Err (Capability (UnexpectedShallow)))))
  (set! fetch.boundary (At id))
  (Ok))

;; Call only after the transport and its session both confirm completion.
(define (complete
  [fetch : Fetch]
  [facts : (& proto.GitFetchFacts)]
  [limits : (& Limits)]
  [keep-going : (-> bool)]
  [report : (&mut Report)]
  [observe : (-> Event unit)]) : ResultVerified
  (let
    [open : Fetch fetch]
    [_ (try (planned! (&mut open) facts report observe))]
    [checked (try (check-facts (& open) facts))]
    (set! report.phase (Verifying))
    (observe (PackReceived report.pack-bytes))
    (match (finish-pack
      open.reader
      (& open.selected)
      checked
      (& open.boundary)
      (& limits.objects)
      keep-going
      observe)
      [(Err error) (Err error)]
      [(Ok source)
        (set! report.objects (pack.object-count (& source.store)))
        (set! report.phase (Planning))
        (Ok source)])))

;; --- pkt-line session --------------------------------------------------------
(define (read!
  [session : (&mut proto.GitSession)]
  [wire : (& Wire)]
  [limits : (& Limits)]
  [received : (&mut i64)]
  [terminal : bool]) : Status
  (match (wire.read limits.max-chunk-bytes)
    [(ReadFailed) (Err (Transport (Io)))]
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
        (proto.git-session-feed! session (bytes.str-as-bytes (& chunk)))
        (Ok))]))

(define (send [wire : (& Wire)] [request : (& str)] [limits : (& Limits)]) : Status
  (cond
    [(> (string.string-length request) limits.max-request-bytes)
      (Err (RequestLimit))]
    [(wire.write request) (Ok)]
    [else (Err (Transport (Io)))]))

(define (receive-pack
  [session : (&mut proto.GitSession)]
  [fetch : Fetch]
  [wire : (& Wire)]
  [limits : (& Limits)]
  [received : (&mut i64)]
  [report : (&mut Report)]
  [observe : (-> Event unit)]) : ResultVerified
  (let
    [open : Fetch fetch]
    (while (wire.keep-going)
      (match (proto.git-session-step! session)
        [(NeedInput) (try (read! session wire limits received false))]
        [(Send request)
          ;; The only request after the wants is the planned fetch: check what
          ;; it negotiated before any byte of it reaches the server.
          (try
            (planned!
              (&mut open)
              (& (proto.git-session-facts session))
              report
              observe))
          (try (send wire (& request) limits))]
        [(PackBytes chunk)
          (try (pack! (&mut open) (& chunk) wire.keep-going report))]
        [(Complete _)
          (unless session.eof (try (read! session wire limits received true)))
          (return
            (complete
              open
              (& (proto.git-session-facts session))
              limits
              wire.keep-going
              report
              observe))]
        [(Progress _) unit]
        [(Shallow id) (try (shallow! (&mut open) id))]
        [(Failed error) (return (Err (Protocol error)))]
        [(RemoteFailed _) (return (Err (Remote)))]
        [_ (return (Err (Protocol (UnexpectedPacket))))]))
    (Err (Cancelled))))

;; A branch or tag pin's commit, read from the validated listing only: an
;; annotated tag's advertised peel, otherwise the selected ID. Nothing is
;; fetched or verified; a later fetch of that exact ID verifies it.
(defenum ResultResolved
  (:must-use)
  (Ok git.GitObjectId)
  (Err Error))

(define (resolve-listed
  [request : (& Request)]
  [advert : (& proto.GitAdvertisement)]
  [refs : (& refs (__tl_dyn-array proto.GitLsRef))]
  [report : (&mut Report)]) : ResultResolved
  (match (& request.pin)
    [(ExactId _) (return (Err (InvalidPin)))]
    [_ unit])
  (try (check-advert (& request.pin) (& request.expect) advert))
  (let
    [selected
      (try (select (& request.pin) advert refs (& request.limits.objects)))]
    (set! report.refs (array-length refs))
    (match selected.peel
      [(Present id) (Ok id)]
      [(Absent) (Ok selected.want)])))

;; One fresh upload-pack exchange over a single pkt-line byte stream.
(define (acquire
  [request : Request]
  [wire : (& Wire)]
  [report : (&mut Report)]
  [observe : (-> Event unit)]) : ResultVerified
  (let
    [received : i64 0]
    [session (try (new-session (& request)))]
    (while (wire.keep-going)
      (match (proto.git-session-step! (&mut session))
        [(NeedInput)
          (try
            (read! (&mut session) wire (& request.limits) (&mut received) false))]
        [(Send bytes) (try (send wire (& bytes) (& request.limits)))]
        [(Refs refs)
          (let
            [fetch
              (try
                (open
                  (& request)
                  request.limits.pack
                  (& session.advert)
                  (& refs)
                  report
                  observe))]
            (proto.git-session-want! (&mut session) (fetch-wants (& fetch)))
            (return
              (receive-pack
                (&mut session)
                fetch
                wire
                (& request.limits)
                (&mut received)
                report
                observe)))]
        [(Failed error) (return (Err (Protocol error)))]
        [(RemoteFailed _) (return (Err (Remote)))]
        [_ (return (Err (Protocol (UnexpectedPacket))))]))
    (Err (Cancelled))))

;; --- checkout into the caller's stage ----------------------------------------
(defstruct Acquired
  (commit git.GitObjectId)
  ;; The verified commit object's content, which binds the inventory root.
  (raw String)
  (inventory inv.GitCheckoutInventory)
  (negotiated Negotiated)
  (report Report))

(defstruct Failure
  (error Error)
  (report Report))

(defenum ResultAcquired
  (:must-use)
  (Ok Acquired)
  (Err Failure))

(defenum ResultInventory
  (:must-use)
  (Ok inv.GitCheckoutInventory)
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

;; Plan the verified commit's tree from its own pack and write it through the
;; one `stage` owner. The stage is never published or removed here.
(define (materialize!
  [source : (& source Verified)]
  [stage : (& rooted.Directory)]
  [limits : plan.Limits]
  [options : checkout.Options]
  [cancel : (-> bool)]
  [report : (&mut Report)]
  [observe : (-> Event unit)]) : ResultInventory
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
        (set! report.phase (Materializing))
        (match (checkout.materialize-into (& checked) stage read cancel options)
          [(Err error) (Err (Materialize error))]
          [(Ok encoded)
            (let
              [entries (plan.plan-usage (& checked)).entries]
              (set! report.entries entries)
              (set! report.inventory-bytes (string.string-length encoded))
              (observe (CheckoutStaged entries))
              (when (cancel) (return (Err (Cancelled))))
              (set! report.phase (Indexing))
              (match (inv.git-inventory-decode encoded)
                [(Ok inventory) (Ok inventory)]
                [(Err _) (Err (Inventory))]))])])))

;; One coordinated acquisition. A transport driver runs one session from
;; `new-session` through the sink above and counts into `report`: `acquire`
;; for one pkt-line stream, `git_acquire_http_core.fetch` for smart HTTP(S) and
;; `git_acquire_ssh_core.fetch` for an SSH exec channel. `fetched` is its
;; verified store of the one selected commit. Only that commit's tree is then
;; planned and materialized into `stage`, which belongs to the caller's cache
;; transaction: it alone admits and publishes the stage, or discards it after a
;; failure. Results and failures carry the phase reached and bounded counters,
;; never a remote, credential, path or peer text.
(define (fetch-checkout!
  [fetched : ResultVerified]
  [report : Report]
  [plan-limits : plan.Limits]
  [options : checkout.Options]
  [stage : (& rooted.Directory)]
  [cancel : (-> bool)]
  [observe : (-> Event unit)]) : ResultAcquired
  (let
    [counted : Report report]
    [source : Verified
      (match fetched
        [(Ok source) source]
        [(Err error) (return (Err (Failure error counted)))])]
    [inventory : inv.GitCheckoutInventory
      (match (materialize!
        (& source)
        stage
        plan-limits
        options
        cancel
        (&mut counted)
        observe)
        [(Ok inventory) inventory]
        [(Err error) (return (Err (Failure error counted)))])]
    [id (git.git-verified-commit-id (& source.commit))]
    [commit (git.git-object-id-copy (plan.object-format id) id)]
    [raw : String
      (match (pack.lookup-id (& source.store) id)
        [(Found row) (string.copy (& row.content))]
        [(Missing) (return (Err (Failure (ObjectVerification) counted)))])]
    (set! counted.phase (Done))
    (Ok (Acquired commit raw inventory source.negotiated counted))))