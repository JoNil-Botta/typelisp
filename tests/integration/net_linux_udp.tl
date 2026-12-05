(import stdlib.net)
(import stdlib.net_linux as linux)
(import stdlib.net_linux_sys as sys)
(import stdlib.local_ipc_linux as ipc)
(import stdlib.net.ip)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.test)
(import stdlib.thread)
(import stdlib.string)

(define (limits [ms : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline (+ (linux.now-ms 0) ms)) net.never-canceled 64))

(define (cancel) : bool
  true)

(define (socket [adapter : net.NetAdapter] [local : net.SocketAddr]) : net.UdpSocket
  (match (net.udp-bind adapter local (limits 1000))
    [(UdpOk s) s]
    [_ (io.panic "loopback bind")]))

(define (address [s : (&mut net.UdpSocket)]) : net.SocketAddr
  (match (net.udp-local-address! s)
    [(Address a) a]
    [_ (io.panic "getsockname")]))

(define (duplicate [s : (&mut net.UdpSocket)]) : net.UdpSocket
  (match (net.udp-duplicate! s)
    [(UdpOk other) other]
    [_ (io.panic "fcntl duplicate")]))

(define (packet [r : net.NetIoResult] [count : i64] [trunc : bool]) : unit
  (test.assert-true
    (and
      (net.status-ok? r.status)
      (= r.count count)
      (= r.truncated? trunc)
      (not r.eof?))
    "datagram count/flags"))

(define (same-address? [a : net.SocketAddr] [b : net.SocketAddr]) : bool
  (and
    (= (net.socket-addr-port a) (net.socket-addr-port b))
    (= (net.socket-addr-scope-id a) (net.socket-addr-scope-id b))
    (ip.ip-eq? (& (net.socket-addr-ip a)) (& (net.socket-addr-ip b)))))

(define (exchange [local : net.SocketAddr]) : unit
  (let
    [adapter (linux.adapter)]
    [data (byte_buf.with-capacity 65507)]
    [out (byte_buf.with-capacity 65507)]
    (set! data.len 65507)
    (set! out.len 65507)
    (set! (array-ref data.slots 0) 211)
    (set! (array-ref data.slots 65506) 13)
    (with
      ([a (socket adapter local) net.cleanup-udp-socket])
      (with
        ([b (socket adapter local) net.cleanup-udp-socket])
        (let
          [src (address (&mut a))]
          [dst (address (&mut b))]
          (test.assert-true
            (and
              (> (net.socket-addr-port src) 0)
              (> (net.socket-addr-port dst) 0))
            "ephemeral ports")
          (packet
            (net.udp-send-to!
              (&mut a)
              (byte_buf.as-bytes (& data))
              0
              0
              dst
              (limits 1000))
            0
            false)
          (let
            [r
              (net.udp-receive-from!
                (&mut b)
                (byte_buf.as-mut-bytes (&mut out))
                0
                0
                (limits 1000))]
            (packet r 0 false)
            (test.assert-true
              (match r.peer
                [(Peer peer) (same-address? src peer)]
                [_ false])
              "empty packet sender"))
          (packet
            (net.udp-send-to!
              (&mut a)
              (byte_buf.as-bytes (& data))
              0
              65507
              dst
              (limits 1000))
            65507
            false)
          (with
            ([other (duplicate (&mut b)) net.cleanup-udp-socket])
            (test.assert-true
              (same-address? dst (address (&mut other)))
              "duplicate shares the local bind")
            (packet
              (net.udp-peek-from!
                (&mut other)
                (byte_buf.as-mut-bytes (&mut out))
                0
                0
                (limits 1000))
              0
              true)
            (packet
              (net.udp-peek-from!
                (&mut b)
                (byte_buf.as-mut-bytes (&mut out))
                0
                1
                (limits 1000))
              1
              true)
            (packet
              (net.udp-receive-from!
                (&mut other)
                (byte_buf.as-mut-bytes (&mut out))
                0
                65507
                (limits 1000))
              65507
              false)
            (test.assert-true
              (and
                (= (array-ref out.slots 0) 211)
                (= (array-ref out.slots 65506) 13))
              "payload")
            (packet
              (net.udp-send-to!
                (&mut a)
                (byte_buf.as-bytes (& data))
                0
                4
                dst
                (limits 1000))
              4
              false)
            (packet
              (net.udp-receive-from!
                (&mut b)
                (byte_buf.as-mut-bytes (&mut out))
                0
                0
                (limits 1000))
              0
              true)
            (test.assert-true
              (net.status-ok? (net.udp-connect! (&mut other) src (limits 1000)))
              "connect duplicate")
            (test.assert-true
              (match (net.udp-peer-address! (&mut b))
                [(Address peer) (same-address? peer src)]
                [_ false])
              "shared peer")
            (match (net.udp-set-option! (&mut other) (net.UnicastHopLimit) 17)
              [(Option n) (test.assert-i64-eq n 17 "set hop limit")]
              [_ (io.panic "setsockopt")])
            (match (net.udp-get-option! (&mut b) (net.UnicastHopLimit))
              [(Option n) (test.assert-i64-eq n 17 "shared hop limit")]
              [_ (io.panic "getsockopt")])
            (when
              (= (net.address-family local) 4)
              (test.assert-true
                (match (net.udp-set-option! (&mut other) (net.Broadcast) 1)
                  [(Option 1) true]
                  [_ false])
                "set broadcast")
              (test.assert-true
                (match (net.udp-get-option! (&mut b) (net.Broadcast))
                  [(Option 1) true]
                  [_ false])
                "shared broadcast"))
            (test.assert-true
              (net.status-ok? (net.udp-close! (&mut other)))
              "independent close"))
          (test.assert-true
            (net.status-ok? (net.udp-connect! (&mut a) dst (limits 1000)))
            "connect sender")
          (packet
            (net.udp-send!
              (&mut a)
              (byte_buf.as-bytes (& data))
              0
              1
              (limits 1000))
            1
            false)
          (packet
            (net.udp-peek!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1
              (limits 1000))
            1
            false)
          (packet
            (net.udp-receive!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1
              (limits 1000))
            1
            false)
          (test.assert-true
            (match (net.udp-try-receive!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1).status
              [(Err failure)
                (match failure.kind
                  [(WouldBlock) true]
                  [_ false])]
              [_ false])
            "empty queue")
          (test.assert-true
            (match (net.udp-receive!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1
              (limits 10)).status
              [(Err failure)
                (match failure.kind
                  [(TimedOut) true]
                  [_ false])]
              [_ false])
            "finite timeout")
          (test.assert-true
            (match (net.udp-receive!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1
              (net.NetLimits (net.NoDeadline) cancel 8)).status
              [(Err failure)
                (match failure.kind
                  [(Canceled) true]
                  [_ false])]
              [_ false])
            "cancel before receive")
          (with
            ([c (socket adapter local) net.cleanup-udp-socket])
            (test.assert-true
              (net.status-ok?
                (net.udp-connect! (&mut b) (address (&mut c)) (limits 1000)))
              "replace peer")
            (packet
              (net.udp-send!
                (&mut a)
                (byte_buf.as-bytes (& data))
                0
                1
                (limits 1000))
              1
              false)
            (packet
              (net.udp-send-to!
                (&mut c)
                (byte_buf.as-bytes (& data))
                65506
                1
                dst
                (limits 1000))
              1
              false)
            (packet
              (net.udp-receive!
                (&mut b)
                (byte_buf.as-mut-bytes (&mut out))
                0
                1
                (limits 1000))
              1
              false)
            (test.assert-true
              (= (array-ref out.slots 0) 13)
              "reconnect filters old sender")))))))

;; The syscall shim forwards to the kernel and holds the lease after poll
;; until the observer acts. /proc establishes actual kernel entry.
(define wait-api : net.NetAdapter
  (net.NetAdapter 0 linux.now-ms linux.unsupported))
(define start-wait : i64
  0)
(define waiter-tid : i64
  0)
(define poll-returned : i64
  0)
(define wait-deadline : i64
  0)
(define end-wait : i64
  0)
(define waited-fd : i64
  -1)
(define closed-fd : i64
  -1)
(define closes : i64
  0)

(define (wait-canceled?) : bool
  (!=
    (unsafe
      (atomic-load (ptr-addr-of end-wait)))
    0))

(define (native-wait-host
  [nr : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]) : i64
  (when
    (= nr 7)
    (let
      [p
        (unsafe
          (ptr-read (int->ptr (cast a : u64) : (Ptr ipc.LinuxPollFd))))]
      (test.assert-true
        (and (= b 1) (<= 1 c) (<= c 100) (= p.events 1))
        "finite native UDP read poll")
      (unsafe
        (atomic-store! (ptr-addr-of waited-fd) (cast p.fd : i64)))))
  (let
    [result
      (unsafe
        (ipc.host-raw nr a b c d e f))]
    (when
      (= nr 7)
      (unsafe
        (atomic-store! (ptr-addr-of poll-returned) 1))
      (while (and (not (wait-canceled?)) (< (linux.now-ms 0) wait-deadline))
        unit)
      (test.assert-i64-eq result 0 "empty UDP poll expires"))
    (when
      (= nr 3)
      (unsafe
        (atomic-store! (ptr-addr-of closed-fd) a))
      (let
        [_previous
          (unsafe
            (atomic-fetch-add! (ptr-addr-of closes) 1))]
        unit)
      (test.assert-i64-eq result 0 "native UDP descriptor closed"))
    result))

(define (wait-call [req : net.NetRequest]) : net.NetReply
  (wait-api.dispatch wait-api.context req (byte_buf.new)))

(define (wait-worker [token : i64]) : i64
  (unsafe
    (atomic-store! (ptr-addr-of waiter-tid) (syscall 186)))
  (let
    [until wait-deadline]
    (while (and
      (=
        (unsafe
          (atomic-load (ptr-addr-of start-wait)))
        0)
      (< (linux.now-ms 0) until))
      unit))
  (if (< token 0)
    (with
      ([s
          (socket wait-api (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)))
          net.cleanup-udp-socket])
      (let
        [out (byte_buf.from-string ".")]
        [r
          (net.udp-receive-from!
            (&mut s)
            (byte_buf.as-mut-bytes (&mut out))
            0
            1
            (net.NetLimits (net.Deadline wait-deadline) wait-canceled? 64))]
        (if (and
          (= r.count 0)
          (= (array-ref out.slots 0) 46)
          (match r.status
            [(Err failure) (= failure.kind (Canceled))]
            [_ false]))
          42
          0)))
    (let
      [req (net.request (WaitRead) (Datagram) token)]
      (set! req.value 100)
      (set!
        req.limits
        (net.NetLimits (net.Deadline wait-deadline) net.never-canceled 64))
      (if (match (wait-call req).step
        [(Blocked) true]
        [_ false])
        42
        0))))

(define (thread-in-poll? [path : i64]) : bool
  (let
    [fd
      (unsafe
        (syscall 2 path 524288 0))]
    [line (make-array u8 2)]
    (if (< fd 0)
      false
      (let
        [count
          (unsafe
            (syscall 0 fd (cast (ptr->int (ptr-addr-of line)) : i64) 2))]
        (test.assert-i64-eq
          (unsafe
            (syscall 3 fd))
          0
          "close task syscall file")
        (and (= count 2) (= (array-ref line 0) 55) (= (array-ref line 1) 32))))))

(define (native-wait-trial [local : net.SocketAddr] [close? : bool]) : bool
  (set!
    wait-api
    (unsafe
      (linux.adapter-with-host
        (sys.Host (Injected native-wait-host) linux.now-ms))))
  (set! poll-returned 0)
  (set! start-wait 0)
  (set! waiter-tid 0)
  (set! end-wait 0)
  (set! closes 0)
  (set! closed-fd -1)
  (set! waited-fd -1)
  (let
    [token
      (if close?
        (let
          [req (net.request (Create) (Datagram) -1)]
          (set! req.address local)
          (set! req.limits (limits 1000))
          (match (wait-call req).step
            [(Created token) token]
            [_ (io.panic "create native UDP token")]))
        -1)]
    [worker
      (match (unsafe
        (thread.spawn wait-worker token))
        [(ThreadSpawnOk worker) worker]
        [_ (io.panic "spawn native UDP waiter")])]
    [until wait-deadline]
    [tid : i64 0]
    (while (and (= tid 0) (< (linux.now-ms 0) until))
      (set!
        tid
        (unsafe
          (atomic-load (ptr-addr-of waiter-tid)))))
    (test.assert-true (> tid 0) "UDP waiter published its Linux thread id")
    (let
      [path
        (io.c-string
          (&
            (string.concat3
              "/proc/self/task/"
              (string.int->string tid)
              "/syscall")))]
      [path-address
        (unsafe
          (cast (ptr->int (__tl_array-data path)) : i64))]
      [observed? false]
      (unsafe
        (atomic-store! (ptr-addr-of start-wait) 1))
      (while (and
        (not observed?)
        (=
          (unsafe
            (atomic-load (ptr-addr-of poll-returned)))
          0)
        (< (linux.now-ms 0) until))
        (set! observed? (thread-in-poll? path-address)))
      ;; If the syscall expired before /proc observed it, release the
      ;; lease, join and clean up before trying a fresh socket.
      (let
        [fd
          (unsafe
            (atomic-load (ptr-addr-of waited-fd)))]
        (test.assert-true (>= fd 0) "poll holds a UDP descriptor")
        (when
          (and close? observed?)
          (let
            [req (net.request (Close) (Datagram) token)]
            [closed (wait-call req)]
            (test.assert-i64-eq closed.calls 0 "close defers the syscall")
            (test.assert-true
              (match closed.step
                [(Complete) true]
                [_ false])
              "same-token close revokes")
            (test.assert-true
              (match (wait-call (net.request (LocalAddress) (Datagram) token)).step
                [(Failed failure) (= failure.kind (Closed))]
                [_ false])
              "revoked token is immediately inaccessible")
            (test.assert-i64-eq
              (unsafe
                (atomic-load (ptr-addr-of closes)))
              0
              "wait lease still holds the descriptor")))
        (unsafe
          (atomic-store! (ptr-addr-of end-wait) 1))
        (test.assert-i64-eq
          (thread.join-result-value-or
            (unsafe
              (thread.join worker))
            0)
          42
          "wait terminates with the expected result")
        (test.assert-true
          (< (linux.now-ms 0) (+ until 2000))
          "bounded wait and cleanup")
        (when
          (and close? (not observed?))
          (test.assert-true
            (match (wait-call (net.request (Close) (Datagram) token)).step
              [(Complete) true]
              [_ false])
            "release unobserved trial socket"))
        (test.assert-i64-eq closes 1 "waiter closes exactly once")
        (test.assert-i64-eq closed-fd fd "cleanup closes the polled descriptor")
        (test.assert-i64-eq
          (unsafe
            (syscall 72 fd 1))
          -9
          "polled descriptor is closed")
        (when
          close?
          (let
            [again (wait-call (net.request (Close) (Datagram) token))]
            (test.assert-true
              (and
                (= again.calls 0)
                (match again.step
                  [(Failed failure) (= failure.kind (Closed))]
                  [_ false]))
              "stale close cannot issue a syscall")))
        observed?))))

(define (native-wait [local : net.SocketAddr] [close? : bool]) : unit
  (let
    [observed? : bool false]
    (set! wait-deadline (+ (linux.now-ms 0) 4000))
    (while (and (not observed?) (< (linux.now-ms 0) wait-deadline))
      (set! observed? (native-wait-trial local close?)))
    (test.assert-true observed? "waiter observed inside Linux poll syscall")))

(define (main) : i64
  (exchange (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)))
  (exchange (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 0 0)))
  (native-wait (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)) false)
  (native-wait (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 0 0)) true)
  42)