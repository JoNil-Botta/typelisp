(import stdlib.atomic)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_bcrypt_pbkdf as kdf)
(import stdlib.crypto_operation_poll as poll)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_sha512 as sha512)
(import stdlib.format)
(import stdlib.io)
(import stdlib.string)
(import stdlib.test)

;; Vectors: RustCrypto bcrypt-pbkdf (OpenBSD regress) and its isolated bhash
;; cases, Zig's 100-byte `openssh kdf`, and boundary lengths generated once
;; from OpenBSD bcrypt_pbkdf.c 1.17 built against OpenSSL SHA-512 (lengths
;; up to 33 also agree with pyca/bcrypt). The OpenSSH fixture is the key of an
;; `ssh-keygen -t ed25519 -Z aes256-ctr -a 16` file (OpenSSH_10.6p1), confirmed
;; by decrypting its private section to matching check words.
;: Cancellation polls observed since the last reset.
(define polls : i64
  0)

;: Poll at which `cancel-at` first reports cancellation.
(define cancel-poll : i64
  0)

;: Count polls and never cancel.
(define (never) : bool
  (set! polls (+ polls 1))
  false)

;: Count polls and cancel from poll `cancel-poll` on.
(define (cancel-at) : bool
  (set! polls (+ polls 1))
  (>= polls cancel-poll))

;: A public error as text, so tests compare reasons and payloads exactly.
(define (reason [error : kdf.BcryptPbkdfError]) : String
  (match error
    [(BcryptPbkdfInvalidPolicy) "policy"]
    [(BcryptPbkdfEmptyPassphrase) "empty passphrase"]
    [(BcryptPbkdfPassphraseLimit a b) (format.format "passphrase {} {}" a b)]
    [(BcryptPbkdfEmptySalt) "empty salt"]
    [(BcryptPbkdfSaltLimit a b) (format.format "salt {} {}" a b)]
    [(BcryptPbkdfInvalidRounds a) (format.format "rounds {}" a)]
    [(BcryptPbkdfRoundsLimit a b) (format.format "rounds {} {}" a b)]
    [(BcryptPbkdfInvalidOutput a) (format.format "output {}" a)]
    [(BcryptPbkdfOutputLimit a b) (format.format "output {} {}" a b)]
    [(BcryptPbkdfWorkLimit a b) (format.format "work {} {}" a b)]
    [(BcryptPbkdfCancelled a) (format.format "cancelled {}" a)]
    [(BcryptPbkdfInterrupted _ a) (format.format "interrupted {}" a)]
    [(BcryptPbkdfHashError _) "hash"]
    [(BcryptPbkdfSecretError (SecretClosed)) "closed"]
    [(BcryptPbkdfSecretError _) "secret"]))

;: Whether a secret operation completed.
(define (secret-ok? [status : secret.SecretStatus]) : bool
  (match status
    [(SecretOk) true]
    [(SecretErr _) false]))

;: A generous explicit test policy.
(define (policy) : kdf.BcryptPbkdfPolicy
  (kdf.BcryptPbkdfPolicy 1024 1024 64 1024 4096))

;: Decode public lowercase fixture hex.
(define (hex [text : (& text str)]) : buf.ByteBuf
  (let
    [input (buf.str-as-bytes text)]
    [out (buf.new)]
    [i : i64 0]
    (while (< i (buf.bytes-length input))
      (let
        [a : i64 (cast (buf.bytes-get input i (cast 0 : u8)) : i64)]
        [b : i64 (cast (buf.bytes-get input (+ i 1) (cast 0 : u8)) : i64)]
        (set!
          a
          (if (<= a 57)
            (- a 48)
            (- a 87)))
        (set!
          b
          (if (<= b 57)
            (- b 48)
            (- b 87)))
        (set! out (buf.push out (cast (+ (* a 16) b) : u8))))
      (set! i (+ i 2)))
    out))

;: A live passphrase owner from public fixture bytes.
(define (passphrase [source : (& source bytes)]) : secret.SecretBytes
  (match (secret.bytes-from-bytes source 2048)
    [(SecretBytesOk value) value]
    [(SecretBytesErr _) (io.panic "passphrase construction")]))

;: Require a derived key.
(define (require-key [result : kdf.BcryptPbkdfResult]) : kdf.BcryptPbkdfKey
  (match result
    [(BcryptPbkdfOk key) key]
    [(BcryptPbkdfErr _) (io.panic "bcrypt_pbkdf must succeed")]))

;: Require exactly `expected-hex` at `pointer`.
(define (assert-bytes
  [pointer : (Ptr u8)]
  [expected-hex : (& str)]
  [label : String]) : unit
  (let
    [expected (hex expected-hex)]
    [i : i64 0]
    [difference : i64 0]
    (while (< i (buf.bytes-length (buf.as-bytes (& expected))))
      (set!
        difference
        (bit-or
          difference
          (bit-xor
            (cast
              (unsafe
                (ptr-read (ptr-offset pointer i)))
              : i64)
            (cast
              (buf.bytes-get (buf.as-bytes (& expected)) i (cast 0 : u8))
              : i64))))
      (set! i (+ i 1)))
    (test.assert-i64-eq difference 0 label)))

;: Require a live key of exactly the expected bytes.
(define (assert-key
  [key : (& kdf.BcryptPbkdfKey)]
  [expected-hex : (& str)]
  [label : String]) : unit
  (let
    [length : i64 (/ (buf.bytes-length (buf.str-as-bytes expected-hex)) 2)]
    (test.assert-i64-eq (kdf.key-length key) length "key length")
    (match (unsafe
      (kdf.key-read-pointer key 0 length))
      [(SecretReadOk pointer) (assert-bytes pointer expected-hex label)]
      [(SecretReadErr _) (io.panic "key read")])))

;: Derive and check one vector.
(define (check-vector
  [pass-hex : (& str)]
  [salt-hex : (& str)]
  [rounds : i64]
  [expected-hex : (& str)]) : unit
  (let
    [pass-bytes (hex pass-hex)]
    [salt (hex salt-hex)]
    [limits (policy)]
    (with
      ([owner (passphrase (buf.as-bytes (& pass-bytes))) secret.close-bytes]
        [key
          (require-key
            (kdf.derive
              (& owner)
              (buf.as-bytes (& salt))
              rounds
              (/ (buf.bytes-length (buf.str-as-bytes expected-hex)) 2)
              (& limits)
              never))
          kdf.close-key])
      (assert-key (& key) expected-hex "vector"))))

;: Require an error before any cancellation poll, so before any hashing.
(define (check-rejected
  [pass-hex : (& str)]
  [salt-hex : (& str)]
  [rounds : i64]
  [length : i64]
  [limits : kdf.BcryptPbkdfPolicy]
  [expected : kdf.BcryptPbkdfError]) : unit
  (let
    [pass-bytes (hex pass-hex)]
    [salt (hex salt-hex)]
    (set! polls 0)
    (with
      ([owner (passphrase (buf.as-bytes (& pass-bytes))) secret.close-bytes])
      (match (kdf.derive
        (& owner)
        (buf.as-bytes (& salt))
        rounds
        length
        (& limits)
        never)
        [(BcryptPbkdfOk key)
          (kdf.close-key key)
          (test.assert-true false "malformed request rejected")]
        [(BcryptPbkdfErr error)
          (test.assert-true
            (string.eq (reason error) (reason expected))
            "exact public reason")
          (test.assert-i64-eq polls 0 "rejected before any work")]))))

;: Require every byte of a closed workspace to be zero and its storage closed.
(cfg
  test
  (define (assert-workspace-wiped [label : String]) : unit
    (let
      [handle : secret.SecretHandle kdf.last-workspace]
      [data : (MutPtr u8)
        (unsafe
          (secret.storage-data handle.storage))]
      [i : i64 0]
      [bits : i64 0]
      (test.assert-true
        (not
          (unsafe
            (secret.storage-live? handle.storage handle.generation)))
        "workspace closed")
      (while (< i (kdf.workspace-bytes))
        (set!
          bits
          (bit-or
            bits
            (cast
              (unsafe
                (ptr-read (ptr-offset data i)))
              : i64)))
        (set! i (+ i 1)))
      (test.assert-i64-eq bits 0 label))))

(test
  bcrypt-pbkdf-initial-state-is-pi
  (test.assert-true
    (= (array-ref kdf.initial-state 0) (cast 0x243f6a88 : u32))
    "P[0]")
  (test.assert-true
    (= (array-ref kdf.initial-state 17) (cast 0x8979fb1b : u32))
    "P[17]")
  (test.assert-true
    (= (array-ref kdf.initial-state 18) (cast 0xd1310ba6 : u32))
    "S0[0]")
  (test.assert-true
    (= (array-ref kdf.initial-state 1041) (cast 0x3ac372e6 : u32))
    "S3[255]"))

;: Run the isolated bcrypt hash over explicit 64-byte digests.
(define (check-bhash
  [pass-hex : (& str)]
  [salt-hex : (& str)]
  [expected-hex : (& str)]) : unit
  (match (secret.bytes-new (kdf.workspace-bytes))
    [(SecretBytesErr _) (io.panic "workspace")]
    [(SecretBytesOk workspace)
      (with
        ([scratch workspace secret.close-bytes])
        (match (unsafe
          (secret.bytes-write-pointer (&mut scratch) 0 (kdf.workspace-bytes)))
          [(SecretWriteErr _) (io.panic "workspace write")]
          [(SecretWriteOk bytes)
            (let
              [pass (hex pass-hex)]
              [salt (hex salt-hex)]
              [state : (MutPtr u32)
                (unsafe
                  (ptr-cast bytes : (MutPtr u32)))]
              [i : i64 0]
              (while (< i 64)
                (unsafe
                  (ptr-write!
                    (ptr-offset bytes (+ (kdf.pass-digest) i))
                    (buf.bytes-get (buf.as-bytes (& pass)) i (cast 0 : u8)))
                  (ptr-write!
                    (ptr-offset bytes (+ (kdf.salt-digest) i))
                    (buf.bytes-get (buf.as-bytes (& salt)) i (cast 0 : u8))))
                (set! i (+ i 1)))
              (unsafe
                (kdf.load-words! state (kdf.pass-digest) (kdf.pass-words))
                (kdf.load-words! state (kdf.salt-digest) (kdf.salt-words))
                (kdf.bcrypt-hash! state))
              (assert-bytes
                (unsafe
                  (ptr-cast (ptr-offset bytes (kdf.block-bytes)) : (Ptr u8)))
                expected-hex
                "isolated bcrypt hash"))]))]))

(test
  bcrypt-pbkdf-isolated-hash
  (let
    [zero : String
      "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"]
    [count : String
      "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f"]
    (check-bhash
      (& zero)
      (& zero)
      "460286e972fa833f8b1283ad8fa919fa29bde20e23329e774d8422bac0a7926c")
    (check-bhash
      (& count)
      (& zero)
      "b0b229dbc6badef0e1da2527474a8b28888f8b061476fe80c32256e1142dd00d")
    (check-bhash
      (& zero)
      (& count)
      "b62b4e367d3157f5c31e4d2cbafb2931494d9d3bdd171d55cf799fa4416042e2")
    (check-bhash
      (& count)
      (& count)
      "c6a95fe6413115fb57e99f757498e85da3c6e1df0c3c93aa975c548a344326f8")))

(test
  bcrypt-pbkdf-openbsd-vectors
  (check-vector
    "70617373776f7264"
    "73616c74"
    4
    "5bbf0cc293587f1c3635555c27796598d47e579071bf427e9d8fbe842aba34d9")
  (check-vector "70617373776f7264" "00" 4 "c12b566235eee04c212598970a579a67")
  (check-vector "00" "73616c74" 4 "6051be18c2f4f82cbf0efee5471b4bb9")
  (check-vector
    "70617373776f726400"
    "73616c7400"
    4
    "7410e44cf4fa07bfaac8a928b1727fac001375e7bf7384370f48efd121743050")
  (check-vector
    "7061737300776f72"
    "7361006c"
    4
    "c2bffd9db38f6569efef4372f4de83c0")
  (check-vector
    "7061737300776f7264"
    "7361006c74"
    4
    "4ba4ac3925c0e8d7f0cdb6bb1684a56f")
  (check-vector
    "70617373776f7264"
    "73616c74"
    8
    "e1367ec5151a33faac4cc1c144cd23fa15d5548493ecc99b9b5d9c0d3b27bec76227ea66088b849b20ab7aa478010246e74bba51723fefa9f9474d6508845e8d")
  (check-vector
    "70617373776f7264"
    "73616c74"
    42
    "833cf0dcf56db65608e8f0dc0ce882bd"))

(test
  bcrypt-pbkdf-long-passphrase
  (let
    [lorem : String
      "Lorem ipsum dolor sit amet, consectetur adipisicing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat. Duis aute irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla pariatur. Excepteur sint occaecat cupidatat non proident, sunt in culpa qui officia deserunt mollit anim id est laborum."]
    [salt (hex "73616c697300")]
    [limits (policy)]
    (with
      ([owner (passphrase (buf.str-as-bytes (& lorem))) secret.close-bytes]
        [key
          (require-key
            (kdf.derive (& owner) (buf.as-bytes (& salt)) 8 16 (& limits) never))
          kdf.close-key])
      (assert-key (& key) "10978b07253df57f71a162eb0e8ad30a" "long passphrase"))))

(test
  bcrypt-pbkdf-interleaved-output
  (check-vector
    "70617373776f7264"
    "73616c74"
    5
    "41cf443a37fc728dff41d8af055ceb44dc5c76a1280df1be3898458829d633cd25dd653b694985240e3b5ed46f6b6dedd5ebf6773b4c2d828e51b2e7a19e8a6c12a21a32dafb174202e814cad82e0cfaf7f6fc179b4a4dc3787139587e5109f94812d0a0")
  (check-vector "70617373776f7264" "73616c74" 1 "7a")
  (check-vector
    "7061737300ff776f7264"
    "0173616c7400"
    2
    "9deeeec3d095463b10473f32f62e3953f9f4c68d798a173d5067de1f6e2fe8")
  (check-vector
    "70617373776f7264"
    "73616c74"
    2
    "75cff0448bdd6816969dc35ac6c952afda94307658c98ebe22975dfbaa6adebd")
  (check-vector
    "70617373776f7264"
    "73616c74"
    2
    "7578cf09f03644188b58dd336812168396e59d5dc35b5af7c6c3c90f520caf33da"))

;: SHA-512 of a whole live key, as public hex.
(define (key-digest [key : (& kdf.BcryptPbkdfKey)]) : String
  (let
    [length : i64 (kdf.key-length key)]
    [hasher (sha512.new)]
    (match (unsafe
      (kdf.key-read-pointer key 0 length))
      [(SecretReadErr _) (io.panic "key read")]
      [(SecretReadOk pointer)
        (match (unsafe
          (sha512.update-from-pointer! (&mut hasher) pointer length))
          [(Sha512UpdateErr _) (io.panic "digest update")]
          [(Sha512UpdateOk) unit])])
    (match (sha512.finalize! (&mut hasher))
      [(Sha512FinalizeErr _) (io.panic "digest final")]
      [(Sha512FinalizeOk digest) (sha512.to-hex (& digest))])))

(test
  bcrypt-pbkdf-maximum-output
  (let
    [pass (hex "70617373776f7264")]
    [salt (hex "73616c74")]
    [limits (policy)]
    (with
      ([owner (passphrase (buf.as-bytes (& pass))) secret.close-bytes]
        [long
          (require-key
            (kdf.derive
              (& owner)
              (buf.as-bytes (& salt))
              1
              1024
              (& limits)
              never))
          kdf.close-key]
        [short
          (require-key
            (kdf.derive
              (& owner)
              (buf.as-bytes (& salt))
              1
              1023
              (& limits)
              never))
          kdf.close-key])
      (test.assert-true
        (string.eq
          (key-digest (& long))
          "f66d77077d76e1b64103826eb257c0a5ba94645be320c8f2b10a1c9adbceae1243f5204868161cf7ee7f168b72675612f2bd1173360e9bfc36866e4a4cf97dd1")
        "1024-byte output")
      (test.assert-true
        (string.eq
          (key-digest (& short))
          "f2d3921f1a4b5b10d70470ddb724ee6625fdbde708f9451b86e708767cb4f2bb19b8e50ce2630b1ec83aa745906ddc913feca77a46e78eb959fa69ee3bd4f028")
        "1023-byte output")
      (match (unsafe
        (kdf.key-read-pointer (& long) 0 32))
        [(SecretReadOk pointer)
          (assert-bytes
            pointer
            "7aec9b2bb1f02e7008e54e8542e5f26ebd49cc2380dd664c8bbcfd087cf6031e"
            "1024-byte prefix")]
        [(SecretReadErr _) (io.panic "key read")]))))

(test
  bcrypt-pbkdf-openssh-aes256-ctr
  (let
    [pass : String "typelisp bcrypt fixture"]
    [salt (hex "7d96d522de69af6d36926c6b928f118d")]
    [limits (kdf.BcryptPbkdfPolicy 1024 64 64 48 128)]
    (with
      ([owner (passphrase (buf.str-as-bytes (& pass))) secret.close-bytes]
        [key
          (require-key
            (kdf.derive
              (& owner)
              (buf.as-bytes (& salt))
              16
              48
              (& limits)
              never))
          kdf.close-key]
        [cipher-key
          (match (secret.bytes-new 32)
            [(SecretBytesOk value) value]
            [(SecretBytesErr _) (io.panic "key owner")])
          secret.close-bytes]
        [iv
          (match (secret.bytes-new 16)
            [(SecretBytesOk value) value]
            [(SecretBytesErr _) (io.panic "iv owner")])
          secret.close-bytes])
      (assert-key
        (& key)
        "16cdf19e1fa6dd7c889762547c624cba368a663c9aa3ee3e5b45ead024be3572b55cfa77ebaca61a03c5e38c582d2bd2"
        "OpenSSH aes256-ctr key and IV")
      (test.assert-true
        (secret-ok? (kdf.key-copy-range! (& key) 0 (&mut cipher-key) 0 32))
        "copy key")
      (test.assert-true
        (secret-ok? (kdf.key-copy-range! (& key) 32 (&mut iv) 0 16))
        "copy IV")
      (test.assert-true
        (not (secret-ok? (kdf.key-copy-range! (& key) 40 (&mut iv) 0 16)))
        "copy past the key")
      (match (unsafe
        (secret.bytes-read-pointer (& iv) 0 16))
        [(SecretReadOk pointer)
          (assert-bytes pointer "b55cfa77ebaca61a03c5e38c582d2bd2" "IV")]
        [(SecretReadErr _) (io.panic "iv read")]))))

(test
  bcrypt-pbkdf-rejects-before-work
  (let
    [ok (policy)]
    [pass : String "70617373776f7264"]
    [salt : String "73616c74"]
    (check-rejected
      (& pass)
      (& salt)
      4
      32
      (kdf.BcryptPbkdfPolicy -1 1024 64 1024 4096)
      (kdf.BcryptPbkdfInvalidPolicy))
    (check-rejected
      (& pass)
      (& salt)
      4
      32
      (kdf.BcryptPbkdfPolicy 1024 1024 64 1025 4096)
      (kdf.BcryptPbkdfInvalidPolicy))
    (check-rejected
      (& pass)
      (& salt)
      4
      32
      (kdf.BcryptPbkdfPolicy 1024 1048577 64 1024 4096)
      (kdf.BcryptPbkdfInvalidPolicy))
    (check-rejected
      (& pass)
      (& salt)
      4
      32
      (kdf.BcryptPbkdfPolicy 1024 1024 4294967296 1024 4096)
      (kdf.BcryptPbkdfInvalidPolicy))
    (check-rejected "" (& salt) 4 32 ok (kdf.BcryptPbkdfEmptyPassphrase))
    (check-rejected
      (& pass)
      (& salt)
      4
      32
      (kdf.BcryptPbkdfPolicy 7 1024 64 1024 4096)
      (kdf.BcryptPbkdfPassphraseLimit 8 7))
    (check-rejected (& pass) "" 4 32 ok (kdf.BcryptPbkdfEmptySalt))
    (check-rejected
      (& pass)
      (& salt)
      4
      32
      (kdf.BcryptPbkdfPolicy 1024 3 64 1024 4096)
      (kdf.BcryptPbkdfSaltLimit 4 3))
    (check-rejected (& pass) (& salt) 0 32 ok (kdf.BcryptPbkdfInvalidRounds 0))
    (check-rejected
      (& pass)
      (& salt)
      -1
      32
      ok
      (kdf.BcryptPbkdfInvalidRounds -1))
    (check-rejected
      (& pass)
      (& salt)
      4294967296
      32
      ok
      (kdf.BcryptPbkdfInvalidRounds 4294967296))
    (check-rejected
      (& pass)
      (& salt)
      65
      32
      ok
      (kdf.BcryptPbkdfRoundsLimit 65 64))
    (check-rejected (& pass) (& salt) 4 0 ok (kdf.BcryptPbkdfInvalidOutput 0))
    (check-rejected
      (& pass)
      (& salt)
      4
      1025
      ok
      (kdf.BcryptPbkdfInvalidOutput 1025))
    (check-rejected
      (& pass)
      (& salt)
      4
      49
      (kdf.BcryptPbkdfPolicy 1024 1024 64 48 4096)
      (kdf.BcryptPbkdfOutputLimit 49 48))
    (check-rejected
      (& pass)
      (& salt)
      16
      48
      (kdf.BcryptPbkdfPolicy 1024 1024 64 1024 31)
      (kdf.BcryptPbkdfWorkLimit 32 31))
    ;; A hostile file field at the u32 maximum meets the work budget at once.
    (check-rejected
      (& pass)
      (& salt)
      4294967295
      1024
      (kdf.BcryptPbkdfPolicy 1024 1024 4294967295 1024 4096)
      (kdf.BcryptPbkdfWorkLimit 137438953440 4096))))

(test
  bcrypt-pbkdf-closed-passphrase
  (let
    [pass (hex "70617373776f7264")]
    [salt (hex "73616c74")]
    [limits (policy)]
    [owner (passphrase (buf.as-bytes (& pass)))]
    [stale : secret.SecretBytes
      (unsafe
        (secret.SecretBytes owner.handle))]
    (secret.close-bytes owner)
    (set! polls 0)
    (match (kdf.derive (& stale) (buf.as-bytes (& salt)) 4 32 (& limits) never)
      [(BcryptPbkdfOk key)
        (kdf.close-key key)
        (test.assert-true false "closed passphrase rejected")]
      [(BcryptPbkdfErr error)
        (test.assert-true
          (string.eq (reason error) "closed")
          "closed passphrase")
        (test.assert-i64-eq polls 0 "no work")])
    (secret.close-bytes stale)))

;: Cancel at poll `at`; require the reported unit count and wiped state.
(cfg
  test
  (define (check-cancel [at : i64] [units : i64]) : unit
    (let
      [pass (hex "70617373776f7264")]
      [salt (hex "73616c74")]
      [limits (policy)]
      (set! polls 0)
      (set! cancel-poll at)
      (with
        ([owner (passphrase (buf.as-bytes (& pass))) secret.close-bytes])
        (match (kdf.derive
          (& owner)
          (buf.as-bytes (& salt))
          2
          48
          (& limits)
          cancel-at)
          [(BcryptPbkdfOk key)
            (kdf.close-key key)
            (test.assert-true false "cancelled derivation")]
          [(BcryptPbkdfErr error)
            (test.assert-true
              (string.eq
                (reason error)
                (reason (kdf.BcryptPbkdfCancelled units)))
              "completed units at cancellation")
            (test.assert-i64-eq polls at "no poll after cancellation")
            (assert-workspace-wiped "cancelled workspace wiped")])))))

(test
  bcrypt-pbkdf-cancellation
  ;; 2 rounds x 2 blocks: one poll before hashing, then before and after each
  ;; of the 4 units, then one before publication: 10 polls in all.
  (check-cancel 1 0)
  (check-cancel 2 0)
  (check-cancel 3 1)
  (check-cancel 4 1)
  (check-cancel 9 4)
  (check-cancel 10 4)
  (set! polls 0)
  (check-vector "70617373776f7264" "73616c74" 1 "7a")
  (test.assert-i64-eq polls 4 "one block, one unit"))

;: After one complete unit, use the same deadline check as an unlock call.
(define (expire-after-unit
  [state : (& atomic.AtomicI64Buffer)]
  [deadline : i64]) : poll.Status
  (let
    [count (atomic.atomic-i64-fetch-add! state 1 1)]
    (poll.check-deadline
      state
      (if (>= count 2)
        -1
        deadline))))

(test
  bcrypt-pbkdf-borrowed-deadline
  (let
    [pass (hex "70617373776f7264")]
    [salt (hex "73616c74")]
    [limits (policy)]
    [first (atomic.i64-buffer 2)]
    [second (atomic.i64-buffer 2)]
    [expiring (poll.Borrowed (& first) 9223372036854775807 expire-after-unit)]
    [live (poll.until (& second) 9223372036854775807)]
    (with
      ([owner (passphrase (buf.as-bytes (& pass))) secret.close-bytes])
      (match (kdf.derive-controlled
        (& owner)
        (buf.as-bytes (& salt))
        2
        48
        (& limits)
        (& expiring))
        [(BcryptPbkdfErr (BcryptPbkdfInterrupted (Deadline) 1)) unit]
        [(BcryptPbkdfErr _) (io.panic "lost in-progress deadline")]
        [(BcryptPbkdfOk key)
          (kdf.close-key key)
          (io.panic "published a key after deadline")])
      (assert-workspace-wiped "expired workspace wiped")
      (kdf.close-key
        (require-key
          (kdf.derive-controlled
            (& owner)
            (buf.as-bytes (& salt))
            2
            48
            (& limits)
            (& live)))))))

(test
  bcrypt-pbkdf-wipes
  (let
    [pass (hex "70617373776f7264")]
    [salt (hex "73616c74")]
    [limits (policy)]
    (with
      ([owner (passphrase (buf.as-bytes (& pass))) secret.close-bytes])
      (let
        [key
          (require-key
            (kdf.derive (& owner) (buf.as-bytes (& salt)) 4 32 (& limits) never))]
        [data : (Ptr u8)
          (match (unsafe
            (kdf.key-read-pointer (& key) 0 32))
            [(SecretReadOk pointer) pointer]
            [(SecretReadErr _) (io.panic "key read")])]
        [i : i64 0]
        [bits : i64 0]
        (assert-workspace-wiped "successful workspace wiped")
        (kdf.close-key key)
        (while (< i 32)
          (set!
            bits
            (bit-or
              bits
              (cast
                (unsafe
                  (ptr-read (ptr-offset data i)))
                : i64)))
          (set! i (+ i 1)))
        (test.assert-i64-eq bits 0 "closed key bytes wiped")))))