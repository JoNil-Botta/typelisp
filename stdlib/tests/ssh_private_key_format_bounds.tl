; Synthetic wire vectors. RSA components intentionally test syntax only.
; The protected control substitutes already-clear bytes at the provider boundary.
(import stdlib.ssh_private_key_format as key)
(import stdlib.ssh_wire_core as wire)
(import stdlib.base64 as b64)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_secret as secret)
(import stdlib.iterator)
(import stdlib.test)

(define (vector [text : String]) : buf.ByteBuf
  (match (b64.decode (buf.str-as-bytes (& text)) 1024)
    [(Base64DecodeOk data) data]
    [(Base64DecodeErr _)
      (test.assert-true false "fixture base64")
      (buf.new)]))

(define (ed-plain) : buf.ByteBuf
  (vector
    "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZWQyNTUxOQAAACAAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHwAAAIhBQkNEQUJDRAAAAAtzc2gtZWQyNTUxOQAAACAAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHwAAAEBYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAAAAECAwQF"))

(define (ed-protected) : buf.ByteBuf
  (vector
    "b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAADAAAAARzYWx0AAAABAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAAkEFCQ0RBQkNEAAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAAQFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYAAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8AAAAAAQIDBAUGBwgJCgsMDQ=="))

(define (rsa-plain) : buf.ByteBuf
  (vector
    "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAFgAAAAdzc2gtcnNhAAAAAQMAAAACAIAAAAA4QUJDREFCQ0QAAAAHc3NoLXJzYQAAAAIAgAAAAAEDAAAAAQ8AAAABCQAAAAEDAAAAAQUAAAAAAQI="))

(define (rsa-protected) : buf.ByteBuf
  (vector
    "b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAADAAAAARzYWx0AAAABAAAAAEAAAAWAAAAB3NzaC1yc2EAAAABAwAAAAIAgAAAAEBBQkNEQUJDRAAAAAdzc2gtcnNhAAAAAgCAAAAAAQMAAAABDwAAAAEJAAAAAQMAAAABBQAAAAABAgMEBQYHCAkK"))

(define (armor [binary : (& bytes)]) : buf.ByteBuf
  (match (b64.encode binary 8192)
    [(Base64EncodeErr _)
      (test.assert-true false "encode fixture")
      (buf.new)]
    [(Base64EncodeOk text)
      (let
        [out (buf.from-string "-----BEGIN OPENSSH PRIVATE KEY-----\n")]
        (set! out (buf.append-bytes out (buf.as-bytes (& text))))
        (buf.append-string out "\n-----END OPENSSH PRIVATE KEY-----\n"))]))

(define (accepted?
  [input : (& bytes)]
  [limits : (& key.KeyLimits)]
  [encrypted : bool]) : bool
  (match (key.parse-envelope input limits)
    [(ErrEnvelope _) false]
    [(OkEnvelope envelope)
      (if encrypted
        (with
          ([env envelope key.close-envelope])
          (let
            [src (key.payload (& env))]
            [n (secret.bytes-length src)]
            (match (secret.bytes-new n)
              [(SecretBytesErr _) false]
              [(SecretBytesOk dst)
                (match (secret.bytes-copy-range! src 0 (&mut dst) 0 n)
                  [(SecretErr _)
                    (secret.close-bytes dst)
                    false]
                  [(SecretOk)
                    (match (key.parse-decrypted (& env) dst)
                      [(OkKey k)
                        (key.close-key k)
                        true]
                      [(ErrKey _) false])])])))
        (match (key.open-clear envelope)
          [(OkKey k)
            (key.close-key k)
            true]
          [(ErrKey _) false]))]))

(define (admitted?
  [binary : (& buf.ByteBuf)]
  [limits : (& key.KeyLimits)]
  [protected : bool]) : bool
  (let
    [file (armor (buf.as-bytes binary))]
    (accepted? (buf.as-bytes (& file)) limits protected)))

(define (corrupt!
  [binary : (&mut buf.ByteBuf)]
  [at : i64]
  [replacement : i64]
  [protected : bool]) : unit
  (let
    [original (array-ref binary.slots at)]
    (set! (array-ref binary.slots at) (cast replacement : u8))
    (test.assert-false
      (admitted? binary (& (key.default-limits)) protected)
      "corrupt wire field accepted")
    (set! (array-ref binary.slots at) original)))

(define (field-errors) : unit
  (let
    [ed (ed-plain)]
    [rsa (rsa-plain)]
    [bcrypt (ed-protected)]
    [ed-lengths : (Array i64 12)
      (array 15 23 31 35 39 43 58 94 106 121 157 225)]
    [rsa-lengths : (Array i64 17)
      (array 15 23 31 35 39 43 54 59 65 77 88 94 99 104 109 114 119)]
    (for [i (iterator.range 0 (length ed-lengths))]
      (corrupt! (&mut ed) (array-ref ed-lengths i) 255 false))
    (for [i (iterator.range 0 (length rsa-lengths))]
      (corrupt! (&mut rsa) (array-ref rsa-lengths i) 255 false))
    (for [i (iterator.range 0 15)]
      (corrupt! (&mut ed) i 255 false))
    (corrupt! (&mut ed) 38 0 false)
    (corrupt! (&mut ed) 38 2 false)
    (corrupt! (&mut ed) 19 120 false)
    (corrupt! (&mut ed) 27 120 false)
    (corrupt! (&mut ed) 47 120 false)
    (corrupt! (&mut ed) 98 0 false)
    (corrupt! (&mut ed) 110 0 false)
    ; Outer public, inner public and public suffix of the private string.
    (for [i (iterator.range 0 32)]
      (corrupt! (&mut ed) (+ 62 i) 255 false)
      (corrupt! (&mut ed) (+ 125 i) 255 false)
      (corrupt! (&mut ed) (+ 193 i) 255 false))
    (for [i (iterator.range 229 ed.len)]
      (corrupt! (&mut ed) i 255 false))
    ; Zero, negative and redundant sign octets; inner n/e copy mismatches.
    (corrupt! (&mut rsa) 58 0 false)
    (corrupt! (&mut rsa) 63 128 false)
    (corrupt! (&mut rsa) 64 127 false)
    (corrupt! (&mut rsa) 93 129 false)
    (corrupt! (&mut rsa) 98 5 false)
    (for [i (iterator.range 0 4)]
      (corrupt! (&mut rsa) (+ 103 (* i 5)) 0 false)
      (corrupt! (&mut rsa) (+ 103 (* i 5)) 128 false))
    (corrupt! (&mut bcrypt) 19 120 true)
    (corrupt! (&mut bcrypt) 33 120 true)
    (corrupt! (&mut bcrypt) 43 255 true)
    (corrupt! (&mut bcrypt) 46 0 true)
    (corrupt! (&mut bcrypt) 54 0 true)
    (corrupt! (&mut bcrypt) 51 255 true)
    (set! ed (wire.push-byte ed 0))
    (test.assert-false
      (admitted? (& ed) (& (key.default-limits)) false)
      "outer suffix")))

(define (padding
  [template : buf.ByteBuf]
  [start : i64]
  [comment : i64]
  [block : i64]) : unit
  (let
    [protected (= block 16)]
    [limits (key.default-limits)]
    (for [length (iterator.range 0 block)]
      (let
        [binary (buf.from-bytes-range (buf.as-bytes (& template)) 0 comment)]
        (set! binary (wire.push-uint32 binary length))
        (for [i (iterator.range 0 length)]
          (set! binary (wire.push-byte binary 255)))
        (let
          [pad (% (- block (% (- binary.len start) block)) block)]
          (for [i (iterator.range 0 pad)]
            (set! binary (wire.push-byte binary (+ i 1))))
          (set!
            (array-ref binary.slots (- start 1))
            (cast (- binary.len start) : u8))
          (test.assert-true
            (admitted? (& binary) (& limits) protected)
            "valid padding")
          (for [i (iterator.range (- binary.len pad) binary.len)]
            (corrupt! (&mut binary) i 0 protected))
          (when
            (> length 0)
            (set! limits.comment (- length 1))
            (test.assert-false
              (admitted? (& binary) (& limits) protected)
              "comment cap")
            (set! limits.comment 8192))
          (for [i (iterator.range 0 block)]
            (set! binary (wire.push-byte binary (+ (+ pad i) 1))))
          (set!
            (array-ref binary.slots (- start 1))
            (cast (- binary.len start) : u8))
          (test.assert-false
            (admitted? (& binary) (& limits) protected)
            "whole block of padding"))))))

(define (framing) : unit
  (let
    [binary (ed-plain)]
    [file (armor (buf.as-bytes (& binary)))]
    [limits (key.default-limits)]
    (for [i (iterator.range 0 file.len)]
      (test.assert-false
        (accepted?
          (buf.bytes-slice-view (buf.as-bytes (& file)) 0 i)
          (& limits)
          false)
        "text truncation"))
    (for [i (iterator.range 0 binary.len)]
      (let
        [trunc (armor (buf.bytes-slice-view (buf.as-bytes (& binary)) 0 i))]
        (test.assert-false
          (accepted? (buf.as-bytes (& trunc)) (& limits) false)
          "binary truncation")))
    (let
      [positions : (Array i64 8)
        (array 0 12 35 36 37 40 (- file.len 9) (- file.len 1))]
      (for [i (iterator.range 0 (length positions))]
        (let
          [at (array-ref positions i)]
          [orig (array-ref file.slots at)]
          (for [j (iterator.range 0 5)]
            (let
              [bad : (Array i64 5) (array 0 9 13 32 45)]
              (when
                (!= (cast orig : i64) (array-ref bad j))
                (set! (array-ref file.slots at) (cast (array-ref bad j) : u8))
                (test.assert-false
                  (accepted? (buf.as-bytes (& file)) (& limits) false)
                  "illegal envelope byte"))))
          (set! (array-ref file.slots at) orig))))
    (let
      [joined
        (buf.append-bytes
          (buf.from-bytes (buf.as-bytes (& file)))
          (buf.as-bytes (& file)))]
      (test.assert-false
        (accepted? (buf.as-bytes (& joined)) (& limits) false)
        "second envelope"))
    (set! limits.file (- file.len 1))
    (test.assert-false
      (accepted? (buf.as-bytes (& file)) (& limits) false)
      "file cap")
    (set! limits.file file.len)
    (set! limits.decoded (- binary.len 1))
    (test.assert-false
      (accepted? (buf.as-bytes (& file)) (& limits) false)
      "decoded cap")
    (set! limits.decoded binary.len)
    (set! limits.line (- (* (/ binary.len 3) 4) 1))
    (test.assert-false
      (accepted? (buf.as-bytes (& file)) (& limits) false)
      "line cap")
    (+= limits.line 1)
    (test.assert-true
      (accepted? (buf.as-bytes (& file)) (& limits) false)
      "inclusive byte caps")))

(define (policy) : unit
  (let
    [rsa (rsa-protected)]
    [limits (key.default-limits)]
    (set! limits.modulus 1)
    (set! limits.component 1)
    (set! limits.salt 4)
    (set! limits.rounds 4)
    (test.assert-true
      (admitted? (& rsa) (& limits) true)
      "unsigned modulus excludes sign octet")
    (set! limits.modulus 0)
    (test.assert-false (admitted? (& rsa) (& limits) true) "modulus cap")
    (set! limits.modulus 1)
    (set! limits.component 0)
    (test.assert-false (admitted? (& rsa) (& limits) true) "component cap")
    (set! limits.component 1)
    (set! limits.salt 3)
    (test.assert-false (admitted? (& rsa) (& limits) true) "salt cap")
    (set! limits.salt 4)
    (set! limits.rounds 3)
    (test.assert-false (admitted? (& rsa) (& limits) true) "rounds cap")))

(define (classification [file : (& buf.ByteBuf)] [limits : (& key.KeyLimits)]) : i64
  (match (key.parse-envelope (buf.as-bytes file) limits)
    [(OkEnvelope env)
      (key.close-envelope env)
      0]
    [(ErrEnvelope err)
      (match err
        [(Malformed) 1]
        [(UnsupportedMode) 2]
        [(UnsupportedKey) 3]
        [(ResourcePolicy) 4]
        [(PassphraseRequired) 5]
        [(WrongPassphraseOrCorruptKey) 6])]))

(define (header-errors) : unit
  (let
    [binary (rsa-protected)]
    [limits (key.default-limits)]
    (set! (array-ref binary.slots 19) (cast 0 : u8))
    (test.assert-i64-eq
      (classification (& (armor (buf.as-bytes (& binary)))) (& limits))
      2
      "unsupported cipher")
    (set! (array-ref binary.slots 19) (cast 97 : u8))
    (set! (array-ref binary.slots 67) (cast 0 : u8))
    (test.assert-i64-eq
      (classification (& (armor (buf.as-bytes (& binary)))) (& limits))
      3
      "unsupported algorithm")
    (set! (array-ref binary.slots 67) (cast 115 : u8))
    (set! limits.rounds 3)
    (test.assert-i64-eq
      (classification (& (armor (buf.as-bytes (& binary)))) (& limits))
      4
      "resource error")
    (set! limits.rounds 4)
    ; Insert an opaque octet after otherwise valid salt and rounds.
    (let
      [out (buf.from-bytes-range (buf.as-bytes (& binary)) 0 55)]
      (set! out (wire.push-byte out 0))
      (set!
        out
        (buf.append-bytes-range
          out
          (buf.as-bytes (& binary))
          55
          (- binary.len 55)))
      (set! (array-ref out.slots 42) (cast 13 : u8))
      (test.assert-i64-eq
        (classification (& (armor (buf.as-bytes (& out)))) (& limits))
        1
        "KDF suffix"))
    (let
      [sizes (array 0 1 15 17 31 63)]
      (for [i (iterator.range 0 (length sizes))]
        (let
          [n (cast (array-ref sizes i) : i64)]
          [out (buf.from-bytes-range (buf.as-bytes (& binary)) 0 (+ 89 n))]
          (set! (array-ref out.slots 88) (cast n : u8))
          (test.assert-i64-eq
            (classification (& (armor (buf.as-bytes (& out)))) (& limits))
            1
            "cipher alignment"))))
    ; Nonzero base64 pad bits would otherwise decode to an identical file.
    (let
      [clear (rsa-plain)]
      [file (armor (buf.as-bytes (& clear)))]
      [at (+ 36 (- (* (/ (+ clear.len 2) 3) 4) 2))]
      [original (array-ref file.slots at)]
      (set!
        (array-ref file.slots at)
        (b64.base64-char (+ 1 (b64.base64-value original))))
      (test.assert-i64-eq
        (classification (& file) (& limits))
        1
        "noncanonical base64"))))

(define (expect-component [owner : (& secret.SecretBytes)] [byte : i64]) : unit
  (test.assert-i64-eq (secret.bytes-length owner) 1 "unsigned magnitude length")
  (match (unsafe
    (secret.bytes-read-pointer owner 0 1))
    [(SecretReadErr _) (test.assert-true false "missing component")]
    [(SecretReadOk ptr)
      (test.assert-i64-eq
        (cast
          (unsafe
            (ptr-read ptr))
          : i64)
        byte
        "private field order")]))

(define (rsa-order) : unit
  (let
    [binary (rsa-plain)]
    [file (armor (buf.as-bytes (& binary)))]
    (match (key.parse-envelope (buf.as-bytes (& file)) (& (key.default-limits)))
      [(ErrEnvelope _) (test.assert-true false "RSA header")]
      [(OkEnvelope env)
        (match (key.open-clear env)
          [(ErrKey _) (test.assert-true false "RSA list")]
          [(OkKey raw)
            (match (& raw)
              [(Ed25519Key _ _) (test.assert-true false "RSA type")]
              [(RsaKey n e d inv p q)
                (test.assert-i64-eq (cast (buf.ref n 0) : i64) 128 "n")
                (test.assert-i64-eq (cast (buf.ref e 0) : i64) 3 "e")
                (expect-component d 15)
                (expect-component inv 9)
                (expect-component p 3)
                (expect-component q 5)])
            (key.close-key raw)])])))

(define (main) : i64
  (rsa-order)
  (header-errors)
  (field-errors)
  (framing)
  (policy)
  (padding (ed-plain) 98 225 8)
  (padding (ed-protected) 118 245 16)
  42)