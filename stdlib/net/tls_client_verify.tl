;# Certificate authentication for the full TLS 1.3 client.
(import stdlib.asn1_der as der)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_ecdsa as ecdsa)
(import stdlib.crypto_rsa_core as rsa)
(import stdlib.crypto_rsa_verify as rsa_verify)
(import stdlib.net.tls_transcript as transcript)
(import stdlib.net.tls_wire as wire)
(import stdlib.x509)
(import stdlib.x509_path as path)
(import stdlib.x509_trust as trust)

;: Certificate, path search and reference identity budgets.
(defstruct Policy
  (certificate x509.Limits)
  (path-search path.Limits)
  (identity x509.ServiceIdentityLimits))

;: Public signing key selected by the authenticated SPKI.
(defenum PublicKey
  (RsaEncryption rsa.RsaPublicKey)
  (Ecdsa ecdsa.PublicKey))

;: Only this verifier may bind a signing key to a validated reference.
(defstruct VerifiedLeaf
  (key PublicKey (:opaque))
  (reference-index i64 (:opaque))
  (san-index i64 (:opaque)))

;: Why a chain was rejected, without certificate or key bytes. Validity
;: windows, signatures and policy failures keep the path error category.
;: `UnsupportedAlgorithm` is a chain signature this client cannot check, and
;: `UnsupportedKey` a leaf key it cannot: neither says the peer is untrusted.
(defenum Rejection
  (NoRejection)
  (MalformedChain)
  (UntrustedChain)
  (PathRejected path.Category)
  (UnsupportedAlgorithm)
  (IdentityMismatch)
  (UnsupportedKey)
  (InvalidPolicy))

;: The failure carries the fatal TLS alert description and its reason.
(defenum Verification
  (:must-use)
  (Verified VerifiedLeaf)
  (Rejected i64 Rejection))

;: Only assigned fatal descriptions may be emitted for a verifier rejection.
(define (rejection-alert [code : i64]) : i64
  (if (or
    (= code wire.alert-unexpected-message)
    (= code wire.alert-bad-record-mac)
    (= code wire.alert-record-overflow)
    (= code wire.alert-handshake-failure)
    (= code wire.alert-bad-certificate)
    (= code wire.alert-unsupported-certificate)
    (= code wire.alert-certificate-revoked)
    (= code wire.alert-certificate-expired)
    (= code wire.alert-certificate-unknown)
    (= code wire.alert-illegal-parameter)
    (= code wire.alert-unknown-ca)
    (= code wire.alert-access-denied)
    (= code wire.alert-decode-error)
    (= code wire.alert-decrypt-error)
    (= code wire.alert-protocol-version)
    (= code wire.alert-insufficient-security)
    (= code wire.alert-internal-error)
    (= code wire.alert-inappropriate-fallback)
    (= code wire.alert-missing-extension)
    (= code wire.alert-unsupported-extension)
    (= code wire.alert-unrecognized-name)
    (= code wire.alert-bad-certificate-status-response)
    (= code wire.alert-unknown-psk-identity)
    (= code wire.alert-certificate-required)
    (= code wire.alert-general-error)
    (= code wire.alert-no-application-protocol))
    code
    wire.alert-bad-certificate))

;: Return the index in the caller's independent service reference list.
(define (matched-reference [leaf : (& VerifiedLeaf)]) : i64
  leaf.reference-index)

;: Report path failures using TLS certificate alerts.
(define (path-alert [error : (& path.Error)]) : i64
  (match (& error.reason)
    [(path.NoTrustedIssuer) wire.alert-unknown-ca]
    [(or (path.NotYetValid) (path.Expired)) wire.alert-certificate-expired]
    [(path.UnsupportedAlgorithm) wire.alert-unsupported-certificate]
    [_ wire.alert-bad-certificate]))

;: Report path failures as an untrusted chain, an algorithm this client does
;: not implement, or by error category.
(define (path-rejection [error : (& path.Error)]) : Rejection
  (match (& error.reason)
    [(path.NoTrustedIssuer) (UntrustedChain)]
    [(path.UnsupportedAlgorithm) (UnsupportedAlgorithm)]
    [_ (PathRejected (path.category (& error.reason)))]))

;: The server Certificate must have an empty request context. This client
;: offers no extensions for any CertificateEntry in the chain.
(define (server-certificate-metadata-alert [chain : (& wire.TlsCertificate)]) : i64
  (unless
    (= (buf.len (& chain.context)) 0)
    (return wire.alert-illegal-parameter))
  (let
    [i : i64 0]
    (while (< i (array-length chain.entries))
      (unless
        (= (array-length (array-ref chain.entries i).extensions) 0)
        (return wire.alert-unsupported-extension))
      (set! i (+ i 1))))
  0)

;: Validate the presented chain against explicit anchors at an explicit instant.
;: The verified key is copied into independent public-key storage.
(define (verify
  [chain : (& chain wire.TlsCertificate)]
  [anchors : (& c trust.Anchors)]
  [references : (& c x509.ServiceReferences)]
  [policy : Policy]
  [now-ms : i64]) : Verification
  (let
    [count : i64 (array-length chain.entries)]
    [code (server-certificate-metadata-alert chain)]
    (unless (= code 0) (return (Rejected code (MalformedChain))))
    (unless
      (and
        (x509.limits-valid? policy.certificate)
        (path.limits-valid? policy.path-search)
        (x509.service-identity-limits-valid? policy.identity))
      (return (Rejected wire.alert-internal-error (InvalidPolicy))))
    (when
      (or (= count 0) (> (- count 1) policy.path-search.max-peers))
      (return (Rejected wire.alert-bad-certificate (MalformedChain))))
    (let
      [items : (__tl_dyn-array x509.Certificate)
        (__tl_make-array x509.Certificate count)]
      [index : i64 0]
      (while (< index count)
        (let
          [entry : (& chain wire.TlsCertificateEntry)
            (& (array-ref chain.entries index))]
          (match (x509.parse-der
            (buf.as-bytes (& entry.data))
            policy.certificate)
            [(x509.CertificateErr _)
              (return (Rejected wire.alert-bad-certificate (MalformedChain)))]
            [(x509.CertificateOk cert) (set! (array-ref items index) cert)]))
        (set! index (+ index 1)))
      (let
        [all : (& items (Slice x509.Certificate))
          (slice-view (& items) 0 count)]
        [leaf : (& items x509.Certificate) (& (array-ref all 0))]
        (match (path.validate
          leaf
          (slice-view all 1 (- count 1))
          anchors
          policy.path-search
          now-ms)
          [(path.PathErr error)
            (return
              (Rejected (path-alert (& error)) (path-rejection (& error))))]
          [(path.PathOk _) unit])
        (match (x509.service-identity leaf references policy.identity)
          [(x509.ServiceIdentityErr _)
            (Rejected wire.alert-bad-certificate (IdentityMismatch))]
          [(x509.ServiceIdentityMatch reference-index san-index)
            (match (path.ec-key leaf)
              [(path.EcKeyOk key)
                (Verified (VerifiedLeaf (Ecdsa key) reference-index san-index))]
              [(path.EcKeyInvalid)
                (Rejected wire.alert-bad-certificate (MalformedChain))]
              [(path.EcKeyUnsupportedCurve)
                (Rejected wire.alert-unsupported-certificate (UnsupportedKey))]
              [(path.EcKeyOtherAlgorithm)
                (if (not (path.rsa-encryption-key? leaf))
                  (Rejected wire.alert-unsupported-certificate (UnsupportedKey))
                  (match (path.rsa-key leaf)
                    [(rsa.OkRsaPublicKey key)
                      (Verified
                        (VerifiedLeaf
                          (RsaEncryption key)
                          reference-index
                          san-index))]
                    [_ (Rejected wire.alert-bad-certificate (MalformedChain))]))])])))))

;: Verify `signature` under the TLS 1.3 scheme `algorithm`, which must be one
;: the ClientHello offers for this key: a TLS 1.3 ECDSA scheme fixes the curve
;: together with the hash. Return zero or the fatal alert description.
(define (signature-alert
  [key : (& PublicKey)]
  [algorithm : i64]
  [message : (& bytes)]
  [signature : (& bytes)]) : i64
  (let
    [valid? : bool
      (match key
        [(RsaEncryption public)
          (let
            [hash
              (cond
                [(= algorithm wire.rsa-pss-rsae-sha256) (rsa_verify.RsaSha256)]
                [(= algorithm wire.rsa-pss-rsae-sha384) (rsa_verify.RsaSha384)]
                [else (return wire.alert-illegal-parameter)])]
            (match (rsa_verify.verify-pss (& hash) public message signature)
              [(rsa_verify.RsaVerifyOk) true]
              [_ false]))]
        [(Ecdsa public)
          (let
            [hash
              (match (ecdsa.key-curve public)
                [(ecdsa.Secp256r1)
                  (if (= algorithm wire.ecdsa-secp256r1-sha256)
                    (ecdsa.EcdsaSha256)
                    (return wire.alert-illegal-parameter))]
                [(ecdsa.Secp384r1)
                  (if (= algorithm wire.ecdsa-secp384r1-sha384)
                    (ecdsa.EcdsaSha384)
                    (return wire.alert-illegal-parameter))])]
            (match (ecdsa.verify public hash message signature)
              [(ecdsa.EcdsaValid) true]
              [_ false]))])]
    (if valid?
      0
      wire.alert-decrypt-error)))

;: Verify the server signature over the RFC 9846 role-specific transcript.
;: Return zero on success or the fatal alert description.
(define (certificate-verify
  [leaf : (& VerifiedLeaf)]
  [history : (& transcript.TlsTranscript)]
  [cv : (& wire.TlsCertificateVerify)]) : i64
  (match (transcript.snapshot-boundary
    history
    (transcript.BeforeCertificateVerify))
    [(transcript.TlsTranscriptHashErr _) wire.alert-internal-error]
    [(transcript.TlsTranscriptHashOk snapshot)
      (match (unsafe
        (transcript.boundary-digest
          snapshot
          (transcript.BeforeCertificateVerify)))
        [(transcript.TlsTranscriptDigestErr _) wire.alert-internal-error]
        [(transcript.TlsTranscriptDigestOk digest)
          (let
            [message (buf.with-capacity 130)]
            [index : i64 0]
            (while (< index 64)
              (set! message (buf.push message (cast 32 : u8)))
              (set! index (+ index 1)))
            (set!
              message
              (buf.append-bytes
                message
                (buf.str-as-bytes "TLS 1.3, server CertificateVerify")))
            (set! message (buf.push message (cast 0 : u8)))
            (set!
              message
              (buf.append-bytes message (__tl_bytes-view digest.octets 0 32)))
            (signature-alert
              (& leaf.key)
              cv.algorithm
              (buf.as-bytes (& message))
              (buf.as-bytes (& cv.signature))))])]))