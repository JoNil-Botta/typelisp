;# One listening owner on a kernel-assigned port and one joined echo client.
(import stdlib.net)
(import stdlib.net_linux as linux)
(import stdlib.net_linux_sys as sys)
(import stdlib.local_ipc_linux as ipc)
(import stdlib.net.ip)
(import stdlib.byte_buf)
(import stdlib.thread)
(import stdlib.test)
(import stdlib.io)
(import stdlib.string)
(import stdlib.time)

(define (loopback [family : i64] [port : i64]) : net.SocketAddr
  (if (= family 4)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port))
    (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) port 0))))

(define (limits [ms : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline (+ (linux.now-ms 0) ms)) net.never-canceled 1024))

(define (canceled) : bool
  true)

(define (check-transfer [result : net.NetTransfer] [expected : i64]) : unit
  (test.assert-true
    (and (net.status-ok? result.status) (= result.count expected))
    "whole transfer"))

(define (check-io [result : net.NetIoResult] [expected : i64]) : unit
  (test.assert-true
    (and
      (net.status-ok? result.status)
      (not result.eof?)
      (= result.count expected))
    "stream progress"))

(define (same? [a : net.SocketAddr] [b : net.SocketAddr]) : bool
  (and
    (= (net.socket-addr-port a) (net.socket-addr-port b))
    (= (net.socket-addr-scope-id a) (net.socket-addr-scope-id b))
    (ip.ip-eq? (& (net.socket-addr-ip a)) (& (net.socket-addr-ip b)))))

(define (checked [r : net.SocketAddrResult]) : net.SocketAddr
  (match r
    [(Address a) a]
    [_ (io.panic "address query")]))

(define (expect-option [result : net.NetOptionResult] [value : i64]) : unit
  (test.assert-i64-eq
    (match result
      [(Option n) n]
      [_ -1])
    value
    "socket option"))

(define (client [packed : i64]) : i64
  (let
    [dst (loopback (/ packed 65536) (% packed 65536))]
    [api (linux.adapter)]
    [bytes (byte_buf.with-capacity 32769)]
    [budget (limits 5000)]
    (set! bytes.len 32769)
    (let
      [i : i64 0]
      (while (< i bytes.len)
        (set! (array-ref bytes.slots i) (cast (% i 251) : u8))
        (+= i 1)))
    (with
      ([stream
          (match (net.tcp-stream-connect api dst budget)
            [(StreamOk s) s]
            [_ (io.panic "connect")])
          net.cleanup-tcp-stream])
      (test.assert-true
        (same? (checked (net.tcp-stream-peer-address! (&mut stream))) dst)
        "peer")
      (expect-option
        (net.tcp-stream-set-option! (&mut stream) (net.UnicastHopLimit) 17)
        17)
      (expect-option
        (net.tcp-stream-get-option! (&mut stream) (net.UnicastHopLimit))
        17)
      (test.assert-true
        (match (net.tcp-stream-take-error! (&mut stream))
          [(NoError) true]
          [_ false])
        "no pending stream error")
      (let
        [src (checked (net.tcp-stream-local-address! (&mut stream)))]
        ;; This port belongs to the connected client and cannot accept a connection.
        (match (net.tcp-stream-connect api src budget)
          [(StreamError failure)
            (test.assert-i64-eq failure.code 111 "connection refused")]
          [(StreamOk s)
            (net.cleanup-tcp-stream s)
            (io.panic "unexpected connection")]))
      (with
        ([other
            (match (net.tcp-stream-duplicate! (&mut stream))
              [(StreamOk s) s]
              [_ (io.panic "dup")])
            net.cleanup-tcp-stream])
        (test.assert-true
          (match (net.tcp-stream-set-option! (&mut stream) (net.NoDelay) 1)
            [(Option n) (= n 1)]
            [_ false])
          "TCP_NODELAY")
        (test.assert-i64-eq
          (match (net.tcp-stream-get-option! (&mut other) (net.NoDelay))
            [(Option n) n]
            [_ -1])
          1
          "shared TCP_NODELAY")
        (check-transfer
          (net.tcp-stream-write-all!
            (&mut other)
            (byte_buf.as-bytes (& bytes))
            0
            32769
            budget)
          32769)
        (test.assert-true
          (net.status-ok?
            (net.tcp-stream-shutdown! (&mut other) (net.ShutdownWrite)))
          "shutdown write")
        (test.assert-true
          (net.status-ok?
            (net.tcp-stream-shutdown! (&mut other) (net.ShutdownWrite)))
          "repeat shutdown")
        (let
          [r
            (net.tcp-stream-try-write!
              (&mut stream)
              (byte_buf.as-bytes (& bytes))
              0
              1)]
          (test.assert-true
            (match r.status
              [(Err failure) (= failure.code 32)]
              [_ false])
            "live duplicate observes EPIPE without SIGPIPE"))
        (test.assert-true
          (net.status-ok? (net.tcp-stream-close! (&mut stream)))
          "close original")
        (check-transfer
          (net.tcp-stream-read-exact!
            (&mut other)
            (byte_buf.as-mut-bytes (&mut bytes))
            0
            32769
            budget)
          32769)
        (let
          [i : i64 0]
          (while (< i bytes.len)
            (test.assert-i64-eq
              (cast (array-ref bytes.slots i) : i64)
              (- 250 (% i 251))
              "echo data")
            (+= i 1)))))
    42))

(define (exchange [family : i64]) : unit
  (let
    [api (linux.adapter)]
    [budget (limits 5000)]
    [bytes (byte_buf.with-capacity 32769)]
    (set! bytes.len 32769)
    (with
      ([listener
          (match (net.tcp-listener-bind api (loopback family 0) budget)
            [(ListenerOk l) l]
            [_ (io.panic "listen")])
          net.cleanup-tcp-listener])
      (let
        [local (checked (net.tcp-listener-local-address! (&mut listener)))]
        [port (net.socket-addr-port local)]
        (test.assert-true
          (and (> port 0) (same? local (loopback family port)))
          "dynamic port")
        (expect-option
          (net.tcp-listener-set-option!
            (&mut listener)
            (net.UnicastHopLimit)
            23)
          23)
        (expect-option
          (net.tcp-listener-get-option! (&mut listener) (net.UnicastHopLimit))
          23)
        (test.assert-true
          (match (net.tcp-listener-take-error! (&mut listener))
            [(NoError) true]
            [_ false])
          "no pending listener error")
        (match (net.tcp-listener-bind api local budget)
          [(ListenerError failure)
            (test.assert-i64-eq failure.code 98 "address in use")]
          [(ListenerOk l)
            (net.cleanup-tcp-listener l)
            (io.panic "duplicate bind")])
        (match (net.tcp-listener-accept! (&mut listener) (limits 10))
          [(AcceptError failure)
            (test.assert-true
              (match failure.kind
                [(TimedOut) true]
                [_ false])
              "accept deadline")]
          [(AcceptOk s _)
            (net.cleanup-tcp-stream s)
            (io.panic "unexpected child")])
        (match (net.tcp-listener-accept!
          (&mut listener)
          (net.NetLimits budget.deadline canceled budget.work))
          [(AcceptError failure)
            (test.assert-true
              (match failure.kind
                [(Canceled) true]
                [_ false])
              "accept cancellation")]
          [(AcceptOk s _)
            (net.cleanup-tcp-stream s)
            (io.panic "canceled accept returned a stream")])
        (match (unsafe
          (thread.spawn client (+ (* family 65536) port)))
          [(ThreadSpawnErr _) (io.panic "spawn")]
          [(ThreadSpawnOk worker)
            (match (net.tcp-listener-accept! (&mut listener) budget)
              [(AcceptError _) (io.panic "accept")]
              [(AcceptOk stream peer)
                (with
                  ([child stream net.cleanup-tcp-stream])
                  (test.assert-true
                    (same?
                      peer
                      (checked (net.tcp-stream-peer-address! (&mut child))))
                    "accept address")
                  (test.assert-true
                    (same?
                      local
                      (checked (net.tcp-stream-local-address! (&mut child))))
                    "accepted local address")
                  (let
                    [peek
                      (net.tcp-stream-peek!
                        (&mut child)
                        (byte_buf.as-mut-bytes (&mut bytes))
                        0
                        1
                        budget)]
                    (test.assert-true
                      (and (net.status-ok? peek.status) (= peek.count 1))
                      "peek"))
                  (check-transfer
                    (net.tcp-stream-read-exact!
                      (&mut child)
                      (byte_buf.as-mut-bytes (&mut bytes))
                      0
                      32769
                      budget)
                    32769)
                  (let
                    [i : i64 0]
                    (while (< i bytes.len)
                      (set!
                        (array-ref bytes.slots i)
                        (- (cast 250 : u8) (array-ref bytes.slots i)))
                      (+= i 1)))
                  (let
                    [r
                      (net.tcp-stream-read!
                        (&mut child)
                        (byte_buf.as-mut-bytes (&mut bytes))
                        0
                        1
                        budget)]
                    (test.assert-true
                      (and (net.status-ok? r.status) r.eof? (= r.count 0))
                      "EOF"))
                  (check-transfer
                    (net.tcp-stream-write-all!
                      (&mut child)
                      (byte_buf.as-bytes (& bytes))
                      0
                      32769
                      budget)
                    32769))])
            (test.assert-i64-eq
              (thread.join-result-value-or
                (unsafe
                  (thread.join worker))
                -1)
              42
              "join echo client")])))))

;; The recorder forwards every call to the kernel and never changes a result.
;; Buffer options are set on fresh sockets before bind/connect. The listening
;; socket's receive buffer is inherited by the child.
(defstruct KernelSend
  (fd i64)
  (submitted i64)
  (sent i64)
  (calls i64))

(define kernel-send : KernelSend
  (KernelSend -1 0 0 0))

(unsafe
  (define (set-buffer-option
    [fd : i64]
    [level : i64]
    [option : i64]
    [value : i32]) : unit
    (test.assert-i64-eq
      (unsafe
        (syscall 54 fd level option (ptr->int (ptr-addr-of value)) 4))
      0
      "configure short-send sockets")))

(define (backpressure-host
  [nr : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]) : i64
  (let
    [raw
      (unsafe
        (sys.host-raw nr a b c d e f))]
    (when
      (and (= nr 41) (>= raw 0))
      (unsafe
        (set-buffer-option raw 1 7 4096) ;; SO_SNDBUF
        (set-buffer-option raw 1 8 4096) ;; SO_RCVBUF
        (set-buffer-option raw 6 2 1200))) ;; TCP_MAXSEG
    (when
      (and (>= raw 0) (or (= nr 41) (= nr 288) (= nr 72)))
      (test.assert-i64-eq
        (unsafe
          (syscall 72 raw 1 0))
        1
        "FD_CLOEXEC")
      (test.assert-true
        (!=
          (bit-and
            (unsafe
              (syscall 72 raw 3 0))
            2048)
          0)
        "O_NONBLOCK"))
    (when
      (= nr 44)
      (set! kernel-send (KernelSend a c raw (+ kernel-send.calls 1))))
    raw))

(define (short-send [family : i64]) : unit
  (let
    [api
      (unsafe
        (linux.adapter-with-host
          (sys.Host (sys.Injected backpressure-host) linux.now-ms)))]
    [budget (limits 5000)]
    [payload (byte_buf.with-capacity 16384)]
    [received (byte_buf.with-capacity 2)]
    (set! payload.len 16384)
    (set! (array-ref payload.slots 0) (cast 71 : u8))
    (set! (array-ref payload.slots 1) (cast 83 : u8))
    (set! received.len 2)
    (set! kernel-send (KernelSend -1 0 0 0))
    (with
      ([listener
          (match (net.tcp-listener-bind api (loopback family 0) budget)
            [(ListenerOk l) l]
            [_ (io.panic "short-send listener")])
          net.cleanup-tcp-listener]
        [alias
          (match (net.tcp-listener-duplicate! (&mut listener))
            [(ListenerOk l) l]
            [_ (io.panic "duplicate listener")])
          net.cleanup-tcp-listener]
        [client
          (match (net.tcp-stream-connect
            api
            (checked (net.tcp-listener-local-address! (&mut listener)))
            budget)
            [(StreamOk s) s]
            [_ (io.panic "short-send connect")])
          net.cleanup-tcp-stream]
        [client-alias
          (match (net.tcp-stream-duplicate! (&mut client))
            [(StreamOk s) s]
            [_ (io.panic "duplicate client")])
          net.cleanup-tcp-stream])
      (with
        ([peer
            (match (net.tcp-listener-accept! (&mut alias) budget)
              [(AcceptOk s _) s]
              [_ (io.panic "duplicate accept")])
            net.cleanup-tcp-stream]
          [peer-alias
            (match (net.tcp-stream-duplicate! (&mut peer))
              [(StreamOk s) s]
              [_ (io.panic "duplicate peer")])
            net.cleanup-tcp-stream])
        (match (net.tcp-listener-try-accept! (&mut listener))
          [(AcceptError failure)
            (test.assert-true
              (match failure.kind
                [(WouldBlock) true]
                [_ false])
              "listener duplicate consumed the queued connection")]
          [(AcceptOk s _)
            (net.cleanup-tcp-stream s)
            (io.panic "listener queue was not shared")])
        (let
          [result
            (net.tcp-stream-try-write!
              (&mut client)
              (byte_buf.as-bytes (& payload))
              0
              payload.len)]
          (test.assert-i64-eq kernel-send.calls 1 "one native send")
          (test.assert-i64-eq
            kernel-send.submitted
            payload.len
            "whole range submitted to sendto")
          (test.assert-true
            (and
              (> kernel-send.sent 2)
              (< kernel-send.sent kernel-send.submitted))
            "kernel sendto returned a positive short count")
          (check-io result kernel-send.sent))
        (check-io
          (net.tcp-stream-peek!
            (&mut peer)
            (byte_buf.as-mut-bytes (&mut received))
            0
            1
            budget)
          1)
        (test.assert-i64-eq
          (cast (array-ref received.slots 0) : i64)
          71
          "peek first byte")
        (check-transfer
          (net.tcp-stream-read-exact!
            (&mut peer-alias)
            (byte_buf.as-mut-bytes (&mut received))
            0
            1
            budget)
          1)
        (test.assert-i64-eq
          (cast (array-ref received.slots 0) : i64)
          71
          "duplicate reads peeked byte")
        (check-transfer
          (net.tcp-stream-read-exact!
            (&mut peer)
            (byte_buf.as-mut-bytes (&mut received))
            1
            1
            budget)
          1)
        (test.assert-i64-eq
          (cast (array-ref received.slots 1) : i64)
          83
          "original reads next byte")
        ;; Closing the last reference with unread data sends TCP RST.
        (test.assert-true
          (net.status-ok? (net.tcp-stream-close! (&mut peer-alias)))
          "close peer alias")
        (test.assert-true
          (net.status-ok? (net.tcp-stream-close! (&mut peer)))
          "close peer with unread data"))
      (test.assert-true
        (match (unsafe
          (sys.wait-one
            (sys.Host (sys.Kernel) linux.now-ms)
            kernel-send.fd
            100
            true))
          [(Complete) true]
          [_ false])
        "reset readiness")
      (test.assert-true
        (match (net.tcp-stream-take-error! (&mut client-alias))
          [(SocketError failure) (= failure.code 104)]
          [_ false])
        "duplicate consumes ECONNRESET")
      (test.assert-true
        (match (net.tcp-stream-take-error! (&mut client))
          [(NoError) true]
          [_ false])
        "original observes cleared SO_ERROR"))))

(define wait-fd : i64
  -1)
(define wait-entries : i64
  0)
(define observed-entry : i64
  0)
(define wait-canceled : i64
  0)
(define wait-ready : bool
  false)
(define wait-closes : i64
  0)
(define wait-token : i64
  -1)

(define (cancel-wait?) : bool
  (=
    (unsafe
      (atomic-load (ptr-addr-of wait-canceled)))
    1))

(define (wait-host
  [nr : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]) : i64
  (let
    [poll? (= nr 7)]
    (when
      poll?
      (let
        [pollfd
          (unsafe
            (ptr-read (int->ptr (cast a : u64) : (Ptr ipc.LinuxPollFd))))]
        (unsafe
          (atomic-store! (ptr-addr-of wait-fd) (cast pollfd.fd : i64)))
        (let
          [_entry
            (unsafe
              (atomic-fetch-add! (ptr-addr-of wait-entries) 1))]
          unit)))
    (let
      [raw
        (unsafe
          (sys.host-raw nr a b c d e f))]
      (when poll? (set! wait-ready (= raw 1)))
      (when
        (= nr 3)
        (let
          [_count
            (unsafe
              (atomic-fetch-add! (ptr-addr-of wait-closes) 1))]
          unit))
      raw)))

(define (wait-adapter [api : net.NetAdapter]) : net.NetAdapter
  (net.NetAdapter
    api.context
    api.now-ms
    (lambda ([ctx : i64] [req : net.NetRequest] [buffer : byte_buf.ByteBuf]) : net.NetReply
      (let
        [reply (api.dispatch ctx req buffer)]
        (match reply.step
          [(Created token) (set! wait-token token)]
          [_ unit])
        reply))))

(defstruct WaitActor
  (api net.NetAdapter)
  (token i64)
  (dst net.SocketAddr)
  (tid i64)
  (deadline i64)
  (revoke? bool))

(define (wake-waiter [address : i64]) : i64
  (let
    [actor
      (unsafe
        (ptr-read (int->ptr (cast address : u64) : (Ptr WaitActor))))]
    [path
      (io.c-string
        (&
          (string.concat3
            "/proc/self/task/"
            (string.int->string actor.tid)
            "/syscall")))]
    [proc
      (unsafe
        (syscall 2 (ptr->int (__tl_array-data path)) 524288 0))]
    [line : u16 0]
    [fd : i64 -1]
    [lease-observed? : bool true]
    (test.assert-true (>= proc 0) "open waiter syscall file")
    ;; The handoff identifies the adapter's descriptor. Reading syscall 7
    ;; establishes kernel entry before the other thread changes any state.
    (while (and (< fd 0) (< (linux.now-ms 0) actor.deadline))
      (let
        [entry
          (unsafe
            (atomic-load (ptr-addr-of wait-entries)))]
        (when
          (> entry 0)
          (let
            [count
              (unsafe
                (syscall 17 proc (ptr->int (ptr-addr-of line)) 2 0))]
            (test.assert-i64-eq count 2 "read waiter syscall")
            ;; ASCII "7 " in the low two bytes on x86-64.
            (when
              (and
                (= line 8247)
                (=
                  entry
                  (unsafe
                    (atomic-load (ptr-addr-of wait-entries)))))
              (set! observed-entry entry)
              (set!
                fd
                (unsafe
                  (atomic-load (ptr-addr-of wait-fd)))))))
        (when
          (< fd 0)
          (let
            [_slept (time.sleep-ms 1)]
            unit))))
    (test.assert-i64-eq
      (unsafe
        (syscall 3 proc))
      0
      "close waiter syscall file")
    (test.assert-true (>= fd 0) "waiter entered native poll")
    (if actor.revoke?
      (let
        [req (net.request (net.Close) (net.Listener) actor.token)]
        [reply (actor.api.dispatch actor.api.context req (byte_buf.new))]
        (test.assert-true
          (match reply.step
            [(Complete) true]
            [_ false])
          "same-token close completed")
        ;; Only a wake on the observed slice proves that the lease was
        ;; still active when this actor ran. Inspect that evidence after join.
        (set!
          lease-observed?
          (and
            (= reply.calls 0)
            (=
              (unsafe
                (syscall 72 fd 1 0))
              1))))
      (unsafe
        (atomic-store! (ptr-addr-of wait-canceled) 1)))
    ;; Submit a connection to wake poll. The listener can close as soon as
    ;; it wakes, so the actor only needs the kernel to queue the handshake.
    (let
      [host (sys.Host (sys.Kernel) linux.now-ms)]
      [client
        (unsafe
          (sys.open-socket host 4 (net.Stream)))]
      (test.assert-true (>= client 0) "open wake client")
      (let
        [raw
          (unsafe
            (sys.address-result host client actor.dst false))]
        (test.assert-true (or (= raw 0) (= raw -115)) "submit wake connection"))
      (test.assert-i64-eq
        (unsafe
          (sys.close-fd host client))
        0
        "close wake client"))
    (if lease-observed?
      42
      43)))

(define (readiness-trial [revoke? : bool] [deadline : i64]) : bool
  (let
    [api
      (unsafe
        (linux.adapter-with-host
          (sys.Host (sys.Injected wait-host) linux.now-ms)))]
    [budget (net.NetLimits (net.Deadline deadline) cancel-wait? 256)]
    (set! wait-fd -1)
    (set! wait-entries 0)
    (set! observed-entry 0)
    (set! wait-canceled 0)
    (set! wait-ready false)
    (set! wait-closes 0)
    (with
      ([listener
          (match (net.tcp-listener-bind
            (wait-adapter api)
            (loopback 4 0)
            budget)
            [(ListenerOk l) l]
            [_ (io.panic "wait listener")])
          net.cleanup-tcp-listener])
      (let
        [local (checked (net.tcp-listener-local-address! (&mut listener)))]
        ;; The actor borrows this immutable stack record until the joined exit.
        [actor
          (WaitActor
            api
            wait-token
            local
            (unsafe
              (syscall 186))
            deadline
            revoke?)]
        (match (unsafe
          (thread.spawn wake-waiter (cast (ptr->int (ptr-addr-of actor)) : i64)))
          [(ThreadSpawnErr _) (io.panic "spawn wait actor")]
          [(ThreadSpawnOk worker)
            (let
              [reply (net.tcp-listener-accept! (&mut listener) budget)]
              (test.assert-true
                (match (unsafe
                  (thread.wait-for (& worker) 2000))
                  [(ThreadWaitReady) true]
                  [_ false])
                "wait actor finished")
              (let
                [outcome
                  (thread.join-result-value-or
                    (unsafe
                      (thread.join worker))
                    -1)]
                [same-slice? (and wait-ready (= observed-entry wait-entries))]
                (test.assert-true
                  (or (= outcome 42) (= outcome 43))
                  "join wait actor")
                (when
                  same-slice?
                  (test.assert-i64-eq
                    outcome
                    42
                    "close deferred with live leased descriptor"))
                (match reply
                  [(AcceptOk s _)
                    (net.cleanup-tcp-stream s)
                    (io.panic "wait published a child after cancel or revoke")]
                  [(AcceptError failure)
                    (test.assert-true
                      (match failure.kind
                        [(Canceled) (not revoke?)]
                        [(Closed) revoke?]
                        [_ false])
                      "accept stopped after native wait")])
                (when
                  revoke?
                  (test.assert-i64-eq
                    wait-closes
                    1
                    "wait lease closed exactly once")
                  (test.assert-i64-eq
                    (unsafe
                      (syscall 72 wait-fd 1 0))
                    -9
                    "leased descriptor closed")
                  (test.assert-true
                    (match (net.tcp-listener-try-accept! (&mut listener))
                      [(AcceptError failure)
                        (match failure.kind
                          [(Closed) true]
                          [_ false])]
                      [(AcceptOk s _)
                        (net.cleanup-tcp-stream s)
                        false])
                    "revoked owner stays closed"))
                same-slice?))])))))

(define (readiness-race [revoke? : bool]) : unit
  (let
    [deadline (+ (linux.now-ms 0) 5000)]
    [observed? : bool false]
    ;; Scheduling can let a slice expire between /proc observation and wake.
    ;; Each inconclusive trial disposes of its listener before the next bind.
    (while (and (not observed?) (< (linux.now-ms 0) deadline))
      (set! observed? (readiness-trial revoke? deadline)))
    (test.assert-true
      observed?
      "handoff and readiness in one observed native poll")))

(define (main) : i64
  (exchange 4)
  (exchange 6)
  (short-send 4)
  (short-send 6)
  (readiness-race false)
  (readiness-race true)
  42)