;; TLS stream configuration checks (#6975): anchors are mandatory, trust-store
;; failures stay typed errors, ALPN is one bounded protocol name and every
;; diagnostic is static text.
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.net.tls_client_verify as verify)
(import stdlib.net.tls_stream as tls)
(import stdlib.string)
(import stdlib.test)
(import stdlib.x509_trust as trust)
(import stdlib.x509_trust_system as system)

(include-str root "stdlib/tests/fixtures/tls_client/root.pem.in")

(define (fixture) : tls.TlsConfig
  (match (tls.config-from-pem "fixture" (buf.str-as-bytes (& root)))
    [(tls.ConfigOk value) value]
    [(tls.ConfigErr _) (io.panic "fixture root rejected")]))

(define (main) : i64
  (match (tls.config-with-anchors (trust.empty))
    [(tls.ConfigErr (tls.NoTrustAnchors)) unit]
    [_ (io.panic "an empty anchor set must be rejected")])
  (match (tls.config-from-pem "empty" (buf.str-as-bytes "no certificates"))
    [(tls.ConfigErr (tls.TrustStoreFailed error))
      (match error.kind
        [(trust.Empty) unit]
        [_ (io.panic "PEM without certificates is Empty")])]
    [_ (io.panic "PEM without certificates must fail")])
  (match (tls.config-from-store (system.system-anchors))
    [(tls.ConfigErr (tls.NoTrustAnchors)) (io.panic "store errors stay typed")]
    [_ unit])
  (match (tls.config-with-alpn (fixture) (buf.str-as-bytes ""))
    [(tls.ConfigErr (tls.InvalidAlpn)) unit]
    [_ (io.panic "empty ALPN protocol")])
  (let
    [long (buf.from-array (__tl_make-array u8 256))]
    (match (tls.config-with-alpn (fixture) (buf.as-bytes (& long)))
      [(tls.ConfigErr (tls.InvalidAlpn)) unit]
      [_ (io.panic "256-byte ALPN protocol")]))
  (match (tls.config-with-alpn (fixture) (buf.str-as-bytes "h2"))
    [(tls.ConfigOk _) unit]
    [_ (io.panic "two-byte ALPN protocol")])
  (test.assert-true
    (string.eq
      (tls.error-message (& (tls.Truncated)))
      "connection closed without close_notify")
    "truncation diagnostic")
  (test.assert-true
    (string.eq
      (tls.error-message (& (tls.CertificateRejected (verify.UntrustedChain))))
      "certificate chain has no trusted root")
    "untrusted diagnostic")
  (test.assert-true
    (string.eq
      (tls.error-message
        (& (tls.CertificateRejected (verify.UnsupportedAlgorithm))))
      "certificate chain uses an unsupported signature algorithm")
    "unsupported algorithm diagnostic")
  (test.assert-true
    (string.eq
      (tls.error-message (& (tls.CertificateRejected (verify.UnsupportedKey))))
      "certificate has an unsupported public key")
    "unsupported key diagnostic")
  42)