;# Real Windows TCP echo, backpressure and readiness ownership on loopback.
(import stdlib.net)
(import stdlib.net_windows as windows)
(cfg windows (import stdlib.net_windows_winsock as ws))
(cfg windows (import stdlib.net_windows_socket as core))
(cfg windows (import stdlib.net_windows_tcp as tcp))
(import stdlib.net.ip)
(import stdlib.byte_buf)
(cfg windows (import stdlib.iterator))
(import stdlib.thread)
(import stdlib.test)
(import stdlib.io)

(define (loopback [family : i64] [port : i64]) : net.SocketAddr
  (if (= family 4)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port))
    (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) port 0))))

(define (limits [ms : i64]) : net.NetLimits
  (net.NetLimits
    (net.Deadline (+ (windows.now-ms 0) ms))
    net.never-canceled
    1024))

(define (check-transfer [result : net.NetTransfer] [expected : i64]) : unit
  (test.assert-true
    (and (net.status-ok? result.status) (= result.count expected))
    "whole transfer"))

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
    [api (windows.adapter)]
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
            (test.assert-i64-eq failure.code 10061 "connection refused")]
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
        (test.assert-true
          (net.status-ok? (net.tcp-stream-close! (&mut stream)))
          "close original")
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
              (&mut other)
              (byte_buf.as-bytes (& bytes))
              0
              1)]
          (test.assert-true
            (match r.status
              [(Err failure) (= failure.code 10058)]
              [_ false])
            "send after shutdown"))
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

(define cancel-at : i64
  0)

(define (accept-canceled?) : bool
  (>= (windows.now-ms 0) cancel-at))

;; Use a separate native peer so only the fixture can request an abortive close.
(cfg
  windows
  (define (reset-peer!
    [listener : (&mut net.TcpListener)]
    [address : net.SocketAddr]) : unit
    (with
      ([lease
          (match (ws.winsock-acquire)
            [(WinsockAcquired l) l]
            [_ (io.panic "reset peer lease")])
          ws.cleanup-winsock-lease])
      (let
        [table
          (match (unsafe
            (ws.winsock-table-for-lease (& lease)))
            [(WinsockTableOk t) t]
            [_ (io.panic "reset peer table")])]
        [family (net.address-family address)]
        [socket
          (match (unsafe
            (ws.winsock-create-socket-with-lease
              (& lease)
              (if (= family 4)
                2
                23)
              1
              6
              (ptr-null : (MutPtr ws.WinsockProtocolInfoW))
              (cast 0 : u32)
              (cast 129 : u32)))
            [(WinsockSocketOk s) s]
            [_ (io.panic "reset peer socket")])]
        [linger : (Array u16 2) (array (cast 1 : u16) (cast 0 : u16))]
        [req (net.request (net.Create) (net.Stream) 0)]
        [calls : i64 0]
        [api (windows.adapter)]
        (set! req.limits (limits 5000))
        (set! req.address address)
        (test.assert-true
          (net.status-ok?
            (unsafe
              (core.prepare-socket api table socket req (&mut calls))))
          "nonblocking reset peer")
        (test.assert-i64-eq
          (cast
            (unsafe
              (table.set-option
                socket
                65535
                128
                (ptr-cast (ptr-addr-of linger) : (Ptr u8))
                4))
            : i64)
          0
          "SO_LINGER for abortive peer")
        (test.assert-true
          (net.status-ok?
            (unsafe
              (tcp.connect
                api
                req
                (&mut calls)
                table
                socket
                (core.encode address)
                family)))
          "connect reset peer")
        (with
          ([child
              (match (net.tcp-listener-accept! listener req.limits)
                [(AcceptOk s _) s]
                [_ (io.panic "reuse listener after cancellation")])
              net.cleanup-tcp-stream])
          (test.assert-i64-eq
            (cast
              (unsafe
                (table.close socket))
              : i64)
            0
            "abort peer")
          (let
            [buf (byte_buf.with-capacity 1)]
            (set! buf.len 1)
            (let
              [r
                (net.tcp-stream-read!
                  (&mut child)
                  (byte_buf.as-mut-bytes (&mut buf))
                  0
                  1
                  req.limits)]
              (test.assert-true
                (and
                  (= r.count 0)
                  (not r.eof?)
                  (match r.status
                    [(Err e)
                      (and
                        (= e.code 10054)
                        (match e.kind
                          [(ConnectionReset) true]
                          [_ false])
                        (match e.domain
                          [(WindowsWsa) true]
                          [_ false]))]
                    [_ false]))
                "abortive peer reports WSAECONNRESET"))))))))

(define (exchange [family : i64]) : unit
  (let
    [api (windows.adapter)]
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
            (test.assert-i64-eq failure.code 10048 "address in use")]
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
        (set! cancel-at (+ (windows.now-ms 0) 50))
        (match (net.tcp-listener-accept!
          (&mut listener)
          (net.NetLimits
            (net.Deadline (+ cancel-at 5000))
            accept-canceled?
            1024))
          [(AcceptError e)
            (test.assert-true
              (match e.kind
                [(Canceled) true]
                [_ false])
              "canceled loopback accept")]
          [(AcceptOk s _)
            (net.cleanup-tcp-stream s)
            (io.panic "unexpected peer")])
        (cfg windows (reset-peer! (&mut listener) local) unit)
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

;; The observers forward to the real provider. Install them before creating
;; owners and restore the immutable table after the only worker has joined.
(cfg
  windows
  (define native-table : ws.WinsockTableResult
    (ws.WinsockTableErr (ws.WinsockLeaseInvalid))))

(cfg
  windows
  (define (native) : ws.WinsockTable
    (match (& native-table)
      [(WinsockTableOk table) table]
      [_ (io.panic "native Winsock table")])))

(cfg
  windows
  (define select-calls : i64
    0))
(cfg
  windows
  (define close-calls : i64
    0))
(cfg
  windows
  (define cleanup-calls : i64
    0))
(cfg
  windows
  (define send-calls : i64
    0))
(cfg
  windows
  (define sent-bytes : i64
    0))
(cfg
  windows
  (define send-blocked? : bool
    false))
(cfg
  windows
  (define inject-short-send? : bool
    false))
(cfg
  windows
  (define cancel-in-select? : bool
    false))
(cfg
  windows
  (define stream-cancel-at : i64
    0))
(cfg
  windows
  (define race-deadline : i64
    0))
(cfg
  windows
  (define race-stage : i64
    0))

(cfg
  windows
  (define (await-stage [expected : i64]) : unit
    (while (!=
      (unsafe
        (atomic-load (ptr-addr-of race-stage)))
      expected)
      (test.assert-true
        (< (windows.now-ms 0) race-deadline)
        "readiness lease handshake deadline"))))

(cfg
  windows
  (define (read-canceled?) : bool
    (>= (windows.now-ms 0) stream-cancel-at)))

(cfg
  windows
  (define (observe-select
    [nfds : i32]
    [reads : (MutPtr ws.WinsockFdSet)]
    [writes : (MutPtr ws.WinsockFdSet)]
    [excepts : (MutPtr ws.WinsockFdSet)]
    [timeout : (Ptr ws.WinsockTimeval)])
    (:export-symbol "tcp_loopback_observe_select") : i32
    (let
      [table (native)]
      (when
        (> race-deadline 0)
        ;; Pause under dispatch's claim so close must defer cleanup. Forward
        ;; after revocation to prove the native descriptor is still usable.
        (unsafe
          (atomic-store! (ptr-addr-of race-stage) 1))
        (await-stage 2))
      (unsafe
        (test.assert-true
          (and
            (= (deref timeout).seconds 0)
            (> (deref timeout).microseconds 0)
            (<= (deref timeout).microseconds 100000))
          "native select slice is positive and bounded")
        (when
          (> race-deadline 0)
          (test.assert-true
            (>=
              (- race-deadline (windows.now-ms 0))
              (/ (+ (cast (deref timeout).microseconds : i64) 999) 1000))
            "native select fits the original race deadline")))
      ;; Arm the clock probe within this readiness dispatch so it becomes
      ;; true while the native select is waiting on the empty stream.
      (when
        cancel-in-select?
        (let
          [entered (windows.now-ms 0)]
          [micros
            (cast
              (unsafe
                (deref timeout).microseconds)
              : i64)]
          (set! stream-cancel-at (+ entered (/ (+ micros 1999) 2000)))
          (test.assert-true
            (< entered stream-cancel-at)
            "uncanceled at readiness entry")))
      (+= select-calls 1)
      (let
        [rc
          (unsafe
            (table.select nfds reads writes excepts timeout))]
        (when
          cancel-in-select?
          (test.assert-i64-eq (cast rc : i64) 0 "empty stream select times out")
          (test.assert-true
            (read-canceled?)
            "cancellation became due during native select"))
        rc))))

(cfg
  windows
  (define (observe-close [socket : u64])
    (:export-symbol "tcp_loopback_observe_close") : i32
    (let
      [table (native)]
      (unsafe
        (atomic-add! (ptr-addr-of close-calls) 1))
      (let
        [rc
          (unsafe
            (table.close socket))]
        (when
          (> race-deadline 0)
          (test.assert-i64-eq (cast rc : i64) 0 "close retained descriptor"))
        rc))))

(cfg
  windows
  (define (observe-cleanup)
    (:export-symbol "tcp_loopback_observe_cleanup") : i32
    (let
      [table (native)]
      (unsafe
        (atomic-add! (ptr-addr-of cleanup-calls) 1))
      (let
        [rc
          (unsafe
            (table.cleanup))]
        (when
          (> race-deadline 0)
          (test.assert-i64-eq (cast rc : i64) 0 "release retained startup"))
        rc))))

(cfg
  windows
  (define (observe-send
    [socket : u64]
    [bytes : (Ptr u8)]
    [count : i32]
    [flags : i32])
    (:export-symbol "tcp_loopback_observe_send") : i32
    (when
      inject-short-send?
      (test.assert-i64-eq (cast count : i64) 8 "injected send request")
      (return 3))
    (let
      [table (native)]
      (test.assert-true
        (and (> count 0) (<= (cast count : i64) net.stream-transfer-max))
        "native send stays within the public chunk cap")
      (when
        (= send-calls 0)
        (let
          [size : i32 4096]
          (test.assert-i64-eq
            (cast
              (unsafe
                (table.set-option
                  socket
                  65535
                  4097
                  (ptr-cast (ptr-addr-of size) : (Ptr u8))
                  4))
              : i64)
            0
            "set SO_SNDBUF")))
      (+= send-calls 1)
      (let
        [rc
          (unsafe
            (table.send socket bytes count flags))]
        (cond
          [(> rc 0) (+= sent-bytes (cast rc : i64))]
          [(and
              (= rc -1)
              (=
                (unsafe
                  (table.last-error))
                10035))
            (set! send-blocked? true)]
          [else unit])
        rc))))

;; Address-only COFF relocations to these exact local C-ABI entry points.
;; Reading the address words as the corresponding table field types keeps the
;; observer setup independent of PE exports and additional import symbols.
(cfg windows (extern select-code (:symbol "tcp_loopback_observe_select") : u8))
(cfg windows (extern send-code (:symbol "tcp_loopback_observe_send") : u8))
(cfg windows (extern close-code (:symbol "tcp_loopback_observe_close") : u8))
(cfg
  windows
  (extern cleanup-code (:symbol "tcp_loopback_observe_cleanup") : u8))

(cfg
  windows
  (define (install-observers!) : unit
    (unsafe
      (let
        [table (ws.winsock-read-published-table)]
        [select-address (ptr-addr-of select-code)]
        [close-address (ptr-addr-of close-code)]
        [send-address (ptr-addr-of send-code)]
        [cleanup-address (ptr-addr-of cleanup-code)]
        (set! native-table (ws.WinsockTableOk table))
        (set!
          table.select
          (ptr-read
            (ptr-cast
              (ptr-addr-of select-address)
              : (Ptr
                (CFunc
                  unsafe-non-null
                  (->
                    i32
                    (MutPtr ws.WinsockFdSet)
                    (MutPtr ws.WinsockFdSet)
                    (MutPtr ws.WinsockFdSet)
                    (Ptr ws.WinsockTimeval)
                    i32))))))
        (set!
          table.close
          (ptr-read
            (ptr-cast
              (ptr-addr-of close-address)
              : (Ptr (CFunc unsafe-non-null (-> u64 i32))))))
        (set!
          table.cleanup
          (ptr-read
            (ptr-cast
              (ptr-addr-of cleanup-address)
              : (Ptr (CFunc unsafe-non-null (-> i32))))))
        (set!
          table.send
          (ptr-read
            (ptr-cast
              (ptr-addr-of send-address)
              : (Ptr (CFunc unsafe-non-null (-> u64 (Ptr u8) i32 i32 i32))))))
        (ws.winsock-write-published-table! table)))))

(cfg
  windows
  (define (read-byte!
    [stream : (&mut net.TcpStream)]
    [bytes : (&mut byte_buf.ByteBuf)]
    [budget : net.NetLimits]) : net.NetIoResult
    (net.tcp-stream-read! stream (byte_buf.as-mut-bytes bytes) 0 1 budget)))

(cfg
  windows
  (define (blocked-stream! [stream : (&mut net.TcpStream)]) : unit
    (let
      [bytes (byte_buf.with-capacity 1)]
      [deadline (+ (windows.now-ms 0) 250)]
      [before select-calls]
      (set! bytes.len 1)
      (let
        [r
          (read-byte!
            stream
            (&mut bytes)
            (net.NetLimits (net.Deadline deadline) net.never-canceled 1024))]
        (test.assert-true
          (and
            (= r.count 0)
            (not r.eof?)
            (match r.status
              [(Err e)
                (match e.kind
                  [(TimedOut) true]
                  [_ false])]
              [_ false])
            (>= (windows.now-ms 0) deadline)
            (> select-calls before))
          "blocked stream read reaches native select and its deadline"))
      (let
        [cancel-deadline (+ (windows.now-ms 0) 5000)]
        [budget
          (net.NetLimits (net.Deadline cancel-deadline) read-canceled? 1024)]
        [before-cancel select-calls]
        (set! stream-cancel-at 0)
        (let
          [r (read-byte! stream (&mut bytes) budget)]
          (test.assert-true
            (and (canceled-read? r) (= select-calls before-cancel))
            "pre-canceled read skips native select"))
        (set! stream-cancel-at cancel-deadline)
        (set! cancel-in-select? true)
        (let
          [r (read-byte! stream (&mut bytes) budget)]
          (test.assert-true
            (and (canceled-read? r) (= select-calls (+ before-cancel 1)))
            "blocked stream cancels after one bounded native select"))
        (set! cancel-in-select? false)))))

(cfg
  windows
  (define (canceled-read? [r : net.NetIoResult]) : bool
    (and
      (= r.count 0)
      (not r.eof?)
      (match r.status
        [(Err e)
          (match e.kind
            [(Canceled) true]
            [_ false])]
        [_ false]))))

(cfg
  windows
  (define (check-injected-short-send! [token : i64]) : unit
    (let
      [bytes (byte_buf.with-capacity 8)]
      [req (net.request (net.Write) (net.Stream) token)]
      (set! req.limits (limits 5000))
      (set! bytes.len 8)
      (set! inject-short-send? true)
      (let
        [reply (windows.dispatch 0 req bytes)]
        (set! inject-short-send? false)
        (test.assert-i64-eq reply.calls 1 "one injected send attempt")
        (match reply.step
          [(Data 3 false) unit]
          [_ (io.panic "Winsock positive short return normalizes to Data(3)")])))))

(cfg
  windows
  (define (backpressure!
    [sender : (&mut net.TcpStream)]
    [peer : (&mut net.TcpStream)]) : unit
    (let
      [size : i64 1048576]
      [bytes (byte_buf.with-capacity size)]
      (set! bytes.len size)
      (for [i (iterator.range 0 size)]
        (set! (array-ref bytes.slots i) (cast (% i 251) : u8)))
      (set! send-calls 0)
      (set! sent-bytes 0)
      (set! send-blocked? false)
      ;; Leave the peer undrained until write-all returns its committed prefix.
      (let
        [before select-calls]
        [deadline (+ (windows.now-ms 0) 500)]
        [budget (net.NetLimits (net.Deadline deadline) net.never-canceled 1024)]
        [result
          (net.tcp-stream-write-all!
            sender
            (byte_buf.as-bytes (& bytes))
            0
            size
            budget)]
        (test.assert-true
          (and
            (>= (windows.now-ms 0) deadline)
            (> result.count 0)
            (< result.count size)
            (= result.count sent-bytes)
            (> send-calls 1)
            send-blocked?
            (> select-calls before)
            (match result.status
              [(Err e)
                (match e.kind
                  [(TimedOut) true]
                  [_ false])]
              [_ false]))
          "public write-all times out after committed native sends and backpressure")
        (test.assert-true
          (net.status-ok? (net.tcp-stream-shutdown! sender (net.ShutdownWrite)))
          "finish the committed prefix")
        (let
          [drain-budget (limits 5000)]
          ;; Clear the source pattern so missing receive writes cannot pass.
          (for [i (iterator.range 0 result.count)]
            (set! (array-ref bytes.slots i) (cast 255 : u8)))
          (check-transfer
            (net.tcp-stream-read-exact!
              peer
              (byte_buf.as-mut-bytes (&mut bytes))
              0
              result.count
              drain-budget)
            result.count)
          (for [i (iterator.range 0 result.count)]
            (test.assert-i64-eq
              (cast (array-ref bytes.slots i) : i64)
              (% i 251)
              "committed prefix byte"))
          (let
            [tail (read-byte! peer (&mut bytes) drain-budget)]
            (test.assert-true
              (and (net.status-ok? tail.status) (= tail.count 0) tail.eof?)
              "EOF immediately after the committed prefix")))))))

(cfg
  windows
  (define (wait-worker [token : i64]) : i64
    (let
      [req (net.request (net.WaitRead) (net.Stream) token)]
      (set! req.value 100)
      (set!
        req.limits
        (net.NetLimits (net.Deadline race-deadline) net.never-canceled 16))
      (let
        [reply (windows.dispatch 0 req (byte_buf.new))]
        (if (and
          (= reply.calls 1)
          (match reply.step
            [(Blocked) true]
            [_ false]))
          42
          -1)))))

(cfg
  windows
  (define (expect-revoked [reply : net.NetReply]) : unit
    (test.assert-true
      (and
        (= reply.calls 0)
        (match reply.step
          [(Failed e)
            (match e.kind
              [(Closed) true]
              [_ false])]
          [_ false]))
      "revoked token cannot dispatch or close again")))

(cfg
  windows
  (define (check-cleanup-counts [expected-close : i64] [expected-cleanup : i64]) : unit
    (test.assert-i64-eq
      (unsafe
        (atomic-load (ptr-addr-of close-calls)))
      expected-close
      "native closesocket count")
    (test.assert-i64-eq
      (unsafe
        (atomic-load (ptr-addr-of cleanup-calls)))
      expected-cleanup
      "native WSACleanup count")))

(cfg
  windows
  (define (close-during-wait! [token : i64]) : unit
    (let
      [close (net.request (net.Close) (net.Stream) token)]
      [probe (net.request (net.PeerAddress) (net.Stream) token)]
      [closed
        (unsafe
          (atomic-load (ptr-addr-of close-calls)))]
      [cleaned
        (unsafe
          (atomic-load (ptr-addr-of cleanup-calls)))]
      (set! race-deadline (+ (windows.now-ms 0) 5000))
      (unsafe
        (atomic-store! (ptr-addr-of race-stage) 0))
      (match (unsafe
        (thread.spawn wait-worker token))
        [(ThreadSpawnErr _) (io.panic "spawn readiness waiter")]
        [(ThreadSpawnOk worker)
          (await-stage 1)
          (let
            [reply (windows.dispatch 0 close (byte_buf.new))]
            (test.assert-true
              (and
                (= reply.calls 0)
                (net.status-ok? (net.step-status reply.step)))
              "close revokes token and defers native cleanup"))
          (expect-revoked (windows.dispatch 0 probe (byte_buf.new)))
          (expect-revoked (windows.dispatch 0 close (byte_buf.new)))
          (check-cleanup-counts closed cleaned)
          (unsafe
            (atomic-store! (ptr-addr-of race-stage) 2))
          (match (unsafe
            (thread.wait-for (& worker) (- race-deadline (windows.now-ms 0))))
            [(ThreadWaitReady) unit]
            [_ (io.panic "readiness worker completion deadline")])
          (test.assert-i64-eq
            (thread.join-result-value-or
              (unsafe
                (thread.join worker))
              -1)
            42
            "native select times out on the retained descriptor")])
      (set! race-deadline 0)
      (expect-revoked (windows.dispatch 0 probe (byte_buf.new)))
      (expect-revoked (windows.dispatch 0 close (byte_buf.new)))
      (check-cleanup-counts (+ closed 1) (+ cleaned 1)))))

(cfg
  windows
  (define (blocked-exchange [family : i64]) : unit
    (let
      [api (windows.adapter)]
      [budget (limits 5000)]
      (install-observers!)
      (with
        ([listener
            (match (net.tcp-listener-bind api (loopback family 0) budget)
              [(ListenerOk l) l]
              [_ (io.panic "listen for blocked stream")])
            net.cleanup-tcp-listener])
        (let
          [connect (net.request (net.Create) (net.Stream) -1)]
          (set!
            connect.address
            (checked (net.tcp-listener-local-address! (&mut listener))))
          (set! connect.limits budget)
          (with
            ([sender
                (match (net.tcp-stream-connect api connect.address budget)
                  [(StreamOk s) s]
                  [_ (io.panic "connect backpressure sender")])
                net.cleanup-tcp-stream]
              [receiver
                (match (net.tcp-listener-accept! (&mut listener) budget)
                  [(AcceptOk s _) s]
                  [_ (io.panic "accept backpressure receiver")])
                net.cleanup-tcp-stream])
            (backpressure! (&mut sender) (&mut receiver)))
          ;; The client is only a token. The readiness worker never aliases a
          ;; public stream owner or competes for its mutable borrow.
          (let
            [token
              (match (windows.dispatch 0 connect (byte_buf.new)).step
                [(Created t) t]
                [_ (io.panic "connect native wait client")])]
            (with
              ([peer
                  (match (net.tcp-listener-accept! (&mut listener) budget)
                    [(AcceptOk stream _) stream]
                    [_ (io.panic "accept blocked stream")])
                  net.cleanup-tcp-stream])
              (blocked-stream! (&mut peer))
              (check-injected-short-send! token)
              (close-during-wait! token)))))
      (unsafe
        (ws.winsock-write-published-table! (native))))))

(define (main) : i64
  (exchange 4)
  (exchange 6)
  (cfg windows (blocked-exchange 4) unit)
  (cfg windows (blocked-exchange 6) unit)
  42)