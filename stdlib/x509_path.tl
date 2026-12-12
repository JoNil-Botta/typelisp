;# Bounded RFC 5280 certification-path construction and validation for TLS
;# server certificates (`id-kp-serverAuth`).
;#
;# `validate` takes a parsed leaf, the peer's other certificates in the order
;# they were sent, an `x509_trust.Anchors` set, `Limits` and an explicit UTC
;# instant in epoch milliseconds. `validate-now` reads the wall clock instead
;# and fails closed with `ClockUnavailable`. Nothing is fetched: no AIA, CRL or
;# OCSP. Success reports `RevocationNotChecked`; it never implies fresh status.
;#
;# Construction is a deterministic depth-first search upward from the leaf.
;# At each certificate it tries matching anchors in set order, then peer
;# certificates in peer order. A candidate issuer's subject Name DER must equal
;# the child's issuer Name DER, and when both sides carry key identifiers the
;# subjectKeyIdentifier must equal the authorityKeyIdentifier keyIdentifier.
;# Each candidate's signature over the child is verified when the edge is
;# taken, so a search makes at most one verification per candidate tried.
;# Byte-identical peer duplicates count once; a certificate already on the
;# path is a cycle. `Limits.max-peers` caps the peer certificates accepted,
;# `Limits.max-depth` the intermediates in one path and
;# `Limits.max-candidates` the issuer candidates tried over the search;
;# exhausting that budget fails the whole search. The first failure met
;# decides the error when no path validates.
;#
;# A trust anchor is policy input: its subject and public key terminate a path.
;# Its own signature, validity, pathLen and EKU are not checked, but its name
;# constraints apply. Store restrictions on an anchor (`x509_trust.Restriction`)
;# can make it unusable for serverAuth; an unrecognised restriction always does.
;# Every other certificate gets RFC 5280 section 6.1 processing with
;# initial-policy-set anyPolicy and initial-explicit-policy false. See
;# docs/x509.md for the exact checks, supported signature algorithms and the
;# documented fail-closed cases. Errors carry a reason and a chain position,
;# never certificate bytes. Service identity (RFC 9525) is a separate step:
;# apply `x509.service-identity` to the leaf after success.
;#
;# ```typelisp
;# (import stdlib.x509_path as path)
;# (define (main) : i64
;#   (if (path.limits-valid? (path.default-limits))
;#     (match (path.category (& (path.NoTrustedIssuer)))
;#       [(path.Construction) 42]
;#       [_ 1])
;#     1))
;# ```
(import stdlib.asn1_der as der)
(import stdlib.byte_buf)
(import stdlib.crypto_ecdsa as ecdsa)
(import stdlib.crypto_rsa_core as rsa)
(import stdlib.crypto_rsa_verify as rsa_verify)
(import stdlib.iterator)
(import stdlib.time as clock)
(import stdlib.vector)
(import stdlib.x509)
(import stdlib.x509_trust as trust)
(import (vector.vector i64 core) as indices)
(import (vector.vector x509.Extension core) as extensions)
(import (vector.vector x509.GeneralName core) as general_names)
(import (vector.vector x509.Constraint core) as constraints)
(import (vector.vector x509.Attribute core) as attributes)
(import (vector.vector der.Range core) as ranges)
(import (vector.vector trust.Restriction core) as restrictions)

;: Search bounds: intermediates per path, issuer candidates per search and
;: peer certificates accepted.
(defstruct Limits
  (max-depth i64)
  (max-candidates i64)
  (max-peers i64))

;: Hard ceiling on `Limits.max-depth`; paths are held in fixed storage.
(define max-depth-ceiling : i64
  32)

;: Hard ceiling on `Limits.max-peers`; duplicate flags are held in fixed
;: storage.
(define max-peers-ceiling : i64
  256)

;: Eight intermediates, 64 issuer candidates and 32 peer certificates.
(define (default-limits) : Limits
  (Limits 8 64 32))

;: True when depth is 0..32, the candidate budget 1..4096 and the peer cap
;: 0..256.
(define (limits-valid? [limits : Limits]) : bool
  (and
    (>= limits.max-depth 0)
    (<= limits.max-depth max-depth-ceiling)
    (>= limits.max-candidates 1)
    (<= limits.max-candidates 4096)
    (>= limits.max-peers 0)
    (<= limits.max-peers max-peers-ceiling)))

;: Why a path failed. Grouped by `category`; payloads never hold certificate
;: bytes. `UnsupportedNameConstraint` names the GeneralName kind (0..8).
;: Anchor reasons name the anchor's source; `AnchorRestrictionUnrecognised`
;: also carries the store property id.
(defenum Reason
  (InvalidLimit)
  (TooManyPeers)
  (NoTrustedIssuer)
  (DepthExceeded)
  (BudgetExhausted)
  (Cycle)
  (UnsupportedAlgorithm)
  (AlgorithmKeyMismatch)
  (InvalidIssuerKey)
  (BadSignature)
  (NotYetValid)
  (Expired)
  (NotCa)
  (PathLengthExceeded)
  (KeyUsageMissing)
  (ServerAuthMissing)
  (NameNotPermitted)
  (NameExcluded)
  (UnsupportedNameConstraint i64)
  (UnknownCriticalExtension)
  (UnsupportedPolicyConstraint)
  (AnchorEkuRestricted trust.Source)
  (AnchorDisallowedAfter trust.Source)
  (AnchorRestrictionUnrecognised i64 trust.Source)
  (ClockUnavailable))

;: Error families: path search, signatures, validity time, certificate policy,
;: anchor trust and the clock.
(defenum Category
  (Construction)
  (Signature)
  (Validity)
  (Policy)
  (Trust)
  (Clock))

;: A failure and its chain position: 0 is the leaf, 1.. the intermediates in
;: leaf-upward order, one past the last intermediate the anchor, -1 none.
(defstruct Error
  (reason Reason)
  (position i64))

;: Revocation status of a validated path. Only `RevocationNotChecked` exists:
;: this module performs no CRL or OCSP processing.
(defenum Revocation
  (RevocationNotChecked))

;: A validated path. `anchor` indexes the anchor set, `intermediates` holds
;: peer indices in leaf-upward order, and `leaf-spki` locates the leaf's
;: authenticated SubjectPublicKeyInfo for the TLS CertificateVerify check.
(defstruct Verified
  (anchor i64)
  (intermediates indices.Vec)
  (leaf-spki der.Range)
  (revocation Revocation))

;: A validated path or one error.
(defenum Result
  (PathOk Verified)
  (PathErr Error))

;: Internal outcome of one check.
(defenum Check
  (Pass)
  (Fail Reason))

;: Internal depth-first search state; `path` holds peer indices leaf-upward
;: and `duplicate` marks peers that repeat the leaf or an earlier peer.
(defstruct Search
  (path (Array i64 32))
  (duplicate (Array bool 256))
  (depth i64)
  (budget i64)
  (exhausted bool)
  (recorded bool)
  (error Error)
  (anchor i64))

;: The family of a failure reason.
(define (category [reason : (& Reason)]) : Category
  (match reason
    [(or (InvalidLimit) (TooManyPeers) (NoTrustedIssuer) (DepthExceeded)
         (BudgetExhausted) (Cycle))
      (Construction)]
    [(or (UnsupportedAlgorithm) (AlgorithmKeyMismatch) (InvalidIssuerKey)
         (BadSignature))
      (Signature)]
    [(or (NotYetValid) (Expired)) (Validity)]
    [(or (AnchorEkuRestricted _) (AnchorDisallowedAfter _)
         (AnchorRestrictionUnrecognised _ _))
      (Trust)]
    [(ClockUnavailable) (Clock)]
    [_ (Policy)]))

;: Owned copy of a reason, copying any anchor source label.
(define (copy-reason [reason : (& Reason)]) : Reason
  (match reason
    [(AnchorEkuRestricted source)
      (AnchorEkuRestricted (trust.copy-source source))]
    [(AnchorDisallowedAfter source)
      (AnchorDisallowedAfter (trust.copy-source source))]
    [(AnchorRestrictionUnrecognised id source)
      (AnchorRestrictionUnrecognised id (trust.copy-source source))]
    [(InvalidLimit) (InvalidLimit)]
    [(TooManyPeers) (TooManyPeers)]
    [(NoTrustedIssuer) (NoTrustedIssuer)]
    [(DepthExceeded) (DepthExceeded)]
    [(BudgetExhausted) (BudgetExhausted)]
    [(Cycle) (Cycle)]
    [(UnsupportedAlgorithm) (UnsupportedAlgorithm)]
    [(AlgorithmKeyMismatch) (AlgorithmKeyMismatch)]
    [(InvalidIssuerKey) (InvalidIssuerKey)]
    [(BadSignature) (BadSignature)]
    [(NotYetValid) (NotYetValid)]
    [(Expired) (Expired)]
    [(NotCa) (NotCa)]
    [(PathLengthExceeded) (PathLengthExceeded)]
    [(KeyUsageMissing) (KeyUsageMissing)]
    [(ServerAuthMissing) (ServerAuthMissing)]
    [(NameNotPermitted) (NameNotPermitted)]
    [(NameExcluded) (NameExcluded)]
    [(UnsupportedNameConstraint kind) (UnsupportedNameConstraint kind)]
    [(UnknownCriticalExtension) (UnknownCriticalExtension)]
    [(UnsupportedPolicyConstraint) (UnsupportedPolicyConstraint)]
    [(ClockUnavailable) (ClockUnavailable)]))

;: Stable kebab-case name of a reason, without its payload.
(define (reason-name [reason : (& Reason)]) : String
  (match reason
    [(InvalidLimit) "invalid-limit"]
    [(TooManyPeers) "too-many-peers"]
    [(NoTrustedIssuer) "no-trusted-issuer"]
    [(DepthExceeded) "depth-exceeded"]
    [(BudgetExhausted) "budget-exhausted"]
    [(Cycle) "cycle"]
    [(UnsupportedAlgorithm) "unsupported-algorithm"]
    [(AlgorithmKeyMismatch) "algorithm-key-mismatch"]
    [(InvalidIssuerKey) "invalid-issuer-key"]
    [(BadSignature) "bad-signature"]
    [(NotYetValid) "not-yet-valid"]
    [(Expired) "expired"]
    [(NotCa) "not-ca"]
    [(PathLengthExceeded) "path-length-exceeded"]
    [(KeyUsageMissing) "key-usage-missing"]
    [(ServerAuthMissing) "server-auth-missing"]
    [(NameNotPermitted) "name-not-permitted"]
    [(NameExcluded) "name-excluded"]
    [(UnsupportedNameConstraint _) "unsupported-name-constraint"]
    [(UnknownCriticalExtension) "unknown-critical-extension"]
    [(UnsupportedPolicyConstraint) "unsupported-policy-constraint"]
    [(AnchorEkuRestricted _) "anchor-eku-restricted"]
    [(AnchorDisallowedAfter _) "anchor-disallowed-after"]
    [(AnchorRestrictionUnrecognised _ _) "anchor-restriction-unrecognised"]
    [(ClockUnavailable) "clock-unavailable"]))

;; ---------------------------------------------------------------------------
;; Certificate facts
;: The certificate's exact DER bytes.
(define (der-bytes [certificate : (& certificate x509.Certificate)]) : (&
    certificate
    bytes)
  (byte_buf.as-bytes (& certificate.der)))

;: True when two certificates have identical DER.
(define (same-der?
  [left : (& l x509.Certificate)]
  [right : (& r x509.Certificate)]) : bool
  (trust.bytes-equal? (der-bytes left) (der-bytes right)))

;: The child's issuer Name equals the candidate's subject Name, and the key
;: identifiers agree when both are present.
(define (issued-by?
  [child : (& c x509.Certificate)]
  [parent : (& c x509.Certificate)]) : bool
  (let
    [issuer : der.Range
      (der.Range child.issuer.encoded.start child.issuer.encoded.length)]
    [subject : der.Range
      (der.Range parent.subject.encoded.start parent.subject.encoded.length)]
    [authority : der.Range
      (der.Range
        child.authority-key-id.key-id.start
        child.authority-key-id.key-id.length)]
    [key-id : der.Range
      (der.Range parent.subject-key-id.start parent.subject-key-id.length)]
    (when
      (not
        (trust.bytes-equal? (x509.view child issuer) (x509.view parent subject)))
      (return false))
    (when (or (= authority.length 0) (= key-id.length 0)) (return true))
    (trust.bytes-equal? (x509.view child authority) (x509.view parent key-id))))

;: True when the issuer Name DER equals the subject Name DER.
(define (self-issued? [certificate : (& c x509.Certificate)]) : bool
  (trust.bytes-equal?
    (x509.view
      certificate
      (der.Range
        certificate.issuer.encoded.start
        certificate.issuer.encoded.length))
    (x509.view
      certificate
      (der.Range
        certificate.subject.encoded.start
        certificate.subject.encoded.length))))

;: id-kp-serverAuth and anyExtendedKeyUsage OID contents.
(define (server-auth-oid) : String
  "2b06010505070301")

;: anyExtendedKeyUsage (2.5.29.37.0) OID content.
(define (any-eku-oid) : String
  "551d2500")

;: An absent EKU allows every purpose; a present one must list serverAuth or
;: anyExtendedKeyUsage.
(define (server-auth-allowed? [certificate : (& c x509.Certificate)]) : bool
  (let
    [items : (& c (Slice der.Range))
      (ranges.view (& certificate.extended-key-usage))]
    (when (= (length items) 0) (return true))
    (for [index (iterator.range 0 (length items))]
      (let
        [oid : der.Range
          (der.Range
            (array-ref items index).start
            (array-ref items index).length)]
        (when
          (or
            (x509.oid-is? (der-bytes certificate) oid (server-auth-oid))
            (x509.oid-is? (der-bytes certificate) oid (any-eku-oid)))
          (return true))))
    false))

;; ---------------------------------------------------------------------------
;; Signatures
;: rsaEncryption OID content.
(define (rsa-encryption-oid) : String
  "2a864886f70d010101")

;: Whether `content` is exactly the bytes spelled by lowercase `hex`.
(define (content-is? [content : (& bytes)] [hex : String]) : bool
  (x509.oid-is? content (der.Range 0 (byte_buf.bytes-length content)) hex))

;: RSASSA-PSS OID content.
(define (rsa-pss-oid) : String
  "2a864886f70d01010a")

;: id-ecPublicKey OID content.
(define (ec-public-key-oid) : String
  "2a8648ce3d0201")

;: The RSASSA-PSS parameters supported for `hash`: that hash, MGF1 over it, a
;: salt of its length and the default trailer 1. Each hash identifier may
;: independently omit its NULL parameters (RFC 4055 section 2.1).
(define (pss-parameters?
  [parameters : (& bytes)]
  [hash : (& rsa_verify.RsaHash)]) : bool
  (let
    [outer (der.cursor 0 (byte_buf.bytes-length parameters))]
    [sequence (der.expect! parameters (&mut outer) 0 16 true)]
    [fields (der.cursor sequence.content sequence.end)]
    [digest (der.expect! parameters (&mut fields) 2 0 true)]
    [mask (der.expect! parameters (&mut fields) 2 1 true)]
    [salt (der.expect! parameters (&mut fields) 2 2 true)]
    [position mask.content]
    [mgf
      (x509.next-algorithm! parameters (&mut fields) (&mut position) mask.end)]
    [identifiers (array (der.contents digest) mgf.parameters)]
    (der.finish! (&mut outer))
    (der.finish! (&mut fields))
    (x509.complete! (&mut fields) position mask.end)
    (unless
      (and
        (not outer.failed)
        (not fields.failed)
        (x509.oid-is? parameters mgf.oid "2a864886f70d010108"))
      (return false))
    (for [identifier (& identifiers)]
      (let
        [start identifier.start]
        [end (+ start identifier.length)]
        [algorithm
          (x509.next-algorithm! parameters (&mut fields) (&mut start) end)]
        [oid : String
          (match hash
            [(rsa_verify.RsaSha256) "608648016503040201"]
            [(rsa_verify.RsaSha384) "608648016503040202"]
            [(rsa_verify.RsaSha512) (return false)])]
        (unless
          (and
            (not fields.failed)
            (= start end)
            (x509.oid-is? parameters algorithm.oid oid)
            (or
              (= algorithm.parameters.length 0)
              (x509.oid-is? parameters algorithm.parameters "0500")))
          (return false))))
    (set! position salt.content)
    (and
      (=
        (x509.next-small! parameters (&mut fields) (&mut position) salt.end)
        (rsa_verify.hash-length hash))
      (not fields.failed)
      (= position salt.end))))

;: A supported certificate signature: the algorithm family and its hash.
(defenum Scheme
  (RsaPkcs1 rsa_verify.RsaHash)
  (RsaPss rsa_verify.RsaHash)
  (Ecdsa ecdsa.EcdsaHash)
  (UnsupportedScheme))

;: The certificate's exact bytes in a parsed range.
(define (range-view
  [certificate : (& c x509.Certificate)]
  [range : (& der.Range)]) : (& c bytes)
  (x509.view certificate (der.Range range.start range.length)))

;: The scheme of `child`'s signature. The parameters must be exactly what the
;: algorithm's specification requires: an encoded NULL for RSA PKCS#1 v1.5
;: (RFC 4055), absent for ECDSA (RFC 5758), one supported profile for RSA-PSS.
(define (signature-scheme [child : (& x509.Certificate)]) : Scheme
  (let
    [oid (range-view child (& child.signature-algorithm.oid))]
    [parameters (range-view child (& child.signature-algorithm.parameters))]
    [null-parameters? : bool (content-is? parameters "0500")]
    [absent? : bool (= (byte_buf.bytes-length parameters) 0)]
    (cond
      ;; sha256WithRSAEncryption, sha384WithRSAEncryption.
      [(and null-parameters? (content-is? oid "2a864886f70d01010b"))
        (RsaPkcs1 (rsa_verify.RsaSha256))]
      [(and null-parameters? (content-is? oid "2a864886f70d01010c"))
        (RsaPkcs1 (rsa_verify.RsaSha384))]
      ;; ecdsa-with-SHA256, ecdsa-with-SHA384.
      [(and absent? (content-is? oid "2a8648ce3d040302"))
        (Ecdsa (ecdsa.EcdsaSha256))]
      [(and absent? (content-is? oid "2a8648ce3d040303"))
        (Ecdsa (ecdsa.EcdsaSha384))]
      [(content-is? oid (rsa-pss-oid))
        (cond
          [(pss-parameters? parameters (& (rsa_verify.RsaSha256)))
            (RsaPss (rsa_verify.RsaSha256))]
          [(pss-parameters? parameters (& (rsa_verify.RsaSha384)))
            (RsaPss (rsa_verify.RsaSha384))]
          [else (UnsupportedScheme)])]
      [else (UnsupportedScheme)])))

;: Whether the certificate's subject key is an rsaEncryption key.
(define (rsa-encryption-key? [certificate : (& x509.Certificate)]) : bool
  (content-is?
    (range-view certificate (& certificate.public-key-algorithm.oid))
    (rsa-encryption-oid)))

;: Parse the issuer's RSAPublicKey; the strict certificate parser has already
;: validated its two canonical nonnegative INTEGERs.
(define (rsa-key [issuer : (& i x509.Certificate)]) : rsa.ResultRsaPublicKey
  (let
    [key (range-view issuer (& issuer.public-key))]
    [state : der.Cursor (der.cursor 0 (byte_buf.bytes-length key))]
    [outer : der.Tlv (der.read! key (&mut state))]
    [inner : der.Cursor (der.cursor outer.content outer.end)]
    [modulus : der.Tlv (der.read! key (&mut inner))]
    [exponent : der.Tlv (der.read! key (&mut inner))]
    [start : i64 modulus.content]
    (when
      (and
        (> (- modulus.end start) 1)
        (= (byte_buf.bytes-ref key start) (cast 0 : u8)))
      (set! start (+ start 1)))
    (rsa.parse-public-key
      (byte_buf.bytes-slice-view key start (- modulus.end start))
      (byte_buf.bytes-slice-view
        key
        exponent.content
        (- exponent.end exponent.content)))))

;: Only `RsaVerifyOk` passes; every other outcome is a bad signature.
(define (rsa-check [result : rsa_verify.RsaVerifyResult]) : Check
  (match result
    [(rsa_verify.RsaVerifyOk) (Pass)]
    [_ (Fail (BadSignature))]))

;: A certificate's ECDSA public key.
(defenum EcKeyResult
  (EcKeyOk ecdsa.PublicKey)
  ;; The subject key is not an id-ecPublicKey.
  (EcKeyOtherAlgorithm)
  (EcKeyUnsupportedCurve)
  ;; The point is malformed, off the curve or at infinity.
  (EcKeyInvalid))

;: The certificate's subject key as a validated point on `curve`.
(define (ec-point
  [certificate : (& x509.Certificate)]
  [curve : ecdsa.NamedCurve]) : EcKeyResult
  (match (ecdsa.public-key-parse
    curve
    (range-view certificate (& certificate.public-key)))
    [(PublicKeyErr _) (EcKeyInvalid)]
    [(PublicKeyOk key) (EcKeyOk key)]))

;: The validated P-256 or P-384 subject public key of a certificate. The
;: parameters must name the curve.
(define (ec-key [certificate : (& x509.Certificate)]) : EcKeyResult
  (let
    [oid (range-view certificate (& certificate.public-key-algorithm.oid))]
    [parameters
      (range-view certificate (& certificate.public-key-algorithm.parameters))]
    (cond
      [(not (content-is? oid (ec-public-key-oid))) (EcKeyOtherAlgorithm)]
      [(content-is? parameters "06082a8648ce3d030107")
        (ec-point certificate (ecdsa.Secp256r1))]
      [(content-is? parameters "06052b81040022")
        (ec-point certificate (ecdsa.Secp384r1))]
      [else (EcKeyUnsupportedCurve)])))

;: Verify `child`'s signature with `issuer`'s public key: RSA PKCS#1 v1.5,
;: RSA-PSS and ECDSA on P-256 or P-384, each with SHA-256 or SHA-384. X.509
;: names the ECDSA hash independently of the curve (RFC 5758 section 3.2), so
;: either hash is accepted under either curve. Anything else is `UnsupportedAlgorithm` and is never treated as verified.
(define (verify-signature
  [child : (& c x509.Certificate)]
  [issuer : (& i x509.Certificate)]) : Check
  (let
    [message (range-view child (& child.tbs))]
    [signature (range-view child (& child.signature))]
    [key-oid (range-view issuer (& issuer.public-key-algorithm.oid))]
    [key-parameters
      (range-view issuer (& issuer.public-key-algorithm.parameters))]
    [rsa-encryption? : bool (rsa-encryption-key? issuer)]
    (match (signature-scheme child)
      [(UnsupportedScheme) (Fail (UnsupportedAlgorithm))]
      [(RsaPkcs1 hash)
        (if rsa-encryption?
          (match (rsa-key issuer)
            [(rsa.ErrRsaPublicKey _) (Fail (InvalidIssuerKey))]
            [(rsa.OkRsaPublicKey key)
              (rsa-check
                (rsa_verify.verify-pkcs1 (& hash) (& key) message signature))])
          (Fail (AlgorithmKeyMismatch)))]
      [(RsaPss hash)
        (if (or
          rsa-encryption?
          (and
            (content-is? key-oid (rsa-pss-oid))
            (or
              (= (byte_buf.bytes-length key-parameters) 0)
              (pss-parameters? key-parameters (& hash)))))
          (match (rsa-key issuer)
            [(rsa.ErrRsaPublicKey _) (Fail (InvalidIssuerKey))]
            [(rsa.OkRsaPublicKey key)
              (rsa-check
                (rsa_verify.verify-pss (& hash) (& key) message signature))])
          (Fail (AlgorithmKeyMismatch)))]
      [(Ecdsa hash)
        (match (ec-key issuer)
          [(EcKeyOtherAlgorithm) (Fail (AlgorithmKeyMismatch))]
          [(EcKeyUnsupportedCurve) (Fail (UnsupportedAlgorithm))]
          [(EcKeyInvalid) (Fail (InvalidIssuerKey))]
          [(EcKeyOk key)
            (match (ecdsa.verify (& key) hash message signature)
              [(ecdsa.EcdsaValid) (Pass)]
              [_ (Fail (BadSignature))])])])))

;; ---------------------------------------------------------------------------
;; Extensions
;: Basic-constraints, key-usage, EKU, SAN, name-constraints, key-identifier and
;: certificatePolicies extensions are understood when critical. Policy OIDs
;: never change the outcome with initial-explicit-policy false, except a
;: policyConstraints requireExplicitPolicy (rejected wherever it appears);
;: critical policyMappings and inhibitAnyPolicy are rejected because this
;: module does not process them.
(define (extensions-check [certificate : (& c x509.Certificate)]) : Check
  (let
    [items : (& c (Slice x509.Extension))
      (extensions.view (& certificate.extensions))]
    (for [index (iterator.range 0 (length items))]
      (let
        [extension : (& c x509.Extension) (& (array-ref items index))]
        [kind : i64 extension.kind]
        (cond
          [(= kind 36)
            (when
              (requires-explicit-policy?
                certificate
                (der.Range extension.value.start extension.value.length))
              (return (Fail (UnsupportedPolicyConstraint))))]
          [(not extension.critical) unit]
          [(or (= kind 33) (= kind 54))
            (return (Fail (UnsupportedPolicyConstraint)))]
          [(not
              (or
                (= kind 14)
                (= kind 15)
                (= kind 17)
                (= kind 19)
                (= kind 30)
                (= kind 32)
                (= kind 35)
                (= kind 37)))
            (return (Fail (UnknownCriticalExtension)))]
          [else unit])))
    (Pass)))

;: True when a PolicyConstraints value carries requireExplicitPolicy ([0]) or
;: does not decode.
(define (requires-explicit-policy?
  [certificate : (& c x509.Certificate)]
  [value : der.Range]) : bool
  (let
    [input : (& c bytes) (der-bytes certificate)]
    [state : der.Cursor (der.cursor value.start (+ value.start value.length))]
    [outer : der.Tlv (der.read! input (&mut state))]
    (when (or state.failed (!= outer.tag 16)) (return true))
    (let
      [inner : der.Cursor (der.cursor outer.content outer.end)]
      (while (< inner.position inner.end)
        (let
          [field : der.Tlv (der.read! input (&mut inner))]
          (when inner.failed (return true))
          (when (and (= field.tag-class 2) (= field.tag 0)) (return true))))
      false)))

;; ---------------------------------------------------------------------------
;; Name constraints
;: ASCII lowercase of one byte; other bytes are unchanged.
(define (ascii-lower [byte : u8]) : u8
  (if (and (>= byte (cast 65 : u8)) (<= byte (cast 90 : u8)))
    (+ byte (cast 32 : u8))
    byte))

;: Case-insensitive: `name` ends with `suffix`.
(define (ends-with? [name : (& bytes)] [suffix : (& bytes)]) : bool
  (let
    [name-length : i64 (byte_buf.bytes-length name)]
    [suffix-length : i64 (byte_buf.bytes-length suffix)]
    (when (> suffix-length name-length) (return false))
    (for [index (iterator.range 0 suffix-length)]
      (when
        (!=
          (ascii-lower
            (byte_buf.bytes-ref name (+ (- name-length suffix-length) index)))
          (ascii-lower (byte_buf.bytes-ref suffix index)))
        (return false)))
    true))

;: `name` without one final root dot, which `x509.service-identity` also
;: drops before matching.
(define (without-root-dot [name : (& n bytes)]) : (& n bytes)
  (let
    [length : i64 (byte_buf.bytes-length name)]
    (if (and
      (> length 0)
      (= (byte_buf.bytes-ref name (- length 1)) (cast 46 : u8)))
      (byte_buf.bytes-slice-view name 0 (- length 1))
      name)))

;: `name` lies in the DNS subtree `base`, both without one final root dot: an
;: empty base matches every name, a leading-dot base only strict subdomains,
;: any other base itself and its subdomains.
(define (dns-in-subtree?
  [dotted-name : (& n bytes)]
  [dotted-base : (& b bytes)]) : bool
  (let
    [name : (& n bytes) (without-root-dot dotted-name)]
    [base : (& b bytes) (without-root-dot dotted-base)]
    [name-length : i64 (byte_buf.bytes-length name)]
    [base-length : i64 (byte_buf.bytes-length base)]
    (cond
      [(= base-length 0) true]
      [(= (byte_buf.bytes-ref base 0) (cast 46 : u8))
        (and (> name-length base-length) (ends-with? name base))]
      [(= name-length base-length) (ends-with? name base)]
      [else
        (and
          (> name-length base-length)
          (ends-with? name base)
          (=
            (byte_buf.bytes-ref name (- (- name-length base-length) 1))
            (cast 46 : u8)))])))

;: A wildcard name `*.rest` could stand for a name inside the excluded subtree
;: `base`: conservatively, when the base (without a leading dot) lies inside
;: `rest`'s subdomains.
(define (wildcard-may-cover? [name : (& n bytes)] [base : (& b bytes)]) : bool
  (let
    [name-length : i64 (byte_buf.bytes-length name)]
    [base-length : i64 (byte_buf.bytes-length base)]
    (when
      (or
        (< name-length 3)
        (!= (byte_buf.bytes-ref name 0) (cast 42 : u8))
        (!= (byte_buf.bytes-ref name 1) (cast 46 : u8)))
      (return false))
    (when (= base-length 0) (return true))
    (let
      [rest : (& n bytes) (byte_buf.bytes-slice-view name 2 (- name-length 2))]
      [plain : (& b bytes)
        (if (= (byte_buf.bytes-ref base 0) (cast 46 : u8))
          (byte_buf.bytes-slice-view base 1 (- base-length 1))
          base)]
      (dns-in-subtree? plain rest))))

;: An iPAddress of 4/16 octets against an address-and-mask of 8/32 octets.
(define (ip-in-subtree? [address : (& bytes)] [subtree : (& bytes)]) : bool
  (let
    [width : i64 (byte_buf.bytes-length address)]
    (when (!= (* 2 width) (byte_buf.bytes-length subtree)) (return false))
    (for [index (iterator.range 0 width)]
      (let
        [mask : u8 (byte_buf.bytes-ref subtree (+ width index))]
        (when
          (!=
            (bit-and (byte_buf.bytes-ref address index) mask)
            (bit-and (byte_buf.bytes-ref subtree index) mask))
          (return false))))
    true))

;: True when `constraint` (DNS or IP) covers `name` of the same kind.
(define (in-subtree?
  [subject : (& s x509.Certificate)]
  [name : (& s x509.GeneralName)]
  [authority : (& a x509.Certificate)]
  [constraint : (& a x509.Constraint)]) : bool
  (let
    [value : (& s bytes)
      (x509.view subject (der.Range name.value.start name.value.length))]
    [base : (& a bytes)
      (x509.view
        authority
        (der.Range constraint.base.value.start constraint.base.value.length))]
    (cond
      [(not (= name.kind 2)) (ip-in-subtree? value base)]
      [(dns-in-subtree? value base) true]
      [constraint.excluded (wildcard-may-cover? value base)]
      [else false])))

;: PKCS#9 emailAddress attribute OID content.
(define (email-attribute-oid) : String
  "2a864886f70d010901")

;: True when `subject` has names of GeneralName `kind` to constrain. The
;: subject Name counts as a directoryName when nonempty, and an emailAddress
;: attribute counts as an rfc822Name.
(define (has-names-of-kind? [subject : (& c x509.Certificate)] [kind : i64]) : bool
  (let
    [names : (& c (Slice x509.GeneralName))
      (general_names.view (& subject.subject-alt-names))]
    [attributes : (& c (Slice x509.Attribute))
      (attributes.view (& subject.subject.attributes))]
    (for [index (iterator.range 0 (length names))]
      (when (= (array-ref names index).kind kind) (return true)))
    (when (and (= kind 4) (> (length attributes) 0)) (return true))
    (when
      (= kind 1)
      (for [index (iterator.range 0 (length attributes))]
        (when
          (x509.oid-is?
            (der-bytes subject)
            (der.Range
              (array-ref attributes index).oid.start
              (array-ref attributes index).oid.length)
            (email-attribute-oid))
          (return true))))
    false))

;: Apply `authority`'s name constraints to `subject`'s SAN names. DNS and IP
;: subtrees are evaluated; any other constrained kind fails closed when the
;: subject has names of that kind.
(define (names-check
  [subject : (& s x509.Certificate)]
  [authority : (& a x509.Certificate)]) : Check
  (let
    [subtrees : (& a (Slice x509.Constraint))
      (constraints.view (& authority.name-constraints))]
    [names : (& s (Slice x509.GeneralName))
      (general_names.view (& subject.subject-alt-names))]
    (for [index (iterator.range 0 (length subtrees))]
      (let
        [kind : i64 (array-ref subtrees index).base.kind]
        (when
          (and (!= kind 2) (!= kind 7) (has-names-of-kind? subject kind))
          (return (Fail (UnsupportedNameConstraint kind))))))
    (for [name-index (iterator.range 0 (length names))]
      (let
        [name : (& s x509.GeneralName) (& (array-ref names name-index))]
        (when
          (or (= name.kind 2) (= name.kind 7))
          (let
            [permitted-seen : bool false]
            [permitted-match : bool false]
            (for [index (iterator.range 0 (length subtrees))]
              (let
                [constraint : (& a x509.Constraint)
                  (& (array-ref subtrees index))]
                (when
                  (= constraint.base.kind name.kind)
                  (if constraint.excluded
                    (when
                      (in-subtree? subject name authority constraint)
                      (return (Fail (NameExcluded))))
                    (begin
                      (set! permitted-seen true)
                      (when
                        (in-subtree? subject name authority constraint)
                        (set! permitted-match true)))))))
            (when
              (and permitted-seen (not permitted-match))
              (return (Fail (NameNotPermitted))))))))
    (Pass)))

;; ---------------------------------------------------------------------------
;; Anchor restrictions
;: First epoch millisecond at or after a Windows FILETIME cutoff.
(define (filetime-ms [ticks : i64]) : i64
  (+
    (- (/ ticks 10000) 11644473600000)
    (if (> (% ticks 10000) 0)
      1
      0)))

;: True when a validated SEQUENCE OF OID names serverAuth.
(define (lists-server-auth? [list : (& l byte_buf.ByteBuf)]) : bool
  (let
    [input : (& l bytes) (byte_buf.as-bytes list)]
    [state : der.Cursor (der.cursor 0 (byte_buf.bytes-length input))]
    [outer : der.Tlv (der.read! input (&mut state))]
    [inner : der.Cursor (der.cursor outer.content outer.end)]
    (while (and (not inner.failed) (< inner.position inner.end))
      (let
        [entry : der.Range (der.contents (der.read! input (&mut inner)))]
        (when
          (and
            (not inner.failed)
            (or
              (x509.oid-is? input entry (server-auth-oid))
              (x509.oid-is? input entry (any-eku-oid))))
          (return true))))
    false))

;: Whether the anchor may terminate a serverAuth path for `leaf`. An EKU
;: allow-list must name serverAuth, a deny-list must not; a malformed list
;: fails closed. Each cutoff applies independently using its own clock and
;: usage scope. Unrecognised kinds fail closed.
(define (anchor-check
  [anchor : (& a trust.Anchor)]
  [leaf : (& l x509.Certificate)]
  [now-ms : i64]) : Check
  (let
    [items : (& a (Slice trust.Restriction))
      (restrictions.view (& anchor.restrictions))]
    (for [index (iterator.range 0 (length items))]
      (match (& (array-ref items index))
        [(trust.Unrecognised id _)
          (return
            (Fail
              (AnchorRestrictionUnrecognised
                id
                (trust.copy-source (& anchor.source)))))]
        [(trust.EkuAllow list)
          (when
            (or
              (not (trust.oid-list-valid? (byte_buf.as-bytes list)))
              (not (lists-server-auth? list)))
            (return
              (Fail (AnchorEkuRestricted (trust.copy-source (& anchor.source))))))]
        [(trust.EkuDeny list)
          (when
            (or
              (not (trust.oid-list-valid? (byte_buf.as-bytes list)))
              (lists-server-auth? list))
            (return
              (Fail (AnchorEkuRestricted (trust.copy-source (& anchor.source))))))]
        [(trust.DisallowedAfter ticks clock usages)
          (let
            [instant : i64
              (match clock
                [(trust.Issuance) leaf.not-before.epoch-ms]
                [(trust.ValidationTime) now-ms])]
            [applies : bool
              (match usages
                [(trust.AllUsages) true]
                [(trust.OnlyUsages list)
                  (unless
                    (trust.oid-list-valid? (byte_buf.as-bytes list))
                    (return
                      (Fail
                        (AnchorEkuRestricted
                          (trust.copy-source (& anchor.source))))))
                  (lists-server-auth? list)])]
            (when
              (and applies (>= instant (filetime-ms ticks)))
              (return
                (Fail
                  (AnchorDisallowedAfter (trust.copy-source (& anchor.source)))))))]))
    (Pass)))

;; ---------------------------------------------------------------------------
;; Path validation (RFC 5280 section 6.1)
;: Certificate at chain position `position` (0 the leaf, then the path).
(define (at
  [leaf : (& c x509.Certificate)]
  [peers : (& c (Slice x509.Certificate))]
  [search : (& Search)]
  [position : i64]) : (& c x509.Certificate)
  (if (= position 0)
    leaf
    (& (array-ref peers (array-ref search.path (- position 1))))))

;: Issuer of chain position `position`: the next certificate or the anchor.
(define (issuer-at
  [leaf : (& c x509.Certificate)]
  [peers : (& c (Slice x509.Certificate))]
  [anchor : (& c x509.Certificate)]
  [search : (& Search)]
  [position : i64]) : (& c x509.Certificate)
  (if (= position search.depth)
    anchor
    (at leaf peers search (+ position 1))))

;: A failure result at chain position `position`.
(define (fail-at [reason : Reason] [position : i64]) : Result
  (PathErr (Error reason position)))

;: Validate the current search path ending at `anchor`, top-down. Signatures
;: were already verified as `extend!` took each edge.
(define (validate-path
  [leaf : (& c x509.Certificate)]
  [peers : (& c (Slice x509.Certificate))]
  [anchor : (& c x509.Certificate)]
  [search : (& Search)]
  [now-ms : i64]) : Result
  (let
    [top : i64 search.depth]
    (for [step (iterator.range 0 (+ top 1))]
      (let
        [position : i64 (- top step)]
        [certificate : (& c x509.Certificate) (at leaf peers search position)]
        [issuer : (& c x509.Certificate)
          (issuer-at leaf peers anchor search position)]
        (when
          (not
            (trust.bytes-equal?
              (x509.view
                certificate
                (der.Range
                  certificate.issuer.encoded.start
                  certificate.issuer.encoded.length))
              (x509.view
                issuer
                (der.Range
                  issuer.subject.encoded.start
                  issuer.subject.encoded.length))))
          (return (fail-at (NoTrustedIssuer) position)))
        (when
          (< now-ms certificate.not-before.epoch-ms)
          (return (fail-at (NotYetValid) position)))
        (when
          (>= now-ms (+ certificate.not-after.epoch-ms 1000))
          (return (fail-at (Expired) position)))
        (match (extensions-check certificate)
          [(Fail reason) (return (fail-at reason position))]
          [(Pass) unit])
        (when
          (or (= position 0) (not (self-issued? certificate)))
          (for [above (iterator.range (+ position 1) (+ top 2))]
            (let
              [authority : (& c x509.Certificate)
                (if (> above top)
                  anchor
                  (at leaf peers search above))]
              (match (names-check certificate authority)
                [(Fail reason) (return (fail-at reason position))]
                [(Pass) unit]))))
        (if (> position 0)
          (begin
            (when
              (not
                (and
                  certificate.basic-constraints.present
                  certificate.basic-constraints.ca))
              (return (fail-at (NotCa) position)))
            (when
              (and
                (>= certificate.key-usage 0)
                (= (bit-and certificate.key-usage (shl 1 5)) 0))
              (return (fail-at (KeyUsageMissing) position)))
            (when
              (>= certificate.basic-constraints.path-length 0)
              (let
                [below : i64 0]
                (for [lower (iterator.range 1 position)]
                  (when
                    (not (self-issued? (at leaf peers search lower)))
                    (set! below (+ below 1))))
                (when
                  (> below certificate.basic-constraints.path-length)
                  (return (fail-at (PathLengthExceeded) position))))))
          (when
            (and
              (>= certificate.key-usage 0)
              (= (bit-and certificate.key-usage 1) 0))
            (return (fail-at (KeyUsageMissing) position))))
        (when
          (not (server-auth-allowed? certificate))
          (return (fail-at (ServerAuthMissing) position)))))
    (PathOk
      (Verified
        search.anchor
        (indices.with-capacity 0)
        (der.Range leaf.spki.start leaf.spki.length)
        (RevocationNotChecked)))))

;; ---------------------------------------------------------------------------
;; Path construction
;: Keep the first failure the search meets.
(define (record! [search : (&mut Search)] [reason : Reason] [position : i64]) : unit
  (when
    (not search.recorded)
    (set! search.recorded true)
    (set! search.error (Error reason position))))

;: Record a path validation error unless one is already kept.
(define (record-error! [search : (&mut Search)] [error : (& Error)]) : unit
  (record! search (copy-reason (& error.reason)) error.position))

;: Spend one candidate from the budget; false (and recorded) once exhausted.
(define (spend! [search : (&mut Search)]) : bool
  (set! search.budget (- search.budget 1))
  (if (< search.budget 0)
    (begin
      (set! search.exhausted true)
      (set! search.recorded true)
      (set! search.error (Error (BudgetExhausted) -1))
      false)
    true))

;: True when peer `index` repeats the leaf or an earlier peer byte-for-byte.
;: `validate` computes this once per peer, before the search.
(define (duplicate-peer?
  [leaf : (& c x509.Certificate)]
  [peers : (& c (Slice x509.Certificate))]
  [index : i64]) : bool
  (let
    [candidate : (& c x509.Certificate) (& (array-ref peers index))]
    (when (same-der? candidate leaf) (return true))
    (for [earlier (iterator.range 0 index)]
      (when (same-der? candidate (& (array-ref peers earlier))) (return true)))
    false))

;: True when peer `index` is already on the current path.
(define (on-path? [search : (& Search)] [index : i64]) : bool
  (for [slot (iterator.range 0 search.depth)]
    (when (= (array-ref search.path slot) index) (return true)))
  false)

;: Extend the search from the top of the current path. Returns a validated
;: result, or `PathErr` when this subtree holds no valid path (the error that
;: decides the overall result lives in `search`).
(define (extend!
  [leaf : (& c x509.Certificate)]
  [peers : (& c (Slice x509.Certificate))]
  [anchors : (& c trust.Anchors)]
  [limits : Limits]
  [now-ms : i64]
  [search : (&mut Search)]) : Result
  (let
    [position : i64 search.depth]
    [current : (& c x509.Certificate) (at leaf peers search position)]
    [issuer-name : (& c bytes)
      (x509.view
        current
        (der.Range current.issuer.encoded.start current.issuer.encoded.length))]
    [next : i64 (trust.find-subject anchors issuer-name 0)]
    (while (>= next 0)
      (let
        [anchor : (& c trust.Anchor) (trust.anchor-at anchors next)]
        (when
          (issued-by? current (& anchor.certificate))
          (when (not (spend! search)) (return (fail-at (BudgetExhausted) -1)))
          (match (anchor-check anchor leaf now-ms)
            [(Fail reason) (record! search reason (+ position 1))]
            [(Pass)
              (match (verify-signature current (& anchor.certificate))
                [(Fail reason) (record! search reason position)]
                [(Pass)
                  (set! search.anchor next)
                  (match (validate-path
                    leaf
                    peers
                    (& anchor.certificate)
                    search
                    now-ms)
                    [(PathOk verified) (return (PathOk verified))]
                    [(PathErr error) (record-error! search (& error))])])]))
        (set! next (trust.find-subject anchors issuer-name (+ next 1)))))
    (for [index (iterator.range 0 (length peers))]
      (when
        (and
          (issued-by? current (& (array-ref peers index)))
          (not (array-ref search.duplicate index)))
        (cond
          [(on-path? search index) (record! search (Cycle) (+ position 1))]
          [(>= search.depth limits.max-depth)
            (record! search (DepthExceeded) (+ position 1))]
          [else
            (when (not (spend! search)) (return (fail-at (BudgetExhausted) -1)))
            (match (verify-signature current (& (array-ref peers index)))
              [(Fail reason) (record! search reason position)]
              [(Pass)
                (set! (array-ref search.path search.depth) index)
                (set! search.depth (+ search.depth 1))
                (match (extend! leaf peers anchors limits now-ms search)
                  [(PathOk verified) (return (PathOk verified))]
                  [(PathErr _) unit])
                (when search.exhausted (return (fail-at (BudgetExhausted) -1)))
                (set! search.depth (- search.depth 1))])])))
    (fail-at (NoTrustedIssuer) -1)))

;: Build and validate a TLS server path for `leaf` at `now-ms` (UTC epoch
;: milliseconds). `peers` are the other certificates the peer sent, in order;
;: more than `Limits.max-peers` of them is `TooManyPeers`.
(define (validate
  [leaf : (& c x509.Certificate)]
  [peers : (& c (Slice x509.Certificate))]
  [anchors : (& c trust.Anchors)]
  [limits : Limits]
  [now-ms : i64]) : Result
  (when (not (limits-valid? limits)) (return (fail-at (InvalidLimit) -1)))
  (when
    (> (length peers) limits.max-peers)
    (return (fail-at (TooManyPeers) -1)))
  (let
    [search : Search
      (Search
        (make-array i64 32)
        (make-array bool 256)
        0
        limits.max-candidates
        false
        false
        (Error (NoTrustedIssuer) -1)
        -1)]
    (for [index (iterator.range 0 (length peers))]
      (set!
        (array-ref search.duplicate index)
        (duplicate-peer? leaf peers index)))
    (match (extend! leaf peers anchors limits now-ms (&mut search))
      [(PathOk verified)
        (let
          [out : Verified verified]
          (for [slot (iterator.range 0 search.depth)]
            (indices.push! out.intermediates (array-ref search.path slot)))
          (PathOk out))]
      [(PathErr _)
        (PathErr
          (Error (copy-reason (& search.error.reason)) search.error.position))])))

;: `validate` at the host wall clock; an unavailable clock fails closed.
(define (validate-now
  [leaf : (& c x509.Certificate)]
  [peers : (& c (Slice x509.Certificate))]
  [anchors : (& c trust.Anchors)]
  [limits : Limits]) : Result
  (match (clock.unix-ms)
    [(clock.ErrTimeMs _) (fail-at (ClockUnavailable) -1)]
    [(clock.OkTimeMs now-ms) (validate leaf peers anchors limits now-ms)]))