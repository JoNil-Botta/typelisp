;; curve25519-sha256 exchange fixtures. Every vector below came from an
;; independent Python reference (pyca/cryptography 50.0.2 X25519, Ed25519 and
;; RSA PKCS#1 v1.5 SHA-256 signing; hashlib SHA-256) that encodes the RFC 5656
;; exchange hash and RFC 4253 section 7.2 K1 itself. The ssh-ed25519 K has its
;; high bit set (sign byte) and the rsa-sha2-256 K starts with a zero byte
;; (stripped). The recorded inputs drive the X25519-free leaf; the composed
;; path runs with a fresh OS ephemeral and checks every rejection before H.
(import stdlib.ssh_kex_exchange as kex)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_proposal as proposal)
(import stdlib.ssh_transport_policy as policy)
(import stdlib.ssh_aes128_gcm as gcm)
(import stdlib.ssh_wire_core as wire)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_x25519 as x25519)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.ssh_known_hosts_parse as hosts)
(import stdlib.io)
(import stdlib.test)
(import stdlib.tests.ssh_transport_policy_api as tx)

;: Client identification without CRLF.
(define (v-c) : String
  "5353482d322e302d547970654c6973705f31")

;: Server identification without CRLF.
(define (v-s) : String
  "5353482d322e302d4f70656e5353485f392e39")

;: Client KEXINIT payload including message number 20.
(define (i-c) : String
  "141111111111111111111111111111111100000039637572766532353531392d7368613235362c6578742d696e666f2d632c6b65782d7374726963742d632d763030406f70656e7373682e636f6d000000187373682d656432353531392c7273612d736861322d323536000000166165733132382d67636d406f70656e7373682e636f6d000000166165733132382d67636d406f70656e7373682e636f6d0000000d686d61632d736861322d3235360000000d686d61632d736861322d323536000000046e6f6e65000000046e6f6e6500000000000000000000000000")

;: Server KEXINIT payload including message number 20.
(define (i-s) : String
  "14222222222222222222222222222222220000002e637572766532353531392d7368613235362c6b65782d7374726963742d732d763030406f70656e7373682e636f6d000000187273612d736861322d3235362c7373682d65643235353139000000166165733132382d67636d406f70656e7373682e636f6d000000166165733132382d67636d406f70656e7373682e636f6d0000000d686d61632d736861322d3235360000000d686d61632d736861322d323536000000046e6f6e65000000046e6f6e6500000000000000000000000000")

;: ssh-ed25519: client X25519 scalar before clamping.
(define (ed-client) : String
  "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")

;: ssh-ed25519: Q_C.
(define (ed-qc) : String
  "07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c")

;: ssh-ed25519: raw X25519 output K.
(define (ed-k) : String
  "cf60d2eaf4385604762036db627b3c5014eeeebdc591ccf039eafabd3013c444")

;: ssh-ed25519: exchange hash H, also the initial session ID.
(define (ed-h) : String
  "ce84d5c34711d5dfef2e63865ce2dcf222950fc7bf40789e48fb57ba9a545748")

;: ssh-ed25519: complete KEX_ECDH_REPLY payload.
(define (ed-reply) : String
  "1f000000330000000b7373682d65643235353139000000202695c8fff5c568deb412363687425c29712027d1e694847ecaee951674e50f4400000020ea3573b76f40f5b4f5a529938aa27e47791ce76665274d7163f979766ec6d907000000530000000b7373682d6564323535313900000040d5ccb154e9a1dfa61b6215d2ee82bf7d0c0882c25667e7b3a894977341ef77b03caf4398cc03ed1fcd2059264fadef7bb8e7ff3bac8823a0e7fff76929785701")

;: ssh-ed25519: full 32-byte K1 for letters A through F.
(define (ed-keys [i : i64]) : String
  (cond
    [(= i 0) "7710cb4c588d13a3c2ced93f6404531d8237d87428dbc430eb9b85e57177d021"]
    [(= i 1) "7ff700a0d1b206bc694629ae5e47e508eb96706f51423781e13b22a92ffd30a7"]
    [(= i 2) "f3451efb2de1c756c95fb0ed0802add507a3cd57d1882e32c0ad7e78fbf12deb"]
    [(= i 3) "a161d986845645777e52aec5592bd9af19b2ba50eb8d4854a57e365dfcf97346"]
    [(= i 4) "0606af5b24359226ba6fd394193f22cdc2de52b6e8af792acdd48b5fc0ef602a"]
    [else "8f6492379d581cc91b4e18633bc2fbfcdcf91ff018f8d9de0589a16405144f43"]))

;: rsa-sha2-256: client X25519 scalar before clamping.
(define (rsa-client) : String
  "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")

;: rsa-sha2-256: Q_C.
(define (rsa-qc) : String
  "07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c")

;: rsa-sha2-256: raw X25519 output K.
(define (rsa-k) : String
  "0061b6a818e2216f88d45ff6fa0ca5222ed4943cf2edf3abf3477e2f42594a48")

;: rsa-sha2-256: exchange hash H, also the initial session ID.
(define (rsa-h) : String
  "e1a99571144137f5fd08d4455193ce7c6a706fb95c8b0b830409e1bc579af279")

;: rsa-sha2-256: complete KEX_ECDH_REPLY payload.
(define (rsa-reply) : String
  "1f00000117000000077373682d7273610000000301000100000101008ced4440f14bcd8227f6991d74a6ed5e99428b9df01da8216108f9fa32f264151f3f4ad1efa0a46f3f989caf2c45241f1d89482d319baf82a2055317e04c8ecdb13501bfa77ba2f5865ee3004ace3b11397b22b2df9c95593d49009b36abd1434c850e7714ca5225bd47394b85033c786eaf2e5b9521e8c474b61aa418c078e3d2551fa255f053e8cb2d3bd7df9020be3789a6f0c102f63f37d574dd603c132b20ca3ba76113838862dd00ac622cad36b16003a10e7c5c76ffe903492640c68ebbf5b90e8211cfa6e85e0b82ffbbb971294e228f08de87c9f54070a28b6ef6990b8058a036531876a6de494ad58cc711143aac5f8647739c8a01d6a52019de1b000000201cab685a88bd794e22de58e606aade642df545a9088182bbbf2495a25752c676000001140000000c7273612d736861322d323536000001008834c0ba1d71a599dc55934a2b18f33a266c80db9a42597506c3a942a0bd5f5714d6f6e18ec973806b1386a6d026c9a90d4205fefe76411bd9d21675c10f55375d8798f3fb2eee3f1b642e1e68694f5da583467aee6149c2b745438a4efaa69ac9f47db7efc455e8f2cfbbcf9f75dc8c24b2e1c8aafad976b8223a8fb31ddc68bb5f2643b056a58392994f55ca68b2a647fde16021cf00a2f7c9c5cadcecb6f0b99f666fd7f8aec6db6c55f7dac7c095fe663e8317b71d97bd40900901bffaaaff3784bfd9dc6d42713b9811ebeca6a055dda92a86370bce5e5129ca2953fa443662584aa5ebb9e5fd717c26cdc29a0025af4616e653b4207b04218ae12d0d3c")

;: rsa-sha2-256: full 32-byte K1 for letters A through F.
(define (rsa-keys [i : i64]) : String
  (cond
    [(= i 0) "02e8ca9077f117175db8f10fc2167febe2cbda4ef8aec2955727978a03755b31"]
    [(= i 1) "bde7f048ab2c72a4a0ea61e1a63a3ad3be2e123022d6fb02266df52fd014ff65"]
    [(= i 2) "5e53062412967590765e7b8ade3d26633020d4c6a78d1970a9b5936c5fc1e2bf"]
    [(= i 3) "cf72282e5c24e2d11dd8c76ceb2e003f4337e166154aef20265dc3c02159dc25"]
    [(= i 4) "9155ad4c056dc335cbd9c60bc5edb119ff529aa0ae39d5b6475b0e92ec33a7fb"]
    [else "cb935e2370df67b4791820e572fc2cac0b747715dcf5b69a7bfc7f3a0e2b2444"]))

;: The rsa-sha2-256 exchange as a rekey of the ssh-ed25519 session.
(define (rekey-keys [i : i64]) : String
  (cond
    [(= i 0) "6952797f6432368b16f77be031c9aed7a97ec153e3871adfab9ad67ff10c77ff"]
    [(= i 1) "d5a5d3cb5f9b087dcce7b521975006bacc5510c1f9f346435c1a1cb14d994fe8"]
    [(= i 2) "9a7c383fb03bcc0159edb6cfbce7db0114c3eac99bd99405dc0c9bed800687e2"]
    [(= i 3) "ff4f8cd9766311709420fe40cc0d99718f4061f776652f2fb638283bfc7acae8"]
    [(= i 4) "82dc5eabe3cc8362d086102a1829fc3629a86d05c1df0269647b7b3ac5e5af60"]
    [else "1546d0d695be50955755f404fd5c485449f73dd016321c43c9c2a24b64233e1c"]))

;: The rsa-sha2-256 reply re-signed as ssh-rsa (SHA-1).
(define (rsa-sha1-reply) : String
  "1f00000117000000077373682d7273610000000301000100000101008ced4440f14bcd8227f6991d74a6ed5e99428b9df01da8216108f9fa32f264151f3f4ad1efa0a46f3f989caf2c45241f1d89482d319baf82a2055317e04c8ecdb13501bfa77ba2f5865ee3004ace3b11397b22b2df9c95593d49009b36abd1434c850e7714ca5225bd47394b85033c786eaf2e5b9521e8c474b61aa418c078e3d2551fa255f053e8cb2d3bd7df9020be3789a6f0c102f63f37d574dd603c132b20ca3ba76113838862dd00ac622cad36b16003a10e7c5c76ffe903492640c68ebbf5b90e8211cfa6e85e0b82ffbbb971294e228f08de87c9f54070a28b6ef6990b8058a036531876a6de494ad58cc711143aac5f8647739c8a01d6a52019de1b000000201cab685a88bd794e22de58e606aade642df545a9088182bbbf2495a25752c6760000010f000000077373682d7273610000010059f8f71731a32612335f9aff64cfc9b1443a137eaf1d59b2ecbb22952eae572ed9b21d5d9d492e2bbf3494ee7a553bbce9c2132616e3047fd502480f560b609436220c80cece440c2e8d10e18d166419324a282523c88312a051d817e4c9aa59aa747508777beaf3fc5397ced38af09b8e0e18141ae1ac4bc9c92850c3467df41fbfffe1e22a52f79ce8396b7c01cc815b7de768700196d9381e3424d5df3c2a9178ca34035a44800179089924622814364519c346197b02c7d3e2c02437292d0bb9bb2dc02a5e55b4d48d530caef049e33b83de591cecdd1c4debea26b2782eee902d98e3860974bcc45d12082b1ca288035ff6e0ef92499ec1696fc9c3a840")

(define (hex-nibble [value : char]) : i64
  (cond
    [(and (>= value '0') (<= value '9')) (- (cast value : i64) 48)]
    [(and (>= value 'a') (<= value 'f')) (+ 10 (- (cast value : i64) 97))]
    [else -1]))

(define (hex-bytes [hex : String]) : buf.ByteBuf
  (let
    [length : i64 (string.string-length hex)]
    [out : buf.ByteBuf (buf.with-capacity (/ length 2))]
    [index : i64 0]
    (while (< index length)
      (let
        [high : i64 (hex-nibble (string.string-ref hex index))]
        [low : i64 (hex-nibble (string.string-ref hex (+ index 1)))]
        (test.assert-true (and (>= high 0) (>= low 0)) "fixture hex digits")
        (set! out (buf.push out (cast (+ (* 16 high) low) : u8)))
        (set! index (+ index 2))))
    out))

;; Stable numbering of the public rejection categories.
(define (error-code [e : kex.KexError]) : i64
  (match e
    [(InvalidInput) 1]
    [(UnexpectedMessage) 2]
    [(BadServerPoint) 3]
    [(LowOrderPoint) 4]
    [(ZeroSharedSecret) 5]
    [(MalformedHostKey) 6]
    [(HostKeyMismatch) 7]
    [(MalformedSignature) 8]
    [(Sha1Refused) 9]
    [(SignatureMismatch) 10]
    [(InvalidHostKey) 11]
    [(BadSignature) 12]
    [(HashFailure) 13]
    [(StorageFailure _) 14]))

(define (transcript) : policy.Transcript
  (policy.Transcript
    (hex-bytes (v-c))
    (hex-bytes (v-s))
    (hex-bytes (i-c))
    (hex-bytes (i-s))))

;; A copy of `hex` with one byte replaced.
(define (patched [hex : String] [offset : i64] [value : u8]) : buf.ByteBuf
  (let
    [out (hex-bytes hex)]
    (buf.bytes-set! (buf.as-mut-bytes (&mut out)) offset value)
    out))

(define (curve-context) : codec.Context
  (codec.Context false true false false false))

;; Decode a message-31 payload exactly as the transport would.
(define (decoded [payload : (& bytes)]) : codec.Message
  (let
    [lim (wire.default-limits)]
    (match (codec.decode payload (& (curve-context)) (& lim))
      [(Frame m) m]
      [_ (io.panic "reply decode")])))

(define (secret-k [hex : String] [count : i64]) : secret.SecretBytes
  (let
    [raw (hex-bytes hex)]
    (match (secret.bytes-from-bytes
      (buf.bytes-slice-view (buf.as-bytes (& raw)) 0 count)
      count)
      [(SecretBytesOk owned) owned]
      [(SecretBytesErr _) (io.panic "k owner")])))

(define (fixed [hex : String]) : secret.SecretFixed
  (let
    [raw (hex-bytes hex)]
    (match (secret.fixed-from-bytes (secret.Secret32) (buf.as-bytes (& raw)))
      [(SecretFixedOk owned) owned]
      [(SecretFixedErr _) (io.panic "fixed owner")])))

(define (same-fixed?
  [owner : (& secret.SecretFixed)]
  [hex : String]
  [size : secret.SecretSize]
  [count : i64]) : bool
  (let
    [raw (hex-bytes hex)]
    (match (secret.fixed-from-bytes
      size
      (buf.bytes-slice-view (buf.as-bytes (& raw)) 0 count))
      [(SecretFixedErr _) false]
      [(SecretFixedOk expected)
        (let
          [same
            (match (secret.fixed-equal owner (& expected))
              [(SecretCompareOk same) same]
              [(SecretCompareErr _) false])]
          (secret.close-fixed expected)
          same)])))

(define (same-bytes?
  [owner : (& secret.SecretBytes)]
  [hex : String]
  [count : i64]) : bool
  (let
    [raw (hex-bytes hex)]
    (match (secret.bytes-from-bytes
      (buf.bytes-slice-view (buf.as-bytes (& raw)) 0 count)
      count)
      [(SecretBytesErr _) false]
      [(SecretBytesOk expected)
        (let
          [same
            (match (secret.bytes-equal owner (& expected))
              [(SecretCompareOk same) same]
              [(SecretCompareErr _) false])]
          (secret.close-bytes expected)
          same)])))

(define (identity) : hosts.KnownHostsIdentity
  (hosts.KnownHostsIdentity "requested.example" (hosts.KnownHostsHostName) 2222))

;; Run the leaf over explicit spans into `payload`.
(define (leaf-spans
  [who : hosts.KnownHostsIdentity]
  [host : proposal.HostKey]
  [t : (& policy.Transcript)]
  [q-c : (& bytes)]
  [payload : (& bytes)]
  [key : wire.SshSpan]
  [point : wire.SshSpan]
  [sig : wire.SshSpan]
  [k : secret.SecretBytes]
  [mode : kex.Mode]) : kex.VerifyResult
  (let
    [lim (wire.default-limits)]
    (kex.authenticate
      who
      t
      host
      q-c
      payload
      (& key)
      (& point)
      (& sig)
      k
      mode
      (& lim))))

;; Run the leaf over a decoded reply with the recorded K.
(define (leaf
  [who : hosts.KnownHostsIdentity]
  [host : proposal.HostKey]
  [t : (& policy.Transcript)]
  [q-c : String]
  [payload : (& bytes)]
  [k : String]
  [mode : kex.Mode]) : kex.VerifyResult
  (let
    [q (hex-bytes q-c)]
    (match (decoded payload)
      [(EcdhReply key point sig)
        (leaf-spans
          who
          host
          t
          (buf.as-bytes (& q))
          payload
          key
          point
          sig
          (secret-k k 32)
          mode)]
      [_
        (kex.close-mode mode)
        (io.panic "not a reply")])))

(define (expect-error [result : kex.VerifyResult] [code : i64] [label : String]) : unit
  (match result
    [(VerifyOk v)
      (kex.close-verified v)
      (test.assert-true false label)]
    [(VerifyErr e) (test.assert-i64-eq (error-code e) code label)]))

;; The candidate exposes exactly the negotiated algorithm and the K_S bytes.
(define (check-blob [blob : (& bytes)] [payload : (& bytes)]) : unit
  (match (decoded payload)
    [(EcdhReply key _ _)
      (test.assert-i64-eq
        (buf.bytes-length blob)
        key.count
        "candidate blob length")
      (for [i (iterator.range 0 key.count)]
        (test.assert-true
          (= (buf.bytes-ref blob i) (buf.bytes-ref payload (+ key.start i)))
          "candidate blob bytes"))]
    [_ (io.panic "not a reply")]))

(define (check-candidate
  [c : (& c kex.HostCandidate)]
  [payload : (& bytes)]
  [ed? : bool]) : unit
  (test.assert-bool-eq
    (match (kex.candidate-algorithm c)
      [(Ed25519) true]
      [(RsaSha256) false])
    ed?
    "candidate algorithm")
  (test.assert-string-eq
    (kex.candidate-format c)
    (if ed?
      "ssh-ed25519"
      "ssh-rsa")
    "candidate key format")
  (let
    [origin : (& c hosts.KnownHostsIdentity) (kex.candidate-identity c)]
    (test.assert-string-eq (& origin.host) "requested.example" "caller host")
    (test.assert-i64-eq origin.port 2222 "caller port"))
  (check-blob (kex.candidate-blob c) payload))

(define (check-material
  [m : (& gcm.SshKeyMaterial)]
  [iv : String]
  [key : String]
  [iv-label : String]
  [key-label : String]) : unit
  (test.assert-true (same-bytes? (& m.iv) iv 12) iv-label)
  (test.assert-true (same-fixed? (& m.key) key (secret.Secret16) 16) key-label))

;; A/C protect client-to-server traffic and B/D server-to-client traffic.
(define (check-keys [est : kex.Established] [keys : (-> i64 String)]) : kex.SessionId
  (match est.seal
    [(ClientSeal c2s)
      (check-material (& c2s.material) (keys 0) (keys 2) "IV A" "key C")
      (gcm.close-client-to-server c2s)]
    [(ServerSeal s2c)
      (gcm.close-server-to-client s2c)
      (io.panic "seal role")])
  (match est.open
    [(ClientOpen s2c)
      (check-material (& s2c.material) (keys 1) (keys 3) "IV B" "key D")
      (gcm.close-server-to-client s2c)]
    [(ServerOpen c2s)
      (gcm.close-client-to-server c2s)
      (io.panic "open role")])
  est.session)

(define (check-session [id : (& kex.SessionId)] [hex : String]) : unit
  (let
    [expected (fixed hex)]
    (test.assert-true (kex.session-id-matches? id (& expected)) "session ID")
    (secret.close-fixed expected)))

;; All six RFC 4253 K1 values, including E and F that AES-GCM never uses.
(define (check-k1
  [k : String]
  [h : String]
  [session : String]
  [keys : (-> i64 String)]) : unit
  (let
    [owned (secret-k k 32)]
    [hf (fixed h)]
    [sf (fixed session)]
    (for [i (iterator.range 0 6)]
      (match (kex.derive-k1 (& owned) (& hf) (cast (+ 65 i) : u8) (& sf))
        [(DerivedErr _) (io.panic "K1 derivation")]
        [(DerivedOk got)
          (test.assert-true
            (same-fixed? (& got) (keys i) (secret.Secret32) 32)
            "K1")
          (secret.close-fixed got)]))
    (match (kex.derive-k1 (& owned) (& hf) (cast 71 : u8) (& sf))
      [(DerivedOk got)
        (secret.close-fixed got)
        (io.panic "letter G derived")]
      [(DerivedErr e) (test.assert-i64-eq (error-code e) 1 "letter G")])
    (secret.close-fixed hf)
    (secret.close-fixed sf)
    (secret.close-bytes owned)))

;; Verify, inspect the candidate, trust it and compare every derived value.
(define (exchange
  [host : proposal.HostKey]
  [ed? : bool]
  [q-c : String]
  [reply : String]
  [k : String]
  [mode : kex.Mode]
  [keys : (-> i64 String)]
  [session : String]) : kex.SessionId
  (let
    [t (transcript)]
    [payload (hex-bytes reply)]
    (match (leaf (identity) host (& t) q-c (buf.as-bytes (& payload)) k mode)
      [(VerifyErr e)
        (test.assert-i64-eq (error-code e) 0 "recorded exchange")
        (io.panic "recorded exchange rejected")]
      [(VerifyOk v)
        (check-candidate (kex.candidate (& v)) (buf.as-bytes (& payload)) ed?)
        (match (kex.accept v)
          [(AcceptErr _) (io.panic "accept")]
          [(AcceptOk est)
            (let
              [id (check-keys est keys)]
              (check-session (& id) session)
              id)])])))

(define (fixtures) : unit
  (let
    [first
      (exchange
        (proposal.Ed25519)
        true
        (ed-qc)
        (ed-reply)
        (ed-k)
        (kex.Initial)
        ed-keys
        (ed-h))]
    (check-k1 (ed-k) (ed-h) (ed-h) ed-keys)
    (kex.close-session-id
      (exchange
        (proposal.RsaSha256)
        false
        (rsa-qc)
        (rsa-reply)
        (rsa-k)
        (kex.Initial)
        rsa-keys
        (rsa-h)))
    (check-k1 (rsa-k) (rsa-h) (rsa-h) rsa-keys)
    ;; A rekey with different transcript bytes changes H and every key but
    ;; transfers the original session ID unchanged.
    (kex.close-session-id
      (exchange
        (proposal.RsaSha256)
        false
        (rsa-qc)
        (rsa-reply)
        (rsa-k)
        (kex.Rekey first)
        rekey-keys
        (ed-h)))
    (check-k1 (rsa-k) (rsa-h) (ed-h) rekey-keys)))

;; Rejecting the verified candidate is closing it: nothing is derived.
(define (trust-rejection) : unit
  (let
    [t (transcript)]
    [payload (hex-bytes (ed-reply))]
    (match (leaf
      (identity)
      (proposal.Ed25519)
      (& t)
      (ed-qc)
      (buf.as-bytes (& payload))
      (ed-k)
      (kex.Initial))
      [(VerifyErr _) (io.panic "recorded exchange rejected")]
      [(VerifyOk v) (kex.close-verified v)])))

(define (mutate-reply
  [host : proposal.HostKey]
  [reply : buf.ByteBuf]
  [q-c : String]
  [k : String]
  [code : i64]
  [label : String]) : unit
  (let
    [t (transcript)]
    (expect-error
      (leaf (identity) host (& t) q-c (buf.as-bytes (& reply)) k (kex.Initial))
      code
      label)))

;; Mutate one transcript field and keep the recorded reply.
(define (mutate-transcript [t : policy.Transcript] [label : String]) : unit
  (let
    [payload (hex-bytes (ed-reply))]
    (expect-error
      (leaf
        (identity)
        (proposal.Ed25519)
        (& t)
        (ed-qc)
        (buf.as-bytes (& payload))
        (ed-k)
        (kex.Initial))
      12
      label)))

(define (span-mutation
  [key-delta : i64]
  [point-delta : i64]
  [sig-delta : i64]
  [k : secret.SecretBytes]
  [q-c : String]
  [code : i64]
  [label : String]) : unit
  (let
    [t (transcript)]
    [payload (hex-bytes (ed-reply))]
    [q (hex-bytes q-c)]
    (expect-error
      (leaf-spans
        (identity)
        (proposal.Ed25519)
        (& t)
        (buf.as-bytes (& q))
        (buf.as-bytes (& payload))
        (wire.SshSpan 5 (+ 51 key-delta))
        (wire.SshSpan 60 (+ 32 point-delta))
        (wire.SshSpan 96 (+ 83 sig-delta))
        k
        (kex.Initial))
      code
      label)))

;; A peer offering only an unadmitted host algorithm never reaches exchange.
(define (unsupported-host-algorithms) : unit
  (let
    [names
      (array
        "ssh-rsa"
        "rsa-sha2-512"
        "ssh-ed25519-cert-v01@openssh.com"
        "rsa-sha2-256-cert-v01@openssh.com"
        "sk-ssh-ed25519@openssh.com"
        "ecdsa-sha2-nistp256"
        "ssh-dss"
        "unknown-host-key")]
    (for [name (& names)]
      (let
        [peer
          (tx.offer "curve25519-sha256,kex-strict-s" (string.copy name) 0 -1 "")]
        [transport (tx.client)]
        (test.assert-true
          (tx.is-rejected?
            (tx.recv (&mut transport) (buf.as-bytes (& peer)) 0 false))
          "unsupported host algorithm refused")))))

(define (mutations) : unit
  (let
    [ed-last (- (/ (string.string-length (ed-reply)) 2) 1)]
    [rsa-last (- (/ (string.string-length (rsa-reply)) 2) 1)]
    (mutate-reply
      (proposal.Ed25519)
      (patched (ed-reply) ed-last (cast 0 : u8))
      (ed-qc)
      (ed-k)
      12
      "flipped Ed25519 signature byte")
    (mutate-reply
      (proposal.RsaSha256)
      (patched (rsa-reply) rsa-last (cast 0 : u8))
      (rsa-qc)
      (rsa-k)
      12
      "flipped RSA signature byte")
    (mutate-reply
      (proposal.RsaSha256)
      (hex-bytes (ed-reply))
      (ed-qc)
      (ed-k)
      7
      "Ed25519 key for negotiated rsa-sha2-256")
    (mutate-reply
      (proposal.Ed25519)
      (hex-bytes (rsa-reply))
      (rsa-qc)
      (rsa-k)
      7
      "RSA key for negotiated ssh-ed25519")
    (mutate-reply
      (proposal.RsaSha256)
      (hex-bytes (rsa-sha1-reply))
      (rsa-qc)
      (rsa-k)
      9
      "ssh-rsa SHA-1 signature")
    (mutate-reply
      (proposal.Ed25519)
      (patched (ed-reply) 110 (cast 56 : u8))
      (ed-qc)
      (ed-k)
      10
      "signature algorithm name")
    (let
      [reply (hex-bytes (ed-reply))]
      (for [i (iterator.range 24 56)]
        (buf.bytes-set! (buf.as-mut-bytes (&mut reply)) i (cast 255 : u8)))
      (mutate-reply
        (proposal.Ed25519)
        reply
        (ed-qc)
        (ed-k)
        11
        "noncanonical Ed25519 key"))
    (span-mutation -1 0 0 (secret-k (ed-k) 32) (ed-qc) 6 "truncated host key")
    (span-mutation 0 -1 0 (secret-k (ed-k) 32) (ed-qc) 3 "truncated Q_S")
    (span-mutation 0 0 -1 (secret-k (ed-k) 32) (ed-qc) 8 "truncated signature")
    (span-mutation
      0
      0
      0
      (secret-k
        "0000000000000000000000000000000000000000000000000000000000000000"
        32)
      (ed-qc)
      5
      "all-zero shared secret")
    (span-mutation 0 0 0 (secret-k (ed-k) 31) (ed-qc) 1 "31-byte shared secret")
    (span-mutation
      0
      0
      0
      (secret-k (ed-k) 32)
      (string.substring (ed-qc) 0 62)
      1
      "31-byte Q_C")
    (let
      [q (patched (ed-qc) 0 (cast 0 : u8))]
      [t (transcript)]
      [payload (hex-bytes (ed-reply))]
      (expect-error
        (match (decoded (buf.as-bytes (& payload)))
          [(EcdhReply key point sig)
            (leaf-spans
              (identity)
              (proposal.Ed25519)
              (& t)
              (buf.as-bytes (& q))
              (buf.as-bytes (& payload))
              key
              point
              sig
              (secret-k (ed-k) 32)
              (kex.Initial))]
          [_ (io.panic "not a reply")])
        12
        "altered Q_C"))
    (let
      [t (transcript)]
      (buf.bytes-set! (buf.as-mut-bytes (&mut t.server-kex)) 5 (cast 0 : u8))
      (mutate-transcript t "altered I_S byte"))
    (let
      [t (transcript)]
      (buf.bytes-set! (buf.as-mut-bytes (&mut t.client-kex)) 0 (cast 0 : u8))
      (mutate-transcript t "KEXINIT message number"))
    (let
      [t (transcript)]
      (set!
        t.client-id
        (buf.push (buf.push t.client-id (cast 13 : u8)) (cast 10 : u8)))
      (mutate-transcript t "identification with CRLF"))
    (let
      [t (transcript)]
      (set!
        t.server-id
        (buf.from-bytes-range (buf.as-bytes (& t.server-id)) 0 18))
      (mutate-transcript t "shortened V_S"))))

;; A fresh OS ephemeral cannot reproduce the recorded K, so the recorded
;; reply must fail verification; malformed and low-order points fail earlier.
(define (composed
  [host : proposal.HostKey]
  [reply : buf.ByteBuf]
  [message : codec.Message]
  [code : i64]
  [label : String]) : unit
  (match (x25519.generate)
    [(KeyErr _) (io.panic "OS ephemeral")]
    [(KeyOk key)
      (let
        [share (x25519.public-key (& key))]
        [t (transcript)]
        [lim (wire.default-limits)]
        (match (kex.start (& (identity)) host (& t) key (kex.Initial) (& lim))
          [(StartErr _) (io.panic "start")]
          [(Started init pending)
            (let
              [v (buf.as-bytes (& init))]
              (test.assert-i64-eq (buf.bytes-length v) 37 "INIT length")
              (test.assert-i64-eq
                (cast (buf.bytes-ref v 0) : i64)
                30
                "INIT number")
              (test.assert-i64-eq (wire.read-be v 1 4) 32 "INIT Q_C length")
              (for [i (iterator.range 0 32)]
                (test.assert-true
                  (= (buf.bytes-ref v (+ 5 i)) (array-ref share i))
                  "INIT Q_C bytes")))
            (expect-error
              (kex.finish pending (& message) (buf.as-bytes (& reply)) (& lim))
              code
              label)]))]))

(define (composed-reply
  [host : proposal.HostKey]
  [reply : buf.ByteBuf]
  [code : i64]
  [label : String]) : unit
  (let
    [message (decoded (buf.as-bytes (& reply)))]
    (composed host reply message code label)))

(define (composed-path) : unit
  (composed-reply
    (proposal.Ed25519)
    (hex-bytes (ed-reply))
    12
    "fresh ephemeral, recorded reply")
  (let
    [zero (hex-bytes (ed-reply))]
    (for [i (iterator.range 60 92)]
      (buf.bytes-set! (buf.as-mut-bytes (&mut zero)) i (cast 0 : u8)))
    (composed-reply (proposal.Ed25519) zero 4 "low-order Q_S u=0"))
  (let
    [one (hex-bytes (ed-reply))]
    (for [i (iterator.range 60 92)]
      (buf.bytes-set! (buf.as-mut-bytes (&mut one)) i (cast 0 : u8)))
    (buf.bytes-set! (buf.as-mut-bytes (&mut one)) 60 (cast 1 : u8))
    (composed-reply (proposal.Ed25519) one 4 "low-order Q_S u=1"))
  (composed-reply
    (proposal.RsaSha256)
    (hex-bytes (ed-reply))
    7
    "wrong host-key algorithm")
  (composed
    (proposal.Ed25519)
    (hex-bytes (ed-reply))
    (codec.EcdhReply
      (wire.SshSpan 5 51)
      (wire.SshSpan 60 31)
      (wire.SshSpan 96 83))
    3
    "truncated Q_S")
  (composed
    (proposal.Ed25519)
    (hex-bytes (ed-reply))
    (codec.NewKeys)
    2
    "unexpected message"))

;; A lent session owner is copied for a rekey and released unchanged; a
;; wrong-size owner is refused. Each owner is closed exactly once.
(define (session-carry) : unit
  (let
    [lent (fixed (ed-h))]
    (match (kex.carry-session-id (& lent))
      [(SessionErr e) (test.assert-i64-eq (error-code e) 0 "carry session ID")]
      [(SessionOk id)
        (check-session (& id) (ed-h))
        (let
          [owner (kex.release-session-id id)]
          (test.assert-true
            (same-fixed? (& owner) (ed-h) (secret.Secret32) 32)
            "released owner")
          (secret.close-fixed owner))])
    (secret.close-fixed lent))
  (let
    [short (secret.fixed-zero (secret.Secret16))]
    (match (kex.carry-session-id (& short))
      [(SessionErr e)
        (test.assert-i64-eq (error-code e) 1 "wrong-size session owner")]
      [(SessionOk id)
        (kex.close-session-id id)
        (test.assert-true false "wrong-size session owner")])
    (secret.close-fixed short)))

(define (main) : i64
  (fixtures)
  (session-carry)
  (trust-rejection)
  (unsupported-host-algorithms)
  (mutations)
  (composed-path)
  42)