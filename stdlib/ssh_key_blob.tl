;# Exact nested SSH public-key and signature blobs. Offsets refer to the
;# caller's original view, including when parsing a subspan of a message.
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_message_fields as f)
(import stdlib.byte_buf as buf)

;: Known Ed25519 key or RSA exponent and modulus, or the suffix of an unknown key format.
(defenum PublicKey
  (Ed25519 wire.SshSpan)
  (Rsa wire.SshMpint wire.SshMpint)
  (OtherFormat wire.SshSpan))

;: Complete input span, embedded format name and decoded format-specific parameters.
(defstruct KeyBlob
  (raw wire.SshSpan)
  (format wire.SshSpan)
  (key PublicKey))

;: Complete signature blob with its own algorithm and opaque signature bytes.
(defstruct SignatureBlob
  (raw wire.SshSpan)
  (algorithm wire.SshSpan)
  (signature wire.SshSpan))

;: Decoded nested public key or an error at an offset in the source view.
(defenum KeyResult
  (:must-use)
  (Key KeyBlob)
  (InvalidKey wire.SshWireError))

;: Decoded signature or an error at an offset in the source view.
(defenum SignatureResult
  (:must-use)
  (Signature SignatureBlob)
  (InvalidSignature wire.SshWireError))

;: Check one complete nested key, including fixed Ed25519 width and canonical positive RSA mpints.
(define (key-blob
  [v : (& bytes)]
  [s : (& wire.SshSpan)]
  [lim : (& wire.SshWireLimits)]) : KeyResult
  (unless
    (and
      (wire.limits-valid? lim)
      (f.valid-span? v s)
      (<= s.count lim.max-string-bytes))
    (return (InvalidKey (wire.SshWireError wire.error-length-range s.start))))
  (let
    [d (wire.decoder-sub s)]
    [name (f.name! (&mut d) v lim.max-string-bytes)]
    [key : PublicKey
      (cond
        [(wire.span-equals? v (& name) (ed25519-name))
          (let
            [q (wire.decoder-string! (&mut d) v lim.max-string-bytes)]
            (unless
              (= q.count 32)
              (wire.decoder-fail! (&mut d) f.error-field q.start))
            (Ed25519 q))]
        [(wire.span-equals? v (& name) (rsa-key-name))
          (Rsa
            (wire.decoder-mpint-positive! (&mut d) v lim.max-mpint-bytes)
            (wire.decoder-mpint-positive! (&mut d) v lim.max-mpint-bytes))]
        [else (OtherFormat (f.rest! (&mut d)))])]
    (wire.decoder-finish! (&mut d))
    (if d.failed
      (InvalidKey d.error)
      (Key (KeyBlob (wire.copy-span s) name key)))))

;: Canonical Ed25519 public-key and signature name.
(define (ed25519-name) : String
  "ssh-ed25519")

;: Canonical RSA public-key name, also used for legacy SHA-1 signatures.
(define (rsa-key-name) : String
  "ssh-rsa")

;: Canonical RSA SHA-256 signature name.
(define (rsa-sha256-name) : String
  "rsa-sha2-256")

;: Canonical RSA SHA-512 signature name.
(define (rsa-sha512-name) : String
  "rsa-sha2-512")

;: Known names keep their counted-byte-string representation on the wire.
(defenum SignatureName
  (Ed25519Signature)
  (RsaSha1Signature)
  (RsaSha256Signature)
  (RsaSha512Signature)
  (OtherSignature))

;: Classify the exact algorithm span with the wire codec's name comparisons.
(define (classify-signature-name [v : (& bytes)] [name : (& wire.SshSpan)]) : SignatureName
  (cond
    [(wire.span-equals? v name (ed25519-name)) Ed25519Signature]
    [(wire.span-equals? v name (rsa-key-name)) RsaSha1Signature]
    [(wire.span-equals? v name (rsa-sha256-name)) RsaSha256Signature]
    [(wire.span-equals? v name (rsa-sha512-name)) RsaSha512Signature]
    [else OtherSignature]))

;: Known SSH signature formats carry a counted byte string. Other algorithms
;: define their own suffix after the format name (RFC 4253 section 6.6).
(define (string-signature? [v : (& bytes)] [name : (& wire.SshSpan)]) : bool
  (match (classify-signature-name v name)
    [(OtherSignature) false]
    [_ true]))

;: Check a complete algorithm and signature string, including the Ed25519 signature width.
(define (signature-blob
  [v : (& bytes)]
  [s : (& wire.SshSpan)]
  [lim : (& wire.SshWireLimits)]) : SignatureResult
  (unless
    (and
      (wire.limits-valid? lim)
      (f.valid-span? v s)
      (<= s.count lim.max-string-bytes))
    (return
      (InvalidSignature (wire.SshWireError wire.error-length-range s.start))))
  (let
    [d (wire.decoder-sub s)]
    [name (f.name! (&mut d) v lim.max-string-bytes)]
    [sig
      (if (string-signature? v (& name))
        (wire.decoder-string! (&mut d) v lim.max-string-bytes)
        (f.rest! (&mut d)))]
    (when
      (and (wire.span-equals? v (& name) (ed25519-name)) (!= sig.count 64))
      (wire.decoder-fail! (&mut d) f.error-field sig.start))
    (wire.decoder-finish! (&mut d))
    (if d.failed
      (InvalidSignature d.error)
      (Signature (SignatureBlob (wire.copy-span s) name sig)))))

;: Owned canonical encoded blob or a structured error.
(defenum EncodedBlob
  (:must-use)
  (Bytes buf.ByteBuf)
  (BlobError wire.SshWireError))

;: Canonical RSA parameters are positive magnitudes without leading zeroes.
;: Include the mpint sign octet in both the field and the blob size checks.
(define (mpint-width [v : (& bytes)] [max : i64]) : i64
  (let
    [n (buf.bytes-length v)]
    (if (or (= n 0) (> n max) (= (buf.bytes-ref v 0) (cast 0 : u8)))
      -1
      (+
        n
        (if (>= (cast (buf.bytes-ref v 0) : i64) 128)
          1
          0)))))

;: Encode an ssh-rsa public-key blob from unsigned big-endian exponent and modulus magnitudes.
(define (encode-rsa
  [exponent : (& bytes)]
  [modulus : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : EncodedBlob
  (unless
    (wire.limits-valid? lim)
    (return (BlobError (wire.SshWireError wire.error-length-range 0))))
  (let
    [e (mpint-width exponent lim.max-mpint-bytes)]
    [n (mpint-width modulus lim.max-mpint-bytes)]
    [total (+ 19 (+ e n))]
    (when
      (or
        (< e 1)
        (< n 1)
        (> e lim.max-mpint-bytes)
        (> n lim.max-mpint-bytes)
        (> total lim.max-string-bytes))
      (return (BlobError (wire.SshWireError f.error-field 0))))
    (let
      [algorithm : String (rsa-key-name)]
      (Bytes
        (wire.push-mpint-positive
          (wire.push-mpint-positive
            (wire.push-string
              (buf.with-capacity total)
              (buf.str-as-bytes (& algorithm)))
            exponent)
          modulus)))))

;: Encode the format name and its bounded suffix, prefixing the suffix length when required.
(define (encode-body
  [algorithm : (& bytes)]
  [data : (& bytes)]
  [counted : bool]
  [lim : (& wire.SshWireLimits)]) : EncodedBlob
  (let
    [n (buf.bytes-length algorithm)]
    [m (buf.bytes-length data)]
    [overhead : i64
      (if counted
        8
        4)]
    (unless
      (and
        (wire.limits-valid? lim)
        (<= n wire.max-name-bytes)
        (<= m lim.max-string-bytes)
        (<= (+ overhead (+ n m)) lim.max-string-bytes))
      (return (BlobError (wire.SshWireError wire.error-length-range 0))))
    (let
      [out
        (wire.push-string (buf.with-capacity (+ overhead (+ n m))) algorithm)]
      (Bytes
        (if counted
          (wire.push-string out data)
          (buf.append-bytes out data))))))

;: Wrap exactly 32 public-key bytes with the ssh-ed25519 format name.
(define (encode-ed25519 [key : (& bytes)] [lim : (& wire.SshWireLimits)]) : EncodedBlob
  (unless
    (= (buf.bytes-length key) 32)
    (return (BlobError (wire.SshWireError f.error-field 0))))
  (let
    [name : String (ed25519-name)]
    (encode-body (buf.str-as-bytes (& name)) key true lim)))

;: Encode an algorithm and its binary signature as an exactly consumable blob.
(define (encode-signature
  [algorithm : (& bytes)]
  [signature : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : EncodedBlob
  (match (encode-body
    algorithm
    signature
    (string-signature?
      algorithm
      (& (wire.SshSpan 0 (buf.bytes-length algorithm))))
    lim)
    [(BlobError e) (BlobError e)]
    [(Bytes data)
      (match (signature-blob
        (buf.as-bytes (& data))
        (& (wire.SshSpan 0 data.len))
        lim)
        [(Signature _) (Bytes data)]
        [(InvalidSignature e) (BlobError e)])]))