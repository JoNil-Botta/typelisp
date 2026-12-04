;# RFC 4252. A signed request carries a span of its exact wire prefix up to
;# the signature string. The provider signs string(session-id) || prefix.
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_message_fields as f)
(import stdlib.ssh_key_blob as blob)
(import stdlib.byte_buf as buf)

;: User, service, negotiated algorithm and complete key blob in the caller’s view.
(defstruct PublicKeyFields
  (user wire.SshSpan)
  (service wire.SshSpan)
  (algorithm wire.SshSpan)
  (key wire.SshSpan))

;: A probe, signed request (fields, exact prefix, signature blob), or another method (user, service, method, opaque suffix).
(defenum Request
  (Probe PublicKeyFields)
  (Signed PublicKeyFields wire.SshSpan wire.SshSpan)
  (OtherMethod wire.SshSpan wire.SshSpan wire.SshSpan wire.SshSpan))

;: Read a length-prefixed key blob and check the nested format in place.
(define (read-key!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : wire.SshSpan
  (let
    [key (wire.decoder-string! d v lim.max-string-bytes)]
    (unless
      d.failed
      (match (blob.key-blob v (& key) lim)
        [(InvalidKey e) (wire.decoder-fail! d e.code e.offset)]
        [(Key _) unit]))
    key))

;: Read a complete length-prefixed signature blob.
(define (read-signature!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : wire.SshSpan
  (let
    [sig (wire.decoder-string! d v lim.max-string-bytes)]
    (unless
      d.failed
      (match (blob.signature-blob v (& sig) lim)
        [(InvalidSignature e) (wire.decoder-fail! d e.code e.offset)]
        [(Signature _) unit]))
    sig))

;: Decode RFC 4252 fields. Prefix-only mode stops a signed request just before its signature string.
(define (read-request!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [prefix-only : bool]) : Request
  (let
    [user (f.text! d v lim.max-string-bytes)]
    [service (f.name! d v lim.max-string-bytes)]
    [method (f.name! d v lim.max-string-bytes)]
    (if (wire.span-equals? v (& method) "publickey")
      (let
        [signed (wire.decoder-boolean! d v)]
        [alg (f.name! d v lim.max-string-bytes)]
        [key (read-key! d v lim)]
        [fields (PublicKeyFields user service alg key)]
        (if signed
          (Signed
            fields
            (wire.SshSpan 0 d.pos)
            (if prefix-only
              (wire.SshSpan d.pos 0)
              (read-signature! d v lim)))
          (Probe fields)))
      (OtherMethod user service method (f.rest! d)))))

;: Write the body of a public-key request up to and including the complete key blob.
(define (write-prefix!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [p : (& PublicKeyFields)]
  [signed : bool]
  [max : i64]) : unit
  (f.part! w v (& p.user) true max)
  (f.part! w v (& p.service) true max)
  (f.literal! w "publickey" max)
  (f.flag! w signed)
  (f.part! w v (& p.algorithm) true max)
  (f.part! w v (& p.key) true max))

;: Write the request body. Signed requests retain the exact prefix bytes covered by the signature.
(define (write-request!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [r : (& Request)]
  [lim : (& wire.SshWireLimits)]) : unit
  (let
    [max lim.max-string-bytes]
    (match r
      [(Probe p) (write-prefix! w v (& p) false max)]
      [(Signed _ prefix sig)
        (if (f.valid-span? v (& prefix))
          (match (check-prefix (wire.span-bytes v (& prefix)) lim)
            [(SshWireOk)
              (f.part!
                w
                v
                (& (wire.SshSpan (+ prefix.start 1) (- prefix.count 1)))
                false
                w.max)]
            [(SshWireErr e)
              (unless w.failed (set! w.failed true) (set! w.error e))])
          (f.reject! w wire.error-length-range))
        (f.part! w v (& sig) true max)]
      [(OtherMethod user service method suffix)
        (when
          (and
            (f.valid-span? v (& method))
            (wire.span-equals? v (& method) "publickey"))
          (f.reject! w f.error-field))
        (f.part! w v (& user) true max)
        (f.part! w v (& service) true max)
        (f.part! w v (& method) true max)
        (f.part! w v (& suffix) false w.max)])))

;: Validate the complete TRUE prefix, without accepting it as a complete
;: signed request. This also permits received noncanonical TRUE bytes while
;: preserving their exact value for signature verification.
(define (check-prefix [prefix : (& bytes)] [lim : (& wire.SshWireLimits)]) : wire.SshWireCheck
  (unless
    (and
      (wire.limits-valid? lim)
      (<= (buf.bytes-length prefix) lim.max-packet-length))
    (return (SshWireErr (wire.SshWireError wire.error-length-range 0))))
  (let
    [d (wire.decoder-new prefix)]
    [number (wire.decoder-byte! (&mut d) prefix)]
    (unless (= number 50) (wire.decoder-fail! (&mut d) f.error-field 0))
    (match (read-request! (&mut d) prefix lim true)
      [(Signed _ _ _) unit]
      [_ (wire.decoder-fail! (&mut d) f.error-field d.pos)])
    (wire.decoder-finish! (&mut d))
    (if d.failed
      (SshWireErr d.error)
      (SshWireOk))))