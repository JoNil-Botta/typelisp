(import stdlib.ssh_agent as agent)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_wire_core as wire)
(import stdlib.local_ipc as ipc)
(import stdlib.local_ipc_fake as fake)
(import stdlib.byte_buf as buf)
(import stdlib.base64 as b64)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.string)
(import stdlib.time)
(cfg test (import stdlib.thread))
(cfg (all test (not windows)) (import stdlib.local_ipc_linux as linux))
(cfg (not windows) (import stdlib.tests.local_ipc_linux_api as socket))
(cfg windows (import stdlib.tests.local_ipc_windows_api as pipe))
(cfg windows (import stdlib.local_ipc_windows as windows))

(define (deadline) : i64
  (+ (time.ms-or (time.monotonic-ms) 0) 3000))

(define (control [cancel : (& r credentials.Cancellation)]) : (credentials.CallControl
    r)
  (credentials.call-control cancel (deadline) 4000000))

(define (check [status : credentials.Status] [expected : (& str)]) : unit
  (let
    [actual
      (match status
        [(Done) "done"]
        [(Failed why) (credentials.failure-label why)])]
    (test.assert-string-eq (& actual) expected "credential status")))

(define (put [out : buf.ByteBuf] [value : i64]) : buf.ByteBuf
  (wire.push-byte out value))

(define (frame [body : (& buf.ByteBuf)]) : buf.ByteBuf
  (buf.append-bytes (wire.push-uint32 (buf.new) body.len) (buf.as-bytes body)))

;; OpenSSL-generated public vectors. Keys and signatures are fixed test data.
;; Runtime tests use the in-process agent fixture and the library verifiers.
(define (vector-bytes [encoded : (& str)]) : buf.ByteBuf
  (match (b64.decode (buf.str-as-bytes encoded) 256)
    [(Base64DecodeOk decoded) decoded]
    [_ (io.panic "invalid fixture vector")]))

(define (public-ed) : buf.ByteBuf
  (let
    [public (vector-bytes "IsnIahHCkt3BvK55ys8spNhKLcGah3RMEZHTUPNs5DI=")]
    (match (key.encode-ed25519
      (buf.as-bytes (& public))
      (& (wire.default-limits)))
      [(Bytes blob) blob]
      [_ (io.panic "fixture Ed25519")])))

(define (public-rsa) : buf.ByteBuf
  (let
    [exponent (put (put (put (buf.new) 1) 0) 1)]
    [modulus
      (vector-bytes
        "v+oCw2bu30QKPJ+HWPYyJiIUMrDN9DcylTIp/Oj1vYnWc/+WIuCyNVHS5xpAyVu/LmyQVpyCz5GFKg/KcOXATYlcR3XLUD8mJW/03cmiUy0qY50m2w/WIUrhzNY8W3nEJrhxx5yKpauc+DrvbOg8yzHPfT65zG5H8FCa+Aaha1syOJXhX8+EOY8pdk8FzZWRDz0q1R+9tUXrDOT3UBAaoLY7Dk9WgeGBHOIFkjGj17Gqd7AxXOIRGuLKGEuyGa4vK8yMH8gd07VoFCg8MnzXnQz5jjhEXBEOp7SPVMMj/WXlRHrjijZIDNbG04SGF4Xo7Mi9Q0ekLXteBhH1QPfeHQ==")]
    (match (key.encode-rsa
      (buf.as-bytes (& exponent))
      (buf.as-bytes (& modulus))
      (& (wire.default-limits)))
      [(Bytes blob) blob]
      [_ (io.panic "fixture RSA")])))

(define (offer [reply : buf.ByteBuf] [blob : (& buf.ByteBuf)]) : buf.ByteBuf
  (wire.push-string
    (wire.push-string reply (buf.as-bytes blob))
    (buf.str-as-bytes "ignored\n")))

(define (identities) : buf.ByteBuf
  (frame
    (&
      (offer
        (offer (wire.push-uint32 (put (buf.new) 12) 2) (& (public-ed)))
        (& (public-rsa))))))

(define (public-ecdsa) : buf.ByteBuf
  (let
    [point
      (vector-bytes
        "BGsX0fLhLEJH+Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT+NC4v4af5uO5+tKfA+eFivOM1drMV7Oy7ZAaDe/UfU=")]
    (wire.push-string
      (wire.push-string
        (wire.push-string (buf.new) (buf.str-as-bytes "ecdsa-sha2-nistp256"))
        (buf.str-as-bytes "nistp256"))
      (buf.as-bytes (& point)))))

(define (signed-frame [algorithm : (& str)] [signature : (& bytes)]) : buf.ByteBuf
  (let
    [blob
      (wire.push-string
        (wire.push-string (buf.new) (buf.str-as-bytes algorithm))
        signature)]
    (frame (& (wire.push-string (put (buf.new) 14) (buf.as-bytes (& blob)))))))

(define (preimage) : buf.ByteBuf
  (buf.append-string (put (buf.from-string "session") 0) "exact"))

(define (short-preimage) : buf.ByteBuf
  (buf.append-string (preimage) "/121"))

(define (signature-ed) : buf.ByteBuf
  (vector-bytes
    "n/bDTPrGqJ1RoUaoodtmQQ0oZJ1KkxFi2ZSPb1Ob6qMxsiZr9KmNr7H3J8B8ZI0yScIg3t5p/kPxhWTwDaDVCg=="))

(define (signature-rsa) : buf.ByteBuf
  (vector-bytes
    "k3jNQ9huXuosKZhTEUIe+dbiX7xmAiMYkGhmNmSypcO27xpnFzwUgSUjghH+VaXNT14kROUOaeUMwGTYJVOIjghAvz7Rl6Gfhkn13/OgrEcr/1eKYpAYeyIPb0LaYkNXuyUcnY8K0+94ZNzXi/4pqbcWTsKYqAcTHCsz+zBtaCbPzle9uJxw49J4/MjisLDoywlLFLhy7Up6UXofAoag/u4iIoaZEJ0YrG0BFIc8i6zXW5+LxEhUhSWLzPU9bvIcbo5vhQgH04FfiJS4FDckvcZJwuZ2Pm9gpOY0o6PTUIrKRp2CQB+NNOiMxuXUc4IWzTCh9EkVdNj6VN8bFSclZg=="))

(define (signature-rsa-padded) : buf.ByteBuf
  (vector-bytes
    "AEeMl1OCJT/LtrFPCqR4S6rRlLmzCt3vKnKzLQtgXAsJBadu8LVb0i48CSdOBtigH+GWa7KH1iERKzR61usP9w8c4WpSXL+FLBDBebKrPVxtV1w5ejZL1lXf6UoPQuXUR3VLNpO/J/Gk4eLXD/GReOwFleE0/tTNu06l3A9j9lEbB1rPGeEHGXsMT/ko29ursfw5hZyJXI0yrYblwbdKVYT8jcs+BecLaoleRHxq4o1CpmqALqJdT7qTuiU87BhjjKPtHo7G2rYp6UvNXUbcYWGMTaTLM89wKzn4e6MpYM3OfhtwNFeAd+G/P5mlZMzfck0LV1OncA5DtEpZzC3GaA=="))

(define (wrong-signature-ed) : buf.ByteBuf
  (vector-bytes
    "bxb/qTYaDeUVAl9O8o7wo/Mw4miD5NI+nwbEv382V8BGjxIwqVe2Qpgd3U295qjKpCT3y0yjOJhg6ErnIg/dAw=="))

(define (wrong-signature-rsa) : buf.ByteBuf
  (vector-bytes
    "IcicO4Xa41XFHoznz0ESbj6KtkM12GDlMeivz8/u3NyLlByumyVrbKbRD98pXi4FlbnIBOPsN8gq1VTRFx+v1sVEA6ggBGz8tHAyaLCxgttP95J1UbKRMt3BDkgX8rIg/nDb5yiP4XXI0eeQy6S/LArIel05caO+uwicLHAxQvFZ90lM9AStN9D3kGa3gX1HH9DWCs76jgUMB5Tojp4oqpK2fCzpm8Yc1gYLJizZHqLoSSfzW11tfekjMsJwPAdiz/FkUMDXbiHZeQjIcmjtHemRorexUpiAv0Llc1od1jgfezE/DCRdqdjsgRc1enq/LvUlnwxZUAQGRrrFOXHI9Q=="))

(define (append [out : buf.ByteBuf] [part : buf.ByteBuf]) : buf.ByteBuf
  (buf.append-bytes out (buf.as-bytes (& part))))

(define (rsa-short-frame) : buf.ByteBuf
  (let
    [padded (signature-rsa-padded)]
    ;; Omit the leading zero octet, as allowed by RFC 8332.
    (signed-frame
      "rsa-sha2-256"
      (buf.bytes-slice-view (buf.as-bytes (& padded)) 1 255))))

(define (script [both-keys : bool]) : buf.ByteBuf
  (let
    [ed (signature-ed)]
    [rsa (signature-rsa)]
    [reply (signed-frame "ssh-ed25519" (buf.as-bytes (& ed)))]
    (if both-keys
      (append
        (append
          (append (identities) reply)
          (signed-frame "rsa-sha2-256" (buf.as-bytes (& rsa))))
        (rsa-short-frame))
      (append
        (frame
          (& (offer (wire.push-uint32 (put (buf.new) 12) 1) (& (public-ed)))))
        reply))))

(define (sign-request
  [blob : (& buf.ByteBuf)]
  [flags : i64]
  [input : buf.ByteBuf]) : buf.ByteBuf
  (frame
    (&
      (wire.push-uint32
        (wire.push-string
          (wire.push-string (put (buf.new) 13) (buf.as-bytes blob))
          (buf.as-bytes (& input)))
        flags))))

(define (expected-requests [both-keys : bool]) : buf.ByteBuf
  (let
    [out
      (append
        (frame (& (put (buf.new) 11)))
        (sign-request (& (public-ed)) 0 (preimage)))]
    (if both-keys
      (append
        (append out (sign-request (& (public-rsa)) 2 (preimage)))
        (sign-request (& (public-rsa)) 2 (short-preimage)))
      out)))

(define (checked-signature
  [result : credentials.SignResult]
  [expected : (& bytes)]) : unit
  (match result
    [(Signed signature)
      (test.assert-true
        (credentials.same-preimage?
          (credentials.signature-bytes (& signature))
          expected)
        "canonical signature")
      (credentials.wipe-signature signature)]
    [(SignFailed why) (io.panic (credentials.failure-label why))]))

(define (sign-failure [reply : credentials.SignResult] [expected : (& str)]) : unit
  (match reply
    [(Signed signature)
      (credentials.wipe-signature signature)
      (io.panic "bad agent reply accepted")]
    [(SignFailed why) (check (Failed why) expected)]))

;; Exercise the concrete registration and common driver over an arbitrary checked stream.
(define (run-script
  [connection : (&mut ipc.LocalIpcConnection)]
  [both-keys : bool]) : unit
  (let
    [cancel (credentials.cancellation)]
    [call (control (& cancel))]
    [input (preimage)]
    (match (agent.open connection (credentials.default-limits))
      [(Opened owner)
        (with
          ([provider owner agent.release-provider])
          (check (agent.enumerate! (&mut provider) (&mut call)) "done")
          (test.assert-i64-eq
            (length (agent.identity-view (& provider)))
            (if both-keys
              2
              1)
            "identity count")
          (check (agent.enumerate! (&mut provider) (&mut call)) "invalid-state")
          (let
            [identities (agent.identity-view (& provider))]
            [ed (credentials.identity-token (& (array-ref identities 0)))]
            [ed-blob (public-ed)]
            [ed-signature (signature-ed)]
            (test.assert-true
              (credentials.same-preimage?
                (credentials.identity-public-blob (& (array-ref identities 0)))
                (buf.as-bytes (& ed-blob)))
              "selected Ed25519 blob")
            (sign-failure
              (agent.sign!
                (&mut provider)
                ed
                RsaSha256
                (buf.as-bytes (& input))
                (&mut call))
              "unsupported")
            (checked-signature
              (agent.sign!
                (&mut provider)
                ed
                Ed25519
                (buf.as-bytes (& input))
                (&mut call))
              (buf.as-bytes (& ed-signature)))
            (when
              both-keys
              (let
                [items (agent.identity-view (& provider))]
                [rsa (credentials.identity-token (& (array-ref items 1)))]
                [exact (signature-rsa)]
                [normalized (signature-rsa-padded)]
                [short-input (short-preimage)]
                (sign-failure
                  (agent.sign!
                    (&mut provider)
                    rsa
                    RsaSha512
                    (buf.as-bytes (& input))
                    (&mut call))
                  "unsupported")
                (checked-signature
                  (agent.sign!
                    (&mut provider)
                    rsa
                    RsaSha256
                    (buf.as-bytes (& input))
                    (&mut call))
                  (buf.as-bytes (& exact)))
                (checked-signature
                  (agent.sign!
                    (&mut provider)
                    rsa
                    RsaSha256
                    (buf.as-bytes (& short-input))
                    (&mut call))
                  (buf.as-bytes (& normalized)))))
            (check (agent.close! (&mut provider)) "done")
            (sign-failure
              (agent.sign!
                (&mut provider)
                ed
                Ed25519
                (buf.as-bytes (& input))
                (&mut call))
              "stale")
            (check (agent.close! (&mut provider)) "stale")))]
      [(OpenFailed why) (io.panic (credentials.failure-label why))])))

;; The fake shares the checked IPC machinery with both native fixtures.
(define fake-id : i64
  (fake.new))
(define rx : buf.ByteBuf
  (buf.new))
(define tx : buf.ByteBuf
  (agent.zero-buffer 1024))
(define tx-count : i64
  0)
(define cursor : i64
  0)
(define boundary : i64
  0)
(define close-count : i64
  0)
(define cancel-in-read : bool
  false)
(define check-scrub : bool
  false)
(define pending-read-cancel : bool
  false)
(define pending-read-delay : bool
  false)
(define polls : i64
  0)
(define cancels : i64
  0)
(define cancel-source : credentials.Cancellation
  (credentials.cancellation))

(define (now [_ : i64]) : i64
  (time.ms-or (time.monotonic-ms) -1))

(define (read-once [_context : i64] [_handle : i64] [out : buf.ByteBuf]) : ipc.LocalIpcIoReply
  (when
    check-scrub
    (for [i (iterator.range 0 512)]
      (test.assert-i64-eq
        (cast (array-ref out.slots i) : i64)
        0
        "IPC staging wiped")))
  (when
    (or pending-read-cancel (and pending-read-delay (= polls 0)))
    (return (ipc.LocalIpcIoReply Pending out)))
  (when
    cancel-in-read
    (credentials.cancel! (& cancel-source))
    (return (ipc.LocalIpcIoReply (WouldBlock) out)))
  (let
    [remaining (- rx.len cursor)]
    [available
      (if (< cursor boundary)
        (- boundary cursor)
        remaining)]
    [count
      (if (< available out.len)
        available
        out.len)]
    (when (= count 0) (return (ipc.LocalIpcIoReply PeerClosed out)))
    (for [i (iterator.range 0 count)]
      (set! out (buf.set! out i (buf.ref (& rx) (+ cursor i)))))
    (+= cursor count)
    (ipc.LocalIpcIoReply (Progress count) out)))

(define (write-once [_context : i64] [_handle : i64] [out : buf.ByteBuf]) : ipc.LocalIpcIoReply
  (buf.bytes-set! (buf.as-mut-bytes (&mut tx)) tx-count (buf.ref (& out) 0))
  (+= tx-count 1)
  (ipc.LocalIpcIoReply (Progress 1) out))

(define (poll-read
  [_context : i64]
  [_handle : i64]
  [out : buf.ByteBuf]
  [ms : i64]) : ipc.LocalIpcIoReply
  (+= polls 1)
  (cond
    [(and pending-read-delay (> polls 1))
      (test.assert-i64-eq cancels 0 "the pending request was not canceled")
      (read-once 0 0 out)]
    [pending-read-delay
      (test.assert-i64-eq ms ipc.wait-slice-ms "first bounded wait")
      (match (time.sleep-ms ms)
        [(OkTimeUnit) unit]
        [_ (io.panic "fixture delay failed")])
      (ipc.LocalIpcIoReply Pending out)]
    [(= polls 1)
      (credentials.cancel! (& cancel-source))
      (ipc.LocalIpcIoReply Pending out)]
    [else
      (test.assert-i64-eq cancels 1 "pending operation canceled before drain")
      (test.assert-i64-eq ms ipc.teardown-slice-ms "separate teardown slice")
      (ipc.LocalIpcIoReply (IoFailed (ipc.make-error (Canceled) 0)) out)]))

(define (cancel-read [_context : i64] [_handle : i64]) : unit
  (+= cancels 1))

(define (close-once [_context : i64] [_handle : i64]) : ipc.LocalIpcStatus
  (+= close-count 1)
  (Ok))

(define (wait-slice
  [_context : i64]
  [_handle : i64]
  [_interest : i64]
  [ms : i64]) : ipc.LocalIpcWaitStep
  (let
    [_wait (time.sleep-ms ms)]
    unit)
  NotReady)

(define (fake-open [reply : buf.ByteBuf] [split : i64]) : ipc.LocalIpcConnection
  (let
    [base (fake.adapter fake-id)]
    [endpoint : ipc.LocalIpcEndpoint (UnixPath "/fake-agent")]
    (set! rx reply)
    (set! tx-count 0)
    (set! cursor 0)
    (set! boundary split)
    (set! close-count 0)
    (set! base.now-ms now)
    (set! base.read-once read-once)
    (set! base.write-once write-once)
    (when
      (or pending-read-cancel pending-read-delay)
      (set! polls 0)
      (set! cancels 0)
      (set! base.poll-pending poll-read)
      (set! base.cancel-pending cancel-read))
    (set! base.wait-ready wait-slice)
    (set! base.close close-once)
    (ipc.connect
      base
      (& endpoint)
      ipc.accept-any-peer
      (deadline)
      ipc.never-canceled
      64)))

(test
  agent-split-points
  (let
    [length (buf.len (& (script false)))]
    [expected (expected-requests false)]
    (for [split (iterator.range 0 (+ length 1))]
      (with
        ([connection
            (fake-open (script false) split)
            ipc.cleanup-local-ipc-connection])
        (run-script (&mut connection) false)
        (test.assert-true
          (not (ipc.connection-open? (& connection)))
          "connection closed")
        (test.assert-true
          (credentials.same-preimage?
            (buf.bytes-slice-view (buf.as-bytes (& tx)) 0 tx-count)
            (buf.as-bytes (& expected)))
          "exact wire requests"))
      (test.assert-i64-eq close-count 1 "one client close"))))

(test
  agent-verified-signatures
  (let
    [expected (expected-requests true)]
    (with
      ([connection (fake-open (script true) 0) ipc.cleanup-local-ipc-connection])
      (run-script (&mut connection) true)
      (test.assert-true
        (credentials.same-preimage?
          (buf.bytes-slice-view (buf.as-bytes (& tx)) 0 tx-count)
          (buf.as-bytes (& expected)))
        "exact Ed25519 and RSA requests, with no request for SHA-512"))))

(test
  agent-mixed-identities
  (let
    [ed (public-ed)]
    [unsupported (public-ecdsa)]
    [reply
      (frame
        (&
          (offer
            (offer (wire.push-uint32 (put (buf.new) 12) 2) (& unsupported))
            (& ed))))]
    [signature (signature-ed)]
    [expected (expected-requests false)]
    (with
      ([connection
          (fake-open
            (append
              reply
              (signed-frame "ssh-ed25519" (buf.as-bytes (& signature))))
            0)
          ipc.cleanup-local-ipc-connection])
      (run-script (&mut connection) false)
      (test.assert-true
        (credentials.same-preimage?
          (buf.bytes-slice-view (buf.as-bytes (& tx)) 0 tx-count)
          (buf.as-bytes (& expected)))
        "skipping ECDSA preserves the exact Ed25519 signing request"))))

(define (expect-enum-failure
  [reply : buf.ByteBuf]
  [expected : (& str)]
  [cancel : (& r credentials.Cancellation)]) : unit
  (with
    ([connection (fake-open reply 0) ipc.cleanup-local-ipc-connection])
    (let
      [call : (credentials.CallControl r) (control cancel)]
      (match (agent.open (&mut connection) (credentials.default-limits))
        [(Opened owner)
          (with
            ([provider owner agent.release-provider])
            (check (agent.enumerate! (&mut provider) (&mut call)) expected)
            (test.assert-i64-eq
              (length (agent.identity-view (& provider)))
              0
              "atomic enumeration")
            (check (agent.enumerate! (&mut provider) (&mut call)) "stale"))]
        [_ (io.panic "open fake endpoint")]))
    (test.assert-true
      (not (ipc.connection-open? (& connection)))
      "enumeration retires client")
    (test.assert-i64-eq close-count 1 "one close")))

(define (enum-failure [reply : buf.ByteBuf] [expected : (& str)]) : unit
  (expect-enum-failure reply expected (& cancel-source)))

(test
  agent-invalid-frames
  (enum-failure (buf.new) "stale")
  (enum-failure (put (buf.new) 0) "internal-corrupt")
  (enum-failure (wire.push-uint32 (buf.new) 0) "internal-corrupt")
  (enum-failure
    (wire.push-uint32 (buf.new) (+ agent.frame-max 1))
    "internal-corrupt")
  (enum-failure (wire.push-uint32 (buf.new) 1) "internal-corrupt")
  (enum-failure (frame (& (put (buf.new) 14))) "internal-corrupt")
  (enum-failure (frame (& (put (buf.new) 5))) "refused")
  (enum-failure (frame (& (put (put (buf.new) 5) 0))) "internal-corrupt")
  (enum-failure
    (frame (& (wire.push-uint32 (put (buf.new) 12) 33)))
    "resource-limit")
  (enum-failure
    (frame (& (put (wire.push-uint32 (put (buf.new) 12) 0) 1)))
    "internal-corrupt")
  (enum-failure
    (frame
      (&
        (offer
          (wire.push-uint32 (put (buf.new) 12) 1)
          (& (buf.from-string "bad key")))))
    "internal-corrupt")
  (enum-failure
    (frame
      (&
        (offer
          (offer (wire.push-uint32 (put (buf.new) 12) 2) (& (public-ed)))
          (& (public-ed)))))
    "internal-corrupt")
  (let
    [blob (public-ed)]
    [comment (agent.zero-buffer (+ agent.comment-max 1))]
    (enum-failure
      (frame
        (&
          (wire.push-string
            (wire.push-string
              (wire.push-uint32 (put (buf.new) 12) 1)
              (buf.as-bytes (& blob)))
            (buf.as-bytes (& comment)))))
      "internal-corrupt")))

(test
  agent-rejects-invalid-public-key
  (let
    [point (agent.zero-buffer 32)]
    [blob
      (match (key.encode-ed25519
        (buf.as-bytes (& point))
        (& (wire.default-limits)))
        [(Bytes data) data]
        [_ (io.panic "fixture Ed25519 encoding")])]
    (enum-failure
      (frame (& (offer (wire.push-uint32 (put (buf.new) 12) 1) (& blob))))
      "internal-corrupt")))

(define (verify-sign-failure
  [response : buf.ByteBuf]
  [expected : (& str)]
  [slot : i64]
  [algorithm : credentials.SignatureAlgorithm]
  [input : buf.ByteBuf]) : unit
  (with
    ([connection
        (fake-open (append (identities) response) 0)
        ipc.cleanup-local-ipc-connection])
    (let
      [cancel (credentials.cancellation)]
      [call (control (& cancel))]
      (match (agent.open (&mut connection) (credentials.default-limits))
        [(Opened owner)
          (with
            ([provider owner agent.release-provider])
            (check (agent.enumerate! (&mut provider) (&mut call)) "done")
            (let
              [items (agent.identity-view (& provider))]
              [token (credentials.identity-token (& (array-ref items slot)))]
              (sign-failure
                (agent.sign!
                  (&mut provider)
                  token
                  (credentials.copy-algorithm (& algorithm))
                  (buf.as-bytes (& input))
                  (&mut call))
                expected)
              (if (string.eq expected "refused")
                (test.assert-i64-eq
                  (length (agent.identity-view (& provider)))
                  2
                  "refusal leaves snapshot live")
                (sign-failure
                  (agent.sign!
                    (&mut provider)
                    token
                    (credentials.copy-algorithm (& algorithm))
                    (buf.as-bytes (& input))
                    (&mut call))
                  "stale"))))]
        [_ (io.panic "open fake endpoint")]))
    (test.assert-i64-eq close-count 1 "one close")))

(define (expect-sign-failure [response : buf.ByteBuf] [expected : (& str)]) : unit
  (verify-sign-failure response expected 1 RsaSha256 (preimage)))

(test
  agent-signature-must-match-key-and-preimage
  (let
    [ed (signature-ed)]
    [rsa (signature-rsa)]
    [ed-other (wrong-signature-ed)]
    [rsa-other (wrong-signature-rsa)]
    [wrong-preimage
      (buf.append-string (put (buf.from-string "session") 0) "other")]
    (verify-sign-failure
      (signed-frame "ssh-ed25519" (buf.as-bytes (& ed-other)))
      "internal-corrupt"
      0
      Ed25519
      (preimage))
    (verify-sign-failure
      (signed-frame "rsa-sha2-256" (buf.as-bytes (& rsa-other)))
      "internal-corrupt"
      1
      RsaSha256
      (preimage))
    (verify-sign-failure
      (signed-frame "ssh-ed25519" (buf.as-bytes (& ed)))
      "internal-corrupt"
      0
      Ed25519
      (buf.from-bytes (buf.as-bytes (& wrong-preimage))))
    (verify-sign-failure
      (signed-frame "rsa-sha2-256" (buf.as-bytes (& rsa)))
      "internal-corrupt"
      1
      RsaSha256
      wrong-preimage)))

(test
  agent-invalid-signatures
  (set! check-scrub true)
  (expect-sign-failure (frame (& (put (buf.new) 5))) "refused")
  (set! check-scrub false)
  (let
    [padding (put (buf.new) 0)]
    [oversized (agent.zero-buffer 257)]
    (expect-sign-failure (frame (& (put (buf.new) 6))) "internal-corrupt")
    (expect-sign-failure (identities) "internal-corrupt")
    (expect-sign-failure
      (signed-frame "ssh-rsa" (buf.str-as-bytes "123"))
      "internal-corrupt")
    (expect-sign-failure
      (signed-frame "rsa-sha2-512" (buf.str-as-bytes "123"))
      "internal-corrupt")
    (expect-sign-failure
      (signed-frame "rsa-sha2-256" (buf.str-as-bytes ""))
      "internal-corrupt")
    (expect-sign-failure
      (signed-frame "rsa-sha2-256" (buf.as-bytes (& padding)))
      "internal-corrupt")
    (expect-sign-failure
      (signed-frame "rsa-sha2-256" (buf.as-bytes (& oversized)))
      "internal-corrupt")))

(test
  agent-deadline-and-closed-handle
  (with
    ([connection (fake-open (identities) 0) ipc.cleanup-local-ipc-connection])
    (let
      [cancel (credentials.cancellation)]
      [call (credentials.call-control (& cancel) 0 4000000)]
      (match (agent.open (&mut connection) (credentials.default-limits))
        [(Opened owner)
          (with
            ([provider owner agent.release-provider])
            (check (agent.enumerate! (&mut provider) (&mut call)) "deadline")
            (test.assert-i64-eq tx-count 0 "expired call sent no request"))]
        [_ (io.panic "open fake endpoint")]))
    (match (agent.open (&mut connection) (credentials.default-limits))
      [(OpenFailed (Stale)) unit]
      [(Opened owner)
        (agent.release-provider owner)
        (io.panic "closed connection opened")]
      [(OpenFailed _) (io.panic "wrong closed outcome")])
    (test.assert-i64-eq close-count 1 "one close")))

(test
  agent-work-exhaustion-retires-stream
  (with
    ([connection (fake-open (script false) 0) ipc.cleanup-local-ipc-connection])
    (let
      [cancel (credentials.cancellation)]
      [enumeration (control (& cancel))]
      [too-small
        (credentials.call-control (& cancel) (deadline) agent.ed-signature-work)]
      [signing
        (credentials.call-control
          (& cancel)
          (deadline)
          (+ agent.ed-signature-work 280))]
      [input (preimage)]
      (match (agent.open (&mut connection) (credentials.default-limits))
        [(Opened owner)
          (with
            ([provider owner agent.release-provider])
            (check (agent.enumerate! (&mut provider) (&mut enumeration)) "done")
            (let
              [items (agent.identity-view (& provider))]
              [token (credentials.identity-token (& (array-ref items 0)))]
              (sign-failure
                (agent.sign!
                  (&mut provider)
                  token
                  Ed25519
                  (buf.as-bytes (& input))
                  (&mut too-small))
                "resource-limit")
              (test.assert-i64-eq
                tx-count
                5
                "verification work reserved before writing")
              (sign-failure
                (agent.sign!
                  (&mut provider)
                  token
                  Ed25519
                  (buf.as-bytes (& input))
                  (&mut signing))
                "resource-limit")
              (test.assert-true (> tx-count 5) "sign request was sent")
              (test.assert-i64-eq
                (length (agent.identity-view (& provider)))
                0
                "snapshot retired")
              (check (agent.close! (&mut provider)) "stale")))]
        [_ (io.panic "open fake endpoint")]))
    (test.assert-i64-eq close-count 1 "one close")))

(test
  agent-canceled-during-transfer
  (set! cancel-in-read true)
  (enum-failure (identities) "canceled")
  (set! cancel-in-read false)
  (set! cancel-source (credentials.cancellation))
  (test.assert-i64-eq cursor 0 "no response consumed"))

(test
  agent-canceled-while-pending
  (set! pending-read-cancel true)
  (enum-failure (identities) "canceled")
  (set! pending-read-cancel false)
  (set! cancel-source (credentials.cancellation))
  (test.assert-i64-eq polls 2 "one wait and one teardown poll")
  (test.assert-i64-eq cancels 1 "one cancellation request")
  (test.assert-i64-eq cursor 0 "no response consumed"))

(test
  agent-delayed-pending-response
  (set! pending-read-delay true)
  (with
    ([connection (fake-open (script false) 0) ipc.cleanup-local-ipc-connection])
    (run-script (&mut connection) false))
  (set! pending-read-delay false)
  (test.assert-i64-eq polls 2 "pending request completed on the second wait")
  (test.assert-i64-eq cancels 0 "caller deadline allowed the pending response"))

(test
  agent-endpoint-selection
  (match (agent.auth-sock false "")
    [(EndpointUnset) unit]
    [_ (io.panic "unset endpoint")])
  (match (agent.auth-sock true "")
    [(EndpointInvalid) unit]
    [_ (io.panic "empty endpoint")])
  (match (agent.endpoint "/path/../agent")
    [(EndpointInvalid) unit]
    [_ (io.panic "dot path")])
  (match (agent.endpoint "/path/agent\n")
    [(EndpointInvalid) unit]
    [_ (io.panic "control in path")])
  (match (agent.endpoint "\\\\server\\pipe\\agent")
    [(EndpointInvalid) unit]
    [_ (io.panic "remote pipe")])
  (match (agent.auth-sock true "/path/agent")
    [(Endpoint (UnixPath _)) unit]
    [_ (io.panic "Unix path")])
  (match (agent.endpoint "\\\\.\\pipe\\agent")
    [(Endpoint (WindowsPipe _)) unit]
    [_ (io.panic "local pipe")]))

(define (expect-endpoint-failure
  [kind : ipc.LocalIpcErrorKind]
  [expected : (& str)]) : unit
  (let
    [id (fake.new)]
    [code (ipc.error-kind-code kind)]
    [endpoint
      (match (agent.auth-sock true "/fake-agent")
        [(Endpoint selected) selected]
        [_ (io.panic "valid authorized path")])]
    (fake.push! id fake.queue-connect (+ 100 code))
    (with
      ([connection
          (ipc.connect
            (fake.adapter id)
            (& endpoint)
            ipc.accept-any-peer
            (deadline)
            ipc.never-canceled
            64)
          ipc.cleanup-local-ipc-connection])
      (match (ipc.connection-result (& connection))
        [(Err reported)
          (test.assert-i64-eq
            (ipc.error-kind-code reported.kind)
            code
            "detailed IPC failure")]
        [_ (io.panic "failed endpoint connected")])
      (match (agent.open (&mut connection) (credentials.default-limits))
        [(OpenFailed why) (check (Failed why) expected)]
        [(Opened owner)
          (agent.release-provider owner)
          (io.panic "failed endpoint registered")]))
    (test.assert-i64-eq
      (fake.get id fake.slot-connect-calls)
      1
      "no endpoint fallback")
    (test.assert-i64-eq
      (fake.get id fake.slot-close-calls)
      0
      "no client handle published")))

(test
  agent-endpoint-failures
  (expect-endpoint-failure Unavailable "unavailable")
  (expect-endpoint-failure PermissionDenied "refused")
  (expect-endpoint-failure PolicyRejected "refused")
  (expect-endpoint-failure TimedOut "deadline")
  (expect-endpoint-failure Canceled "canceled"))

(cfg
  (all test (not windows))
  (define (server-write [server : i64] [view : (& bytes)]) : i64
    (unsafe
      (socket.sys
        1
        server
        (cast (ptr->int (buf.bytes-data view)) : i64)
        (buf.bytes-length view)
        0))))

(cfg
  (all test (not windows))
  (define (server-read [server : i64] [view : (&mut bytes)]) : i64
    (unsafe
      (socket.sys
        0
        server
        (cast (ptr->int (buf.bytes-mut-data view)) : i64)
        (buf.bytes-mut-length view)
        0))))

(cfg
  (all test windows)
  (define (peer-is-me [peer : ipc.LocalIpcPeer]) : bool
    (and
      (= peer.process-id (cast (pipe.fixture-process-id) : i64))
      (>= peer.session-id 0))))

(cfg
  (all test windows)
  (define (server-write [server : i64] [view : (& bytes)]) : i64
    (let
      [done : (Array u32 1) (make-array u32 1)]
      (test.assert-true
        (!=
          0
          (unsafe
            (pipe.fixture-write
              server
              (cast (ptr->int (buf.bytes-data view)) : i64)
              (cast (buf.bytes-length view) : u32)
              (cast (ptr->int (ptr-addr-of done)) : i64)
              0)))
        "pipe write")
      (cast (array-ref done 0) : i64))))

(cfg
  (all test windows)
  (define (server-read [server : i64] [view : (&mut bytes)]) : i64
    (let
      [done : (Array u32 1) (make-array u32 1)]
      (test.assert-true
        (!=
          0
          (unsafe
            (pipe.fixture-read
              server
              (cast (ptr->int (buf.bytes-mut-data view)) : i64)
              (cast (buf.bytes-mut-length view) : u32)
              (cast (ptr->int (ptr-addr-of done)) : i64)
              0)))
        "pipe read")
      (cast (array-ref done 0) : i64))))

(cfg
  test
  (define (expect-request
    [server : i64]
    [request : buf.ByteBuf]
    [reply : buf.ByteBuf]
    [delay-ms : i64]) : unit
    (let
      [received (agent.zero-buffer request.len)]
      [end (deadline)]
      [offset : i64 0]
      (while (< offset request.len)
        (let
          [chunk
            (server-read
              server
              (buf.bytes-mut-slice-view
                (buf.as-mut-bytes (&mut received))
                offset
                (- request.len offset)))]
          (cond
            [(> chunk 0) (+= offset chunk)]
            [(and (= chunk -11) (< (now 0) end))
              (let
                [_wait (time.sleep-ms 1)]
                unit)]
            [else (io.panic "fixture request interrupted")])))
      (test.assert-true
        (credentials.same-preimage?
          (buf.as-bytes (& received))
          (buf.as-bytes (& request)))
        "exact native agent request")
      (when
        (> delay-ms 0)
        (match (time.sleep-ms delay-ms)
          [(OkTimeUnit) unit]
          [_ (io.panic "fixture delay failed")]))
      (test.assert-i64-eq
        (server-write server (buf.as-bytes (& reply)))
        reply.len
        "agent reply"))))

(cfg
  test
  (define (scripted-peer [server : i64]) : i64
    (let
      [ed (public-ed)]
      [rsa (public-rsa)]
      [ed-signature (signature-ed)]
      [rsa-signature (signature-rsa)]
      (expect-request
        server
        (frame (& (put (buf.new) 11)))
        (identities)
        (+ ipc.wait-slice-ms 50))
      (expect-request
        server
        (sign-request (& ed) 0 (preimage))
        (signed-frame "ssh-ed25519" (buf.as-bytes (& ed-signature)))
        0)
      (expect-request
        server
        (sign-request (& rsa) 2 (preimage))
        (signed-frame "rsa-sha2-256" (buf.as-bytes (& rsa-signature)))
        0)
      (expect-request
        server
        (sign-request (& rsa) 2 (short-preimage))
        (rsa-short-frame)
        0)
      0)))

(cfg
  test
  (define (native-exchange
    [connection : (&mut ipc.LocalIpcConnection)]
    [server : i64]) : unit
    (match (unsafe
      (thread.spawn scripted-peer server))
      [(ThreadSpawnErr _) (io.panic "start local fixture peer")]
      [(ThreadSpawnOk worker)
        (run-script connection true)
        (test.assert-i64-eq
          (thread.join-result-value-or
            (unsafe
              (thread.join worker))
            -1)
          0
          "fixture peer completion")])))

(cfg
  (not windows)
  (test
    agent-unix-domain-socket
    (let
      [dir (socket.scratch "ssh-agent")]
      [path (socket.in-dir (& dir) "s")]
      [endpoint
        (match (agent.auth-sock true (& path))
          [(Endpoint selected) selected]
          [_ (io.panic "authorized fixture socket path")])]
      [listener (socket.listen-at (& path) 1)]
      (with
        ([connection
            (ipc.connect
              (linux.adapter (socket.mine))
              (& endpoint)
              socket.peer-is-me
              (deadline)
              ipc.never-canceled
              64)
            ipc.cleanup-local-ipc-connection])
        (test.assert-true
          (ipc.connection-open? (& connection))
          "checked Unix peer")
        (let
          [server (socket.accept-one listener)]
          (test.assert-true (>= server 0) "accept fixture")
          (native-exchange (&mut connection) server)
          (socket.close-fd server)))
      (socket.close-fd listener)
      (socket.remove (& path))
      (socket.remove-dir (& dir)))))

(cfg
  windows
  (test
    agent-windows-named-pipe
    (let
      [name (pipe.pipe-name "ssh-agent")]
      [server (pipe.server-create (& name) 1)]
      [endpoint
        (match (agent.endpoint (& name))
          [(Endpoint selected) selected]
          [_ (io.panic "explicit fixture pipe name")])]
      (with
        ([connection
            (ipc.connect
              (windows.adapter)
              (& endpoint)
              peer-is-me
              (deadline)
              ipc.never-canceled
              64)
            ipc.cleanup-local-ipc-connection])
        (test.assert-true
          (ipc.connection-open? (& connection))
          "checked Windows peer")
        (pipe.server-accept server)
        (native-exchange (&mut connection) server))
      (pipe.server-close server))))