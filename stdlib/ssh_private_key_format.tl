;# Bounded single-key openssh-key-v1 syntax. parse-envelope accepts caller-selected
;# armor with consistent LF or CRLF and a terminated final boundary. open-clear
;# consumes a none envelope. parse-decrypted consumes external secret scratch
;# of the ciphertext's exact size. Neither routine performs key arithmetic.
;#
;# Call parse-envelope with default-limits or a tighter KeyLimits. A successful
;# envelope owns its payload until open-clear consumes it or close-envelope
;# wipes it. For bcrypt, borrow header and payload for the downstream KDF and
;# cipher, then pass the resulting SecretBytes to parse-decrypted. Close the
;# envelope on every path. All ErrKey/ErrEnvelope payloads are fixed categories.
;# Close successful raw keys or move their components to the next owner.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.base64 as b64)
(import stdlib.crypto_secret as secret)
(import stdlib.ssh_wire_core as wire)

;: Public diagnostic categories. No variant carries source bytes or offsets.
(defenum KeyError
  (Malformed)
  (UnsupportedMode)
  (UnsupportedKey)
  (ResourcePolicy)
  (PassphraseRequired)
  (WrongPassphraseOrCorruptKey))

;: Clear uses an eight-byte block. Bcrypt selects aes256-ctr with a 16-byte block.
(defenum KeyMode
  (Clear)
  (Bcrypt))

;: The two plain SSH key types admitted by the container parser.
(defenum KeyAlgorithm
  (Ed25519)
  (Rsa))

;: Byte budgets, apart from rounds (bcrypt work). Modulus and component cap unsigned magnitudes.
(defstruct KeyLimits
  (file i64)
  (decoded i64)
  (line i64)
  (salt i64)
  (rounds i64)
  (modulus i64)
  (component i64)
  (comment i64))

;: Budgets for one file. Compact armor fits one 65536-byte secret owner.
(define (default-limits) : KeyLimits
  (KeyLimits 131072 49152 1024 64 1000000 2048 2048 8192))

;: The witness is a field of the same move-only owner as the allocation.
;: All uses of the raw constructor are synchronous under a borrow of Scratch.
;: No safe accessor returns a byte view of this aggregate.
(defstruct Scratch
  (:cleanup close-scratch)
  (storage secret.SecretBytes (:owned) (:opaque))
  (witness String (:opaque)))

;: Public metadata. public contains the Ed25519 public key or unsigned RSA modulus.
(defstruct Header
  (mode KeyMode)
  (algorithm KeyAlgorithm)
  (rounds i64)
  (salt buf.ByteBuf)
  (public buf.ByteBuf)
  (exponent buf.ByteBuf))

;: Validated outer header, admitted policy and cleanup-owned private-list bytes.
(defstruct Envelope
  (:cleanup close-envelope)
  (limits KeyLimits (:opaque))
  (header Header (:opaque))
  (payload secret.SecretBytes (:owned) (:opaque)))

;: Either one owned envelope or a redacted classification.
(defenum EnvelopeResult
  (:cleanup close-envelope-result)
  (:must-use)
  (OkEnvelope Envelope (:owned))
  (ErrEnvelope KeyError))

;: Ed25519 seed and public bytes, or unsigned RSA n, e, d, iqmp, p, q in that order.
(defenum RawKey
  (:cleanup close-key)
  (Ed25519Key secret.SecretBytes (:owned) buf.ByteBuf)
  (RsaKey
    buf.ByteBuf
    buf.ByteBuf
    secret.SecretBytes
    (:owned)
    secret.SecretBytes
    (:owned)
    secret.SecretBytes
    (:owned)
    secret.SecretBytes
    (:owned)))

;: Raw key components awaiting mathematical validation, or a redacted failure.
(defenum KeyResult
  (:cleanup close-key-result)
  (:must-use)
  (OkKey RawKey (:owned))
  (ErrKey KeyError))

;: One bounded, initialized component owner or a resource error.
(defenum BytesResult
  (:cleanup close-bytes-result)
  (:must-use)
  (OkBytes secret.SecretBytes (:owned))
  (ErrBytes KeyError))

;: Borrow public header fields while their envelope is live.
(define (header [envelope : (& e Envelope)]) : (& e Header)
  (& envelope.header))

;: Borrow the clear list or ciphertext for a downstream provider.
(define (payload [envelope : (& e Envelope)]) : (& e secret.SecretBytes)
  (& envelope.payload))

;: Copy one validated component into its own exact-capacity secret allocation.
(define (retain [source : (& bytes)]) : BytesResult
  (match (secret.bytes-from-bytes source (buf.bytes-length source))
    [(SecretBytesOk owner) (OkBytes owner)]
    [(SecretBytesErr _) (ErrBytes (ResourcePolicy))]))

;: Map a cursor error without exposing offsets or data.
(define (wire-error [d : (& wire.SshDecoder)]) : KeyError
  (if (= d.error.code wire.error-length-range)
    (ResourcePolicy)
    (Malformed)))

;: Retain a public field after structural validation.
(define (public-copy [source : (& bytes)] [span : (& wire.SshSpan)]) : buf.ByteBuf
  (buf.from-bytes-range source span.start span.count))

;: Block alignment in bytes for the admitted cipher.
(define (block-size [mode : (& KeyMode)]) : i64
  (match mode
    [(Clear) 8]
    [(Bcrypt) 16]))

;: Read one minimal positive mpint, budgeting the unsigned magnitude independently of its sign octet.
(define (positive [d : (&mut wire.SshDecoder)] [v : (& bytes)] [limit : i64]) : wire.SshSpan
  (let
    [m (wire.decoder-mpint-positive! d v (+ limit 1))]
    (when
      (> m.magnitude.count limit)
      (wire.decoder-fail! d wire.error-length-range d.pos))
    m.magnitude))

;: Parse decoded container bytes and copy the payload into an independent cleanup owner.
(define (parse-binary [v : (& bytes)] [limits : (& KeyLimits)]) : EnvelopeResult
  (when
    (or (not (limits-valid? limits)) (> (buf.bytes-length v) limits.decoded))
    (return (ErrEnvelope (ResourcePolicy))))
  (let
    [d (wire.decoder-new v)]
    (wire.decoder-take! (&mut d) 15)
    (when
      (or
        d.failed
        (!= (buf.bytes-ref v 14) (cast 0 : u8))
        (not (wire.span-equals? v (& (wire.SshSpan 0 14)) "openssh-key-v1")))
      (return (ErrEnvelope (Malformed))))
    (let
      [cipher (wire.decoder-string! (&mut d) v 64)]
      [kdf (wire.decoder-string! (&mut d) v 64)]
      [opts (wire.decoder-string! (&mut d) v limits.decoded)]
      [count (wire.decoder-uint32! (&mut d) v)]
      (when d.failed (return (ErrEnvelope (wire-error (& d)))))
      (when (!= count 1) (return (ErrEnvelope (Malformed))))
      (let
        [outer (wire.decoder-string! (&mut d) v limits.decoded)]
        [list-span (wire.decoder-string! (&mut d) v limits.decoded)]
        [mode : KeyMode (Clear)]
        [rounds : i64 0]
        [salt (wire.SshSpan 0 0)]
        (wire.decoder-finish! (&mut d))
        (when d.failed (return (ErrEnvelope (wire-error (& d)))))
        (cond
          [(and
              (wire.span-equals? v (& cipher) "none")
              (wire.span-equals? v (& kdf) "none"))
            (when (!= opts.count 0) (return (ErrEnvelope (Malformed))))]
          [(and
              (wire.span-equals? v (& cipher) "aes256-ctr")
              (wire.span-equals? v (& kdf) "bcrypt"))
            (let
              [kd (wire.decoder-sub (& opts))]
              (set! mode (Bcrypt))
              (set! salt (wire.decoder-string! (&mut kd) v limits.salt))
              (set! rounds (wire.decoder-uint32! (&mut kd) v))
              (wire.decoder-finish! (&mut kd))
              (when kd.failed (return (ErrEnvelope (wire-error (& kd)))))
              (when
                (or (= rounds 0) (= salt.count 0))
                (return (ErrEnvelope (Malformed))))
              (when
                (> rounds limits.rounds)
                (return (ErrEnvelope (ResourcePolicy)))))]
          [else (return (ErrEnvelope (UnsupportedMode)))])
        (let
          [block (block-size (& mode))]
          [p (wire.decoder-sub (& outer))]
          [name (wire.decoder-string! (&mut p) v 64)]
          [algorithm : KeyAlgorithm (Ed25519)]
          [exp (wire.SshSpan 0 0)]
          [pub (wire.SshSpan 0 0)]
          (when
            (or (< list-span.count block) (!= (% list-span.count block) 0))
            (return (ErrEnvelope (Malformed))))
          (when p.failed (return (ErrEnvelope (wire-error (& p)))))
          (cond
            [(wire.span-equals? v (& name) "ssh-ed25519")
              (set! pub (wire.decoder-string! (&mut p) v 32))
              (when (!= pub.count 32) (return (ErrEnvelope (Malformed))))]
            [(wire.span-equals? v (& name) "ssh-rsa")
              (set! algorithm (Rsa))
              (set! exp (positive (&mut p) v limits.component))
              (set! pub (positive (&mut p) v limits.modulus))]
            [else (return (ErrEnvelope (UnsupportedKey)))])
          (wire.decoder-finish! (&mut p))
          (when p.failed (return (ErrEnvelope (wire-error (& p)))))
          (let
            [private-list (try (retain (wire.span-bytes v (& list-span))))]
            (OkEnvelope
              (Envelope
                (copy-limits limits)
                (Header
                  mode
                  algorithm
                  rounds
                  (public-copy v (& salt))
                  (public-copy v (& pub))
                  (public-copy v (& exp)))
                private-list))))))))

;: Compare equal-length public copies over their complete length.
(define (matches-public?
  [v : (& bytes)]
  [span : (& wire.SshSpan)]
  [public : (& buf.ByteBuf)]) : bool
  (when (!= span.count public.len) (return false))
  (let
    [difference : u8 (cast 0 : u8)]
    (for [i (iterator.range 0 span.count)]
      (set!
        difference
        (bit-or
          difference
          (bit-xor (buf.bytes-ref v (+ span.start i)) (buf.ref public i)))))
    (= difference (cast 0 : u8))))

;: Consume a bounded opaque comment and check every deterministic padding byte.
(define (read-tail
  [v : (& bytes)]
  [d : (&mut wire.SshDecoder)]
  [limits : (& KeyLimits)]
  [block : i64]) : bool
  (wire.decoder-string! d v limits.comment)
  (let
    [count (wire.decoder-remaining d)]
    [difference : i64 0]
    (when (or d.failed (>= count block)) (return false))
    (for [i (iterator.range 0 count)]
      (set!
        difference
        (bit-or difference (bit-xor (wire.decoder-byte! d v) (+ i 1)))))
    (= difference 0)))

;: Validate the private list and retain only raw key components.
(define (parse-private
  [v : (& bytes)]
  [h : (& Header)]
  [limits : (& KeyLimits)]) : KeyResult
  (when
    (or (not (limits-valid? limits)) (> (buf.bytes-length v) limits.decoded))
    (return (ErrKey (ResourcePolicy))))
  (let
    [d (wire.decoder-new v)]
    [a (wire.decoder-uint32! (&mut d) v)]
    [b (wire.decoder-uint32! (&mut d) v)]
    [name (wire.decoder-string! (&mut d) v 64)]
    [block (block-size (& h.mode))]
    (when
      (or d.failed (!= a b) (!= (% d.end block) 0))
      (return (ErrKey (Malformed))))
    (match h.algorithm
      [(Ed25519)
        (let
          [pub (wire.decoder-string! (&mut d) v 32)]
          [sk (wire.decoder-string! (&mut d) v 64)]
          (when
            (or
              (not (wire.span-equals? v (& name) "ssh-ed25519"))
              (!= pub.count 32)
              (!= sk.count 64))
            (return (ErrKey (Malformed))))
          (let
            [inner-ok (matches-public? v (& pub) (& h.public))]
            [suffix-ok
              (matches-public?
                v
                (& (wire.SshSpan (+ sk.start 32) 32))
                (& h.public))]
            (unless (and inner-ok suffix-ok) (return (ErrKey (Malformed)))))
          (unless
            (read-tail v (&mut d) limits block)
            (return (ErrKey (wire-error (& d)))))
          (let
            [seed (try (retain (buf.bytes-slice-view v sk.start 32)))]
            (OkKey (Ed25519Key seed (public-copy v (& pub))))))]
      [(Rsa)
        (let
          [n (positive (&mut d) v limits.modulus)]
          [e (positive (&mut d) v limits.component)]
          [priv (positive (&mut d) v limits.component)]
          [iqmp (positive (&mut d) v limits.component)]
          [p (positive (&mut d) v limits.component)]
          [q (positive (&mut d) v limits.component)]
          (when d.failed (return (ErrKey (wire-error (& d)))))
          (when
            (or
              (not (wire.span-equals? v (& name) "ssh-rsa"))
              (not (matches-public? v (& n) (& h.public)))
              (not (matches-public? v (& e) (& h.exponent))))
            (return (ErrKey (Malformed))))
          (unless
            (read-tail v (&mut d) limits block)
            (return (ErrKey (wire-error (& d)))))
          (let
            [d-key (try (retain (wire.span-bytes v (& priv))))]
            [inverse
              (match (retain (wire.span-bytes v (& iqmp)))
                [(OkBytes component) component]
                [(ErrBytes err)
                  (secret.close-bytes d-key)
                  (return (ErrKey err))])]
            [prime-p
              (match (retain (wire.span-bytes v (& p)))
                [(OkBytes component) component]
                [(ErrBytes err)
                  (secret.close-bytes d-key)
                  (secret.close-bytes inverse)
                  (return (ErrKey err))])]
            [prime-q
              (match (retain (wire.span-bytes v (& q)))
                [(OkBytes component) component]
                [(ErrBytes err)
                  (secret.close-bytes d-key)
                  (secret.close-bytes inverse)
                  (secret.close-bytes prime-p)
                  (return (ErrKey err))])]
            (OkKey
              (RsaKey
                (public-copy v (& n))
                (public-copy v (& e))
                d-key
                inverse
                prime-p
                prime-q))))])))

;: The initialized range is checked while scratch remains borrowed. None of
;: the three consumers returns a reference, offset into scratch, or pointer.
(define (inspect-private
  [scratch : (& scratch Scratch)]
  [h : (& Header)]
  [limits : (& KeyLimits)]) : KeyResult
  (let
    [n (secret.bytes-length (& scratch.storage))]
    (match (unsafe
      (secret.bytes-read-pointer (& scratch.storage) 0 n))
      [(SecretReadErr _) (ErrKey (Malformed))]
      [(SecretReadOk ptr)
        (parse-private
          (unsafe
            (buf.tl_bytes_view_from_str_parts ptr n (& scratch.witness)))
          h
          limits)])))

;: Consume an envelope, wiping its entire payload on every outcome.
(define (open-clear [input : Envelope]) : KeyResult
  (match input
    [(Envelope limits h owner)
      (match h.mode
        [(Bcrypt)
          (secret.close-bytes owner)
          (ErrKey (PassphraseRequired))]
        [(Clear) (inspect-private (& (Scratch owner "")) (& h) (& limits))])]))

;: Consume supplied clear scratch and collapse protected failures into a single category.
(define (parse-decrypted [input : (& Envelope)] [clear : secret.SecretBytes]) : KeyResult
  (when
    (!= (secret.bytes-length (& clear)) (secret.bytes-length (& input.payload)))
    (secret.close-bytes clear)
    (return (ErrKey (WrongPassphraseOrCorruptKey))))
  (match (inspect-private
    (& (Scratch clear ""))
    (& input.header)
    (& input.limits))
    [(OkKey key) (OkKey key)]
    [(ErrKey _) (ErrKey (WrongPassphraseOrCorruptKey))]))

;: Keep the originally admitted limits for the private phase.
(define (copy-limits [l : (& KeyLimits)]) : KeyLimits
  (KeyLimits
    l.file
    l.decoded
    l.line
    l.salt
    l.rounds
    l.modulus
    l.component
    l.comment))

;: Check all budgets before arithmetic or allocation.
(define (limits-valid? [l : (& KeyLimits)]) : bool
  (and
    (>= l.file 0)
    (<= l.file 131072)
    (>= l.decoded 0)
    (<= l.decoded 49152)
    (> l.line 0)
    (>= l.salt 0)
    (>= l.rounds 0)
    (>= l.modulus 0)
    (<= l.modulus 65536)
    (>= l.component 0)
    (<= l.component 65536)
    (>= l.comment 0)))

;: Offsets of complete body lines and alphabet byte count.
(defstruct Armor
  (start i64)
  (end i64)
  (chars i64))

;: Envelope framing plan or error before a scratch allocation.
(defenum ArmorResult
  (:must-use)
  (OkArmor Armor)
  (ErrArmor KeyError))

;: Check markers, line grammar, alphabet and decoded size before allocating.
(define (plan-armor [v : (& bytes)] [l : (& KeyLimits)]) : ArmorResult
  (let
    [n (buf.bytes-length v)]
    [pos : i64 0]
    [crlf : bool false]
    [body-start : i64 0]
    [chars : i64 0]
    [padding : i64 0]
    (when
      (or (not (limits-valid? l)) (> n l.file))
      (return (ErrArmor (ResourcePolicy))))
    (while (< pos n)
      (let
        [start pos]
        (while (and (< pos n) (!= (cast (buf.bytes-ref v pos) : i64) 10))
          (+= pos 1))
        (when (= pos n) (return (ErrArmor (Malformed))))
        (let
          [cr
            (and (> pos start) (= (cast (buf.bytes-ref v (- pos 1)) : i64) 13))]
          [width
            (-
              (- pos start)
              (if cr
                1
                0))]
          [line (wire.SshSpan start width)]
          (+= pos 1)
          (cond
            [(= start 0)
              (unless
                (wire.span-equals?
                  v
                  (& line)
                  "-----BEGIN OPENSSH PRIVATE KEY-----")
                (return (ErrArmor (Malformed))))
              (set! crlf cr)
              (set! body-start pos)]
            [(!= cr crlf) (return (ErrArmor (Malformed)))]
            [(wire.span-equals? v (& line) "-----END OPENSSH PRIVATE KEY-----")
              (when
                (or (!= pos n) (= chars 0) (!= (% chars 4) 0))
                (return (ErrArmor (Malformed))))
              (when
                (> (- (* (/ chars 4) 3) padding) l.decoded)
                (return (ErrArmor (ResourcePolicy))))
              (return (OkArmor (Armor body-start start chars)))]
            [else
              (when (> width l.line) (return (ErrArmor (ResourcePolicy))))
              (when (= width 0) (return (ErrArmor (Malformed))))
              (for [i (iterator.range start (+ start width))]
                (let
                  [c (buf.bytes-ref v i)]
                  (if (= (cast c : i64) 61)
                    (begin
                      (+= padding 1)
                      (when (> padding 2) (return (ErrArmor (Malformed)))))
                    (when
                      (or (> padding 0) (< (b64.base64-value c) 0))
                      (return (ErrArmor (Malformed)))))))
              (+= chars width)]))))
    (ErrArmor (Malformed))))

;: Strict base64's planner checks the complete alphabet, final quantum and pad
;: bits before any sink write. Its ByteBuf sink cannot own secret storage.
(define (decode-into!
  [encoded : (& bytes)]
  [dst : (&mut secret.SecretBytes)]
  [cap : i64]) : bool
  (match (b64.decoded-length encoded cap)
    [(Base64LengthErr _) false]
    [(Base64LengthOk size)
      (match (unsafe
        (secret.bytes-write-pointer dst 0 size))
        [(SecretWriteErr _) false]
        [(SecretWriteOk raw)
          (let
            [bits : i64 0]
            [pending : i64 0]
            [out : i64 0]
            (when
              (unsafe
                (b64.base64-ranges-overlap?
                  (cast (ptr->int (buf.bytes-data encoded)) : i64)
                  (buf.bytes-length encoded)
                  (cast (ptr->int raw) : i64)
                  (secret.bytes-capacity dst)))
              (return false))
            (for [i (iterator.range 0 (buf.bytes-length encoded))]
              (let
                [value (b64.base64-value (buf.bytes-ref encoded i))]
                (when
                  (>= value 0)
                  (set! bits (bit-or (shl bits 6) value))
                  (+= pending 6)
                  (when
                    (>= pending 8)
                    (-= pending 8)
                    (unsafe
                      (ptr-write!
                        (ptr-offset raw out)
                        (cast (shr bits pending) : u8)))
                    (set! bits (bit-and bits (- (shl 1 pending) 1)))
                    (+= out 1)))))
            (match (unsafe
              (secret.bytes-set-length! dst size))
              [(SecretOk) true]
              [(SecretErr _) false]))])]))

;: Choose an exact-size allocation or transfer an existing secret owner for
;: decoded container bytes. Parsing wipes even unused capacity on every exit.
(defenum DecodeStorage
  (:cleanup close-decode-storage)
  (AllocateScratch)
  (UseScratch secret.SecretBytes (:owned)))

;: Take the supplied owner if its capacity suffices, or allocate the planned size.
(define (take-storage [choice : DecodeStorage] [size : i64]) : BytesResult
  (match choice
    [(AllocateScratch)
      (match (secret.bytes-new size)
        [(SecretBytesOk dst) (OkBytes dst)]
        [(SecretBytesErr _) (ErrBytes (ResourcePolicy))])]
    [(UseScratch dst)
      (if (< (secret.bytes-capacity (& dst)) size)
        (begin
          (secret.close-bytes dst)
          (ErrBytes (ResourcePolicy)))
        (OkBytes dst))]))

;: Validate compact canonical base64 before writing into the selected owner.
(define (decode-armor
  [scratch : (& scratch Scratch)]
  [limits : (& KeyLimits)]
  [choice : DecodeStorage]) : EnvelopeResult
  (let
    [n (secret.bytes-length (& scratch.storage))]
    (match (unsafe
      (secret.bytes-read-pointer (& scratch.storage) 0 n))
      [(SecretReadErr _)
        (close-decode-storage choice)
        (ErrEnvelope (Malformed))]
      [(SecretReadOk ptr)
        (let
          [encoded : (& scratch bytes)
            (unsafe
              (buf.tl_bytes_view_from_str_parts ptr n (& scratch.witness)))]
          (match (b64.decoded-length encoded limits.decoded)
            [(Base64LengthErr _)
              (close-decode-storage choice)
              (ErrEnvelope (Malformed))]
            [(Base64LengthOk size)
              (let
                [dst (try (take-storage choice size))]
                (with
                  ([binary (Scratch dst "") close-scratch])
                  (unless
                    (decode-into! encoded (&mut binary.storage) size)
                    (return (ErrEnvelope (Malformed))))
                  (match (unsafe
                    (secret.bytes-read-pointer (& binary.storage) 0 size))
                    [(SecretReadErr _) (ErrEnvelope (Malformed))]
                    [(SecretReadOk data)
                      (parse-binary
                        (unsafe
                          (buf.tl_bytes_view_from_str_parts
                            data
                            size
                            (& binary.witness)))
                        limits)])))]))])))

;: Compact accepted body lines into cleanup-owned storage without a String copy.
(define (compact-armor [input : (& bytes)] [limits : (& KeyLimits)]) : BytesResult
  (let
    [plan (try (plan-armor input limits))]
    (match (secret.bytes-new plan.chars)
      [(SecretBytesErr _) (ErrBytes (ResourcePolicy))]
      [(SecretBytesOk owner)
        (match (unsafe
          (secret.bytes-write-pointer (&mut owner) 0 plan.chars))
          [(SecretWriteErr _)
            (secret.close-bytes owner)
            (ErrBytes (Malformed))]
          [(SecretWriteOk raw)
            (let
              [out : i64 0]
              (for [i (iterator.range plan.start plan.end)]
                (let
                  [c (buf.bytes-ref input i)]
                  (unless
                    (or (= (cast c : i64) 10) (= (cast c : i64) 13))
                    (unsafe
                      (ptr-write! (ptr-offset raw out) c))
                    (+= out 1))))
              (match (unsafe
                (secret.bytes-set-length! (&mut owner) out))
                [(SecretErr _)
                  (secret.close-bytes owner)
                  (ErrBytes (Malformed))]
                [(SecretOk) (OkBytes owner)]))])])))

;: Parse one exact armored file using caller-selected cleanup-owned decode storage.
(define (parse-envelope-using
  [input : (& bytes)]
  [limits : (& KeyLimits)]
  [choice : DecodeStorage]) : EnvelopeResult
  (match (compact-armor input limits)
    [(ErrBytes err)
      (close-decode-storage choice)
      (ErrEnvelope err)]
    [(OkBytes compact) (decode-armor (& (Scratch compact "")) limits choice)]))

;: Parse exactly one armored key file with LF or CRLF and a final line ending.
(define (parse-envelope [input : (& bytes)] [limits : (& KeyLimits)]) : EnvelopeResult
  (parse-envelope-using input limits (AllocateScratch)))