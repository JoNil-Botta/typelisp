; Recorded curve25519-sha256 / ssh-ed25519 vectors for the authenticated
; client transport, over the engine's own transcript. Built by an independent
; Python reference (pyca/cryptography 50.0.2 X25519 and Ed25519, hashlib
; SHA-256) that encodes the RFC 5656 exchange hash and RFC 4253 section 7.2
; K1 itself, and first reproduces #7484's recorded ssh-ed25519 H and K1 A.
; Inputs, bytes written as inclusive ranges:
;   V_C  "SSH-2.0-TypeLisp_1" (ssh_proposal.identification without CRLF)
;   V_S  "SSH-2.0-OpenSSH_9.9" (as #7484)
;   I_C  ssh_proposal.encode with the cookie 16 x 0x11 (every fill byte is
;        0x11): initial lists, then the non-initial lists for the rekey
;   I_S  #7484's server KEXINIT (cookie 16 x 0x22); for the rekey the same
;        lists with KEX "curve25519-sha256" only and cookie 16 x 0x33
;   host Ed25519 seed 0x40..0x5f
;   client X25519 scalars 0x01..0x20 (#7484's, through x25519.test-key),
;        rekey 0x21..0x40; server X25519 scalars 0x60..0x7f, rekey 0x80..0x9f
;   The rekey keeps the first H as session ID.
; This module's main scripts the recorded reply against a fresh OS ephemeral:
; the reply must be refused before the trust callback runs, and the
; transport must fail closed and release its stream exactly once.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.string)
(import stdlib.io)
(import stdlib.crypto_random as random)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_x25519 as x25519)
(import stdlib.ssh_aes128_gcm as gcm)
(import stdlib.ssh_kex_exchange as kex)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_client_transport as client)
(import stdlib.tests.ssh_wire_core_api as fx)
(import stdlib.tests.ssh_transport_api as tx)
(import stdlib.tests.ssh_kex_exchange_api as kx)
(import stdlib.tests.crypto_aes_core_inline as vectors)

;: Client KEXINIT of the initial exchange.
(define (i-c) : String
  "141111111111111111111111111111111100000046637572766532353531392d7368613235362c6578742d696e666f2d632c6b65782d7374726963742d632c6b65782d7374726963742d632d763030406f70656e7373682e636f6d000000187373682d656432353531392c7273612d736861322d323536000000166165733132382d67636d406f70656e7373682e636f6d000000166165733132382d67636d406f70656e7373682e636f6d000000046e6f6e65000000046e6f6e65000000046e6f6e65000000046e6f6e6500000000000000000000000000")

;: Client KEXINIT of the rekey.
(define (i-c-rekey) : String
  "141111111111111111111111111111111100000011637572766532353531392d736861323536000000187373682d656432353531392c7273612d736861322d323536000000166165733132382d67636d406f70656e7373682e636f6d000000166165733132382d67636d406f70656e7373682e636f6d000000046e6f6e65000000046e6f6e65000000046e6f6e65000000046e6f6e6500000000000000000000000000")

;: Server KEXINIT of the rekey.
(define (i-s-rekey) : String
  "143333333333333333333333333333333300000011637572766532353531392d736861323536000000187273612d736861322d3235362c7373682d65643235353139000000166165733132382d67636d406f70656e7373682e636f6d000000166165733132382d67636d406f70656e7373682e636f6d0000000d686d61632d736861322d3235360000000d686d61632d736861322d323536000000046e6f6e65000000046e6f6e6500000000000000000000000000")

;: K_S, the canonical ssh-ed25519 host key blob.
(define (host-blob) : String
  "0000000b7373682d65643235353139000000202543b92ff1095511476adc8369db6ddc933665a11978dda1404ee1066ca9559d")

; Q_C of generation 0 (initial) or 1 (rekey).
(define (q-c [gen : i64]) : String
  (if (= gen 0)
    "07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c"
    "5869aff450549732cbaaed5e5df9b30a6da31cb0e5742bad5ad4a1a768f1a67b"))

; KEX_ECDH_REPLY of generation 0 or 1.
(define (reply [gen : i64]) : String
  (if (= gen 0)
    "1f000000330000000b7373682d65643235353139000000202543b92ff1095511476adc8369db6ddc933665a11978dda1404ee1066ca9559d00000020675dd574ed7789310b3d2e7681f3790b466c773b1521fecf36577958371ea52f000000530000000b7373682d65643235353139000000404de89bf693e8a30c471824e755a6076a7ca0eb07f2776c260bf97c11edee4a8f42504fa66bb49e0ec2a357f061dff9715e6ffc6a4245b1225dfe9676e9969e0c"
    "1f000000330000000b7373682d65643235353139000000202543b92ff1095511476adc8369db6ddc933665a11978dda1404ee1066ca9559d00000020493e82fc74464a59268817623d2053c5eb8e2cc4a988b4fee179ec6b010d531d000000530000000b7373682d656432353531390000004089be682ce68844552a0861d0285802b3ea9641a4c4c5f4fcf1d21e53a3385115937e40a4ff17c78fc3fbf223973b3c41dbe47849c3cfca349c3c00829d44620b"))

; Exchange hash H of generation 0 or 1; the first is the session ID.
(define (h [gen : i64]) : String
  (if (= gen 0)
    "2aaff5f8c58616f3b709827e38d00777eae0b4545b9fe21e2b4138c3a49a1586"
    "851f0289f4757868135b3f6fbe6ac11abca82580c38e604331d6f1c3e50e8641"))

; Client-to-server IV A and key C, or server-to-client IV B and key D.
(define (iv-hex [gen : i64] [c2s : bool]) : String
  (cond
    [(and (= gen 0) c2s) "310d264f65855b1816ebbef2"]
    [(= gen 0) "6099609354d55ac994627597"]
    [c2s "17c2a905a5573b896f8346c0"]
    [else "9a13726db368740d98e35a4c"]))

(define (key-hex [gen : i64] [c2s : bool]) : String
  (cond
    [(and (= gen 0) c2s) "436170eb054246d265f71bfc490b08ec"]
    [(= gen 0) "974dbc1946897fd29d0147ec1a09590c"]
    [c2s "db34fe60eaea84bfe0f8d9a59e4c7252"]
    [else "b671e9b9909f6b51fca44e7233be6dd0"]))

; Trust callback: how often it ran, its answer, and whether it saw the
; recorded ssh-ed25519 host key.
(define asked : i64
  0)
(define trusting : bool
  true)
(define saw-host : bool
  false)

(define (reset-trust! [answer : bool]) : unit
  (set! asked 0)
  (set! trusting answer)
  (set! saw-host false))

(define (same? [a : (& bytes)] [b : (& bytes)]) : bool
  (and
    (= (buf.bytes-length a) (buf.bytes-length b))
    (all? [i (iterator.range 0 (buf.bytes-length a))]
      (= (buf.bytes-ref a i) (buf.bytes-ref b i)))))

(define (record-trust [_context : i64] [c : (& c kex.HostCandidate)]) : bool
  (set! asked (+ asked 1))
  (let
    [expected (fx.hex (host-blob))]
    [endpoint (kex.candidate-identity c)]
    (set!
      saw-host
      (and
        (match (kex.candidate-algorithm c)
          [(Ed25519) true]
          [_ false])
        (string.eq (& endpoint.host) "requested.example")
        (= endpoint.port 2222)
        (same? (kex.candidate-blob c) (buf.as-bytes (& expected))))))
  trusting)

(define (trust-of) : client.Trust
  (client.trust 0 record-trust))

; Every fill byte is 0x11, so each KEXINIT cookie is the recorded one.
(define (fixed-fill [out : (&mut out bytes)]) : random.ResultFillRandom
  (for [i (iterator.range 0 (buf.bytes-mut-length out))]
    (buf.bytes-set! out i (cast 17 : u8)))
  (random.OkFillRandom))

(define (open-transport) : tr.Transport
  (match (tr.start
    (tr.duplex 0 tx.fake-read tx.fake-write tx.fake-close tx.fake-check)
    fixed-fill
    (tx.limits (tx.peer-policy) 4096))
    [(Started t) t]
    [(InvalidStart) (io.panic "transport start")]))

; The server identification, its KEXINIT, the given reply and NEWKEYS.
(define (script-exchange! [reply-hex : String]) : unit
  (tx.emit-text! "SSH-2.0-OpenSSH_9.9\r\n")
  (tx.emit-clear! (kx.i-s))
  (tx.emit-clear! reply-hex)
  (tx.emit-clear! "15"))

; Progress until an event other than Busy.
(define (drive [t : tr.Transport] [x : client.Exchanger]) : client.Stepped
  (let
    [n : i64 0]
    (while true
      (set! n (+ n 1))
      (test.assert-true (< n 10000) "bounded drive")
      (let
        [s (client.progress t x)]
        [u s.transport]
        [k s.exchanger]
        [e s.event]
        (match e
          [(Busy)
            (set! t u)
            (set! x k)]
          [_ (return (client.Stepped u k e))]))))
  (io.panic "unreachable"))

; The client's identification, exact KEXINIT and KEX_ECDH_INIT, whose Q_C
; is the recorded one when fixed, and NEWKEYS when newkeys.
(define (check-client-exchange! [fixed : bool] [newkeys : bool]) : unit
  (let
    [id (tx.client-ident)]
    [kexinit (tx.client-clear)]
    [init (tx.client-clear)]
    (fx.assert-text
      (buf.as-bytes (& id))
      "SSH-2.0-TypeLisp_1\r\n"
      "client identification")
    (fx.assert-bytes (buf.as-bytes (& kexinit)) (i-c) "client KEXINIT is I_C")
    (test.assert-i64-eq (buf.len (& init)) 37 "KEX_ECDH_INIT length")
    (test.assert-i64-eq (tx.first-byte (& init)) 30 "KEX_ECDH_INIT")
    (when
      fixed
      (let
        [want (fx.hex (q-c 0))]
        (test.assert-true
          (same?
            (buf.bytes-slice-view (buf.as-bytes (& init)) 5 32)
            (buf.as-bytes (& want)))
          "recorded Q_C")))
    (when
      newkeys
      (test.assert-i64-eq
        (tx.first-byte (& (tx.client-clear)))
        21
        "client NEWKEYS"))))

(define (material [gen : i64] [c2s : bool]) : gcm.SshKeyMaterial
  (let
    [raw : buf.ByteBuf (fx.hex (iv-hex gen c2s))]
    (match (secret.bytes-from-bytes (buf.as-bytes (& raw)) (buf.len (& raw)))
      [(SecretBytesOk nonce)
        (gcm.SshKeyMaterial
          (vectors.fixed-hex (secret.Secret16) (key-hex gen c2s))
          nonce)]
      [_ (io.panic "IV vector")])))

; The scripted server under the recorded initial keys.
(define (vector-peer) : tx.Peer
  (match (gcm.new-seal
    (gcm.ServerSeal (gcm.ServerToClient (material 0 false)))
    (cast 0 : u32)
    (tx.peer-policy)
    (& (tx.wire-limits)))
    [(SealStateOk s)
      (match (gcm.new-open
        (gcm.ServerOpen (gcm.ClientToServer (material 0 true)))
        (cast 0 : u32)
        (tx.peer-policy)
        (& (tx.wire-limits)))
        [(OpenStateOk o) (tx.Peer s o)]
        [(InvalidOpenState)
          (gcm.close-seal s)
          (io.panic "peer open")])]
    [(InvalidSealState) (io.panic "peer seal")]))

; Switch the server's send direction to the rekey keys after its NEWKEYS.
(define (peer-rekey-seal [p : tx.Peer]) : tx.Peer
  (match (gcm.rekey-seal
    (gcm.SealHandoff
      p.seal
      (gcm.ServerSeal (gcm.ServerToClient (material 1 false))))
    (cast 0 : u32)
    (tx.peer-policy)
    (& (tx.wire-limits)))
    [(SealStateOk s) (tx.Peer s p.open)]
    [(InvalidSealState)
      (gcm.close-open p.open)
      (io.panic "peer rekey seal")]))

; Switch the server's receive direction after the client's NEWKEYS.
(define (peer-rekey-open [p : tx.Peer]) : tx.Peer
  (match (gcm.rekey-open
    (gcm.OpenHandoff
      p.open
      (gcm.ServerOpen (gcm.ClientToServer (material 1 true))))
    (cast 0 : u32)
    (tx.peer-policy)
    (& (tx.wire-limits)))
    [(OpenStateOk o) (tx.Peer p.seal o)]
    [(InvalidOpenState)
      (gcm.close-seal p.seal)
      (io.panic "peer rekey open")]))

(define (refusal-code [r : (& client.Refusal)]) : i64
  (match r
    [(NotRefused) 0]
    [(Exchange e) (+ 100 (kx.error-code e))]
    [(Untrusted) 1]
    [(HostChanged) 2]
    [(EphemeralFailed) 3]
    [(OutOfOrder) 4]))

; A fresh OS ephemeral cannot match the recorded reply: the signature check
; refuses it before trust, the transport fails and closes the stream once,
; and no NEWKEYS or later packet is written.
(define (check-rejected-before-trust) : unit
  (tx.reset! 4096 4096)
  (reset-trust! true)
  (script-exchange! (reply 0))
  (tx.release!)
  (let
    [s
      (drive
        (open-transport)
        (client.exchanger (kx.identity) (trust-of) x25519.generate))]
    [t s.transport]
    [x s.exchanger]
    (test.assert-i64-eq (tx.failure-code (& s.event)) 6 "keys rejected")
    (test.assert-i64-eq
      (refusal-code (client.refusal (& x)))
      112
      "host signature refused")
    (test.assert-i64-eq asked 0 "trust not asked")
    (test.assert-i64-eq tx.closes 1 "closed once")
    (check-client-exchange! false false)
    (test.assert-i64-eq tx.sink-pos tx.sink-len "nothing after KEX_ECDH_INIT")
    (let
      [again (drive t x)]
      (test.assert-i64-eq
        (tx.failure-code (& again.event))
        6
        "poisoned transport")
      (test.assert-i64-eq tx.closes 1 "still closed once")
      (client.close-stepped again))))

(define (main) : i64
  (check-rejected-before-trust)
  42)