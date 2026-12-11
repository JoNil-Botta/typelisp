;# Client curve25519-sha256 key exchange (RFC 8731, RFC 5656 section 4,
;# RFC 4253 sections 7.2 and 8) as pure steps without I/O. `start` consumes
;# one X25519 ephemeral and returns the KEX_ECDH_INIT payload with a move-only
;# pending exchange. `finish` consumes it with the decoded KEX_ECDH_REPLY,
;# admits the shared secret K and calls `authenticate`. That leaf hashes the
;# exact transcript into H and verifies the host signature before it exposes
;# the host-key candidate. Only `accept`, the caller's trust decision, derives
;# the two AES-128-GCM direction bundles; closing the verified owner rejects
;# the host. K, H and the session ID stay in cleanup-owned secret storage.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_rsa_core as rsa)
(import stdlib.crypto_rsa_verify as rsav)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_sha256 as sha)
(import stdlib.crypto_x25519 as x25519)
(import stdlib.iterator)
(import stdlib.ssh_aes128_gcm as gcm)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_key_blob as blob)
(import stdlib.ssh_message_fields as f)
(import stdlib.ssh_known_hosts_parse as hosts)
(import stdlib.ssh_proposal as proposal)
(import stdlib.ssh_transport_policy as policy)
(import stdlib.ssh_wire_core as wire)
(import stdlib.string)

;: Public rejection categories in check order. None carries a secret or peer byte.
(defenum KexError
  (InvalidInput)
  (UnexpectedMessage)
  (BadServerPoint)
  (LowOrderPoint)
  (ZeroSharedSecret)
  (MalformedHostKey)
  (HostKeyMismatch)
  (MalformedSignature)
  (Sha1Refused)
  (SignatureMismatch)
  (InvalidHostKey)
  (BadSignature)
  (HashFailure)
  (StorageFailure secret.SecretError))

;: The first exchange hash of a connection. A rekey transfers it unchanged.
(defstruct SessionId
  (:cleanup close-session-id)
  (value secret.SecretFixed (:owned) (:opaque)))

;: Fixed-work comparison with an expected 32-byte owner.
(define (session-id-matches?
  [id : (& SessionId)]
  [expected : (& secret.SecretFixed)]) : bool
  (match (secret.fixed-equal (& id.value) expected)
    [(SecretCompareOk same) same]
    [(SecretCompareErr _) false]))

;: The first exchange creates the session ID; a rekey carries the original.
(defenum Mode
  (:cleanup close-mode)
  (Initial)
  (Rekey SessionId (:owned)))

;: A host key whose signature over this exchange verified. Only this module
;: constructs it, after every key, blob and signature check passed.
(defstruct HostCandidate
  (identity hosts.KnownHostsIdentity (:opaque))
  (algorithm proposal.HostKey (:opaque))
  (blob buf.ByteBuf (:opaque)))

;: Borrow the caller's requested endpoint, carried independently of the peer.
(define (candidate-identity [c : (& c HostCandidate)]) : (&
    c
    hosts.KnownHostsIdentity)
  (& c.identity))

;: Canonical public-key format checked against the exact blob before verification.
(define (candidate-format [c : (& HostCandidate)]) : String
  (match c.algorithm
    [(Ed25519) "ssh-ed25519"]
    [(RsaSha256) "ssh-rsa"]))

;: The negotiated signature algorithm the host proved.
(define (candidate-algorithm [c : (& HostCandidate)]) : proposal.HostKey
  (match c.algorithm
    [(Ed25519) (proposal.Ed25519)]
    [(RsaSha256) (proposal.RsaSha256)]))

;: The exact canonical K_S blob, which is also the SHA256 fingerprint input.
(define (candidate-blob [c : (& c HostCandidate)]) : (& c bytes)
  (buf.as-bytes (& c.blob)))

;: A verified exchange awaiting the trust decision. `accept` trusts the host;
;: closing the owner rejects it and wipes K, H and the session ID.
(defstruct Verified
  (:cleanup close-verified)
  (k secret.SecretBytes (:owned) (:opaque))
  (h secret.SecretFixed (:owned) (:opaque))
  (session SessionId (:owned) (:opaque))
  (host HostCandidate (:opaque)))

;: Borrow the post-verification host-key candidate for the trust decision.
(define (candidate [v : (& v Verified)]) : (& v HostCandidate)
  (& v.host))

;: Client send and receive material for `ssh_aes128_gcm` and the session ID.
(defstruct Established
  (:cleanup close-established)
  (seal gcm.SshSealMaterial (:owned))
  (open gcm.SshOpenMaterial (:owned))
  (session SessionId (:owned)))

;: A verified exchange, or the first failed check. Failure consumed every owner.
(defenum VerifyResult
  (:cleanup close-verify-result)
  (:must-use)
  (VerifyOk Verified (:owned))
  (VerifyErr KexError))

;: Derived direction material, or a storage or hashing failure.
(defenum AcceptResult
  (:cleanup close-accept-result)
  (:must-use)
  (AcceptOk Established (:owned))
  (AcceptErr KexError))

;: One fresh 32- or 16-byte secret owner.
(defenum Derived
  (:cleanup close-derived)
  (:must-use)
  (DerivedOk secret.SecretFixed (:owned))
  (DerivedErr KexError))

;: One direction's IV and key.
(defenum MaterialResult
  (:cleanup close-material-result)
  (:must-use)
  (MaterialOk gcm.SshKeyMaterial (:owned))
  (MaterialErr KexError))

;: The session ID for a verified exchange.
(defenum SessionResult
  (:cleanup close-session-result)
  (:must-use)
  (SessionOk SessionId (:owned))
  (SessionErr KexError))

;: Outcome of a check that produces no owner.
(defenum Check
  (:must-use)
  (Passed)
  (Failed KexError))

;: Structurally admitted host key and the signature bytes span in the reply.
(defenum Admission
  (:must-use)
  (Admitted buf.ByteBuf wire.SshSpan)
  (Refused KexError))

;: Whether one SHA-256 update was accepted.
(define (updated? [result : sha.Sha256UpdateResult]) : bool
  (match result
    [(Sha256UpdateOk) true]
    [(Sha256UpdateErr _) false]))

;: Absorb one public SSH string: a uint32 length and the exact bytes.
(define (absorb-string! [state : (&mut sha.Sha256State)] [data : (& bytes)]) : bool
  (let
    [n : i64 (buf.bytes-length data)]
    [prefix : (Array u8 4) (make-array u8 4)]
    (when (> n 4294967295) (return false))
    (for [i (iterator.range 0 4)]
      (set!
        (array-ref prefix i)
        (cast (bit-and (shr n (* 8 (- 3 i))) 255) : u8)))
    (and
      (updated? (sha.update! state (__tl_bytes-view prefix 0 4)))
      (updated? (sha.update! state data)))))

;: Absorb one live 32-byte owner without copying it.
(define (absorb-fixed!
  [state : (&mut sha.Sha256State)]
  [value : (& secret.SecretFixed)]) : bool
  (match (unsafe
    (secret.fixed-read-pointer value 0 32))
    [(SecretReadErr _) false]
    [(SecretReadOk data)
      (updated?
        (unsafe
          (sha.update-from-pointer! state data 32)))]))

;: Absorb the exact 32 X25519 output bytes as one unsigned network-order SSH
;: mpint (RFC 8731 section 3): strip leading zero bytes and insert a zero sign
;: byte before a set high bit. As in every SSH implementation, the encoded
;: length depends on K. An all-zero K has no admitted encoding.
(define (absorb-mpint!
  [state : (&mut sha.Sha256State)]
  [k : (& secret.SecretBytes)]) : bool
  (match (unsafe
    (secret.bytes-read-pointer k 0 32))
    [(SecretReadErr _) false]
    [(SecretReadOk data)
      (let
        [z : i64 0]
        (while (and
          (< z 32)
          (=
            (unsafe
              (ptr-read (ptr-offset data z)))
            (cast 0 : u8)))
          (set! z (+ z 1)))
        (when (= z 32) (return false))
        (let
          [sign : i64
            (if (>=
              (unsafe
                (ptr-read (ptr-offset data z)))
              (cast 128 : u8))
              1
              0)]
          [prefix : (Array u8 5) (make-array u8 5)]
          (set! (array-ref prefix 3) (cast (+ (- 32 z) sign) : u8))
          (and
            (updated? (sha.update! state (__tl_bytes-view prefix 0 (+ 4 sign))))
            (updated?
              (unsafe
                (sha.update-from-pointer! state (ptr-offset data z) (- 32 z)))))))]))

;: Finalize into a fresh 32-byte owner. The state is wiped on every outcome.
(define (finalize-secret! [state : (&mut sha.Sha256State)]) : Derived
  (let
    [out (secret.fixed-zero (secret.Secret32))]
    (match (unsafe
      (secret.fixed-write-pointer (&mut out) 0 32))
      [(SecretWriteErr e)
        (sha.wipe-state! state)
        (secret.close-fixed out)
        (DerivedErr (StorageFailure e))]
      [(SecretWriteOk to)
        (match (unsafe
          (sha.consume-finalize-into! state to 32))
          [(Sha256FinalizeIntoOk) (DerivedOk out)]
          [(Sha256FinalizeIntoErr _)
            (secret.close-fixed out)
            (DerivedErr (HashFailure))])])))

;: Copy the first `count` bytes of a live 32-byte owner into a fresh owner of `size`.
(define (fixed-prefix
  [source : (& secret.SecretFixed)]
  [size : secret.SecretSize]
  [count : i64]) : Derived
  (let
    [out (secret.fixed-zero size)]
    (match (unsafe
      (secret.fixed-read-pointer source 0 count))
      [(SecretReadErr e)
        (secret.close-fixed out)
        (DerivedErr (StorageFailure e))]
      [(SecretReadOk from)
        (match (unsafe
          (secret.fixed-write-pointer (&mut out) 0 count))
          [(SecretWriteErr e)
            (secret.close-fixed out)
            (DerivedErr (StorageFailure e))]
          [(SecretWriteOk to)
            (unsafe
              (secret.copy-secret-range! from to count))
            (DerivedOk out)])])))

;: RFC 4253 section 7.2 K1 = SHA-256(mpint(K) || H || letter || session_id)
;: for one letter A through F. Every requested key and IV is a prefix of K1,
;: so no extension block exists.
(define (derive-k1
  [k : (& secret.SecretBytes)]
  [h : (& secret.SecretFixed)]
  [letter : u8]
  [session : (& secret.SecretFixed)]) : Derived
  (when
    (or
      (< letter (cast 65 : u8))
      (> letter (cast 70 : u8))
      (!= (secret.bytes-length k) 32))
    (return (DerivedErr (InvalidInput))))
  (let
    [state (sha.new)]
    [tag : (Array u8 1) (array letter)]
    (if (and
      (absorb-mpint! (&mut state) k)
      (absorb-fixed! (&mut state) h)
      (updated? (sha.update! (&mut state) (__tl_bytes-view tag 0 1)))
      (absorb-fixed! (&mut state) session))
      (finalize-secret! (&mut state))
      (begin
        (sha.wipe-state! (&mut state))
        (DerivedErr (HashFailure))))))

;: H = SHA-256(string V_C, V_S, I_C, I_S, K_S, Q_C, Q_S || mpint K) over the
;: exact identification lines without CRLF and KEXINIT payloads with byte 20.
(define (exchange-hash
  [t : (& policy.Transcript)]
  [q-c : (& bytes)]
  [payload : (& bytes)]
  [key-span : (& wire.SshSpan)]
  [point-span : (& wire.SshSpan)]
  [k : (& secret.SecretBytes)]) : Derived
  (let
    [state (sha.new)]
    (if (and
      (absorb-string! (&mut state) (buf.as-bytes (& t.client-id)))
      (absorb-string! (&mut state) (buf.as-bytes (& t.server-id)))
      (absorb-string! (&mut state) (buf.as-bytes (& t.client-kex)))
      (absorb-string! (&mut state) (buf.as-bytes (& t.server-kex)))
      (absorb-string! (&mut state) (wire.span-bytes payload key-span))
      (absorb-string! (&mut state) q-c)
      (absorb-string! (&mut state) (wire.span-bytes payload point-span))
      (absorb-mpint! (&mut state) k))
      (finalize-secret! (&mut state))
      (begin
        (sha.wipe-state! (&mut state))
        (DerivedErr (HashFailure))))))

;: Fixed-work all-zero test of the live 32-byte shared secret.
(define (zero-secret? [k : (& secret.SecretBytes)]) : bool
  (match (unsafe
    (secret.bytes-read-pointer k 0 32))
    [(SecretReadErr _) true]
    [(SecretReadOk data)
      (let
        [zeros (make-array u8 32)]
        (=
          (unsafe
            (secret.difference-bits
              data
              (ptr-cast (ptr-addr-of zeros) : (Ptr u8))
              32))
          (cast 0 : u64)))]))

;: Check the blobs against the negotiated algorithm before any cryptography.
;: rsa-sha2-256 keeps the ssh-rsa key format; an ssh-rsa (SHA-1) signature is refused.
(define (check-host
  [host : proposal.HostKey]
  [payload : (& bytes)]
  [key-span : (& wire.SshSpan)]
  [sig-span : (& wire.SshSpan)]
  [lim : (& wire.SshWireLimits)]) : Admission
  (match (blob.key-blob payload key-span lim)
    [(InvalidKey _) (Refused (MalformedHostKey))]
    [(Key key)
      (match (blob.signature-blob payload sig-span lim)
        [(InvalidSignature _) (Refused (MalformedSignature))]
        [(Signature sig)
          (let
            [ed? : bool
              (match host
                [(Ed25519) true]
                [(RsaSha256) false])]
            (cond
              [(not
                  (match key.key
                    [(Ed25519 _) ed?]
                    [(Rsa _ _) (not ed?)]
                    [(OtherFormat _) false]))
                (Refused (HostKeyMismatch))]
              [(wire.span-equals? payload (& sig.algorithm) "ssh-rsa")
                (Refused (Sha1Refused))]
              [(not
                  (wire.span-equals?
                    payload
                    (& sig.algorithm)
                    (if ed?
                      "ssh-ed25519"
                      "rsa-sha2-256")))
                (Refused (SignatureMismatch))]
              [else
                (Admitted
                  (buf.from-bytes (wire.span-bytes payload key-span))
                  sig.signature)]))])]))

;: Public reply admission: exact lengths, nonzero K and the host blobs.
(define (admit
  [host : proposal.HostKey]
  [q-c : (& bytes)]
  [payload : (& bytes)]
  [key-span : (& wire.SshSpan)]
  [point-span : (& wire.SshSpan)]
  [sig-span : (& wire.SshSpan)]
  [k : (& secret.SecretBytes)]
  [lim : (& wire.SshWireLimits)]) : Admission
  (cond
    [(or
        (not (wire.limits-valid? lim))
        (!= (buf.bytes-length q-c) 32)
        (!= (secret.bytes-length k) 32))
      (Refused (InvalidInput))]
    [(or (not (f.valid-span? payload point-span)) (!= point-span.count 32))
      (Refused (BadServerPoint))]
    [(zero-secret? k) (Refused (ZeroSharedSecret))]
    [else (check-host host payload key-span sig-span lim)]))

;: Validate one admitted key and verify its signature over the exact H bytes.
(define (verify-key
  [key : blob.PublicKey]
  [v : (& bytes)]
  [h : (& bytes)]
  [sig : (& bytes)]) : Check
  (match key
    [(Ed25519 q)
      (match (ed.public-key-parse (wire.span-bytes v (& q)))
        [(Ed25519KeyErr _) (Failed (InvalidHostKey))]
        [(Ed25519KeyOk pk)
          (match (ed.verify pk h sig)
            [(Ed25519Valid) (Passed)]
            [_ (Failed (BadSignature))])])]
    [(Rsa e n)
      (match (rsa.parse-public-key
        (wire.span-bytes v (& n.magnitude))
        (wire.span-bytes v (& e.magnitude)))
        [(ErrRsaPublicKey _) (Failed (InvalidHostKey))]
        [(OkRsaPublicKey pk)
          (match (rsav.verify-pkcs1 (& (rsav.RsaSha256)) (& pk) h sig)
            [(RsaVerifyOk) (Passed)]
            [_ (Failed (BadSignature))])])]
    [(OtherFormat _) (Failed (HostKeyMismatch))]))

;: Re-read the admitted blob copy and verify its signature over H.
(define (verify-host
  [key-bytes : (& buf.ByteBuf)]
  [payload : (& bytes)]
  [sig-span : (& wire.SshSpan)]
  [h : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : Check
  (match (blob.key-blob
    (buf.as-bytes key-bytes)
    (& (wire.SshSpan 0 (buf.len key-bytes)))
    lim)
    [(InvalidKey _) (Failed (MalformedHostKey))]
    [(Key key)
      (verify-key
        key.key
        (buf.as-bytes key-bytes)
        h
        (wire.span-bytes payload sig-span))]))

;: Verify over a stack copy of H that is wiped exactly once afterwards.
(define (check-signature
  [key-bytes : (& buf.ByteBuf)]
  [payload : (& bytes)]
  [sig-span : (& wire.SshSpan)]
  [h : (& secret.SecretFixed)]
  [lim : (& wire.SshWireLimits)]) : Check
  (let
    [scratch : (Array u8 32) (make-array u8 32)]
    [result : Check
      (match (unsafe
        (secret.fixed-read-pointer h 0 32))
        [(SecretReadErr e) (Failed (StorageFailure e))]
        [(SecretReadOk data)
          (unsafe
            (secret.copy-secret-range!
              data
              (ptr-cast (ptr-addr-of scratch) : (MutPtr u8))
              32))
          (verify-host
            key-bytes
            payload
            sig-span
            (__tl_bytes-view scratch 0 32)
            lim)])]
    (unsafe
      (secret.wipe-words! (ptr-cast (ptr-addr-of scratch) : (MutPtr u64)) 4))
    result))

;: Keep the original session ID on rekey; otherwise copy this exchange's H.
(define (session-for [mode : Mode] [h : (& secret.SecretFixed)]) : SessionResult
  (match mode
    [(Rekey id) (SessionOk id)]
    [(Initial)
      (match (fixed-prefix h (secret.Secret32) 32)
        [(DerivedErr e) (SessionErr e)]
        [(DerivedOk value) (SessionOk (SessionId value))])]))

;: Copy a transport's lent 32-byte session owner into a fresh secret owner
;: for `(Rekey id)`. The source is only read; a wrong size is refused.
(define (carry-session-id [first : (& secret.SecretFixed)]) : SessionResult
  (if (!= (secret.fixed-length first) 32)
    (SessionErr (InvalidInput))
    (match (fixed-prefix first (secret.Secret32) 32)
      [(DerivedErr e) (SessionErr e)]
      [(DerivedOk value) (SessionOk (SessionId value))])))

;: Move the session ID's secret owner out, for the transport's KexKeys.
(define (release-session-id [id : SessionId]) : secret.SecretFixed
  id.value)

;: The X25519-free leaf. It consumes the 32-byte shared secret and the mode,
;: hashes the transcript, Q_C and the reply fields (spans into the message-31
;: payload) and verifies the host signature for the negotiated algorithm.
;: Every failure wipes K, H and a carried session ID.
(define (authenticate
  [identity : hosts.KnownHostsIdentity]
  [t : (& policy.Transcript)]
  [host : proposal.HostKey]
  [q-c : (& bytes)]
  [payload : (& bytes)]
  [key-span : (& wire.SshSpan)]
  [point-span : (& wire.SshSpan)]
  [sig-span : (& wire.SshSpan)]
  [k : secret.SecretBytes]
  [mode : Mode]
  [lim : (& wire.SshWireLimits)]) : VerifyResult
  (unless
    (hosts.identity-valid? (& identity) (& (hosts.default-limits)))
    (secret.close-bytes k)
    (close-mode mode)
    (return (VerifyErr (InvalidInput))))
  (match (admit host q-c payload key-span point-span sig-span (& k) lim)
    [(Refused e)
      (secret.close-bytes k)
      (close-mode mode)
      (VerifyErr e)]
    [(Admitted key-bytes signature)
      (match (exchange-hash t q-c payload key-span point-span (& k))
        [(DerivedErr e)
          (secret.close-bytes k)
          (close-mode mode)
          (VerifyErr e)]
        [(DerivedOk h)
          (match (check-signature (& key-bytes) payload (& signature) (& h) lim)
            [(Failed e)
              (secret.close-bytes k)
              (secret.close-fixed h)
              (close-mode mode)
              (VerifyErr e)]
            [(Passed)
              (match (session-for mode (& h))
                [(SessionErr e)
                  (secret.close-bytes k)
                  (secret.close-fixed h)
                  (VerifyErr e)]
                [(SessionOk session)
                  (VerifyOk
                    (Verified
                      k
                      h
                      session
                      (HostCandidate identity host key-bytes)))])])])]))

;: One direction: IV = first 12 bytes of K1(iv-letter), key = first 16 of K1(key-letter).
(define (direction-material
  [k : (& secret.SecretBytes)]
  [h : (& secret.SecretFixed)]
  [session : (& secret.SecretFixed)]
  [iv-letter : u8]
  [key-letter : u8]) : MaterialResult
  (match (derive-k1 k h iv-letter session)
    [(DerivedErr e) (MaterialErr e)]
    [(DerivedOk iv-block)
      (match (secret.bytes-new 12)
        [(SecretBytesErr e)
          (secret.close-fixed iv-block)
          (MaterialErr (StorageFailure e))]
        [(SecretBytesOk iv)
          (let
            [copied
              (secret.fixed-copy-range!
                (& iv-block)
                (secret.Secret32)
                0
                (&mut iv)
                0
                12)]
            (secret.close-fixed iv-block)
            (match copied
              [(SecretErr e)
                (secret.close-bytes iv)
                (MaterialErr (StorageFailure e))]
              [(SecretOk)
                (match (derive-k1 k h key-letter session)
                  [(DerivedErr e)
                    (secret.close-bytes iv)
                    (MaterialErr e)]
                  [(DerivedOk key-block)
                    (let
                      [key (fixed-prefix (& key-block) (secret.Secret16) 16)]
                      (secret.close-fixed key-block)
                      (match key
                        [(DerivedErr e)
                          (secret.close-bytes iv)
                          (MaterialErr e)]
                        [(DerivedOk aes)
                          (MaterialOk (gcm.SshKeyMaterial aes iv))]))])]))])]))

;: Trust the verified host and derive A (client-to-server IV), B
;: (server-to-client IV), C and D (the matching AES-128 keys). AES-GCM has no
;: integrity key, so E and F are never derived. K and H are wiped on every outcome.
(define (accept [v : Verified]) : AcceptResult
  (let
    [client
      (direction-material
        (& v.k)
        (& v.h)
        (& v.session.value)
        (cast 65 : u8)
        (cast 67 : u8))]
    [server
      (direction-material
        (& v.k)
        (& v.h)
        (& v.session.value)
        (cast 66 : u8)
        (cast 68 : u8))]
    (secret.close-bytes v.k)
    (secret.close-fixed v.h)
    (match client
      [(MaterialErr e)
        (close-material-result server)
        (close-session-id v.session)
        (AcceptErr e)]
      [(MaterialOk c2s)
        (match server
          [(MaterialErr e)
            (gcm.close-material c2s)
            (close-session-id v.session)
            (AcceptErr e)]
          [(MaterialOk s2c)
            (AcceptOk
              (Established
                (gcm.ClientSeal (gcm.ClientToServer c2s))
                (gcm.ClientOpen (gcm.ServerToClient s2c))
                v.session))])])))

;: A started exchange. It owns the one-use ephemeral and binds Q_C, the
;: negotiated host algorithm, a copy of the transcript and the mode.
(defstruct Pending
  (:cleanup close-pending)
  (ephemeral x25519.Ephemeral (:owned) (:opaque))
  (identity hosts.KnownHostsIdentity (:opaque))
  (q-c (Array u8 32) (:opaque))
  (host proposal.HostKey (:opaque))
  (transcript policy.Transcript (:opaque))
  (mode Mode (:owned) (:opaque)))

;: The KEX_ECDH_INIT payload and its pending exchange, or no state.
(defenum StartResult
  (:cleanup close-start-result)
  (:must-use)
  (Started buf.ByteBuf Pending (:owned))
  (StartErr KexError))

;: Bind a fresh ephemeral to the transcript after server KEXINIT and encode
;: KEX_ECDH_INIT. Pass `(policy.host-key suite)` as the negotiated algorithm.
(define (start
  [identity : (& hosts.KnownHostsIdentity)]
  [host : proposal.HostKey]
  [t : (& policy.Transcript)]
  [key : x25519.Ephemeral]
  [mode : Mode]
  [lim : (& wire.SshWireLimits)]) : StartResult
  (unless
    (hosts.identity-valid? identity (& (hosts.default-limits)))
    (x25519.close-ephemeral key)
    (close-mode mode)
    (return (StartErr (InvalidInput))))
  (let
    [q-c (x25519.public-key (& key))]
    (match (codec.encode
      (& (codec.EcdhInit (wire.SshSpan 0 32)))
      (__tl_bytes-view q-c 0 32)
      (& (codec.Context false true false false false))
      lim)
      [(EncodeError _)
        (x25519.close-ephemeral key)
        (close-mode mode)
        (StartErr (InvalidInput))]
      [(Payload init)
        (Started
          init
          (Pending
            key
            (hosts.KnownHostsIdentity
              (string.copy (& identity.host))
              (match identity.kind
                [(KnownHostsHostName) (hosts.KnownHostsHostName)]
                [(KnownHostsHostIpv6) (hosts.KnownHostsHostIpv6)])
              identity.port)
            q-c
            host
            (policy.Transcript
              (buf.from-bytes (buf.as-bytes (& t.client-id)))
              (buf.from-bytes (buf.as-bytes (& t.server-id)))
              (buf.from-bytes (buf.as-bytes (& t.client-kex)))
              (buf.from-bytes (buf.as-bytes (& t.server-kex))))
            mode))])))

;: Consume the pending exchange with exactly one decoded reply whose spans
;: index `payload`. The ephemeral is consumed by the agreement on every
;: outcome; a low-order Q_S yields an all-zero K and is rejected there.
(define (finish
  [p : Pending]
  [reply : (& codec.Message)]
  [payload : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : VerifyResult
  (match reply
    [(EcdhReply key-span point-span sig-span)
      (if (or
        (not (f.valid-span? payload (& point-span)))
        (!= point-span.count 32))
        (begin
          (close-pending p)
          (VerifyErr (BadServerPoint)))
        (match (x25519.agree
          p.ephemeral
          (wire.span-bytes payload (& point-span)))
          [(AgreementErr error)
            (close-mode p.mode)
            (VerifyErr
              (match error
                [(PeerRejected) (LowOrderPoint)]
                [(StorageFailure e) (StorageFailure e)]
                [_ (BadServerPoint)]))]
          [(Agreed shared)
            (match (secret.bytes-new 32)
              [(SecretBytesErr e)
                (x25519.close-shared shared)
                (close-mode p.mode)
                (VerifyErr (StorageFailure e))]
              [(SecretBytesOk k)
                (match (x25519.write-secret! shared (&mut k) 0)
                  [(SecretErr e)
                    (secret.close-bytes k)
                    (close-mode p.mode)
                    (VerifyErr (StorageFailure e))]
                  [(SecretOk)
                    (authenticate
                      p.identity
                      (& p.transcript)
                      p.host
                      (__tl_bytes-view p.q-c 0 32)
                      payload
                      (& key-span)
                      (& point-span)
                      (& sig-span)
                      k
                      p.mode
                      lim)])])]))]
    [_
      (close-pending p)
      (VerifyErr (UnexpectedMessage))]))