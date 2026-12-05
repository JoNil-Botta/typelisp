;; End to end over the recorded vectors of ssh_client_transport_api: the real
;; exchange with the fixed client scalars through crypto_x25519's test
;; factory, trust, the transport, userauth with the credentials mock, one exec,
;; a server-initiated rekey in the middle of its output, and the exit status.
(import stdlib.byte_buf as buf)
(cfg test (import stdlib.iterator))
(import stdlib.test)
(import stdlib.io)
(import stdlib.crypto_secret as secret)
(cfg test (import stdlib.crypto_x25519 as x25519))
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.ssh_session as sess)
(import stdlib.ssh_exec as ex)
(import stdlib.ssh_client_transport as client)
(import stdlib.tests.ssh_transport_api as tx)
(import stdlib.tests.ssh_userauth_client_api as ux)
(import stdlib.tests.ssh_exec_api as exa)
(import stdlib.tests.ssh_kex_exchange_api as kx)
(import stdlib.tests.ssh_client_transport_api as cx)
(import stdlib.tests.ssh_known_hosts_api as host-fixtures)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.str_cat)

(define draws : i64
  0)

; The recorded client scalars in order: 0x01..0x20, then 0x21..0x40.
(cfg
  test
  (define (fixed-ephemeral) : x25519.KeyResult
    (let
      [scalar (buf.from-array (__tl_make-array u8 32))]
      (for [i (iterator.range 0 32)]
        (buf.bytes-set!
          (buf.as-mut-bytes (&mut scalar))
          i
          (cast (+ (+ (* draws 32) i) 1) : u8)))
      (set! draws (+ draws 1))
      (x25519.test-key (buf.as-bytes (& scalar))))))

(define (session-is? [t : (& tr.Transport)] [hex : String]) : bool
  (let
    [expected (kx.fixed hex)]
    [same : bool
      (match (secret.fixed-equal (tr.session-id t) (& expected))
        [(SecretCompareOk v) v]
        [(SecretCompareErr _) false])]
    (secret.close-fixed expected)
    same))

; An exec and its exchange driver after one driving call.
(defstruct Driven
  (:cleanup close-driven)
  (exec ex.Exec (:owned))
  (exchanger client.Exchanger (:owned))
  (code i64))

; Run the exec until Idle, Output or Finished, answering every exchange event
; through ssh_client_transport over the exec's borrowed transport.
(define (drive [x : ex.Exec] [k : client.Exchanger]) : Driven
  (let
    [n : i64 0]
    (while true
      (set! n (+ n 1))
      (test.assert-true (< n 10000) "bounded drive")
      (let
        [s (ex.progress x 1)]
        [u s.exec]
        [code (exa.event-code (& s.event))]
        (cond
          [(= code 1) (set! x u)]
          [(= code 2)
            (let
              [a (client.init k (ex.transport (& u)))]
              (set! k a.exchanger)
              (match a.step
                [(Init payload)
                  (test.assert-true
                    (ex.kex-init! (&mut u) (buf.as-bytes (& payload)))
                    "exec init accepted")
                  (set! x u)]
                [(Keys keys)
                  (tr.close-kex-keys keys)
                  (set! x (ex.kex-reject u))]
                [(Refuse) (set! x (ex.kex-reject u))]))]
          [(= code 3)
            (let
              [a (client.reply k (ex.transport (& u)))]
              (set! k a.exchanger)
              (match a.step
                [(Keys keys) (set! x (ex.kex-keys u keys))]
                [(Init _) (set! x (ex.kex-reject u))]
                [(Refuse) (set! x (ex.kex-reject u))]))]
          [else (return (Driven u k code))]))))
  (io.panic "unreachable"))

(test
  ssh-client-transport-exec-end-to-end
  (tx.reset! 4096 4096)
  (cx.reset-trust! true)
  (set! draws 0)
  (cx.script-exchange! (cx.reply 0))
  (let
    [p (cx.vector-peer)]
    (ux.script-service! (&mut p) "ssh-ed25519")
    (let
      [s
        (cx.drive
          (cx.open-transport)
          (client.exchanger (kx.identity) (cx.trust-of) fixed-ephemeral))]
      [t s.transport]
      [k s.exchanger]
      (test.assert-i64-eq (tx.event-code (& s.event)) 4 "established")
      (test.assert-i64-eq cx.asked 1 "trust asked once")
      (test.assert-true cx.saw-host "trust saw the verified host key")
      (test.assert-true (session-is? (& t) (cx.h 0)) "session ID is H")
      (let
        [blob (kx.hex-bytes (cx.host-blob))]
        (test.assert-true
          (cx.same? (tr.host-blob (& t)) (buf.as-bytes (& blob)))
          "trusted host blob"))
      (cx.check-client-exchange! true true)
      (match (client.begin-userauth t (ux.config) 1)
        [(NotReady back)
          (tr.close back)
          (client.close-exchanger k)
          (test.assert-true false "handoff")]
        [(UserauthFailed _)
          (client.close-exchanger k)
          (test.assert-true false "userauth start")]
        [(Authenticating c)
          (set! c (ux.expect c 0 4 "enumerate after service accept"))
          (tx.expect-sealed!
            (&mut p)
            (ux.service-request-hex)
            "SERVICE_REQUEST, with no client EXT_INFO: the server has no ext-info-s")
          (let
            [signed (exa.sign-in (&mut p) c (cx.h 0))]
            [started
              (exa.exec-after
                (&mut p)
                signed
                (sess.NoEnv)
                (exa.limits 4096 1000))]
            [x (exa.run-exec (&mut p) started false)]
            (exa.send! (&mut p) (exa.data "a"))
            (tx.peer-send! (&mut p) (cx.i-s-rekey))
            (tx.peer-send! (&mut p) (cx.reply 1))
            (tx.peer-send! (&mut p) "15")
            (set! p (cx.peer-rekey-seal p))
            (exa.send! (&mut p) (exa.data "b"))
            (tx.release!)
            (let
              [idle : bool false]
              (while (not idle)
                (let
                  [d (drive x k)]
                  (set! x d.exec)
                  (set! k d.exchanger)
                  (test.assert-true (!= d.code 5) "running across the rekey")
                  (set! idle (= d.code 0)))))
            (tx.expect-sealed! (&mut p) (cx.i-c-rekey) "client rekey KEXINIT")
            (let
              [init (tx.client-sealed (&mut p))]
              [want (kx.hex-bytes (cx.q-c 1))]
              (test.assert-i64-eq (tx.first-byte (& init)) 30 "rekey init")
              (test.assert-true
                (cx.same?
                  (buf.bytes-slice-view (buf.as-bytes (& init)) 5 32)
                  (buf.as-bytes (& want)))
                "rekey Q_C"))
            (tx.expect-sealed! (&mut p) "15" "client rekey NEWKEYS")
            (set! p (cx.peer-rekey-open p))
            (test.assert-i64-eq cx.asked 1 "rekey asks no trust")
            (test.assert-true
              (session-is? (ex.transport (& x)) (cx.h 0))
              "rekey keeps the session ID")
            (exa.send! (&mut p) (exa.exit-status 0))
            (exa.send! (&mut p) (exa.head 96 0))
            (exa.send! (&mut p) (exa.head 97 0))
            (tx.release!)
            (let
              [finished : bool false]
              (while (not finished)
                (let
                  [d (drive x k)]
                  (set! x d.exec)
                  (set! k d.exchanger)
                  (set! finished (= d.code 5))
                  (unless
                    finished
                    (test.assert-i64-eq d.code 4 "output before the end")))))
            (exa.client! (&mut p) (exa.head 97 7) "CLOSE under the rekeyed key")
            (let
              [o (exa.outcome x)]
              [out (exa.drained (&mut o.result) (sess.Stdout))]
              (exa.same-text! (& out) "ab" "stdout across the rekey")
              (test.assert-i64-eq
                (exa.reason-code (& o.result.reason))
                0
                "complete")
              (test.assert-true
                (match (& o.result.exit)
                  [(Status code) (= code 0)]
                  [_ false])
                "exit status 0"))
            (test.assert-i64-eq tx.closes 1 "closed once")
            (client.close-exchanger k))]))
    (tx.close-peer p)))

(test
  ssh-client-transport-untrusted-host
  (tx.reset! 4096 4096)
  (cx.reset-trust! false)
  (set! draws 0)
  (cx.script-exchange! (cx.reply 0))
  (tx.release!)
  (let
    [s
      (cx.drive
        (cx.open-transport)
        (client.exchanger (kx.identity) (cx.trust-of) fixed-ephemeral))]
    [t s.transport]
    [k s.exchanger]
    (test.assert-i64-eq (tx.failure-code (& s.event)) 6 "keys rejected")
    (test.assert-i64-eq cx.asked 1 "trust asked once")
    (test.assert-true cx.saw-host "trust saw the verified host key")
    (test.assert-i64-eq (cx.refusal-code (client.refusal (& k))) 1 "untrusted")
    (test.assert-i64-eq tx.closes 1 "closed once")
    (cx.check-client-exchange! true false)
    (test.assert-i64-eq tx.sink-pos tx.sink-len "no NEWKEYS or later packet")
    (client.close-exchanger k)
    (match (client.begin-userauth t (ux.config) 1)
      [(NotReady back) (tr.close back)]
      [(Authenticating c)
        (ua.close c)
        (test.assert-true false "no userauth after rejection")]
      [(UserauthFailed _) (test.assert-true false "not handed off")])
    (test.assert-i64-eq tx.closes 1 "still closed once")))

;: Drive the preverified transport trust path using the strict policy callback.
(cfg
  test
  (define (check-known-hosts-transport
    [text : String]
    [port : i64]
    [decision : i64]) : unit
    (let
      [accepted (= decision 3)]
      (tx.reset! 4096 4096)
      (set! draws 0)
      (cx.script-exchange! (cx.reply 0))
      (if accepted
        (let
          [peer (cx.vector-peer)]
          (ux.script-service! (&mut peer) "ssh-ed25519")
          (tx.close-peer peer))
        (tx.release!))
      (let
        [policy (host-fixtures.prepare text "" (host-fixtures.identity port))]
        [s
          (cx.drive
            (cx.open-transport)
            (client.exchanger
              (host-fixtures.identity 22)
              (client.known-hosts-trust policy)
              fixed-ephemeral))]
        [transport s.transport]
        [exchanger s.exchanger]
        (if accepted
          (test.assert-i64-eq
            (tx.event-code (& s.event))
            4
            "known host established")
          (begin
            (test.assert-i64-eq
              (tx.failure-code (& s.event))
              6
              "known_hosts rejection")
            (test.assert-i64-eq
              (cx.refusal-code (client.refusal (& exchanger)))
              1
              "untrusted")))
        (match (client.trust-report (& exchanger))
          [(KnownHostsReport report)
            (test.assert-i64-eq
              (host-fixtures.decision-code (& report.decision))
              decision
              "transport decision report")]
          [_ (test.assert-true false "transport retained policy report")])
        (cx.check-client-exchange! true accepted)
        (unless
          accepted
          (test.assert-i64-eq
            tx.sink-pos
            tx.sink-len
            "no NEWKEYS after refusal"))
        (client.close-exchanger exchanger)
        (tr.close transport)))))

;: Policy rows for the transport fixture's exact host key.
(define (transport-host-row [marker : String] [selector : String]) : String
  (let
    [blob (kx.hex-bytes (cx.host-blob))]
    (str_cat.str-cat
      marker
      selector
      " ssh-ed25519 "
      (hosts.key-base64 (buf.as-bytes (& blob)))
      "\n")))

(test
  ssh-client-transport-known-hosts
  (check-known-hosts-transport
    (transport-host-row "" (host-fixtures.matching-hash))
    22
    3)
  (check-known-hosts-transport "" 22 7)
  (check-known-hosts-transport (host-fixtures.policy-row 4) 22 4)
  (check-known-hosts-transport
    (str_cat.str-cat
      (transport-host-row "" (host-fixtures.matching-hash))
      (host-fixtures.policy-row 0))
    22
    0)
  (check-known-hosts-transport
    (str_cat.str-cat
      (transport-host-row "" (host-fixtures.matching-hash))
      (transport-host-row "@revoked " (host-fixtures.matching-hash)))
    22
    2)
  (check-known-hosts-transport
    (transport-host-row "" "[example.com]:2222")
    2222
    8))