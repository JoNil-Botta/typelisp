;# Strict raw SSH host-key identity policy over ordered caller-owned snapshots.
;# Prepare once for the requested endpoint before dialing. Only Trusted admits
;# a verified key. Unknown carries enrollment fields for an explicit decision
;# by the caller. This module has no file, prompt, or enrollment side effects.
(import stdlib.base64)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_sha256 as sha)
(import stdlib.iterator)
(import stdlib.ssh_kex_exchange as kex)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_known_hosts_hash as hashed)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_wire_core as wire)
(import stdlib.str_cat)
(import stdlib.string)

;: Parsed sources and a complete hash batch, bound to one lookup identity.
(defstruct Policy
  (identity parse.KnownHostsIdentity (:opaque))
  (token String (:opaque))
  (sources (__tl_dyn-array parse.KnownHostsRecords) (:opaque))
  (count i64 (:opaque))
  (hashes hashed.Batch (:opaque)))

;: Checked preparation or a failure before a trust decision can be made.
(defenum Preparation
  (:must-use)
  (Ready Policy)
  (InvalidSnapshot)
  (PolicyLimit))

;: Why unsupported policy prevented a raw host-key decision.
(defenum UnsupportedReason
  (Indeterminate)
  (CertificateAuthorityOnly))

;: One decision after applying policy precedence.
(defenum Decision
  (EndpointMismatch)
  (MalformedPolicy)
  (UnsupportedPolicy UnsupportedReason)
  (Revoked)
  (Trusted)
  (Changed)
  (UnsupportedKeyFormat)
  (Unknown Enrollment))

;: Canonical enrollment fields and static guidance for an unknown host.
(defstruct Enrollment
  (lookup-token String)
  (key-format String)
  (key-base64 String)
  (guidance String))

;: Number of observations in a category and the earliest source/line.
;: Sources are zero-based ordinals. A zero line means no evidence.
(defstruct Evidence
  (count i64)
  (source-index i64)
  (line i64))

;: Stable observation categories. Exact revocation and trust are separate.
(defenum Category
  (Malformed)
  (Unsupported)
  (ExactRevoked)
  (ExactOrdinary)
  (DifferentOrdinary)
  (CertAuthority)
  (OtherFormat)
  (DifferentRevoked))

;: Redacted policy outcome with work totals and first evidence per category.
(defstruct Report
  (decision Decision)
  (fingerprint String)
  (records i64)
  (matching i64)
  (hash-calls i64)
  (key-decodes i64)
  (key-compares i64)
  (evidence (Array Evidence 8) (:opaque)))

;: Numeric index in the fixed-size evidence table.
(define (category-index [category : Category]) : i64
  (match category
    [(Malformed) 0]
    [(Unsupported) 1]
    [(ExactRevoked) 2]
    [(ExactOrdinary) 3]
    [(DifferentOrdinary) 4]
    [(CertAuthority) 5]
    [(OtherFormat) 6]
    [(DifferentRevoked) 7]))

;: Retrieve the count and earliest evidence for one observation category.
(define (evidence [report : (& Report)] [category : Category]) : Evidence
  (array-ref report.evidence (category-index category)))

;: Preflight the complete ordered input before retaining any records.
;: Source labels are ordinals so diagnostic output never carries a path.
(define (prepare
  [snapshots : (& inputs (Slice buf.ByteBuf))]
  [identity : parse.KnownHostsIdentity]
  [hash-limits : (& hashed.Limits)]) : Preparation
  (let
    [limits (parse.default-limits)]
    [count (length snapshots)]
    [bytes : i64 0]
    [records : i64 0]
    (when (> count parse.max-sources) (return (PolicyLimit)))
    (let
      [token
        (match (parse.lookup-token (& identity) (& limits))
          [(KnownHostsLookupErr _) (return (InvalidSnapshot))]
          [(KnownHostsLookupOk value) value])]
      ;; Charge up to three lookup-token-width DP rows per selector byte.
      (let
        [byte-budget (/ 67108864 (* 3 (+ (string-length token) 1)))]
        (for [source (iterator.range 0 count)]
          (let
            [snapshot : (& inputs buf.ByteBuf) (& (array-ref snapshots source))]
            [view : (& inputs bytes) (buf.as-bytes snapshot)]
            [size (buf.bytes-length view)]
            (when
              (or
                (> size (- byte-budget bytes))
                (> size (- limits.max-total-bytes bytes)))
              (return (PolicyLimit)))
            (+= bytes size)
            (match (parse.policy-preflight view (& limits))
              [(KnownHostsPreflightErr problem)
                (match problem.kind
                  [(KnownHostsPolicyTooLarge) (return (PolicyLimit))]
                  [(KnownHostsLineTooLong) (return (PolicyLimit))]
                  [(KnownHostsTooManyLines) (return (PolicyLimit))]
                  [(KnownHostsTooManyRecords) (return (PolicyLimit))]
                  [_ (return (InvalidSnapshot))])]
              [(KnownHostsPreflightOk plan)
                (when
                  (> plan.records (- limits.max-records records))
                  (return (PolicyLimit)))
                (+= records plan.records)]))))
      (let
        [sources (parse.source-slots count)]
        (for [source (iterator.range 0 count)]
          (let
            [snapshot : (& inputs buf.ByteBuf) (& (array-ref snapshots source))]
            (match (parse.scan-borrowed
              (buf.as-bytes snapshot)
              "snapshot"
              (& identity)
              (& limits))
              [(KnownHostsScanErr _) (return (InvalidSnapshot))]
              [(KnownHostsScanOk parsed)
                (set! (array-ref sources source) parsed)])))
        (match (hashed.evaluate
          (slice-view sources 0 count)
          (& identity)
          (& limits)
          hash-limits)
          [(Limit) (PolicyLimit)]
          [(InvalidIdentity) (InvalidSnapshot)]
          [(Complete batch) (Ready (Policy identity token sources count batch))])))))

;: Largest admitted blob consists of the ssh-rsa name and two bounded mpints.
(define (max-key-bytes) : i64
  (+ 19 (* 2 (wire.default-limits).max-mpint-bytes)))

;: An admitted blob, a disjoint unsupported envelope, or a malformed blob.
(defenum BlobFormat
  (AdmittedBlob)
  (UnsupportedBlob)
  (MalformedBlob))

;: Validate the outer and embedded names. The wire codec checks the full
;: payload for admitted keys and leaves the unsupported suffix opaque.
(define (blob-format [view : (& view bytes)] [format : (& format str)]) : BlobFormat
  (let
    [size (buf.bytes-length view)]
    (when (> size (max-key-bytes)) (return (MalformedBlob)))
    (match (key.key-blob
      view
      (& (wire.SshSpan 0 size))
      (& (wire.default-limits)))
      [(InvalidKey _) (MalformedBlob)]
      [(Key parsed)
        (unless
          (equal-blob?
            (wire.span-bytes view (& parsed.format))
            (buf.str-as-bytes format))
          (return (MalformedBlob)))
        (match parsed.key
          [(OtherFormat _) (UnsupportedBlob)]
          [_ (AdmittedBlob)])])))

;: Whether the blob is canonical and uses an admitted key format.
(define (valid-blob? [view : (& view bytes)] [format : (& format str)]) : bool
  (match (blob-format view format)
    [(AdmittedBlob) true]
    [_ false]))

;: Compare every byte when public key lengths agree.
(define (equal-blob? [left : (& bytes)] [right : (& bytes)]) : bool
  (let
    [size (buf.bytes-length left)]
    [different : u8 (cast 0 : u8)]
    (unless (= size (buf.bytes-length right)) (return false))
    (for [index (iterator.range 0 size)]
      (set!
        different
        (bit-or
          different
          (bit-xor (buf.bytes-ref left index) (buf.bytes-ref right index)))))
    (= different (cast 0 : u8))))

;: Padded RFC 4648 encoding of a bounded canonical public-key blob.
(define (key-base64 [view : (& bytes)]) : String
  (match (base64.encode view (* 4 (/ (+ (max-key-bytes) 2) 3)))
    [(Base64EncodeOk text) (buf.bytes-to-string (buf.as-bytes (& text)))]
    [(Base64EncodeErr _) ""]))

;: OpenSSH SHA256 fingerprint over the exact admitted blob.
(define (fingerprint [view : (& bytes)]) : String
  (when (> (buf.bytes-length view) (max-key-bytes)) (return ""))
  (match (sha.digest view)
    [(Sha256FinalizeErr _) ""]
    [(Sha256FinalizeOk digest)
      (let
        [raw (sha.digest-bytes (& digest))]
        (match (base64.encode (__tl_bytes-view raw 0 32) 44)
          [(Base64EncodeErr _) ""]
          [(Base64EncodeOk text)
            (str_cat.str-cat
              "SHA256:"
              (buf.bytes-to-string
                (buf.bytes-slice-view (buf.as-bytes (& text)) 0 43)))]))]))

;: Counts and first evidence bookkeeping before selecting a decision.
(defstruct Observations
  (rows (Array Evidence 8))
  (records i64)
  (matching i64)
  (decodes i64)
  (compares i64))

;: Keep the earliest occurrence for each category and count every occurrence.
(define (observe!
  [obs : (&mut Observations)]
  [category : Category]
  [source : i64]
  [line : i64]) : unit
  (let
    [index (category-index category)]
    [count (array-ref obs.rows index).count]
    (if (= count 0)
      (set! (array-ref obs.rows index) (Evidence 1 source line))
      (set! (array-ref obs.rows index).count (+ count 1)))))

;: Decode and compare one relevant record, including revoked and CA keys.
(define (classify-key!
  [obs : (&mut Observations)]
  [record : (& parse.KnownHostsRecord)]
  [candidate : (& bytes)]) : Category
  (match record.key
    [(KnownHostsKeyIndeterminate _) (Malformed)]
    [(KnownHostsKeyFields format encoded)
      (+= obs.decodes 1)
      (match (base64.decode (buf.str-as-bytes (& encoded)) (max-key-bytes))
        [(Base64DecodeErr _) (Malformed)]
        [(Base64DecodeOk raw)
          (let
            [view (buf.as-bytes (& raw))]
            (match (blob-format view (& format))
              [(MalformedBlob) (Malformed)]
              [(UnsupportedBlob) (OtherFormat)]
              [(AdmittedBlob)
                (let
                  [equal (equal-blob? candidate view)]
                  (+= obs.compares 1)
                  (match record.marker
                    [(KnownHostsNoMarker)
                      (if equal
                        (ExactOrdinary)
                        (DifferentOrdinary))]
                    [(KnownHostsRevokedMarker)
                      (if equal
                        (ExactRevoked)
                        (DifferentRevoked))]
                    [(KnownHostsCertAuthorityMarker) (CertAuthority)]
                    [(KnownHostsMarkerIndeterminate _) (Unsupported)]))]))])]))

;: Scan every semantic record. Hash and marker facts are independent, so a
;: malformed hash is retained even on a record with an unsupported marker.
(define (observe-policy [policy : (& p Policy)] [candidate : (& bytes)]) : Observations
  (let
    [obs (Observations (make-array Evidence 8) 0 0 0 0)]
    [hash-index : i64 0]
    (for [source (iterator.range 0 policy.count)]
      (let
        [records : (& p parse.KnownHostsRecords)
          (& (array-ref policy.sources source))]
        (for [index (iterator.range 0 (parse.records-len records))]
          (let
            [record : (& p parse.KnownHostsRecord)
              (parse.records-ref records index)]
            [matches (parse.record-selector-matching? record)]
            [malformed : bool false]
            [unsupported : bool false]
            (+= obs.records 1)
            (when
              (hashed.included? record)
              (match (hashed.entry (& policy.hashes) hash-index).status
                [(Compared equal) (set! matches equal)]
                [(UnsupportedVersion) (set! unsupported true)]
                [(MalformedV1) (set! malformed true)]
                [(CompatibilityError) (set! malformed true)]
                [(StructuralOnly) unit])
              (+= hash-index 1))
            (match record.selector
              [(KnownHostsSelectorIndeterminate _) (set! malformed true)]
              [_ unit])
            (match record.marker
              [(KnownHostsMarkerIndeterminate issue)
                (match issue
                  [(KnownHostsUnsupportedMarker) (set! unsupported true)]
                  [_ (set! malformed true)])]
              [_ unit])
            (when
              matches
              (+= obs.matching 1)
              (let
                [category (classify-key! (&mut obs) record candidate)]
                (match category
                  [(Malformed) (set! malformed true)]
                  [_
                    (unless
                      (or malformed unsupported)
                      (observe! (&mut obs) category source record.line))])))
            (when
              malformed
              (observe! (&mut obs) (Malformed) source record.line))
            (when
              unsupported
              (observe! (&mut obs) (Unsupported) source record.line))))))
    obs))

;: Whether a category has any evidence after the complete scan.
(define (observed? [obs : (& Observations)] [category : Category]) : bool
  (> (array-ref obs.rows (category-index category)).count 0))

;: Evaluate the post-signature-verification candidate over the entire policy.
(define (evaluate [policy : (& p Policy)] [candidate : (& c kex.HostCandidate)]) : Report
  (let
    [view : (& c bytes) (kex.candidate-blob candidate)]
    [format (kex.candidate-format candidate)]
    [identity (kex.candidate-identity candidate)]
    ;; Valid hostname and IPv6 spellings are disjoint, so host and port
    ;; determine the full validated identity.
    (unless
      (and
        (= policy.identity.port identity.port)
        (string.eq (& policy.identity.host) (& identity.host)))
      (return (Report (EndpointMismatch) "" 0 0 0 0 0 (make-array Evidence 8))))
    (unless
      (valid-blob? view (& format))
      (return
        (Report (UnsupportedKeyFormat) "" 0 0 0 0 0 (make-array Evidence 8))))
    (let
      [obs (observe-policy policy view)]
      [decision
        (cond
          [(observed? (& obs) (Malformed)) (MalformedPolicy)]
          [(observed? (& obs) (Unsupported))
            (UnsupportedPolicy (Indeterminate))]
          [(observed? (& obs) (ExactRevoked)) (Revoked)]
          [(observed? (& obs) (ExactOrdinary)) (Trusted)]
          [(observed? (& obs) (DifferentOrdinary)) (Changed)]
          [(observed? (& obs) (CertAuthority))
            (UnsupportedPolicy (CertificateAuthorityOnly))]
          [(observed? (& obs) (OtherFormat)) (UnsupportedKeyFormat)]
          [else
            (Unknown
              (Enrollment
                (string.copy (& policy.token))
                format
                (key-base64 view)
                "Verify the host key independently before adding it to your known_hosts policy."))])]
      (Report
        decision
        (fingerprint view)
        obs.records
        obs.matching
        policy.hashes.calls
        obs.decodes
        obs.compares
        obs.rows))))