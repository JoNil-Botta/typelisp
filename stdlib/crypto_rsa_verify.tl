;# Strict public RSA signature verification (RFC 8017).
;#
;# This protocol-neutral module accepts checked public keys from
;# `crypto_rsa_core` and exact message bytes. It hashes a message once, then
;# checks the complete PKCS#1 v1.5 encoding (SHA-256, SHA-384 or SHA-512) or
;# the complete PSS encoding (SHA-256 or SHA-384, with MGF1 over the same hash
;# and a salt as long as the digest). It has no private-key, signing, ASN.1-policy, or TLS surface.
;# MGF1 and encoded-message helpers are RSA-internal. All operands are public;
;# these operations make no secret constant-time claim.
;#
;# Usage: `(import stdlib.crypto_rsa_verify)`
(import stdlib.byte_buf)
(import stdlib.crypto_rsa_core as rsa)
(import stdlib.crypto_sha256 as sha)
(import stdlib.crypto_sha512 as sha512)

;: Stable verification outcomes. Encoding failures deliberately share one
;: non-secret category; callers must not infer partial acceptance from it.
(defenum RsaVerifyResult
  (:must-use)
  (RsaVerifyOk)
  (RsaVerifyInvalidSignature)
  (RsaVerifyCoreFailure rsa.RsaCoreError)
  (RsaVerifyHashFailure sha.Sha256Error)
  (RsaVerifySha512HashFailure sha512.Sha512Error))

;: The message hash of a signature.
(defenum RsaHash
  (RsaSha256)
  (RsaSha384)
  (RsaSha512))

;: A digest in the leading `length` octets.
(defstruct RsaDigest
  (octets (Array u8 64))
  (length i64))

;: A digest, or the hash failure to report.
(defenum RsaDigestResult
  (:must-use)
  (RsaDigestOk RsaDigest)
  (RsaDigestErr RsaVerifyResult))

;: Internal bounded MGF1 result.
(defenum RsaMgf1Result
  (:must-use)
  (RsaMgf1Ok byte_buf.ByteBuf)
  (RsaMgf1InvalidLength i64)
  (RsaMgf1HashFailure RsaVerifyResult))

;: Octets of a digest.
(define (hash-length [hash : (& RsaHash)]) : i64
  (match hash
    [(RsaSha256) 32]
    [(RsaSha384) 48]
    [(RsaSha512) 64]))

;: The DigestInfo DER before the digest, with the required explicit NULL
;: (RFC 8017 section 9.2 note 1). The hashes differ in their lengths and in
;: the last arc of the OID.
(define (digest-info-prefix [hash : (& RsaHash)]) : (Array u8 19)
  (let
    [width : i64 (hash-length hash)]
    [arc : u8
      (match hash
        [(RsaSha256) 1]
        [(RsaSha384) 2]
        [(RsaSha512) 3])]
    (array
      (cast 0x30 : u8)
      (cast (+ 17 width) : u8)
      (cast 0x30 : u8)
      (cast 0x0d : u8)
      (cast 0x06 : u8)
      (cast 0x09 : u8)
      (cast 0x60 : u8)
      (cast 0x86 : u8)
      (cast 0x48 : u8)
      (cast 0x01 : u8)
      (cast 0x65 : u8)
      (cast 0x03 : u8)
      (cast 0x04 : u8)
      (cast 0x02 : u8)
      arc
      (cast 0x05 : u8)
      (cast 0x00 : u8)
      (cast 0x04 : u8)
      (cast width : u8))))

;: Copy a hash module's digest.
(define (digest-from [octets : (& (Slice u8))]) : RsaDigest
  (let
    [out : (Array u8 64) (make-array u8 64)]
    [index : i64 0]
    (while (< index (length octets))
      (set! (array-ref out index) (array-ref octets index))
      (set! index (+ index 1)))
    (RsaDigest out (length octets))))

;: Hash `input` once.
(define (hash-message [hash : (& RsaHash)] [input : (& bytes)]) : RsaDigestResult
  (match hash
    [(RsaSha256)
      (match (sha.digest input)
        [(Sha256FinalizeErr error) (RsaDigestErr (RsaVerifyHashFailure error))]
        [(Sha256FinalizeOk digest)
          (RsaDigestOk (digest-from (& digest.octets)))])]
    [(RsaSha384)
      (match (sha512.sha384 input)
        [(Sha384Err error) (RsaDigestErr (RsaVerifySha512HashFailure error))]
        [(Sha384Ok digest) (RsaDigestOk (digest-from (& digest.octets)))])]
    [(RsaSha512)
      (match (sha512.digest input)
        [(Sha512FinalizeErr error)
          (RsaDigestErr (RsaVerifySha512HashFailure error))]
        [(Sha512FinalizeOk digest)
          (RsaDigestOk (digest-from (& digest.octets)))])]))

;: Check the full deterministic EMSA-PKCS1-v1_5 encoding of one digest.
(define (rsa-pkcs1-encoding-valid?
  [hash : (& RsaHash)]
  [encoded : (& bytes)]
  [digest : (& (Slice u8))]) : bool
  (let
    [prefix : (Array u8 19) (digest-info-prefix hash)]
    [width : i64 (byte_buf.bytes-length encoded)]
    [digest-info-length : i64 (+ 19 (length digest))]
    (if (or
      (!= (length digest) (hash-length hash))
      (< width (+ digest-info-length 11)))
      false
      (let
        [padding-length : i64 (- (- width digest-info-length) 3)]
        [prefix-start : i64 (+ padding-length 3)]
        [index : i64 0]
        [valid : bool
          (and
            (= (byte_buf.bytes-ref encoded 0) (cast 0 : u8))
            (= (byte_buf.bytes-ref encoded 1) (cast 1 : u8))
            (= (byte_buf.bytes-ref encoded (+ padding-length 2)) (cast 0 : u8)))]
        (while (< index padding-length)
          (if (!= (byte_buf.bytes-ref encoded (+ index 2)) (cast 255 : u8))
            (set! valid false)
            unit)
          (set! index (+ index 1)))
        (set! index 0)
        (while (< index 19)
          (if (!=
            (byte_buf.bytes-ref encoded (+ prefix-start index))
            (array-ref prefix index))
            (set! valid false)
            unit)
          (set! index (+ index 1)))
        (set! index 0)
        (while (< index (length digest))
          (if (!=
            (byte_buf.bytes-ref encoded (+ (+ prefix-start 19) index))
            (array-ref digest index))
            (set! valid false)
            unit)
          (set! index (+ index 1)))
        valid))))

;: RFC 8017 MGF1's 2^32-counter domain, before the smaller RSA scratch cap.
(define (rsa-mgf1-domain-valid? [hash : (& RsaHash)] [mask-length : i64]) : bool
  (and (>= mask-length 0) (<= mask-length (* 4294967296 (hash-length hash)))))

;: RSA-internal MGF1 over one digest-sized seed: the leading `mask-length`
;: octets of Hash(seed || I2OSP(counter, 4)) for counter 0, 1, ... Reject
;: domain/cap before allocation.
(define (rsa-mgf1
  [hash : (& RsaHash)]
  [seed : (& (Slice u8))]
  [mask-length : i64]) : RsaMgf1Result
  (when
    (or
      (not (rsa-mgf1-domain-valid? hash mask-length))
      (> mask-length rsa.rsa-maximum-modulus-bytes))
    (return (RsaMgf1InvalidLength mask-length)))
  (let
    [out : byte_buf.ByteBuf (byte_buf.with-capacity mask-length)]
    [input : byte_buf.ByteBuf (byte_buf.with-capacity (+ (length seed) 4))]
    [counter : i64 0]
    [index : i64 0]
    (while (< index (length seed))
      (set! input (byte_buf.push input (array-ref seed index)))
      (set! index (+ index 1)))
    ;; The cap keeps the counter below 2^16, so its high octets stay zero.
    (while (< index (+ (length seed) 4))
      (set! input (byte_buf.push input (cast 0 : u8)))
      (set! index (+ index 1)))
    (while (< (byte_buf.length (& out)) mask-length)
      (set! input (byte_buf.set! input (- index 2) (cast (shr counter 8) : u8)))
      (set!
        input
        (byte_buf.set! input (- index 1) (cast (bit-and counter 255) : u8)))
      (match (hash-message hash (byte_buf.as-bytes (& input)))
        [(RsaDigestErr error) (return (RsaMgf1HashFailure error))]
        [(RsaDigestOk digest)
          (let
            [used : i64 0]
            (while (and
              (< used digest.length)
              (< (byte_buf.length (& out)) mask-length))
              (set! out (byte_buf.push out (array-ref digest.octets used)))
              (set! used (+ used 1))))])
      (set! counter (+ counter 1)))
    (RsaMgf1Ok out)))

;: Check the complete EMSA-PSS encoding with MGF1 over `hash`, a salt as long
;: as its digest and trailer field 1.
(define (rsa-pss-encoding-valid
  [hash : (& RsaHash)]
  [encoded : (& bytes)]
  [modulus-bits : i64]
  [message-hash : (& (Slice u8))]) : RsaVerifyResult
  (if (or
    (< modulus-bits rsa.rsa-minimum-modulus-bits)
    (> modulus-bits rsa.rsa-maximum-modulus-bits)
    (!= (byte_buf.bytes-length encoded) (/ (+ modulus-bits 7) 8)))
    (RsaVerifyInvalidSignature)
    (let
      [width : i64 (byte_buf.bytes-length encoded)]
      [h-length : i64 (hash-length hash)]
      [em-bits : i64 (- modulus-bits 1)]
      [em-length : i64 (/ (+ em-bits 7) 8)]
      [prefix-length : i64 (- width em-length)]
      (if (or
        (!= (length message-hash) h-length)
        (< em-length (+ (* 2 h-length) 2))
        (< prefix-length 0)
        (> prefix-length 1))
        (RsaVerifyInvalidSignature)
        (let
          [db-length : i64 (- (- em-length h-length) 1)]
          [unused-bits : i64 (- (* em-length 8) em-bits)]
          [low-mask : u8 (cast (shr (cast 255 : u64) unused-bits) : u8)]
          [h : (Array u8 64) (make-array u8 64)]
          [index : i64 0]
          [valid : bool true]
          (while (< index prefix-length)
            (if (!= (byte_buf.bytes-ref encoded index) (cast 0 : u8))
              (set! valid false)
              unit)
            (set! index (+ index 1)))
          (if (!= (byte_buf.bytes-ref encoded (- width 1)) (cast 0xbc : u8))
            (set! valid false)
            unit)
          (if (!=
            (bit-and
              (byte_buf.bytes-ref encoded prefix-length)
              (bit-not low-mask))
            (cast 0 : u8))
            (set! valid false)
            unit)
          (set! index 0)
          (while (< index h-length)
            (set!
              (array-ref h index)
              (byte_buf.bytes-ref encoded (+ (+ prefix-length db-length) index)))
            (set! index (+ index 1)))
          (if (not valid)
            (RsaVerifyInvalidSignature)
            (match (rsa-mgf1 hash (slice-view h 0 h-length) db-length)
              [(RsaMgf1InvalidLength _) (RsaVerifyInvalidSignature)]
              [(RsaMgf1HashFailure error) error]
              [(RsaMgf1Ok mask)
                (let
                  [db : byte_buf.ByteBuf (byte_buf.with-capacity db-length)]
                  [db-index : i64 0]
                  [padding-length : i64 (- (- db-length h-length) 1)]
                  [padding-valid : bool true]
                  (while (< db-index db-length)
                    (let
                      [raw : u8
                        (bit-xor
                          (byte_buf.bytes-ref
                            encoded
                            (+ prefix-length db-index))
                          (byte_buf.bytes-ref
                            (byte_buf.as-bytes (& mask))
                            db-index))]
                      [selected : u8
                        (if (= db-index 0)
                          (bit-and raw low-mask)
                          raw)]
                      (set! db (byte_buf.push db selected))
                      (if (and
                        (< db-index padding-length)
                        (!= selected (cast 0 : u8)))
                        (set! padding-valid false)
                        unit)
                      (set! db-index (+ db-index 1))))
                  (if (!=
                    (byte_buf.bytes-ref
                      (byte_buf.as-bytes (& db))
                      padding-length)
                    (cast 1 : u8))
                    (set! padding-valid false)
                    unit)
                  (if (not padding-valid)
                    (RsaVerifyInvalidSignature)
                    (let
                      [m-prime : byte_buf.ByteBuf
                        (byte_buf.with-capacity (+ 8 (* 2 h-length)))]
                      [part : i64 0]
                      (while (< part 8)
                        (set! m-prime (byte_buf.push m-prime (cast 0 : u8)))
                        (set! part (+ part 1)))
                      (set! part 0)
                      (while (< part h-length)
                        (set!
                          m-prime
                          (byte_buf.push m-prime (array-ref message-hash part)))
                        (set! part (+ part 1)))
                      (set! part 0)
                      (while (< part h-length)
                        (set!
                          m-prime
                          (byte_buf.push
                            m-prime
                            (byte_buf.bytes-ref
                              (byte_buf.as-bytes (& db))
                              (+ (+ padding-length 1) part))))
                        (set! part (+ part 1)))
                      (match (hash-message hash (byte_buf.as-bytes (& m-prime)))
                        [(RsaDigestErr error) error]
                        [(RsaDigestOk recomputed)
                          (let
                            [same : bool true]
                            (set! part 0)
                            (while (< part h-length)
                              (if (!=
                                (array-ref recomputed.octets part)
                                (array-ref h part))
                                (set! same false)
                                unit)
                              (set! part (+ part 1)))
                            (if same
                              (RsaVerifyOk)
                              (RsaVerifyInvalidSignature)))]))))])))))))

;: Verify an exact message and modulus-width RSASSA-PKCS1-v1_5 signature.
;: TLS/X.509/SSH policy admission belongs to their adapters.
(define (verify-pkcs1
  [hash : (& RsaHash)]
  [key : (& rsa.RsaPublicKey)]
  [message : (& message bytes)]
  [signature : (& signature bytes)]) : RsaVerifyResult
  (match (rsa.public-exponentiate key signature)
    [(ErrRsaPublicBytes error) (RsaVerifyCoreFailure error)]
    [(OkRsaPublicBytes encoded)
      (match (hash-message hash message)
        [(RsaDigestErr error) error]
        [(RsaDigestOk digest)
          (if (rsa-pkcs1-encoding-valid?
            hash
            (byte_buf.as-bytes (& encoded))
            (slice-view digest.octets 0 digest.length))
            (RsaVerifyOk)
            (RsaVerifyInvalidSignature))])]))

;: Verify an exact message and modulus-width RSASSA-PSS signature with SHA-256
;: or SHA-384, MGF1 over the same hash, a digest-sized salt and trailer 1.
(define (verify-pss
  [hash : (& RsaHash)]
  [key : (& rsa.RsaPublicKey)]
  [message : (& message bytes)]
  [signature : (& signature bytes)]) : RsaVerifyResult
  (match hash
    [(RsaSha256) unit]
    [(RsaSha384) unit]
    [(RsaSha512) (return (RsaVerifyInvalidSignature))])
  (match (rsa.public-exponentiate key signature)
    [(ErrRsaPublicBytes error) (RsaVerifyCoreFailure error)]
    [(OkRsaPublicBytes encoded)
      (match (hash-message hash message)
        [(RsaDigestErr error) error]
        [(RsaDigestOk digest)
          (rsa-pss-encoding-valid
            hash
            (byte_buf.as-bytes (& encoded))
            (rsa.modulus-bit-length key)
            (slice-view digest.octets 0 digest.length))])]))