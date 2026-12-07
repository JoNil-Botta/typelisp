;# Bounded evaluation of parsed OpenSSH hashed known_hosts selectors.
;# Uses SHA-1 only through the dedicated known_hosts compatibility operation.
(import stdlib.base64)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_known_hosts_hmac_sha1 as hmac)
(import stdlib.crypto_secret as secret)
(import stdlib.iterator)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.string)

;: Caller budgets capped by the implementation's hard ceilings.
(defstruct Limits
  (max-records i64)
  (max-candidates i64)
  (max-encoded-bytes i64)
  (max-decoded-bytes i64))

;: Maximum batch size and compatible hash work, including malformed inputs.
(define (default-limits) : Limits
  (Limits 8192 1024 2129920 40960))

;: The hash fact for one record. Structural errors are tracked independently.
(defenum Status
  (StructuralOnly)
  (MalformedV1)
  (UnsupportedVersion)
  (Compared bool)
  (CompatibilityError))

;: A redacted result keyed by source position and source-local semantic ID.
(defstruct Entry
  (source-index i64)
  (semantic-id i64)
  (line i64)
  (structural-indeterminate bool)
  (status Status))

;: Complete ordered entries and exact batch counts. Decoded bytes count all
;: successful Base64 output, including fields rejected for the wrong width.
(defstruct Batch
  (entries (__tl_dyn-array Entry) (:opaque))
  (count i64)
  (candidates i64)
  (encoded-bytes i64)
  (decoded-bytes i64)
  (calls i64)
  (matches i64)
  (malformed i64)
  (unsupported i64)
  (structural i64)
  (errors i64))

;: A batch or a preflight failure with no published results.
(defenum Result
  (:must-use)
  (Complete Batch)
  (Limit)
  (InvalidIdentity))

;: Borrow an entry in the complete batch's live range.
(define (entry [batch : (& b Batch)] [index : i64]) : (& b Entry)
  (& (array-ref batch.entries index)))

;: Whether the record contributes one result slot even without a hash.
(define (included? [record : (& parse.KnownHostsRecord)]) : bool
  (or
    (parse.record-selector-hashed-pending? record)
    (parse.record-indeterminate? record)))

;: An exact decoded compatibility field or rejected base64.
(defenum DecodedField
  (:must-use)
  (:cleanup close-field)
  (Field secret.SecretFixed (:owned))
  (InvalidField))

;: Test-only count of field decode attempts.
(cfg
  test
  (define field-decodes : i64
    0))

;: Accept only canonical RFC 4648 encodings of exactly 20 bytes.
(define (decode-field [text : (& text str)] [decoded : (&mut i64)]) : DecodedField
  (cfg test (+= field-decodes 1))
  (match (base64.decode (buf.str-as-bytes text) 20)
    [(Base64DecodeOk raw)
      (set! (deref decoded) (+ (deref decoded) raw.len))
      (match (secret.fixed-from-bytes (secret.Secret20) (buf.as-bytes (& raw)))
        [(SecretFixedOk field) (Field field)]
        [(SecretFixedErr _) (InvalidField)])]
    [(Base64DecodeErr _) (InvalidField)]))

;: Validate the public syntax, then perform at most one compatibility call.
(define (evaluate-one
  [selector : (& parse.KnownHostsHashedSelector)]
  [identity : (& parse.KnownHostsIdentity)]
  [parser : (& parse.KnownHostsLimits)]
  [decoded : (&mut i64)]) : Status
  (unless (string.eq (& selector.version) "1") (return (UnsupportedVersion)))
  (match (decode-field (& selector.salt-base64) decoded)
    [(InvalidField) (MalformedV1)]
    [(Field salt)
      (match (decode-field (& selector.digest-base64) decoded)
        [(InvalidField)
          (secret.close-fixed salt)
          (MalformedV1)]
        [(Field digest)
          (let
            [result (hmac.matches identity parser (& salt) (& digest))]
            (secret.close-fixed salt)
            (secret.close-fixed digest)
            (match result
              [(KnownHostsHashMatch matched) (Compared matched)]
              [(KnownHostsHashErr _) (CompatibilityError)]))])]))

;: Check the entire count, encoded size, decoded size and call/output bounds
;: before allocation or HMAC. Source order is the order of the input slice.
(define (evaluate
  [sources : (& inputs (Slice parse.KnownHostsRecords))]
  [identity : (& parse.KnownHostsIdentity)]
  [parser : (& parse.KnownHostsLimits)]
  [limits : (& Limits)]) : Result
  (let
    [hard (default-limits)]
    [total : i64 0]
    [count : i64 0]
    [candidates : i64 0]
    [encoded : i64 0]
    [v1 : i64 0]
    (unless
      (and
        (parse.limits-valid? parser)
        (<= 0 limits.max-records)
        (<= limits.max-records hard.max-records)
        (<= 0 limits.max-candidates)
        (<= limits.max-candidates hard.max-candidates)
        (<= 0 limits.max-encoded-bytes)
        (<= limits.max-encoded-bytes hard.max-encoded-bytes)
        (<= 0 limits.max-decoded-bytes)
        (<= limits.max-decoded-bytes hard.max-decoded-bytes)
        (<= (length sources) parse.max-sources))
      (return (Limit)))
    (when (> (string-length identity.host) 1024) (return (InvalidIdentity)))
    (match (parse.lookup-token identity parser)
      [(KnownHostsLookupErr _) (return (InvalidIdentity))]
      [(KnownHostsLookupOk token)
        (when
          (> (string-length (& token)) (hmac.max-token-bytes))
          (return (InvalidIdentity)))])
    (for [source (iterator.range 0 (length sources))]
      (let
        [records : (& inputs parse.KnownHostsRecords)
          (& (array-ref sources source))]
        [size (parse.records-len records)]
        (when (> size (- limits.max-records total)) (return (Limit)))
        (+= total size)
        (for [index (iterator.range 0 size)]
          (let
            [record (parse.records-ref records index)]
            (when (included? record) (+= count 1))
            (match record.selector
              [(KnownHostsHashedPending hash)
                (when (= candidates limits.max-candidates) (return (Limit)))
                (+= candidates 1)
                (let
                  [widths : (Array i64 3)
                    (array
                      (string-length (& hash.version))
                      (string-length (& hash.salt-base64))
                      (string-length (& hash.digest-base64)))]
                  (for [field (iterator.range 0 3)]
                    (let
                      [width (array-ref widths field)]
                      (when
                        (> width (- limits.max-encoded-bytes encoded))
                        (return (Limit)))
                      (+= encoded width))))
                (when
                  (string.eq (& hash.version) "1")
                  (when (= v1 (/ limits.max-decoded-bytes 40)) (return (Limit)))
                  (+= v1 1))]
              [_ unit])))))
    (let
      [entries (__tl_make-array Entry count)]
      [decoded : i64 0]
      [out : i64 0]
      (for [source (iterator.range 0 (length sources))]
        (let
          [records : (& inputs parse.KnownHostsRecords)
            (& (array-ref sources source))]
          (for [index (iterator.range 0 (parse.records-len records))]
            (let
              [record (parse.records-ref records index)]
              (when
                (included? record)
                (set!
                  (array-ref entries out)
                  (Entry
                    source
                    record.semantic-id
                    record.line
                    (parse.record-indeterminate? record)
                    (match record.selector
                      [(KnownHostsHashedPending hash)
                        (evaluate-one (& hash) identity parser (&mut decoded))]
                      [_ (StructuralOnly)])))
                (+= out 1))))))
      ;; Match bits are consumed only after all compatibility calls finish.
      (let
        [calls : i64 0]
        [matches : i64 0]
        [malformed : i64 0]
        [unsupported : i64 0]
        [structural : i64 0]
        [errors : i64 0]
        (for [index (iterator.range 0 count)]
          (let
            [row (& (array-ref entries index))]
            (when row.structural-indeterminate (+= structural 1))
            (match row.status
              [(Compared same)
                (+= calls 1)
                (when same (+= matches 1))]
              [(MalformedV1) (+= malformed 1)]
              [(UnsupportedVersion) (+= unsupported 1)]
              [(CompatibilityError)
                (+= calls 1)
                (+= errors 1)]
              [(StructuralOnly) unit])))
        (Complete
          (Batch
            entries
            count
            candidates
            encoded
            decoded
            calls
            matches
            malformed
            unsupported
            structural
            errors))))))