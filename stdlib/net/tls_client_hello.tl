;# TLS 1.3 client negotiation for AES-128-GCM/SHA-256 and P-256.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.net.tls_wire as wire)
(import stdlib.x509)
(import stdlib.x509_trust as trust)

;: The mandatory SHA-256 TLS 1.3 cipher suite.
(define aes-128-gcm-sha256 : i64
  0x1301)

;: The named group offered for ephemeral key agreement.
(define secp256r1 : i64
  23)

;: SNI and the optional single ALPN protocol are independent of authentication.
(defstruct Offer
  (sni String)
  (alpn buf.ByteBuf))

;: A valid DNS hostname with no trailing dot, or an empty SNI to omit it.
(define (valid-offer? [offer : (& Offer)]) : bool
  (when (> (buf.len (& offer.alpn)) 255) (return false))
  (let
    [n (string-length (& offer.sni))]
    (if (= n 0)
      true
      (and
        (<= n 253)
        (!= (string-ref (& offer.sni) (- n 1)) '.')
        (match (x509.service-reference (& offer.sni))
          [(x509.ServiceReferenceOk (x509.Dns _)) true]
          [_ false])))))

;: Check the fixed-width extension vectors and both configured message budgets
;: before allocating ClientHello. The fixed extensions occupy 122 bytes and
;: the body preceding them (including the extension vector prefix) occupies 43.
(define (fits?
  [offer : (& Offer)]
  [cookie-length : i64]
  [limits : (& wire.TlsWireLimits)]
  [max-frame : i64]) : bool
  (let
    [sni (string-length (& offer.sni))]
    [alpn (buf.len (& offer.alpn))]
    [ext-length
      (+
        122
        (+
          (if (> sni 0)
            (+ 9 sni)
            0)
          (+
            (if (> alpn 0)
              (+ 7 alpn)
              0)
            (if (> cookie-length 0)
              (+ 6 cookie-length)
              0))))]
    [count : i64
      (+
        5
        (+
          (if (> sni 0)
            1
            0)
          (+
            (if (> alpn 0)
              1
              0)
            (if (> cookie-length 0)
              1
              0))))]
    (and
      (>= cookie-length 0)
      (<= ext-length 65535)
      (<= (+ 43 ext-length) limits.max-handshake-body)
      (<= (+ 43 ext-length) max-frame)
      (<= count limits.max-extensions)
      (>= limits.max-list-entries 6))))

;: Encode the exact fields kept across a cookie-only retry. The client shares
;: its sole supported group in ClientHello1, so a group-changing HRR is illegal.
(define (encode
  [offer : (& Offer)]
  [random : (& bytes)]
  [share : (& bytes)]
  [cookie : (& bytes)]) : buf.ByteBuf
  (let
    [sni? (> (string-length (& offer.sni)) 0)]
    [alpn? (> (buf.len (& offer.alpn)) 0)]
    [cookie? (> (buf.bytes-length cookie) 0)]
    [count : i64
      (+
        5
        (+
          (if sni?
            1
            0)
          (+
            (if alpn?
              1
              0)
            (if cookie?
              1
              0))))]
    [exts (__tl_make-array wire.TlsExtension count)]
    [suites (__tl_make-array i64 1)]
    [shares (__tl_make-array wire.TlsKeyShareEntry 1)]
    [versions (__tl_make-array i64 1)]
    [groups (__tl_make-array i64 1)]
    [signatures (__tl_make-array i64 4)]
    [cert-signatures (__tl_make-array i64 6)]
    [index : i64 5]
    (set! (array-ref suites 0) aes-128-gcm-sha256)
    (set!
      (array-ref shares 0)
      (wire.TlsKeyShareEntry secp256r1 (buf.from-bytes share)))
    (set! (array-ref versions 0) wire.version-tls13)
    (set! (array-ref groups 0) secp256r1)
    ;; Offer only what `tls_client_verify` and `x509_path` verify. Certificate
    ;; signatures also allow PKCS#1 v1.5, which TLS 1.3 bars elsewhere.
    (set! (array-ref signatures 0) wire.rsa-pss-rsae-sha256)
    (set! (array-ref signatures 1) wire.ecdsa-secp256r1-sha256)
    (set! (array-ref signatures 2) wire.rsa-pss-rsae-sha384)
    (set! (array-ref signatures 3) wire.ecdsa-secp384r1-sha384)
    (for [scheme (iterator.range 0 4)]
      (set! (array-ref cert-signatures scheme) (array-ref signatures scheme)))
    (set! (array-ref cert-signatures 4) wire.rsa-pkcs1-sha256)
    (set! (array-ref cert-signatures 5) wire.rsa-pkcs1-sha384)
    (set!
      (array-ref exts 0)
      (wire.TlsExtension
        wire.extension-supported-versions
        (wire.encode-code-list (buf.new) (& versions) 1 2)))
    (set!
      (array-ref exts 1)
      (wire.TlsExtension
        wire.extension-supported-groups
        (wire.encode-code-list (buf.new) (& groups) 2 2)))
    (set!
      (array-ref exts 2)
      (wire.TlsExtension
        wire.extension-signature-algorithms
        (wire.encode-code-list (buf.new) (& signatures) 2 2)))
    (set!
      (array-ref exts 3)
      (wire.TlsExtension
        wire.extension-signature-algorithms-cert
        (wire.encode-code-list (buf.new) (& cert-signatures) 2 2)))
    (set!
      (array-ref exts 4)
      (wire.TlsExtension
        wire.extension-key-share
        (wire.encode-key-share-client-hello (buf.new) (& shares))))
    (when
      sni?
      (set!
        (array-ref exts index)
        (wire.TlsExtension
          wire.extension-server-name
          (wire.encode-server-name (buf.new) (buf.str-as-bytes (& offer.sni)))))
      (set! index (+ index 1)))
    (when
      alpn?
      (let
        [names (__tl_make-array buf.ByteBuf 1)]
        (set!
          (array-ref names 0)
          (buf.from-bytes (buf.as-bytes (& offer.alpn))))
        (set!
          (array-ref exts index)
          (wire.TlsExtension
            wire.extension-application-layer-protocol-negotiation
            (wire.encode-opaque-list (buf.new) (& names) 2 1))))
      (set! index (+ index 1)))
    (when
      cookie?
      (set!
        (array-ref exts index)
        (wire.TlsExtension
          wire.extension-cookie
          (wire.encode-opaque (buf.new) cookie 2))))
    (wire.encode-client-hello
      (buf.new)
      (&
        (wire.TlsClientHello
          wire.legacy-version-tls12
          (buf.from-bytes random)
          (buf.new)
          suites
          (buf.push (buf.new) (cast 0 : u8))
          exts)))))

;: A retry cookie or the server's selected key share. Errors carry the alert.
(defenum ServerChoice
  (:must-use)
  (Retry buf.ByteBuf)
  (PeerShare buf.ByteBuf)
  (NegotiationError i64))

;: Check the fixed client offer, session-id echo, extension set and HRR changes.
(define (server-choice
  [body : (& bytes)]
  [limits : (& wire.TlsWireLimits)]
  [retried : bool]) : ServerChoice
  ;; A TLS 1.2 ServerHello may end immediately after compression.
  (when
    (>= (buf.bytes-length body) 38)
    (let
      [sid (wire.read-be body 34 1)]
      [n (buf.bytes-length body)]
      (when
        (and
          (<= sid 32)
          (or
            (= n (+ 38 sid))
            (and (= n (+ 40 sid)) (= (wire.read-be body (+ 38 sid) 2) 0))))
        (return (NegotiationError wire.alert-protocol-version)))))
  (match (wire.decode-server-hello body limits)
    [(wire.TlsServerHelloErr error) (NegotiationError error.alert)]
    [(wire.TlsServerHelloOk hello)
      (let
        [retry (wire.server-hello-retry? (& hello))]
        [version
          (wire.find-extension
            (& hello.extensions)
            wire.extension-supported-versions)]
        [share
          (wire.find-extension (& hello.extensions) wire.extension-key-share)]
        [cookie
          (wire.find-extension (& hello.extensions) wire.extension-cookie)]
        (when
          (and retry retried)
          (return (NegotiationError wire.alert-unexpected-message)))
        (when
          (< version 0)
          (return (NegotiationError wire.alert-protocol-version)))
        (match (wire.decode-selected-version
          (wire.extension-data (& hello.extensions) version))
          [(wire.TlsCodeErr error) (return (NegotiationError error.alert))]
          [(wire.TlsCodeOk value)
            (unless
              (= value wire.version-tls13)
              (return (NegotiationError wire.alert-protocol-version)))])
        (unless
          (and
            (= hello.legacy-version wire.legacy-version-tls12)
            (= (buf.len (& hello.legacy-session-id-echo)) 0)
            (= hello.cipher-suite aes-128-gcm-sha256))
          (return (NegotiationError wire.alert-illegal-parameter)))
        (if retry
          (cond
            [(or (>= share 0) (< cookie 0))
              (NegotiationError wire.alert-illegal-parameter)]
            [(!= (array-length hello.extensions) 2)
              (NegotiationError wire.alert-unsupported-extension)]
            [else
              (match (wire.decode-cookie
                (wire.extension-data (& hello.extensions) cookie))
                [(wire.TlsBytesErr error) (NegotiationError error.alert)]
                [(wire.TlsBytesOk value) (Retry value)])])
          (cond
            [(< share 0) (NegotiationError wire.alert-missing-extension)]
            [(!= (array-length hello.extensions) 2)
              (NegotiationError wire.alert-unsupported-extension)]
            [else
              (match (wire.decode-key-share-server-hello
                (wire.extension-data (& hello.extensions) share))
                [(wire.TlsKeyShareErr error) (NegotiationError error.alert)]
                [(wire.TlsKeyShareOk entry)
                  (if (= entry.group secp256r1)
                    (PeerShare entry.key-exchange)
                    (NegotiationError wire.alert-illegal-parameter))])])))]))

;: Selected ALPN, or empty when the peer did not negotiate it.
(define (encrypted-extensions
  [body : (& bytes)]
  [limits : (& wire.TlsWireLimits)]
  [offer : (& Offer)]) : wire.TlsBytesResult
  (match (wire.decode-encrypted-extensions body limits)
    [(wire.TlsExtensionsErr error) (wire.TlsBytesErr error)]
    [(wire.TlsExtensionsOk extensions)
      (let
        [selected (buf.new)]
        [index : i64 0]
        (while (< index (array-length extensions))
          (let
            [kind (array-ref extensions index).ext-type]
            [data : (& extensions bytes)
              (wire.extension-data (& extensions) index)]
            (cond
              [(and
                  (= kind wire.extension-server-name)
                  (> (string-length (& offer.sni)) 0))
                (match (wire.decode-empty-extension data)
                  [(wire.TlsWireErr error) (return (wire.TlsBytesErr error))]
                  [(wire.TlsWireOk) unit])]
              [(= kind wire.extension-supported-groups)
                (match (wire.decode-supported-groups data limits)
                  [(wire.TlsCodesErr error) (return (wire.TlsBytesErr error))]
                  [(wire.TlsCodesOk _) unit])]
              [(and
                  (= kind wire.extension-application-layer-protocol-negotiation)
                  (> (buf.len (& offer.alpn)) 0))
                (match (wire.decode-alpn-selected data)
                  [(wire.TlsBytesErr error) (return (wire.TlsBytesErr error))]
                  [(wire.TlsBytesOk value)
                    (unless
                      (trust.bytes-equal?
                        (buf.as-bytes (& value))
                        (buf.as-bytes (& offer.alpn)))
                      (return
                        (wire.TlsBytesErr
                          (wire.TlsWireError
                            wire.error-illegal-value
                            0
                            wire.alert-illegal-parameter))))
                    (set! selected value)])]
              [else
                (return
                  (wire.TlsBytesErr
                    (wire.TlsWireError
                      wire.error-unsolicited-extension
                      0
                      wire.alert-unsupported-extension)))]))
          (set! index (+ index 1)))
        (wire.TlsBytesOk selected))]))