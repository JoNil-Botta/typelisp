;# Scripted duplex transcripts for the client SSH transport engine. A stub
;# exchange step supplies fixed direction keys. The scripted server seals its
;# packets and opens the client's with the same keys through ssh_aes128_gcm.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.io)
(import stdlib.arena)
(import stdlib.profile)
(import stdlib.crypto_random as random)
(import stdlib.crypto_secret as secret)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_aes128_gcm as gcm)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_transport_policy as policy)
(import stdlib.ssh_extensions as ext)
(import stdlib.tests.ssh_wire_core_api as fx)
(import stdlib.tests.ssh_transport_policy_api as pt)
(import stdlib.tests.crypto_aes_core_inline as vectors)

; Fake duplex: the peer script, the read gate, and the client's output.
(define script : (__tl_dyn-array u8)
  (__tl_make-array u8 65536))
(define script-len : i64
  0)
(define script-pos : i64
  0)
(define gate : i64
  0)
(define read-max : i64
  1)
(define sink : (__tl_dyn-array u8)
  (__tl_make-array u8 65536))
(define sink-len : i64
  0)
(define sink-pos : i64
  0)
(define write-max : i64
  1)
(define closes : i64
  0)
(define canceled : bool
  false)
(define peer-eof : bool
  false)
(define stalled : bool
  false)
(define fills : i64
  0)

(define (reset! [r : i64] [w : i64]) : unit
  (set! script-len 0)
  (set! script-pos 0)
  (set! gate 0)
  (set! read-max r)
  (set! sink-len 0)
  (set! sink-pos 0)
  (set! write-max w)
  (set! closes 0)
  (set! canceled false)
  (set! peer-eof false)
  (set! stalled false))

; Refuse every write with WouldBlock while on.
(define (stall-writes! [on : bool]) : unit
  (set! stalled on))

(define (min2 [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

(define (fake-read [_context : i64] [out : (&mut buffer bytes)]) : tr.Io
  (let
    [avail : i64 (- (min2 gate script-len) script-pos)]
    (if (= avail 0)
      (if (and peer-eof (= script-pos script-len))
        (tr.Eof)
        (tr.WouldBlock))
      (let
        [n : i64 (min2 avail (min2 read-max (buf.bytes-mut-length out)))]
        (for [i (iterator.range 0 n)]
          (buf.bytes-set! out i (array-ref script (+ script-pos i))))
        (set! script-pos (+ script-pos n))
        (tr.Progress n)))))

(define (fake-write [_context : i64] [data : (& buffer bytes)]) : tr.Io
  (when stalled (return (tr.WouldBlock)))
  (let
    [n : i64 (min2 write-max (buf.bytes-length data))]
    (for [i (iterator.range 0 n)]
      (set! (array-ref sink (+ sink-len i)) (buf.bytes-ref data i)))
    (set! sink-len (+ sink-len n))
    (tr.Progress n)))

(define (fake-close [_context : i64]) : unit
  (set! closes (+ closes 1)))

(define (fake-check [_context : i64]) : bool
  canceled)

; Deterministic test fill: every call yields a distinct counter pattern.
(define (fake-fill [out : (&mut out bytes)]) : random.ResultFillRandom
  (for [i (iterator.range 0 (buf.bytes-mut-length out))]
    (buf.bytes-set! out i (cast (bit-and (+ fills i) 255) : u8)))
  (set! fills (+ fills 1))
  (random.OkFillRandom))

(define (emit! [b : (& bytes)]) : unit
  (for [i (iterator.range 0 (buf.bytes-length b))]
    (set! (array-ref script (+ script-len i)) (buf.bytes-ref b i)))
  (set! script-len (+ script-len (buf.bytes-length b))))

(define (emit-text! [text : String]) : unit
  (emit! (buf.str-as-bytes (& text))))

(define (release!) : unit
  (set! gate script-len))

(define (wire-limits) : wire.SshWireLimits
  (let
    [l : wire.SshWireLimits (wire.default-limits)]
    (set! l.max-packet-length 1024)
    l))

(define (zeros [n : i64]) : buf.ByteBuf
  (buf.from-array (__tl_make-array u8 n)))

(define (frame [mode : wire.SshFrameMode] [payload : (& bytes)]) : buf.ByteBuf
  (let
    [lim (wire-limits)]
    (match (wire.frame-plan (& mode) (buf.bytes-length payload) (& lim))
      [(SshFramePlanOk plan)
        (let
          [pad (zeros plan.padding-length)]
          (match (wire.encode-frame
            (& mode)
            payload
            (buf.as-bytes (& pad))
            (& lim))
            [(SshFrameOk f) f]
            [_ (io.panic "frame")]))]
      [_ (io.panic "plan")])))

(define (emit-clear! [hex : String]) : unit
  (let
    [p (fx.hex hex)]
    [f (frame (wire.SshFrameClear) (buf.as-bytes (& p)))]
    (emit! (buf.as-bytes (& f)))))

; Stub exchange: fixed per-generation keys, IVs, exchange hash and host blob.
(define (key-hex [gen : i64] [c2s : bool]) : String
  (cond
    [(and (= gen 0) c2s) "000102030405060708090a0b0c0d0e0f"]
    [(= gen 0) "0f0e0d0c0b0a09080706050403020100"]
    [c2s "101112131415161718191a1b1c1d1e1f"]
    [else "1f1e1d1c1b1a19181716151413121110"]))

(define (iv-hex [gen : i64] [c2s : bool]) : String
  (cond
    [(and (= gen 0) c2s) "a1b2c3d40000000000000001"]
    [(= gen 0) "112233440000000000000086"]
    [c2s "a1b2c3d50000000000000002"]
    [else "112233450000000000000087"]))

(define (material [gen : i64] [c2s : bool]) : gcm.SshKeyMaterial
  (let
    [raw : buf.ByteBuf (fx.hex (iv-hex gen c2s))]
    (match (secret.bytes-from-bytes (buf.as-bytes (& raw)) (buf.len (& raw)))
      [(SecretBytesOk nonce)
        (gcm.SshKeyMaterial
          (vectors.fixed-hex (secret.Secret16) (key-hex gen c2s))
          nonce)]
      [_ (io.panic "IV fixture")])))

(define (hash-hex [gen : i64]) : String
  (if (= gen 0)
    "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
    "a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5"))

(define (stub-init) : buf.ByteBuf
  (fx.hex
    "1e00000020 0909090909090909090909090909090909090909090909090909090909090909"))

(define (session-owner [gen : i64]) : secret.SecretFixed
  (vectors.fixed-hex (secret.Secret32) (hash-hex gen)))

; Like #7484, every exchange yields the session ID owner: a rekey carries the
; first one. session-gen selects a wrong owner for the mismatch check.
(define (stub-keys-with [gen : i64] [session-gen : i64]) : tr.KexKeys
  (tr.KexKeys
    (gcm.ClientSeal (gcm.ClientToServer (material gen true)))
    (gcm.ClientOpen (gcm.ServerToClient (material gen false)))
    (fx.hex "0000000b7373682d6564323535313900000004 01020304")
    (session-owner session-gen)))

(define (stub-keys [gen : i64]) : tr.KexKeys
  (stub-keys-with gen 0))

(define (session-is? [t : (& tr.Transport)] [gen : i64]) : bool
  (let
    [expected (session-owner gen)]
    [same : bool
      (and
        (tr.has-session? t)
        (match (secret.fixed-equal (tr.session-id t) (& expected))
          [(SecretCompareOk v) v]
          [(SecretCompareErr _) false]))]
    (secret.close-fixed expected)
    same))

(define (give-init! [t : (&mut tr.Transport)]) : bool
  (let
    [init (stub-init)]
    (tr.kex-init! t (buf.as-bytes (& init)))))

(define (reply-hex) : String
  "1f000000010200000001030000000104")

; Scripted server direction states.
(defstruct Peer
  (:cleanup close-peer)
  (seal gcm.SshSealState (:owned))
  (open gcm.SshOpenState (:owned)))

(define (peer-policy) : gcm.SshPolicy
  (tr.key-policy 1024 4))

(define (new-peer) : Peer
  (match (gcm.new-seal
    (gcm.ServerSeal (gcm.ServerToClient (material 0 false)))
    (cast 0 : u32)
    (peer-policy)
    (& (wire-limits)))
    [(SealStateOk s)
      (match (gcm.new-open
        (gcm.ServerOpen (gcm.ClientToServer (material 0 true)))
        (cast 0 : u32)
        (peer-policy)
        (& (wire-limits)))
        [(OpenStateOk o) (Peer s o)]
        [(InvalidOpenState)
          (gcm.close-seal s)
          (io.panic "peer open")])]
    [(InvalidSealState) (io.panic "peer seal")]))

(define (peer-rekey-seal [p : Peer] [gen : i64]) : Peer
  (match (gcm.rekey-seal
    (gcm.SealHandoff
      p.seal
      (gcm.ServerSeal (gcm.ServerToClient (material gen false))))
    (cast 0 : u32)
    (peer-policy)
    (& (wire-limits)))
    [(SealStateOk s) (Peer s p.open)]
    [(InvalidSealState)
      (gcm.close-open p.open)
      (io.panic "peer rekey seal")]))

(define (peer-rekey-open [p : Peer] [gen : i64]) : Peer
  (match (gcm.rekey-open
    (gcm.OpenHandoff
      p.open
      (gcm.ServerOpen (gcm.ClientToServer (material gen true))))
    (cast 0 : u32)
    (peer-policy)
    (& (wire-limits)))
    [(OpenStateOk o) (Peer p.seal o)]
    [(InvalidOpenState)
      (gcm.close-seal p.seal)
      (io.panic "peer rekey open")]))

; Seal one server payload into the script under the current server key.
(define (peer-send! [p : (&mut Peer)] [hex : String]) : unit
  (let
    [payload (fx.hex hex)]
    (peer-send-bytes! p (buf.as-bytes (& payload)))))

(define (peer-send-bytes! [p : (&mut Peer)] [payload : (& bytes)]) : unit
  (let
    [f (frame (wire.SshFrameAesGcm) payload)]
    [n : i64 (- (buf.len (& f)) 4)]
    (match (gcm.seal!
      (&mut p.seal)
      (gcm.seal-usage (& p.seal)).sequence
      (buf.bytes-slice-view (buf.as-bytes (& f)) 0 4)
      (buf.bytes-slice-view (buf.as-bytes (& f)) 4 n))
      [(Sealed packet _)
        (emit! (gcm.header (& packet)))
        (emit! (gcm.ciphertext (& packet)))
        (emit! (gcm.tag (& packet)))]
      [(SealRejected) (io.panic "peer seal")])))

; Read the client's output.
(define (sink-take [n : i64]) : buf.ByteBuf
  (test.assert-true (<= (+ sink-pos n) sink-len) "client output long enough")
  (let
    [out (zeros n)]
    (for [i (iterator.range 0 n)]
      (buf.bytes-set!
        (buf.as-mut-bytes (&mut out))
        i
        (array-ref sink (+ sink-pos i))))
    (set! sink-pos (+ sink-pos n))
    out))

(define (client-ident) : buf.ByteBuf
  (let
    [end : i64 sink-pos]
    (while (and (< end sink-len) (!= (array-ref sink end) (cast 10 : u8)))
      (set! end (+ end 1)))
    (sink-take (+ (- end sink-pos) 1))))

(define (packet-length [h : (& buf.ByteBuf)]) : i64
  (wire.read-be (buf.as-bytes h) 0 4))

(define (client-clear) : buf.ByteBuf
  (let
    [h (sink-take 4)]
    [body (sink-take (packet-length (& h)))]
    [pad : i64 (cast (buf.ref (& body) 0) : i64)]
    (buf.from-bytes-range
      (buf.as-bytes (& body))
      1
      (- (- (buf.len (& body)) pad) 1))))

(define (client-sealed [p : (&mut Peer)]) : buf.ByteBuf
  (let
    [h (sink-take 4)]
    [body (sink-take (packet-length (& h)))]
    [tag (sink-take 16)]
    (match (gcm.open!
      (&mut p.open)
      (gcm.open-usage (& p.open)).sequence
      (buf.as-bytes (& h))
      (buf.as-bytes (& body))
      (buf.as-bytes (& tag)))
      [(Opened plain spans _)
        (buf.from-bytes
          (wire.span-bytes (buf.as-bytes (& plain)) (& spans.payload)))]
      [(OpenRejected) (io.panic "client packet authentication")])))

(define (first-byte [b : (& buf.ByteBuf)]) : i64
  (cast (buf.ref b 0) : i64))

(define (expect-sealed! [p : (&mut Peer)] [hex : String] [message : String]) : unit
  (let
    [got (client-sealed p)]
    (fx.assert-bytes (buf.as-bytes (& got)) hex message)))

; Engine driving.
(define (limits [p : gcm.SshPolicy] [chunk : i64]) : tr.Limits
  (tr.Limits (wire-limits) p chunk 8 8192 8 8192 4 64))

(define (open-transport [l : tr.Limits]) : tr.Transport
  (match (tr.start
    (tr.duplex 0 fake-read fake-write fake-close fake-check)
    fake-fill
    l)
    [(Started t) t]
    [(InvalidStart) (io.panic "start")]))

(define (event-code [e : (& tr.Event)]) : i64
  (match e
    [(Idle _ _) 0]
    [(Busy) 1]
    [(NeedKexInit) 2]
    [(NeedKexReply) 3]
    [(Established) 4]
    [(RekeyDone) 5]
    [(PacketReady) 6]
    [(Failed _) 7]))

(define (failure-code [e : (& tr.Event)]) : i64
  (match e
    [(Failed f)
      (match f
        [(ProtocolViolation) 1]
        [(AuthenticationFailed) 2]
        [(HardLimit) 3]
        [(Truncated) 4]
        [(Canceled) 5]
        [(KeysRejected) 6]
        [(PeerDisconnected code) (+ 100 code)]
        [_ 99])]
    [_ -1]))

; Drive until an event other than Busy, answering exchange steps with the
; stub of generation gen. stop-init returns NeedKexInit to the caller.
(define (pump [t : tr.Transport] [gen : i64] [stop-init : bool]) : tr.Stepped
  (let
    [s (tr.progress t)]
    [u s.transport]
    [e s.event]
    (match (event-code (& e))
      [1 (pump u gen stop-init)]
      [2
        (if stop-init
          (tr.Stepped u e)
          (begin
            (test.assert-true (give-init! (&mut u)) "stub init accepted")
            (pump u gen stop-init)))]
      [3 (pump (tr.kex-keys u (stub-keys gen)) gen stop-init)]
      [_ (tr.Stepped u e)])))

; Pump and require one event code.
(define (expect [t : tr.Transport] [gen : i64] [code : i64] [message : String]) : tr.Transport
  (let
    [s (pump t gen false)]
    [u s.transport]
    [e s.event]
    (test.assert-i64-eq (event-code (& e)) code message)
    u))

; Take the next packet and check its sequence and payload.
(define (expect-packet!
  [t : (&mut tr.Transport)]
  [seq : i64]
  [hex : String]
  [message : String]) : unit
  (let
    [out (buf.with-capacity 1024)]
    (match (tr.take-packet! t (&mut out))
      [(Packet sequence)
        (test.assert-i64-eq (cast sequence : i64) seq "packet receive sequence")
        (fx.assert-bytes (buf.as-bytes (& out)) hex message)]
      [(Empty) (test.assert-true false message)])))

(define (send-hex! [t : (&mut tr.Transport)] [hex : String] [message : String]) : unit
  (let
    [p (fx.hex hex)]
    (test.assert-true
      (match (tr.send! t (buf.as-bytes (& p)))
        [(Queued) true]
        [_ false])
      message)))

(define (script-initial! [ext : bool]) : unit
  (let
    [lines "maintenance window\r\nSSH-2.0-Peer_1\r\n"]
    [offer (pt.ordinary ext)]
    (emit! (buf.str-as-bytes (& lines)))
    (let
      [f (frame (wire.SshFrameClear) (buf.as-bytes (& offer)))]
      (emit! (buf.as-bytes (& f))))
    (emit-clear! (reply-hex))
    (emit-clear! "15")))

; Verify the client's identification, clear exchange and NEWKEYS.
(define (check-client-initial!) : unit
  (let
    [id (client-ident)]
    [kex (client-clear)]
    [init (client-clear)]
    [newkeys (client-clear)]
    (fx.assert-text
      (buf.as-bytes (& id))
      "SSH-2.0-TypeLisp_1\r\n"
      "client identification")
    (test.assert-i64-eq (first-byte (& kex)) 20 "clear packet 0 is KEXINIT")
    (fx.assert-bytes
      (buf.as-bytes (& init))
      "1e000000200909090909090909090909090909090909090909090909090909090909090909"
      "clear packet 1 is the exchange step's init")
    (test.assert-i64-eq (first-byte (& newkeys)) 21 "clear packet 2 is NEWKEYS")))

(define (service-accept) : String
  "060000000c7373682d7573657261757468")

(define (server-ext) : String
  "07000000010000000f7365727665722d7369672d616c67730000000b7373682d65643235353139")

(define (data-hex [c : i64]) : String
  (cond
    [(= c 0) "5e000000000000000161"]
    [(= c 1) "5e000000000000000162"]
    [(= c 2) "5e000000000000000163"]
    [else "5e000000000000000164"]))

; Full initial exchange with EXT_INFO in both directions, an absorbed IGNORE,
; and one service exchange, under the given read and write splits.
; KEXINIT (20) and EXT_INFO (7) are dispatched outside the rewound
; per-packet regions: their retained copies must still hold every byte.
(define (server-kex-of [t : (& s tr.Transport)]) : (& s bytes)
  (let
    [x : (& s policy.Transcript) (tr.transcript t)]
    (buf.as-bytes (& x.server-kex))))

(define (client-kex-of [t : (& s tr.Transport)]) : (& s bytes)
  (let
    [x : (& s policy.Transcript) (tr.transcript t)]
    (buf.as-bytes (& x.client-kex))))

(define (ext-raw-of [t : (& s tr.Transport)]) : (& s bytes)
  (let
    [x : (& s ext.Snapshot) (tr.extensions t)]
    (buf.as-bytes (& x.raw))))

(define (check-server-kex
  [t : (& tr.Transport)]
  [offer : (& bytes)]
  [message : String]) : unit
  (test.assert-true
    (and
      (= (cast (buf.bytes-ref (server-kex-of t) 0) : i64) 20)
      (fx.bytes-eq? (server-kex-of t) offer))
    message))

; The snapshot of server-ext: generation 1 offering only ssh-ed25519.
(define (check-server-ext [t : (& tr.Transport)] [message : String]) : unit
  (let
    [names (fx.hex "7373682d65643235353139")]
    (test.assert-true
      (and
        (= (tr.extensions t).generation 1)
        (tr.extensions t).present
        (fx.bytes-eq? (ext-raw-of t) (buf.as-bytes (& names)))
        (tr.extensions t).ed25519
        (not (tr.extensions t).rsa-sha2-256)
        (not (tr.extensions t).rsa-sha2-512))
      message)))

(define (check-initial [r : i64] [w : i64] [chunk : i64]) : unit
  (reset! r w)
  (let
    [p (new-peer)]
    (script-initial! true)
    (peer-send! (&mut p) (server-ext))
    (peer-send! (&mut p) "0200000000")
    (peer-send! (&mut p) (service-accept))
    (release!)
    (let
      [t (open-transport (limits (tr.key-policy 1024 4) chunk))]
      (match (tr.take t)
        [(NotReady back) (set! t back)]
        [(Handoff s)
          (test.assert-true false "handoff before establishment")
          (set! t (tr.resume s))])
      (set! t (expect t 0 4 "established"))
      (test.assert-true
        (session-is? (& t) 0)
        "first exchange owner is the session ID")
      (set! t (expect t 0 6 "server EXT_INFO"))
      (expect-packet!
        (&mut t)
        0
        (server-ext)
        "EXT_INFO is receive sequence 0 after strict reset")
      (set! t (expect t 0 6 "service accept"))
      (expect-packet!
        (&mut t)
        2
        (service-accept)
        "IGNORE consumed sequence 1 without delivery")
      (send-hex!
        (&mut t)
        "050000000c7373682d7573657261757468"
        "service request")
      (set! t (expect t 0 0 "drained"))
      (let
        [offer (pt.ordinary true)]
        (check-server-kex
          (& t)
          (buf.as-bytes (& offer))
          "initial server KEXINIT retained"))
      (test.assert-i64-eq
        (cast (buf.bytes-ref (client-kex-of (& t)) 0) : i64)
        20
        "initial client KEXINIT retained")
      (check-server-ext (& t) "server EXT_INFO retained")
      (check-client-initial!)
      (test.assert-i64-eq
        (first-byte (& (client-sealed (&mut p))))
        7
        "client EXT_INFO is the first sealed packet")
      (expect-sealed!
        (&mut p)
        "050000000c7373682d7573657261757468"
        "service request sealed at sequence 1")
      (test.assert-i64-eq sink-pos sink-len "no further client bytes")
      (tr.close t)
      (close-peer p)
      (test.assert-i64-eq closes 1 "dropping the transport closes once"))))

(define (check-splits) : unit
  (for [r (iterator.range 1 25)]
    (check-initial r (+ (% (* r 7) 13) 1) 64))
  (check-initial 4096 4096 4096))

; A strict initial exchange admits no other message before NEWKEYS.
(define (check-strict-violation [first : String] [message : String]) : unit
  (reset! 4096 4096)
  (emit-text! "SSH-2.0-Peer_1\r\n")
  (emit-clear! first)
  (let
    [offer (pt.ordinary false)]
    [f (frame (wire.SshFrameClear) (buf.as-bytes (& offer)))]
    (emit! (buf.as-bytes (& f))))
  (release!)
  (let
    [s (pump (open-transport (limits (tr.key-policy 1024 4) 64)) 0 false)]
    [t s.transport]
    [e s.event]
    (test.assert-i64-eq (failure-code (& e)) 1 message)
    (test.assert-i64-eq closes 1 "failure closes once")
    (let
      [again (tr.progress t)]
      [u again.transport]
      [e2 again.event]
      (test.assert-i64-eq (failure-code (& e2)) 1 "failure is sticky")
      (test.assert-i64-eq closes 1 "no second close")
      (tr.close u)
      (test.assert-i64-eq closes 1 "no close after release"))))

(define (check-strict) : unit
  (check-strict-violation "0200000000" "IGNORE before the peer KEXINIT")
  (check-strict-violation "c801" "unknown message before the peer KEXINIT")
  ; A service packet after KEXINIT but before NEWKEYS.
  (reset! 4096 4096)
  (emit-text! "SSH-2.0-Peer_1\r\n")
  (let
    [offer (pt.ordinary false)]
    [f (frame (wire.SshFrameClear) (buf.as-bytes (& offer)))]
    (emit! (buf.as-bytes (& f))))
  (emit-clear! (service-accept))
  (release!)
  (let
    [s (pump (open-transport (limits (tr.key-policy 1024 4) 64)) 0 true)]
    [t s.transport]
    (test.assert-true (give-init! (&mut t)) "init")
    (let
      [s2 (pump t 0 false)]
      [u s2.transport]
      [e s2.event]
      (test.assert-i64-eq
        (failure-code (& e))
        1
        "service packet inside the initial exchange")
      (test.assert-i64-eq closes 1 "closed once")
      (tr.close u))))

; Establish without EXT_INFO and return the transport with drained output checked.
(define (establish [chunk : i64] [p : gcm.SshPolicy]) : tr.Transport
  (script-initial! false)
  (release!)
  (let
    [t (expect (open-transport (limits p chunk)) 0 4 "established")]
    (set! t (expect t 0 0 "idle"))
    (check-client-initial!)
    t))

; Three packets and a partial fourth in one read; hand off between packets
; and again with a partial frame buffered; nothing is lost or repeated.
(define (check-handoff) : unit
  (reset! 4096 4096)
  (let
    [p (new-peer)]
    [t (establish 4096 (tr.key-policy 1024 4))]
    (peer-send! (&mut p) (data-hex 0))
    (peer-send! (&mut p) (data-hex 1))
    (peer-send! (&mut p) (data-hex 2))
    (let
      [mark : i64 script-len]
      (peer-send! (&mut p) (data-hex 3))
      (set! gate (+ mark 10)))
    (set! t (expect t 0 6 "first coalesced packet"))
    (expect-packet! (&mut t) 0 (data-hex 0) "packet a")
    (test.assert-true
      (> (tuple-ref (tr.unread (& t)) 0) 0)
      "unread suffix before handoff")
    (match (tr.take t)
      [(Handoff s) (set! t (tr.resume s))]
      [(NotReady back)
        (test.assert-true false "established transport hands off")
        (set! t back)])
    (set! t (expect t 0 6 "second"))
    (expect-packet! (&mut t) 1 (data-hex 1) "packet b after handoff")
    (set! t (expect t 0 6 "third"))
    (expect-packet! (&mut t) 2 (data-hex 2) "packet c after handoff")
    (set! t (expect t 0 0 "partial frame waits"))
    (test.assert-true (tuple-ref (tr.unread (& t)) 1) "partial frame buffered")
    (match (tr.take t)
      [(Handoff s) (set! t (tr.resume s))]
      [(NotReady back)
        (test.assert-true false "second handoff")
        (set! t back)])
    (release!)
    (set! t (expect t 0 6 "fourth"))
    (expect-packet! (&mut t) 3 (data-hex 3) "packet d completes after handoff")
    (let
      [out (buf.with-capacity 1024)]
      (match (tr.take-packet! (&mut t) (&mut out))
        [(Empty) unit]
        [(Packet _) (test.assert-true false "no duplicate")]))
    (tr.close t)
    (close-peer p)))

; Peer-initiated rekey with application data queued in both directions.
(define (check-peer-rekey) : unit
  (reset! 7 5)
  (let
    [p (new-peer)]
    [t (establish 64 (tr.key-policy 1024 4))]
    ; A fresh cookie byte tells the rekey KEXINIT from the initial one.
    [offer (pt.ordinary false)]
    (buf.bytes-set! (buf.as-mut-bytes (&mut offer)) 1 (cast 170 : u8))
    (send-hex! (&mut t) (data-hex 0) "old-key send")
    (set! t (expect t 0 0 "old-key packet written"))
    (peer-send! (&mut p) (server-ext))
    (peer-send! (&mut p) (data-hex 1))
    (peer-send-bytes! (&mut p) (buf.as-bytes (& offer)))
    (peer-send! (&mut p) (reply-hex))
    (peer-send! (&mut p) "15")
    (set! p (peer-rekey-seal p 1))
    (peer-send! (&mut p) (data-hex 2))
    (release!)
    (set! t (expect t 1 6 "old-key inbound packet first"))
    (expect-packet! (&mut t) 0 (server-ext) "server EXT_INFO first")
    (set! t (expect t 1 6 "old-key data after EXT_INFO"))
    (expect-packet! (&mut t) 1 (data-hex 1) "pre-KEXINIT packet in order")
    (let
      [s (pump t 1 true)]
      [u s.transport]
      [e s.event]
      (test.assert-i64-eq
        (event-code (& e))
        2
        "peer KEXINIT starts the exchange")
      (set! t u))
    (send-hex! (&mut t) (data-hex 3) "send during rekey is held")
    (test.assert-true (give-init! (&mut t)) "rekey init")
    (let
      [seen-done : bool false]
      [seen-c : bool false]
      [rounds : i64 0]
      (while (and (< rounds 8) (not (and seen-done seen-c)))
        (set! rounds (+ rounds 1))
        (let
          [s (pump t 1 false)]
          [u s.transport]
          [e s.event]
          (set! t u)
          (match (event-code (& e))
            [5 (set! seen-done true)]
            [6
              (expect-packet!
                (&mut t)
                0
                (data-hex 2)
                "new-key packet at reset sequence 0")
              (set! seen-c true)]
            [_ unit])))
      (test.assert-true
        (and seen-done seen-c)
        "rekey completed with new-key traffic"))
    (set! t (expect t 1 0 "drained"))
    (test.assert-true (session-is? (& t) 0) "session ID survives rekey")
    (check-server-kex
      (& t)
      (buf.as-bytes (& offer))
      "rekey server KEXINIT retained")
    (check-server-ext (& t) "EXT_INFO retained across the rekey")
    (expect-sealed! (&mut p) (data-hex 0) "old-key application packet")
    (let
      [sent (client-sealed (&mut p))]
      (test.assert-i64-eq (first-byte (& sent)) 20 "client KEXINIT")
      (test.assert-true
        (fx.bytes-eq? (client-kex-of (& t)) (buf.as-bytes (& sent)))
        "rekey client KEXINIT retained"))
    (test.assert-i64-eq
      (first-byte (& (client-sealed (&mut p))))
      30
      "client exchange init")
    (test.assert-i64-eq
      (first-byte (& (client-sealed (&mut p))))
      21
      "client NEWKEYS under old key")
    (set! p (peer-rekey-open p 1))
    (test.assert-i64-eq
      (cast (gcm.open-usage (& p.open)).sequence : i64)
      0
      "fresh peer receive direction at zero")
    (expect-sealed!
      (&mut p)
      (data-hex 3)
      "held packet sealed under the new key at sequence 0")
    (test.assert-i64-eq sink-pos sink-len "no other client packet")
    (tr.close t)
    (close-peer p)))

; Tight per-key budgets: soft after three packets, hard after eleven.
(define (tight-policy) : gcm.SshPolicy
  (gcm.SshPolicy
    (gcm.SshVolume 3 1000 20000)
    (gcm.SshVolume 11 2000 40000)
    (gcm.SshVolume 8 512 8352)))

; The soft limit on sealed packets starts a local rekey before any further data.
(define (check-soft-rekey) : unit
  (reset! 4096 4096)
  (let
    [p (new-peer)]
    [t (establish 64 (tight-policy))]
    (send-hex! (&mut t) (data-hex 0) "first")
    (send-hex! (&mut t) (data-hex 1) "second")
    (send-hex! (&mut t) (data-hex 2) "third crosses the soft limit")
    (send-hex! (&mut t) (data-hex 3) "fourth waits for the new key")
    (set! t (expect t 0 0 "written up to KEXINIT"))
    (expect-sealed! (&mut p) (data-hex 0) "a")
    (expect-sealed! (&mut p) (data-hex 1) "b")
    (expect-sealed! (&mut p) (data-hex 2) "c")
    (test.assert-i64-eq
      (first-byte (& (client-sealed (&mut p))))
      20
      "local KEXINIT after the soft limit")
    (test.assert-i64-eq sink-pos sink-len "d held")
    (let
      [offer (pt.ordinary false)]
      (peer-send-bytes! (&mut p) (buf.as-bytes (& offer))))
    (peer-send! (&mut p) (reply-hex))
    (peer-send! (&mut p) "15")
    (release!)
    (set! t (expect t 1 5 "local rekey done"))
    (set! t (expect t 1 0 "drained"))
    (test.assert-i64-eq (first-byte (& (client-sealed (&mut p)))) 30 "init")
    (test.assert-i64-eq (first-byte (& (client-sealed (&mut p)))) 21 "NEWKEYS")
    (set! p (peer-rekey-open p 1))
    (expect-sealed! (&mut p) (data-hex 3) "d under the new key")
    (tr.close t)
    (close-peer p)))

; A peer that ignores the rekey exhausts the receive key: terminal, one close.
(define (check-hard-limit) : unit
  (reset! 4096 4096)
  (let
    [p (new-peer)]
    [t (establish 64 (tight-policy))]
    [delivered : i64 0]
    [code : i64 0]
    (for [_ (iterator.range 0 12)]
      (peer-send! (&mut p) (data-hex 0)))
    (release!)
    (while (= code 0)
      (let
        [s (pump t 0 true)]
        [u s.transport]
        [e s.event]
        (set! t u)
        (match (event-code (& e))
          [6
            (let
              [out (buf.with-capacity 1024)]
              (match (tr.take-packet! (&mut t) (&mut out))
                [(Packet _) (set! delivered (+ delivered 1))]
                [(Empty) unit]))]
          [7 (set! code (failure-code (& e)))]
          [_ (set! code -1)])))
    (test.assert-i64-eq code 3 "hard limit")
    (test.assert-i64-eq delivered 11 "every admitted packet delivered")
    (test.assert-i64-eq closes 1 "closed once")
    (tr.close t)
    (close-peer p)
    (test.assert-i64-eq closes 1 "still once")))

; Under strict KEX the first packet after NEWKEYS has receive sequence zero.
(define (check-first-unknown) : unit
  (reset! 4096 4096)
  (let
    [p (new-peer)]
    [t (establish 64 (tr.key-policy 1024 4))]
    (peer-send! (&mut p) "c801")
    (release!)
    (set! t (expect t 0 0 "reply written"))
    (expect-sealed!
      (&mut p)
      "0300000000"
      "UNIMPLEMENTED names rejected sequence 0")
    (test.assert-i64-eq sink-pos sink-len "exactly one reply")
    (tr.close t)
    (close-peer p)))

; Message 60 is PK_OK only while the userauth layer expects it: otherwise
; it is answered with UNIMPLEMENTED and never queued.
(define (pk-ok-hex) : String
  "3c0000000b7373682d65643235353139000000330000000b7373682d65643235353139000000200101010101010101010101010101010101010101010101010101010101010101")

(define (check-pk-ok-context) : unit
  (reset! 4096 4096)
  (let
    [p (new-peer)]
    [t (establish 64 (tr.key-policy 1024 4))]
    (peer-send! (&mut p) (pk-ok-hex))
    (release!)
    (set! t (expect t 0 0 "reply written"))
    (expect-sealed!
      (&mut p)
      "0300000000"
      "PK_OK outside a probe is UNIMPLEMENTED")
    (test.assert-i64-eq
      (tuple-ref (tr.inbound-queued (& t)) 0)
      0
      "rejected PK_OK is not queued")
    (tr.expect-pk-ok! (&mut t) true)
    (peer-send! (&mut p) (pk-ok-hex))
    (release!)
    (set! t (expect t 0 6 "PK_OK queued"))
    (expect-packet! (&mut t) 1 (pk-ok-hex) "PK_OK delivered at sequence 1")
    (test.assert-i64-eq sink-pos sink-len "no reply to an expected PK_OK")
    (test.assert-i64-eq
      (tr.configured-limits (& t)).read-chunk
      64
      "configured limits readable")
    (tr.close t)
    (close-peer p)))

; string(session ID) is appended only once the first exchange supplied it.
(define (check-session-string) : unit
  (reset! 4096 4096)
  (let
    [t (open-transport (limits (tr.key-policy 1024 4) 64))]
    (match (tr.append-session-id-string (& t) (fx.hex "aa"))
      [(NoSessionId b)
        (fx.assert-bytes
          (buf.as-bytes (& b))
          "aa"
          "unchanged before the first exchange")]
      [(SessionAppended _) (test.assert-true false "no session ID yet")])
    (tr.close t))
  (reset! 4096 4096)
  (let
    [t (establish 64 (tr.key-policy 1024 4))]
    (match (tr.append-session-id-string (& t) (fx.hex "aa"))
      [(SessionAppended b)
        (fx.assert-bytes
          (buf.as-bytes (& b))
          "aa 00000020 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
          "string(session ID) appended in order")]
      [(NoSessionId _)
        (test.assert-true false "session ID after establishment")])
    (tr.close t)))

; Peer DISCONNECT, an unknown message, and cancellation.
(define (check-control) : unit
  (reset! 4096 4096)
  (let
    [p (new-peer)]
    [t (establish 64 (tr.key-policy 1024 4))]
    (peer-send! (&mut p) "0200000003787878")
    (peer-send! (&mut p) "c801")
    (release!)
    (send-hex! (&mut t) (data-hex 0) "application before the reply")
    (set! t (expect t 0 0 "reply written"))
    (expect-sealed! (&mut p) (data-hex 0) "application packet")
    (expect-sealed!
      (&mut p)
      "0300000001"
      "UNIMPLEMENTED names rejected sequence 1")
    (peer-send! (&mut p) "010000000b00000003627965 00000000")
    (release!)
    (let
      [s (pump t 0 false)]
      [u s.transport]
      [e s.event]
      (test.assert-i64-eq (failure-code (& e)) 111 "peer DISCONNECT reason 11")
      (test.assert-i64-eq closes 1 "closed once")
      (tr.close u))
    (close-peer p))
  (reset! 4096 4096)
  (let
    [t (establish 64 (tr.key-policy 1024 4))]
    (set! canceled true)
    (let
      [s (pump t 0 false)]
      [u s.transport]
      [e s.event]
      (test.assert-i64-eq (failure-code (& e)) 5 "checkpoint cancels")
      (test.assert-i64-eq closes 1 "closed once")
      (tr.close u)))
  (reset! 4096 4096)
  (emit-text! "SSH-2.0-Peer_1\r\n")
  (set! peer-eof true)
  (release!)
  (let
    [s (pump (open-transport (limits (tr.key-policy 1024 4) 64)) 0 false)]
    [u s.transport]
    [e s.event]
    (test.assert-i64-eq (failure-code (& e)) 4 "EOF before KEXINIT truncates")
    (tr.close u)
    (test.assert-i64-eq closes 1 "closed once")))

(define (check-limits) : unit
  (let
    [l (limits (tr.key-policy 1024 4) 64)]
    (test.assert-true (tr.limits-valid? (& l)) "test limits")
    (test.assert-true
      (tr.limits-valid? (& (tr.default-limits)))
      "default limits")
    (set! l.control-packets 40)
    (test.assert-false
      (tr.limits-valid? (& l))
      "reserve must cover the control queue")
    (set! l.control-packets 4)
    (set! l.inbound-bytes 100)
    (test.assert-false
      (tr.limits-valid? (& l))
      "inbound queue holds a full packet")
    (reset! 1 1)
    (match (tr.start
      (tr.duplex 0 fake-read fake-write fake-close fake-check)
      fake-fill
      l)
      [(InvalidStart) unit]
      [(Started t)
        (test.assert-true false "invalid limits")
        (tr.close t)])
    (test.assert-i64-eq closes 1 "rejected stream closed")))

; A rekey whose session owner differs from the first session ID is refused.
(define (check-session-mismatch) : unit
  (reset! 4096 4096)
  (let
    [p (new-peer)]
    [t (establish 64 (tr.key-policy 1024 4))]
    (test.assert-true (tr.rekey! (&mut t)) "local rekey requested")
    (set! t (expect t 1 0 "KEXINIT written"))
    (let
      [offer (pt.ordinary false)]
      (peer-send-bytes! (&mut p) (buf.as-bytes (& offer))))
    (peer-send! (&mut p) (reply-hex))
    (release!)
    (let
      [s (pump t 1 false)]
      [u s.transport]
      [e s.event]
      (test.assert-i64-eq (event-code (& e)) 0 "waiting after the init")
      (set! t u))
    (let
      [s (pump (tr.kex-keys t (stub-keys-with 1 1)) 1 false)]
      [u s.transport]
      [e s.event]
      (test.assert-i64-eq (failure-code (& e)) 6 "foreign session ID rejected")
      (test.assert-i64-eq closes 1 "closed once")
      (tr.close u))
    (close-peer p)))

; One maximal CHANNEL_DATA payload: 1019 bytes fill a 1024-byte packet.
(define (max-payload) : buf.ByteBuf
  (let
    [b
      (wire.push-uint32 (wire.push-uint32 (wire.push-byte (buf.new) 94) 0) 1010)]
    (for [i (iterator.range 0 1010)]
      (set! b (buf.push b (cast (bit-and i 255) : u8))))
    b))

; Drive until idle, copying every delivered packet into out. Returns the
; transport; the count of delivered packets goes to the streamed global.
(define streamed : i64
  0)

(define (drain [t : tr.Transport] [out : (&mut buf.ByteBuf)]) : tr.Transport
  (let
    [s (tr.progress t)]
    [u s.transport]
    [e s.event]
    (match (event-code (& e))
      [1 (drain u out)]
      [6
        (match (tr.take-packet! (&mut u) out)
          [(Packet _) (set! streamed (+ streamed 1))]
          [(Empty) unit])
        (drain u out)]
      [0 u]
      [_
        (test.assert-true false "streaming event")
        u])))

; Rounds of k maximal packets in each direction. Peer-side sealing and
; opening run in rewound regions so only the transport can grow the arena.
(define (stream
  [t : tr.Transport]
  [p : (&mut Peer)]
  [data : (& bytes)]
  [rounds : i64]
  [k : i64]
  [out : (&mut buf.ByteBuf)]) : tr.Transport
  (for [_ (iterator.range 0 rounds)]
    (set! script-len 0)
    (set! script-pos 0)
    (set! sink-len 0)
    (set! sink-pos 0)
    (for [_ (iterator.range 0 k)]
      (let
        [m (arena.mark)]
        (peer-send-bytes! p data)
        (unsafe
          (tr.rewind-step! m))))
    (release!)
    (for [_ (iterator.range 0 k)]
      (test.assert-true
        (match (tr.send! (&mut t) data)
          [(Queued) true]
          [_ false])
        "streamed send queued"))
    (set! streamed 0)
    (set! t (drain t out))
    (test.assert-i64-eq streamed k "every streamed packet delivered")
    (test.assert-true
      (fx.bytes-eq? (buf.as-bytes out) data)
      "streamed payload intact")
    (for [_ (iterator.range 0 k)]
      (let
        [m (arena.mark)]
        [same : bool
          (let
            [got (client-sealed p)]
            (fx.bytes-eq? (buf.as-bytes (& got)) data))]
        (unsafe
          (tr.rewind-step! m))
        (test.assert-true same "peer opened streamed packet")))
    (test.assert-i64-eq sink-pos sink-len "client output consumed"))
  t)

; 10k maximal packets each way with a local rekey halfway; live arena bytes
; stay flat across each streaming half.
(define (check-streaming) : unit
  (reset! 4096 4096)
  (let
    [p (new-peer)]
    [t (establish 4096 (tr.key-policy 1024 4))]
    [data (max-payload)]
    [out (buf.with-capacity 1024)]
    (set! t (stream t (&mut p) (buf.as-bytes (& data)) 2 6 (&mut out)))
    (let
      [before : i64 (profile.alloc-live)]
      (set! t (stream t (&mut p) (buf.as-bytes (& data)) 833 6 (&mut out)))
      (test.assert-i64-eq
        (- (profile.alloc-live) before)
        0
        "flat arena before rekey"))
    (set! sink-len 0)
    (set! sink-pos 0)
    (set! script-len 0)
    (set! script-pos 0)
    (test.assert-true (tr.rekey! (&mut t)) "local rekey requested")
    (set! t (expect t 1 0 "KEXINIT written"))
    (test.assert-i64-eq
      (first-byte (& (client-sealed (&mut p))))
      20
      "streaming rekey KEXINIT")
    (let
      [offer (pt.ordinary false)]
      (peer-send-bytes! (&mut p) (buf.as-bytes (& offer))))
    (peer-send! (&mut p) (reply-hex))
    (peer-send! (&mut p) "15")
    (set! p (peer-rekey-seal p 1))
    (release!)
    (set! t (expect t 1 5 "streaming rekey done"))
    (set! t (expect t 1 0 "drained"))
    (test.assert-i64-eq (first-byte (& (client-sealed (&mut p)))) 30 "init")
    (test.assert-i64-eq (first-byte (& (client-sealed (&mut p)))) 21 "NEWKEYS")
    (set! p (peer-rekey-open p 1))
    (set! t (stream t (&mut p) (buf.as-bytes (& data)) 2 6 (&mut out)))
    (let
      [before : i64 (profile.alloc-live)]
      (set! t (stream t (&mut p) (buf.as-bytes (& data)) 833 6 (&mut out)))
      (test.assert-i64-eq
        (- (profile.alloc-live) before)
        0
        "flat arena after rekey"))
    (tr.close t)
    (close-peer p)))

(define (main) : i64
  (check-limits)
  (check-splits)
  (check-strict)
  (check-handoff)
  (check-peer-rekey)
  (check-soft-rekey)
  (check-hard-limit)
  (check-first-unknown)
  (check-pk-ok-context)
  (check-session-string)
  (check-control)
  (check-session-mismatch)
  (check-streaming)
  42)