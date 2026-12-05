;# One-shot unauthenticated AES-256-CTR for OpenSSH private-key envelopes.
;#
;# `decrypt` exists only to decrypt the encrypted private section of an
;# ordinary `openssh-key-v1` file (`aes256-ctr`). It consumes an exact live
;# 32-byte key owner and an exact live 16-byte initial-counter owner, borrows
;# the public ciphertext, takes a caller-enforced public byte limit and a
;# cancellation check, and returns a fresh cleanup-owned `SecretBytes`
;# plaintext of exactly the ciphertext length. Encryption and decryption are
;# the same transform; there is no production encryption, streaming, in-place,
;# nonce-generation or transport API, and no ordinary plaintext container.
;#
;# This is unauthenticated AES-256-CTR: it provides confidentiality only and
;# is malleable. OpenSSH checkints, padding and key consistency are downstream
;# plausibility checks, not ciphertext authentication. The module cannot
;# enforce counter uniqueness across calls; the OpenSSH consumer derives a
;# fresh key and counter per file. The envelope rule (at least 16 bytes and a
;# multiple of 16) belongs to that consumer; this primitive also accepts empty
;# and partial-block input.
;#
;# As in OpenSSH `cipher-aesctr.c` and NIST SP 800-38A, block j encrypts the
;# initial big-endian 128-bit counter plus j modulo 2^128 (block 0 uses the
;# initial value), and a partial final block uses the leading keystream bytes.
;# The increment visits all 16 bytes with arithmetic only. Work depends only on
;# the public ciphertext length and the cancellation result.
;#
;# All public validation (limit, length, key and counter liveness and exact
;# sizes) completes before any secret read, schedule or output allocation; the
;# key and counter are consumed on every path. Cancellation is checked before
;# each block, never inside one; a cancelled or failed call wipes its partial
;# output and returns no plaintext. Schedule, counter and keystream scratch are
;# wiped on every structured exit, followed by one stack scrub. Volatile wipes
;# and scrubs are regression boundaries, not a side-channel certification or
;# erasure of registers, caches, dumps or swap.
;#
;# Usage: `(import stdlib.crypto_aes256_ctr)`
;#
;# ```typelisp
;# (import stdlib.byte_buf)
;# (import stdlib.crypto_aes256_ctr as ctr)
;# (import stdlib.crypto_secret as secret)
;# (define (main) : i64
;#   (let
;#     [ciphertext : byte_buf.ByteBuf (byte_buf.append-string (byte_buf.new) "sixteen bytes!!!")]
;#     (match
;#       (ctr.decrypt
;#         (secret.fixed-zero (secret.Secret32))
;#         (secret.fixed-zero (secret.Secret16))
;#         (byte_buf.as-bytes (& ciphertext))
;#         4096
;#         ctr.never-cancelled)
;#       [(ctr.CtrPlaintextOk plaintext)
;#         (with ([owner plaintext secret.close-bytes])
;#           (if (= (secret.bytes-length (& owner)) 16) 42 1))]
;#       [(ctr.CtrErr _) 1])))
;# ```
(import stdlib.byte_buf as buf)
(import stdlib.crypto_aes_core as aes)
(import stdlib.crypto_operation_poll as poll)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_stack_scrub as scrub)

;: Public failures; no payload contains key, counter, keystream or plaintext.
(defenum CtrError
  (CtrInvalidLimit i64)
  (CtrLength i64 i64)
  (CtrKey secret.SecretError)
  (CtrCounter secret.SecretError)
  (CtrCancelled i64)
  (CtrInterrupted poll.StopReason i64)
  (CtrAes aes.AesError)
  (CtrSecret secret.SecretError))

;: Fresh exact-length secret plaintext, or a public error with no plaintext.
(defenum CtrResult
  (:cleanup close-result)
  (:must-use)
  (CtrPlaintextOk secret.SecretBytes (:owned))
  (CtrErr CtrError))

;: Nominal transfer of both consumed owners into the operation.
(defstruct CtrInputs
  (:cleanup close-inputs)
  (key secret.SecretFixed (:owned))
  (counter secret.SecretFixed (:owned)))

;: Public preflight status.
(defenum CtrStatus
  (:must-use)
  (CtrOk)
  (CtrFail CtrError))

;: Test-only count of AES blocks generated, never key or state values.
(cfg
  test
  (define keystream-blocks : i64
    0))

;: Test-only address of the last output allocation, for wipe tests.
(cfg
  test
  (define last-output : (MutPtr secret.SecretStorage)
    (ptr-null : (MutPtr secret.SecretStorage))))

;: Adapter for already-bounded synchronous callers.
(define (never-cancelled) : bool
  false)

;: Increment a 16-byte big-endian counter modulo 2^128. Every byte is
;: visited and rewritten; no carry value selects a branch or trip count.
(unsafe
  (define (increment-counter! [counter : (MutPtr u8)]) : unit
    (let
      [carry : u32 (cast 1 : u32)]
      [index : i64 15]
      (while (>= index 0)
        (let
          [sum : u32
            (+
              (cast
                (unsafe
                  (ptr-read (ptr-offset counter index)))
                : u32)
              carry)]
          (unsafe
            (ptr-write!
              (ptr-offset counter index)
              (cast (bit-and sum (cast 255 : u32)) : u8)))
          (set! carry (shr sum (cast 8 : u64))))
        (set! index (- index 1))))))

;: Validate every public input before any secret byte is read.
(define (preflight
  [inputs : (& inputs CtrInputs)]
  [length : i64]
  [max-bytes : i64]) : CtrStatus
  (cond
    [(or (< max-bytes 0) (> max-bytes (secret.max-capacity)))
      (CtrFail (CtrInvalidLimit max-bytes))]
    [(> length max-bytes) (CtrFail (CtrLength length max-bytes))]
    [else
      (match (aes.check-fixed (& inputs.key) 32)
        [(SecretErr error) (CtrFail (CtrKey error))]
        [(SecretOk)
          (match (aes.check-fixed (& inputs.counter) 16)
            [(SecretErr error) (CtrFail (CtrCounter error))]
            [(SecretOk) (CtrOk)])])]))

;: Check the caller's poll and preserve the reason and completed work.
(define (checkpoint [control : (& (poll.Poll r))] [completed : i64]) : CtrStatus
  (match (poll.check control)
    [(Continue) (CtrOk)]
    [(Stop (Canceled)) (CtrFail (CtrCancelled completed))]
    [(Stop why) (CtrFail (CtrInterrupted why completed))]))

;: Generate and apply keystream blocks into the preallocated output. The
;: caller has validated every owner; `output` holds `length` writable bytes.
;: Keep the public polling and error translation outside the block body.
(unsafe
  (define (apply-keystream!
    [schedule : (& schedule aes.Aes256Schedule)]
    [counter : (&mut counter secret.SecretFixed)]
    [stream : (&mut stream secret.SecretFixed)]
    [source : (Ptr u8)]
    [output : (MutPtr u8)]
    [length : i64]
    [control : (& (poll.Poll r))]
    [check : (-> (& (poll.Poll r)) i64 CtrStatus)]) : CtrStatus
    (let
      [counter-data : (MutPtr u8)
        (unsafe
          (secret.storage-data counter.handle.storage))]
      [stream-data : (MutPtr u8)
        (unsafe
          (secret.storage-data stream.handle.storage))]
      [offset : i64 0]
      [block : i64 0]
      (while (< offset length)
        (match (check control block)
          [(CtrOk) unit]
          [(CtrFail error) (return (CtrFail error))])
        (match (aes.encrypt-256! schedule counter stream)
          [(AesErr error) (return (CtrFail (CtrAes error)))]
          [(AesOk) unit])
        (cfg test (set! keystream-blocks (+ keystream-blocks 1)) unit)
        (let
          [count : i64
            (if (< (- length offset) 16)
              (- length offset)
              16)]
          [index : i64 0]
          (while (< index count)
            (unsafe
              (ptr-write!
                (ptr-offset output (+ offset index))
                (bit-xor
                  (ptr-read (ptr-offset source (+ offset index)))
                  (ptr-read (ptr-offset stream-data index)))))
            (set! index (+ index 1)))
          (unsafe
            (secret.wipe-words! (ptr-cast stream-data : (MutPtr u64)) 2))
          (unsafe
            (increment-counter! counter-data))
          (set! offset (+ offset count))
          (set! block (+ block 1))))
      (CtrOk))))

;: Expand the key and run the keystream over a validated live output.
(define (transform
  [key : secret.SecretFixed]
  [counter : (&mut counter secret.SecretFixed)]
  [ciphertext : (& ciphertext bytes)]
  [output : (&mut output secret.SecretBytes)]
  [control : (& (poll.Poll r))]) : CtrStatus
  (let
    [length : i64 (buf.bytes-length ciphertext)]
    (match (aes.construct-256 (aes.RawKey key))
      [(Aes256Err error) (CtrFail (CtrAes error))]
      [(Aes256Ok schedule)
        (with
          ([live schedule aes.close-256]
            [stream (secret.fixed-zero (secret.Secret16)) secret.close-fixed])
          (match (unsafe
            (secret.bytes-write-pointer output 0 length))
            [(SecretWriteErr error) (CtrFail (CtrSecret error))]
            [(SecretWriteOk sink)
              (unsafe
                (apply-keystream!
                  (& live)
                  counter
                  (&mut stream)
                  (buf.bytes-data ciphertext)
                  sink
                  length
                  control
                  checkpoint))]))])))

;: Checked operation; consumes both inputs on every path.
(define (decrypt-operation
  [inputs : CtrInputs]
  [ciphertext : (& ciphertext bytes)]
  [max-bytes : i64]
  [control : (& (poll.Poll r))]) : CtrResult
  (let
    [length : i64 (buf.bytes-length ciphertext)]
    (match (preflight (& inputs) length max-bytes)
      [(CtrFail error)
        (close-inputs inputs)
        (CtrErr error)]
      [(CtrOk)
        (match (secret.bytes-new length)
          [(SecretBytesErr error)
            (close-inputs inputs)
            (CtrErr (CtrSecret error))]
          [(SecretBytesOk output)
            (cfg test (set! last-output output.handle.storage) unit)
            (with
              ([counter inputs.counter secret.close-fixed])
              (if (= length 0)
                (begin
                  (secret.close-fixed inputs.key)
                  (CtrPlaintextOk output))
                (match (transform
                  inputs.key
                  (&mut counter)
                  ciphertext
                  (&mut output)
                  control)
                  [(CtrFail error)
                    (secret.close-bytes output)
                    (CtrErr error)]
                  [(CtrOk)
                    (match (unsafe
                      (secret.bytes-set-length! (&mut output) length))
                      [(SecretErr error)
                        (secret.close-bytes output)
                        (CtrErr (CtrSecret error))]
                      [(SecretOk) (CtrPlaintextOk output)])])))])])))

;: A borrowed poll also gates plaintext publication, including empty input.
(define (check-publication
  [result : CtrResult]
  [length : i64]
  [control : (& (poll.Poll r))]) : CtrResult
  (match control
    [(Callback _) result]
    [(Borrowed _ _ _)
      (match result
        [(CtrErr error) (CtrErr error)]
        [(CtrPlaintextOk plain)
          (match (checkpoint control (/ (+ length 15) 16))
            [(CtrOk) (CtrPlaintextOk plain)]
            [(CtrFail error)
              (secret.close-bytes plain)
              (CtrErr error)])])]))

;: Public wrapper: secret scratch is closed before the shared stack scrub.
(define (decrypt-controlled-inputs
  [inputs : CtrInputs]
  [ciphertext : (& ciphertext bytes)]
  [max-bytes : i64]
  [control : (& (poll.Poll r))]) : CtrResult
  (let
    [result : CtrResult
      (check-publication
        (decrypt-operation inputs ciphertext max-bytes control)
        (buf.bytes-length ciphertext)
        control)]
    (scrub.tree!)
    result))

;: Decrypt with a context-free cancellation callback.
(define (decrypt-inputs
  [inputs : CtrInputs]
  [ciphertext : (& ciphertext bytes)]
  [max-bytes : i64]
  [cancelled? : (-> bool)]) : CtrResult
  (decrypt-controlled-inputs
    inputs
    ciphertext
    max-bytes
    (& (poll.Callback cancelled?))))

;: Decrypt using an explicit borrowed poll for cancellation and deadlines.
(defmacro (decrypt-controlled
  [key : Expr]
  [counter : Expr]
  [ciphertext : Expr]
  [max-bytes : Expr]
  [control : Expr]) : CtrResult
  `(decrypt-controlled-inputs
    (CtrInputs ,key ,counter)
    ,ciphertext
    ,max-bytes
    ,control))

;: Consume an exact 32-byte key and 16-byte initial counter and decrypt the
;: borrowed ciphertext of at most `max-bytes` bytes (at most
;: `crypto_secret.max-capacity`), checking `cancelled?` before each block.
(defmacro (decrypt
  [key : Expr]
  [counter : Expr]
  [ciphertext : Expr]
  [max-bytes : Expr]
  [cancelled? : Expr]) : CtrResult
  `(decrypt-inputs (CtrInputs ,key ,counter) ,ciphertext ,max-bytes ,cancelled?))