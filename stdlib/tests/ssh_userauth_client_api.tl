;# Scripted userauth transcripts over the transport test's fake duplex and
;# sealed peer, with the credential mock as the provider. Expected probes,
;# preimages and signed requests are built here byte by byte.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.io)
(import stdlib.string)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_auth_policy as policy)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.tests.ssh_wire_core_api as fx)
(import stdlib.tests.ssh_transport_api as tx)
(import stdlib.tests.ssh_transport_policy_api as pt)
(import (credentials.backend
  stdlib.ssh_credentials
  (adapter.MockContext r)
  adapter.mock-enumerate!
  adapter.mock-sign!
  adapter.mock-close!
  ssh_userauth_client_api.mock) as mock)

; Fixtures: keys, signatures and independently built request bytes.
(define (ed-key [seed : u8]) : buf.ByteBuf
  (let
    [raw (buf.from-array (__tl_make-array u8 32))]
    (for [i (iterator.range 0 32)]
      (buf.bytes-set!
        (buf.as-mut-bytes (&mut raw))
        i
        (cast (+ (cast seed : i64) i) : u8)))
    (match (key.encode-ed25519 (buf.as-bytes (& raw)) (& (wire.default-limits)))
      [(Bytes data) data]
      [_ (io.panic "Ed25519 fixture")])))

(define rsa-width : i64
  8)

(define (rsa-key) : buf.ByteBuf
  (let
    [exponent (fx.hex "010001")]
    [modulus (fx.hex "c1c2c3c4c5c6c7c9")]
    (match (key.encode-rsa
      (buf.as-bytes (& exponent))
      (buf.as-bytes (& modulus))
      (& (wire.default-limits)))
      [(Bytes data) data]
      [_ (io.panic "RSA fixture")])))

(define (signature-bytes [width : i64] [seed : i64]) : buf.ByteBuf
  (let
    [data (buf.with-capacity width)]
    (for [i (iterator.range 0 width)]
      (set! data (buf.push data (cast (bit-and (+ seed i) 255) : u8))))
    data))

(define (push-text [out : buf.ByteBuf] [text : String]) : buf.ByteBuf
  (wire.push-string out (buf.str-as-bytes (& text))))

; message 50 || user || ssh-connection || publickey || flag || algorithm || blob
(define (request-prefix [signed : bool] [alg : String] [blob : (& buf.ByteBuf)]) : buf.ByteBuf
  (wire.push-string
    (push-text
      (wire.push-byte
        (push-text
          (push-text
            (push-text (wire.push-byte (buf.new) 50) "alice")
            "ssh-connection")
          "publickey")
        (if signed
          1
          0))
      alg)
    (buf.as-bytes blob)))

(define (expected-preimage [alg : String] [blob : (& buf.ByteBuf)]) : buf.ByteBuf
  (expected-preimage-for (tx.hash-hex 0) alg blob))

; The signing preimage under the given session ID.
(define (expected-preimage-for
  [session : String]
  [alg : String]
  [blob : (& buf.ByteBuf)]) : buf.ByteBuf
  (let
    [id (fx.hex session)]
    [prefix (request-prefix true alg blob)]
    (buf.append-bytes
      (wire.push-string (buf.new) (buf.as-bytes (& id)))
      (buf.as-bytes (& prefix)))))

(define (expected-signed
  [alg : String]
  [blob : (& buf.ByteBuf)]
  [sig : (& buf.ByteBuf)]) : buf.ByteBuf
  (let
    [inner
      (wire.push-string
        (push-text (buf.new) (string.copy (& alg)))
        (buf.as-bytes sig))]
    (wire.push-string (request-prefix true alg blob) (buf.as-bytes (& inner)))))

(define (pk-ok [alg : String] [blob : (& buf.ByteBuf)]) : buf.ByteBuf
  (wire.push-string
    (push-text (wire.push-byte (buf.new) 60) alg)
    (buf.as-bytes blob)))

(define (failure-hex) : String
  "33000000097075626c69636b657900")

(define (success-hex) : String
  "34")

(define (service-request-hex) : String
  "050000000c7373682d7573657261757468")

; GLOBAL_REQUEST keepalive@openssh.com, want-reply TRUE.
(define (global-hex) : String
  "50000000156b656570616c697665406f70656e7373682e636f6d01")

(define (same! [got : (& bytes)] [want : (& bytes)] [message : String]) : unit
  (let
    [n (buf.bytes-length want)]
    [mismatch : i64 -1]
    (when
      (= (buf.bytes-length got) n)
      (for [i (iterator.range 0 n)]
        (when
          (and (< mismatch 0) (!= (buf.bytes-ref got i) (buf.bytes-ref want i)))
          (set! mismatch i))))
    (test.assert-true
      (and (= (buf.bytes-length got) n) (= mismatch -1))
      message)))

(define (expect-sealed-bytes!
  [p : (&mut tx.Peer)]
  [want : (& buf.ByteBuf)]
  [message : String]) : unit
  (let
    [got (tx.client-sealed p)]
    (same! (buf.as-bytes (& got)) (buf.as-bytes want) message)))

; Provider setup.
(define (opened
  [script : credentials.MockScript]
  [observer : (& r credentials.MockObserver)]) : (mock.Provider r)
  (match (mock.open
    (credentials.mock-context script observer)
    (credentials.default-limits))
    [(Opened provider) provider]
    [_ (io.panic "mock open failed")]))

(define (add-identity!
  [script : (&mut credentials.MockScript)]
  [source : i64]
  [blob : buf.ByteBuf]
  [algorithms : credentials.Algorithms]) : unit
  (test.assert-true
    (match (credentials.mock-add-identity!
      script
      (credentials.MockIdentity source blob algorithms))
      [(Done) true]
      [_ false])
    "mock identity"))

(define (add-step!
  [script : (&mut credentials.MockScript)]
  [source : i64]
  [algorithm : credentials.SignatureAlgorithm]
  [preimage : buf.ByteBuf]
  [reply : credentials.MockReply]) : unit
  (test.assert-true
    (match (credentials.mock-add-step!
      script
      (credentials.MockStep source algorithm preimage 1 (Immediate) reply))
      [(Done) true]
      [_ false])
    "mock step"))

; Client driving.
(define (config) : policy.Config
  (policy.Config
    "alice"
    (policy.default-order)
    (policy.default-limits)
    1000000
    false))

(define (event-code [e : (& ua.Event)]) : i64
  (match e
    [(Idle _ _) 0]
    [(Busy) 1]
    [(NeedKexInit) 2]
    [(NeedKexReply) 3]
    [(Enumerate) 4]
    [(Sign _) 5]
    [(Banner _ _) 6]
    [(Authenticated) 7]
    [(Failed _) 8]))

(define (failure-code [e : (& ua.Event)]) : i64
  (match e
    [(Failed f)
      (match f
        [(AuthFailed a)
          (match a
            [(ProtocolViolation) 1]
            [(AllCandidatesRefused) 2]
            [(Canceled) 3]
            [(NoCompatibleAlgorithm) 4]
            [(Timeout) 5]
            [_ 9])]
        [(TransportFailed _) 10]
        [_ 11])]
    [_ -1]))

; Drive until an event other than Busy, answering exchange steps with the
; stub of generation gen.
;; Monotonic time handed to every progress call.
(define clock : i64
  1)

(define (drive [c : ua.Client] [gen : i64]) : ua.Stepped
  (let
    [s (ua.progress c clock)]
    [u s.client]
    [e s.event]
    (match (event-code (& e))
      [1
        (ua.close-event e)
        (drive u gen)]
      [2
        (ua.close-event e)
        (let
          [init (tx.stub-init)]
          (test.assert-true
            (ua.kex-init! (&mut u) (buf.as-bytes (& init)))
            "stub init accepted"))
        (drive u gen)]
      [3
        (ua.close-event e)
        (drive (ua.kex-keys u (tx.stub-keys gen)) gen)]
      [_ (ua.Stepped u e)])))

(define (expect [c : ua.Client] [gen : i64] [code : i64] [message : String]) : ua.Client
  (let
    [s (drive c gen)]
    [u s.client]
    [e s.event]
    (test.assert-i64-eq (event-code (& e)) code message)
    (ua.close-event e)
    u))

;; EXT_INFO with server-sig-algs set to the given name-list.
(define (server-ext [algs : String]) : buf.ByteBuf
  (push-text
    (push-text
      (wire.push-uint32 (wire.push-byte (buf.new) 7) 1)
      "server-sig-algs")
    algs))

; Script the initial exchange, EXT_INFO and SERVICE_ACCEPT, establish, take
; the session and start auth up to Enumerate. Checks the client's packets.
(define (begin-auth [p : (&mut tx.Peer)] [algs : String]) : ua.Client
  (tx.script-initial! true)
  (script-service! p algs)
  (let
    [t
      (tx.expect
        (tx.open-transport (tx.limits (tx.peer-policy) 4096))
        0
        4
        "established")]
    (match (tr.take t)
      [(NotReady back)
        (tr.close back)
        (io.panic "not established")]
      [(Handoff session)
        (match (ua.start session (config) 1)
          [(Started c)
            (set! c (expect c 0 4 "enumerate after service accept"))
            (tx.check-client-initial!)
            (test.assert-i64-eq
              (tx.first-byte (& (tx.client-sealed p)))
              7
              "client EXT_INFO")
            (tx.expect-sealed!
              p
              (service-request-hex)
              "one ssh-userauth SERVICE_REQUEST")
            c]
          [(StartFailed _) (io.panic "start")])])))

; Seal EXT_INFO and SERVICE_ACCEPT after the scripted exchange and release them.
(define (script-service! [p : (&mut tx.Peer)] [algs : String]) : unit
  (let
    [e (server-ext algs)]
    (tx.peer-send-bytes! p (buf.as-bytes (& e))))
  (tx.peer-send! p (tx.service-accept))
  (tx.release!))

(define (enumerate!
  [c : (&mut ua.Client)]
  [provider : (&mut p (mock.Provider r))]
  [control : (&mut ctl (credentials.CallControl cancel-life))]) : unit
  (test.assert-true
    (match (mock.enumerate! provider control)
      [(Done) true]
      [_ false])
    "enumerate")
  (let
    [e (ua.identities! c (mock.identity-view provider) 1)]
    (test.assert-i64-eq
      (event-code (& e))
      1
      "identities accepted, probe queued")
    (ua.close-event e)))

; Drive to Sign, check the preimage, sign with the mock and return the client.
(define (sign
  [c : ua.Client]
  [gen : i64]
  [provider : (&mut p (mock.Provider r))]
  [control : (&mut ctl (credentials.CallControl cancel-life))]
  [preimage : (& buf.ByteBuf)]) : ua.Client
  (let
    [s (drive c gen)]
    [u s.client]
    [e s.event]
    (match e
      [(Sign request)
        (same!
          (ua.preimage (& request))
          (buf.as-bytes preimage)
          "exact preimage: string(first session ID) || TRUE prefix")
        (match (ua.sign-token (& request) (mock.identity-view provider))
          [(SignWith token)
            (let
              [result
                (mock.sign!
                  provider
                  token
                  (ua.sign-algorithm (& request))
                  (ua.preimage (& request))
                  control)]
              [after (ua.signed! (&mut u) request result 1)]
              (test.assert-i64-eq
                (event-code (& after))
                1
                "signed request queued")
              (ua.close-event after))]
          [(UnknownIdentity)
            (ua.close-sign-request request)
            (test.assert-true false "token")])]
      [_ (test.assert-true false "sign requested")])
    u))

; probe -> PK_OK -> signed -> SUCCESS coalesced with GLOBAL_REQUEST and two
; CHANNEL_DATA packets, under the given read split. Successor packets and
; unread bytes already buffered at success reach the connection in order.
(define (check-success [r : i64]) : unit
  (tx.reset! r 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [blob (ed-key 1)]
    [sig (signature-bytes 64 7)]
    [c (begin-auth (&mut p) "ssh-ed25519,rsa-sha2-512")]
    (add-identity! (&mut script) 3 (ed-key 1) (One (credentials.Ed25519)))
    (add-step!
      (&mut script)
      3
      (credentials.Ed25519)
      (expected-preimage "ssh-ed25519" (& blob))
      (Reply (credentials.Ed25519) (signature-bytes 64 7)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (set! c (expect c 0 0 "probe written"))
      (let
        [probe (request-prefix false "ssh-ed25519" (& blob))]
        (expect-sealed-bytes! (&mut p) (& probe) "exact probe"))
      (let
        [ok (pk-ok "ssh-ed25519" (& blob))]
        (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& ok))))
      (tx.release!)
      (set!
        c
        (sign
          c
          0
          (&mut provider)
          (&mut control)
          (& (expected-preimage "ssh-ed25519" (& blob)))))
      (set! c (expect c 0 0 "signed request written"))
      (let
        [signed (expected-signed "ssh-ed25519" (& blob) (& sig))]
        (expect-sealed-bytes! (&mut p) (& signed) "exact signed request"))
      (test.assert-i64-eq tx.sink-pos tx.sink-len "no other client packet")
      (tx.peer-send! (&mut p) (success-hex))
      (tx.peer-send! (&mut p) (global-hex))
      (tx.peer-send! (&mut p) (tx.data-hex 0))
      (tx.peer-send! (&mut p) (tx.data-hex 1))
      (tx.release!)
      (set! c (expect c 0 7 "authenticated"))
      (match (ua.connect c)
        [(NotAuthenticated back)
          (ua.close back)
          (test.assert-true false "connect")]
        [(Connected conn)
          (test.assert-true
            (string.eq (ua.connection-user (& conn)) "alice")
            "user")
          (test.assert-true
            (match (ua.connection-algorithm (& conn))
              [(Ed25519) true]
              [_ false])
            "algorithm")
          (let
            [t (ua.into-transport conn)]
            (test.assert-true
              (or
                (> (tuple-ref (tr.inbound-queued (& t)) 0) 0)
                (> (tuple-ref (tr.unread (& t)) 0) 0))
              "successors already buffered at success")
            (set! t (drain-all t))
            (tx.expect-packet! (&mut t) 4 (global-hex) "first successor packet")
            (tx.expect-packet!
              (&mut t)
              5
              (tx.data-hex 0)
              "second successor packet")
            (tx.expect-packet!
              (&mut t)
              6
              (tx.data-hex 1)
              "third successor packet")
            (test.assert-i64-eq
              (tuple-ref (tr.inbound-queued (& t)) 0)
              0
              "nothing else queued")
            (test.assert-i64-eq tx.closes 0 "still open")
            (tr.close t)
            (test.assert-i64-eq tx.closes 1 "closed once"))]))
    (tx.close-peer p)))

;; Drive the handed-off transport until idle without taking packets.
(define (drain-all [t : tr.Transport]) : tr.Transport
  (let
    [s (tx.pump t 0 false)]
    [u s.transport]
    [e s.event]
    (match e
      [(Idle _ _) u]
      [(PacketReady) (drain-all u)]
      [_
        (test.assert-true false "transport event")
        u])))

; FAILURE for the first identity, then the second one succeeds.
(define (check-second-identity) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [first (ed-key 1)]
    [second (ed-key 2)]
    [c (begin-auth (&mut p) "ssh-ed25519")]
    (add-identity! (&mut script) 3 (ed-key 1) (One (credentials.Ed25519)))
    (add-identity! (&mut script) 4 (ed-key 2) (One (credentials.Ed25519)))
    (add-step!
      (&mut script)
      4
      (credentials.Ed25519)
      (expected-preimage "ssh-ed25519" (& second))
      (Reply (credentials.Ed25519) (signature-bytes 64 9)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (tx.peer-send! (&mut p) (failure-hex))
      (tx.release!)
      (set! c (expect c 0 0 "second probe written"))
      (let
        [a (request-prefix false "ssh-ed25519" (& first))]
        [b (request-prefix false "ssh-ed25519" (& second))]
        (expect-sealed-bytes! (&mut p) (& a) "first probe")
        (expect-sealed-bytes! (&mut p) (& b) "second probe"))
      (let
        [ok (pk-ok "ssh-ed25519" (& second))]
        (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& ok))))
      (tx.release!)
      (set!
        c
        (sign
          c
          0
          (&mut provider)
          (&mut control)
          (& (expected-preimage "ssh-ed25519" (& second)))))
      (tx.peer-send! (&mut p) (success-hex))
      (tx.release!)
      (set! c (expect c 0 7 "authenticated"))
      (ua.close c))
    (tx.close-peer p)))

; server-sig-algs without Ed25519: the RSA key is tried as rsa-sha2-512,
; then rsa-sha2-256; both refused.
(define (check-server-sig-algs) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [rsa (rsa-key)]
    [c (begin-auth (&mut p) "rsa-sha2-512,rsa-sha2-256")]
    (add-identity! (&mut script) 3 (ed-key 1) (One (credentials.Ed25519)))
    (add-identity!
      (&mut script)
      4
      (rsa-key)
      (Two (credentials.RsaSha512) (credentials.RsaSha256)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (tx.peer-send! (&mut p) (failure-hex))
      (tx.peer-send! (&mut p) (failure-hex))
      (tx.release!)
      (let
        [s (drive c 0)]
        [u s.client]
        [e s.event]
        (test.assert-i64-eq (failure-code (& e)) 2 "all candidates refused")
        (ua.close-event e)
        (let
          [a (request-prefix false "rsa-sha2-512" (& rsa))]
          [b (request-prefix false "rsa-sha2-256" (& rsa))]
          (expect-sealed-bytes! (&mut p) (& a) "rsa-sha2-512 probe first")
          (expect-sealed-bytes! (&mut p) (& b) "then rsa-sha2-256")
          (test.assert-i64-eq tx.sink-pos tx.sink-len "Ed25519 never probed"))
        (ua.close u)))
    (test.assert-i64-eq tx.closes 1 "closed once")
    (tx.close-peer p)))

; A peer rekey while the probe is outstanding; the signature still covers the
; first session ID.
(define (check-rekey) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [blob (ed-key 1)]
    [sig (signature-bytes 64 7)]
    [c (begin-auth (&mut p) "ssh-ed25519")]
    (add-identity! (&mut script) 3 (ed-key 1) (One (credentials.Ed25519)))
    (add-step!
      (&mut script)
      3
      (credentials.Ed25519)
      (expected-preimage "ssh-ed25519" (& blob))
      (Reply (credentials.Ed25519) (signature-bytes 64 7)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (set! c (expect c 0 0 "probe written"))
      (let
        [probe (request-prefix false "ssh-ed25519" (& blob))]
        (expect-sealed-bytes! (&mut p) (& probe) "probe"))
      (let
        [offer (pt.ordinary false)]
        (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& offer))))
      (tx.peer-send! (&mut p) (tx.reply-hex))
      (tx.peer-send! (&mut p) "15")
      (set! p (tx.peer-rekey-seal p 1))
      (let
        [ok (pk-ok "ssh-ed25519" (& blob))]
        (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& ok))))
      (tx.release!)
      (set!
        c
        (sign
          c
          1
          (&mut provider)
          (&mut control)
          (& (expected-preimage "ssh-ed25519" (& blob)))))
      (set! c (expect c 1 0 "signed request written"))
      (test.assert-i64-eq
        (tx.first-byte (& (tx.client-sealed (&mut p))))
        20
        "client KEXINIT")
      (test.assert-i64-eq
        (tx.first-byte (& (tx.client-sealed (&mut p))))
        30
        "client init")
      (test.assert-i64-eq
        (tx.first-byte (& (tx.client-sealed (&mut p))))
        21
        "client NEWKEYS")
      (set! p (tx.peer-rekey-open p 1))
      (let
        [signed (expected-signed "ssh-ed25519" (& blob) (& sig))]
        (expect-sealed-bytes!
          (&mut p)
          (& signed)
          "signed request under the new key"))
      (tx.peer-send! (&mut p) (success-hex))
      (tx.release!)
      (set! c (expect c 1 7 "authenticated after rekey"))
      (ua.close c))
    (tx.close-peer p)))

; A banner before PK_OK is delivered, then auth continues.
(define (check-banner) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [c (begin-auth (&mut p) "ssh-ed25519")]
    (add-identity! (&mut script) 3 (ed-key 1) (One (credentials.Ed25519)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (let
        [banner
          (push-text (push-text (wire.push-byte (buf.new) 53) "welcome\n") "en")]
        (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& banner))))
      (tx.release!)
      (let
        [s (drive c 0)]
        [u s.client]
        [e s.event]
        (match (& e)
          [(Banner text language)
            (test.assert-true (string.eq (& text) "welcome\n") "banner text")
            (test.assert-true (string.eq (& language) "en") "banner language")]
          [_ (test.assert-true false "banner event")])
        (ua.close-event e)
        (set! u (expect u 0 0 "still waiting for PK_OK"))
        (ua.close u)))
    (tx.close-peer p)))

; Cancel while the provider signs: the late signature is discarded unsent
; and the stream closes once.
(define (check-cancel) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [blob (ed-key 1)]
    [c (begin-auth (&mut p) "ssh-ed25519")]
    (add-identity! (&mut script) 3 (ed-key 1) (One (credentials.Ed25519)))
    (add-step!
      (&mut script)
      3
      (credentials.Ed25519)
      (expected-preimage "ssh-ed25519" (& blob))
      (Reply (credentials.Ed25519) (signature-bytes 64 7)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (let
        [ok (pk-ok "ssh-ed25519" (& blob))]
        (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& ok))))
      (tx.release!)
      (let
        [s (drive c 0)]
        [u s.client]
        [e s.event]
        (match e
          [(Sign request)
            (let
              [canceled (ua.cancel! (&mut u) 1)]
              (test.assert-i64-eq (failure-code (& canceled)) 3 "canceled")
              (ua.close-event canceled))
            (match (ua.sign-token (& request) (mock.identity-view (& provider)))
              [(SignWith token)
                (let
                  [result
                    (mock.sign!
                      (&mut provider)
                      token
                      (ua.sign-algorithm (& request))
                      (ua.preimage (& request))
                      (&mut control))]
                  [late (ua.signed! (&mut u) request result 1)]
                  (test.assert-i64-eq
                    (failure-code (& late))
                    3
                    "late result discarded")
                  (ua.close-event late))]
              [(UnknownIdentity)
                (ua.close-sign-request request)
                (test.assert-true false "token")])]
          [_ (test.assert-true false "sign")])
        (set! u (expect u 0 8 "stays canceled"))
        (let
          [probe (request-prefix false "ssh-ed25519" (& blob))]
          (expect-sealed-bytes! (&mut p) (& probe) "probe only"))
        (test.assert-i64-eq tx.sink-pos tx.sink-len "no signed request sent")
        (test.assert-i64-eq tx.closes 0 "open until dropped")
        (ua.close u)
        (test.assert-i64-eq tx.closes 1 "closed once")))
    (tx.close-peer p)))

; A connection-layer packet before success is a protocol error.
(define (check-early-connection) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [c (begin-auth (&mut p) "ssh-ed25519")]
    (add-identity! (&mut script) 3 (ed-key 1) (One (credentials.Ed25519)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (tx.peer-send! (&mut p) (global-hex))
      (tx.release!)
      (let
        [s (drive c 0)]
        [u s.client]
        [e s.event]
        (test.assert-i64-eq
          (failure-code (& e))
          1
          "GLOBAL_REQUEST before success")
        (ua.close-event e)
        (match (ua.connect u)
          [(Connected conn)
            (test.assert-true false "no capability after failure")
            (tr.close (ua.into-transport conn))]
          [(NotAuthenticated back) (ua.close back)])))
    (test.assert-i64-eq tx.closes 1 "closed once")
    (tx.close-peer p)))

; RSA end to end: rsa-sha2-512 is probed and accepted, the provider reports
; it unsupported, then rsa-sha2-256 is probed, signed and sent.
(define (check-rsa) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [rsa (rsa-key)]
    [sig (signature-bytes rsa-width 3)]
    [c (begin-auth (&mut p) "rsa-sha2-512,rsa-sha2-256")]
    (add-identity!
      (&mut script)
      4
      (rsa-key)
      (Two (credentials.RsaSha512) (credentials.RsaSha256)))
    (add-step!
      (&mut script)
      4
      (credentials.RsaSha512)
      (expected-preimage "rsa-sha2-512" (& rsa))
      (Reject (credentials.Unsupported)))
    (add-step!
      (&mut script)
      4
      (credentials.RsaSha256)
      (expected-preimage "rsa-sha2-256" (& rsa))
      (Reply (credentials.RsaSha256) (signature-bytes rsa-width 3)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (let
        [ok (pk-ok "rsa-sha2-512" (& rsa))]
        (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& ok))))
      (tx.release!)
      (set!
        c
        (sign
          c
          0
          (&mut provider)
          (&mut control)
          (& (expected-preimage "rsa-sha2-512" (& rsa)))))
      (let
        [ok (pk-ok "rsa-sha2-256" (& rsa))]
        (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& ok))))
      (tx.release!)
      (set!
        c
        (sign
          c
          0
          (&mut provider)
          (&mut control)
          (& (expected-preimage "rsa-sha2-256" (& rsa)))))
      (set! c (expect c 0 0 "signed request written"))
      (let
        [a (request-prefix false "rsa-sha2-512" (& rsa))]
        [b (request-prefix false "rsa-sha2-256" (& rsa))]
        [signed (expected-signed "rsa-sha2-256" (& rsa) (& sig))]
        (expect-sealed-bytes! (&mut p) (& a) "rsa-sha2-512 probe")
        (expect-sealed-bytes!
          (&mut p)
          (& b)
          "rsa-sha2-256 probe after unsupported")
        (expect-sealed-bytes!
          (&mut p)
          (& signed)
          "exact rsa-sha2-256 signed request"))
      (test.assert-i64-eq tx.sink-pos tx.sink-len "no other client packet")
      (tx.peer-send! (&mut p) (success-hex))
      (tx.release!)
      (set! c (expect c 0 7 "authenticated with RSA"))
      (match (ua.connect c)
        [(NotAuthenticated back)
          (ua.close back)
          (test.assert-true false "connect")]
        [(Connected conn)
          (test.assert-true
            (match (ua.connection-algorithm (& conn))
              [(RsaSha256) true]
              [_ false])
            "rsa-sha2-256 accepted")
          (tr.close (ua.into-transport conn))]))
    (test.assert-i64-eq tx.closes 1 "closed once")
    (tx.close-peer p)))

; A server silent after the probe: idle before the deadline, timed out after.
(define (check-silent-server) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [c (begin-auth (&mut p) "ssh-ed25519")]
    (add-identity! (&mut script) 3 (ed-key 1) (One (credentials.Ed25519)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (enumerate! (&mut c) (&mut provider) (&mut control))
      (set! clock 999999)
      (set! c (expect c 0 0 "idle before the deadline"))
      (set! clock 1000000)
      (let
        [s (drive c 0)]
        [u s.client]
        [e s.event]
        (test.assert-i64-eq (failure-code (& e)) 5 "silent server times out")
        (ua.close-event e)
        (set! u (expect u 0 8 "stays timed out"))
        (test.assert-i64-eq tx.closes 0 "open until dropped")
        (ua.close u)))
    (set! clock 1)
    (test.assert-i64-eq tx.closes 1 "closed once")
    (tx.close-peer p)))

(define (main) : i64
  (for [r (iterator.range 1 8)]
    (check-success (* r 13)))
  (check-success 4096)
  (check-second-identity)
  (check-server-sig-algs)
  (check-rekey)
  (check-banner)
  (check-cancel)
  (check-early-connection)
  (check-rsa)
  (check-silent-server)
  42)