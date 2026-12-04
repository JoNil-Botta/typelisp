;# Deterministic RFC 4253 / OpenSSH strict KEX and RFC 8308 transcript witnesses.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.io)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_proposal as proposal)
(import stdlib.ssh_transport_policy as policy)
(import stdlib.ssh_extensions as ext)
(import stdlib.tests.ssh_wire_core_api as fx)

(define (cookie) : buf.ByteBuf
  (fx.hex "29e84a7d0153b6cd90ff18a336758d42"))

(define (start [cookie-bytes : (& bytes)] [lim : wire.SshWireLimits]) : policy.Start
  (let
    [r (wire.ident-reader-new lim true)]
    [banner "maintenance\r\n"]
    [id "SSH-2.0-OpenSSH_9.9p2 build  7\r\n"]
    (match (wire.ident-reader-next! (&mut r) (buf.str-as-bytes (& banner)))
      [(SshIdentBanner _) unit]
      [_ (io.panic "banner")])
    (match (wire.ident-reader-next! (&mut r) (buf.str-as-bytes (& id)))
      [(SshIdentComplete _) unit]
      [_ (io.panic "ident")])
    (policy.start (& r) cookie-bytes lim)))

(define (client) : policy.Client
  (let
    [c (cookie)]
    (match (start (buf.as-bytes (& c)) (wire.default-limits))
      [(Ready s) s]
      [_ (io.panic "start")])))

(define (field [out : buf.ByteBuf] [name : String]) : buf.ByteBuf
  (wire.push-string out (buf.str-as-bytes (& name))))

; Build peer offers independently of the proposal encoder, with disjoint MACs
; and unsupported legacy algorithms in higher peer-preference positions.
(define (offer
  [methods : String]
  [hosts : String]
  [guess : i64]
  [override-index : i64]
  [override : String]) : buf.ByteBuf
  (let
    [b (fx.hex "14 a267bb02ad93c5432ada02f406b2ef19")]
    (set! b (field b methods))
    (set! b (field b hosts))
    (for [i (iterator.range 2 10)]
      (if (= i override-index)
        (set! b (wire.push-string b (buf.str-as-bytes (& override))))
        (set!
          b
          (field
            b
            (cond
              [(< i 4) "aes128-ctr,aes128-gcm@openssh.com"]
              [(< i 6) "hmac-sha2-256"]
              [(< i 8) "zlib,none"]
              [else ""])))))
    (wire.push-uint32 (wire.push-byte b guess) 0)))

(define (ordinary [ext-info : bool]) : buf.ByteBuf
  (offer
    (if ext-info
      "curve25519-sha256,kex-strict-s-v00@openssh.com,ext-info-s"
      "curve25519-sha256,kex-strict-s")
    "rsa-sha2-256,ssh-ed25519"
    0
    -1
    ""))

(define (recv
  [s : (&mut policy.Client)]
  [raw : (& bytes)]
  [seq : i64]
  [wrap : bool]) : policy.Action
  (let
    [ctx (policy.context s false)]
    [lim (wire.default-limits)]
    (policy.received! s (codec.decode raw (& ctx) (& lim)) raw seq wrap)))

(define (recv-hex [s : (&mut policy.Client)] [hex : String]) : policy.Action
  (let
    [b (fx.hex hex)]
    (recv s (buf.as-bytes (& b)) 1 false)))

(define (is-rejected? [a : policy.Action]) : bool
  (match a
    [(Rejected) true]
    [_ false]))

(define (send-hex [s : (&mut policy.Client)] [hex : String]) : policy.Action
  (let
    [b (fx.hex hex)]
    [ctx (codec.Context true true false false false)]
    [lim (wire.default-limits)]
    (match (codec.decode (buf.as-bytes (& b)) (& ctx) (& lim))
      [(Frame m) (policy.sent! s (& m))]
      [_ (io.panic "outbound fixture")])))

(define (selected-ed? [a : policy.Action]) : bool
  (match a
    [(Selected suite)
      (match (policy.host-key (& suite))
        [(Ed25519) true]
        [_ false])]
    [_ false]))

(define (server-bytes [s : (& s policy.Client)]) : (& s bytes)
  (let
    [t (policy.transcript s)]
    (buf.as-bytes (& t.server-kex))))

(define (select-ordinary! [s : (&mut policy.Client)] [ext-info : bool]) : unit
  (let
    [peer (ordinary ext-info)]
    (test.assert-true
      (selected-ed? (recv s (buf.as-bytes (& peer)) 0 false))
      "local host-key preference")
    (test.assert-true
      (fx.bytes-eq? (server-bytes s) (buf.as-bytes (& peer)))
      "original peer KEXINIT including cookie and list order")))

(define (send-init! [s : (&mut policy.Client)]) : unit
  (test.assert-true
    (match (send-hex s "1e0000000101")
      [(Continue) true]
      [_ false])
    "send method init"))

(define (verify-reply! [s : (&mut policy.Client)]) : unit
  (test.assert-true
    (match (recv-hex s "1f000000010200000001030000000104")
      [(VerifyReply) true]
      [_ false])
    "verify method reply"))

(define (receive-keys! [s : (&mut policy.Client)]) : unit
  (test.assert-true
    (match (recv-hex s "15")
      [(ResetReceive) true]
      [_ false])
    "reset receive now"))

(define (send-keys! [s : (&mut policy.Client)] [announce : bool]) : unit
  (match (send-hex s "15")
    [(ResetSendAndSendClientExtension)
      (test.assert-true announce "advertised ext-info-s")
      (match (policy.take-client-extension! s)
        [(Payload b)
          (fx.assert-bytes
            (buf.as-bytes (& b))
            "07000000010000001c6578742d696e666f2d696e2d61757468406f70656e7373682e636f6d0000000130"
            "OpenSSH client extension version 0")]
        [_ (io.panic "missing client extension")])]
    [(ResetSend) (test.assert-true (not announce) "no announcement")]
    [_ (io.panic "send NEWKEYS")])
  (match (policy.take-client-extension! s)
    [(EncodeError _) unit]
    [_ (io.panic "repeated announcement")]))

(define (establish! [s : (&mut policy.Client)] [ext-info : bool]) : unit
  (select-ordinary! s ext-info)
  (send-init! s)
  (verify-reply! s)
  (send-keys! s ext-info)
  (receive-keys! s))

(define (check-proposal) : unit
  (let
    [s (client)]
    [t (policy.transcript (& s))]
    [id (proposal.identification)]
    (fx.assert-text
      (buf.as-bytes (& id))
      "SSH-2.0-TypeLisp_1\r\n"
      "wire identification")
    (fx.assert-text
      (buf.as-bytes (& t.client-id))
      "SSH-2.0-TypeLisp_1"
      "client V_C")
    (fx.assert-text
      (buf.as-bytes (& t.server-id))
      "SSH-2.0-OpenSSH_9.9p2 build  7"
      "unmodified V_S")
    (fx.assert-bytes
      (buf.as-bytes (& t.client-kex))
      "1429e84a7d0153b6cd90ff18a336758d4200000046637572766532353531392d7368613235362c6578742d696e666f2d632c6b65782d7374726963742d632c6b65782d7374726963742d632d763030406f70656e7373682e636f6d000000187373682d656432353531392c7273612d736861322d323536000000166165733132382d67636d406f70656e7373682e636f6d000000166165733132382d67636d406f70656e7373682e636f6d000000046e6f6e65000000046e6f6e65000000046e6f6e65000000046e6f6e6500000000000000000000000000"
      "exact I_C"))
  (for [i (iterator.range 0 34)]
    (unless
      (= i 16)
      (let
        [b (buf.from-array (__tl_make-array u8 i))]
        (match (start (buf.as-bytes (& b)) (wire.default-limits))
          [(InvalidStart) unit]
          [_ (io.panic "cookie width")])))))

(define (check-intersections) : unit
  (for [i (iterator.range 0 7)]
    (let
      [s (client)]
      [raw
        (offer
          (cond
            [(= i 0) "curve25519-sha256"]
            [(= i 1) "ext-info-s,kex-strict-s"]
            [(= i 2) "curve25519-sha256,ext-info-c,kex-strict-s"]
            [(= i 3)
              "curve25519-sha256,kex-strict-s,kex-strict-c-v00@openssh.com"]
            [(= i 4) "curve25519-sha256,kex-strict-s,curve25519-sha256"]
            [else "curve25519-sha256,kex-strict-s"])
          (if (= i 5)
            "ssh-rsa"
            (if (= i 6)
              "ssh-ed25519,ssh-ed25519"
              "ssh-ed25519"))
          0
          -1
          "")]
      (test.assert-true
        (is-rejected? (recv (&mut s) (buf.as-bytes (& raw)) 0 false))
        "downgrade or wrong role")))
  (for [i (iterator.range 2 10)]
    (let
      [s (client)]
      [raw
        (offer
          "curve25519-sha256,kex-strict-s"
          "ssh-ed25519"
          0
          i
          (cond
            [(< i 4) "none,aes128-ctr"]
            [(and (>= i 6) (< i 8)) "zlib"]
            [else "a,a"]))]
      (test.assert-true
        (is-rejected? (recv (&mut s) (buf.as-bytes (& raw)) 0 false))
        "directional or duplicate list")))
  (let
    [s (client)]
    [raw
      (offer
        "diffie-hellman-group1-sha1,curve25519-sha256,kex-strict-s"
        "ssh-rsa,rsa-sha2-256"
        0
        -1
        "")]
    (match (recv (&mut s) (buf.as-bytes (& raw)) 0 false)
      [(Selected suite)
        (test.assert-true
          (match (policy.host-key (& suite))
            [(RsaSha256) true]
            [_ false])
          "RSA SHA-2 fallback")]
      [_ (io.panic "RSA selection")])))

(define (check-guess) : unit
  (for [i (iterator.range 0 4)]
    (let
      [s (client)]
      [raw
        (offer
          (if (< i 2)
            "curve25519-sha256,kex-strict-s"
            "kex-strict-s,curve25519-sha256")
          (if (= (% i 2) 0)
            "ssh-ed25519,rsa-sha2-256"
            "rsa-sha2-256,ssh-ed25519")
          255
          -1
          "")]
      (test.assert-true
        (selected-ed? (recv (&mut s) (buf.as-bytes (& raw)) 0 false))
        "guess negotiation")
      (test.assert-true
        (fx.bytes-eq? (buf.as-bytes (& raw)) (server-bytes (& s)))
        "noncanonical true is hashed verbatim")
      (test.assert-true
        (= (!= i 0) (policy.discard-next? (& s)))
        "literal first KEX and host")
      (send-init! (&mut s))
      (when
        (!= i 0)
        (match (recv-hex (&mut s) "14ff")
          [(DiscardedGuess) unit]
          [_ (io.panic "unchecked payload discard")]))
      (verify-reply! (&mut s))
      (test.assert-true
        (is-rejected? (recv-hex (&mut s) "1f000000000000000000000000"))
        "duplicate reply")))
  (for [term (iterator.range 0 2)]
    (let
      [s (client)]
      [b (offer "kex-strict-s,curve25519-sha256" "ssh-ed25519" 1 -1 "")]
      (test.assert-true
        (selected-ed? (recv (&mut s) (buf.as-bytes (& b)) 0 false))
        "guess pending")
      (match (policy.end-input! (&mut s) (= term 1))
        [(Timeout) (test.assert-true (= term 1) "timeout")]
        [(Truncated) (test.assert-true (= term 0) "EOF")]
        [_ (io.panic "input ended")]))))

(define (check-strict) : unit
  (for [i (iterator.range 0 11)]
    (let
      [s (client)]
      [peer (ordinary false)]
      (cond
        [(< i 2)
          (test.assert-true
            (is-rejected? (recv (&mut s) (buf.as-bytes (& peer)) i (= i 0)))
            "initial sequence or wrap")]
        [(< i 5)
          (test.assert-true
            (is-rejected?
              (recv-hex
                (&mut s)
                (cond
                  [(= i 2) "0200000000"]
                  [(= i 3) "04000000000000000000"]
                  [else "0300000000"])))
            "extra initial packet")]
        [else
          (select-ordinary! (&mut s) false)
          (cond
            [(= i 5)
              (test.assert-true
                (is-rejected? (recv (&mut s) (buf.as-bytes (& peer)) 1 false))
                "duplicate KEXINIT")]
            [(= i 6)
              (test.assert-true
                (is-rejected? (recv-hex (&mut s) "15"))
                "early NEWKEYS")]
            [(= i 7)
              (test.assert-true
                (is-rejected? (recv-hex (&mut s) "1e00000000"))
                "reversed method")]
            [(= i 8)
              (test.assert-true
                (is-rejected? (recv-hex (&mut s) "1f000000000000000000000000"))
                "reply before init")]
            [(= i 9)
              (send-init! (&mut s))
              (test.assert-true
                (is-rejected? (send-hex (&mut s) "1e00000000"))
                "duplicate init")]
            [else
              (send-init! (&mut s))
              (verify-reply! (&mut s))
              (receive-keys! (&mut s))
              (test.assert-true
                (is-rejected? (recv-hex (&mut s) "15"))
                "duplicate NEWKEYS")])])
      (test.assert-true
        (is-rejected? (recv (&mut s) (buf.as-bytes (& peer)) 0 false))
        "terminal policy failure"))))

(define (check-splits) : unit
  (let
    [peer (offer "kex-strict-s,curve25519-sha256" "ssh-ed25519" 1 -1 "")]
    [bad (fx.hex "14ff")]
    [frame (fx.clear-packet (buf.as-bytes (& bad)))]
    [v (buf.as-bytes (& frame))]
    [n (buf.bytes-length v)]
    (for [split (iterator.range 0 (+ n 1))]
      (let
        [s (client)]
        [reader
          (wire.packet-reader-new (wire.default-limits) (wire.SshFrameClear))]
        [empty (buf.new)]
        (test.assert-true
          (selected-ed? (recv (&mut s) (buf.as-bytes (& peer)) 0 false))
          "peer guess")
        (let
          [ctx (policy.context (& s) false)]
          [step
            (codec.next-clear!
              (&mut reader)
              (buf.bytes-slice-view v 0 split)
              (& ctx))]
          (if (< split n)
            (begin
              (match (policy.received-step!
                (&mut s)
                step
                (buf.as-bytes (& empty))
                false)
                [(NeedMore) unit]
                [_ (io.panic "fragment consumed guess")])
              (let
                [last
                  (codec.next-clear!
                    (&mut reader)
                    (buf.bytes-slice-view v split (- n split))
                    (& ctx))]
                (match (policy.received-step!
                  (&mut s)
                  last
                  (wire.packet-reader-payload (& reader))
                  false)
                  [(DiscardedGuess) unit]
                  [_ (io.panic "split guess")])))
            (match (policy.received-step!
              (&mut s)
              step
              (wire.packet-reader-payload (& reader))
              false)
              [(DiscardedGuess) unit]
              [_ (io.panic "whole guess")])))
        (test.assert-true
          (is-rejected? (recv-hex (&mut s) "14ff"))
          "only one complete packet skipped")))))

(define (ext-field [out : buf.ByteBuf] [name : String] [data : (& bytes)]) : buf.ByteBuf
  (wire.push-string (field out name) data))

(define (sig-packet [algorithms : String]) : buf.ByteBuf
  (let
    [binary (fx.hex "ff0080")]
    [b (fx.hex "0700000002")]
    (set! b (ext-field b "unknown@example.org" (buf.as-bytes (& binary))))
    (ext-field b "server-sig-algs" (buf.str-as-bytes (& algorithms)))))

(define (request! [s : (&mut policy.Client)]) : unit
  (match (send-hex
    s
    "3200000001750000000e7373682d636f6e6e656374696f6e000000046e6f6e65")
    [(Continue) unit]
    [_ (io.panic "auth request")]))

(define (check-snapshots) : unit
  (for [i (iterator.range 0 2)]
    (let
      [s (client)]
      [names
        (if (= i 0)
          "rsa-sha2-256,ssh-ed25519"
          "ssh-ed25519,rsa-sha2-256")]
      [b
        (sig-packet
          (if (= i 0)
            "rsa-sha2-256,ssh-ed25519"
            "ssh-ed25519,rsa-sha2-256"))]
      (establish! (&mut s) true)
      (match (recv (&mut s) (buf.as-bytes (& b)) 3 false)
        [(SnapshotChanged g) (test.assert-i64-eq g 1 "first snapshot")]
        [_ (io.panic "initial EXT_INFO")])
      (let
        [snap (policy.extensions (& s))]
        (test.assert-true
          (and
            snap.present
            snap.ed25519
            snap.rsa-sha2-256
            (not snap.rsa-sha2-512))
          "order-independent membership")
        (fx.assert-text
          (buf.as-bytes (& snap.raw))
          names
          "ordered server-sig-algs"))
      (request! (&mut s))
      (match (recv-hex (&mut s) "0700000000")
        [(SnapshotChanged g) (test.assert-i64-eq g 2 "replacement")]
        [_ (io.panic "wide slot")])
      (let
        [snap (policy.extensions (& s))]
        (test.assert-true
          (and
            (= snap.generation 2)
            (not snap.present)
            (not snap.ed25519)
            (= (buf.len (& snap.raw)) 0))
          "omission clears"))
      (match (recv-hex (&mut s) "330000000000")
        [(Continue) unit]
        [_ (io.panic "widened replacement before auth failure")])
      (test.assert-true
        (is-rejected? (recv-hex (&mut s) "0700000000"))
        "third snapshot")))
  (for [i (iterator.range 0 2)]
    (let
      [s (client)]
      (establish! (&mut s) false)
      (match (recv-hex (&mut s) "060000000c7373682d7573657261757468")
        [(Continue) unit]
        [_ (io.panic "service accept")])
      (request! (&mut s))
      (match (recv-hex (&mut s) "0700000000")
        [(SnapshotChanged _) unit]
        [_ (io.panic "RFC secondary slot alone")])
      (if (= i 0)
        (match (recv-hex (&mut s) "34")
          [(Continue) unit]
          [_ (io.panic "RFC adjacent success")])
        (test.assert-true
          (is-rejected? (recv-hex (&mut s) "330000000000"))
          "RFC next packet must be success"))))
  (for [i (iterator.range 0 4)]
    (let
      [s (client)]
      [bad (sig-packet "rsa-sha2-256,,ssh-ed25519")]
      (when (> i 0) (establish! (&mut s) true))
      (let
        [action
          (cond
            [(= i 0) (recv-hex (&mut s) "0700000000")]
            [(= i 1)
              (recv-hex
                (&mut s)
                "070000000200000001780000000100000000017800000000")]
            [(= i 2) (recv (&mut s) (buf.as-bytes (& bad)) 1 false)]
            [else (recv-hex (&mut s) "07ffffffff")])]
        (test.assert-true
          (is-rejected? action)
          "early, duplicate, malformed list or impossible count")))))

(define (check-rekey) : unit
  (let
    [s (client)]
    [c (fx.hex "bbc981962d28d2a360915aff37788357")]
    [peer
      (offer "curve25519-sha256,kex-strict-c,ext-info-s" "ssh-ed25519" 0 -1 "")]
    (establish! (&mut s) true)
    (test.assert-true
      (policy.begin-rekey! (&mut s) (buf.as-bytes (& c)))
      "begin rekey")
    (test.assert-true
      (selected-ed? (recv (&mut s) (buf.as-bytes (& peer)) 777 true))
      "ignore rekey markers and earlier wrap")
    (send-init! (&mut s))
    (verify-reply! (&mut s))
    (receive-keys! (&mut s))
    (send-keys! (&mut s) false)
    (test.assert-true
      (is-rejected? (recv-hex (&mut s) "0700000000"))
      "no new initial slot on rekey")))

(define (check-full-payload) : unit
  (let
    [lim (wire.default-limits)]
    (test.assert-i64-eq
      (ext.retained-budget (& lim))
      (* 2 lim.max-packet-length)
      "checked retention budget")
    (for [known (iterator.range 0 2)]
      (let
        [s (client)]
        [prefix
          (field
            (fx.hex "0700000001")
            (if (= known 1)
              "server-sig-algs"
              "ignored@example.org"))]
        [n (- (- lim.max-packet-length (buf.len (& prefix))) 4)]
        [value (buf.from-array (__tl_make-array u8 n))]
        (when
          (= known 1)
          ;; Distinct seven-digit names, shortened in the final group. Exceeds
          ;; the normal KEX name-list count and byte caps.
          (for [i (iterator.range 0 n)]
            (set!
              (array-ref value.slots i)
              (if (and (= (% i 8) 7) (< (+ i 1) n))
                (cast 44 : u8)
                (cast (+ 65 (bit-and 15 (shr (/ i 8) (* (% i 8) 4)))) : u8)))))
        (let
          [packet (wire.push-string prefix (buf.as-bytes (& value)))]
          (establish! (&mut s) false)
          (match (recv (&mut s) (buf.as-bytes (& packet)) 1 false)
            [(SnapshotChanged _) unit]
            [_ (io.panic "maximum legal extension payload")])
          (let
            [snapshot (policy.extensions (& s))]
            (test.assert-true
              (= snapshot.present (= known 1))
              "present at packet cap")
            (if (= known 1)
              (test.assert-true
                (fx.bytes-eq?
                  (buf.as-bytes (& snapshot.raw))
                  (buf.as-bytes (& value)))
                "retain full recognized value")
              (test.assert-i64-eq
                (buf.len (& snapshot.raw))
                0
                "binary unknown value skipped"))))))))

(define (check-permutations) : unit
  (for [k (iterator.range 0 6)]
    (for [h (iterator.range 0 6)]
      (let
        [s (client)]
        [peer
          (offer
            (cond
              [(= k 0) "curve25519-sha256,kex-strict-s,ext-info-s"]
              [(= k 1) "curve25519-sha256,ext-info-s,kex-strict-s"]
              [(= k 2) "kex-strict-s,curve25519-sha256,ext-info-s"]
              [(= k 3) "kex-strict-s,ext-info-s,curve25519-sha256"]
              [(= k 4) "ext-info-s,curve25519-sha256,kex-strict-s"]
              [else "ext-info-s,kex-strict-s,curve25519-sha256"])
            (cond
              [(= h 0) "ssh-ed25519,rsa-sha2-256,ssh-rsa"]
              [(= h 1) "ssh-ed25519,ssh-rsa,rsa-sha2-256"]
              [(= h 2) "rsa-sha2-256,ssh-ed25519,ssh-rsa"]
              [(= h 3) "rsa-sha2-256,ssh-rsa,ssh-ed25519"]
              [(= h 4) "ssh-rsa,ssh-ed25519,rsa-sha2-256"]
              [else "ssh-rsa,rsa-sha2-256,ssh-ed25519"])
            1
            -1
            "")]
        (test.assert-true
          (selected-ed? (recv (&mut s) (buf.as-bytes (& peer)) 0 false))
          "peer ordering never selects weak suite")
        (test.assert-true
          (= (policy.discard-next? (& s)) (or (>= k 2) (>= h 2)))
          "guess uses literal first entries")))))

(define (check-directional-boundaries) : unit
  (let
    [s (client)]
    [empty (buf.new)]
    (select-ordinary! (&mut s) false)
    (send-init! (&mut s))
    (test.assert-true
      (is-rejected?
        (policy.received!
          (&mut s)
          (codec.Frame
            (codec.EcdhReply
              (wire.SshSpan 0 0)
              (wire.SshSpan 0 0)
              (wire.SshSpan 0 0)))
          (buf.as-bytes (& empty))
          1
          true))
      "wrap before initial receive reset"))
  (let
    [s (client)]
    [c (cookie)]
    [k (ordinary false)]
    (select-ordinary! (&mut s) false)
    (send-init! (&mut s))
    (verify-reply! (&mut s))
    (receive-keys! (&mut s))
    (match (recv-hex (&mut s) "0200000000")
      [(Continue) unit]
      [_ (io.panic "peer crossed NEWKEYS")])
    (send-keys! (&mut s) false)
    (test.assert-true
      (policy.begin-rekey! (&mut s) (buf.as-bytes (& c)))
      "local rekey")
    (match (recv-hex (&mut s) "0600000003737368")
      [(Continue) unit]
      [_ (io.panic "in-flight service packet")])
    (test.assert-true
      (selected-ed? (recv (&mut s) (buf.as-bytes (& k)) 3 false))
      "peer rekey")
    (match (recv-hex (&mut s) "0300000000")
      [(Continue) unit]
      [_ (io.panic "generic transport during rekey")])
    (test.assert-true
      (is-rejected? (recv-hex (&mut s) "0600000003737368"))
      "service packet after peer KEXINIT"))
  (let
    [s (client)]
    (select-ordinary! (&mut s) true)
    (send-init! (&mut s))
    (verify-reply! (&mut s))
    (match (send-hex (&mut s) "15")
      [(ResetSendAndSendClientExtension) unit]
      [_ (io.panic "announcement owed")])
    (test.assert-true
      (is-rejected? (send-hex (&mut s) "0200000000"))
      "mandatory next send slot"))
  (let
    [s (client)]
    (establish! (&mut s) false)
    (test.assert-true
      (is-rejected? (send-hex (&mut s) "15"))
      "duplicate sent NEWKEYS")))

(define (check-crossing-extensions) : unit
  (for [mode (iterator.range 0 5)]
    (let
      [s (client)]
      [c (cookie)]
      [k (ordinary false)]
      (establish! (&mut s) true)
      (when
        (>= mode 2)
        (match (recv-hex (&mut s) "0700000000")
          [(SnapshotChanged _) unit]
          [_ (io.panic "first generation")])
        (request! (&mut s)))
      (test.assert-true
        (policy.begin-rekey! (&mut s) (buf.as-bytes (& c)))
        "local KEXINIT")
      (when
        (= mode 1)
        (match (recv-hex (&mut s) "0200000000")
          [(Continue) unit]
          [_ (io.panic "consume first slot")]))
      (when
        (>= mode 3)
        (test.assert-true
          (selected-ed? (recv (&mut s) (buf.as-bytes (& k)) 9 false))
          "peer KEXINIT")
        (when
          (= mode 4)
          (send-init! (&mut s))
          (verify-reply! (&mut s))
          (receive-keys! (&mut s))))
      (let
        [eligible (and (!= mode 1) (!= mode 3))]
        [ctx (policy.context (& s) false)]
        (test.assert-true (= ctx.ext-info eligible) "directional decode slot")
        ;; Exercise dispatch independently, including a frame decoded with a
        ;; more permissive context than the current connection permits.
        (set! ctx.ext-info true)
        (let
          [b (fx.hex "0700000000")]
          [raw (buf.as-bytes (& b))]
          (match (policy.received!
            (&mut s)
            (codec.decode raw (& ctx) (& (wire.default-limits)))
            raw
            10
            false)
            [(SnapshotChanged g)
              (test.assert-true
                (and
                  eligible
                  (=
                    g
                    (if (= mode 0)
                      1
                      2)))
                "crossing generation")]
            [(Rejected) (test.assert-true (not eligible) "closed receive slot")]
            [_ (io.panic "crossing EXT_INFO")]))))))

(define (check-unknown-rekey) : unit
  (let
    [s (client)]
    [c (cookie)]
    [k (ordinary false)]
    (test.assert-true
      (is-rejected? (recv-hex (&mut s) "13"))
      "strict initial unknown")
    (set! s (client))
    (establish! (&mut s) false)
    (test.assert-true
      (policy.begin-rekey! (&mut s) (buf.as-bytes (& c)))
      "start rekey")
    (test.assert-true
      (selected-ed? (recv (&mut s) (buf.as-bytes (& k)) 10 false))
      "peer rekey")
    (for [i (iterator.range 0 6)]
      (let
        [number (array 8 19 22 29 32 49)]
        [b (wire.push-byte (buf.new) (cast (array-ref number i) : i64))]
        [seq (+ 4294967290 i)]
        (match (recv (&mut s) (buf.as-bytes (& b)) seq false)
          [(SendUnimplemented received)
            (test.assert-i64-eq received seq "original uint32 sequence")]
          [_ (io.panic "unrecognized permitted rekey packet")])))
    (test.assert-true
      (is-rejected? (recv-hex (&mut s) "7f"))
      "higher layer during peer rekey")))

; Exercise the wire decoder and policy with an explicitly raised KEX entry cap.
(define (check-large-kex-list) : unit
  (for [duplicate (iterator.range 0 2)]
    (let
      [peer (ordinary false)]
      [names (buf.new)]
      [n : i64 2049]
      [lim (wire.default-limits)]
      [c (cookie)]
      (for [i (iterator.range 0 n)]
        (let
          [id
            (if (and (= duplicate 1) (= i (- n 1)))
              0
              i)]
          (when (> i 0) (set! names (wire.push-byte names 44)))
          (for [j (iterator.range 0 3)]
            (set!
              names
              (wire.push-byte names (+ 65 (bit-and 15 (shr id (* j 4)))))))))
      ;; Replace the empty final language list and reappend the trailing fields.
      (-= peer.len 9)
      (set! peer (wire.push-string peer (buf.as-bytes (& names))))
      (set! peer (wire.push-uint32 (wire.push-byte peer 0) 0))
      (set! lim.max-name-list-entries n)
      (let
        [raw (buf.as-bytes (& peer))]
        [s
          (match (start (buf.as-bytes (& c)) lim)
            [(Ready client) client]
            [_ (io.panic "raised limits")])]
        (match (codec.decode raw (& (policy.context (& s) false)) (& lim))
          [(Frame m)
            (let
              [a (policy.received! (&mut s) (codec.Frame m) raw 0 false)]
              (if (= duplicate 1)
                (test.assert-true
                  (is-rejected? a)
                  "late duplicate in raised KEX list")
                (test.assert-true
                  (and (selected-ed? a) (fx.bytes-eq? (server-bytes (& s)) raw))
                  "large KEX list preserves transcript")))]
          [_ (io.panic "raised KEX list did not decode")])))))

; Rotate the order of distinct names and optionally repeat the first name last.
(define (many-extensions [duplicate : bool]) : buf.ByteBuf
  (let
    [n : i64 2049]
    [b (wire.push-uint32 (fx.hex "07") n)]
    [binary (fx.hex "ff0080")]
    [name (fx.hex "616161")]
    (for [i (iterator.range 0 n)]
      (let
        [id
          (if (and duplicate (= (+ i 1) n))
            0
            i)]
        [key (% (* id 997) 4096)]
        (for [j (iterator.range 0 3)]
          (set!
            (array-ref name.slots j)
            (cast (+ 97 (bit-and 15 (shr key (* j 4)))) : u8)))
        (set!
          b
          (wire.push-string
            (wire.push-string b (buf.as-bytes (& name)))
            (buf.as-bytes (& binary))))))
    b))

(define (check-streaming-extensions) : unit
  (for [mode (iterator.range 0 3)]
    (let
      [s (client)]
      [b (many-extensions (= mode 1))]
      (establish! (&mut s) true)
      ;; Cut only the final unknown value. No earlier pair may publish a generation.
      (when (= mode 2) (-= b.len 1))
      (match (recv (&mut s) (buf.as-bytes (& b)) 1 false)
        [(SnapshotChanged g)
          (test.assert-true
            (and (= mode 0) (= g 1))
            "large valid streamed EXT_INFO")]
        [(Rejected)
          (test.assert-true (!= mode 0) "late invalid or duplicate name")]
        [_ (io.panic "large EXT_INFO result")])
      (let
        [snap (policy.extensions (& s))]
        (test.assert-i64-eq
          snap.generation
          (if (= mode 0)
            1
            0)
          "publish only complete generations")
        (test.assert-true
          (and (not snap.present) (= (buf.len (& snap.raw)) 0))
          "unknown values never retained")))))

(define (main) : i64
  (check-proposal)
  (check-intersections)
  (check-permutations)
  (check-full-payload)
  (check-streaming-extensions)
  (check-guess)
  (check-strict)
  (check-directional-boundaries)
  (check-splits)
  (check-snapshots)
  (check-rekey)
  (check-crossing-extensions)
  (check-unknown-rekey)
  (check-large-kex-list)
  42)