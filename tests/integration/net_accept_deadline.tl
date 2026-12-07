;# A connection the kernel accepted is handed over even when the accept
;# deadline passes during child setup, and its client reads the reply (#10893).
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.test)
(cfg (not windows) (import stdlib.net_linux as sockets))
(cfg (not windows) (import stdlib.net_linux_sys as sys))
(cfg windows (import stdlib.net_windows as sockets))

;: The accept deadline on the injected clock.
(define deadline : i64
  100)

;: 0 outside an accept dispatch, 1 before its pre-dispatch limit check, 2 after.
(define phase : i64
  0)

;: Before the deadline, except inside an accept dispatch once its single
;: pre-dispatch check has read the clock: from then on the deadline is past.
(define (now-ms [_ : i64]) : i64
  (cond
    [(= phase 1)
      (set! phase 2)
      0]
    [(= phase 2) (+ deadline 1)]
    [else 0]))

(cfg
  windows
  (define (native-dispatch
    [context : i64]
    [req : net.NetRequest]
    [buffer : byte_buf.ByteBuf]) : net.NetReply
    (let
      [calls : i64 0]
      [step
        (unsafe
          (sockets.dispatch-step
            (net.NetAdapter context now-ms native-dispatch)
            req
            (&mut buffer)
            (&mut calls)))]
      (net.NetReply step buffer calls))))

;: The real socket adapter, with every limit check reading the injected clock.
;: On Windows the platform factory loads the Winsock table first.
(define (native-adapter) : net.NetAdapter
  (cfg
    windows
    (let
      [loaded (sockets.adapter)]
      (test.assert-i64-eq loaded.context 0 "Winsock table loaded")
      (net.NetAdapter 0 now-ms native-dispatch))
    (unsafe
      (sockets.adapter-with-host (sys.Host (sys.Kernel) now-ms)))))

;: Arm the clock for the duration of each accept dispatch.
(define (server-adapter) : net.NetAdapter
  (let
    [inner (native-adapter)]
    (net.NetAdapter
      inner.context
      now-ms
      (lambda ([context : i64]
        [req : net.NetRequest]
        [buffer : byte_buf.ByteBuf]) : net.NetReply
        (match req.operation
          [(Accept) (set! phase 1)]
          [_ unit])
        (let
          [reply (inner.dispatch context req buffer)]
          (set! phase 0)
          reply)))))

(define (client-limits) : net.NetLimits
  (net.NetLimits
    (net.Deadline (+ (sockets.now-ms 0) 10000))
    net.never-canceled
    1024))

(define (check-transfer [result : net.NetTransfer] [expected : i64]) : unit
  (test.assert-true
    (and (net.status-ok? result.status) (= result.count expected))
    "whole transfer"))

(define (main) : i64
  (let
    [bytes (byte_buf.with-capacity 4)]
    (set! bytes.len 4)
    (with
      ([listener
          (match (net.tcp-listener-bind
            (server-adapter)
            (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
            (net.default-limits))
            [(ListenerOk l) l]
            [_ (io.panic "listen")])
          net.cleanup-tcp-listener])
      (let
        [local
          (match (net.tcp-listener-local-address! (&mut listener))
            [(Address a) a]
            [_ (io.panic "listener address")])]
        (with
          ([client
              (match (net.tcp-stream-connect
                (sockets.adapter)
                local
                (client-limits))
                [(StreamOk s) s]
                [_ (io.panic "connect")])
              net.cleanup-tcp-stream])
          (set! (array-ref bytes.slots 0) (cast 1 : u8))
          (check-transfer
            (net.tcp-stream-write-all!
              (&mut client)
              (byte_buf.as-bytes (& bytes))
              0
              4
              (client-limits))
            4)
          (match (net.tcp-listener-accept!
            (&mut listener)
            (net.NetLimits (net.Deadline deadline) net.never-canceled 1024))
            [(AcceptError _)
              (io.panic "kernel-accepted peer dropped at the deadline")]
            [(AcceptOk stream _)
              (with
                ([child stream net.cleanup-tcp-stream])
                (check-transfer
                  (net.tcp-stream-read-exact!
                    (&mut child)
                    (byte_buf.as-mut-bytes (&mut bytes))
                    0
                    4
                    (net.default-limits))
                  4)
                (test.assert-true
                  (= (array-ref bytes.slots 0) (cast 1 : u8))
                  "request reached the accepted child")
                (set! (array-ref bytes.slots 0) (cast 2 : u8))
                (check-transfer
                  (net.tcp-stream-write-all!
                    (&mut child)
                    (byte_buf.as-bytes (& bytes))
                    0
                    4
                    (net.default-limits))
                  4))])
          (set! (array-ref bytes.slots 0) (cast 0 : u8))
          (check-transfer
            (net.tcp-stream-read-exact!
              (&mut client)
              (byte_buf.as-mut-bytes (&mut bytes))
              0
              4
              (client-limits))
            4)
          (test.assert-true
            (= (array-ref bytes.slots 0) (cast 2 : u8))
            "client reads the server reply"))))
    42))