;; ssh_client over the recorded vectors of ssh_client_transport_api: strict
;; known_hosts admission through the real exchange with the fixed client
;; scalars, then public-key userauth with an unlocked OpenSSH Ed25519 key.
;; Every server packet is scripted before the driver runs, so a driver that
;; waited would be a failure.
(import stdlib.base64 as b64)
(import stdlib.byte_buf as buf)
(cfg test (import stdlib.iterator))
(import stdlib.test)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat)
(cfg test (import stdlib.crypto_x25519 as x25519))
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_client_transport as client)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_key_login as key_login)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  ssh_client_inline.key_login) as keys)
(cfg test (import stdlib.ssh_transport as tr))
(import stdlib.ssh_userauth_client as ua)
(import stdlib.tests.ssh_transport_api as tx)
(import stdlib.tests.ssh_userauth_client_api as ux)
(import stdlib.tests.ssh_kex_exchange_api as kx)
(import stdlib.tests.ssh_client_transport_api as cx)

(include-str clear-key "stdlib/tests/fixtures/openssh-private-key/clear.txt")
(include-str public-key "stdlib/tests/fixtures/openssh-private-key/public.txt")

;: Fixed ephemerals drawn so far.
(define draws : i64
  0)

;: The recorded client scalars in order: 0x01..0x20, then 0x21..0x40.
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

;: Idle waits seen by the test waiter.
(define waits : i64
  0)

;: Count a wait; everything is scripted up front, so waiting never helps.
(define (count-wait [_context : i64] [_read : bool] [_write : bool]) : unit
  (set! waits (+ waits 1))
  (test.assert-true (< waits 64) "driver idled on a fully scripted peer"))

;: The waiter over the fake duplex.
(define (waiter) : ssh.Waiter
  (ssh.Waiter 0 count-wait))

;: The cancellation probe of these tests.
(define (never) : bool
  false)

;: A generous deadline; the fake duplex never blocks.
(define (conf) : ssh.Config
  (ssh.config 9223372036854775807 never))

;: The requested endpoint of every case: alice at example.com port 22.
(define (endpoint) : ssh.Endpoint
  (ssh.Endpoint "alice" "example.com" (parse.KnownHostsHostName) 22))

;: A plain known_hosts row for the recorded host key under a marker.
(define (host-row [marker : String]) : String
  (let
    [blob (kx.hex-bytes (cx.host-blob))]
    (str_cat.str-cat
      marker
      "example.com ssh-ed25519 "
      (hosts.key-base64 (buf.as-bytes (& blob)))
      "\n")))

;: A row pinning a different Ed25519 key for the same host.
(define (other-row) : String
  "example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILtyRJKCHiFT+JGfG4Ks3U/mF+IMzUg+UzRkUwbD+r09\n")

;: The canonical public blob of the clear key fixture.
(define (client-blob) : buf.ByteBuf
  (match (b64.decode
    (buf.bytes-slice-view (buf.str-as-bytes (& public-key)) 0 68)
    51)
    [(Base64DecodeOk data) data]
    [_ (io.panic "invalid public fixture")]))

;: Unlock the clear Ed25519 fixture.
(define (unlocked) : private_key.Key
  (let
    [attempts (private_key.attempts 0)]
    [config (conf)]
    (match (private_key.unlock-within
      (buf.str-as-bytes (& clear-key))
      private_key.no-passphrase
      (&mut attempts)
      config.deadline
      config.work)
      [(Unlocked key) key]
      [(UnlockedRsa other)
        (private_key.close-rsa-key other)
        (io.panic "clear key fixture is Ed25519")]
      [(Rejected _) (io.panic "clear key fixture rejected")])))

;: Script the recorded exchange and return the server under its keys.
(define (script! [service : bool]) : tx.Peer
  (tx.reset! 4096 4096)
  (set! draws 0)
  (set! waits 0)
  (cx.script-exchange! (cx.reply 0))
  (let
    [p (cx.vector-peer)]
    (when service (ux.script-service! (&mut p) "ssh-ed25519"))
    p))

;: A stable code for a decision; -1 when the failure is not about trust.
(define (trust-code [f : (& ssh.Failure)]) : i64
  (match f
    [(HostNotTrusted trust)
      (test.assert-true
        (and
          (> (string.string-length (& trust.fingerprint)) 7)
          (string.eq (string.slice-view (& trust.fingerprint) 0 7) "SHA256:"))
        "redacted fingerprint of the offered key")
      (match (& trust.decision)
        [(Unknown e)
          (test.assert-true
            (> (string.string-length (& e.key-base64)) 0)
            "enrollment fields without writing them")
          7]
        [(Changed) 4]
        [(Revoked) 2]
        [_ 0])]
    [_ -1]))

;: The handshake with the given known_hosts snapshot must fail with `code`.
(cfg
  test
  (define (check-untrusted [rows : String] [code : i64]) : unit
    (let
      [p (script! false)]
      (tx.release!)
      (tx.close-peer p))
    (let
      [sources (array (buf.from-bytes (buf.str-as-bytes (& rows))))]
      (match (ssh.exchanger-with (& (endpoint)) (& sources) fixed-ephemeral)
        [(NoExchanger _) (test.assert-true false "valid policy")]
        [(Exchanger x)
          (match (ssh.handshake (cx.open-transport) x (& (waiter)) (& (conf)))
            [(Established t k)
              (tr.close t)
              (client.close-exchanger k)
              (test.assert-true false "untrusted host admitted")]
            [(HandshakeFailed why)
              (test.assert-i64-eq (trust-code (& why)) code "trust decision")
              (test.assert-i64-eq tx.closes 1 "closed once")
              (cx.check-client-exchange! true false)
              (test.assert-i64-eq
                tx.sink-pos
                tx.sink-len
                "no NEWKEYS or userauth bytes")])]))))

;: Establish under a trusted pin, then authenticate with the scripted replies.
(cfg
  test
  (define (login [replies : (& bytes)] [success : bool]) : ssh.AuthStep
    (let
      [p (script! true)]
      [blob (client-blob)]
      [row (host-row "")]
      [sources (array (buf.from-bytes (buf.str-as-bytes (& row))))]
      (tx.peer-send-bytes! (&mut p) replies)
      (when success (tx.peer-send! (&mut p) (ux.success-hex)))
      (tx.release!)
      (with
        ([key (unlocked) private_key.close-key])
        (match (ssh.exchanger-with (& (endpoint)) (& sources) fixed-ephemeral)
          [(NoExchanger _)
            (tx.close-peer p)
            (ssh.LoginFailed (ssh.HostPolicyInvalid))]
          [(Exchanger x)
            (match (ssh.handshake (cx.open-transport) x (& (waiter)) (& (conf)))
              [(HandshakeFailed why)
                (tx.close-peer p)
                (ssh.LoginFailed why)]
              [(Established t k)
                (cx.check-client-exchange! true true)
                (let
                  [result
                    (keys.authenticate
                      t
                      k
                      "alice"
                      (private_key.context (&mut key))
                      (& (waiter))
                      (& (conf)))]
                  (tx.expect-sealed!
                    (&mut p)
                    (ux.service-request-hex)
                    "one ssh-userauth SERVICE_REQUEST")
                  (ux.expect-sealed-bytes!
                    (&mut p)
                    (& (ux.request-prefix false "ssh-ed25519" (& blob)))
                    "public-key probe for the unlocked key")
                  (when
                    success
                    (let
                      [signed (tx.client-sealed (&mut p))]
                      [prefix (ux.request-prefix true "ssh-ed25519" (& blob))]
                      [n (buf.len (& prefix))]
                      (test.assert-i64-eq
                        (buf.len (& signed))
                        (+ n 87)
                        "one Ed25519 signature string")
                      (test.assert-true
                        (ua.same-bytes?
                          (buf.bytes-slice-view (buf.as-bytes (& signed)) 0 n)
                          (buf.as-bytes (& prefix)))
                        "signed request prefix")))
                  (tx.close-peer p)
                  result)])])))))

(test ssh-client-unknown-host (check-untrusted "" 7))

(test ssh-client-changed-host (check-untrusted (other-row) 4))

(test
  ssh-client-revoked-host
  (check-untrusted (str_cat.str-cat (host-row "") (host-row "@revoked ")) 2))

(test
  ssh-client-invalid-policy
  (let
    [row (host-row "")]
    [sources (array (buf.from-bytes (buf.str-as-bytes (& row))))]
    [nowhere (ssh.Endpoint "alice" "" (parse.KnownHostsHostName) 22)]
    (match (ssh.exchanger (& nowhere) (& sources))
      [(Exchanger x)
        (client.close-exchanger x)
        (test.assert-true false "empty host admitted")]
      [(NoExchanger why)
        (test.assert-true
          (match why
            [(HostPolicyInvalid) true]
            [_ false])
          "invalid known_hosts snapshot")])))

(test
  ssh-client-login
  (let
    [blob (client-blob)]
    [probe (ux.pk-ok "ssh-ed25519" (& blob))]
    (match (login (buf.as-bytes (& probe)) true)
      [(LoginFailed why) (test.assert-true false (ssh.failure-label (& why)))]
      [(NeedIdentities u)
        (ssh.close-userauth u)
        (test.assert-true false "pending after authenticate")]
      [(NeedSignature u request)
        (ua.close-sign-request request)
        (ssh.close-userauth u)
        (test.assert-true false "pending after authenticate")]
      [(LoggedIn done)
        (test.assert-true
          (string.eq (ua.connection-user (& done.connection)) "alice")
          "authenticated user")
        (test.assert-i64-eq tx.closes 0 "connection still open")
        (ssh.close-authenticated done)
        (test.assert-i64-eq tx.closes 1 "closed once")])))

(test
  ssh-client-auth-refused
  (let
    [refused (kx.hex-bytes (ux.failure-hex))]
    (match (login (buf.as-bytes (& refused)) false)
      [(LoggedIn done)
        (ssh.close-authenticated done)
        (test.assert-true false "refused key authenticated")]
      [(NeedIdentities u)
        (ssh.close-userauth u)
        (test.assert-true false "pending after authenticate")]
      [(NeedSignature u request)
        (ua.close-sign-request request)
        (ssh.close-userauth u)
        (test.assert-true false "pending after authenticate")]
      [(LoginFailed why)
        (test.assert-true
          (match why
            [(AuthRefused (AllCandidatesRefused)) true]
            [_ false])
          "every candidate refused")
        (test.assert-i64-eq tx.closes 1 "closed once")])))