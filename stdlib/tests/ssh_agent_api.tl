(import stdlib.ssh_agent as agent)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_wire_core as wire)
(import stdlib.local_ipc as ipc)
(import stdlib.local_ipc_fake as fake)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.string)
(import stdlib.time)
(cfg test (import stdlib.thread))
(cfg (all test (not windows)) (import stdlib.fs))
(cfg (all test (not windows)) (import stdlib.str_cat))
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

(define (public-ed) : buf.ByteBuf
  (match (key.encode-ed25519
    (buf.str-as-bytes "12345678901234567890123456789012")
    (& (wire.default-limits)))
    [(Bytes blob) blob]
    [_ (io.panic "fixture Ed25519")]))

(define (public-rsa) : buf.ByteBuf
  (let
    [exponent (put (buf.new) 3)]
    [modulus (put (buf.append-string (put (buf.new) 128) "RSA modulus") 19)]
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

(define (signed-frame [algorithm : (& str)] [signature : (& bytes)]) : buf.ByteBuf
  (let
    [blob
      (wire.push-string
        (wire.push-string (buf.new) (buf.str-as-bytes algorithm))
        signature)]
    (frame (& (wire.push-string (put (buf.new) 14) (buf.as-bytes (& blob)))))))

(define (preimage) : buf.ByteBuf
  (buf.append-string (put (buf.from-string "session") 0) "exact"))

(define (signature-ed) : buf.ByteBuf
  (buf.from-string
    "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))

(define (append [out : buf.ByteBuf] [part : buf.ByteBuf]) : buf.ByteBuf
  (buf.append-bytes out (buf.as-bytes (& part))))

(define (script) : buf.ByteBuf
  (let
    [ed (signature-ed)]
    [short (put (buf.new) 200)]
    (append
      (append
        (append (identities) (signed-frame "ssh-ed25519" (buf.as-bytes (& ed))))
        (signed-frame "rsa-sha2-256" (buf.as-bytes (& short))))
      (signed-frame "rsa-sha2-512" (buf.str-as-bytes "1234567890123")))))

(define (sign-request [blob : (& buf.ByteBuf)] [flags : i64]) : buf.ByteBuf
  (let
    [input (preimage)]
    (frame
      (&
        (wire.push-uint32
          (wire.push-string
            (wire.push-string (put (buf.new) 13) (buf.as-bytes blob))
            (buf.as-bytes (& input)))
          flags)))))

(define (expected-requests) : buf.ByteBuf
  (append
    (append
      (append (frame (& (put (buf.new) 11))) (sign-request (& (public-ed)) 0))
      (sign-request (& (public-rsa)) 2))
    (sign-request (& (public-rsa)) 4)))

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
(define (run-script [connection : (&mut ipc.LocalIpcConnection)]) : unit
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
            2
            "identity count")
          (check (agent.enumerate! (&mut provider) (&mut call)) "invalid-state")
          (let
            [identities (agent.identity-view (& provider))]
            [ed (credentials.identity-token (& (array-ref identities 0)))]
            [rsa (credentials.identity-token (& (array-ref identities 1)))]
            [short (put (agent.zero-buffer 12) 200)]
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
            (checked-signature
              (agent.sign!
                (&mut provider)
                rsa
                RsaSha256
                (buf.as-bytes (& input))
                (&mut call))
              (buf.as-bytes (& short)))
            (checked-signature
              (agent.sign!
                (&mut provider)
                rsa
                RsaSha512
                (buf.as-bytes (& input))
                (&mut call))
              (buf.str-as-bytes "1234567890123"))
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
(define cancel-source : credentials.Cancellation
  (credentials.cancellation))

(define (now [_ : i64]) : i64
  (time.ms-or (time.monotonic-ms) -1))

(define (read-once [_context : i64] [_handle : i64] [out : buf.ByteBuf]) : ipc.LocalIpcIoReply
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
    [length (buf.len (& (script)))]
    [expected (expected-requests)]
    (for [split (iterator.range 0 (+ length 1))]
      (with
        ([connection
            (fake-open (script) split)
            ipc.cleanup-local-ipc-connection])
        (run-script (&mut connection))
        (test.assert-true
          (not (ipc.connection-open? (& connection)))
          "connection closed")
        (test.assert-true
          (credentials.same-preimage?
            (buf.bytes-slice-view (buf.as-bytes (& tx)) 0 tx-count)
            (buf.as-bytes (& expected)))
          "exact wire requests"))
      (test.assert-i64-eq close-count 1 "one client close"))))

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
    "internal-corrupt"))

(define (expect-sign-failure [response : buf.ByteBuf] [expected : (& str)]) : unit
  (with
    ([connection
        (fake-open (append (identities) response) 0)
        ipc.cleanup-local-ipc-connection])
    (let
      [cancel (credentials.cancellation)]
      [call (control (& cancel))]
      [input (preimage)]
      (match (agent.open (&mut connection) (credentials.default-limits))
        [(Opened owner)
          (with
            ([provider owner agent.release-provider])
            (check (agent.enumerate! (&mut provider) (&mut call)) "done")
            (let
              [items (agent.identity-view (& provider))]
              [token (credentials.identity-token (& (array-ref items 1)))]
              (sign-failure
                (agent.sign!
                  (&mut provider)
                  token
                  RsaSha256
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
                    RsaSha256
                    (buf.as-bytes (& input))
                    (&mut call))
                  "stale"))))]
        [_ (io.panic "open fake endpoint")]))
    (test.assert-i64-eq close-count 1 "one close")))

(test
  agent-invalid-signatures
  (let
    [padding (put (buf.new) 0)]
    (expect-sign-failure (frame (& (put (buf.new) 5))) "refused")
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
      (signed-frame "rsa-sha2-256" (buf.str-as-bytes "12345678901234"))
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
    ([connection (fake-open (script) 0) ipc.cleanup-local-ipc-connection])
    (let
      [cancel (credentials.cancellation)]
      [enumeration (control (& cancel))]
      [signing (credentials.call-control (& cancel) (deadline) 220)]
      [input (preimage)]
      (match (agent.open (&mut connection) (credentials.default-limits))
        [(Opened owner)
          (with
            ([provider owner agent.release-provider])
            (check (agent.enumerate! (&mut provider) (&mut enumeration)) "done")
            (let
              [items (agent.identity-view (& provider))]
              [token (credentials.identity-token (& (array-ref items 1)))]
              (sign-failure
                (agent.sign!
                  (&mut provider)
                  token
                  RsaSha256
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
    [reply : buf.ByteBuf]) : unit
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
      [short (put (buf.new) 200)]
      (expect-request server (frame (& (put (buf.new) 11))) (identities))
      (expect-request
        server
        (sign-request (& ed) 0)
        (signed-frame "ssh-ed25519" (buf.as-bytes (& ed-signature))))
      (expect-request
        server
        (sign-request (& rsa) 2)
        (signed-frame "rsa-sha2-256" (buf.as-bytes (& short))))
      (expect-request
        server
        (sign-request (& rsa) 4)
        (signed-frame "rsa-sha2-512" (buf.str-as-bytes "1234567890123")))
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
        (run-script connection)
        (test.assert-i64-eq
          (thread.join-result-value-or
            (unsafe
              (thread.join worker))
            -1)
          0
          "fixture peer completion")])))

(cfg
  (all test (not windows))
  (define (fixture-dir) : String
    (let
      [root (fs.current-dir)]
      [target (str_cat.str-cat root "/target")]
      [exp (str_cat.str-cat (string.copy (& target)) "/exp")]
      [area (str_cat.str-cat (string.copy (& exp)) "/c168-agent")]
      [dir
        (str_cat.str-cat
          (string.copy (& area))
          "/a"
          (string.int->string (socket.process-id)))]
      (match (fs.try-mkdir-if-missing (& target))
        [(OkIoUnit) unit]
        [_ (io.panic "create fixture target")])
      (match (fs.try-mkdir-if-missing (& exp))
        [(OkIoUnit) unit]
        [_ (io.panic "create fixture experiment directory")])
      (match (fs.try-mkdir-if-missing (& area))
        [(OkIoUnit) unit]
        [_ (io.panic "create fixture scratch area")])
      (test.assert-i64-eq
        (socket.path-call 83 (& dir) 448 0)
        0
        "private fixture directory")
      dir)))

(cfg
  (not windows)
  (test
    agent-unix-domain-socket
    (let
      [dir (fixture-dir)]
      [path (socket.in-dir (& dir) "s")]
      [listener (socket.listen-at (& path) 1)]
      (with
        ([connection
            (socket.open-with
              (& path)
              (socket.mine)
              socket.peer-is-me
              (deadline)
              ipc.never-canceled)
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
      [endpoint : ipc.LocalIpcEndpoint (WindowsPipe name)]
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