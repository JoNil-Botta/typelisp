; Independent RFC 5647 packet oracles: Paramiko 5.1.0 Packetizer.send_message
; (AESGCM, padding os.urandom(n) replaced by bytes(range(n))) and AsyncSSH
; 2.24.2 get_encryption(b'aes128-gcm@openssh.com').encrypt_packet. Both
; produced these identical complete packets in order for each key/initial IV.
(import stdlib.ssh_aes128_gcm as ssh)
(import stdlib.ssh_wire_core as wire)
(import stdlib.tests.crypto_aes_core_inline as vectors)
(import stdlib.tests.ssh_wire_core_api as fixture)
(import stdlib.crypto_secret as secret)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.io)
(import stdlib.test)
(cfg test (import stdlib.crypto_aes128_gcm as gcm))
(cfg test (import stdlib.crypto_aes_core as aes))

(define (key-hex [reverse : bool]) : String
  (if reverse
    "0f0e0d0c0b0a09080706050403020100"
    "000102030405060708090a0b0c0d0e0f"))

(define (iv-hex [reverse : bool]) : String
  (if reverse
    "112233440000000000000086"
    "a1b2c3d4000000000000ffff"))

(define (packet [reverse : bool] [second : bool]) : buf.ByteBuf
  (fixture.hex
    (if reverse
      (if second
        "00000030ecc6c75ad80776014ced517df9b2cf3556e293f1d23c350c3e9e36da3fe24845370b9442b595bd3f63e78d5f18ba239b70e90540a979d3f64802e14c48c17033"
        "00000010620f1b57ec5302905dd316d5f52eb391724cb3267ffad47458df1207fa891b7f")
      (if second
        "000000300c8b6799ed6fffbdd27397dc16c5b4b5b6b6b39974c02f5694262d3cc21df96e60b4c40edbc69a0d219cdf236d3cb36f4b5549c3dc15dcb17def5431f6d358e9"
        "00000010c1dea4d7fb2b3f439cd894a5ba9231866eaa3ba123dc4aa583bae5b695d695bf"))))

(define (material [key : String] [iv : String]) : ssh.SshKeyMaterial
  (let
    [raw : buf.ByteBuf (fixture.hex iv)]
    (match (secret.bytes-from-bytes (buf.as-bytes (& raw)) (buf.len (& raw)))
      [(SecretBytesOk nonce)
        (ssh.SshKeyMaterial (vectors.fixed-hex (secret.Secret16) key) nonce)]
      [_ (io.panic "IV fixture")])))

(define (limits) : wire.SshWireLimits
  (let
    [l : wire.SshWireLimits (wire.default-limits)]
    (set! l.max-packet-length 48)
    l))

(define (policy) : ssh.SshPolicy
  (ssh.SshPolicy
    (ssh.SshVolume 2 10 400)
    (ssh.SshVolume 4 16 800)
    (ssh.SshVolume 2 4 104)))

(define (sender [key : String] [iv : String] [seq : u32]) : ssh.SshSealState
  (match (ssh.new-seal
    (ssh.ClientSeal (ssh.ClientToServer (material key iv)))
    seq
    (policy)
    (& (limits)))
    [(SealStateOk state) state]
    [_ (io.panic "seal setup")]))

(define (receiver [key : String] [iv : String] [seq : u32]) : ssh.SshOpenState
  (match (ssh.new-open
    (ssh.ServerOpen (ssh.ClientToServer (material key iv)))
    seq
    (policy)
    (& (limits)))
    [(OpenStateOk state) state]
    [_ (io.panic "open setup")]))

(define (frame [second : bool]) : buf.ByteBuf
  (let
    [payload : buf.ByteBuf
      (fixture.hex
        (if second
          "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c"
          "15"))]
    [padding : buf.ByteBuf
      (fixture.hex
        (if second
          "000102030405060708090a0b0c0d0e0f101112"
          "000102030405060708090a0b0c0d"))]
    (match (wire.encode-frame
      (& (wire.SshFrameAesGcm))
      (buf.as-bytes (& payload))
      (buf.as-bytes (& padding))
      (& (limits)))
      [(SshFrameOk result) result]
      [_ (io.panic "clear packet")])))

(define (part [p : (& p buf.ByteBuf)] [start : i64] [n : i64]) : (& p bytes)
  (buf.bytes-slice-view (buf.as-bytes p) start n))

(define (send [s : (&mut ssh.SshSealState)] [seq : u32] [f : (& f buf.ByteBuf)]) : ssh.SshSealResult
  (ssh.seal! s seq (part f 0 4) (part f 4 (- (buf.len f) 4))))

(define (receive
  [s : (&mut ssh.SshOpenState)]
  [seq : u32]
  [p : (& p buf.ByteBuf)]) : ssh.SshOpenResult
  (let
    [n : i64 (- (buf.len p) 20)]
    (ssh.open! s seq (part p 0 4) (part p 4 n) (part p (+ 4 n) 16))))

(define (kat
  [s : (&mut ssh.SshSealState)]
  [r : (&mut ssh.SshOpenState)]
  [reverse : bool]
  [second : bool]
  [seq : u32]) : unit
  (let
    [clear : buf.ByteBuf (frame second)]
    [want : buf.ByteBuf (packet reverse second)]
    [n : i64 (- (buf.len (& clear)) 4)]
    (match (send s seq (& clear))
      [(Sealed p hint)
        (test.assert-i64-eq
          (ssh.wire-length (& p))
          (+ n 20)
          "logical segmented length")
        (test.assert-true
          (fixture.bytes-eq? (ssh.header (& p)) (part (& want) 0 4))
          "length AAD")
        (test.assert-true
          (fixture.bytes-eq? (ssh.ciphertext (& p)) (part (& want) 4 n))
          "ciphertext")
        (test.assert-true
          (fixture.bytes-eq? (ssh.tag (& p)) (part (& want) (+ n 4) 16))
          "full tag")
        (test.assert-true
          (match hint
            [(Ready) (not second)]
            [(RekeyRequired) second]
            [_ false])
          "seal signal")]
      [_ (io.panic "KAT seal")])
    (match (receive r seq (& want))
      [(Opened body spans hint)
        (test.assert-true
          (fixture.bytes-eq? (buf.as-bytes (& body)) (part (& clear) 4 n))
          "authenticated body")
        (test.assert-i64-eq
          spans.payload.count
          (if second
            28
            1)
          "authenticated payload")
        (test.assert-true
          (match hint
            [(Ready) (not second)]
            [(RekeyRequired) second]
            [_ false])
          "open signal")]
      [_ (io.panic "KAT open")])))

(define (handoff [strict : bool]) : unit
  (let
    [seq : u32 (cast 4294967294 : u32)]
    [s : ssh.SshSealState (sender (key-hex false) (iv-hex false) seq)]
    [r : ssh.SshOpenState (receiver (key-hex false) (iv-hex false) seq)]
    [next : u32
      (if strict
        (cast 0 : u32)
        (+ seq (cast 1 : u32)))]
    (kat (&mut s) (&mut r) false false seq)
    (match (ssh.rekey-seal
      (ssh.SealHandoff
        s
        (ssh.ClientSeal
          (ssh.ClientToServer (material (key-hex true) (iv-hex true)))))
      next
      (policy)
      (& (limits)))
      [(SealStateOk fresh)
        (match (ssh.rekey-open
          (ssh.OpenHandoff
            r
            (ssh.ServerOpen
              (ssh.ClientToServer (material (key-hex true) (iv-hex true)))))
          next
          (policy)
          (& (limits)))
          [(OpenStateOk peer)
            (kat (&mut fresh) (&mut peer) true false next)
            (kat (&mut fresh) (&mut peer) true true (+ next (cast 1 : u32)))
            (ssh.close-open peer)]
          [_ (io.panic "open handoff")])
        (ssh.close-seal fresh)]
      [_
        (ssh.close-open r)
        (io.panic "seal handoff")])))

(define (mutations) : unit
  (for [m (iterator.range 0 10)]
    (let
      [p : buf.ByteBuf (packet false false)]
      [seq : u32 (cast 0 : u32)]
      [r : ssh.SshOpenState (receiver (key-hex (= m 6)) (iv-hex (= m 7)) seq)]
      [_before : i64 (cfg test gcm.payload-blocks 0)]
      (when
        (< m 3)
        (let
          [i : i64 (cond [(= m 0) 3] [(= m 1) 4] [else 35])]
          [flipped : u8 (bit-xor (buf.ref (& p) i) (cast 1 : u8))]
          (buf.bytes-set! (buf.as-mut-bytes (&mut p)) i flipped)))
      (match (ssh.open!
        (&mut r)
        (cast
          (if (= m 8)
            1
            0)
          : u32)
        (part
          (& p)
          0
          (if (= m 3)
            3
            4))
        (part
          (& p)
          4
          (if (= m 4)
            15
            16))
        (part
          (& p)
          20
          (if (= m 5)
            15
            16)))
        [(OpenRejected)
          (cfg
            test
            (test.assert-i64-eq
              gcm.payload-blocks
              _before
              "rejection did no plaintext GCTR")
            unit)
          (test.assert-true (!= m 9) "only unmodified packet succeeds")]
        [(Opened _ _ _)
          (test.assert-true (= m 9) "invalid candidate released output")])
      (let
        [valid : buf.ByteBuf (packet false false)]
        (match (receive (&mut r) seq (& valid))
          [(OpenRejected) unit]
          [_ (io.panic "replay/poisoned retry")]))
      (test.assert-true
        (match (ssh.open-usage (& r)).status
          [(Poisoned) true]
          [_ false])
        "terminal state")
      (ssh.close-open r))))

(define (splits) : unit
  (let
    [p : buf.ByteBuf (packet false false)]
    [end : i64 (buf.len (& p))]
    (for [cut (iterator.range 0 (+ end 1))]
      (let
        [reader : wire.SshPacketReader
          (wire.packet-reader-new (limits) (wire.SshFrameAesGcm))]
        [r : ssh.SshOpenState
          (receiver (key-hex false) (iv-hex false) (cast 0 : u32))]
        (match (wire.packet-reader-next! (&mut reader) (part (& p) 0 cut))
          [(SshPacketNeedMore consumed)
            (test.assert-i64-eq consumed cut "partial frame")
            (test.assert-i64-eq
              (ssh.open-usage (& r)).volume.packets
              0
              "partial input uses no IV")
            (match (wire.packet-reader-next!
              (&mut reader)
              (part (& p) cut (- end cut)))
              [(SshPacketComplete rest)
                (test.assert-i64-eq rest (- end cut) "remaining bytes")]
              [_ (io.panic "incomplete frame")])]
          [(SshPacketComplete count)
            (test.assert-i64-eq count end "complete frame")]
          [_ (io.panic "reader failed")])
        (match (ssh.open!
          (&mut r)
          (cast 0 : u32)
          (wire.packet-reader-header (& reader))
          (wire.packet-reader-body (& reader))
          (wire.packet-reader-tag (& reader)))
          [(Opened _ _ _) unit]
          [_ (io.panic "split packet authentication")])
        (ssh.close-open r)))))

(define (check-install-status [usage : (& ssh.SshUsage)] [rekey? : bool]) : unit
  (test.assert-true
    (match usage.status
      [(Ready) (not rekey?)]
      [(RekeyRequired) rekey?]
      [_ false])
    "installed direction reflects nonce headroom"))

(define (check-seal-install
  [result : ssh.SshSealStateResult]
  [valid? : bool]
  [rekey? : bool]) : unit
  (match result
    [(InvalidSealState) (test.assert-true (not valid?) "seal reserve rejected")]
    [(SealStateOk state)
      (test.assert-true valid? "seal requires the full reserve")
      (check-install-status (ssh.seal-usage (& state)) rekey?)
      (ssh.close-seal state)]))

(define (check-open-install
  [result : ssh.SshOpenStateResult]
  [valid? : bool]
  [rekey? : bool]) : unit
  (match result
    [(InvalidOpenState) (test.assert-true (not valid?) "open reserve rejected")]
    [(OpenStateOk state)
      (test.assert-true valid? "open requires the full reserve")
      (check-install-status (ssh.open-usage (& state)) rekey?)
      (ssh.close-open state)]))

(define (install-boundary
  [iv : String]
  [reserve : i64]
  [valid? : bool]
  [rekey? : bool]) : unit
  (let
    [zero : u32 (cast 0 : u32)]
    [p : ssh.SshPolicy (policy)]
    (set! p.reserve.packets reserve)
    (check-seal-install
      (ssh.new-seal
        (ssh.ClientSeal
          (ssh.ClientToServer (material (key-hex true) (string.copy (& iv)))))
        zero
        p
        (& (limits)))
      valid?
      rekey?)
    (check-seal-install
      (ssh.rekey-seal
        (ssh.SealHandoff
          (sender (key-hex false) (iv-hex false) zero)
          (ssh.ClientSeal
            (ssh.ClientToServer (material (key-hex true) (string.copy (& iv))))))
        zero
        p
        (& (limits)))
      valid?
      rekey?)
    (check-open-install
      (ssh.new-open
        (ssh.ServerOpen
          (ssh.ClientToServer (material (key-hex true) (string.copy (& iv)))))
        zero
        p
        (& (limits)))
      valid?
      rekey?)
    (check-open-install
      (ssh.rekey-open
        (ssh.OpenHandoff
          (receiver (key-hex false) (iv-hex false) zero)
          (ssh.ServerOpen
            (ssh.ClientToServer (material (key-hex true) (string.copy (& iv))))))
        zero
        p
        (& (limits)))
      valid?
      rekey?)))

(define (boundaries) : unit
  (let
    [seq : u32 (cast 4294967295 : u32)]
    [f : buf.ByteBuf (frame false)]
    [s : ssh.SshSealState (sender (key-hex false) (iv-hex false) seq)]
    [r : ssh.SshOpenState (receiver (key-hex false) (iv-hex false) seq)]
    (match (send (&mut s) (cast 0 : u32) (& f))
      [(SealRejected) unit]
      [_ (io.panic "bad sequence")])
    (match (ssh.seal! (&mut s) seq (part (& f) 0 3) (part (& f) 4 16))
      [(SealRejected) unit]
      [_ (io.panic "bad AAD")])
    (test.assert-i64-eq
      (ssh.seal-usage (& s)).volume.packets
      0
      "retry-safe local refusal")
    (kat (&mut s) (&mut r) false false seq)
    (kat (&mut s) (&mut r) false true (cast 0 : u32))
    (for [i (iterator.range 1 3)]
      (match (send (&mut s) (cast i : u32) (& f))
        [(Sealed p status)
          (test.assert-true
            (match status
              [(RekeyRequired) (= i 1)]
              [(Exhausted) (= i 2)]
              [_ false])
            "old key headroom")
          (match (ssh.open!
            (&mut r)
            (cast i : u32)
            (ssh.header (& p))
            (ssh.ciphertext (& p))
            (ssh.tag (& p)))
            [(Opened _ _ _) unit]
            [_ (io.panic "KEX headroom")])]
        [_ (io.panic "early hard refusal")]))
    (let
      [_before : i64 (cfg test aes.source-work 0)]
      (match (send (&mut s) (cast 3 : u32) (& f))
        [(SealRejected) unit]
        [_ (io.panic "hard+1")])
      (cfg
        test
        (test.assert-i64-eq aes.source-work _before "hard refusal did no AES")
        unit))
    (let
      [usage : (& s ssh.SshUsage) (ssh.seal-usage (& s))]
      (test.assert-i64-eq usage.volume.blocks 6 "encrypted blocks")
      (test.assert-i64-eq usage.body-bytes 96 "encrypted bytes")
      (test.assert-i64-eq usage.volume.wire-bytes 176 "complete bytes"))
    (ssh.close-seal s)
    (ssh.close-open r))
  (let
    [f : buf.ByteBuf (frame false)]
    [s : ssh.SshSealState
      (sender (key-hex false) "01020304fffffffffffffffe" (cast 0 : u32))]
    [r : ssh.SshOpenState
      (receiver (key-hex false) "01020304fffffffffffffffe" (cast 0 : u32))]
    (test.assert-true
      (match (ssh.seal-usage (& s)).status
        [(RekeyRequired) true]
        [_ false])
      "initial invocation budget reserves the last two packets")
    (for [i (iterator.range 0 2)]
      (match (send (&mut s) (cast i : u32) (& f))
        [(Sealed p hint)
          (test.assert-true
            (match hint
              [(RekeyRequired) (= i 0)]
              [(Exhausted) (= i 1)]
              [_ false])
            "last two invocations")
          (match (ssh.open!
            (&mut r)
            (cast i : u32)
            (ssh.header (& p))
            (ssh.ciphertext (& p))
            (ssh.tag (& p)))
            [(Opened _ _ hint)
              (test.assert-true
                (match hint
                  [(RekeyRequired) (= i 0)]
                  [(Exhausted) (= i 1)]
                  [_ false])
                "last two authenticated receives")]
            [_ (io.panic "last receive")])]
        [_ (io.panic "last send")]))
    (match (send (&mut s) (cast 2 : u32) (& f))
      [(SealRejected) unit]
      [_ (io.panic "wrapped nonce")])
    (match (receive (&mut r) (cast 2 : u32) (& (packet false false)))
      [(OpenRejected) unit]
      [_ (io.panic "wrapped receive")])
    (ssh.close-open r)
    (ssh.close-seal s)))

(define (server-direction) : unit
  (let
    [n : u32 (cast 86 : u32)]
    (match (ssh.new-seal
      (ssh.ServerSeal
        (ssh.ServerToClient (material (key-hex true) (iv-hex true))))
      n
      (policy)
      (& (limits)))
      [(SealStateOk s)
        (match (ssh.new-open
          (ssh.ClientOpen
            (ssh.ServerToClient (material (key-hex true) (iv-hex true))))
          n
          (policy)
          (& (limits)))
          [(OpenStateOk r)
            (kat (&mut s) (&mut r) true false n)
            (kat (&mut s) (&mut r) true true (+ n (cast 1 : u32)))
            (ssh.close-open r)]
          [_ (io.panic "client receive")])
        (ssh.close-seal s)]
      [_ (io.panic "server send")])))

(define (arithmetic) : unit
  (let
    [soft : ssh.SshVolume (ssh.SshVolume 2147483648 4294967294 1000)]
    [hard : ssh.SshVolume (ssh.SshVolume 4294967296 4294967296 2000)]
    [reserve : ssh.SshVolume (ssh.SshVolume 1 1 36)]
    [p : ssh.SshPolicy (ssh.SshPolicy soft hard reserve)]
    (for [i (iterator.range 0 3)]
      (test.assert-true
        (=
          (ssh.soft-reached? (& (ssh.SshVolume (+ 2147483647 i) 0 0)) (& soft))
          (> i 0))
        "2^31 packet trigger")
      (test.assert-true
        (=
          (ssh.soft-reached? (& (ssh.SshVolume 0 (+ 4294967293 i) 0)) (& soft))
          (> i 0))
        "block trigger")
      (test.assert-true
        (=
          (ssh.soft-reached? (& (ssh.SshVolume 0 0 (+ 999 i))) (& soft))
          (> i 0))
        "wire byte trigger")
      (test.assert-true
        (=
          (ssh.room? (& (ssh.SshVolume 0 (+ 4294967294 i) 0)) (& hard) 16)
          (< i 2))
        "2^32 block ceiling")
      (test.assert-true
        (= (ssh.room? (& (ssh.SshVolume 0 0 (+ 1963 i))) (& hard) 16) (< i 2))
        "absolute wire byte ceiling"))
    (test.assert-true
      (ssh.policy-valid? (& p) 32)
      "soft plus overshoot and reserve")
    (set! p.hard.blocks 4294967297)
    (test.assert-true (not (ssh.policy-valid? (& p) 32)) "excess block cap")
    (set! p.hard.blocks 4294967296)
    (set! p.soft.blocks 4294967295)
    (test.assert-true
      (not (ssh.policy-valid? (& p) 32))
      "insufficient block reserve")
    (set! p.soft.blocks 1)
    (set! p.soft.packets 2147483649)
    (test.assert-true
      (not (ssh.policy-valid? (& p) 16))
      "excess packet trigger")
    (set! p.soft.packets 1)
    (set! p.hard.wire-bytes 9223372036854775807)
    (set! p.soft.wire-bytes 9223372036854775807)
    (test.assert-true
      (not (ssh.policy-valid? (& p) 16))
      "headroom addition cannot wrap")
    (set! p.soft.wire-bytes 1)
    (test.assert-true (ssh.policy-valid? (& p) 4294967264) "RFC maximum body")
    (test.assert-true
      (not (ssh.policy-valid? (& p) 4294967265))
      "RFC maximum plus one")))

(define (invalid-inputs) : unit
  (let
    [zero : u32 (cast 0 : u32)]
    [f : buf.ByteBuf (frame false)]
    [s : ssh.SshSealState (sender (key-hex false) (iv-hex false) zero)]
    [r : ssh.SshOpenState (receiver (key-hex false) (iv-hex false) zero)]
    [p : buf.ByteBuf
      (fixture.hex
        "00000010cfcba4d6f9283b469adf9cacb0993d8b94e8d44c40dfa5763ba48c24cf06e363")]
    ; AsyncSSH produced this valid tag over an all-zero body (padding_length=0).
    (match (receive (&mut r) zero (& p))
      [(OpenRejected) unit]
      [_ (io.panic "invalid authenticated padding")])
    (match (ssh.rekey-open
      (ssh.OpenHandoff
        r
        (ssh.ServerOpen
          (ssh.ClientToServer (material (key-hex true) (iv-hex true)))))
      zero
      (policy)
      (& (limits)))
      [(InvalidOpenState) unit]
      [(OpenStateOk bad)
        (ssh.close-open bad)
        (io.panic "revived poison")])
    (for [n (iterator.range 15 18)]
      (test.assert-true
        (= (ssh.can-seal? (& s) zero (part (& f) 0 4) n) (= n 16))
        "length/alignment preflight"))
    (buf.bytes-set! (buf.as-mut-bytes (&mut f)) 4 (cast 15 : u8))
    (match (send (&mut s) zero (& f))
      [(SealRejected) unit]
      [_ (io.panic "empty payload")])
    (test.assert-i64-eq
      (ssh.seal-usage (& s)).volume.packets
      0
      "empty refused before AES")
    (ssh.close-seal s)
    (match (ssh.new-seal
      (ssh.ClientSeal (ssh.ClientToServer (material (key-hex false) "010203")))
      zero
      (policy)
      (& (limits)))
      [(InvalidSealState) unit]
      [(SealStateOk bad)
        (ssh.close-seal bad)
        (io.panic "short IV")])
    (match (secret.bytes-from-bytes (part (& f) 0 12) 12)
      [(SecretBytesOk iv)
        (match (ssh.new-open
          (ssh.ServerOpen
            (ssh.ClientToServer
              (ssh.SshKeyMaterial (secret.fixed-zero (secret.Secret32)) iv)))
          zero
          (policy)
          (& (limits)))
          [(InvalidOpenState) unit]
          [(OpenStateOk bad)
            (ssh.close-open bad)
            (io.panic "AES-256 key")])]
      [_ (io.panic "IV allocation")])))

; Test probe over retained, arena-live storage of at least two allocated words.
(unsafe
  (define (retired? [h : secret.SecretHandle]) : bool
    (let
      [data : (MutPtr u8)
        (unsafe
          (secret.storage-data h.storage))]
      (and
        (not
          (unsafe
            (secret.storage-live? h.storage h.generation)))
        (all? [i (iterator.range 0 16)]
          (=
            (unsafe
              (ptr-read (ptr-offset data i)))
            (cast 0 : u8)))))))

(define (retirement) : unit
  (let
    [m : ssh.SshKeyMaterial (material (key-hex true) (iv-hex true))]
    [key : secret.SecretHandle m.key.handle]
    [iv : secret.SecretHandle m.iv.handle]
    (match (ssh.new-seal
      (ssh.ServerSeal (ssh.ServerToClient m))
      (cast 0 : u32)
      (policy)
      (& (limits)))
      [(SealStateOk owner)
        (test.assert-true
          (unsafe
            (retired? key))
          "retired KDF key")
        (let
          [fresh : ssh.SshKeyMaterial (material (key-hex false) (iv-hex false))]
          [fresh-key : secret.SecretHandle fresh.key.handle]
          [fresh-iv : secret.SecretHandle fresh.iv.handle]
          (match (ssh.rekey-seal
            (ssh.SealHandoff owner (ssh.ClientSeal (ssh.ClientToServer fresh)))
            (cast 0 : u32)
            (policy)
            (& (limits)))
            [(InvalidSealState) unit]
            [(SealStateOk bad)
              (ssh.close-seal bad)
              (io.panic "changed local role")])
          (test.assert-true
            (and
              (unsafe
                (retired? iv))
              (unsafe
                (retired? fresh-key))
              (unsafe
                (retired? fresh-iv)))
            "failed handoff wipes retired IV and all rejected fresh material"))]
      [_ (io.panic "retirement setup")])))

(define (main) : i64
  (retirement)
  (arithmetic)
  (invalid-inputs)
  (server-direction)
  (install-boundary "01020304ffffffffffffffff" 1 true true)
  (install-boundary "01020304ffffffffffffffff" 2 false false)
  (install-boundary "01020304fffffffffffffffe" 2 true true)
  (install-boundary "01020304fffffffffffffffd" 2 true false)
  (install-boundary "010203040000000000000000" 2 true false)
  (boundaries)
  (mutations)
  (splits)
  (handoff false)
  (handoff true)
  42)